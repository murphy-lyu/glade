import Foundation

@main
enum HomeScanCheck {
    @MainActor static func main() async throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/glade-home-\(UUID())", isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let cache = root.appendingPathComponent("caches/build-cache-1", isDirectory: true)
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        let store = CleanupStorage(source: cache, trash: trash,
            journal: root.appendingPathComponent("Glade/Cleanup", isDirectory: true), usesSystemTrash: false)
        for dir in [cache, trash] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8).write(to: root.appendingPathComponent("caches/CACHEDIR.TAG"))
        try Data([3] + Array(repeating: 0, count: 16)).write(to: cache.appendingPathComponent("build-cache-1.lock"))
        try Data("test".utf8).write(to: root.appendingPathComponent("METADATA"))
        // A missing cache is normal. An inaccessible path must not look empty.
        func probeStore(_ parent: String) -> CleanupStorage {
            let base = root.appendingPathComponent(parent)
            return CleanupStorage(source: base.appendingPathComponent("build-cache-1"), trash: trash,
                                  journal: base.appendingPathComponent("Cleanup"), usesSystemTrash: false)
        }
        let missingStore = probeStore("absent")
        let absent = try await HomeScan.inspect([.gradle], storage: missingStore, project: nil, review: [], home: root)
        let noHistory = try missingStore.issueHistory()
        precondition(!absent.partial && noHistory.reports.isEmpty)
        let invalidStore = probeStore("METADATA")
        let invalidScan = try await HomeScan.inspect([.gradle], storage: invalidStore, project: nil, review: [], home: root)
        let failedRead = (try? invalidStore.issueHistory()) == nil
        print("invalid path reported", invalidScan.hasIssue(.gradle), failedRead)
        precondition(invalidScan.hasIssue(.gradle) && failedRead)
        // A file at a project or Gradle discovery level is not a failed directory read.
        let discoveryHome = root.resolvingSymlinksInPath()
        let project = discoveryHome.appendingPathComponent("Developer/Example")
        let derived = discoveryHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/Example")
        let index = derived.appendingPathComponent("Index.noindex")
        for dir in [project.appendingPathComponent(".gradle"), index] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for path in ["README.md", ".gradle/report.png", ".local"] {
            try Data().write(to: project.appendingPathComponent(path))
        }
        try Data().write(to: derived.appendingPathComponent("info.plist"))
        let discovery = SpecialtyInspection.discover(home: discoveryHome)
        precondition(discovery.issues.isEmpty && discovery.paths.map(\.path) == [index.path])
        let limited = SpecialtyInspection.discover(home: discoveryHome, directoryLimit: 2)
        precondition(limited.paths.map(\.path) == [index.path] && limited.issues[project.path] != nil)
        for i in 1...36 {
            let location = derived.deletingLastPathComponent().appendingPathComponent("Sample-\(i)")
            try files.createDirectory(at:location.appendingPathComponent("Index.noindex"),withIntermediateDirectories:true)
            try Data().write(to:location.appendingPathComponent("info.plist"))
        }
        let many = SpecialtyInspection.discover(home: discoveryHome)
        precondition(many.paths.count == 37 && many.issues.isEmpty)
        let reviewed = try await HomeScan.inspect([.caches], storage: store, project: nil, review: many.paths, home: root)
        precondition(reviewed.files(for: .caches).count == 37 && reviewed.eligibleBytes == 0)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        let archive = root.appendingPathComponent("fixture.zip")
        tar.arguments = ["--format", "ustar", "-czf", archive.path, "-C", root.path, "METADATA"]
        try tar.run()
        tar.waitUntilExit()
        precondition(tar.terminationStatus == 0)
        let data = try Data(contentsOf: archive)
        for index in 0..<129 {
            let file = cache.appendingPathComponent(String(format: "%032x", index))
            try data.write(to: file)
            try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -900)], ofItemAtPath: file.path)
        }
        precondition(ScanCategory.defaults == [.builds, .gradle, .projects, .archives, .caches])
        let emptyImages = try AndroidSystemImages.scan(home: root, environment: [:])
        precondition(emptyImages.count == 1 && emptyImages.first?.emptyResult == true)
        let unknown = try AndroidSystemImages.scan(home: root, environment: ["ANDROID_HOME":"relative"])
        precondition(unknown.first?.emptyResult != true)
        for name in ["Downloads", "Desktop"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent("Example.pkg"))
        }
        let downloads = try await HomeScan.inspect([.downloads], storage: store, project: nil, review: [], home: root)
        precondition(downloads.files(for: .downloads).count == 1 && downloads.files(for: .desktop).isEmpty)
        precondition(downloads.recommended.isEmpty && downloads.eligibleBytes > 0 && downloads.batch(downloads.recommended).bytes == 0 && downloads.discoveryIssues.isEmpty)
        let selectedDownloads = downloads.batch(downloads.ids(for: .downloads))
        precondition(selectedDownloads.count == 1 && selectedDownloads.bytes == downloads.eligibleBytes)
        let desktop = try await HomeScan.inspect([.desktop], storage: store, project: nil, review: [], home: root)
        precondition(desktop.files(for: .desktop).count == 1 && desktop.files(for: .downloads).isEmpty)
        precondition(desktop.files(for: .archives).isEmpty && desktop.recommended.isEmpty)
        print("PASS: Downloads and Desktop are opt-in, isolated and protect recent files")
        actor Updates {
            var values: [HomeScan.Progress] = []
            func append(_ value: HomeScan.Progress) { values.append(value) }
        }
        let updates = Updates()
        let _ = try await HomeScan.inspect([.gradle, .builds, .archives], storage: store, project: nil, review: [], home: root) {
            await updates.append($0)
        }
        let steps = await updates.values
        precondition(ScanCategory.allCases == [
            .gradle, .projects, .archives, .images,
            .builds, .caches, .runtimes,
            .downloads, .desktop, .duplicates, .largeFiles
        ])
        precondition(steps.map(\.active) == [.gradle, .archives, .builds, nil])
        precondition(steps.map { $0.completed.count } == [0,1,2,3])
        precondition(steps[0].snapshot.eligibleBytes == 0 && steps[1].snapshot.eligible(.gradle) > 0)
        precondition(steps[2].snapshot.eligibleBytes == steps[1].snapshot.eligibleBytes)
        precondition(steps[3].snapshot.eligibleBytes == steps[2].snapshot.eligibleBytes)
        let none = try await HomeScan.inspect([.builds], storage: store, project: nil, review: [], home: root)
        precondition(none.plans.isEmpty && none.artifacts.isEmpty)
        var scan = try await HomeScan.inspect([.gradle], storage: store, project: nil, review: [], home: root)
        precondition(scan.plans.count == 1 && scan.plans[0].eligibleCount == 129)
        let artifact = try store.specialtyStore.specialtySnapshot(archive, kind: .ndk27)
        scan.artifacts.append(.init(url: archive, kind: .ndk27, bytes: artifact.bytes, artifact: artifact, reason: "fixture"))
        let recommended = scan.batch(scan.recommended)
        precondition(recommended.count == 129 && recommended.files.isEmpty)
        let combined = scan.batch(scan.recommended.union(scan.ids(for: .archives)))
        precondition(combined.count == 130 && combined.bytes == recommended.bytes + artifact.bytes)
        precondition(scan.eligibleBytes == combined.bytes && scan.batch([]).count == 0)
        let (count, failure) = recommended.move(using: store)
        precondition(count == 129 && failure == nil && files.fileExists(atPath: archive.path))
        let receipts = try store.history().receipts
        let empty = try store.preview()
        precondition(receipts.count == 2 && empty.entries.isEmpty)
        let restored = try receipts.map { try store.restore($0).done }.reduce(0,+)
        let fresh = try store.preview()
        precondition(restored == 129 && fresh.eligibleBytes == scan.plans[0].eligibleBytes)
        var checks = 0
        let stopped = HomeBatch(plans: [fresh], files: []).execute(using: store) {
            checks += 1
            return checks > 1
        }
        precondition(stopped.moved == 128 && stopped.issues.count == 1)
        let pending = try store.history().receipts.first { $0.remaining > 0 }!
        let returned = try store.restore(pending)
        precondition(returned.done == 128)
        let journal = store.specialtyStore
        let oversized = CleanupReport(issues: Array(repeating: .init(path: String(repeating:"长",count:200),bytes:42,failed:true,reason:"test"),count:2000))
        try journal.saveIssues(oversized)
        try Data("{}".utf8).write(to: journal.journal.appendingPathComponent("broken.issues"))
        let history = try journal.issueHistory()
        precondition(history.unreadable == 1 && history.reports.count == 2 && history.reports.flatMap(\.issues).count == 2001)
        let overflow = CleanupReport(issues: [
            .init(path: "one", bytes: .max, failed: true, reason: "fixture"),
            .init(path: "two", bytes: 1, failed: true, reason: "fixture")
        ])
        try journal.saveIssues(overflow)
        var page = CleanupReport(moved: .max, issues: [.init(path: "three", bytes: 1, failed: true, reason: "fixture")])
        try journal.saveIssues(page)
        page.moved = 1
        try journal.saveIssues(page)
        let checkedHistory = try journal.issueHistory()
        precondition(checkedHistory.unreadable == 3 && checkedHistory.reports.count == 3)
        precondition(checkedHistory.reports.allSatisfy { !$0.summary.isEmpty })
        print("PASS: invalid sizes and overflowing history pages isolated")
        var partial = HomeScan()
        partial.projects = [ProjectProducts(root: root)]
        partial.projects[0].incomplete = true
        precondition(partial.partial && partial.hasIssue(.projects) && TaskFeedback.scan(partial).warning)
        let suite = "glade.feedback." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        defaults.set(["gradle"], forKey:ScanCategory.key)
        let model = ScanModel(cleanup:store, defaults:defaults)
        let projectRoot = root.appendingPathComponent("TestProject", isDirectory: true)
        try files.createDirectory(at: projectRoot, withIntermediateDirectories: false)
        let key = "projectSpaceBaselinesV1"
        let baseline = ProjectSpaceSnapshot(try ProjectUsage.scan(projectRoot))
        defaults.set(try JSONEncoder().encode(["incorrect-key": baseline]), forKey: key)
        model.scanProject(projectRoot)
        while model.projectRunning { await Task.yield() }
        let saved = try JSONDecoder().decode([String: ProjectSpaceSnapshot].self, from: defaults.data(forKey: key)!)
        precondition(saved.count == 1 && saved[projectRoot.standardizedFileURL.path]?.validSizes == true)
        model.scanProject(projectRoot)
        while model.projectRunning { await Task.yield() }
        precondition(model.projectSpace?.change == 0)
        print("PASS: isolated project baseline drops conflicting record keys")
        var feedback = [TaskFeedback]()
        model.taskFeedback = { if let value = $0 { feedback.append(value) } }
        let cancelStart = ContinuousClock.now
        model.scan()
        model.cancel()
        while model.running { try await Task.sleep(for:.milliseconds(20)) }
        print("Cancel latency", cancelStart.duration(to: .now))
        precondition(feedback.isEmpty)
        model.scan()
        while model.running { try await Task.sleep(for:.milliseconds(20)) }
        precondition(feedback.count == 1 && !feedback[0].warning)
        model.performCleanup()
        while model.cleanupRunning { try await Task.sleep(for:.milliseconds(20)) }
        precondition(feedback.map(\.identifier) == TaskFeedback.identifiers && !feedback[1].warning)
        precondition(model.lastMovedBytes == fresh.bytes && model.freeSpaceChange != nil)
        let rebuilt = cache.appendingPathComponent(fresh.entries[0].name)
        try data.write(to: rebuilt)
        try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -900)], ofItemAtPath: rebuilt.path)
        model.scan()
        while model.running { try await Task.sleep(for:.milliseconds(20)) }
        precondition(model.report?.replacedCount == 1)
        // The scan selected the rebuilt entry. Change it before cleanup so
        // the model publishes a real partial result, then restore nothing.
        try Data([1, 2, 3]).write(to: rebuilt)
        model.performCleanup()
        while model.cleanupRunning { await Task.yield() }
        precondition(model.incompleteMove && model.freeSpaceChange != nil)
        model.loadCleanupReceipts(androidRoots: [root], downloadDirectory: root)
        while model.cleanupRunning { await Task.yield() }
        precondition(model.incompleteMove && model.freeSpaceChange != nil)
        model.runAndroidRestore(finishOnly: false) { (.failure(CleanupError("restore blocked")), .init()) }
        while model.cleanupRunning { await Task.yield() }
        precondition(model.cleanupMessage == "restore blocked")
        print("previous warning and delta after failed restore", model.incompleteMove, model.freeSpaceChange != nil)
        precondition(!model.incompleteMove && model.freeSpaceChange == nil)
        model.applyScan(HomeScan(plans: [fresh]))
        model.performCleanup()
        while model.cleanupRunning { await Task.yield() }
        precondition(model.incompleteMove && model.freeSpaceChange != nil)
        model.runAndroidRestore(finishOnly: true) { (.success(.complete), .init()) }
        while model.cleanupRunning { await Task.yield() }
        print("previous warning and delta after finalization", model.incompleteMove, model.freeSpaceChange != nil)
        precondition(!model.incompleteMove && model.freeSpaceChange == nil)
        precondition(model.cleanupMessage == L("已原位恢复 Android 系统镜像。"))
        print("Home scan passed: scope, defaults, aggregate, 128/129, excluded archive, restore")
    }
}
