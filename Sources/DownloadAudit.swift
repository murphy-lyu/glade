import CryptoKit
import Darwin
import Foundation

struct DownloadProof: Codable, Equatable, Sendable {
    let root: URL
    let keeper: URL?
    let extracted: Bool
    var manualOnly: Bool? = nil
}

extension SpecialtyArtifact {
    var manualDownloadRoot: URL? { download?.manualOnly == true ? download?.root : nil }
}

enum DownloadAudit {
    static func manualInstaller(_ url: URL, kind: SpecialtyKind, root: URL?) -> Bool {
        guard let root, root.lastPathComponent == "Downloads",
              url.path.hasPrefix(root.path + "/"), !url.pathComponents.contains(".."),
              kind == .installer || kind == .testPackage else { return false }
        let ext = url.pathExtension.lowercased()
        return installers.contains(ext) || tests.contains(ext)
    }

    static let installers: Set<String> = ["dmg","pkg","mpkg","xip","iso","exe","msi","deb","rpm"]
    static let tests: Set<String> = ["apk","apks","xapk","ipa","aab"]
    static let archives: Set<String> = ["zip","rar","7z","tar","tgz","gz","xz","bz2","txz"]
    private static let protected = ["backup","archive.xcarchive","备份","签名","正式发布","keystore","private-key","release-signed"]
    private static let version = try! NSRegularExpression(pattern: #"^(.+?)[ _.-]+v?([0-9]+(?:\.[0-9]+){1,3})$"#)

    private struct File {
        let url: URL
        let kind: SpecialtyKind
        let info: stat
        let incomplete: Bool
        let reason: String?
        var name: String { url.lastPathComponent }
        var numberedCopy: Bool {
            url.deletingPathExtension().lastPathComponent.range(of: #"\([0-9]+\)$"#, options: .regularExpression) != nil
        }
        var family: (String, String)? {
            let base = url.deletingPathExtension().lastPathComponent.lowercased()
            guard let match = version.firstMatch(in: base, range: NSRange(base.startIndex..., in: base)),
                  let title = Range(match.range(at: 1), in: base), let number = Range(match.range(at: 2), in: base)
            else { return nil }
            return (String(base[title]) + "." + url.pathExtension.lowercased(), String(base[number]))
        }
    }

    enum FileExclusion { case project, permission }

    private static func directory(_ url: URL, root: URL, excluded: ((FileExclusion) -> Void)? = nil) -> Bool {
        var info = stat(), base = stat()
        guard lstat(root.path, &base) == 0, lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_dev == base.st_dev, info.st_uid == geteuid(),
              info.st_flags & UInt32(SF_DATALESS) == 0,
              (url.path == root.path || url.path.hasPrefix(root.path + "/")) else { return false }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        for name in [".git", ".hg", ".svn", "package.json", "build.gradle", "build.gradle.kts", "Package.swift"] {
            var marker = stat()
            if fstatat(fd, name, &marker, AT_SYMLINK_NOFOLLOW) == 0 {
                excluded?(.project)
                return false
            }
            if errno != ENOENT {
                if errno == EACCES || errno == EPERM { excluded?(.permission) }
                return false
            }
        }
        return true
    }

    // Check every parent. Do not follow links or materialize cloud placeholders.
    static func localFile(_ url: URL, under root: URL, excluded: ((FileExclusion) -> Void)? = nil) -> Int32 {
        guard url.path.hasPrefix(root.path + "/"), !url.pathComponents.contains(".."), !url.pathComponents.contains(".") else { return -1 }
        var parent = url.deletingLastPathComponent()
        while true {
            guard directory(parent, root: root, excluded: excluded) else { return -1 }
            if parent.path == root.path { break }
            parent.deleteLastPathComponent()
        }
        var named = stat(), actual = stat(), base = stat()
        guard lstat(root.path, &base) == 0, lstat(url.path, &named) == 0,
              named.st_dev == base.st_dev, named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1,
              named.st_uid == geteuid(), named.st_flags & UInt32(SF_DATALESS) == 0 else { return -1 }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else {
            if errno == EACCES || errno == EPERM { excluded?(.permission) }
            return -1
        }
        guard fstat(fd, &actual) == 0, CleanupIdentity(named) == CleanupIdentity(actual) else { close(fd); return -1 }
        return fd
    }

    static func hash(_ fd: Int32) throws -> String {
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var digest = SHA256()
        while true {
            try Task.checkCancellation()
            let count = read(fd, &buffer, buffer.count)
            guard count >= 0 else { throw CleanupError(L("无法读取下载文件")) }
            if count == 0 { return Data(digest.finalize()).base64EncodedString() }
            buffer.withUnsafeBytes { digest.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
        }
    }

    struct ComparisonFailure: LocalizedError {
        let url: URL
        var errorDescription: String? { L("无法核对文件内容，已保留") }
    }

    struct Comparison {
        var copies = [URL: URL]()
        var withheld = Set<URL>()
        var changed = Set<URL>()
    }

    // Only publish a copy if its keeper survived the entire comparison.
    // If the keeper fails, compare the healthy peers again against a new one.
    static func compareGroup(_ files: [SpecialtyArtifact], root: URL, issues: inout [String:String],
                             using compare: (URL, URL, URL) throws -> Bool) throws -> Comparison {
        let urls = files.map(\.url)
        let identities = Dictionary(files.map { ($0.url, $0.identity) }, uniquingKeysWith: { first, _ in first })
        func unchanged(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                && CleanupIdentity(info) == identities[url]
        }
        var result = Comparison()
        guard urls.count > 1 else { return result }
        var remaining = urls
        var attempts = 0
        while remaining.count > 1 {
            let keeper = remaining[0]
            var matched = [URL]()
            var retry = false
            for (index, url) in remaining.enumerated().dropFirst() {
                try Task.checkCancellation()
                attempts += 1
                guard attempts <= 2 * urls.count else {
                    issues[root.path] = L("达到文件核验上限，部分文件未检查")
                    result.withheld.formUnion(remaining)
                    return result
                }
                do {
                    // Byte equality alone cannot tell which side changed since hashing.
                    guard unchanged(keeper) else { throw ComparisonFailure(url: keeper) }
                    guard unchanged(url) else { throw ComparisonFailure(url: url) }
                    let equal = try compare(url, keeper, root)
                    guard unchanged(keeper) else { throw ComparisonFailure(url: keeper) }
                    guard unchanged(url) else { throw ComparisonFailure(url: url) }
                    if equal { matched.append(url) }
                    else { result.changed.insert(url) }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let failed = (error as? ComparisonFailure)?.url
                    let lostKeeper = failed == keeper || !unchanged(keeper)
                    issues[(lostKeeper ? keeper : url).path] = L("无法核对文件内容，已保留")
                    if lostKeeper {
                        result.withheld.insert(keeper)
                        remaining = matched + remaining[index...]
                        retry = true
                        break
                    }
                    result.withheld.insert(url)
                    if failed != url { result.withheld.insert(keeper) }
                }
            }
            if retry { continue }
            for url in matched { result.copies[url] = keeper }
            if matched.isEmpty && !result.withheld.isEmpty { result.withheld.insert(keeper) }
            return result
        }
        result.withheld.formUnion(remaining)
        return result
    }

    // Only a completed comparison can report different contents. An I/O
    // failure or a changing file is not evidence that either file is unique.
    static func identical(_ a: URL, _ b: URL, root: URL) throws -> Bool {
        try Task.checkCancellation()
        let failure = CleanupError(L("无法核对文件内容，已保留"))
        let left = localFile(a, under: root)
        guard left >= 0 else { throw ComparisonFailure(url: a) }
        defer { close(left) }
        let right = localFile(b, under: root)
        guard right >= 0 else { throw ComparisonFailure(url: b) }
        defer { close(right) }
        var l = stat(), r = stat()
        guard fstat(left, &l) == 0 else { throw ComparisonFailure(url: a) }
        guard fstat(right, &r) == 0 else { throw ComparisonFailure(url: b) }
        guard l.st_ino != r.st_ino || l.st_dev != r.st_dev else { throw failure }
        let first = CleanupIdentity(l), second = CleanupIdentity(r)
        var equal = l.st_size == r.st_size
        var remaining = l.st_size
        var x = [UInt8](repeating: 0, count: 262144), y = x
        while equal && remaining > 0 {
            try Task.checkCancellation()
            let count = min(Int(remaining), x.count)
            guard read(left, &x, count) == count else { throw ComparisonFailure(url: a) }
            guard read(right, &y, count) == count else { throw ComparisonFailure(url: b) }
            equal = x.prefix(count).elementsEqual(y.prefix(count))
            remaining -= Int64(count)
        }
        try Task.checkCancellation()
        guard fstat(left, &l) == 0, first == CleanupIdentity(l),
              lstat(a.path, &l) == 0, first == CleanupIdentity(l) else { throw ComparisonFailure(url: a) }
        guard fstat(right, &r) == 0, second == CleanupIdentity(r),
              lstat(b.path, &r) == 0, second == CleanupIdentity(r) else { throw ComparisonFailure(url: b) }
        return equal
    }

    static func duplicateReason(keeper: URL, root: URL) -> String {
        L("内容相同 · 保留 %@", String(keeper.path.dropFirst(root.path.count + 1)))
    }

    // Bind the comparison to the retained file across slow occupancy checks.
    // A missing or replaced keeper must not turn a duplicate into the last copy.
    static func keeperIdentity(_ proof: DownloadProof) -> CleanupIdentity? {
        guard let keeper = proof.keeper else { return nil }
        return currentIdentity(keeper, under: proof.root)
    }

    static func currentIdentity(_ url: URL, under root: URL) -> CleanupIdentity? {
        let fd = localFile(url, under: root)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return CleanupIdentity(info)
    }

    static func hasNoPartialDownload(_ item: SpecialtyArtifact) -> Bool {
        guard item.kind.isDownload else { return true }
        for suffix in [".part",".crdownload",".download",".aria2"] {
            var sibling = stat()
            if lstat(item.id + suffix, &sibling) == 0 || errno != ENOENT { return false }
        }
        return true
    }

    static func validate(_ item: SpecialtyArtifact, capture: (DownloadArchive.Evidence) -> Void = { _ in }) -> Bool {
        if item.kind.document { return DocumentAudit.validate(item) }
        guard let proof = item.download else { return !item.kind.isDownload }
        guard item.kind.isDownload, ["Downloads","Desktop"].contains(proof.root.lastPathComponent),
              item.kind != .downloadArchive || proof.extracted || proof.manualOnly == true else { return false }
        let fd = localFile(item.url, under: proof.root)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, CleanupIdentity(info) == item.identity else { return false }
        guard hasNoPartialDownload(item) else { return false }
        if let keeper = proof.keeper { return (try? identical(item.url, keeper, root: proof.root)) == true }
        return !proof.extracted || DownloadArchive.matches(item.url, root: proof.root, capture: capture)
    }

    private static func inventory(_ root: URL, now: Date, issues: inout [String:String]) throws -> [File] {
        var list: [File] = []
        var remaining = 50_000
        func walk(_ folder: URL, depth: Int) throws {
            try Task.checkCancellation()
            if !directory(folder, root: root) {
                if depth == 0 { issues[root.path] = L("无法读取或处于受保护目录") }
                return
            }
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) }
            catch {
                issues[folder.path] = (error as? CocoaError)?.code == .fileReadNoPermission
                    ? L("无法读取此文件夹。请在「系统设置」的「隐私与安全性」中检查「文件与文件夹」权限。")
                    : error.localizedDescription
                return
            }
            let siblings = Set(names)
            for name in names.sorted() where !name.hasPrefix(".") {
                try Task.checkCancellation()
                guard remaining > 0 else { issues[root.path] = L("已达到目录扫描上限"); return }
                remaining -= 1
                let url = folder.appendingPathComponent(name, isDirectory: false)
                let ext = url.pathExtension.lowercased()
                var st = stat()
                guard lstat(url.path, &st) == 0 else {
                    if errno != ENOENT { issues[url.path] = L("无法读取下载文件") }
                    continue
                }
                guard st.st_flags & UInt32(SF_DATALESS) == 0, st.st_uid == geteuid(),
                      !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { continue }
                if st.st_mode & S_IFMT == S_IFDIR {
                    if depth < 2, ext.isEmpty, !["node_modules","Pods","vendor","build"].contains(name),
                       !protected.contains(where: { name.lowercased().contains($0) }) {
                        try walk(url, depth: depth + 1)
                    }
                    continue
                }
                guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_size > 0,
                      installers.contains(ext) || tests.contains(ext) || archives.contains(ext) else { continue }
                let lower = name.lowercased()
                let testing = tests.contains(ext) || lower.range(of: #"(?:^|[-_. ])(?:debug|qa|test|beta|ad-hoc)(?:[-_. ]|$)"#, options:.regularExpression) != nil
                let kind: SpecialtyKind = archives.contains(ext) ? .downloadArchive : testing ? .testPackage : .installer
                let latest = max(st.st_birthtimespec.tv_sec, st.st_mtimespec.tv_sec, st.st_ctimespec.tv_sec)
                let added = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate
                let cutoff = now.addingTimeInterval(-7 * 86400)
                let incomplete = [".part",".crdownload",".download",".aria2"].contains { siblings.contains(name + $0) }
                var reason: String?
                if st.st_mode & 0o020 != 0 && manualInstaller(url, kind: kind, root: root) {
                    reason = L("同组用户可写，请确认无需保留")
                } else if (testing && archives.contains(ext)) || protected.contains(where: lower.contains) || ext == "aab" || lower.contains("release") {
                    reason = L("可能是备份或发布包")
                } else if Double(latest) > cutoff.timeIntervalSince1970 || (added ?? .distantPast) > cutoff {
                    reason = L("最近 7 天内新增或修改")
                }
                list.append(File(url: url, kind: kind, info: st, incomplete: incomplete, reason: reason))
            }
        }
        try walk(root, depth: 0)
        return list
    }

    static func scan(root: URL, storage: CleanupStorage, now: Date = .now,
                     issues: inout [String:String], digests: ScanDigests? = nil,
                     compareFiles: (URL, URL, URL) throws -> Bool = identical) throws -> [SpecialtyCandidate] {
        let files = try inventory(root, now: now, issues: &issues).sorted {
            if $0.info.st_size != $1.info.st_size { return $0.info.st_size > $1.info.st_size }
            if $0.numberedCopy != $1.numberedCopy { return !$0.numberedCopy }
            if $0.info.st_mtimespec.tv_sec != $1.info.st_mtimespec.tv_sec { return $0.info.st_mtimespec.tv_sec > $1.info.st_mtimespec.tv_sec }
            return $0.url.path < $1.url.path
        }
        var latest: [String:String] = [:]
        for file in files {
            if let (key,v) = file.family, v.compare(latest[key] ?? "", options: .numeric) == .orderedDescending { latest[key] = v }
        }
        var snapshots: [URL:SpecialtyArtifact] = [:]
        var failures: [URL:String] = [:]
        var groups: [String:[SpecialtyArtifact]] = [:]
        var rows: [SpecialtyCandidate] = []
        var budget: Int64 = 16 * 1024 * 1024 * 1024
        var selected: [File] = []
        var pending = Set<URL>()
        for file in files.filter({ $0.reason == nil }) + files.filter({ $0.reason != nil }) where !file.incomplete {
            try Task.checkCancellation()
            guard file.info.st_size <= budget, selected.count < 2_000 else {
                issues[root.path] = L("已达到下载文件核对上限")
                pending.insert(file.url)
                continue
            }
            selected.append(file)
            budget -= file.info.st_size
        }
        var busy = Set<String>()
        for start in stride(from: 0, to: selected.count, by: 100) {
            let urls = selected[start...].prefix(100).map(\.url)
            do { busy.formUnion(try SpecialtyInspection.busyDownloads(urls)) }
            catch {
                try Task.checkCancellation()
                issues[root.path] = error.localizedDescription
                busy.formUnion(urls.map(\.path))
            }
        }
        for file in selected {
            try Task.checkCancellation()
            guard !busy.contains(file.url.path) else { continue }
            let snapshot: SpecialtyArtifact
            do {
                snapshot = try storage.specialtySnapshot(file.url, kind: file.kind, manualRoot: file.reason == nil ? nil : root, scanDigests: digests)
            } catch {
                try Task.checkCancellation()
                failures[file.url] = error.localizedDescription
                continue
            }
            guard snapshot.identity == CleanupIdentity(file.info), snapshot.bytes > 0 else { continue }
            snapshots[file.url] = snapshot
            if file.reason == nil && file.kind != .downloadArchive { groups[snapshot.fingerprint, default: []].append(snapshot) }
        }
        var comparisons = [String: Comparison]()
        for (key, group) in groups where group.count > 1 {
            comparisons[key] = try compareGroup(group, root: root, issues: &issues, using: compareFiles)
        }
        for file in files {
            try Task.checkCancellation()
            let url = file.url
            func add(_ detail: String, _ artifact: SpecialtyArtifact? = nil, recommended: Bool = false) {
                rows.append(.init(url: url, kind: file.kind, bytes: Int64(file.info.st_blocks) * 512,
                                  artifact: artifact, reason: detail, recommended: recommended))
            }
            if file.incomplete { add(L("下载尚未完成")); continue }
            if pending.contains(url) { add(L("本次未核对")); continue }
            guard let snapshot = snapshots[url] else {
                if busy.contains(url.path) { add(L("正在使用或无法确认状态")) }
                else if let reason = failures[url] { add(reason) }
                else { add(L("正在使用或无法确认状态")) }
                continue
            }
            func manual(_ reason: String) {
                var item = snapshot
                item.download = DownloadProof(root: root, keeper: nil, extracted: false, manualOnly: true)
                add(reason)
                rows[rows.count - 1].manualArtifact = item
            }
            if let reason = file.reason { manual(reason); continue }
            var item = snapshot
            var detail = file.kind == .testPackage ? L("测试安装包，请确认无需留档") : L("下载已超过 7 天，请确认不再需要")
            if let (key,v) = file.family, let newer = latest[key], newer != v {
                detail = L("按文件名识别为旧版 · 另有 %@", newer)
            }
            if file.kind == .installer, ["pkg","dmg"].contains(url.pathExtension.lowercased()) {
                let base = url.deletingPathExtension().lastPathComponent
                let title = version.firstMatch(in: base, range: NSRange(base.startIndex..., in: base))
                    .flatMap { Range($0.range(at: 1), in: base) }.map { String(base[$0]) } ?? base
                if !title.isEmpty && !title.contains("/") && FileManager.default.fileExists(atPath: "/Applications/" + title + ".app") {
                    detail += " · " + L("找到同名应用")
                }
            }
            var recommended = false
            var keeper: URL?
            var extracted = false
            if file.kind == .downloadArchive {
                guard !Task.isCancelled, DownloadArchive.matches(url, root: root) else { manual(L("未核实完整解压内容")); continue }
                extracted = true
                detail = L("已与解压目录逐文件核对")
            } else if let comparison = comparisons[snapshot.fingerprint] {
                if comparison.withheld.contains(url) {
                    add(L("无法核对文件内容，已保留"))
                    continue
                }
                if comparison.changed.contains(url) {
                    add(L("文件或保留副本已变化"))
                    continue
                }
                guard let other = comparison.copies[url] else {
                    add(L("保留副本，避免同时移除"))
                    rows[rows.count - 1].retainedCopy = snapshot
                    continue
                }
                keeper = other
                detail = duplicateReason(keeper: other, root: root)
                recommended = file.kind == .installer && snapshots[other]?.kind == .installer
            }
            item.download = DownloadProof(root: root, keeper: keeper, extracted: extracted)
            add(detail, item, recommended: recommended)
        }
        return rows
    }
}
