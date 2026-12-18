import Foundation
import CryptoKit
import Darwin

enum AndroidImageCatalog {
    struct Archive: Codable, Equatable, Sendable {
        let url: URL
        let size: Int64
        let checksum: String

        func verify(file: URL) throws -> Bool {
            var before = stat()
            guard file.isFileURL, lstat(file.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                  before.st_flags & UInt32(SF_DATALESS) == 0, before.st_size == size else { return false }
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_dev == before.st_dev,
                  opened.st_ino == before.st_ino, opened.st_size == size else { return false }
            let actual: String
            switch checksum.utf8.count {
            case 40: actual = try digest(handle, using: Insecure.SHA1())
            case 64: actual = try digest(handle, using: SHA256())
            default: return false
            }
            var after = stat()
            var named = stat()
            return actual == checksum && fstat(fd, &after) == 0 && lstat(file.path, &named) == 0
                && after.st_dev == named.st_dev && after.st_ino == named.st_ino && after.st_size == size
                && opened.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec
                && opened.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
        }

        private func digest<H: HashFunction>(_ handle: FileHandle, using initial: H) throws -> String {
            var hasher = initial
            var total: Int64 = 0
            while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty {
                try Task.checkCancellation()
                total += Int64(bytes.count)
                guard total <= size else { return "" }
                hasher.update(data: bytes)
            }
            guard total == size else { return "" }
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

        func discard() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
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
        defer { try? FileManager.default.removeItem(at: partial) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == expected.url,
              try expected.verify(file: partial) else { throw URLError(.cannotDecodeContentData) }
        try Task.checkCancellation()

        let storage = directory.appendingPathComponent("Glade-Android-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = storage.appendingPathComponent(expected.url.lastPathComponent)
        do {
            try FileManager.default.moveItem(at: partial, to: file)
            return RecoveryArchive(package: package, archive: expected, file: file)
        } catch {
            try? FileManager.default.removeItem(at: storage)
            throw error
        }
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
