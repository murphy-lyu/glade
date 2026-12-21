import Darwin
import Foundation

enum AndroidImageRemoval {
    struct Receipt: Codable, Identifiable, Sendable {
        let id: UUID
        let item: DevelopmentCleanupItem
        let sdk: URL
        let archive: AndroidImageCatalog.Archive
        let backupIdentity: AndroidImagePackage.DirectoryIdentity

        var restored: Bool {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("restored").path)
                || AndroidImagePackage.DirectoryIdentity(URL(fileURLWithPath: item.path)) == backupIdentity
        }
        var canRestore: Bool {
            !restored && AndroidImagePackage.DirectoryIdentity(folder.appendingPathComponent("image")) == backupIdentity
                && !FileManager.default.fileExists(atPath: item.path)
        }
        private var folder: URL { AndroidImageRemoval.receiptRoot(sdk).appendingPathComponent(id.uuidString, isDirectory: true) }
    }

    static func tools(for item: DevelopmentCleanupItem) -> (sdk: URL, command: URL)? {
        guard let sdk = sdkRoot(for: item) else { return nil }
        let command = sdk.appendingPathComponent("cmdline-tools/latest/bin/sdkmanager")
        var info = stat()
        guard command.path == command.resolvingSymlinksInPath().path,
              lstat(command.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid() || info.st_uid == 0, info.st_mode & 0o022 == 0,
              FileManager.default.isExecutableFile(atPath: command.path) else { return nil }
        return (sdk, command)
    }

    private static func sdkRoot(for item: DevelopmentCleanupItem) -> URL? {
        guard item.kind == .androidImage, let package = item.androidPackage else { return nil }
        let parts = package.id.split(separator: ";").map(String.init)
        guard parts.count == 4, parts[0] == "system-images", parts[1].hasPrefix("android-"),
              parts.allSatisfy({ $0.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._-]*$"#, options: .regularExpression) != nil }) else { return nil }
        let image = URL(fileURLWithPath: item.path, isDirectory: true).standardizedFileURL
        guard image.pathComponents.suffix(4).elementsEqual(parts) else { return nil }
        return parts.reduce(image) { path, _ in path.deletingLastPathComponent() }.resolvingSymlinksInPath()
    }

    private static func receiptRoot(_ sdk: URL) -> URL { sdk.appendingPathComponent(".glade-image-recovery", isDirectory: true) }

    static func remove(_ item: DevelopmentCleanupItem, recovery: AndroidImageCatalog.RecoveryArchive,
                       home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Receipt {
        let files = FileManager.default
        guard let tools = tools(for: item), item.canPreview, let package = item.androidPackage,
              package == recovery.package, item.androidRecoverySource == recovery.archive,
              try AndroidSystemImages.revalidatePreviews([item], home: home, environment: environment).first?.canPreview == true else {
            throw CleanupError(L("Android 镜像、工具或设备引用已变更。"))
        }
        try checkAndroidIdle()
        let image = URL(fileURLWithPath: item.path, isDirectory: true).resolvingSymlinksInPath()
        let journal = receiptRoot(tools.sdk)
        if !files.fileExists(atPath: journal.path) {
            try files.createDirectory(at: journal, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard privateDirectory(journal) else { throw CleanupError(L("无法核实 Android 恢复目录。")) }
        let lock = try lockJournal(journal)
        defer { close(lock) }
        try verifyFreeSpace(for: item, archive: recovery.archive, at: journal)
        let id = UUID()
        let folder = journal.appendingPathComponent(id.uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var committed = false
        defer { if !committed { try? files.removeItem(at: folder) } }
        let backup = folder.appendingPathComponent("image", isDirectory: true)
        try files.copyItem(at: image, to: backup)
        let archive = folder.appendingPathComponent("official.zip")
        try files.copyItem(at: recovery.file, to: archive)
        guard let backupID = AndroidImagePackage.DirectoryIdentity(backup) else { throw CocoaError(.fileReadUnknown) }
        let record = Receipt(id: id, item: item, sdk: tools.sdk, archive: recovery.archive, backupIdentity: backupID)
        guard try verifyBackup(record, folder: folder),
              try AndroidImageContents.verifyInstalledImage(item, against: recovery),
              try AndroidSystemImages.revalidatePreviews([item], home: home, environment: environment).first?.canPreview == true else {
            throw CleanupError(L("Android 镜像、工具或设备引用已变更。"))
        }
        try checkAndroidIdle()
        try JSONEncoder().encode(record).write(to: folder.appendingPathComponent("receipt.json"), options: .atomic)
        let toolHome = folder.appendingPathComponent("tool-home", isDirectory: true)
        try files.createDirectory(at: toolHome, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        committed = true
        try run(tools.command, ["--sdk_root=\(tools.sdk.path)", "--uninstall", package.id],
                environment: sdkEnvironment(tools.sdk, toolHome: toolHome))
        guard !files.fileExists(atPath: image.path) else { throw CleanupError(L("SDK Manager 未完成卸载；恢复副本已保留。")) }
        return record
    }

    static func receipts(in roots: Set<URL>) -> [Receipt] {
        roots.flatMap { sdk -> [Receipt] in
            let dir = receiptRoot(sdk)
            guard privateDirectory(dir), let folders = try? FileManager.default.contentsOfDirectory(at: dir,
                includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return [] }
            return folders.compactMap { entry in
                let folder = dir.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
                guard UUID(uuidString: folder.lastPathComponent) != nil, privateDirectory(folder),
                      let record = readReceipt(folder), record.id.uuidString == folder.lastPathComponent,
                      record.sdk.path == sdk.path, sdkRoot(for: record.item)?.path == sdk.path,
                      (record.restored || AndroidImagePackage.DirectoryIdentity(folder.appendingPathComponent("image")) == record.backupIdentity) else { return nil }
                return record
            }
        }
    }

    static func restore(_ record: Receipt, checkIdle: (() throws -> Void)? = nil) throws {
        let checkIdle = checkIdle ?? checkAndroidIdle
        try checkIdle()
        let root = receiptRoot(record.sdk)
        let folder = root.appendingPathComponent(record.id.uuidString, isDirectory: true)
        guard sdkRoot(for: record.item)?.path == record.sdk.path, privateDirectory(root), privateDirectory(folder) else {
            throw CleanupError(L("无法核实 Android 恢复副本。"))
        }
        let lock = try lockJournal(root)
        defer { close(lock) }
        guard
              let stored = readReceipt(folder), stored.id == record.id, stored.item.path == record.item.path,
              stored.sdk == record.sdk, sdkRoot(for: stored.item)?.path == record.sdk.path,
              try verifyBackup(stored, folder: folder) else {
            throw CleanupError(L("无法核实 Android 恢复副本。"))
        }
        guard let package = stored.item.androidPackage else { throw CocoaError(.fileReadUnknown) }
        try checkIdle()
        let parts = package.id.components(separatedBy: ";")
        guard let leaf = parts.last,
              restoreBackup(from: folder, to: stored.sdk, parents: parts.dropLast(), name: leaf,
                            identity: stored.backupIdentity) else {
            throw CleanupError(L("无法原位恢复 Android 镜像；已有文件不会被覆盖。"))
        }
        try Data().write(to: folder.appendingPathComponent("restored"), options: .atomic)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("official.zip"))
    }

    private static func restoreBackup(from folder: URL, to sdk: URL, parents: ArraySlice<String>,
                                      name: String, identity: AndroidImagePackage.DirectoryIdentity) -> Bool {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let source = open(folder.path, flags)
        guard source >= 0 else { return false }
        defer { close(source) }
        var target = open(sdk.path, flags)
        guard target >= 0 else { return false }
        defer { close(target) }
        var info = stat()
        guard fstat(target, &info) == 0, info.st_dev == identity.device else { return false }

        var parent = sdk
        for part in parents {
            var child = openat(target, part, flags)
            if child < 0, errno == ENOENT {
                guard mkdirat(target, part, 0o755) == 0 || errno == EEXIST else { return false }
                child = openat(target, part, flags)
            }
            guard child >= 0 else { return false }
            close(target)
            target = child
            parent.appendPathComponent(part, isDirectory: true)
            guard fstat(target, &info) == 0, info.st_dev == identity.device else { return false }
        }
        let parentIdentity = AndroidImagePackage.DirectoryIdentity(parent)
        var backup = stat()
        return parent.path == parent.resolvingSymlinksInPath().path && parentIdentity?.device == info.st_dev
            && parentIdentity?.inode == info.st_ino && fstatat(source, "image", &backup, AT_SYMLINK_NOFOLLOW) == 0
            && backup.st_mode & S_IFMT == S_IFDIR && backup.st_dev == identity.device && backup.st_ino == identity.inode
            && renameatx_np(source, "image", target, name, UInt32(RENAME_EXCL)) == 0
    }

    private static func verifyBackup(_ record: Receipt, folder: URL) throws -> Bool {
        guard let package = record.item.androidPackage else { return false }
        let path = folder.appendingPathComponent("image", isDirectory: true)
        var backup = record.item
        backup.androidDirectory = record.backupIdentity
        return try AndroidImageContents.verifyInstalledImage(backup, at: path,
            against: .init(package: package, archive: record.archive, file: folder.appendingPathComponent("official.zip")))
    }

    private static func readReceipt(_ folder: URL) -> Receipt? {
        let file = folder.appendingPathComponent("receipt.json")
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65_536,
              let bytes = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Receipt.self, from: bytes)
    }

    private static func privateDirectory(_ url: URL) -> Bool {
        var info = stat()
        return url.path == url.resolvingSymlinksInPath().path && lstat(url.path, &info) == 0
            && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
    }

    private static func lockJournal(_ root: URL) throws -> Int32 {
        let path = root.appendingPathComponent("transaction.lock").path
        let fd = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CleanupError(L("无法核实 Android 恢复目录。")) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            close(fd)
            throw CleanupError(L("无法核实 Android 恢复目录。"))
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw CleanupError(L("此 Android SDK 正在清理或恢复，请稍后重试。"))
        }
        return fd
    }

    private static func verifyFreeSpace(for item: DevelopmentCleanupItem, archive: AndroidImageCatalog.Archive, at url: URL) throws {
        let free = try url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        let (required, overflow) = (item.bytes ?? Int64.max).addingReportingOverflow(archive.size)
        guard !overflow, Int64(free) >= required else { throw CocoaError(.fileWriteOutOfSpace) }
    }

    private static func sdkEnvironment(_ root: URL, toolHome: URL) -> [String: String] {
        var values = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "ANDROID_HOME": root.path,
                      "ANDROID_SDK_ROOT": root.path, "ANDROID_USER_HOME": toolHome.path,
                      "JAVA_TOOL_OPTIONS": "-Duser.home=\(toolHome.path)"]
        let java = "/Applications/Android Studio.app/Contents/jbr/Contents/Home"
        if FileManager.default.isExecutableFile(atPath: java + "/bin/java") { values["JAVA_HOME"] = java }
        return values
    }

    private static func checkAndroidIdle() throws {
        let job = Process()
        let pipe = Pipe()
        job.executableURL = URL(fileURLWithPath: "/bin/ps")
        job.arguments = ["-x", "-o", "comm=", "-o", "args="]
        job.standardOutput = pipe
        try job.run()
        let running = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        job.waitUntilExit()
        guard job.terminationStatus == 0, !running.isEmpty else { throw CocoaError(.fileReadUnknown) }
        let busy = running.split(whereSeparator: \.isNewline).contains { line in
            let entry = line.trimmingCharacters(in: .whitespaces).lowercased()
            let name = (entry.split(separator: " ", maxSplits: 1).first.map(String.init) as NSString?)?.lastPathComponent ?? ""
            return ["studio", "emulator", "sdkmanager", "avdmanager"].contains(name) || name.hasPrefix("qemu-system-")
                || entry.contains("android studio.app/contents/macos/studio")
                || entry.contains("com.android.sdklib.tool.sdkmanager.sdkmanagercli")
                || entry.contains("com.android.sdklib.tool.avdmanager.avdmanagercli")
        }
        guard !busy else { throw CleanupError(L("请先退出 Android Studio、模拟器和 SDK 工具。")) }
    }

    static func run(_ executable: URL, _ arguments: [String], environment: [String: String],
                    timeout: DispatchTimeInterval = .seconds(120)) throws {
        let process = Process()
        let completed = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in completed.signal() }
        try process.run()
        if completed.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if completed.wait(timeout: .now() + .seconds(2)) == .timedOut {
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                // Keep the SDK transaction locked until the tool actually exits.
                completed.wait()
            }
            throw CleanupError(L("SDK Manager 卸载超时；恢复副本已保留，请在清理记录核对镜像状态。"))
        }
        guard process.terminationStatus == 0 else { throw CleanupError(L("SDK Manager 未完成卸载；恢复副本已保留。")) }
    }
}
