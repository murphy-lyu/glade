import Darwin
import Foundation

let fm = FileManager.default
let temporary = fm.temporaryDirectory.resolvingSymlinksInPath()
    .appendingPathComponent("glade-scheduled-check-\(UUID())", isDirectory: true)
try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
defer { try? fm.removeItem(at: temporary) }
let project = temporary.appendingPathComponent("Glade", isDirectory: true)
try fm.createDirectory(at: project, withIntermediateDirectories: false)
let firstFile = project.appendingPathComponent("first.bin")
try Data(repeating: 31, count: 32_768).write(to: firstFile)
try fm.linkItem(at: firstFile, to: project.appendingPathComponent("first.link"))
try fm.createSymbolicLink(at: project.appendingPathComponent("external"), withDestinationURL: temporary)
let first = try ScheduledCheckCore.projectCheck(roots: [project], previous: nil)
precondition(first.growth.count == 1 && first.growth[0].change == nil && !first.growth[0].partial)
var fileInfo = stat()
precondition(lstat(firstFile.path, &fileInfo) == 0)
precondition(first.growth[0].bytes >= fileInfo.st_blocks * 512)
precondition(first.growth[0].bytes < fileInfo.st_blocks * 1024)

let invalid = ScheduledCheckSnapshot(checkedAt: .now, measurements: first.measurements,
    previous: first.measurements.mapValues { .init(bytes: .min, identity: $0.identity, partial: false) })
precondition(invalid.growth[0].change == nil)
print("PASS: damaged historical sizes excluded from growth")
let growthFile = project.appendingPathComponent("growth.bin")
try Data(repeating: 29, count: 65_536).write(to: growthFile)
let next = try ScheduledCheckCore.projectCheck(roots: [project], previous: first)
precondition(next.growth.count == 1 && (next.growth[0].change ?? 0) >= 65_536)
precondition(next.previousCheckedAt == first.checkedAt && !next.limited)
let partial = try ScheduledCheckCore.projectCheck(roots: [project], previous: next, entryLimit: 1)
precondition(partial.growth[0].partial && partial.growth[0].change == nil)
let anotherProject = temporary.appendingPathComponent("Another", isDirectory: true)
try fm.createDirectory(at: anotherProject, withIntermediateDirectories: false)
let budget = try ScheduledCheckCore.projectCheck(roots: [project, anotherProject], previous: next, checkEntryLimit: 1)
precondition(budget.limited && budget.growth.count == 1 && budget.growth[0].partial && budget.growth[0].change == nil)
let afterPartial = try ScheduledCheckCore.projectCheck(roots: [project], previous: partial)
precondition(afterPartial.growth[0].change == nil)
try fm.moveItem(at: project, to: temporary.appendingPathComponent("old"))
let missing = try ScheduledCheckCore.projectCheck(roots: [project], previous: next)
precondition(missing.growth.isEmpty && missing.limited)
try fm.createDirectory(at: project, withIntermediateDirectories: false)
let replacement = try ScheduledCheckCore.projectCheck(roots: [project], previous: next)
precondition(replacement.growth[0].change == nil)

func plan(device: dev_t, inodes: [ino_t], changed: Int = 0) -> CleanupPlan {
    var info = stat()
    info.st_dev = device
    info.st_ino = 800
    let directory = CleanupIdentity(info)
    let items = inodes.map { inode in
        info.st_ino = inode
        info.st_size = 200_000_000
        info.st_blocks = 400_000
        info.st_ctimespec.tv_sec = changed
        return CleanupEntry(name: String(inode), identity: CleanupIdentity(info))
    }
    return CleanupPlan(id: UUID(), created: .now, source: project, directory: directory,
                       entries: items, eligibleCount: items.count)
}

let config = ScheduledCheckConfiguration(enabled: true)
let base = plan(device: 2, inodes: [1, 2, 3, 4, 5])
let notThisDisk = plan(device: 9, inodes: [9, 10, 11, 12, 13, 14])
let tooSmall = plan(device: 2, inodes: [7, 8])
let noPressure = try ScheduledCheckCore.pressureProbe(configuration: config, capacity: 1000, available: 101,
                                                     volumeDevice: 2) { fatalError("No expensive check on the high side of the threshold") }
precondition(noPressure == nil)
let disabled = try ScheduledCheckCore.pressureProbe(configuration: .init(), capacity: 1000, available: 10,
                                                   volumeDevice: 2) { fatalError("The disabled schedule must not look for candidates") }
precondition(disabled == nil)
let noCandidate = try ScheduledCheckCore.pressureProbe(configuration: config, capacity: 1000, available: 50,
                                                      volumeDevice: 2) { [tooSmall, notThisDisk] }
precondition(noCandidate == nil)
func suggestion(_ plans: [CleanupPlan]) throws -> ScheduledCleanupSuggestion {
    try ScheduledCheckCore.pressureProbe(configuration: config, capacity: 1000, available: 100,
                                         volumeDevice: 2) { plans }!
}
let secondSource = CleanupPlan(id: UUID(), created: .now, source: project.appendingPathComponent("more"),
                               directory: tooSmall.directory, entries: tooSmall.entries, eligibleCount: 2)
let aggregate = try suggestion([tooSmall, secondSource, tooSmall])
precondition(aggregate.bytes == 2 * tooSmall.bytes)
let firstNotice = try suggestion([notThisDisk, tooSmall, base])
precondition(firstNotice.bytes == base.bytes && firstNotice.availableBytes == 100)
precondition(firstNotice.title == base.title)
precondition(ScheduledCheckCore.shouldRemind(firstNotice, previousSignature: nil))
let restored = try suggestion([plan(device: 2, inodes: [5, 4, 3, 2, 1], changed: 200)])
precondition(restored.signature == firstNotice.signature)
let minorChange = try suggestion([plan(device: 2, inodes: [5, 4, 3, 2, 20])])
precondition(!ScheduledCheckCore.shouldRemind(minorChange, previousSignature: firstNotice.signature))
let growthChange = try suggestion([plan(device: 2, inodes: [1, 2, 3, 4, 5, 6, 7])])
precondition(ScheduledCheckCore.shouldRemind(growthChange, previousSignature: firstNotice.signature))

let candidateFile = project.appendingPathComponent("build-output")
let stagedFile = temporary.appendingPathComponent("staged-output")
try Data(repeating: 42, count: 16_384).write(to: candidateFile)
func liveFileSuggestion() throws -> ScheduledCleanupSuggestion {
    var directoryInfo = stat()
    var entryInfo = stat()
    precondition(lstat(project.path, &directoryInfo) == 0 && lstat(candidateFile.path, &entryInfo) == 0)
    let plan = CleanupPlan(id: UUID(), created: .now, source: project, directory: CleanupIdentity(directoryInfo),
                           entries: [CleanupEntry(name: candidateFile.lastPathComponent, identity: CleanupIdentity(entryInfo))],
                           eligibleCount: 1)
    return try ScheduledCheckCore.pressureProbe(configuration: .init(enabled: true, minimumBytes: 1), capacity: 1000,
                                                 available: 100, volumeDevice: directoryInfo.st_dev) { [plan] }!
}
let beforeRoundTrip = try liveFileSuggestion()
try fm.moveItem(at: candidateFile, to: stagedFile)
try fm.moveItem(at: stagedFile, to: candidateFile)
let afterRoundTrip = try liveFileSuggestion()
precondition(beforeRoundTrip.signature == afterRoundTrip.signature)

var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(secondsFromGMT: 0)!
let january = utc.date(from: DateComponents(year: 2024, month: 1, day: 31))!
let leapDay = utc.date(from: DateComponents(year: 2024, month: 2, day: 29))!
precondition(CheckCadence.monthly.nextCheck(after: january, calendar: utc) == leapDay)
print("PASS: project growth, symlink and hard-link handling, incomplete/replaced projects, disk pressure, actual batch limits, and reminder deduplication")

let paths = CommandLine.arguments.dropFirst()
if !paths.isEmpty {
    let roots = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
    let live = try ScheduledCheckCore.projectCheck(roots: roots, previous: nil)
    precondition(live.growth.count == roots.count && !live.limited && live.growth.allSatisfy { !$0.partial })
    for item in live.growth { print("COMPLETE:", item.name, item.bytes, "allocated bytes") }
}

precondition(GitRepositoryInventory.searchLocations.contains("Documents/Projects"))
precondition(Set(GitRepositoryInventory.backgroundLocations) == ["Developer","Projects","IdeaProjects"])
print("PASS: no scheduled access to protected folders")
