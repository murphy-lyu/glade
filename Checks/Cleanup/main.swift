import Darwin
import Foundation

private let files = FileManager.default

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw TestFailure(message) }
}

private func fixture(in root: URL) throws -> Data {
    let meta = root.appendingPathComponent("METADATA")
    try Data("Gradle cache test fixture\n".utf8).write(to: meta)
    let archive = root.appendingPathComponent("sample.gz")
    let tar = Process()
    tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tar.arguments = ["--format", "ustar", "-czf", archive.path, "-C", root.path, "METADATA"]
    try tar.run()
    tar.waitUntilExit()
    try require(tar.terminationStatus == 0, "fixture tar failed")
    return try Data(contentsOf: archive)
}

private func add(_ name: String, to cache: URL, data: Data, old: Bool = true) throws -> URL {
    let url = cache.appendingPathComponent(name)
    try data.write(to: url, options: .withoutOverwriting)
    if old { try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1000)], ofItemAtPath: url.path) }
    return url
}

private func holdLock(_ path: String) throws {
    let descriptor = open(path, O_RDWR | O_CLOEXEC)
    guard descriptor >= 0 else { throw TestFailure("child open lock") }
    defer { close(descriptor) }
    var lock = flock(l_start: 0, l_len: 17, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
    try require(fcntl(descriptor, F_SETLK, &lock) == 0, "child set lock")
    FileHandle.standardOutput.write(Data([1]))
    _ = FileHandle.standardInput.readData(ofLength: 1)
}

// Limit writes only in this isolated test process. Exercise a real short
// manifest write without exhausting the user's disk or touching system Trash.
private func checkJournalFailure(_ storage: CleanupStorage, plan: CleanupPlan) throws {
    try require(CleanupStorage.validRecordSize(999_999) && !CleanupStorage.validRecordSize(1_000_000), "journal size boundary")
    var original = rlimit()
    try require(getrlimit(RLIMIT_FSIZE, &original) == 0, "getrlimit")
    let previous = signal(SIGXFSZ, SIG_IGN)
    defer { signal(SIGXFSZ, previous) }
    var limited = original
    limited.rlim_cur = 128
    try require(setrlimit(RLIMIT_FSIZE, &limited) == 0, "setrlimit")
    defer { precondition(setrlimit(RLIMIT_FSIZE, &original) == 0) }
    do {
        _ = try storage.execute(plan)
        throw TestFailure("short manifest accepted")
    } catch is CleanupError {}
    try require(try files.contentsOfDirectory(atPath: storage.journal.path).isEmpty, "failed write left batch data")
    try require(try storage.preview().entries == plan.entries, "failed journal write changed source")
}

private func test(systemTrash: Bool) throws {
    let root = URL(fileURLWithPath: "/private/tmp/glade-cleanup-check-\(UUID())", isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }
    let cacheParent = root.appendingPathComponent("caches", isDirectory: true)
    let cache = cacheParent.appendingPathComponent("build-cache-1", isDirectory: true)
    let journal = root.appendingPathComponent("Glade/Cleanup", isDirectory: true)
    let simulatedTrash = root.appendingPathComponent("Trash", isDirectory: true)
    let storage = CleanupStorage(source: cache, trash: systemTrash ? CleanupStorage.personal.trash : simulatedTrash,
                                 journal: journal, usesSystemTrash: systemTrash)
    try files.createDirectory(at: cache, withIntermediateDirectories: true)
    try files.createDirectory(at: simulatedTrash, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let tag = cacheParent.appendingPathComponent("CACHEDIR.TAG")
    try Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8).write(to: tag)
    let lock = cache.appendingPathComponent("build-cache-1.lock")
    try Data([3] + Array(repeating: 0, count: 16)).write(to: lock)
    let data = try fixture(in: root)
    let one = try add(String(repeating: "a", count: 32), to: cache, data: data)
    let two = try add(String(repeating: "b", count: 64), to: cache, data: data)
    let hard = try add(String(repeating: "c", count: 32), to: cache, data: data)
    try files.linkItem(at: hard, to: cache.appendingPathComponent("other-link"))
    try files.createSymbolicLink(at: cache.appendingPathComponent(String(repeating: "d", count: 32)), withDestinationURL: one)
    _ = try add(String(repeating: "e", count: 32), to: cache, data: data, old: false)
    _ = try add(String(repeating: "f", count: 32), to: cache, data: Data(repeating: 0, count: 100))
    _ = try add("gc.properties", to: cache, data: data)
    let plan = try storage.preview()
    try require(plan.entries.map(\.name) == [one.lastPathComponent, two.lastPathComponent],
                "preview must include only verified old archive files")
    let process = Process()
    let ready = Pipe()
    let release = Pipe()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    process.arguments = ["--hold-lock", lock.path]
    process.standardOutput = ready
    process.standardInput = release
    try process.run()
    defer {
        try? release.fileHandleForWriting.close()
        if process.isRunning { process.waitUntilExit() }
    }
    try require(ready.fileHandleForReading.readData(ofLength: 1) == Data([1]), "child did not acquire lock")
    do {
        _ = try storage.preview()
        throw TestFailure("preview ignored Gradle lock")
    } catch is GradleCacheBusy {}
    do {
        _ = try storage.execute(plan)
        throw TestFailure("execution ignored Gradle lock")
    } catch is GradleCacheBusy {}
    release.fileHandleForWriting.closeFile()
    process.waitUntilExit()
    try require(try storage.preview().entries == plan.entries, "released lock should allow a fresh preview")
    try require(files.fileExists(atPath: one.path), "in-use check changed cache")

    if !systemTrash { try checkJournalFailure(storage, plan: plan) }
    let replaced = two.deletingLastPathComponent().appendingPathComponent("old-two")
    try files.moveItem(at: two, to: replaced)
    let replacement = Data("different object".utf8)
    try replacement.write(to: two, options: .withoutOverwriting)
    let finished = try storage.execute(plan)
    try require(finished.done == 1 && finished.skipped == 1 && finished.trashName != nil, "partial result did not trash verified item: \(finished)")
    try require(!files.fileExists(atPath: one.path), "moved file still at source")
    try require(try Data(contentsOf: two) == replacement, "post-preview replacement changed")
    try require(try storage.preview().entries.isEmpty, "rescan still contains moved or invalid file")
    let batch = storage.trash.appendingPathComponent(finished.trashName!, isDirectory: true)
    defer { try? files.removeItem(at: batch) }
    let onDisk = try storage.history().receipts
    try require(onDisk.count == 1 && onDisk[0].remaining == 1 && onDisk[0].location == "废纸篓", "receipt failed to verify trashed file")

    // A lost final receipt must still locate and verify a batch already sent to Trash.
    try files.removeItem(at: journal.appendingPathComponent(plan.id.uuidString + ".result"))
    if !systemTrash {
        try files.moveItem(at: batch, to: simulatedTrash.appendingPathComponent(batch.lastPathComponent + " 2"))
    }
    let interrupted = try storage.history().receipts
    try require(interrupted.count == 1 && !interrupted[0].finished && interrupted[0].remaining == 1, "interrupted batch could not recover")
    try replacement.write(to: one, options: .withoutOverwriting)
    var moveCount = 0
    let conflict = try storage.restore(interrupted[0]) { moveCount += 1 }
    try require(moveCount == 0, "conflict invalidated home selection")
    try require(conflict.done == 0 && conflict.skipped == 1, "existing rebuilt archive was not protected")
    try require(try Data(contentsOf: one) == replacement, "restore overwrote existing archive")
    try files.removeItem(at: one)
    let restored = try storage.restore(interrupted[0]) { moveCount += 1 }
    try require(moveCount == 1, "restore failed to invalidate stale scan")
    try require(restored.done == 1 && restored.skipped == 0, "restore did not move isolated fixture back")
    try require(try Data(contentsOf: one) == data, "restored archive differs")
    try require(try storage.history().receipts.first?.remaining == 0, "receipt still shows a recoverable file")
    try require(try storage.history().receipts.first?.restored == 1, "partial batch restoration missing after reopening")

    let legacyPlan = try storage.preview()
    let legacyOutcome = try storage.execute(legacyPlan)
    try require(legacyOutcome.done == 1 && legacyOutcome.skipped == 0, "legacy fixture must move every entry")
    if let trashName = legacyOutcome.trashName {
        defer { try? files.removeItem(at: storage.trash.appendingPathComponent(trashName)) }
        let receipt = try storage.history().receipts.first { $0.id == legacyPlan.id }!
        try require(receipt.restored == 0, "an unrestored batch was counted as restored")
        try require(try storage.restore(receipt).done == 1, "legacy fixture did not restore")
        let record = journal.appendingPathComponent(legacyPlan.id.uuidString + ".restored")
        try files.removeItem(at: record)
        let migrated = try storage.history().receipts.first { $0.id == legacyPlan.id }
        try require(migrated?.restored == 1 && files.fileExists(atPath: record.path), "legacy restore was not backfilled")

        let interruptedRecord = ["completed": [] as [String], "pending": [one.lastPathComponent]]
        try JSONEncoder().encode(interruptedRecord).write(to: record, options: .atomic)
        try require(try storage.history().receipts.first { $0.id == legacyPlan.id }?.restored == 1,
                    "interrupted restoration did not match the returned original")
        try require(try storage.restore(receipt).done == 0, "retry moved an already restored file")
        let parkedOriginal = cacheParent.appendingPathComponent("restored-original")
        try files.moveItem(at: one, to: parkedOriginal)
        try require(try storage.history().receipts.first { $0.id == legacyPlan.id }?.restored == 1,
                    "persisted restoration vanished when the file was later moved")
        try files.moveItem(at: parkedOriginal, to: one)
    } else {
        throw TestFailure("legacy test batch was not sent to trash")
    }

    if !systemTrash {
        // Fail only the final journal rename after the payload is back.
        let partial = try storage.preview()
        let moved = try storage.execute(partial)
        try require(moved.done == 1, "expected one item for interrupted restore")
        let receipt = try storage.history().receipts.first { $0.id == partial.id }!
        let mark = journal.appendingPathComponent(partial.id.uuidString + ".restored")
        let pending = root.appendingPathComponent("pending")
        do {
            _ = try storage.restore(receipt) {
                try! files.moveItem(at: mark, to: pending)
                try! files.createDirectory(at: mark, withIntermediateDirectories: false)
            }
            throw TestFailure("final journal failure was ignored")
        } catch is CleanupError {}
        try files.removeItem(at: mark)
        try files.moveItem(at: pending, to: mark)
        let readback = try storage.history().receipts.first { $0.id == partial.id }
        try require(readback?.remaining == 0 && readback?.restored == 1, "stale count after late restore error")
        print("PASS: journal failure after move reloaded as one restored, zero remaining")
        let race = try storage.preview()
        try require(try storage.execute(race).done == 1, "race fixture missing")
        let staged = try storage.history().receipts.first { $0.id == race.id }!
        let replacement = Data("external replacement".utf8)
        let changed = try storage.restore(staged) {
            try! replacement.write(to: one, options: .atomic)
        }
        try require(changed.unexpected == 1 && (try? Data(contentsOf: one)) == replacement,
                    "cache restore rollback moved a replacement")
        print("PASS: cache restore preserves a concurrent replacement")
        try data.write(to: one, options: .atomic)
        try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1000)], ofItemAtPath: one.path)
        let reloaded = try storage.preview()
        try require(try storage.execute(reloaded).done == 1, "journal replacement fixture missing")
        let displayed = try storage.history().receipts.first { $0.id == reloaded.id }!
        let manifestURL = journal.appendingPathComponent(reloaded.id.uuidString + ".json")
        let manifestBytes = try Data(contentsOf: manifestURL)
        let staleResult = try? storage.restore(displayed) {
            try! Data([0]).write(to: manifestURL, options: .atomic)
        }
        try require(staleResult == nil && files.fileExists(atPath: one.path), "changed manifest reported success")
        try manifestBytes.write(to: manifestURL, options: .atomic)
        try require(try storage.history().receipts.first { $0.id == reloaded.id }?.restored == 1,
                    "pending restore lost after manifest recovery")
        print("PASS: changed cache manifest stops restore and preserves recovery evidence")
    }
    try Data("wrong tag\n".utf8).write(to: tag)
    do {
        _ = try storage.preview()
        throw TestFailure("invalid cache tag accepted")
    } catch is CleanupError {}
    try Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8).write(to: tag)
    let finalPlan = try storage.preview()
    let parked = cacheParent.appendingPathComponent("parked")
    try files.moveItem(at: cache, to: parked)
    try files.createDirectory(at: cache, withIntermediateDirectories: false)
    do {
        _ = try storage.execute(finalPlan)
        throw TestFailure("replaced cache directory accepted")
    } catch let error as CleanupError {
        try require(error.localizedDescription.contains("目录自预览以来已更换"), "wrong replaced-cache failure")
    }
    print("Cleanup checks passed (\(systemTrash ? "system Trash" : "isolated Trash")).")
}

private func testStagedRecovery() throws {
    let root = URL(fileURLWithPath: "/private/tmp/glade-cleanup-stage-\(UUID())", isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }
    let parent = root.appendingPathComponent("caches", isDirectory: true)
    let cache = parent.appendingPathComponent("build-cache-1", isDirectory: true)
    let unavailableTrash = root.appendingPathComponent("UnavailableTrash", isDirectory: true)
    let journal = root.appendingPathComponent("Glade/Cleanup", isDirectory: true)
    let storage = CleanupStorage(source: cache, trash: unavailableTrash, journal: journal, usesSystemTrash: false)
    try files.createDirectory(at: cache, withIntermediateDirectories: true)
    try Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8)
        .write(to: parent.appendingPathComponent("CACHEDIR.TAG"))
    try Data([3] + Array(repeating: 0, count: 16)).write(to: cache.appendingPathComponent("build-cache-1.lock"))
    let data = try fixture(in: root)
    let item = try add(String(repeating: "a", count: 32), to: cache, data: data)
    let plan = try storage.preview()
    let outcome = try storage.execute(plan)
    try require(outcome.done == 1 && outcome.trashName == nil && outcome.note != nil, "trash failure must report staged recovery")
    try files.removeItem(at: journal.appendingPathComponent(plan.id.uuidString + ".result"))
    let corruptManifest = journal.appendingPathComponent(UUID().uuidString + ".json")
    let corruptData = Data("invalid historical receipt".utf8)
    try corruptData.write(to: corruptManifest)
    let history = try storage.history()
    try require(history.unavailable == 1, "an unreadable historical receipt must be counted without blocking recovery")
    try require(try Data(contentsOf: corruptManifest) == corruptData, "the unreadable record must be retained")
    let receipts = history.receipts
    try require(receipts.count == 1 && receipts[0].remaining == 1 && receipts[0].location == "Glade 暂存区"
                && !receipts[0].finished, "interrupted staged batch could not be recovered")
    try require(try storage.restore(receipts[0]).done == 1, "could not restore staged file")
    try require(try Data(contentsOf: item) == data, "staged recovery changed contents")
    try files.createDirectory(at: unavailableTrash, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let retry = try storage.preview()
    try require(retry.entries.count == 1, "missing retry fixture")
    // Force only the result record to fail after the manifest and Trash move.
    try files.createDirectory(at: journal.appendingPathComponent(retry.id.uuidString + ".result"), withIntermediateDirectories: false)
    let result = HomeBatch(plans: [retry], files: []).execute(using: storage)
    print("result conflict", result.moved, result.issues.count, result.logFailed)
    try require(result.moved == 1 && result.movedBytes == retry.bytes && result.issues.isEmpty && result.logFailed, "committed move counted as failure")
    let saved = try storage.history().receipts.first { $0.id == retry.id }!
    try require(try storage.restore(saved).done == 1, "missing receipt prevented recovery")
    try require(try Data(contentsOf: item) == data, "wrong contents after recovery")
    print("Cleanup checks passed (interrupted staging and result write failure).")
}

private func testXcode() throws {
    let here = URL(fileURLWithPath: files.currentDirectoryPath, isDirectory: true)
    let root = here.appendingPathComponent("Build/xcode-cleanup-check-\(UUID())", isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }
    let derived = root.appendingPathComponent("DerivedData", isDirectory: true)
    let workspace = root.appendingPathComponent("Example.xcodeproj", isDirectory: true)
    let project = derived.appendingPathComponent("Example-id", isDirectory: true)
    let output = project.appendingPathComponent("Build/Intermediates.noindex", isDirectory: true)
    let trash = root.appendingPathComponent("Trash", isDirectory: true)
    let journal = root.appendingPathComponent("Glade/Cleanup", isDirectory: true)
    try files.createDirectory(at: workspace, withIntermediateDirectories: false)
    try files.createDirectory(at: trash, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    for architecture in ["arm64", "x86_64"] {
        try files.createDirectory(at: output.appendingPathComponent(architecture), withIntermediateDirectories: true)
    }
    let data = Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0])
    let arm = try add("arm64/main.o", to: output, data: data)
    let intel = try add("x86_64/main.o", to: output, data: data)
    let unknown = try add("keep.o", to: output, data: Data("matches extension only".utf8))
    try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": workspace.path], format: .binary, options: 0)
        .write(to: project.appendingPathComponent("info.plist"))
    var storage = CleanupStorage(source: root.appendingPathComponent("unused-gradle"), trash: trash, journal: journal,
                                 usesSystemTrash: false, xcodeRoot: derived, xcodeIsBusy: { true })
    let plan = try storage.previewXcode(at: output)
    try require(plan.isXcode && plan.entries.map(\.name) == ["arm64/main.o", "x86_64/main.o"], "wrong Xcode selection")
    do {
        _ = try storage.execute(plan)
        throw TestFailure("active Xcode was allowed to move files")
    } catch let error as CleanupError {
        try require(error.localizedDescription.contains("退出 Xcode"), "unexpected Xcode busy error")
    }
    try require(files.fileExists(atPath: arm.path) && files.fileExists(atPath: intel.path), "busy check moved Xcode files")
    storage.xcodeIsBusy = { false }
    try (data + Data([1])).write(to: intel)
    let changed = try storage.execute(plan)
    try require(changed.done == 1 && changed.skipped == 1, "changed identity was not skipped")
    try require(!files.fileExists(atPath: arm.path) && files.fileExists(atPath: intel.path), "wrong original path was moved")
    try require(files.fileExists(atPath: unknown.path), "unrecognized file was moved")
    let first = try storage.history().receipts
    try require(first.count == 1 && first[0].remaining == 1, "Xcode batch was not found")
    try require(try storage.restore(first[0]).done == 1, "Xcode restore failed")
    try require(try Data(contentsOf: arm) == data, "restored object differs")
    let retry = try storage.previewXcode(at: output)
    let result = try storage.execute(retry)
    try require(result.done == 2, "same leaf names in different folders collided")
    try Data("replacement".utf8).write(to: arm)
    guard let receipt = try storage.history().receipts.first(where: { $0.id == retry.id }) else {
        throw TestFailure("missing second Xcode receipt")
    }
    let restored = try storage.restore(receipt)
    try require(restored.done == 1 && restored.skipped == 1, "restore must preserve a replacement")
    try require(try Data(contentsOf: arm) == Data("replacement".utf8), "restore overwrote a replacement")
    try require(try storage.history().receipts.first(where: { $0.id == retry.id })?.remaining == 1, "conflicting original lost receipt")
    for n in 0..<256 { _ = try add("arm64/fixture-\(n).o", to: output, data: data) }
    let inspected = try XcodeBuildArtifacts.scan(root: derived).first { $0.path == output.path }?.xcodePreview
    try require(inspected != nil, "no Xcode preview")
    let frozen = try storage.previewXcode(at: output, inspected: inspected)
    try require(frozen.entries.count == 257, "expected all verified objects")
    let late = try add("arm64/late.o", to: output, data: data)
    let start = ContinuousClock.now
    let all = HomeBatch(plans: [frozen], files: []).execute(using: storage)
    try require(all.moved == 257 && all.issues.isEmpty && files.fileExists(atPath: late.path), "frozen selection violated")
    print("257 Xcode objects, elapsed", start.duration(to: .now))
    let pages = try storage.history().receipts.filter { $0.remaining > 0 && $0.id != retry.id }
    try require(pages.count == 3, "expected three independent receipts")
    let count = try pages.map { try storage.restore($0).done }.reduce(0,+)
    try require(count == 257 && files.fileExists(atPath: unknown.path), "restore failed")
    print("Xcode cleanup checks passed (isolated Trash, two nested paths, change, busy and restore conflict).")
}

do {
    if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--hold-lock" {
        try holdLock(CommandLine.arguments[2])
    } else if CommandLine.arguments.contains("--staging") {
        try testStagedRecovery()
    } else if CommandLine.arguments.contains("--xcode") {
        try testXcode()
    } else {
        try test(systemTrash: CommandLine.arguments.contains("--system-trash"))
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
