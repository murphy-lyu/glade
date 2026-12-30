import Darwin
import Foundation

enum DevelopmentCleanupKind: String, Codable, Sendable, CaseIterable {
    case xcodeBuild, appleRuntime, androidImage

    var title: String {
        switch self {
        case .xcodeBuild: return L("Xcode 编译产物")
        case .appleRuntime: return L("Xcode 模拟器运行时")
        case .androidImage: return L("Android 模拟器系统镜像")
        }
    }
}

struct DevelopmentCleanupItem: Codable, Identifiable, Sendable {
    let kind: DevelopmentCleanupKind
    let title: String
    var detail: String
    let path: String
    let bytes: Int64?
    var recommendation: String
    var canPreview: Bool
    var xcodePreview: XcodeBuildPreview? = nil
    var androidPackage: AndroidImagePackage? = nil
    var androidDirectory: AndroidImagePackage.DirectoryIdentity? = nil
    var androidRecoverySource: AndroidImageCatalog.Archive? = nil
    var appleRuntime: AppleSimulatorRuntimes.PreviewIdentity? = nil

    var emptyResult: Bool? = nil
    var simulatorCount: Int? = nil
    var runtimeDownloadBytes: Int64? = nil
    var runtimeSelectable: Bool {
        kind == .appleRuntime && canPreview && appleRuntime != nil && runtimeDownloadBytes != nil
    }

    var id: String { kind.rawValue + ":" + path }
}

struct XcodeBuildPreview: Codable, Sendable {
    struct File: Codable, Identifiable, Sendable {
        let relativePath: String
        let bytes: Int64
        var id: String { relativePath }
    }

    let files: [File]
    var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
}

enum DevelopmentCleanupInventory {
    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     kinds: Set<DevelopmentCleanupKind> = Set(DevelopmentCleanupKind.allCases)) async throws -> [DevelopmentCleanupItem] {
        var items: [DevelopmentCleanupItem] = []
        if kinds.contains(.xcodeBuild) {
            items += try collect(.xcodeBuild) { try XcodeBuildArtifacts.scan(home: home) }
        }
        if kinds.contains(.appleRuntime) {
            try Task.checkCancellation()
            let runtime = try collect(.appleRuntime) { try AppleSimulatorRuntimes.scan() }
            items += try await AppleRuntimeCatalog.annotate(runtime)
        }
        if kinds.contains(.androidImage) {
            try Task.checkCancellation()
            let android = try collect(.androidImage) { try AndroidSystemImages.scan(home: home) }
            items += try await AndroidSystemImages.revalidatePreviews(AndroidImageCatalog.annotate(android), home: home)
        }
        return items
    }

    private static func collect(_ kind: DevelopmentCleanupKind,
                                scan: @Sendable () throws -> [DevelopmentCleanupItem]) throws -> [DevelopmentCleanupItem] {
        do {
            return try scan()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return [DevelopmentCleanupItem(kind: kind, title: L("未能完成盘点"), detail: error.localizedDescription,
                                           path: "", bytes: nil, recommendation: L("保留 · 清单不完整"), canPreview: false)]
        }
    }
}

enum XcodeBuildArtifacts {
    static func scan(home: URL) throws -> [DevelopmentCleanupItem] {
        let root = home.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        return try scan(root: root)
    }

    static func scan(root: URL, workspaceRoots: [URL]? = nil) throws -> [DevelopmentCleanupItem] {
        guard try hasLocalRoot(root) else { return [] }
        let files = FileManager.default
        var items: [DevelopmentCleanupItem] = []
        let children = try files.contentsOfDirectory(atPath: root.path).sorted()
        for name in children {
            try Task.checkCancellation()
            let derived = root.appendingPathComponent(name, isDirectory: true)
            guard isLocalDirectory(derived) else { continue }
            let build = derived.appendingPathComponent("Build", isDirectory: true)
            let output = build.appendingPathComponent("Intermediates.noindex", isDirectory: true)
            let metadata = derived.appendingPathComponent("info.plist")
            let workspace = workspacePath(from: metadata, allowed: workspaceRoots)
            let title = workspace?.deletingPathExtension().lastPathComponent ?? derived.lastPathComponent
            if !hasLocalOutput(output, in: build) {
                items.append(DevelopmentCleanupItem(kind: .xcodeBuild, title: title,
                    detail: workspace?.path ?? L("未能从 Xcode 元数据确定工程归属。"),
                    path: derived.path, bytes: nil, recommendation: L("保留 · 无可验证的编译中间产物"), canPreview: false))
                continue
            }

            let preview = try workspace == nil ? nil : inspect(output)
            items.append(DevelopmentCleanupItem(kind: .xcodeBuild, title: title,
                detail: workspace.map { L("工程 %@", String(describing: $0.path)) } ?? L("未能从 Xcode 元数据确定工程归属。"),
                path: output.path, bytes: preview?.bytes,
                recommendation: preview.map { L("可预览 · 已识别 %@ 个可重建编译文件", String(describing: $0.files.count)) }
                    ?? L("保留 · 归属、文件类型或读取结果未通过核对"),
                canPreview: preview != nil, xcodePreview: preview))
        }
        return items
    }

    static func preview(output: URL, in root: URL, workspaceRoots: [URL]? = nil, inspected: XcodeBuildPreview? = nil) throws -> (workspace: URL, files: [XcodeBuildPreview.File])? {
        let build = output.deletingLastPathComponent()
        let derived = build.deletingLastPathComponent()
        guard output.lastPathComponent == "Intermediates.noindex", build.lastPathComponent == "Build",
              derived.deletingLastPathComponent().path == root.path,
              try hasLocalRoot(root), isLocalDirectory(derived), hasLocalOutput(output, in: build),
              let workspace = verifiedWorkspace(for: output, allowed: workspaceRoots),
              let preview = try inspected ?? inspect(output) else { return nil }
        return (workspace, preview.files)
    }

    private static func hasLocalRoot(_ root: URL) throws -> Bool {
        var rootInfo = stat()
        if lstat(root.path, &rootInfo) != 0 {
            if errno == ENOENT { return false }
            throw CocoaError(.fileReadNoPermission)
        }
        guard isLocalDirectory(root), root.path == root.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return true
    }

    private static func hasLocalOutput(_ output: URL, in build: URL) -> Bool {
        isLocalDirectory(build) && isLocalDirectory(output) && output.path == output.resolvingSymlinksInPath().path
    }

    private static func isLocalDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    private static func workspacePath(from url: URL, allowed: [URL]?) -> URL? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size < 65_536, info.st_flags & UInt32(SF_DATALESS) == 0,
              let data = try? Data(contentsOf: url),
              let values = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let path = values["WorkspacePath"] as? String, path.hasPrefix("/") else { return nil }
        // Do not resolve or stat arbitrary paths from Xcode metadata during a scheduled check.
        if let allowed {
            guard allowed.contains(where: { path.hasPrefix($0.path + "/") }),
                  !path.split(separator: "/").contains("..") else { return nil }
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            close(fd)
        }
        let workspace = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        guard isLocalDirectory(workspace) else { return nil }
        if ["xcworkspace", "xcodeproj"].contains(workspace.pathExtension) { return workspace }
        let manifest = workspace.appendingPathComponent("Package.swift")
        var manifestInfo = stat()
        guard lstat(manifest.path, &manifestInfo) == 0, manifestInfo.st_mode & S_IFMT == S_IFREG,
              manifestInfo.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        return workspace
    }

    private static func inspect(_ root: URL) throws -> XcodeBuildPreview? {
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0, let resolved = realpath(root.path, nil) else { return nil }
        defer { free(resolved) }
        let path = String(cString: resolved)
        var complete = true
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [], errorHandler: { _, _ in
            complete = false
            return false
        }) else { return nil }
        let prefix = path + "/"
        var files: [XcodeBuildPreview.File] = []
        for (index, child) in walker.enumerated() {
            try Task.checkCancellation()
            guard index < 200_000, let url = child as? URL, url.path.hasPrefix(prefix) else { return nil }
            var metadata = stat()
            let ext = url.pathExtension.lowercased()
            guard lstat(url.path, &metadata) == 0, metadata.st_dev == rootInfo.st_dev,
                  metadata.st_flags & UInt32(SF_DATALESS) == 0,
                  !["git", "xcarchive", "dsym", "p12", "mobileprovision", "keystore"].contains(ext),
                  url.lastPathComponent != ".git" else { return nil }
            switch metadata.st_mode & S_IFMT {
            case S_IFDIR: continue
            case S_IFREG:
                if metadata.st_nlink == 1 && compilerFile(url, extension: ext, expected: metadata) {
                    files.append(.init(relativePath: String(url.path.dropFirst(prefix.count)),
                                       bytes: Int64(metadata.st_blocks) * 512))
                }
            default:
                return nil
            }
        }
        guard complete, !files.isEmpty else { return nil }
        return XcodeBuildPreview(files: files.sorted { $0.relativePath < $1.relativePath })
    }

    static func verifiedWorkspace(for output: URL, allowed: [URL]? = nil) -> URL? {
        let derived = output.deletingLastPathComponent().deletingLastPathComponent()
        guard let workspace = workspacePath(from: derived.appendingPathComponent("info.plist"), allowed: allowed),
              !workspace.path.hasPrefix(derived.path + "/"), workspace.path != derived.path else { return nil }
        return workspace
    }

    private static func compilerFile(_ url: URL, extension ext: String, expected: stat) -> Bool {
        guard ["o", "swiftmodule", "swiftdeps", "pcm"].contains(ext) else { return false }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var verified = stat()
        guard fstat(descriptor, &verified) == 0, verified.st_mode & S_IFMT == S_IFREG,
              verified.st_dev == expected.st_dev, verified.st_ino == expected.st_ino,
              verified.st_nlink == 1, verified.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        return compilerHeader(descriptor, extension: ext)
    }

    static func compilerHeader(_ descriptor: Int32, extension ext: String) -> Bool {
        guard ["o", "swiftmodule", "swiftdeps", "pcm"].contains(ext) else { return false }
        var header = [UInt8](repeating: 0, count: 16)
        let count = header.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
        guard count == header.count else { return false }
        let magic = Array(header.prefix(4))
        switch ext {
        case "swiftmodule": return magic == [0xe2, 0x9c, 0xa8, 0x0e]
        case "swiftdeps": return magic == [0x44, 0x45, 0x50, 0x53]
        case "pcm" where magic == [0x43, 0x50, 0x43, 0x48]: return true
        default:
            let objectType = Array(header[12..<16])
            switch magic {
            case [0xce, 0xfa, 0xed, 0xfe], [0xcf, 0xfa, 0xed, 0xfe]: return objectType == [1, 0, 0, 0]
            case [0xfe, 0xed, 0xfa, 0xce], [0xfe, 0xed, 0xfa, 0xcf]: return objectType == [0, 0, 0, 1]
            default: return false
            }
        }
    }
}
