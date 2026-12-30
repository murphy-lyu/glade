import Foundation
import Darwin

struct Candidate: Identifiable, Codable, Sendable {
    var id: URL { url }
    let url: URL
    let bytes: Int64
    let files: Int
    let reason: String
    let impact: String
}

struct ToolResult: Codable, Sendable {
    let name: String
    let roots: [URL]
    let available: Int
    let issues: Int
    let bytes: Int64
    let candidates: [Candidate]
}

struct ProtectedUsage: Codable, Sendable {
    let name: String
    let root: URL
    var bytes: Int64 = 0
    var files = 0
    var issues = 0
}

struct ScanResult: Codable, Sendable {
    let volumeName: String
    let capacity: Int64
    let free: Int64
    let tools: [ToolResult]
    let protectedSessions: [ProtectedUsage]
}

enum Scanner {
    enum CleanupScope {
        case gradle, xcode, disk

        var toolName: String? {
            switch self {
            case .gradle: return "Gradle"
            case .xcode: return "Xcode"
            case .disk: return nil
            }
        }
    }

    private struct Usage {
        var bytes: Int64 = 0
        var files = 0
        var issues = 0
        var protected = false

        mutating func add(_ other: Usage) {
            bytes += other.bytes
            files += other.files
            issues += other.issues
            protected = protected || other.protected
        }
    }

    static func run(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                    gradleHome: URL? = nil, codexHome: URL? = nil, includeXcode: Bool = true,
                    includeGradle: Bool = true, includeSessions: Bool = true) throws -> ScanResult {
        let volume = try FileManager.default.attributesOfFileSystem(forPath: home.path)
        let xcode = home.appendingPathComponent("Library/Developer/Xcode/DerivedData")
        let gradle = (gradleHome ?? home.appendingPathComponent(".gradle")).appendingPathComponent("caches")
        let volumeName = (try? home.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? L("启动磁盘")
        var tools: [ToolResult] = []
        if includeXcode { tools.append(try scan(name: "Xcode", roots: [xcode], xcode: true)) }
        if includeGradle { tools.append(try scan(name: "Gradle", roots: [gradle], xcode: false)) }
        return ScanResult(volumeName: volumeName, capacity: (volume[.systemSize] as? NSNumber)?.int64Value ?? 0,
                          free: (volume[.systemFreeSize] as? NSNumber)?.int64Value ?? 0,
                          tools: tools, protectedSessions: includeSessions ? try sessions(home: home, codexHome: codexHome) : [])
    }

    static func sessions(home: URL, codexHome: URL?) throws -> [ProtectedUsage] {
        let codex = codexHome ?? home.appendingPathComponent(".codex")
        let gemini = home.appendingPathComponent(".gemini/tmp")
        return [
            try sessionUsage(name: "Codex", root: codex.appendingPathComponent("sessions"), layout: .codex),
            try sessionUsage(name: L("Codex 归档"), root: codex.appendingPathComponent("archived_sessions"), layout: .codex),
            try sessionUsage(name: "Gemini CLI", root: gemini, layout: .gemini)
        ]
    }

    static func refreshAfterCleanup(_ previous: ScanResult, scope: CleanupScope,
                                    home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> ScanResult {
        let tools = try previous.tools.map { tool in
            guard tool.name == scope.toolName else { return tool }
            return try scan(name: tool.name, roots: tool.roots, xcode: scope == .xcode)
        }
        return refreshCapacity(previous, tools: tools, home: home)
    }

    static func refreshCapacity(_ previous: ScanResult, tools: [ToolResult]? = nil,
                                home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ScanResult {
        let volume = try? FileManager.default.attributesOfFileSystem(forPath: home.path)
        return ScanResult(volumeName: previous.volumeName,
                          capacity: (volume?[.systemSize] as? NSNumber)?.int64Value ?? previous.capacity,
                          free: (volume?[.systemFreeSize] as? NSNumber)?.int64Value ?? previous.free,
                          tools: tools ?? previous.tools, protectedSessions: previous.protectedSessions)
    }

    private enum SessionLayout {
        case codex
        case gemini

        func descends(into name: String, at depth: Int) -> Bool {
            switch self {
            case .codex:
                return depth < 3 && name.utf8.count == (depth == 0 ? 4 : 2)
                    && name.utf8.allSatisfy { (48...57).contains($0) }
            case .gemini:
                return (depth == 0 && !name.hasPrefix(".")) || (depth == 1 && name == "chats")
            }
        }

        func matches(_ name: String, at depth: Int) -> Bool {
            switch self {
            case .codex:
                return (depth == 0 || depth == 3) && name.hasPrefix("rollout-")
                    && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
            case .gemini:
                return depth == 2 && name.hasPrefix("session-")
                    && (name.hasSuffix(".json") || name.hasSuffix(".jsonl"))
            }
        }
    }

    private static func sessionUsage(name: String, root: URL, layout: SessionLayout) throws -> ProtectedUsage {
        try Task.checkCancellation()
        var usage = ProtectedUsage(name: name, root: root)
        var rootInfo = stat()
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().path else {
            usage.issues += 1
            return usage
        }
        guard lstat(root.path, &rootInfo) == 0 else {
            if errno != ENOENT { usage.issues += 1 }
            return usage
        }
        guard rootInfo.st_mode & S_IFMT == S_IFDIR else {
            usage.issues += 1
            return usage
        }

        var pending = [(root, 0)]
        var seen = Set<ino_t>()
        var remaining = 100_000
        while let (folder, depth) = pending.popLast() {
            try Task.checkCancellation()
            guard let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [],
                                                              options: [.skipsSubdirectoryDescendants],
                                                              errorHandler: { _, _ in
                usage.issues += 1
                return true
            }) else {
                usage.issues += 1
                continue
            }
            for case let url as URL in entries {
                let name = url.lastPathComponent
                try Task.checkCancellation()
                guard remaining > 0 else {
                    usage.issues += 1
                    return usage
                }
                remaining -= 1
                let directory = layout.descends(into: name, at: depth)
                let session = layout.matches(name, at: depth)
                guard directory || session else { continue }
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_dev == rootInfo.st_dev,
                      info.st_flags & UInt32(SF_DATALESS) == 0 else {
                    usage.issues += 1
                    continue
                }
                let kind = info.st_mode & S_IFMT
                if directory && kind == S_IFDIR {
                    pending.append((url, depth + 1))
                } else if session && kind == S_IFREG {
                    if info.st_nlink <= 1 || seen.insert(info.st_ino).inserted {
                        usage.files += 1
                        usage.bytes += Int64(info.st_blocks) * 512
                    }
                } else if kind == S_IFLNK {
                    usage.issues += 1
                }
            }
        }
        return usage
    }

    private static func isGradleBuildCache(_ name: String) -> Bool {
        let prefix = "build-cache-"
        guard name.hasPrefix(prefix) else { return false }
        let version = name.utf8.dropFirst(prefix.utf8.count)
        return !version.isEmpty && version.allSatisfy { (48...57).contains($0) }
    }

    private static func scan(name: String, roots: [URL], xcode: Bool) throws -> ToolResult {
        var candidates: [Candidate] = []
        var seen = Set<String>()
        var issues = 0
        var available = 0
        var total: Int64 = 0
        let files = FileManager.default
        for configuredRoot in roots {
            let root = configuredRoot.resolvingSymlinksInPath()
            try Task.checkCancellation()
            // The probe deliberately excludes aliased roots, including linked ancestors.
            guard configuredRoot.standardizedFileURL.path == root.path else {
                issues += 1
                continue
            }
            var metadata = stat()
            guard lstat(root.path, &metadata) == 0 else {
                if errno != ENOENT { issues += 1 }
                continue
            }
            guard metadata.st_mode & S_IFMT == S_IFDIR else { issues += 1; continue }
            available += 1
            let hasGradleCacheTag = !xcode && files.fileExists(atPath: root.appendingPathComponent("CACHEDIR.TAG").path)
            var pending: [(URL, [String])] = [(root, [])]
            while let (folder, parentParts) = pending.popLast() {
                try Task.checkCancellation()
                guard let children = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
                    issues += 1
                    continue
                }
                if children.contains(where: { $0.lastPathComponent == ".git" }) {
                    issues += 1
                    continue
                }
                for child in children {
                    try Task.checkCancellation()
                    var entry = stat()
                    guard lstat(child.path, &entry) == 0 else { issues += 1; continue }
                    let kind = entry.st_mode & S_IFMT
                    guard entry.st_dev == metadata.st_dev else { issues += 1; continue }
                    if kind == S_IFREG {
                        if entry.st_nlink <= 1 || seen.insert("\(entry.st_dev):\(entry.st_ino)").inserted {
                            total += Int64(entry.st_blocks) * 512
                        }
                        continue
                    }
                    guard kind == S_IFDIR else { continue }
                    let relativeParts = parentParts + [child.lastPathComponent]
                    let matches = xcode
                        ? (parentParts.isEmpty && child.lastPathComponent == "ModuleCache.noindex")
                            || (relativeParts.count == 3
                                && relativeParts[1] == "Build"
                                && relativeParts[2] == "Intermediates.noindex")
                        : parentParts.isEmpty && hasGradleCacheTag && isGradleBuildCache(child.lastPathComponent)
                    if matches {
                        let usage = try measure(child, device: metadata.st_dev, seen: &seen)
                        total += usage.bytes
                        issues += usage.issues
                        if !usage.protected && usage.issues == 0 && usage.files > 0 {
                            candidates.append(Candidate(url: child, bytes: usage.bytes, files: usage.files,
                                reason: xcode ? L("Xcode 编译中间文件或模块缓存") : L("Gradle 本地构建缓存"),
                                impact: xcode ? L("下次构建可能需要重新编译") : L("下次构建可能需要重新生成产物")))
                        }
                    } else {
                        pending.append((child, relativeParts))
                    }
                }
            }
        }
        return ToolResult(name: name, roots: roots, available: available, issues: issues,
                          bytes: total, candidates: candidates.sorted { $0.bytes > $1.bytes })
    }

    private static func measure(_ root: URL, device: dev_t, seen: inout Set<String>) throws -> Usage {
        var usage = Usage()
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, errorHandler: { _, _ in
            usage.issues += 1
            return true
        }) else { usage.issues += 1; return usage }
        for case let url as URL in walker {
            try Task.checkCancellation()
            var entry = stat()
            guard lstat(url.path, &entry) == 0, entry.st_dev == device else {
                usage.issues += 1
                walker.skipDescendants()
                continue
            }
            let kind = entry.st_mode & S_IFMT
            if url.lastPathComponent == ".git" || ["xcarchive", "dsym", "apk", "aab", "keystore", "jks"].contains(url.pathExtension.lowercased()) {
                usage.protected = true
                walker.skipDescendants()
                continue
            }
            if kind == S_IFLNK {
                // Build intermediates can contain generated symlinks. Never traverse them.
                walker.skipDescendants()
                continue
            }
            if kind == S_IFREG {
                usage.files += 1
                if entry.st_nlink <= 1 || seen.insert("\(entry.st_dev):\(entry.st_ino)").inserted {
                    usage.bytes += Int64(entry.st_blocks) * 512
                }
            }
        }
        return usage
    }
}

func sizeText(_ bytes: Int64) -> String {
    if bytes == 0 { return "0 B" }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
}
