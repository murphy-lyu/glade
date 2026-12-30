import Foundation

enum AppleRuntimeCatalog {
    private static let endpoint = URL(string: "https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex")!
    private static let limit = 2_000_000

    private struct Index: Decodable {
        let downloadables: [Entry]
    }

    private struct Entry: Decodable {
        struct Release: Decodable {
            let buildUpdate: String
            let version: String
        }

        let category: String?
        let platform: String?
        let simulatorVersion: Release?
        let fileSize: Int64?
        let architectures: [String]?
    }

    static func listedSizes(in data: Data, matching identities: Set<AppleSimulatorRuntimes.PreviewIdentity>)
        -> [AppleSimulatorRuntimes.PreviewIdentity: Int64]? {
        guard data.count <= limit, let index = try? PropertyListDecoder().decode(Index.self, from: data) else { return nil }
        let platformIDs = ["iOS": "iphoneos", "tvOS": "appletvos", "watchOS": "watchos", "visionOS": "xros"]
        var sizes: [AppleSimulatorRuntimes.PreviewIdentity: Int64] = [:]
        for identity in identities {
            guard let platform = identity.platform.flatMap({ platformIDs[$0] }),
                  let architectures = identity.architectures, !architectures.isEmpty else { continue }
            let matches = index.downloadables.filter {
                $0.category == "simulator" && $0.platform == "com.apple.platform.\(platform)"
                    && $0.simulatorVersion?.buildUpdate == identity.build && $0.simulatorVersion?.version == identity.version
                    && $0.architectures.map(Set.init) == Set(architectures)
            }
            if matches.count == 1, let size = matches.first?.fileSize, size > 0 { sizes[identity] = size }
        }
        return sizes
    }

    static func annotate(_ items: [DevelopmentCleanupItem]) async throws -> [DevelopmentCleanupItem] {
        let candidates = Set(items.filter(\.canPreview).compactMap(\.appleRuntime))
        guard !candidates.isEmpty else { return items }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 14
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let data = try? await fetch(session)
        try Task.checkCancellation()
        let sizes = data.flatMap { listedSizes(in: $0, matching: candidates) }
        return items.map { item in
            guard item.canPreview, let identity = item.appleRuntime else { return item }
            var updated = item
            updated.runtimeDownloadBytes = sizes?[identity]
            if let size = sizes?[identity] {
                let formatted = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                updated.detail += " · " + L("Apple 索引列有同一构建和架构 · %@ · 完整下载待验证", formatted)
            } else {
                updated.canPreview = false
                updated.recommendation += " · " + L("保留：Apple 索引未能确认同一构建与架构。")
            }
            return updated
        }
    }

    private static func fetch(_ session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: endpoint)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == endpoint,
              http.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
