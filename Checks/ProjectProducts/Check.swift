import Darwin
import Foundation

@main
enum ProjectProductCheck {
    static func main() async throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp/glade-products-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: home) }
        let root = home.appendingPathComponent("Developer/Example", isDirectory: true)
        let module = root.appendingPathComponent("app")
        let target = module.appendingPathComponent("build/intermediates/dex/debug")
        let file = target.appendingPathComponent("classes.dex")
        let trash = home.appendingPathComponent("Trash")
        for dir in [target,trash,home.appendingPathComponent("Support")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let store = CleanupStorage(source: home, trash: trash, journal: home.appendingPathComponent("Support/Glade/Cleanup"), usesSystemTrash: false)
        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C",root.path] + args
            try p.run()
            p.waitUntilExit()
            precondition(p.terminationStatus == 0)
        }
        try git(["init","-q"])
        try Data("build/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data().write(to: root.appendingPathComponent("settings.gradle"))
        try Data().write(to: module.appendingPathComponent("build.gradle"))
        let payload = Data("dex\n035\0".utf8) + Data(count: 65536)
        try payload.write(to: file)
        var inherited = ProcessInfo.processInfo.environment
        inherited["GIT_CONFIG_COUNT"] = "1"
        inherited.removeValue(forKey: "GIT_CONFIG_KEY_0")
        inherited["GIT_DIR"] = home.appendingPathComponent("wrong.git").path
        let ignored = try ProjectProducts.ignored([target], in: root, environment: inherited)
        precondition(ignored)
        var failure = ProjectProducts(root: root)
        let allowed = failure.checkGit { try ProjectProducts.ignored([target], in: home, environment: inherited) }
        precondition(!allowed && failure.gitCheckFailed)
        precondition(failure.failedRepositories.contains(home))
        let keep = root.appendingPathComponent("release.apk")
        try payload.write(to: keep)
        try payload.write(to: root.appendingPathComponent("system.img"))
        let scan = try await HomeScan.inspect([.projects], storage: store, project: nil, review: [], home: home)
        let ids = scan.ids(for: .projects)
        precondition(ids.count == 1 && scan.recommended.isEmpty && scan.ids(for: .archives).isEmpty)
        precondition(scan.projects.first!.devices > 0 && scan.projects.first!.evidence > 0)
        let batch = scan.batch(ids)
        precondition(batch.bytes == scan.eligibleBytes && batch.bytes > 0)
        let changed = target.appendingPathComponent("source.swift")
        try Data().write(to: changed)
        precondition(batch.move(using: store).0 == 0)
        let rejected = try ProjectProducts.scan(root, storage: store, paths: [])
        precondition(rejected.products.isEmpty)
        try fm.removeItem(at: changed)
        let next = try await HomeScan.inspect([.projects], storage: store, project: nil, review: [], home: home)
        let ready = next.batch(ids)
        precondition(ready.count == 1)
        let fd = open(file.path,O_RDONLY)
        precondition(fd >= 0 && ready.move(using: store).0 == 0)
        close(fd)
        let moved = ready.move(using: store)
        precondition(moved.0 == 1 && moved.1 == nil && !fm.fileExists(atPath: file.path))
        let broken = store.specialtyStore.journal.appendingPathComponent(UUID().uuidString + ".json")
        try Data("{}".utf8).write(to: broken)
        let history = try store.specialtyStore.specialtyHistory()
        precondition(history.unreadable == 1 && history.receipts.count == 1)
        let receipt = history.receipts[0]
        let restored = try store.specialtyStore.restoreSpecialty(receipt.id)
        let contents = try Data(contentsOf: file)
        precondition(restored == 1 && contents == payload && fm.fileExists(atPath: keep.path))
        var expectedIgnored = Set<String>()
        if CommandLine.arguments.contains("--benchmark") {
            var files = [URL]()
            for index in 0..<24 {
                let app = root.appendingPathComponent("module-\(index)")
                let dex = app.appendingPathComponent("build/intermediates/dex/debug/classes.dex")
                try fm.createDirectory(at: dex.deletingLastPathComponent(), withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                try Data().write(to: app.appendingPathComponent("build.gradle"))
                try payload.write(to: dex)
                files.append(dex)
            }
            let products = try ProjectProducts.scan(root, storage: store, paths: []).products.filter {
                ProjectProducts.module($0.url).lastPathComponent.hasPrefix("module-")
            }
            precondition(products.count == 24)
            expectedIgnored = Set(products.map(\.id))
            let held = open(files[23].path, O_RDONLY)
            precondition(held >= 0)
            let blocked = try? store.specialtyStore.moveSpecialty(products)
            precondition(blocked == nil && files.allSatisfy { fm.fileExists(atPath: $0.path) })
            close(held)
            // Force a late conflict after the first rename. Verify the payload
            // went directly into simulated Trash and was returned on failure.
            var sawDirect = false
            let pair = Array(products.prefix(2))
            let aborted = try? store.specialtyStore.moveSpecialty(pair, busy: { item in
                guard item.id == pair[1].id, !fm.fileExists(atPath: pair[0].url.path) else { return false }
                let batches = try fm.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)
                sawDirect = batches.contains { fm.fileExists(atPath: $0.appendingPathComponent("0/debug/classes.dex").path) }
                return true
            })
            precondition(aborted == nil && sawDirect && files.allSatisfy { fm.fileExists(atPath: $0.path) })
            let refreshed = try products.map { try store.specialtyStore.specialtySnapshot($0.url, kind: $0.kind) }
            let start = Date()
            let id = try store.specialtyStore.moveSpecialty(refreshed)
            let elapsed = Date().timeIntervalSince(start)
            precondition(files.allSatisfy { !fm.fileExists(atPath: $0.path) })
            let count = try store.specialtyStore.restoreSpecialty(id)
            precondition(count == 24 && files.allSatisfy { (try? Data(contentsOf: $0)) == payload })
            print("24 modules, move seconds:", elapsed, "restored:", count)
        }
        try git(["add","-f",file.path])
        let stillIgnored = try ProjectProducts.ignored([target], in: root, environment: inherited)
        precondition(!stillIgnored)
        let tracked = try ProjectProducts.scan(root, storage: store, paths: [])
        // Only the original app module was added to Git. Restored siblings remain ignored.
        precondition(tracked.products.count == expectedIgnored.count)
        precondition(Set(tracked.products.map(\.id)) == expectedIgnored)
        print("PASS: opt-in, protected files, changed directory, open handle, simulated Trash, corrupt sibling receipt, byte-exact restore, Git index")
    }
}
