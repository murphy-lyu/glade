import AppKit
import Combine
import OSLog
import UserNotifications

@MainActor
final class ScheduledChecks: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published private(set) var config: ScheduledCheckConfiguration
    @Published private(set) var snapshot: ScheduledCheckSnapshot?
    @Published private(set) var suggestion: ScheduledCleanupSuggestion?
    @Published private(set) var checking = false
    @Published private(set) var error: String?
    @Published private(set) var notificationStatus: UNAuthorizationStatus?

    var notificationsEnabled: Bool {
        notificationStatus == .authorized || notificationStatus == .provisional
    }
    var needsPermission: Bool { notificationStatus == .notDetermined }
    var showResults: (() -> Void)?
    var showSettings: (() -> Void)?
    var canCheck: () -> Bool = { true }

    private let defaults: UserDefaults
    private let wakeNotifications: NotificationCenter
    private let notificationCenter: UNUserNotificationCenter?
    private let now: () -> Date
    private let readProjects: @Sendable (ScheduledCheckSnapshot?, Date) throws -> ScheduledCheckSnapshot
    private let readPressure: @Sendable (ScheduledCheckConfiguration) throws -> ScheduledCleanupSuggestion?
    private let timerInterval: TimeInterval
    private var scheduler: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var worker: Task<Void, Never>?
    private var latestProbe: Date?
    private var nextProjectAttempt: Date?
    private var revision = 0
    private static let interval: TimeInterval = 15 * 60
    nonisolated static let reminderID = "glade.scheduled-cleanup-review"
    private static let notificationLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Glade", category: "ScheduledNotifications")

    init(defaults: UserDefaults = .standard,
         wakeNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         notificationCenter: UNUserNotificationCenter? = .current(),
         now: @escaping () -> Date = Date.init,
         readProjects: @escaping @Sendable (ScheduledCheckSnapshot?, Date) throws -> ScheduledCheckSnapshot = {
             try ScheduledCheckCore.projectCheck(previous: $0, now: $1)
         }, readPressure: @escaping @Sendable (ScheduledCheckConfiguration) throws -> ScheduledCleanupSuggestion? = {
             try ScheduledCheckCore.pressureProbe(configuration: $0)
         }, timerInterval: TimeInterval = 60) {
        self.defaults = defaults
        self.wakeNotifications = wakeNotifications
        self.notificationCenter = notificationCenter
        self.now = now
        self.readProjects = readProjects
        self.readPressure = readPressure
        self.timerInterval = timerInterval
        config = Self.decode(ScheduledCheckConfiguration.self, key: "scheduledCheck.configuration", from: defaults) ?? .init()
        snapshot = Self.decode(ScheduledCheckSnapshot.self, key: "scheduledCheck.snapshot", from: defaults)
        super.init()
    }

    func start() {
        guard wakeObserver == nil else { return }
        notificationCenter?.delegate = self
        wakeObserver = wakeNotifications.addObserver(forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.runIfDue() }
            }
        syncTimer()
        refreshNotificationStatus()
        runIfDue()
    }

    func stop() {
        scheduler?.invalidate()
        scheduler = nil
        if let wakeObserver { wakeNotifications.removeObserver(wakeObserver) }
        wakeObserver = nil
        revision += 1
        worker?.cancel()
    }

    func update(_ configuration: ScheduledCheckConfiguration) {
        guard config != configuration else { return }
        config = configuration
        revision += 1
        worker?.cancel()
        latestProbe = nil
        nextProjectAttempt = nil
        suggestion = nil
        save(configuration, key: "scheduledCheck.configuration")
        syncTimer()
        if config.enabled { runIfDue() }
        else {
            notificationCenter?.removePendingNotificationRequests(withIdentifiers: [Self.reminderID])
            notificationCenter?.removeDeliveredNotifications(withIdentifiers: [Self.reminderID])
        }
    }

    func refreshNotificationStatus() {
        guard let notificationCenter else { return }
        Task { applyNotificationStatus(await notificationCenter.notificationSettings().authorizationStatus) }
    }

    func requestNotifications() {
        guard let center = notificationCenter else { return }
        Task {
            do { _ = try await center.requestAuthorization(options: [.alert]) }
            catch {
                let failure = error as NSError
                Self.notificationLog.error("Notification authorization failed: \(failure.domain, privacy: .public) \(failure.code)")
                applyNotificationStatus(await center.notificationSettings().authorizationStatus)
                if !notificationsEnabled { self.error = L("无法请求通知权限。") }
                return
            }
            applyNotificationStatus(await center.notificationSettings().authorizationStatus)
        }
    }

    private func applyNotificationStatus(_ status: UNAuthorizationStatus) {
        let wasEnabled = notificationsEnabled
        notificationStatus = status
        if config.enabled && !wasEnabled && notificationsEnabled {
            latestProbe = nil
            runIfDue()
        }
    }

    func checkNow() { run(force: true) }

    private func syncTimer() {
        scheduler?.invalidate()
        scheduler = nil
        guard config.enabled, wakeObserver != nil else { return }
        // Check occasionally while Glade is already running; this does not launch or wake the Mac.
        let timer = Timer(timeInterval: timerInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.runIfDue() }
        }
        timer.tolerance = min(20, timerInterval / 3)
        RunLoop.main.add(timer, forMode: .common)
        scheduler = timer
    }

    private func runIfDue() { run(force: false) }

    private func run(force: Bool) {
        guard worker == nil, force || (config.enabled && wakeObserver != nil) else { return }
        guard canCheck() else {
            if force { error = L("请在当前盘点或清理结束后再检查。") }
            return
        }
        let now = now()
        let projectDue = force || ((nextProjectAttempt ?? .distantPast) <= now &&
            (snapshot.map { config.cadence.nextCheck(after: $0.checkedAt, calendar: .current) <= now } ?? true))
        let pressureDue = config.enabled && (force || (latestProbe.map { now.timeIntervalSince($0) >= Self.interval } ?? true))
        guard projectDue || pressureDue else { return }
        let previous = snapshot
        let settings = config
        let currentRevision = revision

        checking = true
        error = nil
        if projectDue { nextProjectAttempt = now.addingTimeInterval(Self.interval) }
        if pressureDue { latestProbe = now }
        let readProjects = self.readProjects
        let readPressure = self.readPressure
        let read = Task.detached(priority: .utility) {
            let pressure = pressureDue ? Result { try readPressure(settings) } : nil
            let projects = projectDue ? Result { try readProjects(previous, now) } : nil
            return (pressure, projects)
        }
        worker = Task {
            defer {
                checking = false
                worker = nil
                if currentRevision != revision || (config.enabled && latestProbe == nil) { runIfDue() }
            }
            let (pressure, projects) = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
            guard !Task.isCancelled, currentRevision == revision else { return }
            if let pressure {
                switch pressure {
                case .success(let candidate): suggestion = candidate
                case .failure:
                    suggestion = nil
                    error = L("无法核对磁盘空间与清理候选。")
                }
            }
            if let projects {
                switch projects {
                case .success(let updated):
                    snapshot = updated
                    save(updated, key: "scheduledCheck.snapshot")
                case .failure: error = L("项目占用检查未完成，请稍后重试。")
                }
            }
            if case let .success(candidate?) = pressure, settings.enabled {
                await remind(candidate, revision: currentRevision)
            }
        }
    }

    private func remind(_ candidate: ScheduledCleanupSuggestion, revision currentRevision: Int) async {
        let signatures = defaults.stringArray(forKey: "scheduledCheck.reminded") ?? []
        guard signatures.allSatisfy({ ScheduledCheckCore.shouldRemind(candidate, previousSignature: $0) }) else { return }
        guard let center = notificationCenter else { return }
        let status = await center.notificationSettings().authorizationStatus
        guard config.enabled, revision == currentRevision, !Task.isCancelled else { return }
        notificationStatus = status
        guard notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = L("有值得核对的清理候选")
        content.subtitle = candidate.title
        content.body = L("启动盘可用 %@，本批可移到废纸篓 %@。", sizeText(candidate.availableBytes), sizeText(candidate.bytes))
        do {
            try await center.add(UNNotificationRequest(identifier: Self.reminderID, content: content, trigger: nil))
            guard config.enabled, revision == currentRevision, !Task.isCancelled else {
                center.removePendingNotificationRequests(withIdentifiers: [Self.reminderID])
                center.removeDeliveredNotifications(withIdentifiers: [Self.reminderID])
                return
            }
            defaults.set(Array(([candidate.signature] + signatures).prefix(16)), forKey: "scheduledCheck.reminded")
        } catch {
            let failure = error as NSError
            Self.notificationLog.error("Notification delivery failed: \(failure.domain, privacy: .public) \(failure.code)")
            if config.enabled, revision == currentRevision, !Task.isCancelled {
                self.error = L("无法发送检查通知。")
            }
        }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, key: String, from defaults: UserDefaults) -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func save<Value: Encodable>(_ value: Value, key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier
        let action = response.actionIdentifier
        await MainActor.run { openNotification(identifier: identifier, action: action) }
    }

    func notifyCompletion(_ feedback: TaskFeedback) {
        guard let center = notificationCenter else { return }
        Task {
            do {
                var status = await center.notificationSettings().authorizationStatus
                if status == .notDetermined {
                    _ = try await center.requestAuthorization(options: [.alert])
                    status = await center.notificationSettings().authorizationStatus
                }
                applyNotificationStatus(status)
                guard notificationsEnabled else { return }
                let content = UNMutableNotificationContent()
                content.title = feedback.title
                content.body = feedback.body
                let request = UNNotificationRequest(identifier: feedback.identifier, content: content, trigger: nil)
                try await center.add(request)
            } catch {
                Self.notificationLog.error("Task notification failed: \((error as NSError).code)")
            }
        }
    }

    func openNotification(identifier: String, action: String) {
        guard action == UNNotificationDefaultActionIdentifier else { return }
        if identifier == Self.reminderID { showSettings?() }
        else if TaskFeedback.identifiers.contains(identifier) { showResults?() }
    }
}
