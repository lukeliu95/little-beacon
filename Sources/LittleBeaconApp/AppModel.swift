import AppKit
import Combine
import Foundation
import LittleBeaconCore

/// A dismissible, on-screen alert shown to the child — for rule warnings/enforcement, the
/// 25-minute break reminder, and the soft daily-usage nudge. Distinct from `warningMessage`,
/// which stays as a small inline banner that other code (the menu bar) already reads.
struct ChildAlert: Identifiable, Equatable {
    enum Tone: Equatable {
        /// Rule violation warnings and enforcement — the child is doing something not allowed.
        case warning
        /// Break reminders and usage nudges — informational, not scary.
        case gentle
    }

    let id = UUID()
    let title: String
    let message: String
    let tone: Tone
    /// Set when this alert may offer the child's own "再玩 5 分钟".
    var extensionCategory: ActivityCategory?
    var offersRequest = false
}

/// "7月22日 16:00" — when a scheduled temporary window begins. Shared by the child
/// request form/list, the parent request list, and the new-request notification.
func temporaryStartText(_ startsAt: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "M月d日 HH:mm"
    return formatter.string(from: startsAt)
}

/// "7月22日 16:00–16:30" — the full requested window (start + duration).
func temporaryWindowText(startsAt: Date, durationMinutes: Int) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "HH:mm"
    let endsAt = startsAt.addingTimeInterval(TimeInterval(durationMinutes * 60))
    return "\(temporaryStartText(startsAt))–\(formatter.string(from: endsAt))"
}

func shouldRunPomodoroRefreshHeartbeat(for phase: PomodoroBreakPhase) -> Bool {
    phase.isActiveBreak
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var snapshot: LocalSnapshot
    @Published private(set) var currentActivity = ClassifiedActivity(observation: .idle, category: .idle)
    @Published var warningMessage: String?
    @Published var activeAlert: ChildAlert? {
        didSet { presentActiveAlert() }
    }
    @Published var connectionMessage = "本地模式"
    @Published var pairingCode: String?
    @Published var pairingCodeExpiresAt: Date?
    @Published var isBusy = false
    @Published var lastError: String?
    @Published var autoStartMessage = ""
    @Published private(set) var autoRecoveryState: AutoRecoveryState = .missing
    @Published private(set) var viewingDistanceStatusMessage = "坐姿距离提醒未开启"
    @Published private(set) var isViewingDistanceBusy = false
    @Published private(set) var pomodoroBreakPhase: PomodoroBreakPhase = .counting(activeSeconds: 0, idleSeconds: 0)
    @Published private(set) var endingCountdown: EndingCountdown?
    /// Asks the window layer to bring the child's main window forward.
    @Published var mainWindowRequest = 0

    private let store = LocalStore()
    private let classifier = ActivityClassifier()
    private let evaluator = RuleEvaluator()
    private let activityMonitor = ActivityMonitor()
    private let viewingDistanceMonitor = ViewingDistanceMonitor()
    private let alertPanel = ChildAlertPanelController()
    private let toast = ChildToastController()
    private let dimmer = ScreenDimController()
    private let reminderShield = ReminderShieldController()
    private let speech = SpeechService()
    private let presence = ApplicationPresenceController()
    private var violationMachine = ViolationMachine()
    private var pomodoroTimer = PomodoroTimer()
    private var pomodoroBreakCoordinator: PomodoroBreakCoordinator?
    private var pomodoroModeAtLastTick: PomodoroMode = .gentle
    private var monitorTimer: Timer?
    private var syncTimer: Timer?
    private var syncPacer = SyncPacer()
    private let sleepWatcher = SystemSleepWatcher()
    /// Until then the child reports "not in use" whatever is in front: the Mac is about to sleep or
    /// the app to quit. A minute is plenty, and a cancelled logout must not leave it stuck.
    private var departingUntil: Date?
    /// The silence the parent was already told about, so one stop is announced once.
    private var announcedSilenceSince: Date?
    private var windowObservers: [NSObjectProtocol] = []
    /// Set by the parent's menu-bar panel while it is open; the main window is checked directly.
    var isParentPanelOpen = false {
        didSet { if isParentPanelOpen && !oldValue { syncIfDue() } }
    }
    private var pomodoroRefreshTimer: Timer?
    private var activeEventID: UUID?
    private var lastTick = Date()
    private var nextViewingDistanceCheckAt = Date.distantPast
    private var viewingDistanceWarningStage = 0
    private var backgroundLaunchIsPending = true
    private var remoteLockGuard = RemoteLockGuard()
    /// Targets being closed right now, so a lock does not start over on an app already quitting.
    private var remoteTargetsClosing: Set<RemoteTarget> = []
    private var remoteCommandWatch: Task<Void, Never>?

    init() {
        snapshot = store.load()
        snapshot.remoteControl.resumeAfterRestart()
        pomodoroModeAtLastTick = SupervisionPlan(rules: snapshot.rules, at: Date()).pomodoroMode
        ApplicationTerminationGate.shared.persistBeforeApprovedQuit = { [weak self] in self?.persist() }
        sleepWatcher.willSleep = { [weak self] allowSleep in
            Task { @MainActor in
                await self?.announceDeparture()
                allowSleep()
            }
        }
        sleepWatcher.didWake = { [weak self] in self?.departingUntil = nil }
        applyPresence()
        configurePomodoroCoordinator()
        NotificationService.requestAuthorization()
        autoStartMessage = AutoStartManager.registerIfPossible()
        autoRecoveryState = readAutoRecoveryState()
        refreshViewingDistanceStatus()
        startServices()
    }

    var role: DeviceRole { snapshot.role }
    var rules: RuleSet { snapshot.rules }
    var hasViewingDistanceCalibration: Bool { snapshot.viewingDistanceCalibration != nil }
    var activeGrants: [TemporaryGrant] { snapshot.temporaryGrants + snapshot.extensionGrants }

    var menuBarCountdownClock: String? {
        guard let endingCountdown else { return nil }
        return String(format: "%d:%02d", endingCountdown.remainingSeconds / 60, endingCountdown.remainingSeconds % 60)
    }

    /// Shown beside the lamp in the menu bar during the last stretch.
    var menuBarCountdownText: String? {
        guard let endingCountdown, let menuBarCountdownClock else { return nil }
        return "\(endingCountdown.category.displayName) \(menuBarCountdownClock)"
    }

    /// The category the child may extend right now, only during finishing time.
    var extensionCategory: ActivityCategory? {
        guard let endingCountdown, endingCountdown.isFinishing,
              extensionsLeft(for: endingCountdown.category) > 0 else { return nil }
        return endingCountdown.category
    }

    func extensionsLeft(for category: ActivityCategory) -> Int {
        let strategy = snapshot.endingMachine.strategy(for: category) ?? snapshot.rules.defaultReminderStrategy
        return snapshot.extensionLedger.remaining(
            limit: strategy.plan.dailyExtensions,
            dayKey: snapshot.dailyUsage.dayKey
        )
    }
    var events: [ViolationEvent] { snapshot.events.sorted { $0.startedAt > $1.startedAt } }
    var requests: [TemporaryRequest] { snapshot.requests.sorted { $0.createdAt > $1.createdAt } }
    var pendingRequests: [TemporaryRequest] { requests.filter { $0.status == .pending } }
    var currentStatus: DeviceStatus {
        var status = snapshot.currentStatus
        if Date().timeIntervalSince(status.lastSeenAt) > SyncPace.onlineGrace(for: status.category) {
            status.isOnline = false
        }
        return status
    }
    var hasRemoteConfiguration: Bool {
        !snapshot.apiBaseURL.isEmpty && KeychainStore.read(role: snapshot.role) != nil
    }
    var remoteCommands: [RemoteCommand] { snapshot.remoteCommands.sorted { $0.createdAt > $1.createdAt } }

    /// Lines the child reads about closes on their way and locks in force.
    var remoteNotices: [String] {
        let now = Date()
        let closing = snapshot.remoteControl.active
            .filter(\.wasOpenWhenReceived)
            .map { "家长要求关闭\($0.target.displayName)，记得存档" }
        let locked = RemoteTarget.allCases.compactMap { target in
            snapshot.remoteControl.lockEnd(for: target, at: now).map {
                "\(target.displayName)已被家长锁定，\(remoteLockEndText($0, timeZoneIdentifier: snapshot.rules.timeZoneIdentifier))"
            }
        }
        return closing + locked
    }

    func configure(role: DeviceRole) {
        guard pomodoroBreakCoordinator?.isActiveBreak != true else {
            lastError = "强制休息进行中，完成休息后才能改变这台 Mac 的角色。"
            return
        }
        snapshot.role = role
        persist()
        applyPresence()
        configurePomodoroCoordinator()
        startServices()
    }

    /// True once per launch, for the window SwiftUI opens by itself on a paired child Mac.
    func consumeBackgroundLaunch() -> Bool {
        defer { backgroundLaunchIsPending = false }
        return backgroundLaunchIsPending
            && runsInBackground(role: snapshot.role, isPaired: snapshot.householdID != nil)
    }

    func resetConfiguration() {
        guard pomodoroBreakCoordinator?.isActiveBreak != true else {
            lastError = "强制休息进行中，完成休息并关闭提示后才能重新设置这台 Mac。"
            return
        }
        monitorTimer?.invalidate()
        syncTimer?.invalidate()
        pomodoroRefreshTimer?.invalidate()
        KeychainStore.delete(role: snapshot.role)
        snapshot = LocalSnapshot()
        violationMachine = ViolationMachine()
        pomodoroTimer = PomodoroTimer()
        try? pomodoroBreakCoordinator?.resetCounting()
        ApplicationTerminationGate.shared.setBreakActive(false)
        nextViewingDistanceCheckAt = .distantPast
        viewingDistanceWarningStage = 0
        warningMessage = nil
        activeAlert = nil
        connectionMessage = "本地模式"
        pairingCode = nil
        refreshViewingDistanceStatus()
        persist()
        applyPresence()
    }

    func updateAPIBaseURL(_ value: String) {
        snapshot.apiBaseURL = value.trimmingCharacters(in: .whitespacesAndNewlines)
        persist()
    }

    func bootstrapParent(baseURL: String, setupKey: String) async {
        await performRemoteAction {
            let client = try APIClient(baseURL: baseURL)
            let response = try await client.bootstrap(setupKey: setupKey, deviceName: self.snapshot.deviceName)
            try KeychainStore.save(token: response.token, role: .parent)
            self.snapshot.apiBaseURL = baseURL
            self.snapshot.householdID = response.householdID
            self.persist()
            self.connectionMessage = "家长端已连接"
            await self.syncNow()
        }
    }

    func pairChild(baseURL: String, code: String) async {
        await performRemoteAction {
            let client = try APIClient(baseURL: baseURL)
            let response = try await client.pair(code: code, deviceName: self.snapshot.deviceName)
            try KeychainStore.save(token: response.token, role: .child)
            self.snapshot.apiBaseURL = baseURL
            self.snapshot.householdID = response.householdID
            self.snapshot.deviceID = response.deviceID
            self.persist()
            self.applyPresence()
            NSApp.activate(ignoringOtherApps: true)
            self.connectionMessage = "孩子端已配对"
            await self.syncNow()
        }
    }

    func generatePairingCode() async {
        await performRemoteAction {
            let client = try self.authenticatedClient()
            let response = try await client.createPairingCode()
            self.pairingCode = response.code
            self.pairingCodeExpiresAt = response.expiresAt
        }
    }

    /// Runs a sync only when this tick is due one; see `SyncPace`.
    func syncIfDue(at now: Date = Date()) {
        guard snapshot.role != .unconfigured else { return }
        let busy = isSomebodyThere
        guard syncPacer.shouldSync(
            busy: busy,
            idleInterval: SyncPace.idleInterval(for: snapshot.role, childStatus: snapshot.currentStatus, at: now),
            at: now
        ) else { return }
        Task { await syncNow() }
    }

    /// A parent bringing the window into view gets fresh data at once.
    private func observeParentWindows() {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard snapshot.role == .parent else { return }
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSApplication.didBecomeActiveNotification,
        ]
        windowObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncIfDue() }
            }
        }
    }

    /// A child at the Mac, or a parent looking at the window. Work still on its way (a remote close,
    /// a break, a child's request) keeps the fast beat so it is not left waiting. Queued events need
    /// no rule of their own: they arise while the child is busy, and leaving syncs once at once.
    private var isSomebodyThere: Bool {
        switch snapshot.role {
        case .child:
            return currentActivity.category != .idle
                || isBreakActive
                || !snapshot.remoteControl.active.isEmpty
                || snapshot.requests.contains { $0.status == .pending }
        case .parent:
            let windowInSight = CGDisplayIsAsleep(CGMainDisplayID()) == 0 && NSApp.windows.contains {
                $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
            }
            let commandUnderway = snapshot.remoteCommands.contains {
                $0.status == .pending || $0.status == .received
            }
            return windowInSight || isParentPanelOpen || commandUnderway
        case .unconfigured:
            return false
        }
    }

    func syncNow() async {
        syncPacer.recordSync(at: Date())
        guard hasRemoteConfiguration else {
            connectionMessage = "本地模式（尚未连接服务器）"
            return
        }
        do {
            let client = try authenticatedClient()
            switch snapshot.role {
            case .parent:
                let oldEventIDs = Set(snapshot.events.map(\.id))
                let oldRequestIDs = Set(snapshot.requests.map(\.id))
                let response = try await client.fetchParentSync()
                snapshot.rules = snapshot.rules.acceptingRemote(response.rules)
                snapshot.events = response.events
                snapshot.requests = response.requests
                if let status = response.status { snapshot.currentStatus = status }
                announceUnexpectedSilence()
                announceEndedCommands(in: response.commands)
                snapshot.remoteCommands = response.commands
                for event in response.events where !oldEventIDs.contains(event.id) {
                    NotificationService.post(
                        title: event.isExtensionRecord ? "孩子加了一点时间" : "小灯塔发现违规活动",
                        body: event.isExtensionRecord
                            ? event.parentTitle
                            : "\(event.category.displayName) · \(event.appName)"
                    )
                }
                for request in response.requests
                    where request.status == .pending && !oldRequestIDs.contains(request.id) {
                    var body = "申请 \(request.category.displayName) \(request.durationMinutes) 分钟"
                    if let startsAt = request.startsAt {
                        body += " · \(temporaryWindowText(startsAt: startsAt, durationMinutes: request.durationMinutes))"
                    }
                    NotificationService.post(title: "新的临时使用申请", body: body)
                }
            case .child:
                let response = try await client.fetchChildSync()
                snapshot.rules = snapshot.rules.acceptingRemote(response.rules)
                applyQuitPolicy()
                snapshot.temporaryGrants = response.grants
                snapshot.requests = response.requests
                snapshot.lastRulesSyncAt = Date()
                refreshViewingDistanceStatus()
                snapshot.prune()
                receiveRemoteCommands(response.commands)
                persist()
                try await client.updateStatus(statusToReport())
                try await flushRemoteReports(client: client)
                try await flushPendingEvents(client: client)
            case .unconfigured:
                break
            }
            snapshot.prune()
            persist()
            connectionMessage = "已同步 · \(Date().formatted(date: .omitted, time: .shortened))"
            lastError = nil
        } catch {
            connectionMessage = "离线，稍后重试"
            lastError = error.localizedDescription
        }
    }

    // MARK: Planned and unplanned exits

    /// What the child tells the server: "not in use" while the Mac is on its way to sleep or the app
    /// is quitting, so the last word the parent hears is not "playing a game".
    private func statusToReport(at now: Date = Date()) -> DeviceStatus {
        var status = snapshot.currentStatus
        if let departingUntil, now < departingUntil {
            status.category = .idle
            status.lastSeenAt = now
        }
        return status
    }

    /// Sleep, logout, shutdown and a quit with the exit password come through here. Gives up after a
    /// few seconds, so a Mac without a network still sleeps and quits promptly.
    func announceDeparture() async {
        guard snapshot.role == .child, snapshot.householdID != nil, hasRemoteConfiguration else { return }
        departingUntil = Date().addingTimeInterval(60)
        guard let client = try? authenticatedClient() else { return }
        let status = statusToReport()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await client.updateStatus(status) }
            group.addTask { try? await Task.sleep(for: .seconds(4)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// The child was last seen using the Mac and has said nothing for minutes (`ChildSilence`).
    private func announceUnexpectedSilence(at now: Date = Date()) {
        let status = snapshot.currentStatus
        guard ChildSilence.isUnexpected(status, at: now), announcedSilenceSince != status.lastSeenAt else { return }
        announcedSilenceSince = status.lastSeenAt
        let minutes = Int(now.timeIntervalSince(status.lastSeenAt) / 60)
        NotificationService.post(
            title: "孩子的 Mac 断了联系",
            body: "孩子正在用 Mac 时，小灯塔已经 \(minutes) 分钟没有消息。可能被关掉了，也可能是断网或没电。",
            identifier: "child-silence"
        )
    }

    // MARK: Remote close, parent side

    func sendRemoteClose(_ target: RemoteTarget, lock: RemoteLockOption) async {
        await sendRemoteCommand(kind: .close, target: target, lock: lock)
    }

    func sendRemoteUnlock(_ target: RemoteTarget) async {
        await sendRemoteCommand(kind: .unlock, target: target, lock: .noLock)
    }

    /// The close found no game, but the parent knows better: remember the app, then close again.
    func closeAsGame(_ app: RemoteFrontApp, lock: RemoteLockOption) async {
        let normalized = app.bundleIdentifier.lowercased()
        snapshot.rules.overrides.removeAll { $0.target == .bundleIdentifier && $0.value == normalized }
        snapshot.rules.overrides.append(
            ClassificationOverride(target: .bundleIdentifier, value: normalized, category: .game)
        )
        snapshot.rules.revision += 1
        persist()
        // The child reads the rule and the command from one sync, so the rule must land first.
        await uploadRulesIfPossible(snapshot.rules)
        await sendRemoteClose(.game, lock: lock)
    }

    private func sendRemoteCommand(kind: RemoteCommandKind, target: RemoteTarget, lock: RemoteLockOption) async {
        await performRemoteAction {
            let command = try await self.authenticatedClient().createRemoteCommand(kind: kind, target: target, lock: lock)
            self.snapshot.remoteCommands.removeAll { $0.id == command.id }
            self.snapshot.remoteCommands.append(command)
            self.persist()
            self.watchRemoteCommands()
        }
    }

    /// Checks every five seconds until the child has answered. The ordinary 30-second sync would
    /// leave the parent looking at "已发出" long after the game has gone.
    private func watchRemoteCommands() {
        remoteCommandWatch?.cancel()
        remoteCommandWatch = Task { [weak self] in
            for _ in 0..<36 {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                await self.syncNow()
                let now = Date()
                guard self.snapshot.remoteCommands.contains(where: { $0.isInFlight(at: now) }) else { return }
            }
        }
    }

    private func announceEndedCommands(in commands: [RemoteCommand]) {
        let now = Date()
        for old in snapshot.remoteCommands where old.isInFlight(at: now) {
            guard let new = commands.first(where: { $0.id == old.id }), new.hasEnded(at: now) else { continue }
            NotificationService.post(title: new.parentTitle, body: new.parentOutcome(at: now))
        }
    }

    // MARK: Remote close, child side

    private var familyCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: snapshot.rules.timeZoneIdentifier) ?? .current
        return calendar
    }

    private var isBreakActive: Bool { pomodoroBreakCoordinator?.isActiveBreak == true }

    private func lockEndText(_ endsAt: Date) -> String {
        remoteLockEndText(endsAt, timeZoneIdentifier: snapshot.rules.timeZoneIdentifier)
    }

    private func receiveRemoteCommands(_ commands: [RemoteCommand], now: Date = Date()) {
        guard !commands.isEmpty else { return }
        let overrides = snapshot.rules.overrides
        let events = snapshot.remoteControl.receive(
            commands,
            openState: { activityMonitor.openState(of: $0, classifier: classifier, overrides: overrides) },
            at: now
        )
        for event in events where !isBreakActive {
            switch event {
            case let .closing(target, lock):
                let message = ReminderMessage.remoteClosing(target, lock: lock)
                presentAlert(title: message.title, message: message.body, tone: .warning)
            case let .unlocked(target):
                toast.show(.remoteUnlocked(target))
            }
        }
        startDueRemoteCloses(at: now)
    }

    private func startDueRemoteCloses(at now: Date) {
        for close in snapshot.remoteControl.startDueCloses(at: now) {
            Task { await runRemoteClose(close) }
        }
    }

    private func runRemoteClose(_ close: ActiveRemoteClose) async {
        remoteTargetsClosing.insert(close.target)
        let result = await activityMonitor.close(close.target, classifier: classifier, overrides: snapshot.rules.overrides)
        remoteTargetsClosing.remove(close.target)
        let foundNothing = result.closed.isEmpty && result.failed.isEmpty
        let frontApp = close.target == .game && foundNothing && !close.wasOpenWhenReceived
            ? activityMonitor.frontmostApp(classifier: classifier) : nil
        let report = snapshot.remoteControl.finish(
            close.id,
            closed: result.closed,
            failed: result.failed,
            frontApp: frontApp,
            at: Date(),
            calendar: familyCalendar
        )
        persist()
        if !isBreakActive, report?.outcome == .closed || report?.outcome == .closedByChild {
            let message = ReminderMessage.remoteClosed(close.target, lockEnd: report?.lockEndsAt.map(lockEndText))
            presentAlert(title: message.title, message: message.body, tone: .gentle)
        }
        if let client = try? authenticatedClient() {
            try? await flushRemoteReports(client: client)
        }
    }

    private func applyRemoteLock(_ action: RemoteLockAction, now: Date) {
        switch action {
        case let .warn(target):
            guard let endsAt = snapshot.remoteControl.lockEnd(for: target, at: now) else { return }
            let message = ReminderMessage.remoteLocked(target, lockEnd: lockEndText(endsAt))
            presentAlert(title: message.title, message: message.body, tone: .warning)
        case let .close(target):
            // The lock may have been lifted during the few seconds of warning.
            guard snapshot.remoteControl.lockEnd(for: target, at: now) != nil else { return }
            remoteTargetsClosing.insert(target)
            Task {
                _ = await activityMonitor.close(target, classifier: classifier, overrides: snapshot.rules.overrides)
                remoteTargetsClosing.remove(target)
            }
        }
    }

    private func flushRemoteReports(client: APIClient) async throws {
        for report in snapshot.remoteControl.reports {
            do {
                try await client.reportRemoteCommand(report)
            } catch APIError.server(status: 400, message: _) {
                // The server will never take this one; retrying would hold back every report after it.
            }
            snapshot.remoteControl.clearReport(report)
            persist()
        }
    }

    func setSchedule(_ schedule: DaySchedule, category: ActivityCategory, weekday: Int) {
        snapshot.rules.setSchedule(schedule, for: category, weekday: weekday)
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func setDefaultReminderStrategy(_ strategy: ReminderStrategy) {
        snapshot.rules.defaultReminderStrategy = strategy
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func copySchedule(category: ActivityCategory, from weekday: Int, to weekdays: [Int]) {
        snapshot.rules.copySchedule(for: category, from: weekday, to: weekdays)
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func addOverride(target: OverrideTarget, value: String, category: ActivityCategory) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        snapshot.rules.overrides.removeAll { $0.target == target && $0.value == normalized }
        snapshot.rules.overrides.append(
            ClassificationOverride(target: target, value: normalized, category: category)
        )
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func removeOverride(id: UUID) {
        snapshot.rules.overrides.removeAll { $0.id == id }
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func setPomodoroMode(_ mode: PomodoroMode) {
        snapshot.rules.pomodoroMode = mode
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func setSchoolQuietHours(_ quietHours: QuietHours) {
        guard quietHours.isValid, quietHours != snapshot.rules.schoolQuietHours else { return }
        snapshot.rules.schoolQuietHours = quietHours
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    /// `nil` clears the password, which leaves a paired child Mac with no way to quit.
    @discardableResult
    func setChildExitPassword(_ password: String?) -> Bool {
        let hashed: ExitPassword?
        if let password {
            guard let made = ExitPassword.make(from: password) else { return false }
            hashed = made
        } else {
            hashed = nil
        }
        snapshot.rules.childExitPassword = hashed
        commitRuleChange()
        return true
    }

    @discardableResult
    func addStudySession(startsAt: Date, endsAt: Date) -> Bool {
        let now = Date()
        guard let sessions = studySessions(
            snapshot.rules.studySessions,
            adding: StudySession(startsAt: startsAt, endsAt: endsAt),
            at: now
        ) else { return false }
        snapshot.rules.studySessions = sessions
        commitRuleChange()
        return true
    }

    /// Removes a session that has not started, or ends the one running now.
    func endStudySession(id: UUID) {
        let now = Date()
        var sessions = snapshot.rules.studySessions.filter { $0.isValid && $0.endsAt > now }
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions[index].startsAt <= now {
            sessions[index].endsAt = now
        } else {
            sessions.remove(at: index)
        }
        snapshot.rules.studySessions = sessions.filter { $0.endsAt > now || $0.id == id }
        commitRuleChange()
    }

    private func commitRuleChange() {
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func setDailyUsageThresholdSeconds(_ seconds: Int?) {
        snapshot.rules.dailyUsageThresholdSeconds = seconds
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func setViewingDistanceEnabled(_ enabled: Bool) {
        snapshot.rules.viewingDistancePolicy.enabled = enabled
        snapshot.rules.revision += 1
        refreshViewingDistanceStatus()
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func setViewingDistanceCheckIntervalMinutes(_ minutes: Int) {
        snapshot.rules.viewingDistancePolicy.checkIntervalMinutes = min(60, max(5, minutes))
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func setViewingDistanceMinimumCentimeters(_ centimeters: Int) {
        snapshot.rules.viewingDistancePolicy.minimumDistanceCentimeters = min(80, max(30, centimeters))
        snapshot.rules.revision += 1
        persist()
        let rulesToUpload = snapshot.rules
        Task { await uploadRulesIfPossible(rulesToUpload) }
    }

    func calibrateViewingDistance() async {
        guard role == .child, snapshot.rules.viewingDistancePolicy.enabled else { return }
        guard !isViewingDistanceBusy else { return }
        isViewingDistanceBusy = true
        viewingDistanceStatusMessage = "正在申请摄像头权限…"
        defer { isViewingDistanceBusy = false }

        let permission = await ViewingDistanceMonitor.requestPermission()
        guard permission == .authorized else {
            refreshViewingDistanceStatus()
            return
        }

        viewingDistanceStatusMessage = "正在校准，请坐在设定距离并正对屏幕…"
        do {
            let policy = snapshot.rules.viewingDistancePolicy
            snapshot.viewingDistanceCalibration = try await viewingDistanceMonitor.calibrate(
                referenceDistanceCentimeters: policy.minimumDistanceCentimeters
            )
            viewingDistanceWarningStage = 0
            nextViewingDistanceCheckAt = Date().addingTimeInterval(
                TimeInterval(policy.checkIntervalMinutes * 60)
            )
            persist()
            viewingDistanceStatusMessage = "校准完成；之后只会短暂检查，不保存画面。"
            lastError = nil
        } catch {
            viewingDistanceStatusMessage = "校准没有完成"
            lastError = error.localizedDescription
        }
    }

    /// The child's own "再玩 5 分钟". It needs no approval, is limited per day, and the parent
    /// sees it as an event.
    func useExtension(category: ActivityCategory) {
        guard extensionsLeft(for: category) > 0 else { return }
        let now = Date()
        snapshot.extensionLedger.record(dayKey: snapshot.dailyUsage.dayKey)
        snapshot.extensionGrants.append(TemporaryGrant(
            category: category,
            startsAt: now,
            endsAt: now.addingTimeInterval(TimeInterval(ReminderStrategy.extensionMinutes * 60))
        ))
        let record = ViolationEvent.extensionRecord(category: category, at: now)
        snapshot.events.append(record)
        snapshot.pendingEventIDs.insert(record.id)
        activeAlert = nil
        toast.hide()
        dimmer.hide()
        persist()
    }

    func requestTemporaryUse(category: ActivityCategory, durationMinutes: Int, startsAt: Date? = nil) {
        guard [15, 30, 60].contains(durationMinutes) else { return }
        // A scheduled time that has already passed degrades to an immediate request.
        let effectiveStartsAt = startsAt.flatMap { $0 > Date() ? $0 : nil }
        let request = TemporaryRequest(
            category: category,
            durationMinutes: durationMinutes,
            startsAt: effectiveStartsAt
        )
        snapshot.requests.append(request)
        persist()
        Task {
            guard hasRemoteConfiguration else { return }
            do {
                try await authenticatedClient().createRequest(request)
                await syncNow()
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    func resolveRequest(_ request: TemporaryRequest, approved: Bool) {
        guard let index = snapshot.requests.firstIndex(where: { $0.id == request.id }) else { return }
        snapshot.requests[index].status = approved ? .approved : .denied
        snapshot.requests[index].resolvedAt = Date()
        if approved && !hasRemoteConfiguration {
            // A scheduled request grants its requested window; an immediate one starts now.
            let grantStart = request.startsAt ?? Date()
            snapshot.temporaryGrants.append(
                TemporaryGrant(
                    category: request.category,
                    startsAt: grantStart,
                    endsAt: grantStart.addingTimeInterval(TimeInterval(request.durationMinutes * 60))
                )
            )
        }
        persist()
        Task {
            guard hasRemoteConfiguration else { return }
            do {
                if let grant = try await authenticatedClient().resolveRequest(id: request.id, approved: approved) {
                    snapshot.temporaryGrants.append(grant)
                }
                await syncNow()
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    private func startServices() {
        monitorTimer?.invalidate()
        syncTimer?.invalidate()
        updatePomodoroRefreshHeartbeat(for: pomodoroBreakPhase)
        guard snapshot.role != .unconfigured else { return }

        if snapshot.role == .child && snapshot.monitoringEnabled {
            lastTick = Date()
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.monitorTick() }
            }
            monitorTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.restartIntoInstalledBuildIfNeeded()
                self?.handOverToAutoRecoveryIfNeeded()
                self?.syncIfDue()
            }
        }
        syncTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        observeParentWindows()
        Task { await syncNow() }
    }

    /// A paired child copy that launchd does not manage would stay down once killed, so it asks
    /// launchd to start its own copy, which then replaces this one.
    private func handOverToAutoRecoveryIfNeeded() {
        guard snapshot.role == .child, snapshot.householdID != nil, !isBreakActive else { return }
        persist()
        LaunchAgentControl.handOverIfNeeded(state: autoRecoveryState)
    }

    /// After an update launchd may have restarted the old binary before the new bundle landed.
    /// Quitting lets launchd start the new one; a break in progress finishes first.
    private func restartIntoInstalledBuildIfNeeded() {
        autoRecoveryState = readAutoRecoveryState()
        guard autoRecoveryState == .active,
              isManagedByLaunchAgent(),
              !isBreakActive,
              shouldRestartIntoInstalledBuild(
                running: Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
                installed: installedBuildNumber()
              ) else { return }
        persist()
        exit(0)
    }

    private func updatePomodoroRefreshHeartbeat(for phase: PomodoroBreakPhase) {
        pomodoroRefreshTimer?.invalidate()
        pomodoroRefreshTimer = nil
        guard shouldRunPomodoroRefreshHeartbeat(for: phase) else { return }

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshActivePomodoroBreak() }
        }
        pomodoroRefreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshActivePomodoroBreak(at date: Date = Date()) {
        guard let coordinator = pomodoroBreakCoordinator, coordinator.isActiveBreak else { return }
        do {
            try coordinator.refresh(at: date)
        } catch {
            lastError = "番茄钟状态没有保存成功：\(error.localizedDescription)"
        }
    }

    private func monitorTick() {
        let now = Date()
        let delta = min(5, max(0, now.timeIntervalSince(lastTick)))
        lastTick = now
        let observation = activityMonitor.observeFrontmostActivity()
        let activity = classifier.classify(observation, overrides: snapshot.rules.overrides)
        let wasIdle = currentActivity.category == .idle
        currentActivity = activity
        let isIdle = activity.category == .idle
        let plan = SupervisionPlan(rules: snapshot.rules, at: now)
        let breakWasActive = pomodoroBreakCoordinator?.isActiveBreak == true
        advancePomodoro(mode: plan.pomodoroMode, isIdle: isIdle, elapsedSeconds: delta, at: now)
        let breakIsActive = pomodoroBreakCoordinator?.isActiveBreak == true
        if !breakWasActive && breakIsActive {
            warningMessage = nil
            activeAlert = nil
        }
        let isEffectivelyIdle = isIdle || breakIsActive
        startDueRemoteCloses(at: now)
        // A locked app is on its way out, so the schedule's reminders have nothing to add.
        let blockedByLock = breakIsActive ? nil : snapshot.remoteControl.blockedTarget(
            for: activity,
            isBrowser: classifier.isBrowser(bundleIdentifier: observation.bundleIdentifier),
            at: now
        ).flatMap { remoteTargetsClosing.contains($0) ? nil : $0 }
        if let action = remoteLockGuard.advance(blocked: blockedByLock, at: now) {
            applyRemoteLock(action, now: now)
        }
        // School hours end any reminder run at once instead of letting it fade over five minutes.
        if !plan.followsSchedule, violationMachine.state != nil {
            violationMachine = ViolationMachine()
            process(actions: [.reset], now: now)
        }
        let rulesStandAside = breakIsActive || blockedByLock != nil || !plan.followsSchedule
        let followedCategory = rulesStandAside ? ActivityCategory.idle : activity.category
        let endingStep = snapshot.endingMachine.advance(
            category: followedCategory,
            stretch: snapshot.rules.openStretch(for: followedCategory, at: now, grants: activeGrants),
            at: now
        )
        apply(endingStep, activity: activity, now: now)

        let previousDayKey = snapshot.dailyUsage.dayKey
        snapshot.dailyUsage.advance(
            isIdle: isEffectivelyIdle || !plan.countsDailyUsage,
            elapsedSeconds: delta,
            at: now
        )
        if snapshot.dailyUsage.dayKey != previousDayKey {
            snapshot.dailyUsageNudgeShown = false
        }

        snapshot.currentStatus = DeviceStatus(
            category: breakIsActive ? .idle : activity.category,
            lastSeenAt: now,
            isOnline: true,
            dailyUsageSeconds: snapshot.dailyUsage.activeSeconds
        )
        // Arriving or leaving syncs at once instead of waiting for the next 30-second tick.
        if wasIdle != isIdle { syncIfDue(at: now) }

        if rulesStandAside {
            let actions = violationMachine.advance(
                activity: ClassifiedActivity(observation: .idle, category: .idle),
                isAllowed: true,
                elapsedSeconds: delta,
                at: now
            )
            process(actions: actions, now: now)
        } else {
            let allowed = endingStep.keepsActivityAllowed || evaluator.isAllowed(
                category: activity.category,
                at: now,
                rules: snapshot.rules,
                temporaryGrants: activeGrants
            )
            let actions = violationMachine.advance(
                activity: activity,
                isAllowed: allowed,
                elapsedSeconds: delta,
                at: now,
                strategy: snapshot.rules.defaultReminderStrategy
            )
            process(actions: actions, now: now)
        }

        if plan.countsDailyUsage,
           !snapshot.dailyUsageNudgeShown,
           let threshold = snapshot.rules.dailyUsageThresholdSeconds,
           snapshot.dailyUsage.activeSeconds >= threshold,
           !breakIsActive {
            snapshot.dailyUsageNudgeShown = true
            presentAlert(
                title: "今日用机提醒",
                message: "今天已经用了很久电脑了，家长已经看到了。",
                tone: .gentle
            )
        }

        maybeCheckViewingDistance(isIdle: isEffectivelyIdle || !plan.checksViewingDistance, now: now)
        updateActiveEvent()
        snapshot.prune(now: now)
        persist()
    }

    private func advancePomodoro(mode: PomodoroMode, isIdle: Bool, elapsedSeconds: TimeInterval, at date: Date) {
        guard let coordinator = pomodoroBreakCoordinator else { return }

        do {
            if coordinator.isActiveBreak {
                try coordinator.advance(isIdle: true, elapsedSeconds: elapsedSeconds, at: date)
                return
            }

            if mode != pomodoroModeAtLastTick {
                pomodoroTimer = PomodoroTimer()
                try coordinator.resetCounting()
                pomodoroModeAtLastTick = mode
            }

            switch mode {
            case .off:
                break
            case .gentle:
                if pomodoroTimer.advance(isIdle: isIdle, elapsedSeconds: elapsedSeconds) == .breakSuggested {
                    presentAlert(
                        title: "休息一下",
                        message: "已经连续用了 25 分钟，起来看看远处，休息一下眼睛吧。",
                        tone: .gentle
                    )
                }
            case .enforced:
                try coordinator.advance(isIdle: isIdle, elapsedSeconds: elapsedSeconds, at: date)
            }
        } catch {
            lastError = "番茄钟状态没有保存成功：\(error.localizedDescription)"
        }
    }

    private func configurePomodoroCoordinator() {
        let sessionStore = PomodoroSessionStore()
        let shield = BreakShieldWindowController()
        let alarm = BreakAlarmController()

        do {
            pomodoroBreakCoordinator = try PomodoroBreakCoordinator(
                store: sessionStore,
                shield: shield,
                alarm: alarm
            )
        } catch {
            lastError = "番茄钟记录损坏，已从安全的空白状态恢复：\(error.localizedDescription)"
            pomodoroBreakCoordinator = try? PomodoroBreakCoordinator(
                store: sessionStore,
                shield: shield,
                alarm: alarm,
                initialMachine: PomodoroBreakMachine()
            )
        }

        guard let coordinator = pomodoroBreakCoordinator else {
            ApplicationTerminationGate.shared.setBreakActive(false)
            return
        }
        pomodoroBreakPhase = coordinator.phase
        ApplicationTerminationGate.shared.setBreakActive(coordinator.isActiveBreak)
        coordinator.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            self.pomodoroBreakPhase = phase
            ApplicationTerminationGate.shared.setBreakActive(phase.isActiveBreak)
            self.updatePomodoroRefreshHeartbeat(for: phase)
        }
        coordinator.onError = { [weak self] error in
            self?.lastError = "番茄钟运行出现了问题：\(error.localizedDescription)"
        }
        if let error = coordinator.lastPlaybackError {
            lastError = "番茄钟提醒出现了问题：\(error.localizedDescription)"
        }
        updatePomodoroRefreshHeartbeat(for: coordinator.phase)
    }

    private func applyPresence() {
        presence.apply(
            role: snapshot.role,
            isPaired: snapshot.householdID != nil,
            exitPassword: snapshot.rules.childExitPassword
        )
        let isPairedChild = snapshot.role == .child && snapshot.householdID != nil
        ApplicationTerminationGate.shared.announceDeparture = isPairedChild
            ? { [weak self] in await self?.announceDeparture() }
            : nil
        if isPairedChild { sleepWatcher.start() }
    }

    private func applyQuitPolicy() {
        presence.applyQuitPolicy(
            role: snapshot.role,
            isPaired: snapshot.householdID != nil,
            exitPassword: snapshot.rules.childExitPassword
        )
    }

    private func presentActiveAlert() {
        guard let activeAlert else {
            alertPanel.hide()
            return
        }
        alertPanel.show(
            activeAlert,
            dismiss: { [weak self] in self?.activeAlert = nil },
            extend: { [weak self] category in self?.useExtension(category: category) },
            requestMore: { [weak self] in
                self?.activeAlert = nil
                self?.mainWindowRequest += 1
            }
        )
    }

    private func apply(_ step: EndingStep, activity: ClassifiedActivity, now: Date) {
        endingCountdown = step.countdown
        if step.isDimming {
            dimmer.show()
        } else {
            dimmer.hide()
        }
        for action in step.actions {
            switch action {
            case let .remind(moment, category, strategy):
                remind(moment, category: category, strategy: strategy)
            case let .reportOnly(category):
                let message = ReminderMessage.finishOver(category: category)
                reminderShield.show(message)
                recordEnding(activity: activity, strategy: .gentle, now: now, wasEnforced: false)
                warningMessage = nil
            case let .endActivity(category, strategy):
                dimmer.hide()
                Task { await endActivity(activity, category: category, strategy: strategy, now: now) }
            }
        }
    }

    private func endActivity(
        _ activity: ClassifiedActivity,
        category: ActivityCategory,
        strategy: ReminderStrategy,
        now: Date
    ) async {
        let succeeded = await activityMonitor.enforce(activity)
        recordEnding(activity: activity, strategy: strategy, now: now, wasEnforced: succeeded)
        // Closing can take seconds, and a break may have started meanwhile.
        guard !isBreakActive else { return }
        let message = ReminderMessage.activityEnded(category: category)
        if strategy == .strict {
            reminderShield.show(message)
        } else {
            presentAlert(title: message.title, message: message.body, tone: .warning)
        }
    }

    private func remind(_ moment: EndingMoment, category: ActivityCategory, strategy: ReminderStrategy) {
        let plan = strategy.plan
        let signal: ReminderSignal?
        switch moment {
        case .fifteenMinutes: signal = plan.fifteenMinuteSignal
        case .fiveMinutes: signal = plan.fiveMinuteSignal
        case .timeUp: signal = plan.endSignal
        }
        guard let signal else { return }
        let message = ReminderMessage.of(moment, category: category)
        var isTimeUp = false
        if case .timeUp = moment { isTimeUp = true }
        let extendable = isTimeUp && extensionsLeft(for: category) > 0 ? category : nil

        switch signal.surface {
        case .corner:
            toast.show(
                message,
                actionTitle: extendable == nil ? nil : "再玩 \(ReminderStrategy.extensionMinutes) 分钟",
                action: { [weak self] in
                    if let extendable { self?.useExtension(category: extendable) }
                }
            )
        case .center:
            activeAlert = ChildAlert(
                title: message.title,
                message: message.body,
                tone: .gentle,
                extensionCategory: extendable,
                offersRequest: isTimeUp
            )
        case .fullScreen:
            reminderShield.show(message)
        }
        if signal.playsSound {
            SoundService.playAlert()
        }
        if signal.speaks {
            speech.say(message.spokenText)
        }
    }

    /// An ending that ran past its finishing time reaches the parent as an ordinary event.
    private func recordEnding(
        activity: ClassifiedActivity,
        strategy: ReminderStrategy,
        now: Date,
        wasEnforced: Bool
    ) {
        let plan = strategy.plan
        let reminders = [plan.fifteenMinuteSignal, plan.fiveMinuteSignal, plan.endSignal].compactMap { $0 }.count
        let event = ViolationEvent(
            category: activity.category,
            appName: activity.observation.appName,
            normalizedDomain: activity.observation.normalizedDomain,
            startedAt: now.addingTimeInterval(TimeInterval(-plan.finishSeconds)),
            durationSeconds: plan.finishSeconds,
            warningCount: reminders,
            wasEnforced: wasEnforced
        )
        snapshot.events.append(event)
        snapshot.pendingEventIDs.insert(event.id)
    }

    private func presentAlert(
        title: String,
        message: String,
        tone: ChildAlert.Tone,
        useDistanceAlarm: Bool = false
    ) {
        activeAlert = ChildAlert(title: title, message: message, tone: tone)
        if useDistanceAlarm {
            SoundService.playDistanceAlarm()
        } else {
            SoundService.playAlert()
        }
    }

    private func maybeCheckViewingDistance(isIdle: Bool, now: Date) {
        let policy = snapshot.rules.viewingDistancePolicy
        guard role == .child,
              policy.enabled,
              pomodoroBreakCoordinator?.isActiveBreak != true,
              !isIdle,
              !isViewingDistanceBusy,
              (activeAlert == nil || viewingDistanceWarningStage > 0),
              now >= nextViewingDistanceCheckAt else {
            return
        }
        guard ViewingDistanceMonitor.permissionState == .authorized else {
            refreshViewingDistanceStatus()
            nextViewingDistanceCheckAt = now.addingTimeInterval(5 * 60)
            return
        }
        guard let calibration = snapshot.viewingDistanceCalibration else {
            viewingDistanceStatusMessage = "等待在孩子端完成一次安全距离校准"
            nextViewingDistanceCheckAt = now.addingTimeInterval(5 * 60)
            return
        }

        isViewingDistanceBusy = true
        viewingDistanceStatusMessage = "正在短暂检查坐姿距离…"
        nextViewingDistanceCheckAt = now.addingTimeInterval(
            TimeInterval(policy.checkIntervalMinutes * 60)
        )
        let wasTooClose = viewingDistanceWarningStage > 0

        Task {
            defer { isViewingDistanceBusy = false }
            do {
                let assessment = try await viewingDistanceMonitor.check(
                    calibration: calibration,
                    policy: policy,
                    wasTooClose: wasTooClose
                )
                guard snapshot.rules.viewingDistancePolicy.enabled else {
                    refreshViewingDistanceStatus()
                    return
                }
                handleViewingDistanceAssessment(assessment, policy: policy)
                lastError = nil
            } catch let error as ViewingDistanceMonitorError {
                viewingDistanceStatusMessage = error.localizedDescription
                if case .cameraChanged = error {
                    snapshot.viewingDistanceCalibration = nil
                    persist()
                }
            } catch {
                viewingDistanceStatusMessage = "这次距离检查没有完成，稍后会再试。"
            }
        }
    }

    private func handleViewingDistanceAssessment(
        _ assessment: ViewingDistanceAssessment,
        policy: ViewingDistancePolicy
    ) {
        switch assessment {
        case let .safe(estimatedCentimeters):
            viewingDistanceWarningStage = 0
            viewingDistanceStatusMessage = "最近检查：距离合适（约 \(estimatedCentimeters) 厘米）"
            nextViewingDistanceCheckAt = Date().addingTimeInterval(
                TimeInterval(policy.checkIntervalMinutes * 60)
            )
        case let .tooClose(estimatedCentimeters):
            if viewingDistanceWarningStage == 0 {
                viewingDistanceWarningStage = 1
                viewingDistanceStatusMessage = "检测到距离过近"
                nextViewingDistanceCheckAt = Date().addingTimeInterval(10)
                presentAlert(
                    title: "往后坐一点吧",
                    message: "你离屏幕有点近了（大约 \(estimatedCentimeters) 厘米），眼睛也想喘口气。",
                    tone: .gentle
                )
            } else {
                viewingDistanceWarningStage = 2
                viewingDistanceStatusMessage = "距离仍然过近，已发出提醒"
                nextViewingDistanceCheckAt = Date().addingTimeInterval(2 * 60)
                presentAlert(
                    title: "距离屏幕太近了",
                    message: "请先往后坐到至少 \(policy.minimumDistanceCentimeters) 厘米，再继续使用电脑。",
                    tone: .warning,
                    useDistanceAlarm: true
                )
            }
        case .inconclusive:
            viewingDistanceStatusMessage = "这次没有稳定识别人脸，未作判断。"
            nextViewingDistanceCheckAt = Date().addingTimeInterval(2 * 60)
        }
    }

    private func refreshViewingDistanceStatus() {
        guard snapshot.rules.viewingDistancePolicy.enabled else {
            viewingDistanceStatusMessage = "坐姿距离提醒未开启"
            viewingDistanceWarningStage = 0
            return
        }
        switch ViewingDistanceMonitor.permissionState {
        case .notDetermined:
            viewingDistanceStatusMessage = "等待孩子端授权摄像头并完成校准"
        case .denied, .restricted:
            viewingDistanceStatusMessage = "摄像头权限未开启，无法检查距离"
        case .authorized:
            viewingDistanceStatusMessage = snapshot.viewingDistanceCalibration == nil
                ? "摄像头已授权，等待安全距离校准"
                : "坐姿距离提醒已准备好"
        }
    }

    private func process(actions: [ViolationAction], now: Date) {
        for action in actions {
            switch action {
            case let .warning(level, activity):
                let strategy = snapshot.rules.defaultReminderStrategy
                let message = outsideWarningText(level: level, category: activity.category, strategy: strategy)
                let signal = level == 1 ? strategy.plan.outsideFirstSignal : strategy.plan.outsideSecondSignal
                warningMessage = message
                NotificationService.post(title: "小灯塔提醒", body: message, identifier: "warning-\(level)")
                if signal.surface == .fullScreen {
                    reminderShield.show(ReminderMessage(title: "小灯塔提醒", body: message))
                    SoundService.playAlert()
                } else {
                    presentAlert(title: "小灯塔提醒", message: message, tone: .warning)
                }
                if signal.speaks {
                    speech.say(message)
                }
            case let .beginEvent(activity, startedAt):
                let event = ViolationEvent(
                    category: activity.category,
                    appName: activity.observation.appName,
                    normalizedDomain: activity.observation.normalizedDomain,
                    startedAt: startedAt
                )
                activeEventID = event.id
                snapshot.events.append(event)
                snapshot.pendingEventIDs.insert(event.id)
            case let .enforce(activity):
                let eventID = activeEventID
                let warningCount = violationMachine.state?.warningCount ?? 3
                Task { await enforceViolation(activity, eventID: eventID, warningCount: warningCount) }
            case .reset:
                warningMessage = nil
                activeEventID = nil
            }
        }
    }

    private func enforceViolation(_ activity: ClassifiedActivity, eventID: UUID?, warningCount: Int) async {
        let succeeded = await activityMonitor.enforce(activity)
        let message = succeeded ? "已结束当前违规活动。" : "无法自动结束活动，请联系家长检查权限。"
        warningMessage = message
        if !isBreakActive {
            presentAlert(title: succeeded ? "已结束当前活动" : "需要家长帮助", message: message, tone: .warning)
        }
        if let eventID, let index = snapshot.events.firstIndex(where: { $0.id == eventID }) {
            snapshot.events[index].wasEnforced = succeeded
            snapshot.events[index].warningCount = warningCount
            snapshot.pendingEventIDs.insert(eventID)
        }
    }

    private func updateActiveEvent() {
        guard let id = activeEventID,
              let state = violationMachine.state,
              let index = snapshot.events.firstIndex(where: { $0.id == id }) else { return }
        snapshot.events[index].durationSeconds = Int(state.activeSeconds.rounded(.down))
        snapshot.events[index].warningCount = state.warningCount
        snapshot.events[index].category = state.latestActivity.category
        snapshot.events[index].appName = state.latestActivity.observation.appName
        snapshot.events[index].normalizedDomain = state.latestActivity.observation.normalizedDomain
        snapshot.pendingEventIDs.insert(id)
    }

    private func uploadRulesIfPossible(_ rules: RuleSet) async {
        guard snapshot.role == .parent, hasRemoteConfiguration else { return }
        do {
            try await authenticatedClient().updateRules(rules)
            if snapshot.rules.revision == rules.revision {
                connectionMessage = "规则版本 \(rules.revision) 已同步"
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func flushPendingEvents(client: APIClient) async throws {
        for id in Array(snapshot.pendingEventIDs) {
            guard let event = snapshot.events.first(where: { $0.id == id }) else { continue }
            do {
                try await client.uploadEvent(event)
                snapshot.pendingEventIDs.remove(id)
            } catch APIError.server(status: 400, message: _) {
                // Refused by this server. It stays queued for a newer one, but must not hold back
                // the events after it or make a working connection look offline.
            }
        }
    }

    private func authenticatedClient() throws -> APIClient {
        let token = KeychainStore.read(role: snapshot.role)
        return try APIClient(baseURL: snapshot.apiBaseURL, token: token)
    }

    private func performRemoteAction(_ action: @escaping () async throws -> Void) async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await action()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func persist() {
        store.save(snapshot)
    }
}
