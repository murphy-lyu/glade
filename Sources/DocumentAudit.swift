import Foundation
import Darwin
import CryptoKit

// Manual document review is deliberately independent of build cleanup.
enum DocumentAudit {
    static let extensions: Set<String> = ["pdf","png","jpg","jpeg","heic","webp","mov","mp4","m4v","mp3","wav","m4a","pptx","docx","xlsx"]
    static let thresholdKey = "largeDocumentMB"
    static let limits = [50,100,250,500,1000]

    static func validate(_ item: SpecialtyArtifact) -> Bool {
        guard let proof = item.download, extensions.contains(item.url.pathExtension.lowercased()),
              (item.kind == .duplicateDocument) == (proof.keeper != nil) else { return false }
        let fd = DownloadAudit.localFile(item.url, under: proof.root)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd,&info) == 0, CleanupIdentity(info) == item.identity else { return false }
        guard let keeper = proof.keeper else { return true }
        guard let survivor = item.survivor, survivor.url == keeper,
              (try? DownloadAudit.identical(item.url, keeper, root: proof.root)) == true,
              lstat(keeper.path,&info) == 0, CleanupIdentity(info) == survivor.identity else { return false }
        return true
    }

    private static func sample(_ file: URL, home: URL, size: Int64, excluded: @escaping (DownloadAudit.FileExclusion) -> Void) -> Data? {
        let fd = DownloadAudit.localFile(file, under: home, excluded: excluded)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 4096)
        for offset in [0, size / 2, size - 4096] {
            guard pread(fd,&buffer,4096,offset) == 4096 else { return nil }
            hash.update(data: Data(buffer))
        }
        return Data(hash.finalize())
    }

    static func scan(home: URL, scope: Set<ScanCategory>, storage: CleanupStorage,
                     issues: inout [String:String], threshold: Int64 = 100_000_000, listings: ScanListings = ScanListings(), digests: ScanDigests? = nil,
                     compareFiles: (URL, URL, URL) throws -> Bool = DownloadAudit.identical) throws -> [SpecialtyCandidate] {
        var bySize = [Int64:[URL]]()
        var rows = [SpecialtyCandidate]()
        var remaining = 1_000_000
        let minimum = scope.contains(.duplicates) ? min(1_000_000,threshold) : threshold
        var roots = WorkspaceDiscovery.roots(home, listings: listings, issues: &issues)
        for (category,name) in [(ScanCategory.downloads,"Downloads"),(.desktop,"Desktop")] where scope.contains(category) {
            let root = home.appendingPathComponent(name)
            if WorkspaceDiscovery.directory(root) { roots.append(root) }
        }
        // Reserve a fair share for later roots even when the first workspace is huge.
        for (index, root) in roots.enumerated() {
            let reserve = min(remaining / 2, (roots.count - index - 1) * 50_000)
            var pending = [root]
            while let dir = pending.popLast() {
                try Task.checkCancellation()
                guard remaining > reserve else { issues[root.path] = L("已达到目录扫描上限"); break }
                guard let children = try? listings.visible(dir) else {
                    issues[dir.path] = L("数据不完整")
                    continue
                }
                for file in children {
                    remaining -= 1
                    try Task.checkCancellation()
                    if remaining < reserve { issues[root.path] = L("已达到目录扫描上限"); break }
                    var s = stat()
                    guard lstat(file.path,&s) == 0 else {
                        issues[file.path] = L("数据不完整")
                        continue
                    }
                    guard s.st_flags & UInt32(SF_DATALESS) == 0, s.st_uid == geteuid() else { continue }
                    if s.st_mode & S_IFMT == S_IFDIR {
                        // Inspect only the relevant Gradle output branches, never admit them as documents.
                        if scope.contains(.largeFiles), file.lastPathComponent == "build" {
                            for branch in ["intermediates","outputs/mapping"] {
                                let output = file.appendingPathComponent(branch, isDirectory:true)
                                if WorkspaceDiscovery.directory(output) { pending.append(output) }
                            }
                            continue
                        }
                        guard !WorkspaceDiscovery.skipped.contains(file.lastPathComponent),
                              !WorkspaceDiscovery.packages.contains(file.pathExtension),
                              !["backup","backups","releases","outputs","evidence","archives"].contains(file.lastPathComponent.lowercased()) else { continue }
                        pending.append(file)
                    } else if s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1, s.st_size >= minimum,
                              s.st_size > 0 {
                        if dir.pathComponents.contains("build") {
                            if scope.contains(.largeFiles), s.st_size >= threshold,
                               file.lastPathComponent == "classes.jar" || file.lastPathComponent == "mapping.txt" {
                                let reason = file.lastPathComponent == "mapping.txt"
                                    ? L("发布映射用于还原崩溃堆栈，保留")
                                    : L("仅展示大小，请在对应分类核对用途")
                                rows.append(.init(url:file,kind:.largeDocument,bytes:s.st_size,artifact:nil,reason:reason))
                            }
                        } else if extensions.contains(file.pathExtension.lowercased()) {
                            bySize[s.st_size,default: []].append(file)
                        } else if scope.contains(.largeFiles), s.st_size >= threshold,
                                  ["jar","txt","log","csv","json","bin","dat","psd","dmg","zip","apk","aab","aar"].contains(file.pathExtension.lowercased()) {
                            let reason = file.lastPathComponent.lowercased() == "mapping.txt"
                                ? L("发布映射用于还原崩溃堆栈，保留")
                                : L("仅展示大小，请在对应分类核对用途")
                            rows.append(.init(url:file, kind:.largeDocument, bytes:s.st_size, artifact:nil, reason:reason))
                        }
                    }
                }
            }
        }

        guard !bySize.isEmpty else { return rows.sorted { $0.bytes > $1.bytes } }
        let handles = try? ProjectProducts.handles()
        if handles == nil { issues[home.path] = L("无法完成占用检查，请稍后重试。") }
        let busy = Set(handles ?? [])
        let sizes = bySize.keys.filter { bySize[$0]!.count > 1 || $0 >= threshold }
        var budget: Int64 = min(48_000_000_000, max(12_000_000_000, min(sizes.max() ?? 0, 16_000_000_000) * 3))
        for size in bySize.keys.sorted(by: >) {
            try Task.checkCancellation()
            let files = bySize[size]!.sorted { $0.path < $1.path }
            let large = scope.contains(.largeFiles) && size >= threshold
            let compare = scope.contains(.duplicates) && files.count > 1
            guard large || compare else { continue }
            var samples = [Data:[URL]]()
            for url in files {
                try Task.checkCancellation()
                var exclusion: DownloadAudit.FileExclusion?
                if let key = sample(url, home: home, size: size, excluded: { exclusion = $0 }) {
                    samples[key, default: []].append(url)
                    continue
                }
                let reason: String
                switch exclusion {
                case .project: reason = L("项目文件，已保护")
                case .permission: reason = L("无读取权限，已保留")
                case nil: reason = L("无法核对文件内容，已保留")
                }
                if exclusion != .project { issues[url.path] = reason }
                if large {
                    rows.append(.init(url: url, kind: .largeDocument, bytes: size, artifact: nil, reason: reason))
                }
            }
            for group in samples.values {
                guard large || group.count > 1 else { continue }
                var byDigest = [String:[SpecialtyArtifact]]()
                for url in group {
                    try Task.checkCancellation()
                    guard handles != nil, !busy.contains(url.path), budget >= size else {
                        if budget < size { issues[home.path] = L("达到文件核验上限，部分文件未检查") }
                        if large { rows.append(.init(url: url,kind: .largeDocument,bytes: size,artifact: nil,reason: busy.contains(url.path) ? L("文件正在使用") : L("在用或未核实，保留"))) }
                        continue
                    }
                    budget -= size
                    guard let file = try? storage.specialtySnapshot(url,kind: .largeDocument,scanDigests: digests) else {
                        try Task.checkCancellation()
                        issues[url.path] = L("无法核对文件内容，已保留")
                        continue
                    }
                    byDigest[file.fingerprint, default: []].append(file)
                }
                for files in byDigest.values {
                    let comparison = compare
                        ? try DownloadAudit.compareGroup(files, root: home, issues: &issues, using: compareFiles)
                        : DownloadAudit.Comparison()
                    let keepers = Set(comparison.copies.values)
                    let snapshots = Dictionary(files.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
                    for var file in files {
                        let url = file.url
                        if let key = comparison.copies[url], let keeper = snapshots[key] {
                            let item = SpecialtyArtifact(url: url,kind: .duplicateDocument,identity: file.identity,parent: file.parent,
                                survivor: .init(url: key,identity: keeper.identity,root: home),
                                download: .init(root: home,keeper: key,extracted: false),fingerprint: file.fingerprint,bytes: file.bytes)
                            rows.append(.init(url: url,kind: item.kind,bytes: item.bytes,artifact: nil,
                                reason: DownloadAudit.duplicateReason(keeper: key,root: home),manualArtifact: item))
                        } else if large && !keepers.contains(url) {
                            if comparison.withheld.contains(url) || comparison.changed.contains(url) {
                                rows.append(.init(url: url, kind: .largeDocument, bytes: file.bytes,
                                                  artifact: nil, reason: L("无法核对文件内容，已保留")))
                            } else {
                                file.download = .init(root: home,keeper: nil,extracted: false)
                                rows.append(.init(url: url,kind: file.kind,bytes: file.bytes,artifact: nil,
                                    reason: L("仅按大小列出，请确认无需保留"),manualArtifact: file))
                            }
                        }
                    }
                }
            }
        }
        return rows.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
}
