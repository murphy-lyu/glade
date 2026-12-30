import Foundation
import AppKit
import SwiftUI
import Darwin

@main
enum QualityCheck {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/glade-quality-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let docs = root.appendingPathComponent("Documents")
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        let store = CleanupStorage(source: root.appendingPathComponent("caches/build-cache-1"),
            trash: root.appendingPathComponent("Trash"), journal: root.appendingPathComponent("Support/Glade/Cleanup"), usesSystemTrash: false)
        let name = "glade.isolated.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = ScanModel(cleanup: store, defaults: defaults)
        _ = NSApplication.shared
        let checks = ScheduledChecks(defaults: defaults, notificationCenter: nil)
        let preferences = GladePreferences(scheduledChecks: checks, iconDefaults: defaults)
        let panel = Panel(model: model, preferences: preferences, checks: checks, startsInProject: false,
                          showPreferences: { _ in }, chooseProject: { _ in })
        let host = NSHostingView(rootView: panel)
        host.frame = NSRect(origin: .zero, size: Panel.size)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        let idle = clock()
        try await Task.sleep(for: .seconds(5))
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("Offscreen panel idle CPU %", Double(clock()-idle)*20/Double(CLOCKS_PER_SEC), "RSS high water", usage.ru_maxrss)
        for index in 0..<4 {
            let file = docs.appendingPathComponent("video-\(index).mov")
            try Data(repeating: UInt8(index), count: 52_000_000).write(to: file)
        }
        let hints = ScanDigests()
        func inspect() async throws -> HomeScan {
            try await HomeScan.inspect([.largeFiles], storage: store, project: nil, review: [], largeMB: 50, home: root, digests: hints)
        }
        let start = ContinuousClock.now
        let first = try await inspect()
        let middle = ContinuousClock.now
        let next = try await inspect()
        let end = ContinuousClock.now
        precondition(first.artifacts.count == 4 && next.artifacts.compactMap(\.selectable) == first.artifacts.compactMap(\.selectable))
        precondition(next.recommended.isEmpty && next.ids(for: .largeFiles).count == 4)
        model.applyScan(next)
        host.layoutSubtreeIfNeeded()
        print("208 MB scan", start.duration(to: middle), "repeat", middle.duration(to: end))
        let chosen = next.artifacts[0].selectable!
        let replacement = try FileHandle(forWritingTo: chosen.url)
        try replacement.write(contentsOf: Data([23]))
        try replacement.close()
        let changed = try await inspect()
        precondition(changed.artifacts.first { $0.id == chosen.id }?.selectable?.fingerprint != chosen.fingerprint)
        let rejected = HomeBatch(plans: [], files: [chosen]).execute(using: store)
        precondition(rejected.moved == 0 && fm.fileExists(atPath: chosen.id))
        getrusage(RUSAGE_SELF, &usage)
        print("PASS isolated document scan, digest invalidation, stale move rejected, RSS high water", usage.ru_maxrss)
    }
}
