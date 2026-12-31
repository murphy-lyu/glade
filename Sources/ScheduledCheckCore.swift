import CryptoKit
import Darwin
import Foundation

enum CheckCadence: Int, CaseIterable, Codable, Sendable {
    case daily = 1
    case threeDays = 3
    case weekly = 7
    case monthly = 30

    func nextCheck(after date: Date, calendar: Calendar = .current) -> Date {
        let component: Calendar.Component = self == .monthly ? .month : .day
        return calendar.date(byAdding: component, value: self == .monthly ? 1 : rawValue, to: date)
            ?? date.addingTimeInterval(Double(rawValue) * 86_400)
    }
}

struct ScheduledCheckConfiguration: Codable, Sendable, Equatable {
    var enabled = false
    var cadence: CheckCadence = .weekly
    var freePercent = 10
    var minimumBytes: Int64 = 500_000_000
}

struct ScheduledProjectGrowth: Identifiable, Sendable {
    let id: String
    let name: String
    let bytes: Int64
    let change: Int64?
    let partial: Bool
}

struct ScheduledCleanupSuggestion: Sendable {
    let bytes: Int64
    let availableBytes: Int64
    let signature: String
    var title: String = ""
}

struct ScheduledCheckSnapshot: Codable, Sendable {
    struct Measurement: Codable, Sendable {
        let bytes: Int64
        let identity: String
        let partial: Bool
    }

    let checkedAt: Date
    let measurements: [String: Measurement]
    let previous: [String: Measurement]
    var limited = false
    var previousCheckedAt: Date? = nil

    var growth: [ScheduledProjectGrowth] {
        measurements.map { path, current in
            let change = previous[path].flatMap { earlier in
                current.bytes >= 0 && earlier.bytes >= 0 && current.identity == earlier.identity && !current.partial && !earlier.partial
                    ? current.bytes - earlier.bytes : nil
            }
            return ScheduledProjectGrowth(id: path, name: URL(fileURLWithPath: path).lastPathComponent,
                                          bytes: max(0, current.bytes), change: change, partial: current.partial || current.bytes < 0)
        }.sorted {
            let first = $0.change ?? 0
            let second = $1.change ?? 0
            if first != second { return first > second }
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.id < $1.id
        }
    }
}

enum ScheduledCheckCore {
    private static let projectLimit = 20
    private static let entriesPerProject = 600_000
    private static let entriesPerCheck = 3_000_000

    static func projectCheck(previous: ScheduledCheckSnapshot?, now: Date = .now) throws -> ScheduledCheckSnapshot {
        // A timer or wake event must not initiate a Documents permission prompt.
        let inventory = GitRepositoryInventory.scan(projectRoot: nil, locations: GitRepositoryInventory.backgroundLocations)
        return try projectCheck(roots: inventory.repositories.map(\.root), previous: previous, now: now,
                                inventoryLimited: inventory.limited)
    }

    static func projectCheck(roots: [URL], previous: ScheduledCheckSnapshot?, now: Date = .now,
                             entryLimit: Int = entriesPerProject, inventoryLimited: Bool = false,
                             checkEntryLimit: Int = entriesPerCheck) throws -> ScheduledCheckSnapshot {
        var measurements: [String: ScheduledCheckSnapshot.Measurement] = [:]
        var remaining = checkEntryLimit
        for root in roots.prefix(projectLimit) {
            try Task.checkCancellation()
            guard remaining > 0 else { break }
            measurements[root.path] = try measure(root, limit: entryLimit, remaining: &remaining)
        }
        let limited = inventoryLimited || roots.count > projectLimit || measurements.count < roots.prefix(projectLimit).count
        return ScheduledCheckSnapshot(checkedAt: now, measurements: measurements, previous: previous?.measurements ?? [:],
                                      limited: limited, previousCheckedAt: previous?.checkedAt)
    }

    private static func measure(_ root: URL, limit: Int, remaining: inout Int) throws -> ScheduledCheckSnapshot.Measurement? {
        var original = stat()
        guard root.path == root.resolvingSymlinksInPath().path,
              lstat(root.path, &original) == 0, original.st_mode & S_IFMT == S_IFDIR,
              original.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }

        var partial = false
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [], options: [],
                                                           errorHandler: { _, _ in partial = true; return true }) else { return nil }
        var bytes = original.st_blocks * 512
        var hardLinks = Set<ino_t>()
        for (index, element) in entries.enumerated() {
            try Task.checkCancellation()
            guard index < limit, remaining > 0 else { partial = true; break }
            remaining -= 1
            guard let child = element as? URL else { partial = true; continue }
            var info = stat()
            guard lstat(child.path, &info) == 0 else { partial = true; entries.skipDescendants(); continue }
            guard info.st_dev == original.st_dev else { entries.skipDescendants(); continue }
            guard info.st_flags & UInt32(SF_DATALESS) == 0 else { partial = true; entries.skipDescendants(); continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                bytes += info.st_blocks * 512
            case S_IFREG:
                if info.st_nlink == 1 || hardLinks.insert(info.st_ino).inserted { bytes += info.st_blocks * 512 }
            default:
                // Symlinks and special files are outside the measurement on every pass.
                entries.skipDescendants()
            }
        }
        var current = stat()
        guard lstat(root.path, &current) == 0, projectIdentity(current) == projectIdentity(original) else { return nil }
        return .init(bytes: bytes, identity: projectIdentity(original), partial: partial)
    }

    private static func projectIdentity(_ info: stat) -> String {
        "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    }

    static func pressureProbe(configuration: ScheduledCheckConfiguration) throws -> ScheduledCleanupSuggestion? {
        let dataVolume = "/System/Volumes/Data"
        var volume = stat()
        guard stat(dataVolume, &volume) == 0, volume.st_mode & S_IFMT == S_IFDIR else { return nil }
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: dataVolume)
        let capacity = (attributes[.systemSize] as? NSNumber)?.int64Value ?? 0
        let available = (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? -1
        return try pressureProbe(configuration: configuration, capacity: capacity, available: available,
                                 volumeDevice: volume.st_dev) {
            try cleanupPlans()
        }
    }

    static func pressureProbe(configuration: ScheduledCheckConfiguration, capacity: Int64, available: Int64,
                              volumeDevice: dev_t, plans: () throws -> [CleanupPlan]) throws -> ScheduledCleanupSuggestion? {
        guard configuration.enabled, capacity > 0, available >= 0, available <= capacity,
              (1...100).contains(configuration.freePercent), configuration.minimumBytes > 0,
              Double(available) / Double(capacity) <= Double(configuration.freePercent) / 100 else { return nil }
        // One frozen inventory per source. Do not count a repeated preview twice.
        var sources = [String: CleanupPlan]()
        for plan in try plans() where plan.directory.device == volumeDevice && !plan.entries.isEmpty {
            if (sources[plan.source.path]?.bytes ?? 0) < plan.bytes { sources[plan.source.path] = plan }
        }
        let ordered = sources.values.sorted { $0.source.path < $1.source.path }
        let total = ordered.reduce(Int64(0)) { $0 + $1.bytes }
        guard let plan = ordered.first, total >= configuration.minimumBytes else { return nil }
        let digest = digest(String(volumeDevice) + ":" + ordered.map { $0.source.path }.joined(separator: "\0"))
        let entries = ordered.flatMap(\.entries).map { entry in
            let value = entry.identity
            // ctime changes during Trash moves and restoration; the file itself need not have changed.
            return Self.digest("\(value.device):\(value.inode):\(value.size):\(value.modified):\(value.modifiedNS)")
        }.sorted()
        let signature = ([digest, String(total)] + entries.prefix(512)).joined(separator: "|")
        return ScheduledCleanupSuggestion(bytes: total, availableBytes: available, signature: signature, title: ordered.count == 1 ? plan.title : L("构建缓存与编译产物"))
    }

    static func shouldRemind(_ suggestion: ScheduledCleanupSuggestion, previousSignature: String?) -> Bool {
        guard let previousSignature else { return true }
        let current = suggestion.signature.split(separator: "|")
        let previous = previousSignature.split(separator: "|")
        guard current.count > 2, previous.count > 2, current[0] == previous[0],
              let priorBytes = Int64(previous[1]), priorBytes > 0 else {
            return suggestion.signature != previousSignature
        }
        let currentFiles = Set(current.dropFirst(2))
        let previousFiles = Set(previous.dropFirst(2))
        let common = currentFiles.intersection(previousFiles).count
        // Reordering or replacing a few entries does not justify another reminder.
        return common * 5 < max(currentFiles.count, previousFiles.count) * 4
            || abs(suggestion.bytes - priorBytes) > priorBytes / 5
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func cleanupPlans() throws -> [CleanupPlan] {
        try Task.checkCancellation()
        let storage = CleanupStorage.personal
        var plans = [CleanupPlan]()
        // The overview scans the configured Gradle Home, but only its default cache can be moved.
        let configuredGradleHome = ProcessInfo.processInfo.environment["GRADLE_USER_HOME"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0).standardizedFileURL : nil
        }
        let defaultHome = storage.source.deletingLastPathComponent().deletingLastPathComponent()
        if configuredGradleHome == nil || configuredGradleHome?.path == defaultHome.path {
            if let gradle = try? storage.preview() { plans.append(gradle) }
        }
        try Task.checkCancellation()
        let workspaceRoots = GitRepositoryInventory.backgroundLocations.map {
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent($0, isDirectory: true)
        }
        guard (try? storage.xcodeIsBusy()) == false,
              let root = storage.xcodeRoot,
              let findings = try? XcodeBuildArtifacts.scan(root: root, workspaceRoots: workspaceRoots) else { return plans }
        let candidates = findings.filter { $0.canPreview }.sorted {
            ($0.bytes ?? 0) == ($1.bytes ?? 0) ? $0.path < $1.path : ($0.bytes ?? 0) > ($1.bytes ?? 0)
        }
        // The normal preview re-verifies identity, eligible file types and actual batch size.
        // Limit re-verification to the two largest plausible Xcode targets.
        for item in candidates.prefix(2) {
            try Task.checkCancellation()
            guard (try? storage.xcodeIsBusy()) == false else { break }
            if let plan = try? storage.previewXcode(at: URL(fileURLWithPath: item.path, isDirectory: true), workspaceRoots: workspaceRoots, inspected: item.xcodePreview) {
                plans.append(plan)
            }
        }
        if (try? storage.xcodeIsBusy()) != false { plans.removeAll(where: \.isXcode) }
        try Task.checkCancellation()
        return plans
    }
}
