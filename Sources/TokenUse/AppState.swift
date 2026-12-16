import SwiftUI
import Combine

// MARK: - AppState
/// 全局应用状态管理（@MainActor）
/// - 启动秒开：存在有效快照时立即渲染（不清空今日数据），随后后台静默同步最新配额与日志
/// - 主动刷新与定时刷新：始终执行真实扫描与在线配额拉取（修复原 1 小时内刷新无效与今日闪零问题）
/// - 协调 AccountDiscoveryService、NativeUsageService、ProviderQuotaService 与 ReportManager

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var dashboard: MultiAccountDashboard?
    @Published var stats: TokenStats?
    @Published var discoveredAccounts: [ProviderAccountConfig] = []
    @Published var activeCodexAccountIds: Set<String> = []
    @Published var switchingAccountId: String? = nil
    @Published var isLoggingInCodex: Bool = false
    @Published var codexLoginStatus: String? = nil
    @Published var errorMessage: String?
    @Published var statusMessage: String = "正在初始化..."
    @Published var isLoading: Bool = false

    private let nativeUsageService = NativeUsageService.shared
    private let quotaService = ProviderQuotaService.shared
    private let reportManager = ReportManager.shared

    private var timer: Timer?
    private var codexLoginTask: Task<Void, Never>?
    private var hasStarted = false
    private var isRefreshingLocalOnly = false
    private var lastFullSyncAt: Date = .distantPast
    private var lastQuotaResults: [String: ProviderQuotaResult] = [:]
    private let dashboardCacheFilename = "dashboard-v3.json"

    private init() {}

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true

        DebugLogger.log("🚀 [AppState] start() 开始")
        reloadAccountList()

        SessionActivityMonitor.shared.onSessionTurnFinished = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.refreshLocalUsageOnly()
            }
        }
        SessionActivityMonitor.shared.start { [weak self] in
            self?.discoveredAccounts ?? []
        }

        // 1. 若有 1 小时内的多账号快照，先瞬时展示（保留缓存中的今日数据与配额，绝不置零闪烁），再后台刷新
        if let cached = await reportManager.loadSnapshot(
            MultiAccountDashboard.self,
            filename: dashboardCacheFilename,
            maxAge: 3600
        ) {
            self.dashboard = cached
            statusMessage = "已加载缓存，正在同步最新配额..."
            startTimer()
            Task {
                await performSync(showBlockingSpinner: false)
            }
            return
        }

        await performSync(showBlockingSpinner: true)
        startTimer()
    }

    /// 手动点击刷新或设置变更后调用：强制执行完整本地扫描 + 在线配额查询
    func refresh() async {
        reloadAccountList()
        await performSync(showBlockingSpinner: dashboard == nil)
    }

    /// 当本地会话刚结束一轮生成时触发：增量刷新本地日志 Token 与 tok/s，并同步零公网开销的本机 Antigravity RPC 配额；若发现已有配额窗口跨过 resetAt 则自动触发全量刷新
    func refreshLocalUsageOnly() async {
        guard !isLoading, !isRefreshingLocalOnly, !lastQuotaResults.isEmpty else { return }

        let checkNow = Date()
        let hasExpiredWindow = lastQuotaResults.values.contains { res in
            res.windows.contains { win in
                if let resetAt = win.resetAt {
                    return resetAt <= checkNow
                }
                return false
            }
        }
        if hasExpiredWindow && checkNow.timeIntervalSince(lastFullSyncAt) >= 45.0 {
            await performSync(showBlockingSpinner: false)
            return
        }

        isRefreshingLocalOnly = true
        defer { isRefreshingLocalOnly = false }

        let settings = SettingsManager.shared
        let manualAccounts = settings.manualAccounts
        let overrides = settings.accountOverrides
        let autoEnabled = settings.enableAutoDiscovery

        let bundle = await Task.detached(priority: .utility) {
            AccountDiscoveryService.resolveAccounts(
                manualAccounts: manualAccounts,
                overrides: overrides,
                enableAutoDiscovery: autoEnabled
            )
        }.value

        self.discoveredAccounts = bundle.allAccounts
        self.activeCodexAccountIds = bundle.activeCodexAccountIds
        let enabledAccounts = bundle.enabledAccounts

        let updatedQuotas = await quotaService.refreshLocalAntigravityQuotas(
            accounts: enabledAccounts,
            existing: lastQuotaResults
        )
        let dynamicModels = await quotaService.modelMapForAntigravity()
        let localUsage = await nativeUsageService.fetchCombined(
            accounts: enabledAccounts,
            dynamicAntigravityModels: dynamicModels
        )

        guard !isLoading else { return }
        self.lastQuotaResults = updatedQuotas
        let now = Date()
        let builtDashboard = buildDashboard(
            enabledAccounts: enabledAccounts,
            activeCodexAccountIds: bundle.activeCodexAccountIds,
            localUsage: localUsage,
            quotaResults: updatedQuotas,
            updatedAt: now
        )
        self.dashboard = builtDashboard
        self.stats = TokenStats(
            allTime: localUsage.allTimeReport,
            today: localUsage.todayReport,
            updatedAt: now
        )
        try? await reportManager.saveSnapshot(builtDashboard, filename: dashboardCacheFilename)
        await ResetCreditNotificationService.shared.evaluate(dashboard: builtDashboard)
    }

    /// 一键切换本机 `$CODEX_HOME/auth.json` 当前活跃的 Codex OAuth 账号
    func switchActiveCodexAccount(_ accountId: String) async {
        guard switchingAccountId == nil else { return }
        switchingAccountId = accountId
        errorMessage = nil
        statusMessage = "正在切换系统活跃 Codex 账号..."
        defer { switchingAccountId = nil }

        let settings = SettingsManager.shared
        let bundle = AccountDiscoveryService.resolveAccounts(
            manualAccounts: settings.manualAccounts,
            overrides: settings.accountOverrides,
            enableAutoDiscovery: settings.enableAutoDiscovery
        )
        guard let target = bundle.allAccounts.first(where: { $0.id == accountId }) else {
            errorMessage = "未找到目标 Codex 账号"
            return
        }

        do {
            try await CodexAccountSwitchService.switchActiveSystemAccount(to: target)
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "切换 Codex 账号失败"
        }
    }

    /// 只复用系统当前的 OAuth 账号，不切换系统账号，也不为同一会话创建手动账号。
    func useLocalCodexSession(customLabel: String = "") throws -> String {
        guard !isLoggingInCodex else { throw CodexOAuthLoginError.alreadyInProgress }
        let settings = SettingsManager.shared
        guard settings.enableAutoDiscovery else {
            throw LocalCodexSessionError.discoveryDisabled
        }
        reloadAccountList()
        guard let account = discoveredAccounts.first(where: {
            $0.provider == .codex && $0.source == .autoDiscovered &&
            $0.authKind == .oauthToken && activeCodexAccountIds.contains($0.id)
        }), let path = account.credentialFilePath,
           let root = AccountDiscoveryService.readJSONDictionary(at: URL(fileURLWithPath: path)),
           CodexOAuthLoginService.canReuse(root) else {
            throw LocalCodexSessionError.unavailable
        }

        let label = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !account.isEnabled || !label.isEmpty {
            let existing = settings.accountOverrides[account.id]
            try settings.updateDiscoveredAccountOverride(
                accountID: account.id, customLabel: label.isEmpty ? existing?.customLabel : label,
                isEnabled: true, customLogPath: existing?.customLogPath,
                regionOrBaseURL: existing?.regionOrBaseURL, consoleCookie: nil
            )
        }
        Task {
            await ProviderQuotaService.shared.invalidateCodexTokenCache(for: account.id)
            await refresh()
        }
        return settings.displayAccountLabel(label.isEmpty ? account.label : label)
    }

    /// 启动内置 OpenAI OAuth 2.0 PKCE 浏览器登录并将账号直接保存至 TokenUse 托管库
    func startCodexOAuthLogin(
        activateAfterLogin: Bool = false,
        customLabel: String? = nil,
        onFinished: (@MainActor (Result<CodexOAuthLoginResult, Error>) -> Void)? = nil
    ) {
        guard !isLoggingInCodex else { return }
        isLoggingInCodex = true
        codexLoginStatus = "请在浏览器完成 OpenAI 登录授权（最多等待 \(CodexOAuthLoginService.timeoutMinutes) 分钟）..."
        errorMessage = nil

        codexLoginTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.codexLoginTask = nil
                self.isLoggingInCodex = false
                self.codexLoginStatus = nil
            }
            do {
                let result = try await CodexOAuthLoginService.shared.performBrowserLogin(
                    activateAfterLogin: activateAfterLogin
                )
                if let trimmed = customLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !trimmed.isEmpty {
                    let existing = SettingsManager.shared.accountOverrides[result.accountId]
                    try? SettingsManager.shared.updateDiscoveredAccountOverride(
                        accountID: result.accountId,
                        customLabel: trimmed,
                        isEnabled: existing?.isEnabled ?? true,
                        customLogPath: existing?.customLogPath,
                        regionOrBaseURL: existing?.regionOrBaseURL,
                        consoleCookie: nil
                    )
                }
                self.statusMessage = "已登录 Codex 账号: \(result.email ?? "Codex")"
                self.reloadAccountList()
                await self.refresh()
                EdgeWindowManager.shared.showPanel()
                onFinished?(.success(result))
            } catch is CancellationError {
                self.statusMessage = "已取消 Codex 浏览器登录"
            } catch {
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Codex 登录失败"
                onFinished?(.failure(error))
            }
        }
    }

    /// 取消进行中的 Codex OAuth 浏览器登录
    func cancelCodexOAuthLogin() {
        codexLoginTask?.cancel()
        codexLoginTask = nil
        isLoggingInCodex = false
        codexLoginStatus = nil
    }

    /// 删除 TokenUse 自托管库中的非活跃 Codex 账号（绝不删除 `~/.codex/auth.json`）
    func deleteManagedCodexAccount(_ account: ProviderAccountConfig) async {
        do {
            try CodexAccountSwitchService.deleteManagedAccount(account)
            SettingsManager.shared.removeAccountOverride(id: account.id)
            await quotaService.invalidateCodexTokenCache(for: account.id)
            reloadAccountList()
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 仅重新扫描本机账号列表（供设置页即时反馈使用）
    func reloadAccountList() {
        let settings = SettingsManager.shared
        let bundle = AccountDiscoveryService.resolveAccounts(
            manualAccounts: settings.manualAccounts,
            overrides: settings.accountOverrides,
            enableAutoDiscovery: settings.enableAutoDiscovery
        )
        self.discoveredAccounts = bundle.allAccounts
        self.activeCodexAccountIds = bundle.activeCodexAccountIds
    }

    private func performSync(showBlockingSpinner: Bool) async {
        isLoading = true
        if showBlockingSpinner {
            statusMessage = "正在扫描本地日志与同步各账号配额..."
        }
        errorMessage = nil

        let settings = SettingsManager.shared
        let manualAccounts = settings.manualAccounts
        let overrides = settings.accountOverrides
        let autoEnabled = settings.enableAutoDiscovery

        // 在后台并发拉取账户发现、本地日志单遍扫描、在线配额接口
        let bundle = await Task.detached(priority: .userInitiated) {
            AccountDiscoveryService.resolveAccounts(
                manualAccounts: manualAccounts,
                overrides: overrides,
                enableAutoDiscovery: autoEnabled
            )
        }.value

        self.discoveredAccounts = bundle.allAccounts
        self.activeCodexAccountIds = bundle.activeCodexAccountIds
        let enabledAccounts = bundle.enabledAccounts

        let dynamicModels = await quotaService.modelMapForAntigravity()
        let localUsage = await nativeUsageService.fetchCombined(
            accounts: enabledAccounts,
            dynamicAntigravityModels: dynamicModels
        )

        let quotaResults = await quotaService.fetchAllQuotas(
            accounts: enabledAccounts,
            ephemeralSecrets: bundle.ephemeralSecrets,
            offlineCodexSnapshots: localUsage.offlineCodexSnapshots,
            activeCodexAccountIds: bundle.activeCodexAccountIds
        )
        self.lastQuotaResults = quotaResults

        let now = Date()
        self.lastFullSyncAt = now
        let builtDashboard = buildDashboard(
            enabledAccounts: enabledAccounts,
            activeCodexAccountIds: bundle.activeCodexAccountIds,
            localUsage: localUsage,
            quotaResults: quotaResults,
            updatedAt: now
        )

        self.dashboard = builtDashboard
        self.stats = TokenStats(
            allTime: localUsage.allTimeReport,
            today: localUsage.todayReport,
            updatedAt: now
        )

        // 异步持久化快照与全量报告缓存
        if let allTimeData = try? JSONEncoder().encode(localUsage.allTimeReport) {
            _ = try? await reportManager.saveReport(allTimeData)
        }
        try? await reportManager.saveSnapshot(builtDashboard, filename: dashboardCacheFilename)

        let timeStr = DateFormatter.localizedString(from: now, dateStyle: .none, timeStyle: .short)
        statusMessage = "更新于 \(timeStr)"
        isLoading = false
        DebugLogger.log("✅ [AppState] 同步完成: \(builtDashboard.totalActiveAccounts) 个活跃账号")

        await ResetCreditNotificationService.shared.evaluate(dashboard: builtDashboard)
    }

    private func resolveSpeed(
        today: SpeedSampleAccumulator,
        allTime: SpeedSampleAccumulator
    ) -> (avg: Double?, latest: Double?, isToday: Bool) {
        if let todayAvg = today.averageTokensPerSecond {
            return (todayAvg, today.latestTokensPerSecond ?? allTime.latestTokensPerSecond, true)
        }
        if let allAvg = allTime.averageTokensPerSecond {
            return (allAvg, allTime.latestTokensPerSecond, false)
        }
        return (nil, nil, true)
    }

    private func buildDashboard(
        enabledAccounts: [ProviderAccountConfig],
        activeCodexAccountIds: Set<String>,
        localUsage: CombinedLocalUsageResult,
        quotaResults: [String: ProviderQuotaResult],
        updatedAt: Date
    ) -> MultiAccountDashboard {
        var providerGroups: [ProviderGroupSnapshot] = []
        var grandTodayBreakdown = TokenBreakdownSnapshot()
        var grandAllTimeBreakdown = TokenBreakdownSnapshot()

        // 预先按 accountId 归组本机单模型明细，供与官方计费模型列表 O(1) 合并
        var localTodayEntriesByAcct: [String: [TokscaleEntry]] = [:]
        for entry in localUsage.todayReport.entries {
            if let aid = entry.accountId {
                localTodayEntriesByAcct[aid, default: []].append(entry)
            }
        }
        var localAllTimeEntriesByAcct: [String: [TokscaleEntry]] = [:]
        for entry in localUsage.allTimeReport.entries {
            if let aid = entry.accountId {
                localAllTimeEntriesByAcct[aid, default: []].append(entry)
            }
        }

        for provider in TrackedProvider.allCases {
            let pAccounts = enabledAccounts.filter { $0.provider == provider }
            var snapshots: [AccountUsageSnapshot] = []
            var seenExternalIndex: [String: Int] = [:]
            var mergedSpeedByIndex: [Int: (today: SpeedSampleAccumulator, allTime: SpeedSampleAccumulator)] = [:]
            var mergedAcctIdsByIndex: [Int: [String]] = [:]

            for acct in pAccounts {
                let q = quotaResults[acct.id]
                let acctToday = localUsage.perAccountToday[acct.id] ?? UsageTotals()
                let acctAllTime = localUsage.perAccountAllTime[acct.id] ?? UsageTotals()
                let isActiveSystem = (provider == .codex) && activeCodexAccountIds.contains(acct.id)
                let canSwitchSystem = (provider == .codex) && (acct.authKind == .oauthToken) && !isActiveSystem

                let effectiveLabel: String = {
                    // 若用户没有自定义改名且账号处于默认目录名，可用接口返回的昵称/邮箱美化
                    let hasOverrideLabel = SettingsManager.shared.accountOverrides[acct.id]?.customLabel != nil
                    if acct.source == .autoDiscovered, !hasOverrideLabel,
                       let resolved = q?.resolvedLabel, !resolved.isEmpty,
                       (acct.label.hasPrefix("Kimi Code (")
                        || acct.label.hasPrefix("Xiaomi MiMo")
                        || acct.label.hasPrefix("OpenCode")
                        || acct.label.contains("本机")) {
                        return resolved
                    }
                    return acct.label
                }()

                let sourceBadge = acct.originDescription ?? (acct.source == .manual ? "手动添加" : "自动发现")
                let dedupExternalKey = (q?.resolvedExternalId ?? acct.externalAccountId)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()

                // 若两个自动发现账号指向同一个远端账号 ID（例如 ~/.kimi 与 ~/.kimi-code 同登录），自动合并本地 Token 防止重复卡片
                if acct.source == .autoDiscovered,
                   let key = dedupExternalKey, !key.isEmpty,
                   let existingIdx = seenExternalIndex[key] {
                    mergedAcctIdsByIndex[existingIdx, default: []].append(acct.id)
                    let prevLocalToday = snapshots[existingIdx].localTodayTokens ?? snapshots[existingIdx].todayTokens
                    let combinedLocalToday = prevLocalToday + acctToday.tokens
                    snapshots[existingIdx].localTodayTokens = combinedLocalToday
                    snapshots[existingIdx].todayCost += acctToday.cost
                    snapshots[existingIdx].allTimeCost += acctAllTime.cost

                    if snapshots[existingIdx].cloudBilling == nil {
                        snapshots[existingIdx].cloudBilling = q?.cloudBilling
                    }
                    let cloudToday = snapshots[existingIdx].cloudBilling?.todayTokens ?? 0
                    let effectiveToday = max(combinedLocalToday, cloudToday)
                    snapshots[existingIdx].todayTokens = effectiveToday
                    snapshots[existingIdx].allTimeTokens = max(
                        snapshots[existingIdx].allTimeTokens + acctAllTime.tokens,
                        effectiveToday
                    )

                    if acctToday.tokens > 0 {
                        var mergedToday = snapshots[existingIdx].todayBreakdown ?? TokenBreakdownSnapshot()
                        mergedToday.merge(acctToday.breakdown)
                        snapshots[existingIdx].todayBreakdown = mergedToday
                    }
                    if acctAllTime.tokens > 0 {
                        var mergedAll = snapshots[existingIdx].allTimeBreakdown ?? TokenBreakdownSnapshot()
                        mergedAll.merge(acctAllTime.breakdown)
                        snapshots[existingIdx].allTimeBreakdown = mergedAll
                    }

                    var speedPair = mergedSpeedByIndex[existingIdx] ?? (SpeedSampleAccumulator(), SpeedSampleAccumulator())
                    speedPair.today.merge(acctToday.speed)
                    speedPair.allTime.merge(acctAllTime.speed)
                    mergedSpeedByIndex[existingIdx] = speedPair
                    let resolvedMergedSpeed = resolveSpeed(today: speedPair.today, allTime: speedPair.allTime)
                    snapshots[existingIdx].tokensPerSecond = resolvedMergedSpeed.avg
                    snapshots[existingIdx].latestTokensPerSecond = resolvedMergedSpeed.latest
                    snapshots[existingIdx].speedIsToday = resolvedMergedSpeed.isToday

                    let mergedActive = snapshots[existingIdx].isActiveSystemAccount || isActiveSystem
                    snapshots[existingIdx].isActiveSystemAccount = mergedActive
                    if provider == .codex {
                        snapshots[existingIdx].canSwitchSystemAccount = !mergedActive
                            && (snapshots[existingIdx].canSwitchSystemAccount || acct.authKind == .oauthToken)
                    }

                    if snapshots[existingIdx].quotaWindows.isEmpty, let wins = q?.windows, !wins.isEmpty {
                        snapshots[existingIdx].quotaWindows = wins
                    }
                    if snapshots[existingIdx].planBadge == nil {
                        snapshots[existingIdx].planBadge = q?.planBadge
                    }
                    if snapshots[existingIdx].walletBalanceText == nil {
                        snapshots[existingIdx].walletBalanceText = q?.walletBalanceText
                    }
                    if snapshots[existingIdx].resetCreditsText == nil {
                        snapshots[existingIdx].resetCreditsText = q?.resetCreditsText
                    }
                    if (snapshots[existingIdx].resetCredits ?? []).isEmpty,
                       let credits = q?.resetCredits, !credits.isEmpty {
                        snapshots[existingIdx].resetCredits = credits
                    }
                    continue
                }

                let acctSpeed = resolveSpeed(today: acctToday.speed, allTime: acctAllTime.speed)
                let rawLocalToday = acctToday.tokens
                let cloudToday = q?.cloudBilling?.todayTokens ?? 0
                let effectiveAcctToday = max(rawLocalToday, cloudToday)
                let effectiveAcctAllTime = max(acctAllTime.tokens, effectiveAcctToday)

                let snap = AccountUsageSnapshot(
                    id: acct.id,
                    provider: provider,
                    label: effectiveLabel,
                    sourceBadge: sourceBadge,
                    planBadge: q?.planBadge,
                    quotaWindows: q?.windows ?? [],
                    quotaStatusMessage: q?.statusMessage,
                    quotaError: q?.errorMessage,
                    hasCustomConsoleAuth: q?.hasCustomConsoleAuth ?? false,
                    isActiveSystemAccount: isActiveSystem,
                    canSwitchSystemAccount: canSwitchSystem,
                    walletBalanceText: q?.walletBalanceText,
                    resetCreditsText: q?.resetCreditsText,
                    resetCredits: (q?.resetCredits.isEmpty == false) ? q?.resetCredits : nil,
                    todayTokens: effectiveAcctToday,
                    localTodayTokens: rawLocalToday,
                    todayCost: acctToday.cost,
                    allTimeTokens: effectiveAcctAllTime,
                    allTimeCost: acctAllTime.cost,
                    todayBreakdown: acctToday.tokens > 0 ? acctToday.breakdown : nil,
                    allTimeBreakdown: acctAllTime.tokens > 0 ? acctAllTime.breakdown : nil,
                    tokensPerSecond: acctSpeed.avg,
                    latestTokensPerSecond: acctSpeed.latest,
                    speedIsToday: acctSpeed.isToday,
                    cloudBilling: q?.cloudBilling,
                    modelUsages: nil,
                    updatedAt: updatedAt
                )
                let newIndex = snapshots.count
                mergedSpeedByIndex[newIndex] = (acctToday.speed, acctAllTime.speed)
                mergedAcctIdsByIndex[newIndex] = [acct.id]
                if acct.source == .autoDiscovered, let key = dedupExternalKey, !key.isEmpty {
                    seenExternalIndex[key] = newIndex
                }
                snapshots.append(snap)
            }

            // 为每个账号融合「官方计费/配额分模型数据」与「本机会话分模型日志」
            for idx in snapshots.indices {
                let acctIds = mergedAcctIdsByIndex[idx] ?? [snapshots[idx].id]
                let todayEntries = acctIds.flatMap { localTodayEntriesByAcct[$0] ?? [] }
                let allTimeEntries = acctIds.flatMap { localAllTimeEntriesByAcct[$0] ?? [] }
                let mergedModels = mergeModelUsages(
                    accountId: snapshots[idx].id,
                    cloudModels: snapshots[idx].cloudBilling?.models ?? [],
                    localTodayEntries: todayEntries,
                    localAllTimeEntries: allTimeEntries
                )
                snapshots[idx].modelUsages = mergedModels.isEmpty ? nil : mergedModels
            }

            // 若已存在活跃的 ~/.kimi-code (v2) 账号，且旧版遗留 ~/.kimi (v1) 90 天内无任何日志且凭证已失效，默认隐藏废弃幽灵卡片（除非用户显式开启）
            if provider == .kimi,
               snapshots.contains(where: { !$0.quotaWindows.isEmpty }) {
                snapshots.removeAll { snap in
                    let explicitOverride = SettingsManager.shared.accountOverrides[snap.id]?.isEnabled == true
                    return !explicitOverride
                        && snap.sourceBadge == "~/.kimi"
                        && snap.todayTokens == 0
                        && snap.allTimeTokens == 0
                        && snap.quotaWindows.isEmpty
                        && snap.quotaError != nil
                }
            }

            // 若从通用 opencode 凭证探测发现未开通 Go 订阅且无任何 Go 会话日志，默认静默隐藏避免干扰纯 Zen 用户（除非用户显式开启）
            if provider == .opencodeGo {
                let silentSharedIds = Set(
                    pAccounts
                        .filter {
                            $0.source == .autoDiscovered
                                && ($0.credentialLookupKey == "opencode.shared" || $0.credentialLookupKey == "opencode.console")
                        }
                        .map(\.id)
                )
                let autoIds = Set(pAccounts.filter { $0.source == .autoDiscovered }.map(\.id))
                let hasWorkingGoSnapshot = snapshots.contains { !$0.quotaWindows.isEmpty }
                snapshots.removeAll { snap in
                    let explicitOverride = SettingsManager.shared.accountOverrides[snap.id]?.isEnabled == true
                    guard !explicitOverride,
                          snap.todayTokens == 0,
                          snap.allTimeTokens == 0,
                          snap.quotaWindows.isEmpty else {
                        return false
                    }
                    if silentSharedIds.contains(snap.id) && snap.quotaError == nil {
                        return true
                    }
                    if hasWorkingGoSnapshot && autoIds.contains(snap.id) && snap.quotaError != nil {
                        return true
                    }
                    return false
                }
            }

            let providerToday = localUsage.perProviderToday[provider] ?? UsageTotals()
            let providerAllTime = localUsage.perProviderAllTime[provider] ?? UsageTotals()
            grandTodayBreakdown.merge(providerToday.breakdown)
            grandAllTimeBreakdown.merge(providerAllTime.breakdown)
            let providerSpeed = resolveSpeed(today: providerToday.speed, allTime: providerAllTime.speed)

            let sumAccountToday = snapshots.reduce(0) { $0 + $1.todayTokens }
            let effectiveProviderToday = max(providerToday.tokens, sumAccountToday)
            let effectiveProviderAllTime = max(providerAllTime.tokens, effectiveProviderToday)
            let groupModels = aggregateProviderModelUsages(provider: provider, accounts: snapshots)

            providerGroups.append(ProviderGroupSnapshot(
                provider: provider,
                accounts: snapshots,
                todayTokens: effectiveProviderToday,
                localTodayTokens: providerToday.tokens,
                todayCost: providerToday.cost,
                allTimeTokens: effectiveProviderAllTime,
                allTimeCost: providerAllTime.cost,
                todayBreakdown: providerToday.tokens > 0 ? providerToday.breakdown : nil,
                allTimeBreakdown: providerAllTime.tokens > 0 ? providerAllTime.breakdown : nil,
                tokensPerSecond: providerSpeed.avg,
                latestTokensPerSecond: providerSpeed.latest,
                speedIsToday: providerSpeed.isToday,
                modelUsages: groupModels.isEmpty ? nil : groupModels
            ))
        }

        let totalTodayTokens = providerGroups.reduce(0) { $0 + $1.todayTokens }
        let totalTodayCost = providerGroups.reduce(0.0) { $0 + $1.todayCost }
        let totalAllTimeTokens = providerGroups.reduce(0) { $0 + $1.allTimeTokens }
        let totalAllTimeCost = providerGroups.reduce(0.0) { $0 + $1.totalAllTimeCostFragment }

        return MultiAccountDashboard(
            providers: providerGroups,
            totalTodayTokens: totalTodayTokens,
            totalTodayCost: totalTodayCost,
            totalAllTimeTokens: totalAllTimeTokens,
            totalAllTimeCost: totalAllTimeCost,
            totalTodayBreakdown: totalTodayTokens > 0 ? grandTodayBreakdown : nil,
            totalAllTimeBreakdown: totalAllTimeTokens > 0 ? grandAllTimeBreakdown : nil,
            activityTimeline: localUsage.activityTimeline,
            updatedAt: updatedAt
        )
    }

    private func canonicalModelMatchKey(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let slash = s.lastIndex(of: "/") {
            s = String(s[s.index(after: slash)...])
        }
        s = s.replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "_", with: "-")
        return s
    }

    private func strippedEffortSuffixKey(_ key: String) -> String {
        var s = key
        for suffix in ["-(high)", "-(medium)", "-(low)", "-(minimal)", "-high", "-medium", "-low"] {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count))
                break
            }
        }
        return s
    }

    private func mergeModelUsages(
        accountId: String,
        cloudModels: [ModelUsageItem],
        localTodayEntries: [TokscaleEntry],
        localAllTimeEntries: [TokscaleEntry]
    ) -> [ModelUsageItem] {
        struct LocalAgg {
            var displayName: String
            var todayTokens: Int = 0
            var allTimeTokens: Int = 0
            var cost: Double = 0.0
        }

        var localByKey: [String: LocalAgg] = [:]
        for entry in localAllTimeEntries {
            let key = canonicalModelMatchKey(entry.model)
            guard !key.isEmpty else { continue }
            var agg = localByKey[key] ?? LocalAgg(displayName: entry.model)
            agg.allTimeTokens += entry.totalTokens
            agg.cost += entry.cost
            localByKey[key] = agg
        }
        for entry in localTodayEntries {
            let key = canonicalModelMatchKey(entry.model)
            guard !key.isEmpty else { continue }
            var agg = localByKey[key] ?? LocalAgg(displayName: entry.model)
            agg.todayTokens += entry.totalTokens
            if agg.allTimeTokens < agg.todayTokens {
                agg.allTimeTokens = agg.todayTokens
            }
            localByKey[key] = agg
        }

        var merged: [ModelUsageItem] = []
        for var item in cloudModels {
            if let rawMatch = item.matchKey {
                let cKey = canonicalModelMatchKey(rawMatch)
                let matchedLocalKey: String? = {
                    if localByKey[cKey] != nil { return cKey }
                    let base = strippedEffortSuffixKey(cKey)
                    if base != cKey, localByKey[base] != nil { return base }
                    return localByKey.keys.first { strippedEffortSuffixKey($0) == base && !base.isEmpty }
                }()

                if let lKey = matchedLocalKey, let loc = localByKey.removeValue(forKey: lKey) {
                    item.origin = .merged
                    item.localTodayTokens = loc.todayTokens
                    item.localAllTimeTokens = loc.allTimeTokens
                    item.localCost = loc.cost
                }
            }
            merged.append(item)
        }

        let remainingLocals = localByKey.sorted { $0.value.allTimeTokens > $1.value.allTimeTokens }
        for (key, loc) in remainingLocals where loc.allTimeTokens > 0 || loc.todayTokens > 0 {
            merged.append(ModelUsageItem(
                id: "local.\(accountId).\(key)",
                modelName: loc.displayName,
                origin: .localOnly,
                matchKey: key,
                localTodayTokens: loc.todayTokens,
                localAllTimeTokens: loc.allTimeTokens,
                localCost: loc.cost
            ))
        }

        // 将有实际活跃消耗的模型排在前列，空闲 0% 配额池排在其后
        return merged.enumerated().sorted { lhs, rhs in
            let a = lhs.element
            let b = rhs.element
            let aActive = isModelItemActive(a)
            let bActive = isModelItemActive(b)
            if aActive != bActive { return aActive && !bActive }
            let aVol = max(a.cloudPeriodTokens ?? 0, a.localAllTimeTokens)
            let bVol = max(b.cloudPeriodTokens ?? 0, b.localAllTimeTokens)
            if aVol != bVol { return aVol > bVol }
            let aUsed = a.cloudUsedPercent ?? -1
            let bUsed = b.cloudUsedPercent ?? -1
            if abs(aUsed - bUsed) > 0.4 { return aUsed > bUsed }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func isModelItemActive(_ item: ModelUsageItem) -> Bool {
        (item.cloudTodayTokens ?? 0) > 0
            || (item.cloudPeriodTokens ?? 0) > 0
            || item.localTodayTokens > 0
            || item.localAllTimeTokens > 0
            || (item.cloudSpendText?.isEmpty == false)
            || (item.cloudUsedPercent ?? 0) > 0.4
    }

    private func aggregateProviderModelUsages(
        provider: TrackedProvider,
        accounts: [AccountUsageSnapshot]
    ) -> [ModelUsageItem] {
        if accounts.count == 1 {
            return accounts[0].resolvedModelUsages
        }
        var byKey: [String: ModelUsageItem] = [:]
        var order: [String] = []
        for acct in accounts {
            for item in acct.resolvedModelUsages {
                let key = canonicalModelMatchKey(item.matchKey ?? item.modelName)
                guard !key.isEmpty else { continue }
                if var existing = byKey[key] {
                    if existing.origin != item.origin {
                        existing.origin = .merged
                    }
                    if let ct = item.cloudTodayTokens {
                        existing.cloudTodayTokens = (existing.cloudTodayTokens ?? 0) + ct
                    }
                    if let cp = item.cloudPeriodTokens {
                        existing.cloudPeriodTokens = (existing.cloudPeriodTokens ?? 0) + cp
                    }
                    if existing.cloudPeriodLabel == nil {
                        existing.cloudPeriodLabel = item.cloudPeriodLabel
                    }
                    if let cr = item.cloudRequests {
                        existing.cloudRequests = (existing.cloudRequests ?? 0) + cr
                    }
                    if existing.cloudSpendText == nil {
                        existing.cloudSpendText = item.cloudSpendText
                    }
                    if let pct = item.cloudUsedPercent {
                        existing.cloudUsedPercent = max(existing.cloudUsedPercent ?? 0, pct)
                    }
                    if existing.cloudQuotaText == nil {
                        existing.cloudQuotaText = item.cloudQuotaText
                    }
                    existing.localTodayTokens += item.localTodayTokens
                    existing.localAllTimeTokens += item.localAllTimeTokens
                    existing.localCost += item.localCost
                    byKey[key] = existing
                } else {
                    var fresh = item
                    fresh.id = "\(provider.rawValue).group.\(key)"
                    byKey[key] = fresh
                    order.append(key)
                }
            }
        }
        return order.compactMap { byKey[$0] }
    }

    // MARK: - Timer

    private func startTimer() {
        timer?.invalidate()
        let interval = SettingsManager.shared.refreshInterval
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refresh()
            }
        }
    }

    func restartTimer() {
        startTimer()
    }
}

private extension ProviderGroupSnapshot {
    var totalAllTimeCostFragment: Double { allTimeCost }
}
