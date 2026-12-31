import Darwin
import Foundation

enum AppleSimulatorRuntimes {
    private static let storagePath = "/Library/Developer/CoreSimulator"

    struct PreviewIdentity: Codable, Hashable, Sendable {
        let uuid: UUID
        let build: String
        let version: String
        let platform: String?
        let architectures: [String]?

        func matchesDryRun(_ data: Data) -> Bool {
            let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = #"^Would delete [A-Z]: "# + uuid.uuidString + " "
            let release = NSRegularExpression.escapedPattern(for: "(\(version) - \(build)) (Ready)")
            return output.range(of: prefix + #"[^\r\n]+ "# + release + "$",
                                options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private struct Listing: Decodable {
        let runtimes: [Runtime]
        let devices: [String: [Device]]
    }

    private struct Runtime: Decodable {
        let identifier: String
        let name: String
        let platform: String?
        let version: String
        let buildversion: String?
        let bundlePath: String
        let isAvailable: Bool
        let lastUsage: [String: String]?
    }

    private struct Device: Decodable {
        let state: String?
    }

    private struct Devices: Decodable {
        let devices: [String: [Device]]
    }

    struct DeviceSets: Sendable {
        var paths: [URL] = []
        var complete = true

        static func discover(home: URL, environment: [String: String]) -> Self {
            var result = Self()
            let files = FileManager.default
            let primary = home.appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
                .resolvingSymlinksInPath().path
            var seen = Set([primary])

            func readPlist(_ file: URL) -> [String: Any]? {
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size > 0, info.st_size < 1_048_576,
                      let bytes = try? Data(contentsOf: file) else { return nil }
                return (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [String: Any]
            }

            func existing(_ folder: URL) -> [URL]? {
                var info = stat()
                guard folder.path == folder.resolvingSymlinksInPath().path,
                      lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
                return try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            }

            func marked(_ folder: URL, entries: [URL]) -> Bool {
                if readPlist(folder.appendingPathComponent("device_set.plist")) != nil { return true }
                // Recent CoreSimulator versions may only write individual device markers.
                return entries.contains { entry in
                    guard let uuid = UUID(uuidString: entry.lastPathComponent) else { return false }
                    let device = folder.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
                    guard existing(device) != nil,
                          let plist = readPlist(device.appendingPathComponent("device.plist")),
                          let id = plist["UDID"] as? String, UUID(uuidString: id) == uuid,
                          let runtime = plist["runtime"] as? String else { return false }
                    return runtime.hasPrefix("com.apple.CoreSimulator.SimRuntime.")
                }
            }

            func add(_ folder: URL) {
                guard result.paths.count < 16 else { result.complete = false; return }
                if seen.insert(folder.path).inserted { result.paths.append(folder) }
            }

            let bases = ["Library/Developer/Xcode/UserData/Previews/Simulator Devices", "Library/Developer/XCTestDevices"]
            for path in bases {
                let root = home.appendingPathComponent(path, isDirectory: true)
                var info = stat()
                if lstat(root.path, &info) != 0, errno == ENOENT { continue }
                guard let entries = existing(root) else { result.complete = false; continue }
                if entries.isEmpty { continue }
                if marked(root, entries: entries) { add(root); continue }
                guard entries.count <= 16 else { result.complete = false; continue }
                for entry in entries {
                    // Reconstruct paths so aliases introduced by Foundation are not mistaken for user-set symlinks.
                    let folder = root.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
                    guard let children = existing(folder), marked(folder, entries: children) else { result.complete = false; continue }
                    add(folder)
                }
            }
            for entry in (environment["GLADE_SIMULATOR_DEVICE_SETS"] ?? "").split(whereSeparator: \.isNewline) {
                guard entry.hasPrefix("/") else { result.complete = false; continue }
                let path = URL(fileURLWithPath: String(entry), isDirectory: true).standardizedFileURL
                if path.path == primary { continue }
                guard let entries = existing(path), marked(path, entries: entries) else { result.complete = false; continue }
                add(path)
            }
            return result
        }
    }

    private struct RuntimeImage: Decodable {
        let identifier: String?
        let runtimeIdentifier: String?
        let runtimeBundlePath: String?
        let build: String?
        let path: String?
        let sizeBytes: Int64?
        let version: String?
        let lastUsedAt: String?
        let deletable: Bool?
        let state: String?
        let supportedArchitectures: [String]?
    }

    static func scan() throws -> [DevelopmentCleanupItem] {
        try scan(target: nil)
    }

    private static func scan(target: UUID?) throws -> [DevelopmentCleanupItem] {
        let sets = DeviceSets.discover(home: FileManager.default.homeDirectoryForCurrentUser,
                                       environment: ProcessInfo.processInfo.environment)
        return try scan(sets: sets, target: target, request: command)
    }

    static func scan(now: Date = Date(), sets: DeviceSets = .init(), target: UUID? = nil, request: ([String], Bool) throws -> Data?) throws -> [DevelopmentCleanupItem] {
        let listing = try request(["list", "-j"], false)
        guard let listing else {
            return [notice(L("未能读取 CoreSimulator 的运行时和设备清单，保留全部运行时。"))]
        }
        let images = try request(["runtime", "list", "-j"], false)
        var additional: [String: [Device]] = [:]
        var scanned = 0
        var complete = sets.complete
        for set in sets.paths {
            guard let data = try request(["--set", set.path, "list", "devices", "-j"], false),
                  let declared = try? JSONDecoder().decode(Devices.self, from: data) else { complete = false; continue }
            additional.merge(declared.devices, uniquingKeysWith: +)
            scanned += 1
        }
        let items = inspect(listing: listing, images: images, now: now, additional: additional,
                            knownSetCount: scanned, complete: complete)
        guard items.contains(where: \.canPreview) else { return items }
        let help = try request(["help", "runtime"], true).map { String(decoding: $0, as: UTF8.self) }
        let dryRunSupported = help?.split(whereSeparator: \.isNewline).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("delete (") && line.contains("[--dry-run]")
        } == true
        return try items.map { item in
            guard item.canPreview, target == nil || item.appleRuntime?.uuid == target else { return item }
            var updated = item
            if dryRunSupported, let identity = item.appleRuntime,
               let output = try request(["runtime", "delete", identity.uuid.uuidString, "--dry-run"], false),
               identity.matchesDryRun(output) {
                updated.detail += " · " + L("系统预演仅匹配此映像")
            } else {
                updated.canPreview = false
                updated.recommendation = L("保留：系统未确认移除预演只匹配此映像。")
            }
            return updated
        }
    }

    static func inspect(listing data: Data, images imagesData: Data?, now: Date = Date()) -> [DevelopmentCleanupItem] {
        inspect(listing: data, images: imagesData, now: now, additional: [:], knownSetCount: 0, complete: true)
    }

    private static func inspect(listing data: Data, images imagesData: Data?, now: Date,
                                additional: [String: [Device]], knownSetCount: Int, complete: Bool) -> [DevelopmentCleanupItem] {
        let decoder = JSONDecoder()
        guard let listing = try? decoder.decode(Listing.self, from: data) else {
            return [notice(L("CoreSimulator 清单不完整或格式未知，保留全部运行时。"))]
        }
        let allImages = imagesData.flatMap { try? decoder.decode([String: RuntimeImage].self, from: $0) }
        let bundleCounts = Dictionary(grouping: listing.runtimes, by: \.bundlePath)
        let identifierCounts = Dictionary(grouping: listing.runtimes, by: \.identifier)
        let formatter = ISO8601DateFormatter()

        var items = listing.runtimes.map { runtime in
            let defaultDevices = listing.devices[runtime.identifier] ?? []
            let otherDevices = additional[runtime.identifier] ?? []
            let devices = defaultDevices + otherDevices
            let imageMatches = allImages?.filter { _, image in
                image.runtimeIdentifier == runtime.identifier && image.runtimeBundlePath == runtime.bundlePath
                    && image.build != nil && image.build == runtime.buildversion
            }
            let match = imageMatches?.count == 1 ? imageMatches?.first : nil
            let duplicateAsset = imageMatches.flatMap { matches -> RuntimeImage? in
                guard matches.count > 1 else { return nil }
                let ready = matches.values.filter { $0.state == "Ready" }
                guard ready.count == 1, let image = ready.first, let path = image.path,
                      matches.values.allSatisfy({ $0.path == path }) else { return nil }
                return image
            }
            // Duplicate registrations can share the original asset. Show its size once without making it actionable.
            let image = match?.value ?? duplicateAsset
            let preview: PreviewIdentity?
            if let match, let uuid = UUID(uuidString: match.key),
               match.value.identifier.flatMap(UUID.init(uuidString:)) == uuid,
               let build = runtime.buildversion, match.value.version == runtime.version {
                preview = PreviewIdentity(uuid: uuid, build: build, version: runtime.version,
                                          platform: runtime.platform, architectures: match.value.supportedArchitectures)
            } else { preview = nil }
            let usageDates = Array(runtime.lastUsage?.values ?? [:].values) + [image?.lastUsedAt].compactMap { $0 }
            let lastUse = usageDates.compactMap { formatter.date(from: $0) }
                .filter { $0.timeIntervalSince1970 > 0 }.max()
            let title = runtime.buildversion.map { "\(runtime.name) · \($0)" } ?? runtime.name
            let architectures = image?.supportedArchitectures?.sorted().joined(separator: "、")
            var lines = [
                L("版本 %@", String(describing: runtime.version)),
                architectures.flatMap { $0.isEmpty ? nil : L("架构 %@", String(describing: $0)) } ?? L("架构未核实"),
                L("默认设备集 · %@ 台设备引用", String(describing: defaultDevices.count)),
                lastUse.map { L("最近使用 %@", String(describing: $0.formatted(.dateTime.year().month().day()))) } ?? L("没有可核对的最近使用时间")
            ]
            if knownSetCount > 0 {
                lines.append(L("其他已知设备集 · %@ 个设备集 · %@ 条引用", String(knownSetCount), String(otherDevices.count)))
            }
            if !complete { lines.append(L("其他设备集核对不完整")) }
            let detail = lines.joined(separator: " · ")
            let decision: (String, Bool)
            if devices.contains(where: { $0.state != "Shutdown" }) {
                decision = (L("保留：有设备正在运行，或设备状态无法确认。"), false)
            } else if !complete {
                decision = (L("保留：无法完整核对已知的其他设备集。"), false)
            } else if (imageMatches?.count ?? 0) > 1 || bundleCounts[runtime.bundlePath]?.count != 1
                        || identifierCounts[runtime.identifier]?.count != 1 {
                decision = (L("保留：运行时身份有重叠，无法确认独立移除范围。"), false)
            } else if !runtime.isAvailable || preview == nil || image?.deletable != true || image?.state != "Ready" {
                decision = (L("保留：无法确认 Xcode 可单独管理此运行时。"), false)
            } else if let path = image?.path, path.hasPrefix("/"), (image?.sizeBytes ?? 0) > 0,
                      allImages?.values.filter({ $0.path == path }).count == 1 {
                decision = (devices.isEmpty ? L("无关联模拟器") :
                    L("关联 %@ 台模拟器 · 均已关机", devices.count.formatted()), true)
            } else {
                decision = (L("保留：运行时身份有重叠，无法确认独立移除范围。"), false)
            }
            let path = image?.path.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? runtime.bundlePath
            return DevelopmentCleanupItem(kind: .appleRuntime, title: title, detail: detail,
                                          path: path.hasPrefix("/") ? path : storagePath,
                                          bytes: image?.sizeBytes.flatMap { $0 >= 0 ? $0 : nil },
                                          recommendation: decision.0, canPreview: decision.1, appleRuntime: preview, simulatorCount: devices.count)
        }

        var displayed = Set(items.map(\.path))
        for image in allImages?.values.sorted(by: { ($0.path ?? "") < ($1.path ?? "") }) ?? [] {
            guard let path = image.path, path.hasPrefix("/"), displayed.insert(path).inserted else { continue }
            let release = [image.version, image.build].compactMap { $0 }.joined(separator: " · ")
            items.append(DevelopmentCleanupItem(kind: .appleRuntime, title: L("未匹配的模拟器映像"),
                                                detail: release, path: path,
                                                bytes: image.sizeBytes.flatMap { $0 >= 0 ? $0 : nil },
                                                recommendation: L("保留：系统报告了映像，无法核对对应运行时和依赖设备。"),
                                                canPreview: false))
        }
        if !items.isEmpty { return items }
        var empty = notice(L("CoreSimulator 未报告已安装的运行时。"))
        empty.emptyResult = true
        return [empty]
    }

    private static func confirmShutdown(_ target: PreviewIdentity, count: Int?) throws {
        let sets = DeviceSets.discover(home: FileManager.default.homeDirectoryForCurrentUser,
                                       environment: ProcessInfo.processInfo.environment)
        let changed = CleanupError(L("运行时或设备状态已变化，请重新扫描。"))
        guard sets.complete, let data = try command(["runtime", "list", "-j"], readHelp: false),
              let images = try? JSONDecoder().decode([String: RuntimeImage].self, from: data),
              let image = images.first(where: { UUID(uuidString: $0.key) == target.uuid })?.value,
              image.state == "Ready", image.build == target.build, image.deletable == true,
              let identifier = image.runtimeIdentifier else { throw changed }
        var devices: [Device] = []
        for prefix in sets.paths.map({ ["--set", $0.path] }) + [[]] {
            guard let data = try command(prefix + ["list", "devices", "-j"], readHelp: false),
                  let listing = try? JSONDecoder().decode(Devices.self, from: data) else { throw changed }
            devices += listing.devices[identifier] ?? []
        }
        guard devices.count == count, devices.allSatisfy({ $0.state == "Shutdown" }) else { throw changed }
    }

    // Never pass a name, a family, or a wildcard to simctl. Re-read the device
    // sets and dry-run the exact image immediately before each system operation.
    static func remove(_ selected: [DevelopmentCleanupItem],
                       stop: () -> Bool = { false },
                       refresh: (UUID) throws -> [DevelopmentCleanupItem] = { try scan(target: $0) },
                       confirm: (PreviewIdentity, Int?) throws -> Void = confirmShutdown,
                       busy: () throws -> Bool = CleanupStorage.personal.xcodeIsBusy,
                       request: ([String], Bool) throws -> Data? = command) throws -> Int {
        let ids = selected.compactMap { $0.appleRuntime?.uuid }
        guard !ids.isEmpty, Set(ids).count == selected.count, selected.allSatisfy(\.runtimeSelectable) else {
            throw CleanupError(L("运行时清单已变化，请重新扫描。"))
        }
        var removed = 0
        for item in selected {
            do {
                guard !stop() else { throw CleanupError.stopped }
                guard let target = item.appleRuntime else { throw CleanupError(L("运行时清单已变化，请重新扫描。")) }
                let current = try refresh(target.uuid).filter { $0.appleRuntime?.uuid == target.uuid }
                guard current.count == 1, let match = current.first, match.canPreview,
                      match.appleRuntime == target, match.path == item.path,
                      match.simulatorCount == item.simulatorCount, match.bytes == item.bytes else {
                    throw CleanupError(L("运行时或设备状态已变化，请重新扫描。"))
                }
                try confirm(target, item.simulatorCount)
                guard try !busy() else { throw CleanupError(L("请先退出 Xcode 并结束命令行构建，再操作这一批。")) }
                let key = target.uuid.uuidString
                // A stop can arrive during the preview or occupancy checks. Once
                // submitted, finish verifying this command before honoring a stop.
                guard !stop() else { throw CleanupError.stopped }
                guard try request(["runtime", "delete", key], false) != nil,
                      let data = try request(["runtime", "list", "-j"], false),
                      let images = try? JSONDecoder().decode([String: RuntimeImage].self, from: data),
                      images.allSatisfy({ UUID(uuidString: $0.key) != target.uuid &&
                          $0.value.identifier.flatMap(UUID.init(uuidString:)) != target.uuid && $0.value.path != item.path }) else {
                    throw CleanupError(L("未能确认移除结果，请重新扫描。"))
                }
                removed += 1
            } catch {
                if removed == 0 { throw error }
                throw CleanupError(L("已移除 %@ 个运行时。", removed.formatted()) + " " + error.localizedDescription)
            }
        }
        return removed
    }

    private static func notice(_ explanation: String) -> DevelopmentCleanupItem {
        DevelopmentCleanupItem(kind: .appleRuntime, title: L("Xcode 模拟器运行时"), detail: "",
                               path: storagePath, bytes: nil, recommendation: explanation, canPreview: false)
    }

    private static func command(_ arguments: [String], readHelp: Bool) throws -> Data? {
        try Task.checkCancellation()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Glade-Simulator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("listing.json")
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { return nil }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        let completed = DispatchSemaphore(value: 0)
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        command.arguments = ["simctl"] + arguments
        command.standardOutput = output
        command.standardError = readHelp ? output : FileHandle.nullDevice
        command.terminationHandler = { _ in completed.signal() }
        do { try command.run() } catch { return nil }
        let deadline = DispatchTime.now() + (arguments.starts(with: ["runtime", "delete"]) ? 60 : 15)
        while completed.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if Task.isCancelled || DispatchTime.now() >= deadline {
                if command.isRunning { _ = kill(command.processIdentifier, SIGKILL) }
                try Task.checkCancellation()
                return nil
            }
        }
        try Task.checkCancellation()
        guard command.terminationStatus == 0 else { return nil }
        if arguments.count == 3 && arguments.starts(with: ["runtime", "delete"]) { return Data() }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        guard let data = try input.read(upToCount: 2_000_001), data.count <= 2_000_000 else { return nil }
        return data
    }
}
