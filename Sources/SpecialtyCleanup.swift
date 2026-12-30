import CryptoKit
import Darwin
import Foundation

enum SpecialtyKind: String, Codable, Sendable {
    case ndk27, ndk25, android35, xcodeCache

    static let cacheNames = ["SDKExplicitPrecompiledModules", "SDKStatCaches.noindex", "ModuleCache.noindex", "Index.noindex"]

    var title: String {
        switch self {
        case .ndk27: return L("NDK r27 下载包")
        case .ndk25: return L("NDK r25b 下载包")
        case .android35: return L("Android 35 系统镜像下载包")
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
        case .xcodeCache: return nil
        }
        return .init(url: URL(string: "https://dl.google.com/android/repository/" + path)!, size: size, checksum: hash)
    }
}

struct SpecialtyArtifact: Codable, Identifiable, Equatable, Sendable {
    let url: URL
    let kind: SpecialtyKind
    let identity: CleanupIdentity
    let parent: CleanupIdentity
    let fingerprint: String
    let bytes: Int64
    var id: String { url.path }
}

struct SpecialtyBatch: Codable, Sendable, Identifiable {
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
                guard Date().timeIntervalSince1970 - Double(before.identity.modified) >= 300,
                      try !inUse(before), try storage.specialtySnapshot(url, kind: kind) == before else {
                    throw CleanupError(L("正在使用或文件有变化，请稍后重新核对。"))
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
        let partial: Bool
    }

    static func discover(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         project: URL? = nil, archives: Bool = true, xcode: Bool = true) -> Discovery {
        let files = FileManager.default
        let folders = [".local", ".build", ".gradle", "downloads", "download-cache"]
        let ignored: Set<String> = [".git", "node_modules", "vendor", "Pods", "SourcePackages",
                                    "Intermediates.noindex", "Products", "CompilationCache.noindex",
                                    "caches", "build", "out", "dist", "src", "source", "captures", "logs"]
        let packages: Set<String> = ["app", "bundle", "xcarchive", "xcodeproj", "xcworkspace", "avd"]
        let archiveSizes = Set([SpecialtyKind.ndk27, .ndk25, .android35].compactMap { $0.archive?.size })
        // Automatic discovery stays outside macOS-protected user folders.
        // An explicitly opened project can still contribute its own directory.
        let roots = ["Developer", "IdeaProjects", "Projects"].map { home.appendingPathComponent($0, isDirectory: true) }
        var partial = false
        var visited = Set<String>()
        var found: [URL: Int64] = [:]

        func entries(_ directory: URL) -> [URL] {
            var info = stat()
            guard lstat(directory.path, &info) == 0 else {
                if errno != ENOENT { partial = true }
                return []
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0,
                  directory.resolvingSymlinksInPath().path == directory.path else { return [] }
            guard let names = try? files.contentsOfDirectory(atPath: directory.path) else {
                partial = true
                return []
            }
            return names.sorted().map { directory.appendingPathComponent($0) }
        }

        func inspect(_ directory: URL, depth: Int) {
            guard !Task.isCancelled, depth >= 0, !visited.contains(directory.path) else { return }
            let children = entries(directory)
            guard !children.isEmpty else { return }
            guard visited.count < 3500 else { partial = true; return }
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

        let projects = roots.flatMap { root in
            let first = entries(root).filter { !$0.lastPathComponent.hasPrefix(".") && !packages.contains($0.pathExtension.lowercased()) }
            let nested = first.flatMap { dir in
                guard !files.fileExists(atPath: dir.appendingPathComponent(".git").path) else { return [URL]() }
                return entries(dir).filter { !$0.lastPathComponent.hasPrefix(".") && !ignored.contains($0.lastPathComponent) }
            }
            return [root] + first + nested
        } + [project].compactMap { $0 }
        let worktrees = projects.flatMap { entries($0.appendingPathComponent(".worktrees")) }

        for root in projects + worktrees where archives {
            let gradle = root.appendingPathComponent(".gradle")
            for child in entries(gradle) {
                inspect(child.appendingPathComponent("downloads"), depth: 1)
            }
        }
        for root in projects + worktrees {
            inspect(root, depth: 0)
            for name in folders { inspect(root.appendingPathComponent(name), depth: 3) }
        }
        if xcode { inspect(home.appendingPathComponent("Library/Developer/Xcode/DerivedData"), depth: 1) }
        let ordered = found.sorted { lhs, rhs in lhs.value == rhs.value ? lhs.key.path < rhs.key.path : lhs.value > rhs.value }
        if ordered.count > 24 { partial = true }
        return Discovery(paths: ordered.prefix(24).map(\.key), partial: partial)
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

    static func inUse(_ artifact: SpecialtyArtifact) throws -> Bool {
        let commands = try checkedCommand("/bin/ps", ["-ax", "-o", "comm="], acceptsNoMatches: false)
        let running = commands.split(whereSeparator: \.isNewline).map {
            ($0.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent.lowercased()
        }
        let compilers: Set<String> = ["xcode", "xcodebuild", "swift", "swiftc", "swift-frontend", "clang",
                                      "clang++", "xcbbuildservice", "swbbuildservice", "sourcekitservice"]
        let android: Set<String> = ["studio", "emulator", "sdkmanager", "unzip", "ditto", "bsdtar", "tar"]
        if running.contains(where: {
            artifact.kind == .xcodeCache ? compilers.contains($0) :
                android.contains($0) || $0.hasPrefix("qemu-system")
        }) { return true }
        let target = artifact.kind == .xcodeCache ? ["+D", artifact.url.path] : ["--", artifact.url.path]
        let handles = try checkedCommand("/usr/sbin/lsof", ["-t", "-a", "-u", String(geteuid())] + target,
                                         acceptsNoMatches: true)
        return !handles.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func checkedCommand(_ program: String, _ arguments: [String],
                                       acceptsNoMatches: Bool) throws -> String {
        let command = Process()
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
        let validStatus = acceptsNoMatches ? (0...1).contains(command.terminationStatus) && pidList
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
