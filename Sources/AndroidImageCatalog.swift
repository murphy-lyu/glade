import Foundation
import CryptoKit
import Darwin

enum AndroidImageCatalog {
    struct Archive: Codable, Equatable, Sendable {
        let url: URL
        let size: Int64
        let checksum: String

        // Only history previews use this bounded, process-local cache. A fresh
        // descriptor and matching stat are required even on a hit.
        final class PreviewCache: @unchecked Sendable {
            static let shared = PreviewCache()
            private let lock = NSCondition()
            private var pending = Set<URL>()
            private var entries: [URL: (CleanupIdentity, Archive, Bool)] = [:]
            private var reads = 0
            var digestCount: Int { lock.withLock { reads } }

            func result(for file: URL, identity: CleanupIdentity, archive: Archive,
                        verify: () throws -> Bool) throws -> Bool {
                // Coalesce reads of the same path, without locking other archives during I/O.
                lock.lock()
                while pending.contains(file) && !Task.isCancelled {
                    _ = lock.wait(until: Date(timeIntervalSinceNow: 0.1))
                }
                if Task.isCancelled {
                    lock.unlock()
                    throw CancellationError()
                }
                if let entry = entries[file], entry.0 == identity, entry.1 == archive {
                    lock.unlock()
                    return entry.2
                }
                pending.insert(file)
                reads += 1
                lock.unlock()
                defer {
                    lock.lock()
                    pending.remove(file)
                    lock.broadcast()
                    lock.unlock()
                }
                let verified = try verify()
                lock.withLock {
                    // A sorted scan just over capacity would thrash a FIFO or LRU.
                    if entries[file] == nil, entries.count >= 128, let victim = entries.keys.randomElement() {
                        entries.removeValue(forKey: victim)
                    }
                    entries[file] = (identity, archive, verified)
                }
                return verified
            }
        }

        func verify(file: URL) throws -> Bool {
            guard file.isFileURL else { return false }
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
            return try inspect(file: file, identity: CleanupIdentity(info))
        }

        // False means a confirmed content/size mismatch. Access errors, short
        // reads, cancellation and changes during verification never mean damage.
        func inspect(file: URL, identity: CleanupIdentity, trusted: CleanupIdentity? = nil,
                     cache: PreviewCache? = nil) throws -> Bool {
            try Task.checkCancellation()
            let failure = CleanupError(L("无法读取恢复归档，请检查访问权限后刷新记录。"))
            var before = stat()
            guard lstat(file.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                  before.st_flags & UInt32(SF_DATALESS) == 0, CleanupIdentity(before) == identity else { throw failure }
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw failure }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            func stable() -> Bool {
                var opened = stat(), named = stat()
                return fstat(fd, &opened) == 0 && lstat(file.path, &named) == 0
                    && CleanupIdentity(opened) == identity && CleanupIdentity(named) == identity
            }
            guard stable() else { throw failure }
            func check() throws -> Bool {
                guard stable() else { throw failure }
                try Task.checkCancellation()
                let actual: String
                switch checksum.utf8.count {
                case 40: actual = try digest(handle, using: Insecure.SHA1())
                case 64: actual = try digest(handle, using: SHA256())
                default: throw failure
                }
                guard stable() else { throw failure }
                return actual == checksum
            }
            let valid: Bool
            if identity.size != size { valid = false }
            else if let cache {
                valid = try trusted == identity || cache.result(for: file, identity: identity, archive: self, verify: check)
            } else { valid = try check() }
            try Task.checkCancellation()
            guard stable() else { throw failure }
            return valid
        }

        private func digest<H: HashFunction>(_ handle: FileHandle, using initial: H) throws -> String {
            var hasher = initial
            var total: Int64 = 0
            while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty {
                try Task.checkCancellation()
                total += Int64(bytes.count)
                guard total <= size else { throw CocoaError(.fileReadCorruptFile) }
                hasher.update(data: bytes)
            }
            guard total == size else { throw CocoaError(.fileReadUnknown) }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    private static let catalogRoot = URL(string: "https://dl.google.com/android/repository/sys-img/")!
    private static let namespace = "http://schemas.android.com/sdk/android/repo/sys-img2/03"
    private static let maxCatalogBytes = 2_000_000

    static func endpoint(for package: AndroidImagePackage) -> URL? {
        let parts = package.id.components(separatedBy: ";")
        guard parts.count == 4, parts[0] == "system-images" else { return nil }
        let directory: String
        switch parts[2] {
        case "default": directory = "android"
        case "google_apis", "google_apis_ps16k": directory = "google_apis"
        case "google_apis_playstore", "google_apis_playstore_ps16k": directory = "google_apis_playstore"
        case "android-tv": directory = "android-tv"
        case "google-tv", "google-tv-ps16k", "google-xr": directory = "google-tv"
        case "android-wear", "android-wear-signed": directory = "android-wear"
        default: return nil
        }
        return catalogRoot.appendingPathComponent(directory, isDirectory: true).appendingPathComponent("sys-img2-3.xml")
    }

    static func archives(in data: Data, endpoint: URL, requested: Set<AndroidImagePackage>) -> [AndroidImagePackage: Archive]? {
        guard data.count <= maxCatalogBytes,
              let xml = String(data: data, encoding: .utf8), !xml.contains("<!DOCTYPE"),
              let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]), document.dtd == nil,
              let root = document.rootElement(), root.localName == "sdk-sys-img", root.uri == namespace else { return nil }

        func field(_ name: String, of node: XMLElement) -> XMLElement? {
            let fields = AndroidImagePackage.elements(name, in: node)
            return fields.count == 1 ? fields.first : nil
        }

        var matches: [AndroidImagePackage: [Archive?]] = [:]
        for node in AndroidImagePackage.elements("remotePackage", in: root) {
            guard let id = node.attribute(forName: "path")?.stringValue,
                  let revision = field("revision", of: node).flatMap(AndroidImagePackage.Revision.init) else { continue }
            let package = AndroidImagePackage(id: id, revision: revision)
            guard requested.contains(package), Self.endpoint(for: package) == endpoint else { continue }
            let archives = field("archives", of: node).map { AndroidImagePackage.elements("archive", in: $0) } ?? []
            let compatible = archives.filter { archive in
                let os = AndroidImagePackage.elements("host-os", in: archive)
                let arch = AndroidImagePackage.elements("host-arch", in: archive)
                return (os.isEmpty || (os.count == 1 && os[0].stringValue == "macosx")) && arch.isEmpty
            }
            var match: Archive?
            if compatible.count == 1, let complete = field("complete", of: compatible[0]),
               let size = field("size", of: complete)?.stringValue.flatMap(Int64.init), size > 0,
               let checksumNode = field("checksum", of: complete), let checksum = checksumNode.stringValue?.lowercased(),
               validChecksum(checksum, type: checksumNode.attribute(forName: "type")?.stringValue),
               let name = field("url", of: complete)?.stringValue,
               name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._-]*\.zip$"#, options: .regularExpression) != nil {
                match = Archive(url: endpoint.deletingLastPathComponent().appendingPathComponent(name),
                                size: size, checksum: checksum)
            }
            matches[package, default: []].append(match)
        }
        return matches.compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    private static func validChecksum(_ checksum: String, type: String?) -> Bool {
        let length = type == "sha1" ? 40 : type == "sha256" ? 64 : 0
        return length > 0 && checksum.utf8.count == length && checksum.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    struct RecoveryArchive: Sendable {
        let package: AndroidImagePackage
        let archive: Archive
        let file: URL

        // Only temporary downloads belong to this selection. A saved archive
        // belongs to the recovery journal and must survive cancellation.
        var temporary: Temporary? = nil
        // An open handle makes this selection visible to occupancy checks
        // across Glade processes. The OS closes it even after a crash.
        var lease: FileHandle? = nil
        var temporaryFolder: URL? { temporary?.folder }

        func discard() {
            temporary?.discardSelection()
        }
    }

    struct Temporary: Identifiable, Sendable {
        struct Manifest: Codable, Equatable, Sendable {
            let folder: AndroidImagePackage.DirectoryIdentity
            let file: CleanupIdentity
        }
        let folder: URL
        let proof: Manifest
        var id: String { folder.path }
        var file: URL { folder.appendingPathComponent("download.zip") }
        var isCurrent: Bool {
            var info = stat()
            let metadata = folder.appendingPathComponent("manifest.json")
            guard AndroidImagePackage.DirectoryIdentity(folder) == proof.folder,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
                  Set(names) == ["manifest.json", "download.zip"],
                  lstat(metadata.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == geteuid(), info.st_size <= 4096,
                  let data = try? Data(contentsOf: metadata),
                  let saved = try? JSONDecoder().decode(Manifest.self, from: data),
                  saved.folder == proof.folder, saved.file.matchesMovedFile(proof.file),
                  lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == geteuid() else { return false }
            return proof.file.matchesMovedFile(CleanupIdentity(info))
        }

        private static func root(_ directory: URL) -> URL {
            directory.resolvingSymlinksInPath().appendingPathComponent("Glade-Android-Downloads", isDirectory: true)
        }
        private static func owned(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
        }

        static func stage(_ partial: URL, in directory: URL, package: AndroidImagePackage,
                          archive: Archive, verified: CleanupIdentity? = nil) throws -> RecoveryArchive {
            let fd = open(partial.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == geteuid(), info.st_size == archive.size else {
                throw CocoaError(.fileReadUnknown)
            }
            let source = CleanupIdentity(info)
            guard verified == nil || verified == source else { throw CocoaError(.fileReadUnknown) }
            let fm = FileManager.default
            let base = root(directory)
            let permissions: [FileAttributeKey:Any] = [.posixPermissions: 0o700]
            if !fm.fileExists(atPath: base.path) {
                try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: permissions)
            }
            guard owned(base) else { throw CocoaError(.fileWriteNoPermission) }
            let folder = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: permissions)
            let manifest = folder.appendingPathComponent("manifest.json")
            var published = false
            var written: CleanupIdentity?
            defer {
                if !published {
                    if let written, lstat(manifest.path, &info) == 0, CleanupIdentity(info) == written {
                        _ = unlink(manifest.path)
                    }
                    _ = rmdir(folder.path)
                }
            }
            guard let identity = AndroidImagePackage.DirectoryIdentity(folder), source.device == identity.device else {
                throw CocoaError(.fileReadUnknown)
            }
            let batch = Temporary(folder: folder, proof: Manifest(folder: identity, file: source))
            try JSONEncoder().encode(batch.proof).write(to: manifest, options: .withoutOverwriting)
            guard lstat(manifest.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            written = CleanupIdentity(info)
            try Task.checkCancellation()
            guard lstat(partial.path, &info) == 0, CleanupIdentity(info) == source,
                  AndroidImagePackage.DirectoryIdentity(folder) == identity,
                  renameatx_np(AT_FDCWD, partial.path, AT_FDCWD, batch.file.path, UInt32(RENAME_EXCL)) == 0
            else { throw CocoaError(.fileWriteUnknown) }
            published = true
            guard batch.isCurrent else { throw CocoaError(.fileReadUnknown) }
            return RecoveryArchive(package: package, archive: archive, file: batch.file, temporary: batch, lease: lease)
        }

        // A new sibling may appear after enumeration. Never remove the tree
        // recursively when cancelling a selection.
        fileprivate func discardSelection() {
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var state = stat()
            guard fstat(fd, &state) == 0, state.st_dev == proof.folder.device,
                  state.st_ino == proof.folder.inode,
                  fstatat(fd, "manifest.json", &state, AT_SYMLINK_NOFOLLOW) == 0 else { return }
            let manifest = CleanupIdentity(state)
            guard isCurrent, fstatat(fd, "download.zip", &state, AT_SYMLINK_NOFOLLOW) == 0,
                  state.st_nlink == 1, proof.file.matchesMovedFile(CleanupIdentity(state)),
                  unlinkat(fd, "download.zip", 0) == 0,
                  fstatat(fd, "manifest.json", &state, AT_SYMLINK_NOFOLLOW) == 0,
                  CleanupIdentity(state) == manifest, unlinkat(fd, "manifest.json", 0) == 0,
                  AndroidImagePackage.DirectoryIdentity(folder) == proof.folder else { return }
            _ = rmdir(folder.path)
        }

        static func interrupted(in directory: URL = FileManager.default.temporaryDirectory) -> [Self] {
            let base = root(directory)
            guard owned(base), let names = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return [] }
            let candidates: [Self] = names.compactMap { name in
                let folder = base.appendingPathComponent(name, isDirectory: true)
                guard UUID(uuidString: name) != nil, owned(folder),
                      let identity = AndroidImagePackage.DirectoryIdentity(folder) else { return nil }
                var info = stat()
                guard lstat(folder.appendingPathComponent("download.zip").path, &info) == 0 else { return nil }
                let item = Temporary(folder: folder, proof: Manifest(folder: identity, file: CleanupIdentity(info)))
                return item.isCurrent ? item : nil
            }
            guard !candidates.isEmpty, let busy = try? SpecialtyInspection.busyDownloads(candidates.map(\.file)) else { return [] }
            return candidates.filter { !busy.contains($0.file.path) }
        }

        func abandon(in directory: URL = FileManager.default.temporaryDirectory, trash: (URL) throws -> Void) throws {
            let base = Self.root(directory)
            guard folder.deletingLastPathComponent().path == base.path, Self.owned(base), Self.owned(folder),
                  isCurrent, try SpecialtyInspection.busyDownloads([file]).isEmpty, isCurrent else {
                throw CleanupError(L("无法核实 Android 恢复副本。"))
            }
            try trash(folder)
            var info = stat()
            guard lstat(folder.path, &info) != 0, errno == ENOENT else {
                throw CleanupError(L("无法核实 Android 恢复副本。"))
            }
        }
    }

    static func prepareRecovery(_ package: AndroidImagePackage, expected: Archive, in directory: URL) async throws -> RecoveryArchive {
        guard let url = endpoint(for: package) else { throw URLError(.unsupportedURL) }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 30 * 60
        let session = URLSession(configuration: config, delegate: NoRedirects(maximumDownloadBytes: expected.size), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let catalog = try await fetchCatalog(url, session: session)
        guard archives(in: catalog, endpoint: url, requested: [package])?[package] == expected else {
            throw URLError(.resourceUnavailable)
        }
        let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        let (required, overflow) = expected.size.addingReportingOverflow(256 * 1_048_576)
        guard !overflow, Int64(free) >= required else { throw CocoaError(.fileWriteOutOfSpace) }
        var request = URLRequest(url: expected.url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (partial, response) = try await session.download(for: request)
        var state = stat()
        guard lstat(partial.path, &state) == 0, state.st_mode & S_IFMT == S_IFREG, state.st_nlink == 1 else {
            throw CocoaError(.fileReadUnknown)
        }
        let downloaded = CleanupIdentity(state)
        defer {
            if lstat(partial.path, &state) == 0, CleanupIdentity(state) == downloaded { _ = unlink(partial.path) }
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == expected.url,
              try expected.verify(file: partial) else { throw URLError(.cannotDecodeContentData) }
        try Task.checkCancellation()

        guard lstat(partial.path, &state) == 0, CleanupIdentity(state) == downloaded else { throw CocoaError(.fileReadUnknown) }
        return try Temporary.stage(partial, in: directory, package: package, archive: expected, verified: downloaded)
    }

    static func annotate(_ rows: [DevelopmentCleanupItem]) async throws -> [DevelopmentCleanupItem] {
        let candidates = Set(rows.filter { $0.kind == .androidImage && $0.canPreview }.compactMap(\.androidPackage))
        guard !candidates.isEmpty else { return rows }
        let urls = Set(candidates.compactMap(endpoint))
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 14
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var response: [AndroidImagePackage: (catalogAvailable: Bool, archive: Archive?)] = [:]
        await withTaskGroup(of: (URL, [AndroidImagePackage: Archive]?).self) { group in
            for url in urls {
                group.addTask {
                    let catalog = try? await fetchCatalog(url, session: session)
                    return (url, catalog.flatMap { archives(in: $0, endpoint: url, requested: candidates) })
                }
            }
            for await (url, packages) in group {
                for candidate in candidates where endpoint(for: candidate) == url {
                    response[candidate] = (packages != nil, nil)
                }
                // Each check requests headers only. The archive may be several gigabytes.
                for (package, archive) in packages ?? [:] {
                    guard !Task.isCancelled else { break }
                    if (try? await isReachable(archive, session: session)) == true {
                        response[package] = (true, archive)
                    }
                }
            }
        }
        try Task.checkCancellation()
        return rows.map { row in
            guard row.kind == .androidImage, row.canPreview, let package = row.androidPackage else { return row }
            var updated = row
            if let archive = response[package]?.archive {
                updated.detail += L(" · 官方收录且文件可访问。")
                updated.androidRecoverySource = archive
            } else if response[package]?.catalogAvailable == true {
                updated.recommendation = L("保留 · 无法确认同修订版下载")
            } else {
                updated.recommendation = L("保留 · 官方目录暂无法核对")
            }
            return updated
        }
    }

    private static func fetchCatalog(_ url: URL, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              response.expectedContentLength <= maxCatalogBytes else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxCatalogBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    private static func isReachable(_ archive: Archive, session: URLSession) async throws -> Bool {
        var request = URLRequest(url: archive.url)
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == archive.url else { return false }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        return (encoding == nil || encoding == "identity")
            && http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) == archive.size
    }

    private final class NoRedirects: NSObject, URLSessionDownloadDelegate {
        private let maximumDownloadBytes: Int64?

        init(maximumDownloadBytes: Int64? = nil) { self.maximumDownloadBytes = maximumDownloadBytes }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if let maximumDownloadBytes,
               max(totalBytesWritten, totalBytesExpectedToWrite) > maximumDownloadBytes { downloadTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
