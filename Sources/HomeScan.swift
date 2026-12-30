import Foundation

enum ScanCategory: String, CaseIterable, Identifiable, Sendable {
    case builds, gradle, downloads, archives, caches, runtimes, images, desktop
    var userFolder: Bool { self == .downloads || self == .desktop }
    var id: Self { self }
    static let defaults: Set<Self> = [.builds, .gradle, .archives, .caches]
    static let key = "homeScanCategories"

    var title: String {
        switch self {
        case .builds: return L("Xcode 编译产物")
        case .gradle: return L("Gradle 构建缓存")
        case .downloads: return L("下载与安装文件")
        case .desktop: return L("桌面安装包与压缩包")
        case .archives: return L("开发工具下载包")
        case .caches: return L("Xcode 编译缓存")
        case .runtimes: return DevelopmentCleanupKind.appleRuntime.title
        case .images: return DevelopmentCleanupKind.androidImage.title
        }
    }

    var developmentKind: DevelopmentCleanupKind? {
        switch self {
        case .builds: return .xcodeBuild
        case .runtimes: return .appleRuntime
        case .images: return .androidImage
        default: return nil
        }
    }
}

struct HomeScan: Sendable {
    var plans: [CleanupPlan] = []
    var artifacts: [SpecialtyCandidate] = []
    var development: [DevelopmentCleanupItem] = []
    var notices: [ScanCategory: String] = [:]
    var gradleBusy = false
    var discoveryIssues: [String: String] = [:]

    func plans(for category: ScanCategory) -> [CleanupPlan] {
        plans.filter { ($0.isXcode ? ScanCategory.builds : .gradle) == category }
    }

    func files(for category: ScanCategory) -> [SpecialtyCandidate] {
        artifacts.filter { row in
            if row.kind.isDownload { return category == (row.desktop ? .desktop : .downloads) }
            return category == (row.kind == .xcodeCache ? .caches : .archives)
        }
    }

    func ids(for category: ScanCategory) -> Set<String> {
        Set(plans(for: category).map { $0.source.path } + files(for: category).compactMap { $0.selectable?.id })
    }

    func eligible(_ category: ScanCategory) -> Int64 {
        let bytes = plans(for: category).reduce(Int64(0)) { $0 + ($1.eligibleBytes ?? $1.bytes) }
        return bytes + files(for: category).reduce(0) { $0 + ($1.selectable?.bytes ?? 0) }
    }

    var eligibleBytes: Int64 { ScanCategory.allCases.reduce(0) { $0 + eligible($1) } }
    var recommended: Set<String> { ids(for: .gradle).union(ids(for: .builds)).union(ids(for: .caches)).union(artifacts.filter(\.recommended).compactMap { $0.artifact?.id }) }

    // Pick a different survivor without allowing the whole duplicate group into a batch.
    mutating func retainDownload(_ url: URL) -> Set<String> {
        guard let chosen = artifacts.first(where: { $0.url == url })?.artifact,
              let proof = chosen.download, let old = proof.keeper,
              artifacts.contains(where: { $0.url == old && $0.retainedCopy?.fingerprint == chosen.fingerprint }) else { return [] }
        var changed = Set<String>()
        for i in artifacts.indices where artifacts[i].url == old || artifacts[i].artifact?.download?.keeper == old {
            let row = artifacts[i]
            guard var item = row.artifact ?? row.retainedCopy else { continue }
            changed.insert(row.id)
            let retain = row.url == url
            item.download = retain ? nil : DownloadProof(root: proof.root, keeper: url, extracted: false)
            artifacts[i] = SpecialtyCandidate(url: row.url, kind: row.kind, bytes: row.bytes,
                artifact: retain ? nil : item,
                reason: retain ? L("保留副本，避免同时移除") : DownloadAudit.duplicateReason(keeper: url, root: proof.root),
                retainedCopy: retain ? item : nil, desktop: row.desktop)
        }
        return changed
    }

    func batch(_ selection: Set<String>) -> HomeBatch {
        HomeBatch(plans: plans.filter { selection.contains($0.source.path) },
                  files: artifacts.compactMap(\.selectable).filter { selection.contains($0.id) })
    }

    struct Progress: Sendable {
        var active: ScanCategory?
        var completed: Set<ScanCategory> = []
        var snapshot = HomeScan()
    }

    static func inspect(_ scope: Set<ScanCategory>, storage: CleanupStorage, project: URL?,
                        review: [URL], home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        progress: @Sendable (Progress) async -> Void = { _ in }) async throws -> Self {
        var scan = Self()
        var status = Progress()
        var discovery: SpecialtyInspection.Discovery?
        for category in ScanCategory.allCases where scope.contains(category) {
            try Task.checkCancellation()
            status.active = category
            await progress(status)
            if category.userFolder && review.isEmpty {
                let root = home.appendingPathComponent(category == .desktop ? "Desktop" : "Downloads", isDirectory: true)
                var rows = try DownloadAudit.scan(root: root, storage: storage, issues: &scan.discoveryIssues)
                if rows.isEmpty, let issue = scan.discoveryIssues[root.path] { scan.notices[category] = issue }
                for index in rows.indices { rows[index].desktop = category == .desktop }
                scan.artifacts += rows
            } else if category == .archives || category == .caches {
                if discovery == nil {
                    discovery = review.isEmpty
                        ? SpecialtyInspection.discover(home: home, project: project,
                            archives: scope.contains(.archives), xcode: scope.contains(.caches))
                        : SpecialtyInspection.Discovery(paths: SpecialtyInspection.expand(review))
                }
                if let discovery {
                    let paths = discovery.paths.filter {
                        ($0.pathExtension.lowercased() == "zip") == (category == .archives)
                    }
                    scan.discoveryIssues.merge(discovery.issues) { existing, _ in existing }
                    let seen = Set(scan.artifacts.map(\.id))
                    scan.artifacts += try await verify(paths.filter { !seen.contains($0.path) }, readOnly: !review.isEmpty)
                }
            } else if review.isEmpty, category == .gradle {
                if FileManager.default.fileExists(atPath: storage.source.path) {
                    do {
                        let plan = try storage.preview()
                        if !plan.entries.isEmpty { scan.plans.append(plan) }
                    } catch is GradleCacheBusy {
                        scan.gradleBusy = true
                        scan.notices[.gradle] = GradleCacheBusy().localizedDescription
                    } catch { scan.notices[.gradle] = error.localizedDescription }
                }
            } else if review.isEmpty, let kind = category.developmentKind {
                let items = try await DevelopmentCleanupInventory.scan(home: home, kinds: [kind])
                scan.development += items
                for item in items where item.xcodePreview != nil {
                    try Task.checkCancellation()
                    do {
                        guard try !storage.xcodeIsBusy() else {
                            scan.notices[.builds] = L("请先退出 Xcode 并结束命令行构建，再操作这一批。")
                            break
                        }
                        let plan = try storage.previewXcode(at: URL(fileURLWithPath: item.path, isDirectory: true))
                        if !plan.entries.isEmpty { scan.plans.append(plan) }
                    } catch { scan.notices[.builds] = error.localizedDescription }
                }
            }
            try Task.checkCancellation()
            status.completed.insert(category)
            status.snapshot = scan
        }
        status.active = nil
        await progress(status)
        return scan
    }

    private static func verify(_ urls: [URL], readOnly: Bool) async throws -> [SpecialtyCandidate] {
        var rows: [SpecialtyCandidate] = []
        var seen = Set<String>()
        let paths = urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
        await withTaskGroup(of: SpecialtyCandidate?.self) { group in
            var pending = paths.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let path = pending.next() else { return }
                group.addTask { await SpecialtyInspection.candidate(at: path, readOnly: readOnly) }
            }
            enqueue()
            enqueue()
            for await row in group {
                if let row { rows.append(row) }
                enqueue()
            }
        }
        try Task.checkCancellation()
        return rows.sorted { $0.id < $1.id }
    }
}

struct HomeBatch: Sendable {
    let plans: [CleanupPlan]
    let files: [SpecialtyArtifact]
    var count: Int { plans.reduce(files.count) { $0 + $1.entries.count } }
    var bytes: Int64 { plans.reduce(0) { $0 + $1.bytes } + files.reduce(0) { $0 + $1.bytes } }

    // Each source keeps its own durable journal and runs its original execution guards.
    func move(using storage: CleanupStorage) -> (Int, String?) {
        var moved = 0
        do {
            // Do not move a file that is the only evidence for another selection.
            for file in files {
                guard let proof = file.download else { continue }
                let conflicts = files.contains { other in
                    if other.id == file.id { return false }
                    if other.id == proof.keeper?.path { return true }
                    return proof.extracted && other.id.hasPrefix(DownloadArchive.destination(file.url).path + "/")
                }
                if conflicts { throw CleanupError(L("请保留解压目录或重复文件中的一份")) }
            }
            for plan in plans {
                let outcome = try storage.execute(plan)
                if let note = outcome.note { return (moved, note) }
                moved += outcome.done
                if outcome.unexpected > 0 || outcome.skipped > 0 {
                    return (moved, L("部分文件已变化，请核对清理记录。"))
                }
            }
            for start in stride(from: 0, to: files.count, by: 24) {
                let chunk = Array(files[start...].prefix(24))
                _ = try storage.specialtyStore.moveSpecialty(chunk)
                moved += chunk.count
            }
            return (moved, nil)
        } catch { return (moved, error.localizedDescription) }
    }
}

// Freeze the exact file plans and system targets shown in the confirmation.
struct HomeSelection: Sendable {
    let trash: HomeBatch
    let runtimes: [DevelopmentCleanupItem]
    let android: DevelopmentCleanupItem?

    var systemItems: [DevelopmentCleanupItem] { runtimes + (android.map { [$0] } ?? []) }
    var systemBytes: Int64 { systemItems.compactMap(\.bytes).reduce(0, +) }
    var count: Int { trash.count + systemItems.count }
    var bytes: Int64 { trash.bytes + systemBytes }
    var mixed: Bool { [trash.count > 0, !runtimes.isEmpty, android != nil].filter { $0 }.count > 1 }

    func matches(_ other: Self) -> Bool {
        trash.plans == other.trash.plans && trash.files == other.trash.files &&
        systemItems.count == other.systemItems.count && zip(systemItems, other.systemItems).allSatisfy {
            $0.id == $1.id && $0.appleRuntime == $1.appleRuntime && $0.simulatorCount == $1.simulatorCount &&
            $0.bytes == $1.bytes && $0.androidPackage == $1.androidPackage && $0.androidDirectory == $1.androidDirectory
        }
    }
}
