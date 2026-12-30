import Darwin
import Foundation

@main enum WorkspaceDiscoveryCheck {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp/glade-discovery-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at:home) }
        func write(_ path: String, _ data: Data = Data()) throws {
            let url = home.appendingPathComponent(path)
            try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try data.write(to:url)
        }
        let repo = "Documents/Projects/Nested/Compiler"
        let root = home.appendingPathComponent(repo,isDirectory:true)
        try write(repo + "/.gitignore",Data(".build/\nbuild/\n".utf8))
        let git = Process()
        git.executableURL = URL(fileURLWithPath:"/usr/bin/git")
        git.arguments = ["-C",root.path,"init","-q"]
        try git.run()
        git.waitUntilExit()
        precondition(git.terminationStatus == 0)
        try write("Work/2026/Sample/Package.swift")
        try write("Work/2026/node_modules/Test/Package.swift")
        try write("Work/2026/False/package.json")
        try fm.createSymbolicLink(at:home.appendingPathComponent("Alias"),withDestinationURL:root)
        try write("Documents/lab/a/b/c/d/e/f/g/h/i/Deep/Package.swift")
        try write("Documents/lab/src/main/java/test/Package.swift")
        let inventory = WorkspaceDiscovery.scan(home:home,project:nil)
        precondition(Set(inventory.repositories.map { $0.root.lastPathComponent }) == ["Compiler","Sample","Deep"])
        precondition(GitRepositoryInventory.scan(home:home,projectRoot:nil,locations:GitRepositoryInventory.backgroundLocations).repositories.isEmpty)
        let cache = repo + "/.build/arbitrary-name/fixture/"
        try write(cache+"modules.timestamp")
        try write(cache+"ABC/X.pcm",Data("CPCH".utf8)+Data(count:128))
        let record = "---\npath: '/SDK/prebuilt-modules/27.3/AppKit.swiftmodule/arm64-apple-macos.swiftmodule'\ndependencies:\n  - mtime: 1\nversion: 1\n...\n"
        try write(cache+"AppKit-ABC.swiftmodule",Data(record.utf8))
        try write(repo+"/settings.gradle")
        try write(repo+"/app/build.gradle")
        try write(repo+"/app/build/intermediates/compile_app_classes_jar/debug/bundle/classes.jar",Data([80,75,3,4])+Data(count:64))
        try write(repo+"/app/build/intermediates/runtime_app_classes_jar/debug/bundle/classes.jar",Data("source".utf8))
        try write(repo+"/app/build/outputs/mapping/release/mapping.txt",Data(count:1200000))
        try write("Trash/placeholder")
        try write("Support/placeholder")
        let storage = CleanupStorage(source:home,trash:home.appendingPathComponent("Trash"),journal:home.appendingPathComponent("Support/Glade/Cleanup"),usesSystemTrash:false)
        let scan = try await HomeScan.inspect([.projects],storage:storage,project:nil,review:[],home:home)
        precondition(scan.ids(for:.projects).count == 2 && scan.recommended.isEmpty)
        let modules = scan.artifacts.first { $0.kind == .swiftModules }!.artifact!
        try write(cache+"secret.swift")
        precondition(HomeBatch(plans: [],files:[modules]).move(using:storage).0 == 0)
        try fm.removeItem(at:home.appendingPathComponent(cache+"secret.swift"))
        let again = try ProjectProducts.scan(root,storage:storage,paths:[])
        let id = try storage.specialtyStore.moveSpecialty(again.products)
        let restored = try storage.specialtyStore.restoreSpecialty(id)
        precondition(restored == 2)
        // A stale worktree must not invalidate sibling caches. Exercise six
        // direct-to-Trash batches, then repeat the scan before restoring.
        let stale = repo + "/.local/backup/old-worktree"
        try write(stale + "/.git", Data("gitdir: ../absent/metadata\n".utf8))
        try write(stale + "/settings.gradle")
        try write(stale + "/app/build.gradle")
        try write(stale + "/app/build/intermediates/compile_app_classes_jar/debug/bundle/classes.jar",
                  Data([80,75,3,4])+Data(count:64))
        for index in 1..<128 {
            let folder = repo + "/.build/test-\(index)/modules/"
            try write(folder+"modules.timestamp")
            try write(folder+"ABC/X.pcm",Data("CPCH".utf8)+Data(count:128))
        }
        let many = try ProjectProducts.scan(root,storage:storage,paths:[])
        precondition(many.failedRepositories.map { $0.lastPathComponent } == ["old-worktree"])
        let caches = many.products.filter { $0.kind == .swiftModules }
        precondition(caches.count == 128)
        let outcome = HomeBatch(plans:[], files:caches).move(using:storage)
        precondition(outcome.0 == 128 && outcome.1 == nil, outcome.1 ?? "partial")
        let remaining = try ProjectProducts.scan(root,storage:storage,paths:[])
        precondition(remaining.products.map(\.kind) == [.androidIntermediate])
        var returned = 0
        for receipt in try storage.specialtyStore.specialtyReceipts() where receipt.remaining > 0 {
            returned += try storage.specialtyStore.restoreSpecialty(receipt.id)
        }
        precondition(returned == 128)
        print("PASS: stale worktree isolated, moved 128 Swift caches, zero on rescan, restored 128")
        // Reproduce a mixed first batch and verify that missing indices do not
        // shift the original paths in recovery records.
        let fresh = try ProjectProducts.scan(root,storage:storage,paths:[]).products
        let android = fresh.first { $0.kind == .androidIntermediate }!
        let swift = Array(fresh.filter { $0.kind == .swiftModules }.prefix(27))
        let held = open(swift[0].url.appendingPathComponent("modules.timestamp").path,O_RDONLY)
        precondition(held >= 0)
        let changed = swift[2].url.appendingPathComponent("unexpected.swift")
        try Data("protect".utf8).write(to:changed)
        let mixed = HomeBatch(plans:[], files:[android] + swift)
        let partial = mixed.execute(using:storage)
        close(held)
        precondition(partial.moved == 26 && partial.issues.count == 2 && !partial.logFailed)
        precondition(Set(partial.issues.map(\.path)) == [swift[0].id, swift[2].id])
        precondition(partial.movedBytes + partial.issues.reduce(0) { $0 + $1.bytes } == mixed.bytes)
        let saved = try storage.specialtyStore.issueReports()
        precondition(saved.contains { $0.moved == 26 && $0.issues.count == 2 })
        precondition(fm.fileExists(atPath: changed.path) && fm.fileExists(atPath: swift[0].id))
        precondition(!fm.fileExists(atPath: swift[26].id) && !fm.fileExists(atPath: android.id))
        let occupied = swift[1].url
        try fm.createDirectory(at:occupied,withIntermediateDirectories:false)
        let newFile = occupied.appendingPathComponent("rebuilt")
        try Data([42]).write(to:newFile)
        var restoredMixed = 0
        for receipt in try storage.specialtyStore.specialtyReceipts() where receipt.remaining > 0 {
            restoredMixed += try storage.specialtyStore.restoreSpecialty(receipt.id)
        }
        precondition(restoredMixed == 25 && (try? Data(contentsOf:newFile)) == Data([42]))
        try fm.removeItem(at:occupied)
        try fm.removeItem(at:changed)
        let last = try storage.specialtyStore.specialtyReceipts().first { $0.remaining == 1 }!
        let lastCount = try storage.specialtyStore.restoreSpecialty(last.id)
        precondition(lastCount == 1)
        // Hold the first payload open only once it has arrived in simulated Trash.
        let restoredFiles = try ProjectProducts.scan(root,storage:storage,paths:[]).products
        let pair = Array(restoredFiles.filter { $0.kind == .swiftModules }.prefix(2))
        var observer: Int32 = -1
        let direct = try storage.specialtyStore.moveSpecialty(pair) { item in
            if item.id == pair[1].id && !fm.fileExists(atPath:pair[0].id) {
                let batches = try fm.contentsOfDirectory(at:storage.trash,includingPropertiesForKeys:nil)
                for batch in batches {
                    observer = open(batch.appendingPathComponent("0/modules.timestamp").path,O_RDONLY)
                    if observer >= 0 { break }
                }
            }
            return false
        }
        precondition(observer >= 0 && pair.allSatisfy { !fm.fileExists(atPath:$0.id) })
        close(observer)
        let pairCount = try storage.specialtyStore.restoreSpecialty(direct)
        precondition(pairCount == 2)
        print("PASS: mixed 28, moved 26, held 1, changed 1, journal, later batch, conflict, post-move observer")
        let data = Data(repeating:43,count:1200000)
        try write("Documents/Original.pdf",data)
        try write("Documents/Copy.pdf",data)
        var altered = data
        altered[27000] = 9
        let unreadable = home.appendingPathComponent("Documents/Original.pdf")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        let failedScan = try await HomeScan.inspect([.duplicates],storage: storage,project: nil,review: [],home: home)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path)
        precondition(failedScan.partial && failedScan.hasIssue(.duplicates))
        precondition(failedScan.issuesByCategory[.duplicates]?[unreadable.path] != nil)
        print("PASS: duplicate-only scan flags unreadable sample")
        try write("Documents/Different.pdf",altered)
        try write("Documents/Hard.pdf",data)
        try fm.linkItem(at:home.appendingPathComponent("Documents/Hard.pdf"),to:home.appendingPathComponent("Documents/Link.pdf"))
        try write(repo+"/Tracked.pdf",data)
        var issues = [String:String]()
        try write("Documents/mapping.txt",data)
        try write("Documents/classes.jar",data)
        let docs = try DocumentAudit.scan(home:home,scope:[.duplicates,.largeFiles],storage:storage,issues:&issues,threshold:1000000)
        precondition(docs.filter { ["mapping.txt","classes.jar"].contains($0.url.lastPathComponent) && $0.selectable == nil }.count == 3)
        let selectable = docs.compactMap(\.selectable)
        precondition(selectable.count == 2 && selectable.filter { $0.kind == .largeDocument }.count == 1)
        let duplicate = selectable.first { $0.kind == .duplicateDocument }!
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let model = ScanModel(cleanup:storage,defaults:defaults)
        model.toggleScope(.duplicates)
        model.applyScan(HomeScan(artifacts:docs))
        precondition(model.selection.isEmpty)
        model.toggleSelection([duplicate.id])
        precondition(model.homeSelection.documents.count == 1)
        model.performCleanup()
        precondition(!model.cleanupRunning)
        let store = storage.specialtyStore
        let moved = try store.moveSpecialty([duplicate])
        let count = try store.restoreSpecialty(moved)
        precondition(count == 1)
        let refresh = try DocumentAudit.scan(home:home,scope:[.duplicates],storage:storage,issues:&issues)
        let candidate = refresh.first!.selectable!
        try altered.write(to:candidate.survivor!.url)
        precondition(HomeBatch(plans:[],files:[candidate]).move(using:storage).0 == 0)
        print("PASS: custom roots, protected background, symlinks, JAR and PCM checks, mixed content, hard links, duplicates, manual confirmation, survivor changes and restore")
    }
}
