import Darwin
import CryptoKit
import Foundation

struct AndroidImagePackage: Codable, Hashable, Sendable {
    let id: String
    let revision: Revision

    struct DirectoryIdentity: Codable, Equatable, Sendable {
        let device: Int32
        let inode: UInt64

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    static func elements(_ name: String, in xml: XMLElement) -> [XMLElement] {
        (xml.children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName == name || $0.name == name }
    }

    struct Revision: Codable, Hashable, Sendable, CustomStringConvertible {
        let major: Int
        let minor: Int
        let micro: Int
        let preview: Int

        init?(_ xml: XMLElement) {
            func part(_ key: String, fallback: Int) -> Int? {
                let fields = AndroidImagePackage.elements(key, in: xml)
                if fields.isEmpty { return fallback }
                guard fields.count == 1, let raw = fields[0].stringValue,
                      let value = Int(raw), value >= 0 else { return nil }
                return value
            }
            guard let major = part("major", fallback: 0), major > 0,
                  let minor = part("minor", fallback: 0), let micro = part("micro", fallback: 0),
                  let preview = part("preview", fallback: 0) else { return nil }
            self.major = major
            self.minor = minor
            self.micro = micro
            self.preview = preview
        }

        var description: String {
            if preview > 0 { return L("%@.%@.%@ 预览版 %@", String(describing: major), String(describing: minor), String(describing: micro), String(describing: preview)) }
            if micro > 0 { return "\(major).\(minor).\(micro)" }
            if minor > 0 { return "\(major).\(minor)" }
            return String(major)
        }
    }
}

enum AndroidSystemImages {
    private struct References {
        var byPackage: [String: Set<String>] = [:]
        var complete = true
    }

    static func revalidatePreviews(
        _ rows: [DevelopmentCleanupItem], home: URL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> [DevelopmentCleanupItem] {
        guard rows.contains(where: { $0.kind == .androidImage && $0.canPreview }) else { return rows }
        let current = try scan(home: home, environment: environment)
        let byPath = Dictionary(grouping: current, by: \.path)
        return rows.map { row in
            guard row.kind == .androidImage, row.canPreview else { return row }
            guard let matches = byPath[row.path], matches.count == 1, let fresh = matches.first,
                  fresh.androidPackage == row.androidPackage, let directory = row.androidDirectory,
                  fresh.androidDirectory == directory else {
                return status(URL(fileURLWithPath: row.path), row.title, L("保留 · 镜像已变更或无法重新核对"))
            }
            return fresh.canPreview ? row : fresh
        }
    }

    static func scan(
        home: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> [DevelopmentCleanupItem] {
        let defaultSDK = home.appendingPathComponent("Library/Android/sdk", isDirectory: true)
        let defaultAVD = home.appendingPathComponent(".android/avd", isDirectory: true)
        let settings = ["ANDROID_HOME", "ANDROID_SDK_ROOT", "ANDROID_AVD_HOME", "ANDROID_USER_HOME",
                        "ANDROID_EMULATOR_HOME", "ANDROID_SDK_HOME"]
        let invalidOverride = settings.contains { key in
            guard let value = environment[key], !value.isEmpty else { return false }
            return !value.hasPrefix("/")
        }
        func directory(_ key: String) -> URL? {
            guard let path = environment[key], path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }

        let sdkRoots = unique([defaultSDK, directory("ANDROID_HOME"), directory("ANDROID_SDK_ROOT")].compactMap { $0 })
        let avdRoots = unique([defaultAVD, directory("ANDROID_AVD_HOME"),
                               directory("ANDROID_USER_HOME")?.appendingPathComponent("avd", isDirectory: true),
                               directory("ANDROID_EMULATOR_HOME")?.appendingPathComponent("avd", isDirectory: true),
                               directory("ANDROID_SDK_HOME")?.appendingPathComponent(".android/avd", isDirectory: true)].compactMap { $0 })
        let references = try avdReferences(avdRoots, home: home, initiallyComplete: !invalidOverride)
        var rows: [DevelopmentCleanupItem] = []
        var foundReadableRoot = false
        for sdk in sdkRoots {
            let images = sdk.appendingPathComponent("system-images", isDirectory: true)
            guard let entries = children(of: images) else {
                if !missing(images) {
                    rows.append(status(images, L("系统镜像目录不可安全读取"), L("保留所有未知镜像")))
                }
                continue
            }
            foundReadableRoot = true
            // Installed image packages occupy exactly three directory levels below system-images.
            for api in entries {
                try Task.checkCancellation()
                guard !api.lastPathComponent.hasPrefix(".") else { continue }
                guard let tags = children(of: api) else { rows.append(unknown(api)); continue }
                for tag in tags {
                    guard !tag.lastPathComponent.hasPrefix(".") else { continue }
                    guard let architectures = children(of: tag) else { rows.append(unknown(tag)); continue }
                    for image in architectures {
                        try Task.checkCancellation()
                        guard !image.lastPathComponent.hasPrefix(".") else { continue }
                        let package = ["system-images", api.lastPathComponent, tag.lastPathComponent, image.lastPathComponent]
                        guard let identity = AndroidImagePackage.DirectoryIdentity(image),
                              let id = packageID(package), let revision = packageMetadata(at: image, expectedID: id)?.revision,
                              let usage = try? ProjectUsage.scan(image, limit: 50_000),
                              usage.skipped == 0, !usage.reachedLimit,
                              AndroidImagePackage.DirectoryIdentity(image) == identity else {
                            rows.append(unknown(image))
                            continue
                        }
                        let devices = references.byPackage[id.lowercased(), default: []].sorted()
                        let recommendation: String
                        let note: String
                        if !devices.isEmpty {
                            recommendation = L("保留 · 有 AVD 引用")
                            note = L("引用设备：%@", String(describing: devices.joined(separator: "、")))
                        } else if !references.complete {
                            recommendation = L("保留 · AVD 引用核对不完整")
                            note = L("存在无法核对的设备配置或路径")
                        } else {
                            recommendation = L("可预览 · 未发现 AVD 引用")
                            note = L("未发现引用此镜像的 AVD，设备数据保持原位")
                        }
                        rows.append(DevelopmentCleanupItem(
                            kind: .androidImage, title: "\(api.lastPathComponent) · \(tag.lastPathComponent) · \(image.lastPathComponent)",
                            detail: L("%@ · 修订版 %@ · %@", String(describing: id), String(describing: revision), String(describing: note)),
                            path: image.path, bytes: usage.folders.first?.bytes, recommendation: recommendation,
                            canPreview: devices.isEmpty && references.complete,
                            androidPackage: AndroidImagePackage(id: id, revision: revision), androidDirectory: identity
                        ))
                    }
                }
            }
        }
        try Task.checkCancellation()
        if rows.isEmpty {
            var empty = status(defaultSDK.appendingPathComponent("system-images"),
                           foundReadableRoot ? L("未找到已安装的 Android 系统镜像") : L("未找到 Android 系统镜像目录"),
                           references.complete ? L("没有可预览的系统镜像，保留所有 AVD 设备数据") : L("AVD 引用核对不完整，保留所有设备数据"))
            empty.emptyResult = references.complete
            return [empty]
        }
        return rows.sorted { $0.path < $1.path }
    }

    static func recoverySDKRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> Set<URL> {
        let fallback = home.appendingPathComponent("Library/Android/sdk", isDirectory: true)
        let configured = ["ANDROID_HOME", "ANDROID_SDK_ROOT"].compactMap { key -> URL? in
            guard let path = environment[key], path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return Set(([fallback] + configured).map { $0.resolvingSymlinksInPath() })
    }

    private static func avdReferences(_ roots: [URL], home: URL, initiallyComplete: Bool) throws -> References {
        var references = References(complete: initiallyComplete)
        var devices: [URL] = []
        for root in roots {
            try Task.checkCancellation()
            guard let entries = children(of: root) else {
                if !missing(root) { references.complete = false }
                continue
            }
            for entry in entries {
                try Task.checkCancellation()
                switch entry.pathExtension.lowercased() {
                case "avd":
                    devices.append(entry)
                case "ini":
                    guard let stub = properties(at: entry) else { references.complete = false; continue }
                    if let path = stub["path"] {
                        guard path.hasPrefix("/") else { references.complete = false; continue }
                        devices.append(URL(fileURLWithPath: path, isDirectory: true))
                    } else if let relative = stub["path.rel"],
                              !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") {
                        let local = root.deletingLastPathComponent().appendingPathComponent(relative, isDirectory: true)
                        let standard = home.appendingPathComponent(".android").appendingPathComponent(relative, isDirectory: true)
                        let candidates = unique([local, standard]).filter { !missing($0) }
                        guard candidates.count == 1, let path = candidates.first else { references.complete = false; continue }
                        devices.append(path)
                    } else {
                        references.complete = false
                    }
                default:
                    continue
                }
            }
        }
        for device in unique(devices) {
            try Task.checkCancellation()
            guard device.pathExtension.lowercased() == "avd",
                  let config = properties(at: device.appendingPathComponent("config.ini", isDirectory: false)) else {
                references.complete = false
                continue
            }
            let images = config.filter { $0.key.hasPrefix("image.sysdir.") }.values
            if images.isEmpty { references.complete = false }
            for image in images {
                let components = image.split(separator: "/").map(String.init)
                guard !components.contains(".."), let start = components.lastIndex(of: "system-images"),
                      (image.hasPrefix("/") || start == 0),
                      let id = packageID(Array(components[start...])) else {
                    references.complete = false
                    continue
                }
                // Relative references can bind to any configured SDK and must protect all matching package IDs.
                references.byPackage[id.lowercased(), default: []].insert(device.deletingPathExtension().lastPathComponent)
            }
        }
        return references
    }

    private static func packageID(_ parts: [String]) -> String? {
        guard parts.count == 4, parts[0] == "system-images", parts[1].hasPrefix("android-"),
              parts.allSatisfy({ $0.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._-]*$"#, options: .regularExpression) != nil }) else { return nil }
        return parts.joined(separator: ";")
    }

    static func packageMetadata(at url: URL, expectedID: String) -> (revision: AndroidImagePackage.Revision, digest: Data)? {
        guard let data = regularData(at: url.appendingPathComponent("package.xml")),
              let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              doc.dtd == nil,
              let packages = try? doc.nodes(forXPath: "/*/*[local-name()='localPackage']"),
              packages.count == 1, let package = packages.first as? XMLElement,
              package.attribute(forName: "path")?.stringValue == expectedID,
              AndroidImagePackage.elements("revision", in: package).count == 1,
              let revision = AndroidImagePackage.elements("revision", in: package).first,
              let parsed = AndroidImagePackage.Revision(revision) else { return nil }
        let details = AndroidImagePackage.elements("type-details", in: package)
        guard details.count <= 1 else { return nil }
        if let detail = details.first {
            let abi = AndroidImagePackage.elements("abi", in: detail)
            guard abi.isEmpty || (abi.count == 1 && abi[0].stringValue == expectedID.components(separatedBy: ";").last) else { return nil }
        }
        return (parsed, Data(SHA256.hash(data: data)))
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        var paths = Set<String>()
        return urls.map(\.standardizedFileURL).filter { paths.insert($0.path).inserted }
    }

    private static func pathIsUnaliased(_ url: URL) -> Bool {
        url.standardizedFileURL.path == url.resolvingSymlinksInPath().path
    }

    static func missing(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    private static func children(of url: URL) -> [URL]? {
        var info = stat()
        guard pathIsUnaliased(url), lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        return try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
    }

    private static func regularData(at url: URL) -> Data? {
        var info = stat()
        guard pathIsUnaliased(url), lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size <= 2_000_000 else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func properties(at url: URL) -> [String: String]? {
        guard let data = regularData(at: url), let text = String(data: data, encoding: .utf8) else { return nil }
        var fields: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            let key = pair[0].trimmingCharacters(in: .whitespaces)
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            if let old = fields[key], old != value { return nil }
            fields[key] = value
        }
        return fields
    }

    private static func unknown(_ url: URL) -> DevelopmentCleanupItem {
        status(url, L("%@ · 未核实的系统镜像目录", String(describing: url.lastPathComponent)), L("保留 · 安装元数据或目录状态无法核对"))
    }

    private static func status(_ path: URL, _ title: String, _ reason: String) -> DevelopmentCleanupItem {
        DevelopmentCleanupItem(kind: .androidImage, title: title, detail: L("系统镜像与 AVD 设备数据分开处理。"),
                               path: path.path, bytes: nil, recommendation: reason, canPreview: false)
    }
}
