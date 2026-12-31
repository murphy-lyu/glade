import Foundation

enum ScanCategory: String, CaseIterable, Identifiable, Sendable {
    // Declaration order drives the scope, scan progress and results together.
    case gradle, projects, archives, images
    case builds, caches, runtimes
    case downloads, desktop, duplicates, largeFiles

    var documents: Bool { self == .duplicates || self == .largeFiles }

    var userFolder: Bool { self == .downloads || self == .desktop }
    var id: Self { self }
    static let defaults: Set<Self> = [.builds, .gradle, .projects, .archives, .caches]
    static let key = "homeScanCategories"

    var title: String {
        switch self {
        case .builds: return L("Xcode 编译产物")
        case .projects: return L("项目构建与测试文件")
        case .gradle: return L("Gradle 构建缓存")
        case .duplicates: return L("重复文件")
        case .largeFiles: return L("大文件")
        case .downloads: return L("下载与安装文件")
        case .desktop: return L("桌面安装包与压缩包")
        case .archives: return L("Android 组件压缩包")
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
    var projects: [ProjectProducts] = []
    var plans: [CleanupPlan] = []
    var artifacts: [SpecialtyCandidate] = []
    var development: [DevelopmentCleanupItem] = []
    var notices: [ScanCategory: String] = [:]
    var gradleBusy = false
    var issuesByCategory: [ScanCategory: [String:String]] = [:]
    var discoveryIssues: [String:String] {
        issuesByCategory.values.reduce(into: [:]) { $0.merge($1) { first, _ in first } }
    }
    var partial: Bool { ScanCategory.allCases.contains(where: hasIssue) }

    func hasIssue(_ category: ScanCategory) -> Bool {
        notices[category] != nil || issuesByCategory[category]?.isEmpty == false ||
            (category == .projects && projects.contains { $0.incomplete || $0.gitCheckFailed })
    }
    var duplicateLargeCount = 0
    var systemBytes: Int64 {
        development.filter { $0.runtimeSelectable || ($0.kind == .androidImage && $0.canPreview && $0.androidRecoverySource != nil) }
            .compactMap(\.bytes).reduce(0,+)
    }
    var totalBytes: Int64 { eligibleBytes + systemBytes }
    var replacedCount = 0

    func plans(for category: ScanCategory) -> [CleanupPlan] {
        plans.filter { ($0.isXcode ? ScanCategory.builds : .gradle) == category }
    }

    func files(for category: ScanCategory) -> [SpecialtyCandidate] {
        artifacts.filter { row in
            if row.kind.document { return category == (row.kind == .duplicateDocument ? .duplicates : .largeFiles) }
            if row.kind.projectFile { return category == .projects }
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
                        review: [URL], largeMB: Int = 100, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        digests: ScanDigests? = nil, progress: @Sendable (Progress) async -> Void = { _ in }) async throws -> Self {
        var scan = Self()
        var status = Progress()
        var discovery: SpecialtyInspection.Discovery?
        let listings = ScanListings()
        var inventory: GitRepositoryInventory?
        for category in ScanCategory.allCases where scope.contains(category) {
            try Task.checkCancellation()
            status.active = category
            await progress(status)
            if review.isEmpty && inventory == nil && [.projects, .archives, .caches].contains(category) {
                inventory = WorkspaceDiscovery.scan(home: home, project: project, issues: &scan.issuesByCategory[category, default: [:]], listings: listings)
            }
            if category == .projects, let inventory {
                let handles = try? ProjectProducts.handles()
                var seen = Set<String>()
                for entry in inventory.repositories {
                    try Task.checkCancellation()
                    var row = try ProjectProducts.scan(entry.root, storage: storage, paths: handles,
                                                       sdk: home.appendingPathComponent("Library/Android/sdk"))
                    row.products.removeAll { !seen.insert($0.id).inserted }
                    if row.gitCheckFailed || row.incomplete || row.held > 0 || row.bytes + row.devices + row.evidence > 0 {
                        scan.projects.append(row)
                    }
                    scan.artifacts += row.products.map {
                        SpecialtyCandidate(url: $0.url, kind: $0.kind, bytes: $0.bytes, artifact: $0,
                                           reason: $0.kind.title)
                    }
                }
                scan.projects.sort { $0.bytes > $1.bytes }
                if handles == nil {
                    scan.notices[category] = L("部分目录或占用状态未能核实，未核实的内容已保留。")
                }
            } else if category.documents && review.isEmpty {
                if category == .duplicates || !scope.contains(.duplicates) {
                    let threshold = Int64(DocumentAudit.limits.contains(largeMB) ? largeMB : 100) * 1_000_000
                    var issues = [String:String]()
                    let documents = try DocumentAudit.scan(home: home, scope: scope, storage: storage, issues: &issues, threshold: threshold, listings: listings, digests: digests)
                    let known = Set(scan.artifacts.map(\.id))
                    scan.artifacts += documents.filter { !known.contains($0.id) }
                    for kind in scope where kind.documents { scan.issuesByCategory[kind] = issues }
                    scan.duplicateLargeCount = documents.filter { $0.kind == .duplicateDocument && $0.bytes >= threshold }.count
                }
            } else if category.userFolder && review.isEmpty {
                let root = home.appendingPathComponent(category == .desktop ? "Desktop" : "Downloads", isDirectory: true)
                var rows = try DownloadAudit.scan(root: root, storage: storage, issues: &scan.issuesByCategory[category, default: [:]], digests: digests)

                for index in rows.indices { rows[index].desktop = category == .desktop }
                scan.artifacts += rows
            } else if category == .archives || category == .caches {
                if discovery == nil {
                    discovery = review.isEmpty
                        ? SpecialtyInspection.discover(home: home, project: project,
                            archives: scope.contains(.archives), xcode: scope.contains(.caches), workspaceRoots: inventory?.repositories.map(\.root) ?? [])
                        : SpecialtyInspection.Discovery(paths: SpecialtyInspection.expand(review))
                }
                if let discovery {
                    let paths = discovery.paths.filter {
                        ($0.pathExtension.lowercased() == "zip") == (category == .archives)
                    }
                    for (path, reason) in discovery.issues {
                        scan.issuesByCategory[category, default: [:]][path] = reason
                    }
                    let seen = Set(scan.artifacts.map(\.id))
                    scan.artifacts += try await verify(paths.filter { !seen.contains($0.path) }, readOnly: !review.isEmpty)
                }
            } else if review.isEmpty, category == .gradle {
                var metadata = stat()
                if lstat(storage.source.path, &metadata) == 0 || errno != ENOENT {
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
                if let failed = items.first(where: { $0.path.isEmpty && $0.emptyResult != true && !$0.canPreview }) {
                    scan.notices[category] = failed.detail
                }
                // One foreground availability probe. Execution checks again for every batch.
                var checkedXcode = false
                for item in items where item.xcodePreview != nil {
                    try Task.checkCancellation()
                    do {
                        guard try checkedXcode || !storage.xcodeIsBusy() else {
                            scan.notices[.builds] = L("请先退出 Xcode 并结束命令行构建，再操作这一批。")
                            break
                        }
                        checkedXcode = true
                        let plan = try storage.previewXcode(at: URL(fileURLWithPath: item.path, isDirectory: true), inspected: item.xcodePreview)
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

struct CleanupReport: Codable, Sendable {
    struct Issue: Codable, Sendable {
        let path: String
        let bytes: Int64
        let failed: Bool
        let reason: String
    }
    var date = Date()
    var moved = 0
    var movedBytes: Int64 = 0
    var issues = [Issue]()
    var logFailed = false

    var summary: String {
        var parts = [L("已移到废纸篓 %@ 项 · %@", moved.formatted(), sizeText(movedBytes))]
        for failed in [false, true] {
            let items = issues.filter { $0.failed == failed }
            guard !items.isEmpty else { continue }
            let bytes = sizeText(items.reduce(Int64(0)) { $0 + $1.bytes })
            parts.append(failed ? L("失败 %@ 项 · %@", items.count.formatted(), bytes)
                               : L("跳过 %@ 项 · %@", items.count.formatted(), bytes))
        }
        if logFailed { parts.append(L("部分清理记录未能保存，请核对清理记录。")) }
        return parts.joined(separator: "  ")
    }
}

struct HomeBatch: Sendable {
    let plans: [CleanupPlan]
    let files: [SpecialtyArtifact]
    var count: Int { plans.reduce(files.count) { $0 + $1.entries.count } }
    var bytes: Int64 { plans.reduce(0) { $0 + $1.bytes } + files.reduce(0) { $0 + $1.bytes } }

    // A same-path result is evidence of replacement only when its file identity changed.
    // This comparison is informational and is never used to authorize a move.
    func identities(excluding issues: [CleanupReport.Issue] = []) -> [String: CleanupIdentity] {
        let excluded = Set(issues.map(\.path))
        var result = [String: CleanupIdentity]()
        for plan in plans {
            for entry in plan.entries {
                let path = plan.source.appendingPathComponent(entry.name).path
                if !excluded.contains(path) { result[path] = entry.identity }
            }
        }
        for item in files where !excluded.contains(item.id) { result[item.id] = item.identity }
        return result
    }

    // Each source keeps its own durable journal and runs its original execution guards.
    func move(using storage: CleanupStorage) -> (Int, String?) {
        let report = execute(using: storage)
        return (report.moved, report.issues.first?.reason)
    }

    func execute(using storage: CleanupStorage, stop: () -> Bool = { false }) -> CleanupReport {
        var result = CleanupReport()
        let store = storage.specialtyStore
        func record(_ url: URL, _ size: Int64, _ failed: Bool, _ reason: String) {
            result.issues.append(.init(path: url.path, bytes: size, failed: failed, reason: reason))
        }
        do {
            // Validate the whole selection before splitting it into independent journals.
            let paths = files.map(\.id) + plans.flatMap { plan in
                plan.entries.map { plan.source.appendingPathComponent($0.name).path }
            }
            let targets = Set(paths)
            var ancestors = Set<String>()
            for path in paths {
                var parent = (path as NSString).deletingLastPathComponent
                while !parent.isEmpty && parent != "/" && ancestors.insert(parent).inserted {
                    parent = (parent as NSString).deletingLastPathComponent
                }
            }
            guard targets.count == paths.count, targets.isDisjoint(with: ancestors) else {
                throw CleanupError(L("请重新扫描。"))
            }
            func covered(_ url: URL) -> Bool {
                var path = url.path
                while !path.isEmpty && path != "/" {
                    if targets.contains(path) { return true }
                    path = (path as NSString).deletingLastPathComponent
                }
                return false
            }
            for file in files {
                if file.kind.projectCopy && file.survivor.map({ covered($0.url) }) != false {
                    throw CleanupError(L("请保留解压目录或重复文件中的一份"))
                }
                guard let proof = file.download else { continue }
                if let keeper = proof.keeper, covered(keeper) {
                    throw CleanupError(L("请保留解压目录或重复文件中的一份"))
                }
                if proof.extracted {
                    let destination = DownloadArchive.destination(file.url)
                    if covered(destination) || ancestors.contains(destination.path) {
                        throw CleanupError(L("请保留解压目录或重复文件中的一份"))
                    }
                }
            }
        } catch {
            for item in files { record(item.url, item.bytes, false, error.localizedDescription) }
            for plan in plans {
                for entry in plan.entries {
                    record(plan.source.appendingPathComponent(entry.name), entry.identity.allocated, false, error.localizedDescription)
                }
            }
            do { try store.saveIssues(result) } catch { result.logFailed = true }
            return result
        }
        for plan in plans.flatMap(\.journalBatches) {
            if stop() {
                for entry in plan.entries {
                    record(plan.source.appendingPathComponent(entry.name), entry.identity.allocated, false, L("已停止，未处理"))
                }
                continue
            }
            do {
                let outcome = try storage.execute(plan)
                if outcome.resultWriteFailed == true { result.logFailed = true }
                let completed = Set(outcome.completedIndices ?? [])
                for (index, entry) in plan.entries.enumerated() {
                    if completed.contains(index), outcome.trashName != nil, outcome.note == nil {
                        result.moved += 1
                        result.movedBytes += entry.identity.allocated
                    } else {
                        let failed = completed.contains(index) || outcome.unexpectedIndex == index || outcome.unverifiedIndices?.contains(index) == true
                        record(plan.source.appendingPathComponent(entry.name), entry.identity.allocated, failed,
                               outcome.note ?? (failed ? L("请核对清理记录。") : L("缓存已变化或不符合清理条件")))
                    }
                }
            } catch {
                for entry in plan.entries {
                    record(plan.source.appendingPathComponent(entry.name), entry.identity.allocated, true, error.localizedDescription)
                }
            }
        }
        // Keep direct project moves separate from staged downloads. A rejected
        // source leaves a gap in the journal, without renumbering its siblings.
        for group in [files.filter { !$0.kind.projectFile }, files.filter { $0.kind.projectFile }] {
            for start in stride(from: 0, to: group.count, by: 24) {
                let chunk = Array(group[start...].prefix(24))
                if stop() {
                    for item in chunk { record(item.url, item.bytes, false, L("已停止，未处理")) }
                    continue
                }
                var rejected = Set<String>()
                do {
                    _ = try store.moveSpecialty(chunk, onIssue: { item, failed, reason in
                        rejected.insert(item.id)
                        record(item.url, item.bytes, failed, reason)
                    })
                    for item in chunk where !rejected.contains(item.id) {
                        result.moved += 1
                        result.movedBytes += item.bytes
                    }
                } catch {
                    for item in chunk where !rejected.contains(item.id) {
                        record(item.url, item.bytes, true, error.localizedDescription)
                    }
                }
            }
        }
        do { try store.saveIssues(result) } catch { result.logFailed = true }
        return result
    }
}

// Freeze the exact file plans and system targets shown in the confirmation.
struct HomeSelection: Sendable {
    let trash: HomeBatch
    let runtimes: [DevelopmentCleanupItem]
    let android: DevelopmentCleanupItem?

    var dependencies: [SpecialtyArtifact] { trash.files.filter { $0.kind.projectCopy } }
    var needsConfirmation: Bool { !dependencies.isEmpty || !documents.isEmpty || !systemItems.isEmpty }
    var documents: [SpecialtyArtifact] { trash.files.filter { $0.kind.document } }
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
