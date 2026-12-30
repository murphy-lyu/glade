import Foundation

@main
enum HomeScanCheck {
    static func main() async throws {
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
        precondition(ScanCategory.defaults == [.builds, .gradle, .archives, .caches])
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
        precondition(steps.map(\.active) == [.builds, .gradle, .archives, nil])
        precondition(steps.map { $0.completed.count } == [0,1,2,3])
        precondition(steps[1].snapshot.eligibleBytes == 0 && steps[2].snapshot.eligibleBytes > 0)
        precondition(steps[3].snapshot.eligibleBytes == steps[2].snapshot.eligibleBytes)
        let none = try await HomeScan.inspect([.builds], storage: store, project: nil, review: [], home: root)
        precondition(none.plans.isEmpty && none.artifacts.isEmpty)
        var scan = try await HomeScan.inspect([.gradle], storage: store, project: nil, review: [], home: root)
        precondition(scan.plans.count == 1 && scan.plans[0].eligibleCount == 129)
        let artifact = try store.specialtyStore.specialtySnapshot(archive, kind: .ndk27)
        scan.artifacts.append(.init(url: archive, kind: .ndk27, bytes: artifact.bytes, artifact: artifact, reason: "fixture"))
        let recommended = scan.batch(scan.recommended)
        precondition(recommended.count == 128 && recommended.files.isEmpty)
        let combined = scan.batch(scan.recommended.union(scan.ids(for: .archives)))
        precondition(combined.count == 129 && combined.bytes == recommended.bytes + artifact.bytes)
        precondition(scan.eligibleBytes > combined.bytes && scan.batch([]).count == 0)
        let (count, failure) = recommended.move(using: store)
        precondition(count == 128 && failure == nil && files.fileExists(atPath: archive.path))
        let receipt = try store.history().receipts.first!
        let restored = try store.restore(receipt)
        let fresh = try store.preview()
        precondition(restored.done == 128 && fresh.eligibleBytes == scan.plans[0].eligibleBytes)
        print("Home scan passed: scope, defaults, aggregate, 128/129, excluded archive, restore")
    }
}
