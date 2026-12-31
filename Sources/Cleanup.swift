import Darwin
import CryptoKit
import Foundation
import zlib

struct CleanupError: LocalizedError {
    static var stopped: Self { Self(L("已停止，剩余项目未处理。")) }

    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

struct GradleCacheBusy: LocalizedError {
    var errorDescription: String? { L("Gradle 正持有缓存锁。锁释放后可以重新核对。") }
}

struct CleanupIdentity: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let allocated: Int64
    let modified: Int
    let modifiedNS: Int
    let changed: Int
    let changedNS: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        allocated = info.st_blocks * 512
        modified = info.st_mtimespec.tv_sec
        modifiedNS = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNS = info.st_ctimespec.tv_nsec
    }

    func sameObject(as other: Self) -> Bool { device == other.device && inode == other.inode }

    func matchesMovedFile(_ other: Self) -> Bool {
        sameObject(as: other) && size == other.size && allocated == other.allocated
            && modified == other.modified && modifiedNS == other.modifiedNS
    }
}

struct CleanupEntry: Codable, Identifiable, Equatable {
    let name: String
    let identity: CleanupIdentity
    var id: String { name }
}

struct CleanupPlan: Codable, Identifiable, Equatable {
    let id: UUID
    let created: Date
    let source: URL
    let directory: CleanupIdentity
    let entries: [CleanupEntry]
    let eligibleCount: Int
    var xcodeWorkspace: URL? = nil
    var eligibleBytes: Int64? = nil
    var isXcode: Bool { xcodeWorkspace != nil }
    var title: String { isXcode ? L("Xcode 编译产物") : L("Gradle 构建缓存") }
    var bytes: Int64 { entries.reduce(0) { $0 + $1.identity.allocated } }
    // Split only the frozen preview. Never enumerate new files during a cleanup.
    var journalBatches: [CleanupPlan] {
        guard entries.count > 128 else { return [self] }
        return stride(from: 0, to: entries.count, by: 128).map { start in
            let slice = Array(entries[start...].prefix(128))
            return CleanupPlan(id: start == 0 ? id : UUID(), created: created, source: source,
                               directory: directory, entries: slice, eligibleCount: slice.count,
                               xcodeWorkspace: xcodeWorkspace)
        }
    }
    var trashName: String { "Glade-\(id.uuidString)" }
}

struct CleanupManifest: Codable {
    let plan: CleanupPlan
    let batch: CleanupIdentity
}

struct CleanupReceipt: Identifiable {
    let plan: CleanupPlan
    let location: String?
    let remaining: Int
    let remainingBytes: Int64
    let unexpected: Int
    let finished: Bool
    let moved: Int?
    let restored: Int
    var id: UUID { plan.id }
}

struct CleanupHistory {
    let receipts: [CleanupReceipt]
    let unavailable: Int
}

// Legacy Boolean markers were written before the move. Only a completed
// marker survives a later user rename without checking the original path.
private enum SpecialtyRestoreState: String, Codable {
    case completed
}

private struct CleanupRestoration: Codable {
    var completed = Set<String>()
    var pending = Set<String>()
}

struct CleanupOutcome: Codable {
    let done: Int
    let skipped: Int
    let unexpected: Int
    var completedIndices: [Int]? = nil
    var unexpectedIndex: Int? = nil
    var trashName: String? = nil
    var note: String? = nil
    var resultWriteFailed: Bool? = nil
    var unverifiedIndices: [Int]? = nil
}

// In-memory hints for foreground scans only. Never use a cached digest in
// an execution, restore, keeper comparison or post-move check.
final class ScanDigests: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [String: (CleanupIdentity, String)]()
    func digest(path: String, identity: CleanupIdentity, file: Int32) throws -> String {
        let previous = lock.withLock { values[path] }
        if let previous, previous.0 == identity { return previous.1 }
        let result = try DownloadAudit.hash(file)
        var info = stat()
        guard fstat(file, &info) == 0, CleanupIdentity(info) == identity else {
            throw CleanupError(L("扫描期间文件有变化，请重新扫描。"))
        }
        lock.withLock {
            if values.count >= 4096 { values.removeAll(keepingCapacity: true) }
            values[path] = (identity, result)
        }
        return result
    }
}

struct CleanupStorage {
    static var personal: Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return Self(
            source: home.appendingPathComponent(".gradle/caches/build-cache-1", isDirectory: true),
            trash: home.appendingPathComponent(".Trash", isDirectory: true),
            journal: home.appendingPathComponent("Library/Application Support/Glade/Cleanup", isDirectory: true),
            xcodeRoot: home.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        )
    }

    let source: URL
    let trash: URL
    let journal: URL
    var usesSystemTrash = true
    var xcodeRoot: URL? = nil
    var xcodeIsBusy: @Sendable () throws -> Bool = { try Self.isXcodeRunning() }
    private let tag = Array("Signature: 8a477f597d28d172789f06886806bc55\n".utf8)
    private let lockName = "build-cache-1.lock"

    func preview() throws -> CleanupPlan {
        let directory = try openDirectory(source)
        defer { close(directory) }
        let directoryIdentity = CleanupIdentity(try directoryInfo(directory, privateDirectory: false))
        try verifyCacheTag()
        try checkLock(directory) { _ in }
        let entries = try names(in: directory).compactMap { name -> CleanupEntry? in
            try Task.checkCancellation()
            guard validName(name), let identity = try? archive(directory, name, minimumAge: 300) else { return nil }
            return CleanupEntry(name: name, identity: identity)
        }.sorted {
            if $0.identity.allocated == $1.identity.allocated { return $0.name < $1.name }
            return $0.identity.allocated > $1.identity.allocated
        }
        return CleanupPlan(id: UUID(), created: Date(), source: source, directory: directoryIdentity,
                           entries: entries, eligibleCount: entries.count,
                           eligibleBytes: entries.reduce(0) { $0 + $1.identity.allocated })
    }

    func previewXcode(at output: URL, workspaceRoots: [URL]? = nil, inspected: XcodeBuildPreview? = nil) throws -> CleanupPlan {
        guard let root = xcodeRoot, validXcodeSource(output),
              let preview = try XcodeBuildArtifacts.preview(output: output, in: root, workspaceRoots: workspaceRoots, inspected: inspected) else {
            throw CleanupError(L("无法核实此 Xcode 编译目录或工程归属。"))
        }
        let directory = try openDirectory(output)
        defer { close(directory) }
        let identity = CleanupIdentity(try directoryInfo(directory, privateDirectory: false))
        let entries = try preview.files.compactMap { file -> CleanupEntry? in
            try Task.checkCancellation()
            guard validXcodeName(file.relativePath), let identity = try? sourceEntry(
                file.relativePath, in: directory, isXcode: true
            ) else { return nil }
            return CleanupEntry(name: file.relativePath, identity: identity)
        }.sorted {
            if $0.identity.allocated == $1.identity.allocated { return $0.name < $1.name }
            return $0.identity.allocated > $1.identity.allocated
        }
        return CleanupPlan(id: UUID(), created: Date(), source: output, directory: identity,
                           entries: entries, eligibleCount: entries.count, xcodeWorkspace: preview.workspace,
                           eligibleBytes: entries.reduce(0) { $0 + $1.identity.allocated })
    }

    func execute(_ plan: CleanupPlan) throws -> CleanupOutcome {
        try validate(plan)
        guard plan.created.timeIntervalSinceNow > -900 else {
            throw CleanupError(L("预览已过期，请重新生成。"))
        }
        return try withSource(plan) { cache, sourceIsCurrent in
            let journalDirectory = try openJournal()
            defer { close(journalDirectory) }
            let filename = plan.id.uuidString + ".json"
            guard mkdirat(journalDirectory, plan.trashName, 0o700) == 0 else { throw failure(L("建立暂存批次")) }
            let batch = try childDirectory(journalDirectory, plan.trashName)
            defer { close(batch) }
            let batchIdentity = CleanupIdentity(try directoryInfo(batch, privateDirectory: true))
            guard batchIdentity.device == plan.directory.device else {
                throw CleanupError(L("缓存与暂存目录位于不同磁盘，已停止本批。"))
            }
            do {
                try writeJournal(CleanupManifest(plan: plan, batch: batchIdentity), name: filename, in: journalDirectory)
            } catch {
                unlinkat(journalDirectory, plan.trashName, AT_REMOVEDIR)
                throw error
            }

            var done = 0
            var completedIndices = [Int]()
            var unexpectedIndex: Int?
            var unexpected = 0
            for (index, entry) in plan.entries.enumerated() {
                guard sourceIsCurrent(), currentObject(batch, under: journalDirectory, name: plan.trashName) else { break }
                let staged = batchName(entry, index: index, plan: plan)
                let result = try? withParent(entry.name, in: cache) { parent, name -> Int in
                    let descriptor = try openRegular(parent, name, write: false)
                    defer { close(descriptor) }
                    let current = try checkedFile(descriptor, originalName: name, isXcode: plan.isXcode, minimumAge: 300)
                    guard current == entry.identity, currentObject(descriptor, under: parent, name: name),
                          parentIsCurrent(parent, for: entry.name, in: cache), sourceIsCurrent(),
                          move(name, from: parent, to: batch, as: staged) else { return 0 }
                    if let moved = try? checkedFile(batch, staged, isXcode: plan.isXcode), current.matchesMovedFile(moved) {
                        return fsync(parent) == 0 ? 1 : -1
                    }
                    guard sourceIsCurrent(), parentIsCurrent(parent, for: entry.name, in: cache),
                          currentObject(batch, under: journalDirectory, name: plan.trashName),
                          currentObject(descriptor, under: batch, name: staged) else { return -1 }
                    return move(staged, from: batch, to: parent, as: name) ? 0 : -1
                }
                if result == 1 { done += 1; completedIndices.append(index) }
                if result == -1 { unexpectedIndex = index; unexpected += 1; break }
            }
            var outcome = CleanupOutcome(done: done, skipped: plan.entries.count - done - unexpected, unexpected: unexpected)
            outcome.completedIndices = completedIndices
            outcome.unexpectedIndex = unexpectedIndex
            if done > 0 && unexpected == 0 {
                do {
                    guard fsync(batch) == 0, fsync(cache) == 0,
                          currentObject(batch, under: journalDirectory, name: plan.trashName) else {
                        throw CleanupError(L("无法确认暂存批次状态。"))
                    }
                    outcome.trashName = try sendToTrash(plan.trashName, journalDirectory: journalDirectory)
                } catch {
                    outcome.note = error.localizedDescription
                }
            }
            do {
                try writeJournal(outcome, name: plan.id.uuidString + ".result", in: journalDirectory)
            } catch {
                // The manifest is durable. Reconcile the open batch with its
                // reported destination before crediting any committed moves.
                outcome.resultWriteFailed = true
                if let name = outcome.trashName {
                    let target = trash.appendingPathComponent(name)
                    guard currentPath(batch, at: target) else { throw error }
                    let verified = Set(verifiedEntries(plan, names: Set(try names(in: batch)), in: batch).map(\.name))
                    guard currentPath(batch, at: target) else { throw error }
                    let confirmed = completedIndices.filter { verified.contains(plan.entries[$0].name) }
                    let missing = completedIndices.filter { !verified.contains(plan.entries[$0].name) }
                    outcome = CleanupOutcome(done: confirmed.count, skipped: outcome.skipped, unexpected: missing.count,
                                             completedIndices: confirmed, trashName: name,
                                             resultWriteFailed: true, unverifiedIndices: missing)
                }
            }
            return outcome
        }
    }

    func history() throws -> CleanupHistory {
        let directory = try openJournal()
        defer { close(directory) }
        var receipts: [CleanupReceipt] = []
        var unavailable = 0
        for name in try names(in: directory) where name.hasSuffix(".json") {
            do {
                let manifest = try JSONDecoder().decode(CleanupManifest.self, from: readRecord(name, in: directory))
                let plan = manifest.plan
                try validate(plan)
                guard name == plan.id.uuidString + ".json" else { throw CleanupError(L("清理记录的批次号不一致。")) }
                let outcome = recordedOutcome(plan.id, in: directory)
                let batch = try locateBatch(manifest, outcome: outcome, in: directory)
                defer { if let batch { close(batch.fd) } }
                let contents = try batch.map { Set(try names(in: $0.fd)) } ?? []
                let recoverable = batch.map { verifiedEntries(plan, names: contents, in: $0.fd) } ?? []
                let restored = try restoredCount(plan, outcome: outcome, contents: contents, journalDirectory: directory)
                receipts.append(CleanupReceipt(plan: plan, location: batch.map { $0.inTrash ? L("废纸篓") : L("Glade 暂存区") },
                                               remaining: recoverable.count,
                                               remainingBytes: recoverable.reduce(0) { $0 + $1.identity.allocated },
                                               unexpected: contents.count - recoverable.count, finished: outcome != nil,
                                               moved: outcome?.done, restored: restored))
            } catch {
                unavailable += 1
            }
        }
        return CleanupHistory(receipts: receipts.sorted { $0.plan.created > $1.plan.created }, unavailable: unavailable)
    }

    func restore(_ receipt: CleanupReceipt, onMove: () -> Void = {}) throws -> CleanupOutcome {
        let plan = receipt.plan
        try validate(plan)
        return try withSource(plan) { cache, sourceIsCurrent in
            let directory = try openJournal()
            defer { close(directory) }
            let filename = plan.id.uuidString + ".json"
            guard let stamp = namedIdentity(directory, filename) else { throw specialtyChanged() }
            let manifest = try JSONDecoder().decode(CleanupManifest.self, from: readRecord(filename, in: directory))
            func manifestCurrent() -> Bool {
                currentPath(directory, at: journal) && namedIdentity(directory, filename) == stamp
            }
            guard manifestCurrent(), manifest.plan == plan,
                  let batch = try locateBatch(manifest, outcome: recordedOutcome(plan.id, in: directory), in: directory) else {
                throw CleanupError(L("找不到已核对的暂存或废纸篓批次。"))
            }
            defer { close(batch.fd) }
            let contents = Set(try names(in: batch.fd))
            let restorationFile = restoreRecordName(plan)
            let previous = try readRestoration(plan, in: directory)
            var restoration = previous ?? CleanupRestoration()
            restoration.completed.formUnion(returnedEntries(plan, named: restoration.pending, in: cache))
            let upcoming = verifiedEntries(manifest.plan, names: contents, in: batch.fd)
            restoration.pending = Set(upcoming.map(\.name)).subtracting(restoration.completed)
            if !restoration.pending.isEmpty {
                try writeJournal(restoration, name: restorationFile, in: directory, replacing: true)
            }
            var returned = Set<String>()
            var skipped = 0
            var unexpected = 0
            for (index, entry) in manifest.plan.entries.enumerated() {
                let staged = batchName(entry, index: index, plan: plan)
                var info = stat()
                if fstatat(batch.fd, staged, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    if errno != ENOENT { skipped += 1 }
                    continue
                }
                guard let descriptor = try? openRegular(batch.fd, staged, write: false) else {
                    unexpected += 1
                    continue
                }
                defer { close(descriptor) }
                guard let current = try? checkedFile(descriptor, originalName: staged, isXcode: plan.isXcode),
                      entry.identity.matchesMovedFile(current), currentObject(descriptor, under: batch.fd, name: staged) else {
                    unexpected += 1
                    continue
                }
                guard restoration.pending.contains(entry.name) else {
                    skipped += 1
                    continue
                }
                let result = try? withParent(entry.name, in: cache) { parent, name -> Int in
                    guard manifestCurrent(), sourceIsCurrent(), currentPath(batch.fd, at: batch.url),
                          parentIsCurrent(parent, for: entry.name, in: cache),
                          currentObject(descriptor, under: batch.fd, name: staged),
                          namedIdentity(batch.fd, staged) == current,
                          move(staged, from: batch.fd, to: parent, as: name) else { return 0 }
                    onMove()
                    if let restored = try? checkedFile(parent, name, isXcode: plan.isXcode), current.matchesMovedFile(restored) {
                        return fsync(parent) == 0 ? 1 : -2
                    }
                    // A writer may already have taken over the restored path.
                    // Never move an unverified file back into Trash.
                    return -1
                }
                guard manifestCurrent() else { throw specialtyChanged() }
                if result == 1 { returned.insert(entry.name) }
                else if result == -2 { throw failure(L("同步恢复目录")) }
                else if result == -1 { unexpected += 1; break }
                else { skipped += 1 }
            }
            if !restoration.pending.isEmpty || previous?.pending.isEmpty == false {
                guard fsync(cache) == 0, fsync(batch.fd) == 0 else { throw failure(L("同步恢复后的目录")) }
                restoration.completed.formUnion(returned)
                restoration.pending = []
                try writeJournal(restoration, name: restorationFile, in: directory, replacing: true)
            }
            return CleanupOutcome(done: returned.count, skipped: skipped, unexpected: unexpected)
        }
    }

    private func verifiedEntries(_ plan: CleanupPlan, names: Set<String>, in directory: Int32) -> [CleanupEntry] {
        plan.entries.enumerated().compactMap { index, entry in
            let staged = batchName(entry, index: index, plan: plan)
            guard names.contains(staged), let current = try? checkedFile(directory, staged, isXcode: plan.isXcode),
                  entry.identity.matchesMovedFile(current) else { return nil }
            return entry
        }
    }

    private func restoreRecordName(_ plan: CleanupPlan) -> String { plan.id.uuidString + ".restored" }

    private func readRestoration(_ plan: CleanupPlan, in directory: Int32) throws -> CleanupRestoration? {
        let name = restoreRecordName(plan)
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw failure(L("读取恢复记录"))
        }
        let record = try JSONDecoder().decode(CleanupRestoration.self, from: readRecord(name, in: directory))
        let allowed = Set(plan.entries.map(\.name))
        guard record.completed.union(record.pending).isSubset(of: allowed),
              record.completed.isDisjoint(with: record.pending) else {
            throw CleanupError(L("恢复记录与清理批次不一致。"))
        }
        return record
    }

    private func returnedEntries(_ plan: CleanupPlan, named names: Set<String>, in cache: Int32) -> Set<String> {
        Set(plan.entries.compactMap { entry -> String? in
            guard names.contains(entry.name), let identity = try? sourceEntry(entry.name, in: cache, isXcode: plan.isXcode),
                  entry.identity.matchesMovedFile(identity) else { return nil }
            return entry.name
        })
    }

    private func restoredCount(_ plan: CleanupPlan, outcome: CleanupOutcome?, contents: Set<String>,
                               journalDirectory: Int32) throws -> Int {
        let record = try readRestoration(plan, in: journalDirectory)
        if let record, record.pending.isEmpty { return record.completed.count }

        let names: Set<String>
        if let record {
            names = record.pending
        } else {
            // Legacy receipts only disclose the moved count. A complete move and
            // every original object back at its path are required to backfill.
            guard contents.isEmpty, let outcome, outcome.done == plan.entries.count,
                  outcome.skipped == 0, outcome.unexpected == 0 else { return 0 }
            names = Set(plan.entries.map(\.name))
        }
        guard !names.isEmpty, let cache = try? openDirectory(plan.source) else { return record?.completed.count ?? 0 }
        defer { close(cache) }
        guard let info = try? directoryInfo(cache, privateDirectory: false),
              plan.directory.sameObject(as: CleanupIdentity(info)) else { return record?.completed.count ?? 0 }
        let returned = returnedEntries(plan, named: names, in: cache)
        if let record { return record.completed.union(returned).count }
        guard returned == names else { return 0 }
        do {
            try writeJournal(CleanupRestoration(completed: returned), name: restoreRecordName(plan),
                             in: journalDirectory)
        } catch {
            // Another instance may have written the migration after our read.
            if let migrated = try readRestoration(plan, in: journalDirectory) { return migrated.completed.count }
            throw error
        }
        return returned.count
    }

    private func sendToTrash(_ name: String, journalDirectory: Int32) throws -> String {
        if usesSystemTrash {
            var result: NSURL?
            try FileManager.default.trashItem(at: journal.appendingPathComponent(name), resultingItemURL: &result)
            guard let url = result as URL?, url.deletingLastPathComponent().path == trash.path,
                  validTrashName(url.lastPathComponent, batch: name) else {
                throw CleanupError(L("macOS 返回了未识别的废纸篓位置，请在 Finder 中核对批次。"))
            }
            return url.lastPathComponent
        }
        let directory = try openDirectory(trash)
        defer { close(directory) }
        _ = try directoryInfo(directory, privateDirectory: true)
        guard move(name, from: journalDirectory, to: directory) else { throw failure(L("移动隔离测试批次")) }
        return name
    }

    private func recordedOutcome(_ id: UUID, in directory: Int32) -> CleanupOutcome? {
        try? JSONDecoder().decode(CleanupOutcome.self, from: readRecord(id.uuidString + ".result", in: directory))
    }

    private func validTrashName(_ name: String, batch: String) -> Bool {
        if name == batch { return true }
        guard name.hasPrefix(batch + " ") else { return false }
        return name.dropFirst(batch.count + 1).allSatisfy { $0.isASCII && $0.isNumber } && name.count > batch.count + 1
    }

    private func locateBatch(_ manifest: CleanupManifest, outcome: CleanupOutcome?, in directory: Int32)
        throws -> (fd: Int32, url: URL, inTrash: Bool)? {
        let name = manifest.plan.trashName
        let stage = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if stage >= 0 {
            return try verifiedBatch(stage, url: journal.appendingPathComponent(name), inTrash: false, manifest: manifest)
        }
        guard errno == ENOENT else { throw failure(L("打开暂存批次")) }
        let trashName = outcome?.trashName ?? name
        return try trashBatch(name: name, reported: trashName, identity: manifest.batch)
    }

    // Finder may rename a batch before its final receipt is durable. Resolve
    // only the recorded directory, without enumerating the user's Trash.
    private func trashBatch(name: String, reported: String, identity: CleanupIdentity)
        throws -> (fd: Int32, url: URL, inTrash: Bool)? {
        guard validTrashName(reported, batch: name) else { throw CleanupError(L("废纸篓批次名称无效。")) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        func verified(_ url: URL) throws -> Int32? {
            let fd = open(url.path, flags)
            if fd < 0 && errno == ENOENT { return nil }
            guard fd >= 0 else { throw failure(L("打开废纸篓内的清理批次")) }
            do {
                guard identity.sameObject(as: CleanupIdentity(try directoryInfo(fd, privateDirectory: true))),
                      currentPath(fd, at: url) else { throw specialtyChanged() }
                return fd
            } catch {
                close(fd)
                throw error
            }
        }
        let expected = trash.appendingPathComponent(reported, isDirectory: true)
        var conflict: Error?
        do {
            if let fd = try verified(expected) { return (fd, expected, true) }
        } catch { conflict = error }

        // A volume reference is a hint only. Never read contents through it.
        let reference = open("/.vol/\(identity.device)/\(identity.inode)", O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard reference >= 0 else {
            if let conflict { throw conflict }
            if errno == ENOENT || errno == ESTALE { return nil }
            throw failure(L("打开废纸篓内的清理批次"))
        }
        defer { close(reference) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(reference, F_GETPATH, &buffer) == 0 else { throw specialtyChanged() }
        let actual = URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
        guard actual.deletingLastPathComponent().path == trash.path,
              validTrashName(actual.lastPathComponent, batch: name),
              let fd = try verified(actual) else { throw specialtyChanged() }
        return (fd, actual, true)
    }

    private func verifiedBatch(_ fd: Int32, url: URL, inTrash: Bool, manifest: CleanupManifest)
        throws -> (fd: Int32, url: URL, inTrash: Bool) {
        do {
            let identity = CleanupIdentity(try directoryInfo(fd, privateDirectory: true))
            guard identity.sameObject(as: manifest.batch), currentPath(fd, at: url) else {
                throw CleanupError(L("清理批次目录已变化。"))
            }
            return (fd, url, inTrash)
        } catch {
            close(fd)
            throw error
        }
    }

    private func currentPath(_ descriptor: Int32, at url: URL) -> Bool {
        var a = stat()
        var b = stat()
        return fstat(descriptor, &a) == 0 && lstat(url.path, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private func validate(_ plan: CleanupPlan) throws {
        let uniqueNames = Set(plan.entries.map(\.name))
        let validPaths = plan.isXcode
            ? validXcodeSource(plan.source) && uniqueNames.allSatisfy(validXcodeName)
            : plan.source == source && uniqueNames.allSatisfy(validName)
        guard validPaths, !plan.entries.isEmpty, plan.entries.count <= 128,
              uniqueNames.count == plan.entries.count else {
            throw CleanupError(L("清理记录的路径或项目不符合当前规则。"))
        }
    }

    private func withSource<T>(_ plan: CleanupPlan, _ work: (Int32, () -> Bool) throws -> T) throws -> T {
        let cache = try openDirectory(plan.source)
        defer { close(cache) }
        let info = CleanupIdentity(try directoryInfo(cache, privateDirectory: false))
        guard info.sameObject(as: plan.directory) else { throw CleanupError(L("缓存目录自预览以来已更换，已停止本批。")) }
        if let workspace = plan.xcodeWorkspace {
            guard XcodeBuildArtifacts.verifiedWorkspace(for: plan.source) == workspace else {
                throw CleanupError(L("Xcode 工程归属已变更，请重新核对。"))
            }
            guard try !xcodeIsBusy() else {
                throw CleanupError(L("请先退出 Xcode 并结束命令行构建，再操作这一批。"))
            }
            return try work(cache) { self.directoryIsCurrent(cache, at: plan.source) }
        }
        try verifyCacheTag()
        return try checkLock(cache) { lock in
            guard cacheIsCurrent(cache, lock) else { throw CleanupError(L("Gradle 缓存路径或锁文件已更换。")) }
            return try work(cache) { self.cacheIsCurrent(cache, lock) }
        }
    }

    private func validXcodeSource(_ url: URL) -> Bool {
        guard let root = xcodeRoot, url.isFileURL else { return false }
        let path = url.pathComponents
        let base = root.pathComponents
        return path.count == base.count + 3 && path.starts(with: base)
            && validRelativeComponent(path[base.count])
            && path.suffix(2).elementsEqual(["Build", "Intermediates.noindex"])
    }

    private func validXcodeName(_ path: String) -> Bool {
        let parts = path.components(separatedBy: "/")
        guard parts.count <= 32, parts.allSatisfy(validRelativeComponent),
              let name = parts.last, name.utf8.count <= 240 else { return false }
        return ["o", "swiftmodule", "swiftdeps", "pcm"].contains((name as NSString).pathExtension.lowercased())
    }

    private func validRelativeComponent(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix(".") && !value.utf8.contains(0)
            && !["git", "xcarchive", "dsym", "p12", "mobileprovision", "keystore"]
                .contains((value as NSString).pathExtension.lowercased())
    }

    private static func isXcodeRunning() throws -> Bool {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-x", "-o", "comm="]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let running = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map {
            ($0.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent
        }
        guard process.terminationStatus == 0, !running.isEmpty else {
            throw CleanupError(L("无法核对正在运行的 Xcode 构建。"))
        }
        return !Set(running).isDisjoint(with: ["Xcode", "xcodebuild", "XCBBuildService", "SWBBuildService"])
    }

    private func verifyCacheTag() throws {
        let parent = try openDirectory(source.deletingLastPathComponent())
        defer { close(parent) }
        _ = try directoryInfo(parent, privateDirectory: false)
        let fd = try openRegular(parent, "CACHEDIR.TAG", write: false)
        defer { close(fd) }
        guard readPrefix(fd, length: tag.count) == tag else { throw CleanupError(L("无法确认 Gradle 的缓存目录标记。")) }
    }

    private func checkLock<T>(_ directory: Int32, _ work: (Int32) throws -> T) throws -> T {
        let descriptor = try openRegular(directory, lockName, write: true)
        defer { close(descriptor) }
        guard readPrefix(descriptor, length: 1) == [3] else { throw CleanupError(L("Gradle 缓存锁格式未受支持。")) }
        // Gradle's Java FileChannel locks its state region starting at byte zero.
        var lock = flock(l_start: 0, l_len: 1, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        guard fcntl(descriptor, F_SETLK, &lock) == 0 else {
            if errno == EACCES || errno == EAGAIN { throw GradleCacheBusy() }
            throw failure(L("检查 Gradle 缓存锁"))
        }
        return try work(descriptor)
    }

    private func cacheIsCurrent(_ directory: Int32, _ lock: Int32) -> Bool {
        directoryIsCurrent(directory, at: source) && currentObject(lock, under: directory, name: lockName)
    }

    private func directoryIsCurrent(_ directory: Int32, at url: URL) -> Bool {
        guard let current = try? openDirectory(url) else { return false }
        defer { close(current) }
        return sameDescriptor(directory, current)
    }

    private func sameDescriptor(_ first: Int32, _ second: Int32) -> Bool {
        var a = stat()
        var b = stat()
        return fstat(first, &a) == 0 && fstat(second, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private func namedIdentity(_ parent: Int32, _ name: String) -> CleanupIdentity? {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return CleanupIdentity(info)
    }

    private func currentObject(_ descriptor: Int32, under directory: Int32, name: String) -> Bool {
        var a = stat()
        var b = stat()
        return fstat(descriptor, &a) == 0 && fstatat(directory, name, &b, AT_SYMLINK_NOFOLLOW) == 0
            && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private func validName(_ name: String) -> Bool {
        let bytes = name.utf8
        return (bytes.count == 32 || bytes.count == 64) && bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func archive(_ directory: Int32, _ name: String, minimumAge: TimeInterval = 0) throws -> CleanupIdentity {
        let descriptor = try openRegular(directory, name, write: false)
        defer { close(descriptor) }
        return try archive(descriptor, minimumAge: minimumAge)
    }

    private func archive(_ descriptor: Int32, minimumAge: TimeInterval) throws -> CleanupIdentity {
        let info = try regularInfo(descriptor)
        guard info.st_size > 18, Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) >= minimumAge,
              hasGradleArchiveHeader(descriptor, size: info.st_size) else {
            throw CleanupError(L("文件尚未达到清理条件。"))
        }
        return CleanupIdentity(info)
    }

    private func batchName(_ entry: CleanupEntry, index: Int, plan: CleanupPlan) -> String {
        plan.isXcode ? "\(index)-\((entry.name as NSString).lastPathComponent)" : entry.name
    }

    private func checkedFile(_ directory: Int32, _ name: String, isXcode: Bool) throws -> CleanupIdentity {
        let descriptor = try openRegular(directory, name, write: false)
        defer { close(descriptor) }
        return try checkedFile(descriptor, originalName: name, isXcode: isXcode)
    }

    private func checkedFile(_ descriptor: Int32, originalName: String, isXcode: Bool,
                             minimumAge: TimeInterval = 0) throws -> CleanupIdentity {
        guard isXcode else { return try archive(descriptor, minimumAge: minimumAge) }
        let info = try regularInfo(descriptor)
        guard info.st_flags & UInt32(SF_DATALESS) == 0,
              XcodeBuildArtifacts.compilerHeader(descriptor, extension: (originalName as NSString).pathExtension.lowercased()) else {
            throw CleanupError(L("文件头与 Xcode 编译产物格式不符。"))
        }
        return CleanupIdentity(info)
    }

    private func withParent<T>(_ path: String, in directory: Int32, _ work: (Int32, String) throws -> T) throws -> T {
        let parts = path.components(separatedBy: "/")
        if parts.count == 1 { return try work(directory, parts[0]) }
        let device = try directoryInfo(directory, privateDirectory: false).st_dev
        var parent = dup(directory)
        guard parent >= 0 else { throw failure(L("打开编译文件目录")) }
        defer { close(parent) }
        for component in parts.dropLast() {
            let child = try childDirectory(parent, component)
            close(parent)
            parent = child
            guard try directoryInfo(parent, privateDirectory: false).st_dev == device else {
                throw CleanupError(L("编译文件目录跨磁盘。"))
            }
        }
        return try work(parent, parts[parts.count - 1])
    }

    private func parentIsCurrent(_ parent: Int32, for path: String, in directory: Int32) -> Bool {
        (try? withParent(path, in: directory) { current, _ in sameDescriptor(parent, current) }) == true
    }

    private func sourceEntry(_ path: String, in directory: Int32, isXcode: Bool) throws -> CleanupIdentity {
        try withParent(path, in: directory) { parent, name in
            try checkedFile(parent, name, isXcode: isXcode)
        }
    }

    private func hasGradleArchiveHeader(_ fd: Int32, size: Int64) -> Bool {
        var input = readPrefix(fd, length: Int(min(size, 4096)))
        guard input.starts(with: [0x1f, 0x8b, 8]) else { return false }
        var stream = z_stream()
        guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
        defer { inflateEnd(&stream) }
        var header = [UInt8](repeating: 0, count: 512)
        let status = input.withUnsafeMutableBufferPointer { input in
            header.withUnsafeMutableBufferPointer { output in
                stream.next_in = input.baseAddress
                stream.avail_in = UInt32(input.count)
                stream.next_out = output.baseAddress
                stream.avail_out = UInt32(output.count)
                return inflate(&stream, Z_NO_FLUSH)
            }
        }
        guard status == Z_OK || status == Z_STREAM_END, stream.total_out == 512,
              header[257..<262].elementsEqual("ustar".utf8) else { return false }
        let name = String(decoding: header.prefix(100).prefix { $0 != 0 }, as: UTF8.self)
        return ["METADATA", "./METADATA", "./PaxHeaders.X/METADATA"].contains(name)
    }

    private func readPrefix(_ descriptor: Int32, length: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: length)
        return pread(descriptor, &bytes, length, 0) == length ? bytes : []
    }

    private func move(_ name: String, from: Int32, to: Int32, as destination: String? = nil) -> Bool {
        renameatx_np(from, name, to, destination ?? name, UInt32(RENAME_EXCL)) == 0
    }

    private func openDirectory(_ url: URL) throws -> Int32 {
        let components = url.pathComponents
        guard components.first == "/" else { throw CleanupError(L("目录必须使用绝对路径。")) }
        var current = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { throw failure(L("打开根目录")) }
        for component in components.dropFirst() {
            guard component != "." && component != ".." else {
                close(current)
                throw CleanupError(L("目录包含无法验证的路径层级。"))
            }
            do {
                let child = try childDirectory(current, component)
                close(current)
                current = child
            } catch {
                close(current)
                throw error
            }
        }
        return current
    }

    private func childDirectory(_ parent: Int32, _ name: String) throws -> Int32 {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(L("打开目录 %@", String(describing: name))) }
        return descriptor
    }

    private func directoryInfo(_ fd: Int32, privateDirectory: Bool) throws -> stat {
        var info = stat()
        let unsafePermissions = privateDirectory ? 0o077 : 0o022
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), Int(info.st_mode) & unsafePermissions == 0 else {
            throw CleanupError(L("目录所有者或权限不符合清理要求。"))
        }
        return info
    }

    private func openRegular(_ parent: Int32, _ name: String, write: Bool, allowGroupWrite: Bool = false) throws -> Int32 {
        var named = stat()
        guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_mode & S_IFMT == S_IFREG, named.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw CleanupError(L("文件类型或本地状态不符合清理要求。"))
        }
        let descriptor = openat(parent, name, (write ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(L("打开文件 %@", String(describing: name))) }
        do {
            let opened = try regularInfo(descriptor, allowGroupWrite: allowGroupWrite)
            guard opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else {
                throw CleanupError(L("打开文件时身份发生变化。"))
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    private func regularInfo(_ descriptor: Int32, allowGroupWrite: Bool = false) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & (allowGroupWrite ? 0o7002 : 0o7022) == 0, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED) == 0 else {
            throw CleanupError(L("文件类型、归属或保护状态不符合清理要求。"))
        }
        return info
    }

    private func names(in descriptor: Int32) throws -> [String] {
        let copy = try childDirectory(descriptor, ".")
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw failure(L("读取目录"))
        }
        defer { closedir(stream) }
        var result = [String]()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw failure(L("读取目录")) }
                return result
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name != "." && name != ".." { result.append(name) }
        }
    }

    private func openJournal() throws -> Int32 {
        let support = journal.deletingLastPathComponent().deletingLastPathComponent()
        let parent = try openDirectory(support)
        defer { close(parent) }
        _ = try directoryInfo(parent, privateDirectory: false)
        let app = journal.deletingLastPathComponent().lastPathComponent
        let glade = try createPrivateDirectory(app, under: parent)
        defer { close(glade) }
        return try createPrivateDirectory(journal.lastPathComponent, under: glade)
    }

    private func createPrivateDirectory(_ name: String, under parent: Int32) throws -> Int32 {
        if mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw failure(L("建立清理记录目录")) }
        let directory = try childDirectory(parent, name)
        do {
            _ = try directoryInfo(directory, privateDirectory: true)
            return directory
        } catch {
            close(directory)
            throw error
        }
    }

    // Never move files under a manifest that recovery would reject.
    static func validRecordSize(_ count: Int64) -> Bool { count > 0 && count < 1_000_000 }

    private func writeJournal<T: Encodable>(_ value: T, name: String, in directory: Int32,
                                            replacing: Bool = false) throws {
        let data = try JSONEncoder().encode(value)
        guard Self.validRecordSize(Int64(data.count)) else { throw CleanupError(L("清理记录大小无效。")) }
        let temporary = ".writing-" + UUID().uuidString
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure(L("建立批次记录")) }
        defer {
            close(descriptor)
            unlinkat(directory, temporary, 0)
        }
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count, fsync(descriptor) == 0,
              renameatx_np(directory, temporary, directory, name, replacing ? 0 : UInt32(RENAME_EXCL)) == 0,
              fsync(directory) == 0 else { throw failure(L("保存清理记录")) }
    }

    private func readRecord(_ name: String, in directory: Int32) throws -> Data {
        let fd = try openRegular(directory, name, write: false)
        defer { close(fd) }
        let size = try regularInfo(fd).st_size
        guard Self.validRecordSize(size) else { throw CleanupError(L("清理记录大小无效。")) }
        let contents = readPrefix(fd, length: Int(size))
        guard contents.count == Int(size) else { throw failure(L("读取清理记录")) }
        return Data(contents)
    }

    private func failure(_ action: String) -> CleanupError {
        let code = errno
        return CleanupError(L("%@失败（%@）。", String(describing: action), String(describing: String(cString: strerror(code)))))
    }
}

// Specialty batches use the same private journal and same-volume Trash protocol
// as Gradle cleanup, but keep whole downloads and compiler cache trees intact.
extension CleanupStorage {
    var specialtyStore: Self {
        Self(source: source, trash: trash,
             journal: journal.deletingLastPathComponent().appendingPathComponent("Specialty", isDirectory: true),
             usesSystemTrash: usesSystemTrash)
    }

    func specialtySnapshot(_ url: URL, kind: SpecialtyKind, manualRoot: URL? = nil, scanDigests: ScanDigests? = nil) throws -> SpecialtyArtifact {
        let parentURL = url.deletingLastPathComponent()
        let parent = try openDirectory(parentURL)
        defer { close(parent) }
        let parentIdentity = CleanupIdentity(try directoryInfo(parent, privateDirectory: false))
        let format = kind == .swiftModules ? "SwiftModules" : kind == .privateNDK ? "privateNDK" : kind == .androidIntermediate || kind == .xcodeCache ? url.lastPathComponent : ""
        let (identity, signature, bytes) = try specialtySignature(parent, name: url.lastPathComponent,
                                                                  format: format, device: parentIdentity.device, digest: kind.document || kind.isDownload || kind.projectCopy,
                                                                  allowGroupWrite: DownloadAudit.manualInstaller(url, kind: kind, root: manualRoot),
                                                                  scanHint: scanDigests.map { ($0, url.path) })
        guard currentPath(parent, at: parentURL) else { throw specialtyChanged() }
        return .init(url: url, kind: kind, identity: identity, parent: parentIdentity, fingerprint: signature, bytes: bytes)
    }

    func saveIssues(_ report: CleanupReport) throws {
        guard !report.issues.isEmpty else { return }
        let directory = try openJournal()
        defer { close(directory) }
        // Split on actual encoded size, including escaped and multibyte paths.
        func persist(_ page: CleanupReport) throws {
            if Self.validRecordSize(Int64(try JSONEncoder().encode(page).count)) {
                try writeJournal(page, name: UUID().uuidString + ".issues", in: directory)
                return
            }
            let mid = page.issues.count / 2
            guard mid > 0 else { throw CleanupError(L("清理记录大小无效。")) }
            var first = page, rest = page
            first.issues = Array(page.issues.prefix(mid))
            rest.issues = Array(page.issues.dropFirst(mid))
            rest.moved = 0
            rest.movedBytes = 0
            try persist(first)
            try persist(rest)
        }
        try persist(report)
    }

    func issueReports() throws -> [CleanupReport] {
        try issueHistory().reports
    }

    func issueHistory() throws -> (reports: [CleanupReport], unreadable: Int) {
        var metadata = stat()
        if lstat(journal.path, &metadata) != 0 && errno == ENOENT { return ([], 0) }
        let directory = try openDirectory(journal)
        defer { close(directory) }
        _ = try directoryInfo(directory, privateDirectory: true)
        // Pages share the event timestamp. Check totals across page boundaries
        // before publishing them to the history UI, which sums issue sizes.
        var events = [Date: CleanupReport]()
        var totals = [Date: Int64]()
        var unreadable = 0
        for name in try names(in: directory).sorted() where name.hasSuffix(".issues") {
            do {
                let page = try JSONDecoder().decode(CleanupReport.self, from: readRecord(name, in: directory))
                let date = page.date
                var total = totals[date, default: 0]
                guard page.moved >= 0, page.moved <= Int.max - (events[date]?.moved ?? 0),
                      page.movedBytes >= 0, page.movedBytes <= Int64.max - total,
                      !page.issues.isEmpty else { unreadable += 1; continue }
                total += page.movedBytes
                guard page.issues.allSatisfy({ issue in
                    guard issue.bytes >= 0, issue.bytes <= Int64.max - total else { return false }
                    total += issue.bytes
                    return true
                }) else { unreadable += 1; continue }
                totals[date] = total
                if events[date] == nil {
                    events[date] = page
                } else {
                    events[date]?.moved += page.moved
                    events[date]?.movedBytes += page.movedBytes
                    events[date]?.issues += page.issues
                    if page.logFailed { events[date]?.logFailed = true }
                }
            } catch { unreadable += 1 }
        }
        return (events.values.sorted { $0.date > $1.date }, unreadable)
    }

    func moveSpecialty(_ artifacts: [SpecialtyArtifact],
                       onIssue: ((SpecialtyArtifact, Bool, String) -> Void)? = nil,
                       busy override: ((SpecialtyArtifact) throws -> Bool)? = nil) throws -> UUID {
        guard (1...24).contains(artifacts.count), Set(artifacts.map(\.id)).count == artifacts.count,
              !artifacts.contains(where: { item in artifacts.contains { $0.id.hasPrefix(item.id + "/") } }) else {
            throw specialtyChanged()
        }
        let direct = artifacts.allSatisfy { $0.kind.projectFile }
        // Filter once per probe, not once per module. Keep the entire common
        // ancestor so an open sibling under build/ or a worktree still blocks.
        let roots = artifacts.compactMap { item -> String? in
            if item.kind == .swiftModules { return item.url.path }
            if item.kind == .androidIntermediate { return ProjectProducts.module(item.url).path }
            return item.survivor?.root.path
        }
        var common = roots.first ?? "/"
        while common != "/" && !roots.allSatisfy({ $0 == common || $0.hasPrefix(common + "/") }) {
            common = (common as NSString).deletingLastPathComponent
            if common.isEmpty { common = "/" }
        }
        func activePaths(ignoringParent: String? = nil) throws -> [String] {
            let paths = try ProjectProducts.handles(ignoringParent: ignoringParent)
            return common == "/" ? paths : paths.filter { $0.hasPrefix(common) }
        }
        let busy = override ?? SpecialtyInspection.inUse
        let preflight = roots.isEmpty ? [] : try activePaths()
        // A missing download must not turn the occupancy probe for its siblings into an error.
        let downloads = artifacts.filter { $0.kind.isDownload && DownloadAudit.validate($0) }.map(\.url)
        let validatedDownloads = Set(downloads.map(\.path))
        let busyDownloads = override == nil ? try SpecialtyInspection.busyDownloads(downloads) : []
        // Keep original journal indices stable even when a source becomes ineligible.
        var accepted = [Int]()
        for (index, item) in artifacts.enumerated() {
            do {
                if item.kind.projectCopy {
                    guard let keeper = item.survivor, !artifacts.contains(where: { $0.url.path == keeper.url.path }),
                          try ProjectRetirement.valid(item, storage: self, handles: { preflight }) else { throw specialtyChanged() }
                }
                guard !artifacts.contains(where: { $0.id == item.download?.keeper?.path }),
                      (item.kind.isDownload ? validatedDownloads.contains(item.id) : DownloadAudit.validate(item)), try sameSpecialtySource(item) else {
                    throw CleanupError(L("文件或保留副本已变化"))
                }
                if item.kind == .swiftModules {
                    guard !preflight.contains(where: { $0 == item.id || $0.hasPrefix(item.id + "/") }) else {
                        throw CleanupError(L("文件正在使用"))
                    }
                } else if item.kind == .androidIntermediate {
                    guard !ProjectProducts.busy(item.url, paths: preflight) else { throw CleanupError(L("文件正在使用")) }
                }
                if busyDownloads.contains(item.id) { throw CleanupError(L("文件正在使用")) }
                if override != nil || (!item.kind.projectFile && !item.kind.isDownload) {
                    if try busy(item) { throw CleanupError(L("文件正在使用")) }
                }
                accepted.append(index)
            } catch {
                guard let onIssue else { throw error }
                onIssue(item, false, error.localizedDescription)
            }
        }
        guard !accepted.isEmpty else { throw specialtyChanged() }

        let directory = try openJournal()
        defer { close(directory) }
        try lockSpecialty(directory)
        let device = try directoryInfo(directory, privateDirectory: true).st_dev
        guard accepted.allSatisfy({ artifacts[$0].identity.device == device }) else {
            throw CleanupError(L("仅支持同一磁盘上的专项清理。"))
        }
        let id = UUID()
        let name = "Glade-Specialty-" + id.uuidString
        let stage = try createPrivateDirectory(name, under: directory)
        defer { close(stage) }
        let batch = SpecialtyBatch(id: id, date: .now, artifacts: artifacts,
                                   staging: CleanupIdentity(try directoryInfo(stage, privateDirectory: true)))
        do {
            try writeJournal(batch, name: id.uuidString + ".json", in: directory)
        } catch {
            unlinkat(directory, name, AT_REMOVEDIR)
            throw error
        }

        // Move only an empty container through Finder. The open descriptor remains
        // bound to its inode. Each project entry then has exactly one rename.
        var destination: URL?
        if direct {
            try writeJournal(name, name: id.uuidString + ".trash", in: directory)
            let actual = try sendToTrash(name, journalDirectory: directory)
            if actual != name {
                try writeJournal(actual, name: id.uuidString + ".trash", in: directory, replacing: true)
            }
            destination = trash.appendingPathComponent(actual)
        }
        func destinationValid() -> Bool {
            if let destination { return currentPath(stage, at: destination) }
            return currentObject(stage, under: directory, name: name)
        }

        // Share a fresh process snapshot only inside this short rename burst.
        // Never reuse the scan or preflight snapshot. Recheck Git per path.
        var handles = [String]()
        var expires = ContinuousClock.now
        func recentHandles(_ item: SpecialtyArtifact) throws -> [String] {
            if ContinuousClock.now >= expires {
                handles = try activePaths(ignoringParent: item.url.deletingLastPathComponent().path)
                expires = ContinuousClock.now + .milliseconds(150)
            }
            return handles
        }
        func verifiedForMove(_ item: SpecialtyArtifact) throws -> Bool {
            if item.kind.projectCopy {
                return try ProjectRetirement.valid(item, storage: self) { try recentHandles(item) }
            }
            if item.kind == .swiftModules {
                guard let repo = ProjectProducts.moduleCacheRepo(item.url),
                      try ProjectProducts.ignored([item.url], in: repo) else { return false }
                return try !recentHandles(item).contains { $0 == item.id || $0.hasPrefix(item.id + "/") }
            }
            guard item.kind == .androidIntermediate else { return true }
            guard let repo = ProjectProducts.repository(item.url),
                  try ProjectProducts.ignored([item.url], in: repo) else { return false }
            return try !ProjectProducts.busy(item.url, paths: recentHandles(item))
        }

        var renamed = [Int]()
        var committed = false
        defer {
            if !committed && !renamed.isEmpty {
                // Never overwrite newly generated files. The journal covers any
                // entries that cannot safely be returned to their original path.
                for index in renamed.reversed() {
                    let item = artifacts[index]
                    let url = item.url.deletingLastPathComponent()
                    defer {
                        if destinationValid(), specialtyNamedIdentity(item, in: stage, name: String(index)) {
                            onIssue?(item, true, direct ? L("请核对清理记录。") : L("仍在暂存区，请从清理记录恢复。"))
                        }
                    }
                    guard destinationValid(), let parent = try? openDirectory(url) else { continue }
                    defer { close(parent) }
                    guard let info = try? directoryInfo(parent, privateDirectory: false),
                          item.parent.sameObject(as: CleanupIdentity(info)), currentPath(parent, at: url),
                          (try? specialtyMatches(item, in: stage, name: String(index), moved: true)) == true,
                          currentPath(parent, at: url), destinationValid(),
                          specialtyNamedIdentity(item, in: stage, name: String(index)) else { continue }
                    if move(String(index), from: stage, to: parent, as: item.url.lastPathComponent) {
                        try? writeJournal(true, name: id.uuidString + "-\(index).restore", in: directory, replacing: true)
                        _ = fsync(parent)
                    }
                }
                _ = fsync(stage)
            }
        }
        for index in accepted {
            let artifact = artifacts[index]
            let parentURL = artifact.url.deletingLastPathComponent()
            guard destinationValid() else { throw CleanupError(L("废纸篓批次目录已变化，清理中止。")) }
            var moved = false
            var attempted = false
            do {
                let parent = try openDirectory(parentURL)
                defer { close(parent) }
                let leaf = artifact.url.lastPathComponent
                let target = String(index)
                let keeper = artifact.download.flatMap(DownloadAudit.keeperIdentity)
                var extraction: DownloadArchive.Evidence?
                func evidenceCurrent() -> Bool {
                    guard extraction?.isCurrent() != false, DownloadAudit.hasNoPartialDownload(artifact) else { return false }
                    guard let proof = artifact.download, proof.keeper != nil else { return true }
                    return keeper != nil && DownloadAudit.keeperIdentity(proof) == keeper
                }
                guard artifact.parent.sameObject(as: CleanupIdentity(try directoryInfo(parent, privateDirectory: false))),
                      currentPath(parent, at: parentURL),
                      try specialtyMatches(artifact, in: parent, name: leaf, moved: false),
                      DownloadAudit.validate(artifact, capture: { extraction = $0 }) else { throw CleanupError(L("文件或保留副本已变化")) }
                if override != nil || !artifact.kind.projectFile {
                    guard try !busy(artifact) else { throw CleanupError(L("文件正在使用")) }
                }
                guard try verifiedForMove(artifact) else { throw CleanupError(L("占用状态或项目归属已变化")) }
                // Occupancy and Git probes can take longer than a concurrent rebuild.
                guard evidenceCurrent() else { throw CleanupError(L("文件或保留副本已变化")) }
                guard currentPath(parent, at: parentURL), destinationValid(),
                      namedIdentity(parent, leaf) == artifact.identity else { throw specialtyChanged() }
                attempted = true
                guard move(leaf, from: parent, to: stage, as: target) else { throw failure(L("移到废纸篓")) }
                moved = true
                renamed.append(index)
                // Check the object and its contents. Finder and Spotlight may now open it.
                guard (try? specialtyMatches(artifact, in: stage, name: target, moved: true)) == true,
                      evidenceCurrent() else {
                    guard currentPath(parent, at: parentURL), destinationValid(),
                          specialtyNamedIdentity(artifact, in: stage, name: target),
                          move(target, from: stage, to: parent, as: leaf) else { throw specialtyChanged() }
                    renamed.removeLast()
                    moved = false
                    try writeJournal(true, name: id.uuidString + "-\(index).restore", in: directory, replacing: true)
                    throw CleanupError(L("移动后校验失败，已原位恢复"))
                }
                guard fsync(parent) == 0, fsync(stage) == 0 else { throw failure(L("保存专项清理批次")) }
            } catch {
                // A lost destination or ambiguous write is a batch-level fault.
                guard !moved, destinationValid(), let onIssue else { throw error }
                onIssue(artifact, attempted, error.localizedDescription)
            }
        }
        guard destinationValid() else { throw CleanupError(L("废纸篓批次目录已变化，清理中止。")) }
        if direct || renamed.isEmpty {
            committed = true
            return id
        }

        // The journal also points to the staging directory, so an interrupted or
        // partially moved batch is recoverable even without a Trash result record.
        try writeJournal(name, name: id.uuidString + ".trash", in: directory)
        let trashName = try sendToTrash(name, journalDirectory: directory)
        committed = true
        if trashName != name {
            try writeJournal(trashName, name: id.uuidString + ".trash", in: directory, replacing: true)
        }
        return id
    }

    func specialtyReceipts() throws -> [SpecialtyReceipt] {
        try specialtyHistory().receipts
    }

    func specialtyHistory() throws -> (receipts: [SpecialtyReceipt], unreadable: Int) {
        var info = stat()
        if lstat(journal.path, &info) != 0 && errno == ENOENT { return ([], 0) }
        let directory = try openDirectory(journal)
        defer { close(directory) }
        _ = try directoryInfo(directory, privateDirectory: true)
        var unreadable = 0
        let receipts = try names(in: directory).compactMap { name -> SpecialtyReceipt? in
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))) else { return nil }
            do {
                let batch = try readSpecialty(id, in: directory)
                let location = try specialtyLocation(batch, in: directory)
                defer { if let location { close(location.fd) } }
                var remaining = 0
                var restored = 0
                for (index, artifact) in batch.artifacts.enumerated() {
                    if let location, specialtyNamedIdentity(artifact, in: location.fd, name: String(index)) {
                        remaining += 1
                        continue
                    }
                    let mark = id.uuidString + "-\(index).restore"
                    guard let data = try? readRecord(mark, in: directory) else { continue }
                    if (try? JSONDecoder().decode(SpecialtyRestoreState.self, from: data)) == .completed {
                        restored += 1
                        continue
                    }
                    guard (try? JSONDecoder().decode(Bool.self, from: data)) == true,
                          let parent = try? openDirectory(artifact.url.deletingLastPathComponent()) else { continue }
                    defer { close(parent) }
                    if specialtyNamedIdentity(artifact, in: parent, name: artifact.url.lastPathComponent) {
                        restored += 1
                    }
                }
                return SpecialtyReceipt(batch: batch, remaining: remaining, restored: restored, inTrash: location?.trashed == true)
            } catch {
                unreadable += 1
                return nil
            }
        }.sorted { $0.batch.date > $1.batch.date }
        return (receipts, unreadable)
    }

    func restoreSpecialty(_ id: UUID, expected: SpecialtyBatch? = nil, onMove: () -> Void = {}) throws -> Int {
        let directory = try openJournal()
        defer { close(directory) }
        try lockSpecialty(directory)
        let manifest = id.uuidString + ".json"
        guard let stamp = namedIdentity(directory, manifest) else { throw specialtyChanged() }
        let batch = try readSpecialty(id, in: directory)
        func batchCurrent() -> Bool {
            currentPath(directory, at: journal) && namedIdentity(directory, manifest) == stamp
        }
        guard batchCurrent(), expected == nil || expected == batch else { throw specialtyChanged() }
        guard let location = try specialtyLocation(batch, in: directory) else { return 0 }
        defer { close(location.fd) }
        var restored = 0
        for (index, artifact) in batch.artifacts.enumerated() {
            let parentURL = artifact.url.deletingLastPathComponent()
            guard let parent = try? openDirectory(parentURL) else { continue }
            defer { close(parent) }
            let leaf = artifact.url.lastPathComponent
            let target = String(index)
            var existing = stat()
            guard artifact.parent.sameObject(as: CleanupIdentity(try directoryInfo(parent, privateDirectory: false))),
                  currentPath(parent, at: parentURL),
                  (try? specialtyMatches(artifact, in: location.fd, name: target, moved: true)) == true,
                  fstatat(parent, leaf, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { continue }
            let mark = id.uuidString + "-\(index).restore"
            try writeJournal(true, name: mark, in: directory, replacing: true)
            guard batchCurrent(), currentPath(location.fd, at: location.url) else { throw specialtyChanged() }
            guard currentPath(parent, at: parentURL),
                  specialtyNamedIdentity(artifact, in: location.fd, name: target),
                  move(target, from: location.fd, to: parent, as: leaf) else { continue }
            onMove()
            guard (try? specialtyMatches(artifact, in: parent, name: leaf, moved: true)) == true else {
                // Do not reclaim a path that an external writer has changed.
                throw specialtyChanged()
            }
            guard batchCurrent(), currentPath(parent, at: parentURL),
                  currentPath(location.fd, at: location.url) else { throw specialtyChanged() }
            guard fsync(parent) == 0, fsync(location.fd) == 0 else { throw failure(L("保存原位恢复状态")) }
            // Keep the pending marker as a fallback if the disk fills after
            // the verified restore. Never retry or undo a successful move.
            try? writeJournal(SpecialtyRestoreState.completed, name: mark, in: directory, replacing: true)
            restored += 1
        }
        return restored
    }

    private func lockSpecialty(_ directory: Int32) throws {
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw specialtyChanged() }
    }

    private func readSpecialty(_ id: UUID, in directory: Int32) throws -> SpecialtyBatch {
        let batch = try JSONDecoder().decode(SpecialtyBatch.self, from: readRecord(id.uuidString + ".json", in: directory))
        guard batch.id == id, (1...24).contains(batch.artifacts.count) else { throw specialtyChanged() }
        return batch
    }

    private func specialtyLocation(_ batch: SpecialtyBatch, in directory: Int32) throws -> (fd: Int32, trashed: Bool, url: URL)? {
        let stage = openat(directory, batch.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if stage >= 0 {
            do {
                guard batch.staging.sameObject(as: CleanupIdentity(try directoryInfo(stage, privateDirectory: true))) else {
                    throw specialtyChanged()
                }
                return (stage, false, journal.appendingPathComponent(batch.name))
            } catch {
                close(stage)
                throw error
            }
        }
        guard errno == ENOENT else { throw specialtyChanged() }
        let reported = (try? readRecord(batch.id.uuidString + ".trash", in: directory))
            .flatMap { try? JSONDecoder().decode(String.self, from: $0) } ?? batch.name
        guard let match = try trashBatch(name: batch.name, reported: reported, identity: batch.staging) else { return nil }
        return (match.fd, true, match.url)
    }

    private func sameSpecialtySource(_ artifact: SpecialtyArtifact) throws -> Bool {
        let current = try specialtySnapshot(artifact.url, kind: artifact.kind, manualRoot: artifact.manualDownloadRoot)
        return current.identity == artifact.identity && current.parent.sameObject(as: artifact.parent)
            && current.fingerprint == artifact.fingerprint && current.bytes == artifact.bytes
    }

    private func specialtyNamedIdentity(_ artifact: SpecialtyArtifact, in parent: Int32, name: String) -> Bool {
        var info = stat()
        return fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
            artifact.identity.matchesMovedFile(CleanupIdentity(info))
    }

    private func specialtyMatches(_ artifact: SpecialtyArtifact, in parent: Int32,
                                  name: String, moved: Bool) throws -> Bool {
        let format = artifact.kind == .swiftModules ? "SwiftModules" : artifact.kind == .privateNDK ? "privateNDK" : artifact.kind == .androidIntermediate || artifact.kind == .xcodeCache ? artifact.url.lastPathComponent : ""
        let (identity, signature, bytes) = try specialtySignature(parent, name: name, format: format,
                                                                  device: artifact.identity.device, digest: artifact.kind.document || artifact.kind.isDownload || artifact.kind.projectCopy,
                                                                  allowGroupWrite: DownloadAudit.manualInstaller(artifact.url, kind: artifact.kind, root: artifact.manualDownloadRoot))
        return (moved ? artifact.identity.matchesMovedFile(identity) : artifact.identity == identity)
            && signature == artifact.fingerprint && bytes == artifact.bytes
    }

    private func specialtySignature(_ parent: Int32, name: String, format: String,
                                    device: Int32, digest: Bool, allowGroupWrite: Bool,
                                    scanHint: (ScanDigests, String)? = nil) throws -> (CleanupIdentity, String, Int64) {
        if format.isEmpty {
            let fd = try openRegular(parent, name, write: false, allowGroupWrite: allowGroupWrite)
            defer { close(fd) }
            let identity = CleanupIdentity(try regularInfo(fd, allowGroupWrite: allowGroupWrite))
            guard identity.device == device, currentObject(fd, under: parent, name: name) else { throw specialtyChanged() }
            let fingerprint: String
            if digest, let (cache, path) = scanHint {
                fingerprint = try cache.digest(path: path, identity: identity, file: fd)
            } else {
                fingerprint = digest ? try DownloadAudit.hash(fd) : ""
            }
            guard CleanupIdentity(try regularInfo(fd, allowGroupWrite: allowGroupWrite)) == identity else { throw specialtyChanged() }
            return (identity, fingerprint, identity.allocated)
        }
        let ndk = format == "privateNDK"
        let android = ProjectProducts.formats.contains(format)
        guard format == "SwiftModules" || ndk || android || SpecialtyKind.cacheNames.contains(format) else { throw specialtyChanged() }
        let root = try childDirectory(parent, name)
        defer { close(root) }
        let identity = CleanupIdentity(try directoryInfo(root, privateDirectory: false))
        var digest = SHA256()
        var bytes = identity.allocated
        var count = 0
        var files = 0

        func walk(_ directory: Int32, path: [String]) throws {
            guard path.count <= (android || ndk ? 32 : 8) else { throw specialtyChanged() }
            for leaf in try names(in: directory).sorted() {
                try Task.checkCancellation()
                count += 1
                var info = stat()
                guard count <= 100_000, fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_dev == device, info.st_uid == geteuid(),
                      (ndk && info.st_mode & S_IFMT == S_IFLNK || info.st_mode & 0o7022 == 0),
                      info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED) == 0 else {
                    throw specialtyChanged()
                }
                if android && leaf.hasPrefix(".") { throw specialtyChanged() }
                let relative = path + [leaf]
                let node = CleanupIdentity(info)
                let relativePath = relative.joined(separator: "/")
                let metadata = ndk ? String(info.st_mode) : [String(node.inode), String(node.size), String(node.allocated),
                                String(node.modified), String(node.modifiedNS), String(node.changed),
                                String(node.changedNS), String(info.st_mode)].joined(separator: ":")
                digest.update(data: Data("\(relativePath.utf8.count):\(relativePath):\(metadata)\n".utf8))
                bytes += node.allocated
                if ndk && info.st_mode & S_IFMT == S_IFLNK {
                    // Compare link text only, never follow it. Reject escapes.
                    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
                    let n = readlinkat(directory, leaf, &buffer, buffer.count)
                    guard n > 0, n < buffer.count, buffer[0] != 47 else { throw specialtyChanged() }
                    let target = String(cString: buffer)
                    var depth = path.count
                    for part in target.split(separator: "/") {
                        if part == ".." { depth -= 1 } else if part != "." { depth += 1 }
                        guard depth >= 0 else { throw specialtyChanged() }
                    }
                    digest.update(data: Data("\(n):\(target)".utf8))
                    continue
                }
                if info.st_mode & S_IFMT == S_IFDIR {
                    let child = try childDirectory(directory, leaf)
                    defer { close(child) }
                    guard currentObject(child, under: directory, name: leaf) else { throw specialtyChanged() }
                    try walk(child, path: relative)
                } else {
                    let file = try openRegular(directory, leaf, write: false)
                    defer { close(file) }
                    guard CleanupIdentity(try regularInfo(file)) == node,
                          ndk || cacheFile(file, format: format, path: relative, identity: node) else { throw specialtyChanged() }
                    if ndk {
                        digest.update(data: Data(try DownloadAudit.hash(file).utf8))
                        guard CleanupIdentity(try regularInfo(file)) == node else { throw specialtyChanged() }
                    }
                    if format != "SwiftModules" || leaf != "modules.timestamp" { files += 1 }
                }
            }
        }

        try walk(root, path: [])
        guard files > 0, identity.device == device, currentObject(root, under: parent, name: name),
              CleanupIdentity(try directoryInfo(root, privateDirectory: false)) == identity else { throw specialtyChanged() }
        return (identity, digest.finalize().map { String(format: "%02x", $0) }.joined(), bytes)
    }

    private func cacheFile(_ fd: Int32, format: String, path: [String], identity: CleanupIdentity) -> Bool {
        guard let name = path.last else { return false }
        let ext = (name as NSString).pathExtension
        if ProjectProducts.formats.contains(format) {
            guard path.count >= 2 else { return false }
            let header = readPrefix(fd, length: 4)
            switch format {
            case "dex", "project_dex_archive": return ext == "dex" && header == [100,101,120,10]
            case "classes" where name == "classes.jar",
                 "compile_app_classes_jar", "runtime_app_classes_jar":
                return name == "classes.jar" && path.count >= 3 && header == [80,75,3,4]
            case "classes", "javac": return ext == "class" && header == [202,254,186,190]
            case "merged_res": return ext == "flat" && header == [65,65,80,84]
            default: return false
            }
        }
        if format == "SwiftModules" && name != "modules.timestamp" {
            if ["pcm","swiftmodule"].contains(ext) && XcodeBuildArtifacts.compilerHeader(fd, extension: ext) { return true }
            return ext == "swiftmodule" && Self.prebuiltModuleRecord(fd, name: name, size: identity.size)
        }
        if name == "modules.timestamp" { return identity.size == 0 }
        let magic = readPrefix(fd, length: 4)
        switch format {
        case "SDKExplicitPrecompiledModules", "ModuleCache.noindex":
            if name == "Session.modulevalidation" { return (1...4096).contains(identity.size) }
            return ["pcm", "swiftmodule"].contains(ext) && XcodeBuildArtifacts.compilerHeader(fd, extension: ext)
        case "SDKStatCaches.noindex":
            return ext == "sdkstatcache" && magic == Array("STAT".utf8)
        case "Index.noindex":
            guard path.starts(with: ["DataStore", "v5"]), path.count >= 4 else { return false }
            if path[2] == "records" { return magic == Array("IDXR".utf8) }
            if path[2] == "units" { return magic == Array("IDXU".utf8) }
            return false
        default: return false
        }
    }

    // Swift also caches YAML references to prebuilt SDK modules. Never open
    // paths supplied by the record, or accept an arbitrary YAML file.
    static func prebuiltModuleRecord(_ fd: Int32, name: String, size: Int64) -> Bool {
        guard size > 0, size <= 1_048_576,
              let split = name.lastIndex(of: "-") else { return false }
        var data = [UInt8](repeating: 0, count: Int(size))
        guard pread(fd, &data, data.count, 0) == data.count,
              let text = String(bytes: data, encoding: .utf8),
              text.hasPrefix("---\npath:"), text.contains("\ndependencies:\n"),
              text.contains("\nversion:"), text.hasSuffix("...\n"),
              let line = text.split(separator: "\n").dropFirst().first,
              line.contains("/prebuilt-modules/"), line.contains("/" + name[..<split] + ".swiftmodule/"),
              line.hasSuffix(".swiftmodule'") else { return false }
        return true
    }

    private func specialtyChanged() -> CleanupError {
        CleanupError(L("项目正在使用、已变化或有无法验证的内容。请重新核对，已移动的项目可从清理记录恢复。"))
    }
}
