import AppKit
import Foundation
import UserNotifications

@main
struct ScheduledRuntimeCheck {
    @MainActor
    static func main() async throws {
        let domain = "glade.scheduled-runtime.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let baseline = Date(timeIntervalSince1970: 1_750_000_000)
        var current = baseline
        let original = ScheduledCheckSnapshot(checkedAt: baseline, measurements: [:], previous: [:])
        defaults.set(try JSONEncoder().encode(ScheduledCheckConfiguration(enabled: true)), forKey: "scheduledCheck.configuration")
        defaults.set(try JSONEncoder().encode(original), forKey: "scheduledCheck.snapshot")
        let wakeEvents = NotificationCenter()
        let checks = ScheduledChecks(defaults: defaults, wakeNotifications: wakeEvents, notificationCenter: nil,
                                     now: { current }, readProjects: { previous, date in
            ScheduledCheckSnapshot(checkedAt: date, measurements: [:], previous: previous?.measurements ?? [:],
                                   previousCheckedAt: previous?.checkedAt)
        }, readPressure: { _ in nil }, timerInterval: 600)
        checks.start()
        defer { checks.stop() }
        await waitUntil { !checks.checking }
        precondition(checks.snapshot?.checkedAt == baseline, "Startup inside the cadence must keep the baseline")

        current = CheckCadence.weekly.nextCheck(after: baseline).addingTimeInterval(120)
        var ready = false
        checks.canCheck = { ready }
        wakeEvents.post(name: NSWorkspace.didWakeNotification, object: nil)
        await pause()
        precondition(checks.snapshot?.checkedAt == baseline, "Wake must not overlap active app work")
        ready = true
        wakeEvents.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitUntil { checks.snapshot?.checkedAt == current && !checks.checking }
        precondition(checks.snapshot?.previousCheckedAt == baseline, "A missed check must retain its comparison baseline")
        let persisted = try JSONDecoder().decode(ScheduledCheckSnapshot.self, from: defaults.data(forKey: "scheduledCheck.snapshot")!)
        precondition(persisted.checkedAt == current)

        let endOfWake = current
        current = current.addingTimeInterval(30)
        wakeEvents.post(name: NSWorkspace.didWakeNotification, object: nil)
        await pause()
        precondition(checks.snapshot?.checkedAt == endOfWake && !checks.checking, "Repeated wake must not trigger duplicate work")

        var settingsOpened = 0
        var opened = 0
        checks.showResults = { opened += 1 }
        for id in TaskFeedback.identifiers {
            checks.openNotification(identifier:id, action: UNNotificationDismissActionIdentifier)
            checks.openNotification(identifier:id, action: UNNotificationDefaultActionIdentifier)
        }
        precondition(opened == 2)
        precondition(!TaskFeedback.scan(HomeScan()).warning && TaskFeedback.scan(nil).warning)
        precondition(TaskFeedback.cleanup(nil).warning && !TaskFeedback.cleanup("ok").warning)
        var report = HomeScan()
        report.issuesByCategory[.caches] = ["dir":"limit"]
        precondition(report.hasIssue(.caches) && !report.hasIssue(.largeFiles) && TaskFeedback.scan(report).warning)
        let badge = MenuBarIcon.badged(MenuBarIcon.broom.image(), warning: false)
        precondition(badge.isTemplate && badge.size.width == 20)
        checks.showSettings = { settingsOpened += 1 }
        checks.openNotification(identifier: "other-notification", action: UNNotificationDefaultActionIdentifier)
        checks.openNotification(identifier: ScheduledChecks.reminderID, action: UNNotificationDismissActionIdentifier)
        precondition(settingsOpened == 0)
        checks.openNotification(identifier: ScheduledChecks.reminderID, action: UNNotificationDefaultActionIdentifier)
        precondition(settingsOpened == 1)

        checks.update(.init())
        current = CheckCadence.weekly.nextCheck(after: current)
        wakeEvents.post(name: NSWorkspace.didWakeNotification, object: nil)
        await pause()
        precondition(checks.snapshot?.checkedAt == endOfWake, "Disabled schedule must not scan on wake")
        checks.checkNow()
        await waitUntil { checks.snapshot?.checkedAt == current && !checks.checking }
        precondition(checks.suggestion == nil && checks.notificationStatus == nil)
        checks.stop()

        defaults.set(try JSONEncoder().encode(ScheduledCheckConfiguration(enabled: true)), forKey: "scheduledCheck.configuration")
        let timerChecks = ScheduledChecks(defaults: defaults, wakeNotifications: wakeEvents, notificationCenter: nil,
                                          now: { current }, readProjects: { previous, date in
            ScheduledCheckSnapshot(checkedAt: date, measurements: [:], previous: previous?.measurements ?? [:],
                                   previousCheckedAt: previous?.checkedAt)
        }, readPressure: { _ in nil }, timerInterval: 0.03)
        let beforeTimer = current
        timerChecks.start()
        defer { timerChecks.stop() }
        await waitUntil { !timerChecks.checking }
        precondition(timerChecks.snapshot?.checkedAt == beforeTimer)
        current = CheckCadence.weekly.nextCheck(after: beforeTimer)
        await waitUntil { timerChecks.snapshot?.checkedAt == current && !timerChecks.checking }
        precondition(timerChecks.snapshot?.previousCheckedAt == beforeTimer)
        print("PASS: periodic timer, missed wake catch-up, busy gate, deduplication, persistence, disabled/manual behavior and notification routing")
    }

    @MainActor
    private static func waitUntil(_ predicate: () -> Bool) async {
        for _ in 0..<120 {
            if predicate() { return }
            await pause()
        }
        preconditionFailure("Timed out waiting for scheduled state")
    }

    private static func pause() async {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}
