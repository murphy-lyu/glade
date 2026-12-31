import CryptoKit
import Darwin
import Foundation

enum SpecialtyKind: String, Codable, Sendable {
    case ndk27, ndk25, android35, xcodeCache, androidIntermediate
    case testCopy, testDependency, privateNDK

    case swiftModules, duplicateDocument, largeDocument
    var document: Bool { self == .duplicateDocument || self == .largeDocument }
    var projectFile: Bool { self == .swiftModules || projectCopy || self == .androidIntermediate }
    var projectCopy: Bool { self == .testCopy || self == .testDependency || self == .privateNDK }
    case installer, testPackage, downloadArchive

    var isDownload: Bool { self == .installer || self == .testPackage || self == .downloadArchive }

    static let cacheNames = ["SDKExplicitPrecompiledModules", "SDKStatCaches.noindex", "ModuleCache.noindex", "Index.noindex"]

    var title: String {
        switch self {
        case .swiftModules: return L("Swift 模块缓存")
        case .duplicateDocument: return L("重复文件")
        case .largeDocument: return L("大文件")
        case .installer: return L("软件安装包")
        case .testPackage: return L("测试安装包")
        case .downloadArchive: return L("下载压缩包")
        case .ndk27: return L("NDK r27 下载包")
        case .ndk25: return L("NDK r25b 下载包")
        case .android35: return L("Android 35 系统镜像下载包")
        case .testCopy: return L("重复验收文件")
        case .testDependency: return L("重复测试依赖")
        case .privateNDK: return L("项目内重复 NDK")
        case .androidIntermediate: return L("Android 编译中间产物")
        case .xcodeCache: return L("Xcode 编译缓存")
        }
    }

    // Exact official artifacts, including packages superseded in the current SDK catalog.
    var archive: AndroidImageCatalog.Archive? {
        let path: String
        let size: Int64
        let hash: String
        switch self {
        case .ndk27:
            (path, size, hash) = ("android-ndk-r27-darwin.zip", 836_135_405,
                "2f2ef00b22fe22c1c9c78fda1b38ea7ffa6528e25eac0b70a92f8cb0093143be")
        case .ndk25:
            (path, size, hash) = ("android-ndk-r25b-darwin.zip", 716_592_117,
                "7e12f1f809878d4f5d5a901809277aa31546d36c10730fade2036d7d95b3607a")
        case .android35:
            (path, size, hash) = ("sys-img/google_apis/arm64-v8a-35_r09.zip", 1_778_933_980,
                "d2e7c6076e5df54d3677605a324daf9edf813b2808c216bdb1687f6b2b6aed99")
        case .swiftModules, .duplicateDocument, .largeDocument, .testCopy, .testDependency, .privateNDK, .androidIntermediate, .xcodeCache, .installer, .testPackage, .downloadArchive: return nil
        }
        return .init(url: URL(string: "https://dl.google.com/android/repository/" + path)!, size: size, checksum: hash)
    }
}

struct SpecialtyArtifact: Codable, Identifiable, Equatable, Sendable {
    let url: URL
    let kind: SpecialtyKind
    let identity: CleanupIdentity
    let parent: CleanupIdentity
    var survivor: ProjectSurvivor? = nil
    var download: DownloadProof? = nil
    let fingerprint: String
    let bytes: Int64
    var id: String { url.path }
}

struct SpecialtyBatch: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let date: Date
    let artifacts: [SpecialtyArtifact]
    let staging: CleanupIdentity
    var name: String { "Glade-Specialty-" + id.uuidString }
}

struct SpecialtyReceipt: Identifiable, Sendable {
    let batch: SpecialtyBatch
    let remaining: Int
    let restored: Int
    let inTrash: Bool
    var id: UUID { batch.id }
    // A move on the same volume preserves the batch and releases no payload blocks.
    var releasedBytes: Int64? { inTrash && remaining == batch.artifacts.count ? 0 : nil }
}

struct SpecialtyCandidate: Identifiable, Sendable {
    let url: URL
    let kind: SpecialtyKind
    let bytes: Int64
    let artifact: SpecialtyArtifact?
    let reason: String
    // Never included in recommendations or category-wide selection.
    var manualArtifact: SpecialtyArtifact? = nil
    var selectable: SpecialtyArtifact? { artifact ?? manualArtifact }
    var retainedCopy: SpecialtyArtifact? = nil
    var recommended = false
    var desktop = false
    var id: String { url.path }
}

enum SpecialtyInspection {
    static func candidate(at url: URL, readOnly: Bool = false) async -> SpecialtyCandidate? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let kind: SpecialtyKind
        if SpecialtyKind.cacheNames.contains(url.lastPathComponent) {
            kind = .xcodeCache
        } else if url.pathExtension.lowercased() == "zip",
                  let match = [SpecialtyKind.ndk27, .ndk25, .android35].first(where: { $0.archive?.size == info.st_size }) {
            kind = match
        } else { return nil }

        let storage = CleanupStorage.personal
        let before = try? storage.specialtySnapshot(url, kind: kind)
        var reason = L("此项目的重建来源尚未核实，先保留。")
        var verified: SpecialtyArtifact?
        if readOnly, let before {
            let verifiedArchive = kind.archive.map { (try? $0.verify(file: url)) == true } ?? false
            return SpecialtyCandidate(url: url, kind: kind, bytes: before.bytes, artifact: nil,
                                      reason: kind == .xcodeCache ? L("已识别 Xcode 生成缓存 · 本次只读")
                                        : verifiedArchive ? L("已识别官方归档版本 · 本次只读") : reason)
        }
        if let before {
            do {
                if let archive = kind.archive {
                    guard try archive.verify(file: url), try await reachable(archive),
                          try isDownloadCopy(url, kind: kind) else {
                        return SpecialtyCandidate(url: url, kind: kind, bytes: before.bytes, artifact: nil, reason: reason)
                    }
                } else {
                    guard try verifiedXcodeCache(before) else {
                        return SpecialtyCandidate(url: url, kind: kind, bytes: before.bytes, artifact: nil, reason: reason)
                    }
                }
                guard Date().timeIntervalSince1970 - Double(before.identity.modified) >= 300 else {
                    throw CleanupError(L("最近 5 分钟内有改动，请稍后重新扫描。"))
                }
                guard try !inUse(before) else {
                    throw CleanupError(kind == .xcodeCache ? L("此工程或缓存正在使用，结束相关任务后重新扫描。")
                        : L("下载包或相关工具正在使用，请稍后重新扫描。"))
                }
                guard try storage.specialtySnapshot(url, kind: kind) == before else {
                    throw CleanupError(L("扫描期间文件有变化，请重新扫描。"))
                }
                verified = before
                reason = kind == .xcodeCache ? L("已核对 Xcode 工程和缓存格式 · 可由构建重建")
                    : L("已核对官方原包和下载来源 · 可重新下载")
            } catch { reason = error.localizedDescription }
        }
        return SpecialtyCandidate(url: url, kind: kind, bytes: before?.bytes ?? Int64(info.st_blocks) * 512,
                                  artifact: verified, reason: reason)
    }

    struct Discovery {
        let paths: [URL]
        var issues: [String: String] = [:]
    }

    static func discover(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         project: URL? = nil, archives: Bool = true, xcode: Bool = true,
                         workspaceRoots: [URL] = [], directoryLimit: Int = 10_000) -> Discovery {
        let files = FileManager.default
        let folders = [".local", ".build", ".gradle", "downloads", "download-cache"]
        let ignored: Set<String> = [".git", "node_modules", "vendor", "Pods", "SourcePackages",
                                    "Intermediates.noindex", "Products", "CompilationCache.noindex",
                                    "caches", "build", "out", "dist", "src", "source", "captures", "logs"]
        let packages: Set<String> = ["app", "bundle", "xcarchive", "xcodeproj", "xcworkspace", "avd"]
        let archiveSizes = Set([SpecialtyKind.ndk27, .ndk25, .android35].compactMap { $0.archive?.size })
        // Automatic discovery stays outside macOS-protected user folders.
        // An explicitly opened project can still contribute its own directory.
        let roots = GitRepositoryInventory.backgroundLocations.map { home.appendingPathComponent($0, isDirectory: true) }
        var issues: [String: String] = [:]
        var visited = Set<String>()
        var found: [URL: Int64] = [:]

        func directoryExists(_ directory: URL) -> Bool {
            var info = stat()
            guard lstat(directory.path, &info) == 0 else {
                let code = errno
                // Optional locations can be missing or have a regular file as a parent.
                if code != ENOENT && code != ENOTDIR {
                    issues[directory.path] = NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription
                }
                return false
            }
            return info.st_mode & S_IFMT == S_IFDIR && info.st_flags & UInt32(SF_DATALESS) == 0
        }

        func entries(_ directory: URL) -> [URL] {
            guard !Task.isCancelled, directoryExists(directory),
                  directory.resolvingSymlinksInPath().path == directory.path else { return [] }
            do {
                return try files.contentsOfDirectory(atPath: directory.path).sorted().map {
                    directory.appendingPathComponent($0, isDirectory: false)
                }
            } catch {
                issues[directory.path] = error.localizedDescription
                return []
            }
        }

        func inspect(_ directory: URL, depth: Int) {
            guard !Task.isCancelled, depth >= 0, !visited.contains(directory.path) else { return }
            guard visited.count < directoryLimit else {
                if directoryExists(directory) { issues[directory.path] = L("已达到目录扫描上限") }
                return
            }
            let children = entries(directory)
            guard !children.isEmpty else { return }
            visited.insert(directory.path)
            let derived = children.contains { $0.lastPathComponent == "info.plist" }
            for child in children {
                let name = child.lastPathComponent
                if SpecialtyKind.cacheNames.contains(name) {
                    if xcode && derived { found[child] = 0 }
                } else if child.pathExtension.lowercased() == "zip" {
                    var info = stat()
                    if archives, lstat(child.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, archiveSizes.contains(info.st_size) {
                        found[child] = info.st_size
                    }
                } else if depth > 0 && !ignored.contains(name) && !packages.contains(child.pathExtension.lowercased()) {
                    inspect(child, depth: depth - 1)
                }
            }
        }

        // Check the standard cache location before exploring potentially large worktrees.
        if xcode { inspect(home.appendingPathComponent("Library/Developer/Xcode/DerivedData"), depth: 1) }
        let projects = roots.flatMap { root in
            let first = entries(root).filter { !$0.lastPathComponent.hasPrefix(".") && !packages.contains($0.pathExtension.lowercased()) && directoryExists($0) }
            let nested = first.flatMap { dir in
                guard !files.fileExists(atPath: dir.appendingPathComponent(".git").path) else { return [URL]() }
                return entries(dir).filter { !$0.lastPathComponent.hasPrefix(".") && !ignored.contains($0.lastPathComponent) && directoryExists($0) }
            }
            return [root] + first + nested
        } + [project].compactMap { $0 } + workspaceRoots
        let worktrees = projects.flatMap { entries($0.appendingPathComponent(".worktrees")).filter(directoryExists) }

        for root in projects + worktrees where archives {
            let gradle = root.appendingPathComponent(".gradle")
            for child in entries(gradle) where directoryExists(child) {
                inspect(child.appendingPathComponent("downloads"), depth: 1)
            }
        }
        for root in projects + worktrees {
            inspect(root, depth: 0)
            for name in folders { inspect(root.appendingPathComponent(name), depth: 3) }
        }
        let ordered = found.sorted { lhs, rhs in lhs.value == rhs.value ? lhs.key.path < rhs.key.path : lhs.value > rhs.value }
        // HomeScan.verify consumes the entire queue with at most two active checks.
        return Discovery(paths: ordered.map(\.key), issues: issues)
    }

    static func expand(_ urls: [URL]) -> [URL] {
        urls.flatMap { url -> [URL] in
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0 else { return [] }
            if metadata.st_mode & S_IFMT == S_IFDIR, !SpecialtyKind.cacheNames.contains(url.lastPathComponent) {
                return SpecialtyKind.cacheNames.map { url.appendingPathComponent($0, isDirectory: true) }
            }
            return [url]
        }
    }

    private static func isDownloadCopy(_ url: URL, kind: SpecialtyKind) throws -> Bool {
        let parent = url.deletingLastPathComponent()
        if ["downloads", "download", "download-cache"].contains(parent.lastPathComponent.lowercased()) { return true }
        guard kind == .android35 else { return false }

        // A project can place its downloaded archive outside a conventional cache.
        // Require a distinct, byte-matching unpacked image nearby in that case.
        let files = FileManager.default
        let neighbors = try files.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey],
                                                       options: [.skipsHiddenFiles]).filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        guard neighbors.count <= 64 else { return false }
        let roots = [parent] + neighbors
        for root in roots {
            let image = root.appendingPathComponent("arm64-v8a/system.img")
            guard image.resolvingSymlinksInPath().path == image.path, files.fileExists(atPath: image.path) else { continue }
            if try AndroidImageContents.matches(image, archivedAs: "arm64-v8a/system.img", in: url) { return true }
        }
        return false
    }

    static func verifiedXcodeCache(_ artifact: SpecialtyArtifact) throws -> Bool {
        let root = artifact.url.deletingLastPathComponent()
        let work = XcodeBuildArtifacts.verifiedWorkspace(for: root.appendingPathComponent("Build/Intermediates.noindex"))
        guard work != nil else { return false }
        return (try? root.appendingPathComponent("Build", isDirectory: true)
                .resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]))
                .map { $0.isDirectory == true && $0.isSymbolicLink != true } == true
    }

    // A single lsof pass covers idle files. Split only groups containing an open handle.
    static func busyDownloads(_ urls: [URL]) throws -> Set<String> {
        var busy = Set<String>()
        func probe(_ group: ArraySlice<URL>) throws {
            try Task.checkCancellation()
            guard !group.isEmpty else { return }
            let handles = try checkedCommand("/usr/sbin/lsof", ["-nP","-t","--"] + group.map(\.path),
                                             acceptsNoMatches: true)
            if handles.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            if group.count == 1 { busy.insert(group.first!.path); return }
            try probe(group.prefix(group.count / 2))
            try probe(group.dropFirst(group.count / 2))
        }
        try probe(urls[...])
        let disks = urls.filter { ["dmg","iso"].contains($0.pathExtension.lowercased()) }
        if !disks.isEmpty {
            do {
                let xml = try checkedCommand("/usr/bin/hdiutil", ["info","-plist"], acceptsNoMatches: false)
                guard let plist = try PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil) as? [String:Any],
                      let images = plist["images"] as? [[String:Any]] else { throw CleanupError(L("无法完成占用检查，请稍后重试。")) }
                for image in images {
                    guard let path = image["image-path"] as? String else { throw CleanupError(L("无法完成占用检查，请稍后重试。")) }
                    var info = stat()
                    let known = stat(path, &info) == 0
                    for disk in disks {
                        var local = stat()
                        if path == disk.path || lstat(disk.path, &local) != 0 ||
                            (known && local.st_dev == info.st_dev && local.st_ino == info.st_ino) { busy.insert(disk.path) }
                    }
                }
            } catch { busy.formUnion(disks.map(\.path)) }
        }
        return busy
    }

    static func inUse(_ artifact: SpecialtyArtifact) throws -> Bool {
        if artifact.kind.document { return try hasOpenHandles(artifact) }
        if artifact.kind.isDownload { return try busyDownloads([artifact.url]).contains(artifact.id) }
        if artifact.kind == .androidIntermediate {
            guard let repo = ProjectProducts.repository(artifact.url),
                  try ProjectProducts.ignored([artifact.url], in: repo) else { return true }
            return try ProjectProducts.busy(artifact.url, paths: ProjectProducts.handles())
        }
        if artifact.kind == .xcodeCache {
            if try hasOpenHandles(artifact) { return true }
            // An idle Xcode or a compiler for another project is not evidence of use.
            let root = artifact.url.deletingLastPathComponent()
            let workspace = XcodeBuildArtifacts.verifiedWorkspace(for: root.appendingPathComponent("Build/Intermediates.noindex"))
            let tools = ["Xcode", "xcodebuild", "swift", "clang", "XCBBuildService", "SWBBuildService", "SourceKitService"]
            let args = ["-nP", "-a", "-u", String(geteuid()), "-Fpfn"] + tools.flatMap { ["-c", $0] }
            let paths = try checkedCommand("/usr/sbin/lsof", args, acceptsNoMatches: true, pathRecords: true)
            return usesBuildRoot(paths, root: root, workspace: workspace)
        }
        let commands = try checkedCommand("/bin/ps", ["-ax", "-o", "comm="], acceptsNoMatches: false)
        let running = commands.split(whereSeparator: \.isNewline).map {
            ($0.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent.lowercased()
        }
        let android: Set<String> = ["studio", "emulator", "sdkmanager", "unzip", "ditto", "bsdtar", "tar"]
        if running.contains(where: { android.contains($0) || $0.hasPrefix("qemu-system") }) { return true }
        return try hasOpenHandles(artifact)
    }

    static func usesBuildRoot(_ records: String, root: URL, workspace: URL?) -> Bool {
        let roots = [root.path] + [workspace?.path].compactMap { $0 }
        return records.split(whereSeparator: \.isNewline).contains { record in
            guard record.hasPrefix("n/") else { return false }
            let path = record.dropFirst()
            return roots.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }

    static func hasOpenHandles(_ artifact: SpecialtyArtifact) throws -> Bool {
        let target = artifact.kind == .xcodeCache ? ["+D", artifact.url.path] : ["--", artifact.url.path]
        let handles = try checkedCommand("/usr/sbin/lsof", ["-t", "-a", "-u", String(geteuid())] + target,
                                         acceptsNoMatches: true)
        return !handles.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func checkedCommand(_ program: String, _ arguments: [String],
                                       acceptsNoMatches: Bool, pathRecords: Bool = false,
                                       environment: [String: String]? = nil) throws -> String {
        let command = Process()
        if let environment { command.environment = environment }
        let output = Pipe()
        command.executableURL = URL(fileURLWithPath: program)
        command.arguments = arguments
        command.standardOutput = output
        command.standardError = output
        try command.run()
        let timeout = DispatchWorkItem { if command.isRunning { command.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        let result = String(decoding: data, as: UTF8.self)
        // lsof +D can return 1 even when it reports a matching PID.
        let pidList = result.split(whereSeparator: \.isWhitespace).allSatisfy { Int($0) != nil }
        let validOutput = pathRecords ? result.split(whereSeparator: \.isNewline).allSatisfy {
            $0.first == "n" || $0.first == "f" || ($0.first == "p" && Int($0.dropFirst()) != nil)
        } : pidList
        let validStatus = acceptsNoMatches ? (0...1).contains(command.terminationStatus) && validOutput
                                         : command.terminationStatus == 0
        guard command.terminationReason == .exit, validStatus else {
            throw CleanupError(L("无法完成占用检查，请稍后重试。"))
        }
        return result
    }

    private static func reachable(_ archive: AndroidImageCatalog.Archive) async throws -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: archive.url)
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200 && http.url == archive.url &&
            http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == archive.size
    }
}
