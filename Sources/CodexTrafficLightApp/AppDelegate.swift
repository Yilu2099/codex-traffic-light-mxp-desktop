import Cocoa
import CodexTrafficLightCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, StatusBarControllerDelegate {
    private let store = StateStore()
    private lazy var statusBar = StatusBarController()
    private var currentSnapshot: StateSnapshot = .empty()
    private var quotaTimer: Timer?
    private var teamSyncTimer: Timer?
    private var teamRankingTimer: Timer?
    private var presenceTimer: Timer?
    private var teamSyncWatchdogTimer: Timer?
    private var externalAlertTimer: Timer?
    private var updaterRepairTimer: DispatchSourceTimer?
    private var teamSyncConfiguration: TeamSyncConfiguration?
    private var isTeamSyncing = false
    private var isDiagnosticSyncing = false
    private var teamSyncStartedAt: Date?
    private var teamSyncTask: Task<Void, Never>?
    private var teamSyncRunID = 0
    private var pendingManualDiagnosticReport = false
    private var lastTeamSyncAt: Date?
    private var isTeamRankingRefreshing = false
    private var isPresenceSyncing = false
    private var isExternalAlertRefreshing = false
    private var presenceFailureLogged = false
    private var latestQuotaDiagnostic: TeamQuotaDiagnostic?
    private let quotaRefreshCoordinator = QuotaRefreshCoordinator()
    private let externalAlertStore = ExternalAlertStore()
    private var isExternalAlertDialogOpen = false
    private var externalAlertDialog: NSPanel?
    private var pendingExternalAlert: ExternalAlert?
    private var selectedRankingRange: StatusRankingRange = .today
    private var rankingRequestSequence = 0
    private var rankingCache: [StatusRankingRange: TeamRankingSnapshot] = [:]
    private var isRankingCacheWarming = false
    private var dotUsageTask: Task<Void, Never>?
    private var dotInputTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let release = Bundle.main.executableURL?.deletingLastPathComponent() {
            do {
                try DesktopMonitorInstaller.install(from: release)
            } catch DesktopMonitorInstallerError.packageMissing(_) {
                // Local development builds do not contain the packaged monitor files.
            } catch {
                AppDelegate.appendTeamSyncLog("desktop monitor install failed: code=\(CollectorHealthReport.sanitizedSyncErrorCode(for: error))")
            }
        }
        statusBar.delegate = self
        statusBar.onPopoverOpen = { [weak self] in self?.refreshTeamRanking() }
        currentSnapshot = store.read()
        statusBar.apply(snapshot: currentSnapshot)
        configureExternalAlerts()
        DispatchQueue.global(qos: .utility).async {
            let result = ClientReleaseRetention.prune()
            if !result.removed.isEmpty {
                AppDelegate.appendTeamSyncLog("release cleanup removed \(result.removed.count) old paths")
            }
            for name in result.failures {
                AppDelegate.appendTeamSyncLog("release cleanup failed: \(name)")
            }
        }

        Timer.scheduledTimer(
            timeInterval: 1.5,
            target: self,
            selector: #selector(quotaTimerFired),
            userInfo: nil,
            repeats: false
        )
        quotaTimer = Timer.scheduledTimer(
            timeInterval: Defaults.appServerQuotaRefreshSeconds,
            target: self,
            selector: #selector(quotaTimerFired),
            userInfo: nil,
            repeats: true
        )

        configureTeamIntegration()
        updaterRepairTimer = UpdaterScheduleRepair.makeTimer { @Sendable in
            AppDelegate.ensureUpdaterSchedule()
        }
    }

    private func configureExternalAlerts() {
        checkExternalAlert()
        externalAlertTimer = Timer.scheduledTimer(
            timeInterval: 15,
            target: self,
            selector: #selector(externalAlertTimerFired),
            userInfo: nil,
            repeats: true
        )
    }

    @objc private func externalAlertTimerFired() {
        checkExternalAlert()
    }

    private func checkExternalAlert() {
        if let configuration = teamSyncConfiguration {
            guard !isExternalAlertRefreshing else { return }
            isExternalAlertRefreshing = true
            Task { [weak self] in
                let alert = try? await TeamUsageSyncService(configuration: configuration).fetchExternalAlert()
                self?.isExternalAlertRefreshing = false
                if let alert { self?.deliverExternalAlert(alert) }
            }
            return
        }
        if let alert = externalAlertStore.nextUnread() { deliverExternalAlert(alert) }
    }

    private func deliverExternalAlert(_ alert: ExternalAlert) {
        guard !isExternalAlertDialogOpen, externalAlertStore.isUnread(alert) else { return }
        isExternalAlertDialogOpen = true
        NSApp.activate(ignoringOtherApps: true)
        let detail = ExternalAlertDialog.make(alert, target: self, confirmAction: #selector(confirmExternalAlert))
        externalAlertDialog = detail
        pendingExternalAlert = alert
        detail.center()
        // A modal loop here blocks launch and the sync timers until confirmation.
        detail.makeKeyAndOrderFront(nil)
    }

    @objc private func confirmExternalAlert() {
        guard let alert = pendingExternalAlert else { return }
        externalAlertDialog?.orderOut(nil)
        externalAlertDialog = nil
        pendingExternalAlert = nil
        isExternalAlertDialogOpen = false
        do {
            try externalAlertStore.markDelivered(alert)
        } catch {
            AppDelegate.appendTeamSyncLog("external alert acknowledgement failed: code=\(CollectorHealthReport.sanitizedSyncErrorCode(for: error))")
        }
    }

    private func configureTeamIntegration() {
        dotUsageTask?.cancel()
        dotInputTask?.cancel()
        guard let configuration = TeamSyncConfiguration.load() else {
            statusBar.applyTeamRanking(nil, websiteURL: nil, syncDetail: "团队排行榜尚未注册")
            return
        }
        teamSyncConfiguration = configuration
        dotUsageTask = Task { await DotTokenUsageObserver.runInHelper(codexHome: configuration.codexHome) }
        dotInputTask = Task.detached(priority: .utility) { await HumanInputIntegration.run(configuration: configuration) }
        let websiteURL = TeamUsageSyncService(configuration: configuration).websiteURL
        statusBar.applyTeamRanking(nil, websiteURL: websiteURL, syncDetail: "正在读取团队数据…")
        refreshTeamRanking()
        Timer.scheduledTimer(
            timeInterval: 8,
            target: self,
            selector: #selector(teamSyncTimerFired),
            userInfo: nil,
            repeats: false
        )
        teamRankingTimer = Timer.scheduledTimer(
            timeInterval: 60,
            target: self,
            selector: #selector(teamRankingTimerFired),
            userInfo: nil,
            repeats: true
        )
        teamSyncTimer = Timer.scheduledTimer(
            timeInterval: min(60, Defaults.teamSyncRefreshSeconds),
            target: self,
            selector: #selector(teamSyncTimerFired),
            userInfo: nil,
            repeats: true
        )
        Timer.scheduledTimer(
            timeInterval: 3,
            target: self,
            selector: #selector(presenceTimerFired),
            userInfo: nil,
            repeats: false
        )
        presenceTimer = Timer.scheduledTimer(
            timeInterval: Defaults.presenceRefreshSeconds,
            target: self,
            selector: #selector(presenceTimerFired),
            userInfo: nil,
            repeats: true
        )
        teamSyncWatchdogTimer = Timer.scheduledTimer(
            timeInterval: 30,
            target: self,
            selector: #selector(teamSyncWatchdogTimerFired),
            userInfo: nil,
            repeats: true
        )
    }

    @objc private func teamSyncTimerFired() {
        let dates = [TeamUsageSyncService.presenceMarkerURL(), TeamUsageSyncService.taskActivityMarkerURL()].compactMap {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        let activity = (dates + [DotTokenUsageObserver.latestActivity(), ToolHumanActivityCollector().latestLogChange()].compactMap { $0 }).max()
        guard TeamSyncSchedule.shouldSync(now: Date(), lastSyncAt: lastTeamSyncAt, lastActivityAt: activity, activeInterval: Defaults.teamSyncRefreshSeconds) else { return }
        syncTeamData()
    }

    @objc private func teamRankingTimerFired() {
        guard statusBar.isPopoverShown else { return }
        refreshTeamRanking()
    }

    @objc private func presenceTimerFired() {
        syncPresence()
    }

    @objc private func teamSyncWatchdogTimerFired() {
        guard isTeamSyncing,
              let startedAt = teamSyncStartedAt,
              Date().timeIntervalSince(startedAt) >= 150 else { return }
        AppDelegate.appendTeamSyncLog("sync watchdog: team sync exceeded 150 seconds; cancelling stalled sync")
        teamSyncTask?.cancel()
        teamSyncTask = nil
        teamSyncRunID += 1
        isTeamSyncing = false
        teamSyncStartedAt = nil
        if pendingManualDiagnosticReport {
            pendingManualDiagnosticReport = false
            statusBar.setDiagnosticUploadState(.failed)
        }
        if let configuration = teamSyncConfiguration {
            let service = TeamUsageSyncService(configuration: configuration)
            statusBar.setTeamSyncDetail("同步超时，稍后自动重试", websiteURL: service.websiteURL)
        }
    }

    private func syncPresence() {
        guard let configuration = teamSyncConfiguration, !isPresenceSyncing else { return }
        isPresenceSyncing = true
        let markerURL = TeamUsageSyncService.presenceMarkerURL()
        let lastActiveAt = (try? markerURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let taskMarkerURL = TeamUsageSyncService.taskActivityMarkerURL()
        let taskActiveAt = (try? taskMarkerURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let service = TeamUsageSyncService(configuration: configuration)
        Task { [weak self] in
            do {
                _ = try await service.syncPresence(lastActiveAt: lastActiveAt, taskActiveAt: taskActiveAt)
                self?.isPresenceSyncing = false
                self?.presenceFailureLogged = false
                if self?.statusBar.isPopoverShown == true, let activity = try? await service.fetchActivity(), let self {
                    self.rankingCache = self.rankingCache.mapValues { activity.applying(to: $0) }
                    if let ranking = self.rankingCache[self.selectedRankingRange] {
                        self.applyRanking(ranking, configuration: configuration, service: service)
                    }
                }
            } catch {
                self?.isPresenceSyncing = false
                if self?.presenceFailureLogged == false {
                    AppDelegate.appendTeamSyncLog("presence sync failed: code=\(CollectorHealthReport.sanitizedSyncErrorCode(for: error))")
                    self?.presenceFailureLogged = true
                }
            }
        }
    }

    private func refreshInspirationUnread() {
        guard let configuration = teamSyncConfiguration else { return }
        let service = TeamUsageSyncService(configuration: configuration)
        Task { [weak self] in
            if let count = try? await service.fetchInspirationUnreadCount() {
                self?.statusBar.setInspirationUnreadCount(count)
            }
        }
    }

    private func syncTeamData() {
        startTeamSync(manualHealthReport: false)
    }

    private func startTeamSync(manualHealthReport: Bool) {
        guard let configuration = teamSyncConfiguration, !isTeamSyncing else { return }
        if !manualHealthReport {
            refreshInspirationUnread()
        }
        teamSyncRunID += 1
        let runID = teamSyncRunID
        isTeamSyncing = true
        teamSyncStartedAt = Date()
        let quota = TeamQuotaReport.from(snapshot: store.read())
        let quotaDiagnostic = latestQuotaDiagnostic
        let service = TeamUsageSyncService(configuration: configuration)
        let requestedRange = selectedRankingRange
        if !manualHealthReport && !isDiagnosticSyncing {
            isDiagnosticSyncing = true
            Task { [weak self] in
                defer { self?.isDiagnosticSyncing = false }
                do {
                    let receipt = try await Task.detached(priority: .utility) {
                        try await service.syncGrindDiagnosticIfNeeded()
                    }.value
                    if let receipt { AppDelegate.appendTeamSyncLog("diagnostic \(receipt.status): \(receipt.reportId) receivedAt=\(receipt.receivedAt)") }
                } catch { AppDelegate.appendTeamSyncLog("diagnostic pending; retry on next sync") }
            }
        }
        if !manualHealthReport {
            statusBar.setTeamSyncDetail("正在同步本机数据…", websiteURL: service.websiteURL)
        }
        teamSyncTask = Task { [weak self] in
            let workTask = Task.detached(priority: manualHealthReport ? .userInitiated : .utility) { () -> TeamRankingSnapshot? in
                _ = try await service.sync(
                    quota: quota,
                    quotaDiagnostic: quotaDiagnostic,
                    manualHealthReport: manualHealthReport
                )
                try Task.checkCancellation()
                if manualHealthReport {
                    return nil
                }
                return try await service.fetchRanking(range: requestedRange.rawValue)
            }
            do {
                let ranking = try await withTaskCancellationHandler {
                    try await workTask.value
                } onCancel: {
                    workTask.cancel()
                }
                guard let self, self.teamSyncRunID == runID else { return }
                self.teamSyncTask = nil
                self.isTeamSyncing = false
                self.teamSyncStartedAt = nil
                self.lastTeamSyncAt = Date()
                if manualHealthReport {
                    self.statusBar.setDiagnosticUploadState(.succeeded)
                    self.statusBar.setTeamSyncDetail("已手动上报诊断", websiteURL: service.websiteURL)
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        if self?.statusBar != nil {
                            self?.statusBar.setDiagnosticUploadState(.idle)
                        }
                    }
                } else if let ranking {
                    self.rankingCache[requestedRange] = ranking
                    self.prefetchAvatars(for: ranking, websiteURL: service.websiteURL)
                    if self.selectedRankingRange == requestedRange {
                        self.applyRanking(ranking, configuration: configuration, service: service, syncDetail: "刚刚同步")
                        self.warmRankingCacheIfNeeded(service: service, configuration: configuration)
                    }
                }
                if self.pendingManualDiagnosticReport {
                    self.pendingManualDiagnosticReport = false
                    self.startTeamSync(manualHealthReport: true)
                }
            } catch {
                guard let self, self.teamSyncRunID == runID else { return }
                self.teamSyncTask = nil
                self.isTeamSyncing = false
                self.teamSyncStartedAt = nil
                if error is CancellationError {
                    if manualHealthReport {
                        self.statusBar.setDiagnosticUploadState(.failed)
                    }
                } else if manualHealthReport {
                    self.statusBar.setDiagnosticUploadState(.failed)
                    AppDelegate.appendTeamSyncLog("manual diagnostic upload failed: code=\(CollectorHealthReport.sanitizedSyncErrorCode(for: error))")
                } else {
                    self.statusBar.setTeamSyncDetail("团队数据同步失败，稍后重试", websiteURL: service.websiteURL)
                    AppDelegate.appendTeamSyncLog("sync failed: code=\(CollectorHealthReport.sanitizedSyncErrorCode(for: error))")
                }
                if self.pendingManualDiagnosticReport {
                    self.pendingManualDiagnosticReport = false
                    self.startTeamSync(manualHealthReport: true)
                }
            }
        }
    }

    private func refreshTeamRanking(range: StatusRankingRange? = nil, force: Bool = false) {
        refreshInspirationUnread()
        guard let configuration = teamSyncConfiguration else { return }
        if !force && (isTeamRankingRefreshing || isTeamSyncing) { return }
        let requestedRange = range ?? selectedRankingRange
        selectedRankingRange = requestedRange
        if let cached = rankingCache[requestedRange] {
            applyRanking(cached, configuration: configuration, service: TeamUsageSyncService(configuration: configuration))
        }
        rankingRequestSequence += 1
        let requestSequence = rankingRequestSequence
        isTeamRankingRefreshing = true
        let service = TeamUsageSyncService(configuration: configuration)
        Task { [weak self] in
            do {
                let ranking = try await Task.detached(priority: .utility) {
                    try await service.fetchRanking(range: requestedRange.rawValue)
                }.value
                guard let self else { return }
                self.rankingCache[requestedRange] = ranking
                self.prefetchAvatars(for: ranking, websiteURL: service.websiteURL)
                guard self.rankingRequestSequence == requestSequence,
                      self.selectedRankingRange == requestedRange else { return }
                self.isTeamRankingRefreshing = false
                self.applyRanking(ranking, configuration: configuration, service: service)
                self.warmRankingCacheIfNeeded(service: service, configuration: configuration)
            } catch {
                guard let self else { return }
                guard self.rankingRequestSequence == requestSequence else { return }
                self.isTeamRankingRefreshing = false
                self.statusBar.setRankingRangeLoading(false)
                AppDelegate.appendTeamSyncLog("ranking refresh failed: code=\(CollectorHealthReport.sanitizedSyncErrorCode(for: error))")
            }
        }
    }

    private func applyRanking(
        _ ranking: TeamRankingSnapshot,
        configuration: TeamSyncConfiguration,
        service: TeamUsageSyncService,
        syncDetail: String? = nil
    ) {
        statusBar.applyTeamRanking(
            ranking,
            websiteURL: service.websiteURL,
            syncDetail: syncDetail,
            currentUserID: configuration.userID,
            highlights: cachedHighlights()
        )
    }

    private func cachedHighlights() -> [String: MemberHighlight] {
        guard let today = rankingCache[.today],
              let week = rankingCache[.week],
              let month = rankingCache[.month] else { return [:] }
        return MemberHighlights.calculate(
            today: today,
            week: week,
            month: month,
            workday: MemberHighlights.workday()
        )
    }

    private func warmRankingCacheIfNeeded(
        service: TeamUsageSyncService,
        configuration: TeamSyncConfiguration
    ) {
        let missing = StatusRankingRange.allCases.filter { rankingCache[$0] == nil }
        guard !missing.isEmpty, !isRankingCacheWarming else { return }
        isRankingCacheWarming = true
        Task { [weak self] in
            let loaded = await withTaskGroup(of: (StatusRankingRange, TeamRankingSnapshot?).self) { group in
                for range in missing {
                    group.addTask {
                        let ranking = try? await service.fetchRanking(range: range.rawValue)
                        return (range, ranking)
                    }
                }
                var result: [(StatusRankingRange, TeamRankingSnapshot)] = []
                for await (range, ranking) in group {
                    if let ranking { result.append((range, ranking)) }
                }
                return result
            }
            guard let self else { return }
            self.isRankingCacheWarming = false
            for (range, ranking) in loaded {
                self.rankingCache[range] = ranking
                self.prefetchAvatars(for: ranking, websiteURL: service.websiteURL)
            }
            guard let current = self.rankingCache[self.selectedRankingRange] else { return }
            self.applyRanking(current, configuration: configuration, service: service)
        }
    }

    private func prefetchAvatars(for ranking: TeamRankingSnapshot, websiteURL: URL) {
        Task.detached(priority: .utility) {
            await PersistentAvatarCachePrefetcher.prefetch(ranking: ranking, websiteURL: websiteURL)
        }
    }

    @objc private func quotaTimerFired() {
        refreshQuotaFromAppServer()
    }

    private func refreshQuotaFromAppServer() {
        guard quotaRefreshCoordinator.beginRefresh() else { return }
        let stateURL = store.stateURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let backgroundStore = StateStore(stateURL: stateURL)
            var lastError: Error?
            let now = Date()
            let localObservation = CodexSessionQuotaCollector(
                stateURL: CodexSessionQuotaCollector.defaultStateURL()
            ).collect(
                codexHome: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex"),
                now: now
            )
            let localIsFresh = localObservation.map {
                CodexSessionQuotaCollector.isFresh($0, now: now)
            } ?? false
            let existing = backgroundStore.read().quota
            let shouldApplyLocal = localObservation.map {
                CodexSessionQuotaCollector.shouldApply($0, over: existing, now: now)
            } ?? false

            if let localObservation, shouldApplyLocal {
                _ = try? backgroundStore.updateQuota(
                    weeklyPercent: localObservation.weeklyRemainingPercent,
                    weeklyResetsAt: localObservation.weeklyResetsAt,
                    fiveHourPercent: localObservation.fiveHourRemainingPercent,
                    fiveHourResetsAt: localObservation.fiveHourResetsAt,
                    creditBalance: localObservation.creditBalance,
                    primaryWindow: localObservation.primaryWindow,
                    source: CodexSessionQuotaCollector.source,
                    limitID: CodexSessionQuotaCollector.primaryLimitID,
                    planType: existing?.planType,
                    now: localObservation.observedAt
                )
            } else if localIsFresh {
                // The local event already matches the stored quota; avoid a
                // slower duplicate app-server query.
            } else {
                do {
                    let transport = ProcessCodexAppServerTransport(initializeTimeout: 50, rateLimitsTimeout: 20)
                    let collector = CodexAppServerQuotaCollector(
                        transport: transport,
                        retryPolicy: CodexAppServerRetryPolicy(retries: 0)
                    )
                    _ = try collector.fetchAndUpdate(store: backgroundStore)
                } catch {
                    lastError = error
                }
            }

            let snapshot = backgroundStore.read()
            DispatchQueue.main.async {
                self?.handleQuotaRefreshCompletion(snapshot: snapshot, error: lastError)
            }
        }
    }

    private func handleQuotaRefreshCompletion(snapshot: StateSnapshot, error: Error?) {
        quotaRefreshCoordinator.endRefresh(success: error == nil)
        let verifiedQuota = TeamQuotaReport.from(snapshot: snapshot)
        let errorCode: String? = {
            if let quotaError = error as? CodexAppServerQuotaError { return quotaError.summaryKey }
            if error != nil { return "unknown" }
            if verifiedQuota == nil { return "no_verified_quota" }
            return nil
        }()
        let diagnosticStatus: String
        if verifiedQuota == nil {
            diagnosticStatus = "unavailable"
        } else if error != nil {
            diagnosticStatus = "stale"
        } else {
            diagnosticStatus = "available"
        }
        latestQuotaDiagnostic = TeamQuotaDiagnostic(
            status: diagnosticStatus,
            checkedAt: Date(),
            source: verifiedQuota?.source,
            errorCode: errorCode
        )
        currentSnapshot = snapshot
        statusBar.apply(snapshot: currentSnapshot)
        if let error, let line = quotaRefreshCoordinator.failureLogLine(error: error) {
            AppDelegate.appendQuotaLog(line)
        }
    }

    private nonisolated static func appendQuotaLog(_ line: String) {
        let url = StateStore.defaultSupportDirectory().appendingPathComponent("quota-mxp.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        BoundedLog.append("\(timestamp) \(line)\n", to: url)
    }

    private nonisolated static func appendTeamSyncLog(_ line: String) {
        let url = StateStore.defaultSupportDirectory().appendingPathComponent("team-sync.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        BoundedLog.append("\(timestamp) \(line)\n", to: url)
    }

    private nonisolated static func ensureUpdaterSchedule() {
        guard let executable = Bundle.main.executableURL else { return }
        let result = UpdaterScheduleRepair.check(runningExecutable: executable)
        if result != .healthy && result != .notInstalled && result != .deferred {
            appendTeamSyncLog("updater schedule: \(result.rawValue)")
        }
    }

    func statusBarDidSelectRankingRange(_ range: StatusRankingRange) {
        selectedRankingRange = range
        refreshTeamRanking(range: range, force: true)
    }

    func statusBarDidRequestDiagnosticReport() {
        guard teamSyncConfiguration != nil else {
            statusBar.setDiagnosticUploadState(.failed)
            return
        }
        statusBar.setDiagnosticUploadState(.uploading)
        if isTeamSyncing {
            pendingManualDiagnosticReport = true
            return
        }
        startTeamSync(manualHealthReport: true)
    }

    func statusBarDidRequestQuit() {
        teamSyncTask?.cancel()
        updaterRepairTimer?.cancel()
        quotaTimer?.invalidate()
        teamSyncTimer?.invalidate()
        teamRankingTimer?.invalidate()
        presenceTimer?.invalidate()
        teamSyncWatchdogTimer?.invalidate()
        externalAlertTimer?.invalidate()
        NSApp.terminate(nil)
    }
}
