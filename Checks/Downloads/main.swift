import Foundation
import Darwin

let fm = FileManager.default
let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("GladeDownloads-\(UUID())", isDirectory: true)
let input = root.appendingPathComponent("Downloads", isDirectory: true)
let trash = root.appendingPathComponent("Trash")
let store = CleanupStorage(source: input, trash: trash, journal: root.appendingPathComponent("Support/Glade/Journal"), usesSystemTrash:false).specialtyStore
defer { try? fm.removeItem(at: root) }
for folder in [input,trash,root.appendingPathComponent("Support"),input.appendingPathComponent("Example"),input.appendingPathComponent("Repo/.git")] {
    try fm.createDirectory(at: folder, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
}
@discardableResult func write(_ name:String,_ value:UInt8) throws -> URL {
    let url = input.appendingPathComponent(name)
    try Data(repeating:value,count:16384).write(to:url)
    return url
}
let old = try write("Tool-1.2.pkg",1)
try write("Tool-1.10.pkg",2)
let first = try write("Installer.pkg",3)
let second = try write("Installer (1).pkg",3)
try write("Test-1.2.apk",4)
try write("Test-2.0.apk",5)
try write("Test.ipa",6)
try write("Repo/ignore.apk",7)
try write("release.aab",8)
try write("Old.dmg",9)
try write("Busy.pkg",10)
try write("Busy.pkg.part",11)
try write("release.apk",21)
try write("release.apk.part",22)
try write("Backup.zip",12)
try write("Wrong.zip",13)
let txt = try write("Example/data.txt",14)
let hard = try write("Shared.pkg",15)
try fm.linkItem(at:hard,to:input.appendingPathComponent("Linked.pkg"))
try fm.createSymbolicLink(at:input.appendingPathComponent("Link.pkg"),withDestinationURL:old)
let zipProcess = Process()
zipProcess.executableURL = URL(fileURLWithPath:"/usr/bin/zip")
zipProcess.currentDirectoryURL = input
zipProcess.arguments = ["-q","Example.zip","Example/data.txt"]
try zipProcess.run()
zipProcess.waitUntilExit()
precondition(zipProcess.terminationStatus == 0)
var issues:[String:String] = [:]
let recent = try DownloadAudit.scan(root:input,storage:store,issues:&issues)
precondition(issues.isEmpty && !recent.isEmpty && recent.allSatisfy { $0.artifact == nil })
precondition(recent.contains { $0.url == old && $0.manualArtifact != nil })
precondition(recent.first { $0.url.lastPathComponent == "release.apk" }?.selectable == nil)
let list = try DownloadAudit.scan(root:input,storage:store,now:Date(timeIntervalSinceNow:86400*10),issues:&issues)
let rows = Dictionary(uniqueKeysWithValues:list.map { ($0.url.lastPathComponent,$0) })
for row in list { print(row.url.lastPathComponent,row.reason,row.artifact != nil) }
fflush(stdout)
precondition(rows["Link.pkg"] == nil && rows["Shared.pkg"] == nil && rows["ignore.apk"] == nil)
precondition(rows["Tool-1.2.pkg"]!.reason.contains("1.10") && rows["Test-1.2.apk"]!.reason.contains("2.0"))
precondition(rows["Old.dmg"]?.artifact != nil && rows["Test.ipa"]?.kind == .testPackage)
precondition(rows["release.aab"]?.artifact == nil && rows["Busy.pkg"]?.artifact == nil && rows["Wrong.zip"]?.artifact == nil)
let manualArchive = rows["Wrong.zip"]!.manualArtifact!
let manualRelease = rows["release.aab"]!.manualArtifact!
precondition(DownloadAudit.validate(manualArchive) && DownloadAudit.validate(manualRelease))
precondition(rows["Busy.pkg"]?.selectable == nil)
let extracted = rows["Example.zip"]!.artifact!
let copies = list.filter(\.recommended)
precondition(copies.count == 1)
let copy = copies[0].artifact!
precondition(copy.url == second)
let original = first
var report = HomeScan()
report.artifacts = list
precondition(report.recommended == [copy.id] && report.batch(report.recommended).bytes == copy.bytes)
let switched = report.retainDownload(copy.url)
precondition(switched == [original.path,copy.id] && report.recommended.isEmpty)
precondition(!report.ids(for: .downloads).contains(copy.id) && report.ids(for: .downloads).contains(original.path))
precondition(report.ids(for: .archives).isEmpty)
let installer = rows["Tool-1.2.pkg"]!.artifact!
func blocked(_ item:SpecialtyArtifact) {
    do { _ = try store.moveSpecialty([item]); fatalError("unexpected move") }
    catch { precondition(fm.fileExists(atPath:item.id)) }
}
let busyManual = open(manualRelease.id, O_RDONLY)
precondition(busyManual >= 0)
blocked(manualRelease)
close(busyManual)
let manualBatch = try store.moveSpecialty([manualArchive, manualRelease])
let restoredManual = try store.restoreSpecialty(manualBatch)
precondition(restoredManual == 2 && fm.fileExists(atPath:manualRelease.id) && fm.fileExists(atPath:manualArchive.id))
print("PASS: manual archive, release package, partial download, occupancy and restore")
let openFD = open(old.path,O_RDONLY)
precondition(openFD >= 0)
blocked(installer)
close(openFD)
var archiveChecks = 0
let changedExtract = try? store.moveSpecialty([extracted], busy: { _ in
    archiveChecks += 1
    if archiveChecks == 2 { try Data(repeating: 77, count: 16384).write(to: txt, options: .atomic) }
    return false
})
let archiveProtected = changedExtract == nil && fm.fileExists(atPath: extracted.id)
print("late extraction change protected", archiveProtected)
precondition(archiveChecks == 2 && archiveProtected)
try Data("changed".utf8).write(to:txt)
blocked(extracted)
let batch = try store.moveSpecialty([copy,installer])
precondition(fm.fileExists(atPath:original.path) && !fm.fileExists(atPath:copy.id))
try Data("conflict".utf8).write(to:old)
let restored = try store.restoreSpecialty(batch)
precondition(restored == 1)
let untouched = try String(contentsOf:old,encoding:.utf8)
precondition(untouched == "conflict")
try fm.removeItem(at:old)
let again = try store.restoreSpecialty(batch)
precondition(again == 1)
let originalBytes = try Data(contentsOf:old)
precondition(originalBytes == Data(repeating:1,count:16384))
let fresh = try DownloadAudit.scan(root:input,storage:store,now:Date(timeIntervalSinceNow:86400*10),issues:&issues)
let duplicate = fresh.first(where: \.recommended)!.artifact!
var keeperProbes = 0
let lateKeeper = try? store.moveSpecialty([duplicate], busy: { _ in
    keeperProbes += 1
    if keeperProbes == 2 { try fm.removeItem(at: duplicate.download!.keeper!) }
    return false
})
let keptAfterProbe = fm.fileExists(atPath: duplicate.id)
print("last copy preserved after occupancy probe", keptAfterProbe)
precondition(keeperProbes == 2 && lateKeeper == nil && keptAfterProbe)
blocked(duplicate)
try write("Tool-1.2.pkg",88)
blocked(installer)
print("PASS: download scope, age, links, protected packages, versions, duplicate keeper, extraction, in-use block, conflict and restore")
let grouped = try write("app-release-unsigned.apk", 71)
let shared = try write("World.apk", 72)
let groupedZip = try write("Group.zip", 73)
let groupedOld = try write("Old.apk", 74)
for file in [grouped, groupedZip, groupedOld] { precondition(chmod(file.path, 0o664) == 0) }
precondition(chmod(shared.path, 0o666) == 0)
let checked = try DownloadAudit.scan(root:input,storage:store,now:Date(timeIntervalSinceNow:86400*10),issues:&issues)
for file in [grouped, groupedOld] {
    let row = checked.first { $0.url == file }!
    precondition(row.manualArtifact != nil && row.artifact == nil && !row.recommended)
}
for file in [shared, groupedZip] { precondition(checked.first { $0.url == file }!.selectable == nil) }
let manual = checked.first { $0.url == grouped }!.manualArtifact!
let held = open(grouped.path, O_RDONLY)
precondition(held >= 0)
blocked(manual)
close(held)
let groupBatch = try store.moveSpecialty([manual])
let restoredGroup = try store.restoreSpecialty(groupBatch)
var restoredInfo = stat()
precondition(restoredGroup == 1 && lstat(grouped.path, &restoredInfo) == 0 && restoredInfo.st_mode & 0o777 == 0o664)
let changedGroup = checked.first { $0.url == groupedOld }!.manualArtifact!
try Data(repeating:75,count:16384).write(to:groupedOld)
blocked(changedGroup)
print("PASS: group-write installer manual only, permissions, busy, changed and restore")

let peers = try ["A.pkg","B.pkg","C.pkg"].map { try write($0, 91) }
var peerIssues = [String:String]()
let fallback = try DownloadAudit.scan(root: input, storage: store, now: Date(timeIntervalSinceNow: 864000),
                                      issues: &peerIssues) { a,b,root in
    if b == peers[0] { throw DownloadAudit.ComparisonFailure(url: b) }
    return try DownloadAudit.identical(a,b,root: root)
}
precondition(peerIssues[peers[0].path] != nil && peerIssues[peers[1].path] == nil)
precondition(fallback.first { $0.url == peers[0] }?.selectable == nil)
precondition(fallback.first { $0.url == peers[1] }?.retainedCopy != nil)
precondition(fallback.first { $0.url == peers[2] }?.artifact?.download?.keeper == peers[1])
print("PASS: unreadable download keeper replaced")
var changedPeers = [String:String]()
let changedKeeper = try DownloadAudit.scan(root: input, storage: store, now: Date(timeIntervalSinceNow: 864000),
                                          issues: &changedPeers) { a,b,root in
    if b == peers[0] && a == peers[2] { try Data(repeating: 92, count: 16384).write(to: b) }
    return try DownloadAudit.identical(a,b,root: root)
}
precondition(changedPeers[peers[0].path] != nil)
precondition(changedKeeper.first { $0.url == peers[0] }?.selectable == nil)
precondition(changedKeeper.first { $0.url == peers[1] }?.retainedCopy != nil)
precondition(changedKeeper.first { $0.url == peers[2] }?.artifact?.download?.keeper == peers[1])
print("PASS: late change after first match rechecks healthy downloads")

let changing = try write("Fresh.pkg", 47)
let fixtureRows = try DownloadAudit.scan(root: input, storage: store, now: Date(timeIntervalSinceNow: 864000), issues: &issues)
let freshItem = fixtureRows.first { $0.url == changing }!.artifact!
var finalChecks = 0
let lateDownload = try? store.moveSpecialty([freshItem], busy: { _ in
    finalChecks += 1
    if finalChecks == 2 { try Data([1]).write(to: changing.appendingPathExtension("part")) }
    return false
})
let partialProtected = lateDownload == nil && fm.fileExists(atPath: changing.path)
print("late partial marker protected", partialProtected)
precondition(finalChecks == 2 && partialProtected)
try write("Example/data.txt", 14)
let zipBatch = try store.moveSpecialty([extracted], busy: { _ in false })
precondition(!fm.fileExists(atPath: extracted.id) && fm.fileExists(atPath: txt.path))
let restoredZIP = try store.restoreSpecialty(zipBatch)
precondition(restoredZIP == 1 && fm.fileExists(atPath: extracted.id))
print("PASS: matching extraction allows archive cleanup and restore")
