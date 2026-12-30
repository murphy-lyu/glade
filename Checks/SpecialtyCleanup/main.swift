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

// A late occupancy change after the first move must leave a recoverable batch.
var checks = 0
do {
    _ = try store.moveSpecialty([artifact, compiler]) { _ in
        checks += 1
        return checks == 4
    }
    fatalError("Late use was missed")
} catch {
let partial = try store.specialtyReceipts().first!
    precondition(!partial.inTrash && partial.remaining == 1 && partial.releasedBytes == nil)
let restored = try store.restoreSpecialty(partial.id)
    precondition(restored == 1)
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
let moved = try store.specialtyReceipts().first { $0.id == id }!
precondition(!files.fileExists(atPath: archive.path) && !files.fileExists(atPath: cache.path))
precondition(moved.inTrash && moved.remaining == 2 && moved.releasedBytes == 0)
precondition(moved.batch.artifacts.reduce(0) { $0 + $1.bytes } == batchBytes)
try Data("conflict".utf8).write(to: archive)
let restoredFirst = try store.restoreSpecialty(id)
let occupyingData = try Data(contentsOf: archive)
let compilerRestored = try Data(contentsOf: compilerFile)
precondition(restoredFirst == 1 && occupyingData == Data("conflict".utf8))
precondition(compilerRestored == Data("STAT".utf8) + bytes)
try files.removeItem(at: archive)
let restoredLast = try store.restoreSpecialty(id)
let original = try Data(contentsOf: archive)
let finished = try store.specialtyReceipts().first { $0.id == id }!
precondition(restoredLast == 1 && original == bytes)
precondition(finished.remaining == 0 && finished.restored == 2 && finished.releasedBytes == nil)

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
