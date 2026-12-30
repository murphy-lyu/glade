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

    private static func directory(_ url: URL, root: URL) -> Bool {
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
            if fstatat(fd, name, &marker, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT { return false }
        }
        return true
    }

    // Check every parent. Do not follow links or materialize cloud placeholders.
    static func localFile(_ url: URL, under root: URL) -> Int32 {
        guard url.path.hasPrefix(root.path + "/"), !url.pathComponents.contains(".."), !url.pathComponents.contains(".") else { return -1 }
        var parent = url.deletingLastPathComponent()
        while true {
            guard directory(parent, root: root) else { return -1 }
            if parent.path == root.path { break }
            parent.deleteLastPathComponent()
        }
        var named = stat(), actual = stat(), base = stat()
        guard lstat(root.path, &base) == 0, lstat(url.path, &named) == 0,
              named.st_dev == base.st_dev, named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1,
              named.st_uid == geteuid(), named.st_flags & UInt32(SF_DATALESS) == 0 else { return -1 }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return -1 }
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

    static func identical(_ a: URL, _ b: URL, root: URL) -> Bool {
        let left = localFile(a, under: root)
        guard left >= 0 else { return false }
        defer { close(left) }
        let right = localFile(b, under: root)
        guard right >= 0 else { return false }
        defer { close(right) }
        var x = [UInt8](repeating: 0, count: 262144), y = x
        var l = stat(), r = stat()
        guard fstat(left, &l) == 0, fstat(right, &r) == 0, l.st_ino != r.st_ino, l.st_size == r.st_size else { return false }
        while !Task.isCancelled {
            let n = read(left, &x, x.count)
            guard n >= 0, read(right, &y, y.count) == n, x.prefix(n).elementsEqual(y.prefix(n)) else { return false }
            if n == 0 { return true }
        }
        return false
    }

    static func duplicateReason(keeper: URL, root: URL) -> String {
        L("内容相同 · 保留 %@", String(keeper.path.dropFirst(root.path.count + 1)))
    }

    static func validate(_ item: SpecialtyArtifact) -> Bool {
        if item.kind.document { return DocumentAudit.validate(item) }
        guard let proof = item.download else { return !item.kind.isDownload }
        guard item.kind.isDownload, ["Downloads","Desktop"].contains(proof.root.lastPathComponent),
              item.kind != .downloadArchive || proof.extracted || proof.manualOnly == true else { return false }
        let fd = localFile(item.url, under: proof.root)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, CleanupIdentity(info) == item.identity else { return false }
        for suffix in [".part",".crdownload",".download",".aria2"] {
            var sibling = stat()
            if lstat(item.id + suffix, &sibling) == 0 || errno != ENOENT { return false }
        }
        if let keeper = proof.keeper { return identical(item.url, keeper, root: proof.root) }
        return !proof.extracted || DownloadArchive.matches(item.url, root: proof.root)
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
                     issues: inout [String:String], digests: ScanDigests? = nil) throws -> [SpecialtyCandidate] {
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
        var groups: [String:[URL]] = [:]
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
            if file.reason == nil && file.kind != .downloadArchive { groups[snapshot.fingerprint, default: []].append(file.url) }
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
            } else if let group = groups[snapshot.fingerprint], group.count > 1, let other = group.first {
                guard other != url else {
                    add(L("保留副本，避免同时移除"))
                    rows[rows.count - 1].retainedCopy = snapshot
                    continue
                }
                guard identical(url, other, root: root) else { add(L("正在使用或无法确认状态")); continue }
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
