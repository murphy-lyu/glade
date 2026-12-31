import CryptoKit
import Darwin
import Foundation

enum AndroidImageRemoval {
    struct Receipt: Codable, Identifiable, Sendable {
        let id: UUID
        let item: DevelopmentCleanupItem
        let sdk: URL
        let archive: AndroidImageCatalog.Archive
        let backupIdentity: AndroidImagePackage.DirectoryIdentity?
        // The atomic receipt starts in preparation, before either large copy.
        var sourceStamp: Data? = nil
        var contentStamp: Data? = nil
        var archiveStamp: CleanupIdentity? = nil
        // Legacy receipts predate both stamps and still require content verification.
        func ownsArchive(_ identity: CleanupIdentity) -> Bool {
            archiveStamp?.sameObject(as: identity) ?? (sourceStamp == nil)
        }
        var recoveryOwnerValid: Bool {
            guard let metadataDigest else { return true } // Legacy backups have no owner sidecar.
            guard let package = item.androidPackage, metadataDigest.count == 32 else { return false }
            return AndroidImageRemoval.readOwner(folder) == package
        }
        var preparing: Bool { backupIdentity == nil && sourceStamp != nil }
        var atTarget: Bool {
            guard let backupIdentity else { return false }
            return AndroidImagePackage.DirectoryIdentity(URL(fileURLWithPath: item.path)) == backupIdentity
        }
        var markerConflict: Bool {
            AndroidImageRemoval.markerConflict(in: folder) || AndroidImageRemoval.markerConflict(in: folder, alternate: true)
        }
        var markersBlocked: Bool {
            AndroidImageRemoval.markerConflict(in: folder) && AndroidImageRemoval.markerConflict(in: folder, alternate: true)
        }
        var finalizationHint: String { HistoryEntry(self).finalizationHint }
        static func hint(blocked: Bool) -> String {
            blocked
                ? L("两个恢复标记都被占用。请在访达中核对并重命名冲突的 restored 文件，再刷新记录。")
                : L("镜像已恢复，请在清理记录中重试收尾。")
        }
        var canAbandon: Bool {
            !retired && !markerConflict && (archiveOnly || (!restored && AndroidImagePackage.DirectoryIdentity(URL(fileURLWithPath: item.path)) != nil))
        }
        // Legacy receipts have only the package ID (including ABI) and revision.
        var metadataDigest: Data? = nil

        // A failed marker write followed by a reinstall can erase both
        // sources of restore evidence. Keep the orphan visible, never infer success.
        var archiveOnly: Bool {
            guard !preparing else { return false }
            var info = stat()
            guard lstat(folder.appendingPathComponent("image").path, &info) != 0, errno == ENOENT else { return false }
            return AndroidImageRemoval.archiveIdentity(folder.appendingPathComponent("official.zip")) != nil
        }
        var retired: Bool {
            var info = stat()
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent("retired").path)
                && lstat(folder.appendingPathComponent("image").path, &info) != 0 && errno == ENOENT
                && lstat(folder.appendingPathComponent("official.zip").path, &info) != 0 && errno == ENOENT
        }
        var restored: Bool {
            // The exclusive rename must have consumed the source. A stale
            // marker must never hide an image still held by the journal.
            guard backupIdentity != nil else { return false }
            var info = stat()
            guard lstat(folder.appendingPathComponent("image").path, &info) != 0, errno == ENOENT else { return false }
            return atTarget || (AndroidImageRemoval.restoreMarker(in: folder) != nil
                && lstat(folder.appendingPathComponent("official.zip").path, &info) != 0 && errno == ENOENT)
        }
        var pendingFinalization: Bool {
            guard restored else { return false }
            var info = stat()
            return lstat(folder.appendingPathComponent("official.zip").path, &info) == 0 || errno != ENOENT
                || AndroidImageRemoval.restoreMarker(in: folder) == nil
        }
        var estimatedBackupBytes: Int64? {
            if retired || preparing { return nil }
            if restored || archiveOnly {
                var info = stat()
                guard lstat(folder.appendingPathComponent("official.zip").path, &info) == 0,
                      info.st_mode & S_IFMT == S_IFREG else { return nil }
                return info.st_size
            }
            guard let bytes = item.bytes, bytes >= 0, archive.size >= 0 else { return nil }
            let (total, overflow) = bytes.addingReportingOverflow(archive.size)
            return overflow ? nil : total
        }
        enum Eligibility: Sendable {
            case ready, occupied, invalidArchive, unreadableArchive, invalidMetadata, invalidPath
        }
        var canRestore: Bool { eligibility == .ready }
        var eligibility: Eligibility {
            let path = restorePathEligibility
            guard path == .ready else { return path }
            let review = AndroidImageRemoval.reviewArchive(self, indexed: false)
            if review == .unreadable { return .unreadableArchive }
            guard review == .valid else { return .invalidArchive }
            return AndroidImageRemoval.verifiedMetadata(self, folder: folder) == nil ? .invalidMetadata : .ready
        }
        fileprivate var restorePathEligibility: Eligibility {
            guard let backupIdentity, let package = item.androidPackage,
                  AndroidImagePackage.DirectoryIdentity(folder.appendingPathComponent("image")) == backupIdentity
            else { return .invalidMetadata }
            var parent = sdk
            for part in package.id.split(separator: ";").dropLast() {
                parent.appendPathComponent(String(part), isDirectory: true)
                var info = stat()
                if lstat(parent.path, &info) != 0 {
                    guard errno == ENOENT else { return .invalidPath }
                    break // Missing parents are created during restore.
                }
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == backupIdentity.device else { return .invalidPath }
            }
            var info = stat()
            if lstat(item.path, &info) == 0 { return info.st_mode & S_IFMT == S_IFDIR ? .occupied : .invalidPath }
            guard errno == ENOENT else { return .invalidPath }
            return .ready
        }
        var folder: URL { AndroidImageRemoval.receiptRoot(sdk).appendingPathComponent(id.uuidString, isDirectory: true) }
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

    // Kept outside the batch so an inaccessible batch cannot hide its owner.
    // This hint may only exclude unrelated batches, never authorize removal.
    private struct Ownership: Codable {
        let package: AndroidImagePackage
        let directory: AndroidImagePackage.DirectoryIdentity
    }

    private static func indexURL(_ folder: URL) -> URL {
        folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".owner")
    }

    private static func knownOwner(_ folder: URL) -> AndroidImagePackage? {
        let index = indexURL(folder)
        var info = stat()
        guard let directory = AndroidImagePackage.DirectoryIdentity(folder) else { return nil }
        if lstat(index.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & 0o022 == 0, info.st_size <= 8192,
                  let bytes = try? Data(contentsOf: index),
                  let entry = try? JSONDecoder().decode(Ownership.self, from: bytes),
                  entry.directory == directory else { return nil }
            return entry.package
        }
        // Pre-index receipts: accept only an owner-controlled, non-writable-by-others
        // directory and a consistent receipt. Never follow a link into another SDK.
        guard errno == ENOENT, lstat(folder.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, folder.resolvingSymlinksInPath().path == folder.path,
              let record = readReceipt(folder), record.id.uuidString == folder.lastPathComponent,
              receiptRoot(record.sdk).path == folder.deletingLastPathComponent().path,
              sdkRoot(for: record.item)?.path == record.sdk.path, let package = record.item.androidPackage,
              record.metadataDigest == nil || readOwner(folder) == package else { return nil }
        return package
    }

    private static func stamp(_ files: [String:CleanupIdentity]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(files)))
    }

    static func remove(_ item: DevelopmentCleanupItem, recovery: AndroidImageCatalog.RecoveryArchive,
                       home: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
                       stop: () -> Bool = { false },
                       copy: (URL, URL) throws -> Void = FileManager.default.copyItem(at:to:),
                       repairWriter: ((URL, FileHandle) throws -> Void)? = nil,
                       checkIdle: (() throws -> Void)? = nil) throws -> Receipt {
        let checkIdle = checkIdle ?? checkAndroidIdle
        let files = FileManager.default
        guard let tools = tools(for: item), item.canPreview, let package = item.androidPackage,
              package == recovery.package, item.androidRecoverySource == recovery.archive,
              try AndroidSystemImages.revalidatePreviews([item], home: home, environment: environment).first?.canPreview == true else {
            throw CleanupError(L("Android 镜像、工具或设备引用已变更。"))
        }
        try checkIdle()
        let image = URL(fileURLWithPath: item.path, isDirectory: true).resolvingSymlinksInPath()
        let journal = receiptRoot(tools.sdk)
        if !files.fileExists(atPath: journal.path) {
            try files.createDirectory(at: journal, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard privateDirectory(journal) else { throw CleanupError(L("无法核实 Android 恢复目录。")) }
        let lock = try lockJournal(journal)
        defer { close(lock) }
        // Serialize lookup and preparation with uninstall/restore. A failed
        // SDK Manager run may already have a complete recovery set.
        guard let metadata = AndroidSystemImages.packageMetadata(at: image, expectedID: package.id),
              metadata.revision == package.revision else { throw CleanupError(L("无法核实 Android 恢复副本。")) }
        var fingerprint: Data?
        guard let installedFiles = AndroidImageContents.snapshot(in: image),
              try AndroidImageContents.verifyInstalledImage(item, against: recovery, capture: { fingerprint = $0 }),
              let fingerprint,
              AndroidImageContents.snapshot(in: image) == installedFiles else {
            throw CleanupError(L("Android 镜像、工具或设备引用已变更。"))
        }
        guard !stop() else { throw CleanupError.stopped }
        let existing = try reusableReceipt(for: item, sdk: tools.sdk, archive: recovery.archive)
        let id = existing?.id ?? UUID()
        let folder = journal.appendingPathComponent(id.uuidString, isDirectory: true)
        var created = false
        var journaled = false
        defer {
            if created && !journaled {
                try? files.removeItem(at: folder)
                try? files.removeItem(at: indexURL(folder))
            }
        }
        let record: Receipt
        if let existing {
            record = try repairMissingArchive(existing, using: recovery, writer: repairWriter)
        } else {
            try verifyFreeSpace(for: item, archive: recovery.archive, at: journal)
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            created = true
            guard let directory = AndroidImagePackage.DirectoryIdentity(folder) else { throw CocoaError(.fileReadUnknown) }
            try JSONEncoder().encode(Ownership(package: package, directory: directory))
                .write(to: indexURL(folder), options: .atomic)
            let backup = folder.appendingPathComponent("image", isDirectory: true)
            let sourceStamp = try stamp(installedFiles)
            let preparation = Receipt(id: id, item: item, sdk: tools.sdk, archive: recovery.archive,
                                      backupIdentity: nil, sourceStamp: sourceStamp, contentStamp: fingerprint, metadataDigest: metadata.digest)
            try JSONEncoder().encode(preparation).write(to: folder.appendingPathComponent("receipt.json"), options: .atomic)
            journaled = true
            // Independent ownership hint survives interrupted copies and torn receipts.
            try JSONEncoder().encode(package).write(to: folder.appendingPathComponent("owner.json"), options: .atomic)
            try copy(image, backup)
            let zip = folder.appendingPathComponent("official.zip")
            try copy(recovery.file, zip)
            guard let zipStamp = archiveIdentity(zip) else { throw CocoaError(.fileReadUnknown) }
            guard let backupID = AndroidImagePackage.DirectoryIdentity(backup) else { throw CocoaError(.fileReadUnknown) }
            record = Receipt(id: id, item: item, sdk: tools.sdk, archive: recovery.archive, backupIdentity: backupID,
                             sourceStamp: sourceStamp, archiveStamp: zipStamp, metadataDigest: metadata.digest)
        }
        let toolHome = folder.appendingPathComponent("tool-home", isDirectory: true)
        if !files.fileExists(atPath: toolHome.path) {
            try files.createDirectory(at: toolHome, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard privateDirectory(toolHome) else { throw CleanupError(L("无法核实 Android 恢复目录。")) }
        let backup = folder.appendingPathComponent("image", isDirectory: true)
        let zip = folder.appendingPathComponent("official.zip")
        guard let savedFiles = AndroidImageContents.snapshot(in: backup),
              let archive = archiveIdentity(zip),
              try verifyBackup(record, folder: folder),
              AndroidSystemImages.packageMetadata(at: image, expectedID: package.id)?.digest == metadata.digest else {
            throw CleanupError(L("Android 镜像、工具或设备引用已变更。"))
        }
        try checkIdle()
        if created {
            try JSONEncoder().encode(record).write(to: folder.appendingPathComponent("receipt.json"), options: .atomic)
        }
        try Task.checkCancellation()
        guard try AndroidSystemImages.revalidatePreviews([item], home: home, environment: environment).first?.canPreview == true,
              Self.tools(for: item)?.command == tools.command,
              privateDirectory(journal), privateDirectory(folder),
              let persisted = readReceipt(folder), persisted.id == record.id, persisted.item.path == item.path,
              persisted.sdk == tools.sdk, persisted.item.androidPackage == package,
              persisted.archive == record.archive, persisted.metadataDigest == record.metadataDigest,
              persisted.contentStamp == record.contentStamp, persisted.sourceStamp == record.sourceStamp, persisted.archiveStamp == record.archiveStamp,
              persisted.backupIdentity == record.backupIdentity, verifiedMetadata(persisted, folder: folder) == metadata.digest,
              archiveIdentity(zip) == archive, AndroidImagePackage.DirectoryIdentity(backup) == record.backupIdentity,
              AndroidImageContents.snapshot(in: backup) == savedFiles,
              image.path == URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path,
              AndroidImagePackage.DirectoryIdentity(image) == item.androidDirectory,
              AndroidImageContents.snapshot(in: image) == installedFiles else {
            throw CleanupError(L("Android 镜像、工具或设备引用已变更。"))
        }
        // Keep the journaled recovery copy if stopped after backup verification.
        guard !stop() else { throw CleanupError.stopped }
        try run(tools.command, ["--sdk_root=\(tools.sdk.path)", "--uninstall", package.id],
                environment: sdkEnvironment(tools.sdk, toolHome: toolHome))
        guard AndroidSystemImages.missing(image) else { throw CleanupError(L("SDK Manager 未完成卸载；恢复副本已保留。")) }
        return record
    }

    static func savedArchive(for item: DevelopmentCleanupItem) throws -> AndroidImageCatalog.RecoveryArchive? {
        guard let sdk = sdkRoot(for: item), let archive = item.androidRecoverySource,
              let package = item.androidPackage else { return nil }
        let root = receiptRoot(sdk)
        var info = stat()
        if lstat(root.path, &info) != 0 && errno == ENOENT { return nil }
        guard privateDirectory(root) else { throw CleanupError(L("无法核实 Android 恢复目录。")) }
        guard let record = try reusableReceipt(for: item, sdk: sdk, archive: archive) else { return nil }
        let file = root.appendingPathComponent(record.id.uuidString).appendingPathComponent("official.zip")
        switch reviewArchive(record, indexed: knownOwner(record.folder) == package && archiveIdentity(indexURL(record.folder)) != nil) {
        case .absent: return nil
        case .valid: break
        case .damagedOriginal: throw CleanupError(L("备份准备曾中断，请在清理记录中撤销后重试。"))
        case .unreadable: throw CleanupError(L("无法读取恢复归档，请检查访问权限后刷新记录。"))
        case .unverified: throw CleanupError(L("恢复归档缺失或已变化，请核对 official.zip。"))
        }
        // The caller verifies the archive against the catalog and installed image before selection.
        return .init(package: package, archive: archive, file: file)
    }

    // Called under the journal lock after verifying the installed image. A fresh
    // download can repair a missing ZIP, never replace an existing directory entry.
    private static func repairMissingArchive(_ record: Receipt, using recovery: AndroidImageCatalog.RecoveryArchive,
                                             writer: ((URL, FileHandle) throws -> Void)?) throws -> Receipt {
        let folder = record.folder
        let zip = folder.appendingPathComponent("official.zip")
        let failure = CleanupError(L("无法核实 Android 恢复副本。"))
        var info = stat()
        if lstat(zip.path, &info) == 0 {
            guard let identity = archiveIdentity(zip), record.ownsArchive(identity) else { throw failure }
            return record
        }
        let receipt = folder.appendingPathComponent("receipt.json")
        guard errno == ENOENT, !record.markerConflict,
              knownOwner(folder) == recovery.package, let saved = archiveIdentity(receipt),
              let directory = AndroidImagePackage.DirectoryIdentity(folder),
              record.id.uuidString == folder.lastPathComponent,
              try AndroidImageContents.verifyInstalledImage(restoredItem(record),
                  at: folder.appendingPathComponent("image"), against: recovery) else { throw failure }
        try Task.checkCancellation()
        // Keep interrupted copies out of the strict recovery-batch inventory.
        let scratch = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                  appropriateFor: folder, create: true)
        defer { _ = rmdir(scratch.path) }
        let staged = scratch.appendingPathComponent(UUID().uuidString)
        // Prefer a same-volume clone. For a streaming copy establish ownership
        // before the first write, so even ENOSPC is recoverable without unlinking
        // a replacement. Hold the descriptor until publication or rollback.
        let cloned = writer == nil && clonefile(recovery.file.path, staged.path, UInt32(CLONE_NOFOLLOW)) == 0
        let flags = cloned ? O_RDONLY : (O_WRONLY | O_CREAT | O_EXCL)
        let fd = open(staged.path, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        var owned = stat()
        guard fstat(fd, &owned) == 0, owned.st_mode & S_IFMT == S_IFREG else { throw failure }
        let created = CleanupIdentity(owned)
        defer {
            if let current = archiveIdentity(staged), created.sameObject(as: current) {
                _ = unlink(staged.path)
            }
        }
        if let writer {
            try writer(staged, output)
        } else if !cloned {
            let source = open(recovery.file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard source >= 0 else { throw failure }
            let input = FileHandle(fileDescriptor: source, closeOnDealloc: true)
            defer { try? input.close() }
            var sourceInfo = stat()
            guard fstat(source, &sourceInfo) == 0, sourceInfo.st_mode & S_IFMT == S_IFREG,
                  sourceInfo.st_size == record.archive.size else { throw failure }
            var remaining = record.archive.size
            while remaining > 0 {
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: Int(min(remaining, 1_048_576))), !data.isEmpty else { throw failure }
                try output.write(contentsOf: data)
                remaining -= Int64(data.count)
            }
        }
        guard let stamp = archiveIdentity(staged), created.sameObject(as: stamp) else { throw failure }
        guard try record.archive.verify(file: staged), archiveIdentity(staged) == stamp,
              privateDirectory(folder), AndroidImagePackage.DirectoryIdentity(folder) == directory,
              archiveIdentity(receipt) == saved, knownOwner(folder) == recovery.package,
              lstat(zip.path, &info) != 0, errno == ENOENT else { throw failure }
        try Task.checkCancellation()
        // Commit the new inode first. An interruption before publication leaves
        // a missing ZIP that can still be retried, never an unowned official.zip.
        var updated = record
        updated.archiveStamp = stamp
        try JSONEncoder().encode(updated).write(to: receipt, options: .atomic)
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, zip.path, UInt32(RENAME_EXCL)) == 0,
              let published = archiveIdentity(zip), stamp.matchesMovedFile(published) else { throw failure }
        return updated
    }

    private static func reusableReceipt(for item: DevelopmentCleanupItem, sdk: URL,
                                        archive: AndroidImageCatalog.Archive) throws -> Receipt? {
        let root = receiptRoot(sdk)
        guard let package = item.androidPackage else { return nil }
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var candidate: Receipt?
        for entry in entries {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: entry.lastPathComponent) else { continue }
            // Rebuild the URL from the verified root to preserve /var spelling.
            let folder = root.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
            // Unknown ownership is not proof that this package has no backup.
            if !privateDirectory(folder) {
                if let owner = knownOwner(folder), owner != package { continue }
                throw CleanupError(L("无法核实 Android 恢复目录。"))
            }
            let backup = folder.appendingPathComponent("image", isDirectory: true)
            let owner = readOwner(folder)
            let record = readReceipt(folder)
            // An indexed batch with missing metadata must still block
            // a second copy when any payload may have survived.
            let indexedOwner = record == nil ? knownOwner(folder) : nil
            if record == nil, metadataOnly(folder, owner: owner, indexedOwner: indexedOwner) { continue }
            // Never use a damaged record. A separate owner hint or legacy XML
            // can still tie it to this image and prevent a second backup.
            let related = owner == package || indexedOwner == package || record?.item.androidPackage == package
            if !related {
                if let record, record.id == id, record.sdk.path == sdk.path,
                   sdkRoot(for: record.item)?.path == sdk.path, record.item.androidPackage != nil { continue }
                guard AndroidSystemImages.packageMetadata(at: backup, expectedID: package.id)?.revision == package.revision else {
                    continue
                }
            }
            guard let record, record.id == id, record.id.uuidString == entry.lastPathComponent, record.sdk.path == sdk.path,
                  sdkRoot(for: record.item)?.path == sdk.path, record.item.path == item.path,
                  record.item.androidPackage == package, owner == nil || owner == package else {
                throw CleanupError(L("无法核实 Android 恢复目录。"))
            }
            if record.preparing {
                throw CleanupError(L("备份准备曾中断，请在清理记录中撤销后重试。"))
            }
            if record.retired { continue }
            if record.archiveOnly && !record.restored {
                throw CleanupError(L("请在清理记录中核对旧镜像归档。"))
            }
            if record.pendingFinalization {
                throw CleanupError(record.finalizationHint)
            }
            if record.restored { continue }
            guard candidate == nil, record.archive == archive, AndroidImagePackage.DirectoryIdentity(backup) == record.backupIdentity,
                  let digest = verifiedMetadata(record, folder: folder),
                  AndroidSystemImages.packageMetadata(at: URL(fileURLWithPath: item.path), expectedID: package.id)?.digest == digest else {
                throw CleanupError(L("无法核实 Android 恢复副本。"))
            }
            candidate = record
        }
        return candidate
    }

    private static func readOwner(_ folder: URL) -> AndroidImagePackage? {
        let url = folder.appendingPathComponent("owner.json")
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= 4096, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AndroidImagePackage.self, from: data)
    }

    private static func verifiedMetadata(_ record: Receipt, folder: URL) -> Data? {
        guard let package = record.item.androidPackage,
              let metadata = AndroidSystemImages.packageMetadata(at: folder.appendingPathComponent("image"), expectedID: package.id),
              metadata.revision == package.revision else { return nil }
        if let expected = record.metadataDigest {
            guard expected == metadata.digest, readOwner(folder) == package else { return nil }
        } else {
            // Only pre-fingerprint receipts can omit the digest.
            var info = stat()
            guard lstat(folder.appendingPathComponent("owner.json").path, &info) != 0, errno == ENOENT else { return nil }
        }
        return metadata.digest
    }

    // Only a verified ownership index plus an exact, payload-free listing
    // proves an interruption before copying. Unknown files stay visible.
    private static func metadataOnly(_ folder: URL, owner: AndroidImagePackage?,
                                     indexedOwner: AndroidImagePackage?) -> Bool {
        guard let indexedOwner, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return false }
        return names.isEmpty || (names == ["owner.json"] && owner == indexedOwner)
    }

    private static func canIdentifyBatch(_ receipt: Receipt, indexed: Bool) -> Bool {
        guard let package = receipt.item.androidPackage, receipt.sourceStamp == nil || indexed else { return false }
        guard let digest = receipt.metadataDigest else { return true }
        guard digest.count == 32 else { return false }
        if readOwner(receipt.folder) == package { return true }
        // The receipt commits before the sidecar. Only a receipt with no
        // payload can be cancelled in that gap.
        return indexed && receipt.preparing
            && (try? FileManager.default.contentsOfDirectory(atPath: receipt.folder.path)) == ["receipt.json"]
    }

    // A damaged original may still be moved to Trash when independently
    // identified. A replacement must never inherit that permission.
    private static func indexedArchive(_ receipt: Receipt, zip: CleanupIdentity, indexed: Bool) -> Bool {
        indexed && receipt.archiveStamp?.sameObject(as: zip) == true
    }

    private enum ArchiveReview {
        case absent, valid, damagedOriginal, unverified, unreadable
    }

    private static func archiveLooksIntact(_ record: Receipt) -> Bool {
        let file = record.folder.appendingPathComponent("official.zip")
        guard let identity = archiveIdentity(file), identity.size == record.archive.size,
              record.ownsArchive(identity), access(file.path, R_OK) == 0 else { return false }
        return record.archiveStamp?.matchesMovedFile(identity) ?? true
    }

    private static func reviewArchive(_ receipt: Receipt, indexed: Bool) -> ArchiveReview {
        let url = receipt.folder.appendingPathComponent("official.zip")
        guard let zip = archiveIdentity(url) else {
            var info = stat()
            if lstat(url.path, &info) != 0 { return errno == ENOENT ? .absent : .unreadable }
            return .unverified
        }
        guard receipt.ownsArchive(zip) else { return .unverified }
        let valid: Bool
        do {
            valid = try receipt.archive.inspect(file: url, identity: zip, trusted: receipt.archiveStamp, cache: .shared)
        } catch { return .unreadable }
        if valid { return .valid }
        return indexedArchive(receipt, zip: zip, indexed: indexed) ? .damagedOriginal : .unverified
    }

    // Built by the history worker. SwiftUI never probes the SDK during layout.
    struct HistoryEntry: Sendable {
        let record: Receipt
        let folder: URL
        let estimatedBackupBytes: Int64?
        let markerConflict, markersBlocked, preparing, retired, pendingFinalization: Bool
        let archiveOnly, restored, canAbandon: Bool
        let eligibility: Receipt.Eligibility?
        let archiveBlocked, ownershipBlocked, archiveUnreadable: Bool
        let canFinish: Bool
        var canRestore: Bool { eligibility == .ready }
        var unavailable: Bool { eligibility != nil && !canRestore && eligibility != .occupied }
        var finalizationHint: String {
            if archiveUnreadable { return L("无法读取恢复归档，请检查访问权限后刷新记录。") }
            if archiveBlocked { return L("恢复归档缺失或已变化，请核对 official.zip。") }
            return Receipt.hint(blocked: markersBlocked)
        }

        init(_ receipt: Receipt) {
            record = receipt
            folder = receipt.folder
            estimatedBackupBytes = receipt.estimatedBackupBytes
            markerConflict = receipt.markerConflict
            markersBlocked = markerConflict && receipt.markersBlocked
            preparing = receipt.preparing
            retired = receipt.retired
            restored = receipt.restored
            pendingFinalization = restored && receipt.pendingFinalization
            archiveOnly = receipt.archiveOnly
            let candidate = receipt.canAbandon
            let indexed = (candidate || archiveOnly)
                && AndroidImageRemoval.archiveIdentity(AndroidImageRemoval.indexURL(receipt.folder)) != nil
                && AndroidImageRemoval.knownOwner(receipt.folder) == receipt.item.androidPackage
            let invalidOwner = pendingFinalization && !receipt.recoveryOwnerValid
            ownershipBlocked = invalidOwner || (candidate && !AndroidImageRemoval.canIdentifyBatch(receipt, indexed: indexed))
            let initial = preparing || retired || restored || archiveOnly ? nil : receipt.eligibility
            eligibility = initial
            if pendingFinalization || archiveOnly || (candidate && !preparing) {
                let review = AndroidImageRemoval.reviewArchive(receipt, indexed: indexed)
                archiveUnreadable = review == .unreadable
                archiveBlocked = review != .valid && !(review == .absent && pendingFinalization && !archiveOnly)
                canAbandon = candidate && !ownershipBlocked && (review == .valid || review == .damagedOriginal)
            } else {
                archiveUnreadable = initial == .unreadableArchive
                archiveBlocked = false
                canAbandon = candidate && !ownershipBlocked
            }
            canFinish = pendingFinalization && !invalidOwner && !markersBlocked && !archiveBlocked
        }
    }

    struct History: Sendable {
        struct Issue: Identifiable, Sendable {
            let location: URL
            let reason: String
            var id: String { location.path }
        }
        var launchWarning = false
        var entries: [HistoryEntry] = []
        var receipts: [Receipt] { entries.map(\.record) }
        var issues: [Issue] = []
        var isEmpty: Bool { entries.isEmpty && issues.isEmpty }
        var needsAttention: Bool {
            launchWarning || !issues.isEmpty || entries.contains {
                $0.ownershipBlocked || $0.archiveBlocked || $0.unavailable || $0.canAbandon || $0.preparing || $0.pendingFinalization || (!$0.restored && $0.markerConflict)
            }
        }
    }

    static func receipts(in roots: Set<URL>) -> [Receipt] { history(in: roots).receipts }

    static func history(in roots: Set<URL>, summaryOnly: Bool = false) -> History {
        var history = History()
        for sdk in roots.sorted(by: { $0.path < $1.path }) {
            let dir = receiptRoot(sdk)
            var info = stat()
            if lstat(dir.path, &info) != 0 && errno == ENOENT { continue }
            guard privateDirectory(dir), let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
                history.issues.append(.init(location: dir, reason: L("无法读取 Android 恢复目录。请核对访问权限后刷新记录。")))
                continue
            }
            for name in names.sorted() where UUID(uuidString: name) != nil {
                let folder = dir.appendingPathComponent(name, isDirectory: true)
                guard privateDirectory(folder) else {
                    history.issues.append(.init(location: folder, reason: L("无法读取 Android 恢复目录。请核对访问权限后刷新记录。")))
                    continue
                }
                let stored = readReceipt(folder)
                if stored == nil, metadataOnly(folder, owner: readOwner(folder), indexedOwner: knownOwner(folder)) { continue }
                guard let record = stored, record.id.uuidString == name,
                      record.sdk.path == sdk.path, sdkRoot(for: record.item)?.path == sdk.path else {
                    history.issues.append(.init(location: folder, reason: L("批次记录缺失或损坏。请核对 receipt.json，保留镜像和归档。")))
                    continue
                }
                guard record.preparing || record.restored || record.archiveOnly || record.retired ||
                      AndroidImagePackage.DirectoryIdentity(folder.appendingPathComponent("image")) == record.backupIdentity else {
                    history.issues.append(.init(location: folder, reason: L("镜像位置与恢复记录不符。请核对批次目录后刷新记录。")))
                    continue
                }
                if summaryOnly {
                    // Startup needs only a menu badge. Never read ZIP contents.
                    if record.preparing || record.pendingFinalization || record.archiveOnly ||
                        record.canAbandon || (!record.retired && !record.restored &&
                            (record.markerConflict || !archiveLooksIntact(record))) {
                        history.launchWarning = true
                        return history
                    }
                } else {
                    history.entries.append(HistoryEntry(record))
                }
            }
        }
        return history
    }

    // Abandonment is separate from restoration. Move a single private batch
    // to Trash, never individual files from the live SDK.
    static func abandon(_ record: Receipt, trash: (URL) throws -> Void,
                        checkIdle: (() throws -> Void)? = nil) throws {
        let idle = checkIdle ?? checkAndroidIdle
        let root = receiptRoot(record.sdk)
        let folder = root.appendingPathComponent(record.id.uuidString, isDirectory: true)
        let archive = folder.appendingPathComponent("official.zip")
        let failure = CleanupError(L("无法核实 Android 恢复副本。"))
        guard sdkRoot(for: record.item)?.path == record.sdk.path, privateDirectory(root),
              privateDirectory(folder), let directory = AndroidImagePackage.DirectoryIdentity(folder),
              let package = record.item.androidPackage else { throw failure }
        let original = package.id.split(separator: ";").reduce(record.sdk) {
            $0.appendingPathComponent(String($1), isDirectory: true)
        }
        let lock = try lockJournal(root)
        defer { close(lock) }
        try idle()
        let archiveOnly = record.archiveOnly
        let zip = archiveIdentity(archive)
        let index = indexURL(folder)
        let indexIdentity = archiveIdentity(index)
        let indexed = indexIdentity != nil && knownOwner(folder) == package
        func matchesReceipt() -> Bool {
            guard privateDirectory(root), privateDirectory(folder),
                  AndroidImagePackage.DirectoryIdentity(folder) == directory,
                  let stored = readReceipt(folder), stored.id == record.id, stored.sdk == record.sdk,
                  stored.item.path == record.item.path, stored.item.androidPackage == package,
                  stored.item.androidDirectory == record.item.androidDirectory,
                  stored.metadataDigest == record.metadataDigest, stored.archive == record.archive,
                  stored.contentStamp == record.contentStamp, stored.sourceStamp == record.sourceStamp, stored.archiveStamp == record.archiveStamp,
                  stored.backupIdentity == record.backupIdentity, stored.canAbandon,
                  stored.archiveOnly == archiveOnly, zip == archiveIdentity(archive),
                  indexIdentity == archiveIdentity(index) else { return false }
            return canIdentifyBatch(stored, indexed: indexed)
        }
        guard matchesReceipt(), let before = batchSnapshot(folder) else { throw failure }
        let source: [String:CleanupIdentity]?
        let installed = AndroidImagePackage.DirectoryIdentity(original)
        func verifyDiscardArchive() throws {
            // A damaged ZIP must still be the original file in the indexed
            // directory. Older receipts without file identity require a good ZIP.
            guard let zip, record.ownsArchive(zip) else { throw failure }
            // Never use a preview result to authorize disposal. Only a
            // confirmed mismatch of an indexed original may be accepted.
            let valid = try record.archive.inspect(file: archive, identity: zip)
            guard valid || indexedArchive(record, zip: zip, indexed: indexed) else { throw failure }
        }
        if archiveOnly {
            try verifyDiscardArchive()
            source = nil
        } else {
            guard let installed, original.resolvingSymlinksInPath().path == original.path,
                  AndroidImagePackage.DirectoryIdentity(original) == installed,
                  let files = AndroidImageContents.snapshot(in: original),
                  let metadata = AndroidSystemImages.packageMetadata(at: original, expectedID: package.id),
                  metadata.revision == package.revision,
                  record.metadataDigest == nil || record.metadataDigest == metadata.digest else { throw failure }
            // A reinstall can replace every inode. Never trust the revision alone.
            let unchanged = try stamp(files) == record.sourceStamp
            if installed != record.item.androidDirectory || !unchanged {
                if record.preparing, let digest = record.contentStamp, record.metadataDigest != nil {
                    guard try AndroidImageContents.contentStamp(in: original, files: files) == digest else { throw failure }
                } else {
                    var current = record.item
                    current.androidDirectory = installed
                    guard zip != nil, try AndroidImageContents.verifyInstalledImage(current, at: original, against:
                        .init(package: package, archive: record.archive, file: archive)) else { throw failure }
                }
            } else if !record.preparing {
                // The unchanged source shortcut above did not read the ZIP.
                try verifyDiscardArchive()
            }
            if !record.preparing {
                guard AndroidImagePackage.DirectoryIdentity(folder.appendingPathComponent("image")) == record.backupIdentity,
                      zip.map(record.ownsArchive) ?? (record.archiveStamp == nil) else { throw failure }
            }
            source = files
        }
        try idle()
        try Task.checkCancellation()
        guard matchesReceipt(), batchSnapshot(folder) == before else { throw failure }
        try requireIdleBatch(folder)
        try Task.checkCancellation()
        guard matchesReceipt(), batchSnapshot(folder) == before else { throw failure }
        if let source {
            guard let installed, original.resolvingSymlinksInPath().path == original.path,
                  AndroidImagePackage.DirectoryIdentity(original) == installed,
                  AndroidImageContents.snapshot(in: original) == source else { throw failure }
        }
        try trash(folder)
        var moved = stat()
        guard lstat(folder.path, &moved) != 0, errno == ENOENT else { throw failure }
        if indexed, archiveIdentity(index) == indexIdentity { _ = unlink(index.path) }
    }

    // Partial copies can contain empty directories. Do not traverse links,
    // other volumes, shared files or arbitrary siblings in a recovery batch.
    private static func batchSnapshot(_ folder: URL) -> [String:CleanupIdentity]? {
        let alternate = markerURL(in: folder, alternate: true).lastPathComponent
        let allowed: Set<String> = ["image", "tool-home", "owner.json", "receipt.json", "official.zip", "restored", alternate, "retired"]
        guard let base = AndroidImagePackage.DirectoryIdentity(folder) else { return nil }
        var pending = [folder]
        var result = [String:CleanupIdentity]()
        while let parent = pending.popLast() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return nil }
            for name in names {
                let child = parent.appendingPathComponent(name)
                var info = stat()
                guard result.count < 100_000, !Task.isCancelled,
                      lstat(child.path, &info) == 0, info.st_dev == base.device, info.st_uid == geteuid(),
                      info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
                let directory = info.st_mode & S_IFMT == S_IFDIR
                if parent == folder {
                    guard allowed.contains(name), directory == (name == "image" || name == "tool-home") else { return nil }
                    if (name == "restored" || name == alternate), info.st_size != 0 { return nil }
                }
                if directory { pending.append(child) }
                else if info.st_mode & S_IFMT != S_IFREG || info.st_nlink != 1 { return nil }
                result[child.path] = CleanupIdentity(info)
            }
        }
        return result
    }

    private static func requireIdleBatch(_ folder: URL) throws {
        try Task.checkCancellation()
        let handles = try SpecialtyInspection.checkedCommand("/usr/sbin/lsof", ["-nP", "-t", "+D", folder.path],
                                                              acceptsNoMatches: true)
        guard handles.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CleanupError(L("正在使用或文件有变化，请稍后重新核对。"))
        }
        try Task.checkCancellation()
    }

    enum RestoreResult: Sendable { case complete, pending }
    struct Finalization {
        var mark: (URL) throws -> Void = { try Data().write(to: $0, options: .withoutOverwriting) }
        var discard: (URL) -> Bool = { unlink($0.path) == 0 }
    }

    @discardableResult
    static func restore(_ record: Receipt, finishOnly: Bool = false, finalization: Finalization = .init(),
                        checkIdle: (() throws -> Void)? = nil) throws -> RestoreResult {
        let checkIdle = checkIdle ?? checkAndroidIdle
        try checkIdle()
        let root = receiptRoot(record.sdk)
        let folder = root.appendingPathComponent(record.id.uuidString, isDirectory: true)
        guard sdkRoot(for: record.item)?.path == record.sdk.path, privateDirectory(root), privateDirectory(folder) else {
            throw CleanupError(L("无法核实 Android 恢复副本。"))
        }
        let lock = try lockJournal(root)
        defer { close(lock) }
        let receiptFile = folder.appendingPathComponent("receipt.json")
        guard let batchID = AndroidImagePackage.DirectoryIdentity(folder),
              let receiptID = archiveIdentity(receiptFile),
              let stored = readReceipt(folder), let backupIdentity = stored.backupIdentity, stored.id == record.id, stored.item.path == record.item.path,
              stored.sdk == record.sdk, sdkRoot(for: stored.item)?.path == record.sdk.path,
              stored.item.androidPackage == record.item.androidPackage, stored.metadataDigest == record.metadataDigest,
              stored.archiveStamp == record.archiveStamp, stored.sourceStamp == record.sourceStamp,
              stored.backupIdentity == record.backupIdentity, stored.archive == record.archive else {
            throw CleanupError(L("无法核实 Android 恢复副本。"))
        }
        // The journal lock serializes Glade, not external edits during verification.
        func journalIntact() -> Bool {
            !Task.isCancelled && privateDirectory(root) && privateDirectory(folder)
                && AndroidImagePackage.DirectoryIdentity(folder) == batchID
                && archiveIdentity(receiptFile) == receiptID
                && stored.recoveryOwnerValid
        }
        guard journalIntact() else { throw CleanupError(L("无法核实 Android 恢复副本。")) }
        let archive = folder.appendingPathComponent("official.zip")
        let image = folder.appendingPathComponent("image", isDirectory: true)
        let target = URL(fileURLWithPath: stored.item.path, isDirectory: true)
        if finishOnly {
            var info = stat()
            guard stored.pendingFinalization, AndroidImagePackage.DirectoryIdentity(target) == stored.backupIdentity,
                  lstat(image.path, &info) != 0, errno == ENOENT else {
                throw CleanupError(L("无法核实 Android 恢复副本。"))
            }
            let existing = archiveIdentity(archive)
            let verifiedFiles: [String: CleanupIdentity]?
            if let existing {
                guard stored.ownsArchive(existing), let package = stored.item.androidPackage,
                      let initial = AndroidImageContents.snapshot(in: target),
                      try AndroidImageContents.verifyInstalledImage(restoredItem(stored), at: target,
                        against: .init(package: package, archive: stored.archive, file: archive)),
                      AndroidSystemImages.packageMetadata(at: target, expectedID: package.id).map({
                          $0.revision == package.revision && (stored.metadataDigest == nil || stored.metadataDigest == $0.digest)
                      }) == true else { throw CleanupError(L("无法核实 Android 恢复副本。")) }
                verifiedFiles = initial
            } else {
                guard lstat(archive.path, &info) != 0, errno == ENOENT else {
                    throw CleanupError(L("无法核实 Android 恢复副本。"))
                }
                verifiedFiles = nil
            }
            try checkIdle()
            return finishRestore(stored, folder: folder, expected: existing, verifiedFiles: verifiedFiles, journalIntact: journalIntact, operations: finalization)
        }
        // verifyBackup always verifies metadata, archive digest and image contents
        // under the lock. Avoid hashing changed or legacy archives twice here.
        guard stored.restorePathEligibility == .ready, let initial = AndroidImageContents.snapshot(in: image),
              let zip = archiveIdentity(archive), stored.ownsArchive(zip), try verifyBackup(stored, folder: folder) else {
            throw CleanupError(L("无法核实 Android 恢复副本。"))
        }
        guard let package = stored.item.androidPackage else { throw CocoaError(.fileReadUnknown) }
        try checkIdle()
        try requireIdleBatch(folder)
        let parts = package.id.components(separatedBy: ";")
        guard journalIntact(), let leaf = parts.last,
              restoreBackup(from: folder, to: stored.sdk, parents: parts.dropLast(), name: leaf,
                            identity: backupIdentity, validate: {
                                AndroidImageContents.snapshot(in: image) == initial && archiveIdentity(archive) == zip && journalIntact()
                            }) else {
            throw CleanupError(L("无法原位恢复 Android 镜像；已有文件不会被覆盖。"))
        }
        // The exclusive rename commits recovery. A failed finalization remains
        // discoverable by the moved directory identity, including after restart.
        return finishRestore(stored, folder: folder, expected: zip, verifiedFiles: initial, journalIntact: journalIntact, operations: finalization)
    }

    private static func archiveIdentity(_ archive: URL) -> CleanupIdentity? {
        var info = stat()
        guard lstat(archive.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else { return nil }
        return CleanupIdentity(info)
    }

    private static func markerURL(in folder: URL, alternate: Bool) -> URL {
        folder.appendingPathComponent(alternate ? "restored-" + folder.lastPathComponent : "restored")
    }

    private static func markerConflict(in folder: URL, alternate: Bool = false) -> Bool {
        var info = stat()
        let path = markerURL(in: folder, alternate: alternate)
        if lstat(path.path, &info) != 0 { return errno != ENOENT }
        return validMarker(path) == nil
    }

    private static func restoreMarker(in folder: URL) -> CleanupIdentity? {
        validMarker(markerURL(in: folder, alternate: false)) ?? validMarker(markerURL(in: folder, alternate: true))
    }

    private static func validMarker(_ url: URL) -> CleanupIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_size == 0 else { return nil }
        return CleanupIdentity(info)
    }

    private static func finishRestore(_ record: Receipt, folder: URL, expected: CleanupIdentity?,
                                      verifiedFiles: [String: CleanupIdentity]?,
                                      journalIntact: () -> Bool, operations: Finalization) -> RestoreResult {
        let target = URL(fileURLWithPath: record.item.path)
        guard journalIntact(), AndroidImagePackage.DirectoryIdentity(target) == record.backupIdentity else {
            return .pending
        }
        if restoreMarker(in: folder) == nil {
            let marker = markerURL(in: folder, alternate: markerConflict(in: folder))
            var state = stat()
            guard lstat(marker.path, &state) != 0, errno == ENOENT else { return .pending }
            do { try operations.mark(marker) }
            catch { return .pending }
        }
        guard let marker = restoreMarker(in: folder) else { return .pending }
        let archive = folder.appendingPathComponent("official.zip")
        var info = stat()
        if let expected {
            // Recovery has committed. A late open or a failed probe can only
            // defer finalization, never turn the restore into a failed move.
            do { try requireIdleBatch(folder) } catch { return .pending }
            // Compare with the snapshot taken before content verification,
            // including files added or rewritten during the final idle check.
            guard let verifiedFiles, AndroidImageContents.snapshot(in: target) == verifiedFiles,
                  journalIntact(),
                  AndroidImagePackage.DirectoryIdentity(target) == record.backupIdentity,
                  restoreMarker(in: folder) == marker,
                  record.ownsArchive(expected), archiveIdentity(archive) == expected,
                  operations.discard(archive) else { return .pending }
        }
        guard lstat(archive.path, &info) != 0, errno == ENOENT,
              restoreMarker(in: folder) == marker, journalIntact() else { return .pending }
        return .complete
    }

    private static func restoredItem(_ record: Receipt) -> DevelopmentCleanupItem {
        var item = record.item
        item.androidDirectory = record.backupIdentity
        return item
    }

    private static func restoreBackup(from folder: URL, to sdk: URL, parents: ArraySlice<String>,
                                      name: String, identity: AndroidImagePackage.DirectoryIdentity, validate: () -> Bool) -> Bool {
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
        return validate() && parent.path == parent.resolvingSymlinksInPath().path && parentIdentity?.device == info.st_dev
            && parentIdentity?.inode == info.st_ino && fstatat(source, "image", &backup, AT_SYMLINK_NOFOLLOW) == 0
            && backup.st_mode & S_IFMT == S_IFDIR && backup.st_dev == identity.device && backup.st_ino == identity.inode
            && renameatx_np(source, "image", target, name, UInt32(RENAME_EXCL)) == 0
    }

    private static func verifyBackup(_ record: Receipt, folder: URL) throws -> Bool {
        guard let package = record.item.androidPackage, let digest = verifiedMetadata(record, folder: folder) else { return false }
        let path = folder.appendingPathComponent("image", isDirectory: true)
        return try AndroidImageContents.verifyInstalledImage(restoredItem(record), at: path,
            against: .init(package: package, archive: record.archive, file: folder.appendingPathComponent("official.zip")))
            && verifiedMetadata(record, folder: folder) == digest
    }

    private static func readReceipt(_ folder: URL) -> Receipt? {
        let file = folder.appendingPathComponent("receipt.json")
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size <= 65_536,
              let bytes = try? Data(contentsOf: file) else { return nil }
        guard let record = try? JSONDecoder().decode(Receipt.self, from: bytes),
              record.backupIdentity != nil || record.preparing else { return nil }
        return record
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
