import Darwin
import Foundation

@main
enum ProjectRetirementCheck {
    static func main() async throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp/glade-retirement-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: home) }
        let root = home.appendingPathComponent("Developer/Example", isDirectory: true)
        let sdk = home.appendingPathComponent("Library/Android/sdk", isDirectory: true)
        let trash = home.appendingPathComponent("Trash")
        func create(_ url: URL) throws {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        for dir in [root, trash, home.appendingPathComponent("Support")] { try create(dir) }
        let store = CleanupStorage(source: home, trash: trash, journal: home.appendingPathComponent("Support/Glade/Cleanup"), usesSystemTrash: false)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C",root.path,"init","-q"]
        try git.run()
        git.waitUntilExit()
        precondition(git.terminationStatus == 0)
        try Data(".local/\n.worktrees/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        let ndk = root.appendingPathComponent(".worktrees/check/.gradle/test-sdk/ndk/25.1.1")
        let keeper = sdk.appendingPathComponent("ndk/25.1.1")
        for dir in [ndk,keeper] {
            try create(dir)
            try Data("Pkg.Revision = 25.1.1".utf8).write(to: dir.appendingPathComponent("source.properties"))
            try Data("build".utf8).write(to: dir.appendingPathComponent("ndk-build"))
            try fm.createSymbolicLink(atPath: dir.appendingPathComponent("alias").path, withDestinationPath: "ndk-build")
        }
        let data = Data(repeating: 42, count: 1_100_000)
        for path in [".local/A/robolectric-sdks/android-all-test.jar",".local/B/robolectric-sdks/android-all-test.jar",
                     ".worktrees/a/review/test.apk",".worktrees/b/review/test.apk",".local/check/review/release.apk",
                     ".local/check/review/other.apk"] {
            let url = root.appendingPathComponent(path)
            try create(url.deletingLastPathComponent())
            let payload = path.contains("other") ? Data(repeating: 1,count:data.count) :
                path.hasSuffix(".jar") ? data + Data([1]) : data
            try payload.write(to: url)
        }
        func scan(_ paths: [String] = []) throws -> [SpecialtyArtifact] {
            try ProjectProducts.scan(root, storage: store, paths: paths, sdk: sdk).products
        }
        let report = try await HomeScan.inspect([.projects], storage: store, project: nil, review: [], home: home)
        let selected = report.ids(for: .projects)
        precondition(report.recommended.isEmpty && !selected.isEmpty && report.ids(for: .archives).isEmpty)
        precondition(report.batch(selected).bytes == report.eligibleBytes)
        let initial = try scan()
        precondition(Set(initial.map(\.id)) == selected)
        let tool = initial.first { $0.kind == .privateNDK }!
        let jar = initial.first { $0.kind == .testDependency }!
        let package = initial.first { $0.kind == .testCopy }!
        precondition(!initial.contains { $0.url.lastPathComponent != "test.apk" && $0.kind == .testCopy })
        let busy = try scan([jar.url.path,tool.url.path])
        precondition(!busy.contains { $0.kind == .privateNDK || $0.kind == .testDependency })
        let risk = HomeSelection(trash: HomeBatch(plans: [], files: [tool]), runtimes: [], android: nil)
        precondition(risk.needsConfirmation)
        let ci = root.appendingPathComponent(".worktrees/b/ci/pipeline.yml")
        try create(ci.deletingLastPathComponent())
        try Data("sdk: test-sdk".utf8).write(to:ci)
        precondition(HomeBatch(plans: [], files: [tool]).move(using: store).0 == 0)
        try fm.removeItem(at:ci)
        let config = root.appendingPathComponent("local.properties")
        try Data("sdk.dir=test-sdk".utf8).write(to:config)
        precondition(HomeBatch(plans: [], files: [tool]).move(using: store).0 == 0)
        try fm.removeItem(at:config)
        try Data("replaced".utf8).write(to:jar.survivor!.url)
        precondition(HomeBatch(plans: [], files: [jar]).move(using: store).0 == 0)
        let script = root.appendingPathComponent("verify.sh")
        try Data("check review/test.apk".utf8).write(to:script)
        precondition(HomeBatch(plans: [],files:[package]).move(using: store).0 == 0)
        try fm.removeItem(at:script)
        let fd = open(package.url.path,O_RDONLY)
        precondition(fd >= 0 && HomeBatch(plans: [],files:[package]).move(using: store).0 == 0)
        close(fd)
        let batch = HomeBatch(plans: [], files: [package,tool])
        let outcome = batch.move(using: store)
        guard outcome.0 == 2 else { throw CleanupError(outcome.1 ?? "move failed") }
        precondition(fm.fileExists(atPath:keeper.path) && fm.fileExists(atPath:package.survivor!.url.path))
        let receipt = try store.specialtyStore.specialtyReceipts().first!
        let restored = try store.specialtyStore.restoreSpecialty(receipt.id)
        let actual = try Data(contentsOf: package.url)
        let link = try fm.destinationOfSymbolicLink(atPath:ndk.appendingPathComponent("alias").path)
        precondition(restored == 2 && actual == data && link == "ndk-build")
        try Data("different".utf8).write(to:keeper.appendingPathComponent("ndk-build"))
        let different = try scan()
        precondition(!different.contains { $0.kind == .privateNDK })
        print("PASS: matching payloads, protected releases, busy worktrees, changed keeper, SDK references, simulated Trash and restore")
    }
}
