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
