import Darwin
import Foundation

let files = FileManager.default
let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    .appendingPathComponent("glade-specialty-check-\(UUID())", isDirectory: true)
defer { try? files.removeItem(at: root) }
let input = root.appendingPathComponent("downloads", isDirectory: true)
let trash = root.appendingPathComponent("Trash", isDirectory: true)
let support = root.appendingPathComponent("Support", isDirectory: true)
for url in [input, trash, support] {
    try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
}
let store = CleanupStorage(source: input, trash: trash, journal: support.appendingPathComponent("Glade/Specialty"),
                           usesSystemTrash: false)
let archive = input.appendingPathComponent("fixture.zip")
var bytes = Data(count: 2 * 1024 * 1024)
bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
try bytes.write(to: archive)
let cache = root.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)
try files.createDirectory(at: cache, withIntermediateDirectories: false)
let compilerFile = cache.appendingPathComponent("Fixture.sdkstatcache")
try (Data("STAT".utf8) + bytes).write(to: compilerFile)
let artifact = try store.specialtySnapshot(archive, kind: .ndk27)
let compiler = try store.specialtySnapshot(cache, kind: .xcodeCache)
precondition(artifact.bytes > 0 && compiler.bytes > 0)
let opened = open(archive.path, O_RDONLY | O_CLOEXEC)
precondition(opened >= 0)
let seenOpen = try SpecialtyInspection.hasOpenHandles(artifact)
precondition(seenOpen)
do {
    _ = try store.moveSpecialty([artifact])
    fatalError("In-use archive was moved")
} catch {
    precondition(files.fileExists(atPath: archive.path))
}
close(opened)

let busyCache = open(compilerFile.path, O_RDONLY | O_CLOEXEC)
let seenNestedOpen = try SpecialtyInspection.hasOpenHandles(compiler)
precondition(busyCache >= 0 && seenNestedOpen)
close(busyCache)

// A late failure must return the first item, without overwriting new files.
var checks = 0
do {
    _ = try store.moveSpecialty([artifact, compiler], busy: { _ in
        checks += 1
        return checks == 4
    })
    fatalError("Late use was missed")
} catch {
    let partial = try store.specialtyReceipts().first!
    let stage = store.journal.appendingPathComponent(partial.batch.name)
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stage.path)
    func descriptorCount() -> Int { (0..<1024).filter { fcntl(Int32($0), F_GETFD) >= 0 }.count }
    let before = descriptorCount()
    for _ in 0..<8 {
        let history = try store.specialtyHistory()
        precondition(history.unreadable == 1)
    }
    let delta = descriptorCount() - before
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stage.path)
    print("late failure: remaining", partial.remaining, "leaked", delta)
    precondition(delta == 0 && partial.remaining == 0 && partial.restored == 1)
    let recovered = try Data(contentsOf: archive)
    precondition(recovered == bytes)
}
let conflictArtifact = try store.specialtySnapshot(archive, kind: .ndk27)
checks = 0
do {
    _ = try store.moveSpecialty([conflictArtifact, compiler], busy: { _ in
        checks += 1
        if checks == 4 { try Data("new".utf8).write(to: archive, options: .withoutOverwriting) }
        return checks == 4
    })
    fatalError("missing conflict")
} catch {
    let kept = try Data(contentsOf: archive)
    let receipt = try store.specialtyReceipts().first { $0.remaining == 1 }!
    precondition(kept == Data("new".utf8) && !receipt.inTrash)
    try files.removeItem(at: archive)
    let count = try store.restoreSpecialty(receipt.id)
    precondition(count == 1)
}
// Production supplies onIssue. A failed final handoff must also roll back
// when individual errors are normally collected instead of thrown.
let noTrash = CleanupStorage(source: input, trash: root.appendingPathComponent("absent"),
                             journal: store.journal, usesSystemTrash: false)
let pending = try store.specialtySnapshot(archive, kind: .ndk27)
var held = [String]()
do {
    _ = try noTrash.moveSpecialty([pending], onIssue: { item, _, _ in held.append(item.id) }, busy: { _ in false })
    fatalError("unavailable Trash accepted")
} catch {
    let original = try Data(contentsOf: archive)
    precondition(held.isEmpty && original == bytes)
}
let cleanArchive = try store.specialtySnapshot(archive, kind: .ndk27)
let batchBytes = cleanArchive.bytes + compiler.bytes
// Real builds or emulators on the host must block the default operation.
// Exercise the isolated fixtures with their actual handle checks in that case.
let hostBusy = try SpecialtyInspection.inUse(cleanArchive) || SpecialtyInspection.inUse(compiler)
let id: UUID
if hostBusy {
    do {
        _ = try store.moveSpecialty([cleanArchive, compiler])
        fatalError("Expected host activity to block this move")
    } catch {
        precondition(files.fileExists(atPath: archive.path) && files.fileExists(atPath: cache.path))
    }
    id = try store.moveSpecialty([cleanArchive, compiler], busy: SpecialtyInspection.hasOpenHandles)
} else {
    id = try store.moveSpecialty([cleanArchive, compiler])
}
// Finder chose a suffix but the last location write did not persist.
let originalBatch = trash.appendingPathComponent("Glade-Specialty-" + id.uuidString)
let renamedBatch = trash.appendingPathComponent(originalBatch.lastPathComponent + " 57")
try files.moveItem(at: originalBatch, to: renamedBatch)
try files.createDirectory(at: originalBatch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
let outsideBatch = root.appendingPathComponent(renamedBatch.lastPathComponent)
try files.moveItem(at: renamedBatch, to: outsideBatch)
let outsideRestore = try? store.restoreSpecialty(id)
precondition(outsideRestore == nil && files.fileExists(atPath: outsideBatch.path))
try files.moveItem(at: outsideBatch, to: renamedBatch)
let rediscovered = try store.specialtyReceipts().first { $0.id == id }
print("renamed batch remaining", rediscovered?.remaining ?? -1)
precondition(rediscovered?.remaining == 2)
let moved = try store.specialtyReceipts().first { $0.id == id }!
precondition(!files.fileExists(atPath: archive.path) && !files.fileExists(atPath: cache.path))
precondition(moved.inTrash && moved.remaining == 2 && moved.releasedBytes == 0)
precondition(moved.batch.artifacts.reduce(0) { $0 + $1.bytes } == batchBytes)
try Data("conflict".utf8).write(to: archive)
var movedOnRestore = 0
let restoredFirst = try store.restoreSpecialty(id) { movedOnRestore += 1 }
precondition(movedOnRestore == 1)
let occupyingData = try Data(contentsOf: archive)
let compilerRestored = try Data(contentsOf: compilerFile)
precondition(restoredFirst == 1 && occupyingData == Data("conflict".utf8))
precondition(compilerRestored == Data("STAT".utf8) + bytes)
try files.removeItem(at: archive)
let restoredLast = try store.restoreSpecialty(id) { movedOnRestore += 1 }
precondition(movedOnRestore == 2)
let original = try Data(contentsOf: archive)
let finished = try store.specialtyReceipts().first { $0.id == id }!
precondition(restoredLast == 1 && original == bytes)
precondition(finished.remaining == 0 && finished.restored == 2 && finished.releasedBytes == nil)

// A later user rename or rebuild must not erase a completed restore.
let parked = input.appendingPathComponent("renamed.zip")
try files.moveItem(at: archive, to: parked)
let reopened = try store.specialtyReceipts().first { $0.id == id }!
// Old pending markers must not be counted without an identity match.
let marker = store.journal.appendingPathComponent(id.uuidString + "-0.restore")
try Data("true".utf8).write(to: marker)
let pendingOnly = try store.specialtyReceipts().first { $0.id == id }!
precondition(pendingOnly.restored == 1)
try files.moveItem(at: parked, to: archive)
let legacy = try store.specialtyReceipts().first { $0.id == id }!
precondition(legacy.restored == 2)
print("restored after later rename", reopened.restored)
precondition(reopened.restored == 2)

let symlink = cache.appendingPathComponent("Linked.sdkstatcache")
try files.createSymbolicLink(at: symlink, withDestinationURL: archive)
do {
    _ = try store.specialtySnapshot(cache, kind: .xcodeCache)
    fatalError("Cache with a symlink was accepted")
} catch {}
print("Specialty checks passed: open handles, late use, durable staging, exclusive restore, byte accounting (\(batchBytes) moved; 0 freed)")

let derived = root.appendingPathComponent("Example App")
let workspace = root.appendingPathComponent("Example.xcodeproj")
precondition(!SpecialtyInspection.usesBuildRoot("p42\nn\(derived.path)-other/build.db\nn/usr/bin/swift", root: derived, workspace: workspace))
precondition(SpecialtyInspection.usesBuildRoot("p42\nn\(derived.path)/Build/build.db", root: derived, workspace: workspace))
precondition(SpecialtyInspection.usesBuildRoot("p42\nn\(workspace.path)/project.pbxproj", root: derived, workspace: workspace))
print("PASS: build directory, workspace and unrelated compiler paths")

// An external writer can replace a name while the final occupancy probe runs.
do {
    let path = input.appendingPathComponent("race.zip")
    try bytes.write(to: path)
    let selected = try store.specialtySnapshot(path, kind: .ndk27)
    let replacement = Data("not selected".utf8)
    var probes = 0
    _ = try? store.moveSpecialty([selected], busy: { _ in
        probes += 1
        if probes == 2 { try replacement.write(to: path, options: .atomic) }
        return false
    })
    let kept = try? Data(contentsOf: path)
    print("late occupancy replacement preserved", kept == replacement)
    precondition(probes == 2 && kept == replacement, "cleanup moved a replacement")
}

do {
    let path = input.appendingPathComponent("restore-race.zip")
    try bytes.write(to: path)
    let selected = try store.specialtySnapshot(path, kind: .ndk27)
    let batch = try store.moveSpecialty([selected], busy: { _ in false })
    let replacement = Data("new user file".utf8)
    var moved = false
    let result = try? store.restoreSpecialty(batch) {
        moved = true
        try! replacement.write(to: path, options: .atomic)
    }
    let kept = try? Data(contentsOf: path)
    print("specialty restore replacement preserved", kept == replacement)
    precondition(moved && result == nil && kept == replacement, "restore rollback moved a replacement")
}

do {
    let paths = ["a.zip", "b.zip"].map { input.appendingPathComponent($0) }
    for path in paths { try bytes.write(to: path) }
    let rows = try paths.map { try store.specialtySnapshot($0, kind: .ndk27) }
    let batchID = try store.moveSpecialty(rows, busy: { _ in false })
    let shown = try store.specialtyReceipts().first { $0.id == batchID }!.batch
    let manifest = store.journal.appendingPathComponent(batchID.uuidString + ".json")
    let saved = try Data(contentsOf: manifest)
    let changed = SpecialtyBatch(id: batchID, date: shown.date, artifacts: [rows[0]], staging: shown.staging)
    let other = try JSONEncoder().encode(changed)
    try other.write(to: manifest, options: .atomic)
    precondition((try? store.restoreSpecialty(batchID, expected: shown)) == nil)
    precondition(!files.fileExists(atPath: paths[0].path))
    try saved.write(to: manifest, options: .atomic)
    let partial = try? store.restoreSpecialty(batchID, expected: shown) {
        try! other.write(to: manifest, options: .atomic)
    }
    precondition(partial == nil && files.fileExists(atPath: paths[0].path) && !files.fileExists(atPath: paths[1].path))
    try saved.write(to: manifest, options: .atomic)
    let resumed = try store.restoreSpecialty(batchID, expected: shown)
    let history = try store.specialtyReceipts().first { $0.id == batchID }
    precondition(resumed == 1 && history?.restored == 2 && history?.remaining == 0)
    print("PASS: stale manifest rejected, interrupted restore resumes without duplicate moves")
}

do {
    let path = input.appendingPathComponent("cross-batch.zip")
    try bytes.write(to: path)
    let row = try store.specialtySnapshot(path, kind: .ndk27)
    let repeated = HomeBatch(plans: [], files: Array(repeating: row, count: 25))
    let report = repeated.execute(using: store)
    print("cross-batch repeated path moved", report.moved)
    precondition(report.moved == 0 && !report.issues.isEmpty && files.fileExists(atPath: path.path))
}
