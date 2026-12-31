import Darwin
import Foundation

struct ProjectSpaceSnapshot: Codable, Sendable {
    let root: String
    let identity: String
    let measuredAt: Date
    let bytes: Int64
    let partial: Bool
    let folders: [String: Int64]

    var validSizes: Bool {
        bytes >= 0 && folders.values.allSatisfy { $0 >= 0 && $0 <= bytes }
    }

    init(_ usage: ProjectUsage, now: Date = .now) {
        let rootFolder = usage.folders[0]
        root = rootFolder.url.path
        identity = usage.identity
        measuredAt = now
        bytes = rootFolder.bytes
        partial = usage.isPartial
        folders = Dictionary(uniqueKeysWithValues: usage.rows(in: 0).lazy
            .filter { $0.folder != nil }.prefix(64).map { ($0.name, $0.bytes) })
    }
}

struct ProjectSpaceReport: Encodable, Sendable {
    enum Advice: String, Encodable, Sendable, CaseIterable {
        case rebuildable, review, keep

        var title: String {
            switch self {
            case .rebuildable: return L("可重建候选")
            case .review: return L("先核对")
            case .keep: return L("保留")
            }
        }
    }

    struct Finding: Encodable, Identifiable, Sendable {
        var id: String { path }
        let path: String
        let bytes: Int64
        let advice: Advice
        let reason: String
    }

    struct Change: Encodable, Identifiable, Sendable {
        var id: String { name }
        let name: String
        let bytes: Int64
    }

    let snapshot: ProjectSpaceSnapshot
    let previousAt: Date?
    let change: Int64?
    let growingFolders: [Change]
    let findings: [Finding]

    init(usage: ProjectUsage, previous: ProjectSpaceSnapshot?, now: Date = .now) {
        let snapshot = ProjectSpaceSnapshot(usage, now: now)
        self.snapshot = snapshot
        if let previous, previous.validSizes, previous.root == snapshot.root, previous.identity == snapshot.identity,
           previous.measuredAt < snapshot.measuredAt, !previous.partial, !snapshot.partial {
            previousAt = previous.measuredAt
            change = snapshot.bytes - previous.bytes
            growingFolders = snapshot.folders.compactMap { name, bytes in
                guard let before = previous.folders[name], bytes > before else { return nil }
                return Change(name: name, bytes: bytes - before)
            }.sorted { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
        } else {
            previousAt = nil
            change = nil
            growingFolders = []
        }
        findings = Self.findings(in: usage)
    }

    private static func findings(in usage: ProjectUsage) -> [Finding] {
        let root = usage.folders[0].url.path
        var referencedImages: [String: Int] = [:]
        for folder in usage.folders.lazy.filter({ $0.url.pathExtension.lowercased() == "avd" }).prefix(128) {
            guard folder.markers.contains("config.ini"),
                  let image = avdImagePath(folder.url.appendingPathComponent("config.ini")) else { continue }
            referencedImages[image, default: 0] += 1
        }

        var groups: [Advice: [Finding]] = [:]
        func add(_ finding: Finding) {
            groups[finding.advice, default: []].append(finding)
            if (groups[finding.advice]?.count ?? 0) >= 48 {
                groups[finding.advice] = Array(groups[finding.advice, default: []].sorted(by: largerFirst).prefix(12))
            }
        }
        for folder in usage.folders where folder.bytes > 0 {
            let path = String(folder.url.path.dropFirst(root == "/" ? 1 : root.count + 1))
            if let (advice, reason) = classify(folder, usage: usage, references: referencedImages) {
                if usage.isPartial && advice == .rebuildable {
                    add(Finding(path: path.isEmpty ? "." : path, bytes: folder.bytes, advice: .review,
                                reason: L("盘点不完整。完成核对后再处理。")))
                } else {
                    add(Finding(path: path.isEmpty ? "." : path, bytes: folder.bytes, advice: advice, reason: reason))
                }
            }
            for file in folder.largestFiles where file.bytes >= 10_000_000 {
                guard let (advice, reason) = classify(file) else { continue }
                let filePath = path.isEmpty ? file.name : path + "/" + file.name
                add(Finding(path: filePath, bytes: file.bytes, advice: advice, reason: reason))
            }
        }
        return Advice.allCases.flatMap { advice in
            (groups[advice] ?? []).sorted(by: largerFirst).prefix(12)
        }
    }

    private static func largerFirst(_ lhs: Finding, _ rhs: Finding) -> Bool {
        lhs.bytes == rhs.bytes ? lhs.path < rhs.path : lhs.bytes > rhs.bytes
    }

    private static func classify(_ folder: ProjectUsage.Folder, usage: ProjectUsage,
                                 references: [String: Int]) -> (Advice, String)? {
        let name = folder.url.lastPathComponent
        if folder.url.pathExtension.lowercased() == "avd" || folder.url.pathExtension.lowercased() == "xcarchive" {
            return (.keep, L("包含模拟器设备状态或发布归档，需要保留。"))
        }
        if let count = references[folder.url.path] {
            return (.keep, L("此镜像目录被本次发现的 %@ 个模拟器配置引用。", count.formatted()))
        }
        if !folder.markers.isDisjoint(with: ["system.img", "product.img", "userdata.img"]) {
            return (.keep, L("包含系统镜像或设备数据，需保留至引用和恢复方式核实。"))
        }
        if name == ".git" || name == ".worktrees" || folder.parent != nil && folder.markers.contains(".git") {
            return (.keep, L("包含版本库或独立工作树，可能有未提交或未同步的改动。"))
        }
        if [".signing", "SigningKeys"].contains(name) || folder.markers.contains("mapping.txt") {
            return (.keep, L("可能包含签名材料或发布混淆映射，按发布归档规则保留。"))
        }
        if folder.packageCount > 0 {
            return (.review, L("包含 %@ 个安装包或 SDK 产物，先核对发布、验收和回滚记录。", folder.packageCount.formatted()))
        }
        if name == "node_modules", let parent = folder.parent {
            let markers = usage.folders[parent].markers
            if markers.contains("package.json"),
               !markers.isDisjoint(with: ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock", "bun.lockb"]) {
                return (.rebuildable, L("同级有依赖清单和锁文件。先确认依赖可取，目录内的修改已另存。"))
            }
        }
        if ["SDKExplicitPrecompiledModules", "SDKStatCaches.noindex", "ModuleCache.noindex", "Index.noindex"].contains(name),
           folder.url.pathComponents.contains(where: { ["DerivedData", ".build", "build"].contains($0) }) {
            return (.rebuildable, L("位于构建目录中的 Xcode 缓存，可由构建生成。先确认构建和索引均已结束。"))
        }
        if name == "ndk" && folder.children.contains(where: { usage.folders[$0].markers.contains("source.properties") }) {
            return (.review, L("包含已安装的 NDK。先核对项目所需版本、正在运行的构建和重新下载来源。"))
        }
        if [".gradle", "gradle-home", ".gradle-user-home", "node_modules", "build", "dist", ".build", ".local",
            "verification", "evidence"].contains(name) && folder.bytes >= 10_000_000 {
            return (.review, L("此目录可能混有缓存、验收证据或交付包。请查看子项后再决定。"))
        }
        return nil
    }

    private static func classify(_ file: ProjectUsage.Row) -> (Advice, String)? {
        let name = file.name.lowercased()
        if name == "system.img" || name.hasPrefix("userdata") || name.hasSuffix(".qcow2") {
            return (.keep, L("这是镜像或模拟器设备状态，需先核对引用和恢复方式。"))
        }
        if name == "mapping.txt" {
            return (.keep, L("发布混淆映射可能用于还原崩溃堆栈，按版本归档。"))
        }
        if name.hasSuffix(".zip") || name.hasSuffix(".tar.gz") {
            return (.review, L("压缩包可能是下载副本、构建输入或唯一备份。先核对来源和复用情况。"))
        }
        if name.hasSuffix(".mp4") || name.hasSuffix(".mov") {
            return (.review, L("录屏可能是唯一验收证据。先核对是否已有可用归档。"))
        }
        return nil
    }

    private static func avdImagePath(_ config: URL) -> String? {
        guard config.resolvingSymlinksInPath().path == config.path else { return nil }
        let descriptor = open(config.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, (1...65_536).contains(info.st_size) else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        let length = read(descriptor, &bytes, bytes.count)
        guard length == bytes.count, let contents = String(bytes: bytes, encoding: .utf8) else { return nil }
        for line in contents.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if fields.count == 2, fields[0] == "image.sysdir.1", fields[1].hasPrefix("/") {
                return URL(fileURLWithPath: fields[1]).standardizedFileURL.path
            }
        }
        return nil
    }
}
