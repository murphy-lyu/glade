import Foundation
import CryptoKit

let fm = FileManager.default
let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
let imageRoot = home.appendingPathComponent("Library/Android/sdk/system-images")
let avdRoot = home.appendingPathComponent(".android/avd")
try fm.createDirectory(at: avdRoot, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: home) }

do {
    let invalidParent = home.appendingPathComponent("not-a-directory")
    try Data([1]).write(to: invalidParent)
    let unavailable = invalidParent.appendingPathComponent("image")
    let absent = home.appendingPathComponent("missing-image")
    let link = home.appendingPathComponent("dangling-image")
    try fm.createSymbolicLink(at: link, withDestinationURL: absent)
    precondition(!fm.fileExists(atPath: unavailable.path) && !fm.fileExists(atPath: link.path))
    precondition(!AndroidSystemImages.missing(unavailable) && !AndroidSystemImages.missing(link))
    precondition(AndroidSystemImages.missing(absent))
    print("PASS: SDK removal requires confirmed absence, not invalid paths or dangling links")
}

func install(_ api: Int, sdkImages: URL = imageRoot, corrupt: Bool = false) throws -> URL {
    let package = "system-images;android-\(api);google_apis;arm64-v8a"
    let path = sdkImages.appendingPathComponent("android-\(api)/google_apis/arm64-v8a")
    try fm.createDirectory(at: path, withIntermediateDirectories: true)
    let xml = """
    <ns:repository xmlns:ns="http://schemas.android.com/repository/android/common/02">
      <localPackage path="\(corrupt ? "unexpected" : package)">
        <revision><major>3</major><minor>0</minor><micro>1</micro></revision>
      </localPackage>
    </ns:repository>
    """
    try Data(xml.utf8).write(to: path.appendingPathComponent("package.xml"))
    try Data(repeating: 1, count: 4096).write(to: path.appendingPathComponent("system.img"))
    return path
}

let first = try install(33)
let second = try install(34)
let corrupt = try install(35, corrupt: true)
let extraSDK = home.appendingPathComponent("second SDK")
let ambiguousDuplicate = try install(33, sdkImages: extraSDK.appendingPathComponent("system-images"))
let env = ["ANDROID_HOME": extraSDK.path]
let external = home.appendingPathComponent("other/Pixel8.avd")
try fm.createDirectory(at: external, withIntermediateDirectories: true)
try "path=\(external.path)\n".write(to: avdRoot.appendingPathComponent("Pixel.ini"), atomically: false, encoding: .utf8)
try "image.sysdir.1=system-images/android-33/google_apis/arm64-v8a/\n".write(
    to: external.appendingPathComponent("config.ini"), atomically: false, encoding: .utf8)

let complete = try AndroidSystemImages.scan(home: home, environment: env)
func item(_ rows: [DevelopmentCleanupItem], _ url: URL) -> DevelopmentCleanupItem {
    let original = url.resolvingSymlinksInPath().path
    return rows.first { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == original }!
}
precondition(item(complete, first).recommendation.contains("有 AVD 引用"))
precondition(item(complete, ambiguousDuplicate).recommendation.contains("有 AVD 引用"))
precondition(item(complete, second).canPreview)
precondition(item(complete, second).detail.contains("3.0.1"))
precondition(item(complete, second).bytes ?? 0 > 0)
precondition(!item(complete, corrupt).canPreview)

try "path=\(home.path)/missing.avd\n".write(to: avdRoot.appendingPathComponent("Missing.ini"), atomically: false, encoding: .utf8)
let incomplete = try AndroidSystemImages.scan(home: home, environment: env)
precondition(!item(incomplete, second).canPreview)
precondition(item(incomplete, second).recommendation.contains("不完整"))
precondition(fm.fileExists(atPath: external.appendingPathComponent("config.ini").path))
let reviewed = try AndroidSystemImages.revalidatePreviews(complete, home: home, environment: env)
precondition(!item(reviewed, second).canPreview)
precondition(item(reviewed, second).recommendation.contains("不完整"))

try fm.removeItem(at: avdRoot.appendingPathComponent("Missing.ini"))
try "image.sysdir.1=system-images/android-34/google_apis/arm64-v8a/\n".write(
    to: external.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
let newlyReferenced = try AndroidSystemImages.revalidatePreviews(complete, home: home, environment: env)
precondition(item(newlyReferenced, second).recommendation.contains("有 AVD 引用"))
precondition(!item(newlyReferenced, second).canPreview)
try fm.moveItem(at: second, to: home.appendingPathComponent("previous-image"))
_ = try install(34)
let replaced = try AndroidSystemImages.revalidatePreviews(complete, home: home, environment: env)
precondition(item(replaced, second).recommendation.contains("镜像已变更"))

let empty = home.appendingPathComponent("empty")
try fm.createDirectory(at: empty.appendingPathComponent("Library/Android/sdk/system-images"), withIntermediateDirectories: true)
let emptyRows = try AndroidSystemImages.scan(home: empty, environment: [:])
precondition(emptyRows.count == 1 && emptyRows[0].title.contains("未找到已安装"))

let package = item(complete, second).androidPackage!
let endpoint = AndroidImageCatalog.endpoint(for: package)!
func catalog(revision: String = "<major>3</major><micro>1</micro>", file: String = "arm64-test_r03.zip",
             host: String = "", duplicates: Int = 1) -> Data {
    let entry = """
    <remotePackage path="\(package.id)"><revision>\(revision)</revision><archives><archive>\(host)
      <complete><size>123456</size><checksum type="sha1">0123456789012345678901234567890123456789</checksum>
      <url>\(file)</url></complete>
    </archive></archives></remotePackage>
    """
    return Data("""
    <sys:sdk-sys-img xmlns:sys="http://schemas.android.com/sdk/android/repo/sys-img2/03">
        \(String(repeating: entry, count: duplicates))
    </sys:sdk-sys-img>
    """.utf8)
}
func match(_ data: Data) -> AndroidImageCatalog.Archive? {
    AndroidImageCatalog.archives(in: data, endpoint: endpoint, requested: [package])?[package]
}
precondition(match(catalog())?.size == 123456)
precondition(match(catalog(revision: "<major>3</major><micro>2</micro>")) == nil)
precondition(match(catalog(revision: "<major>3</major><micro>1</micro><preview>1</preview>")) == nil)
precondition(match(catalog(file: "https://example.com/image.zip")) == nil)
precondition(match(catalog(host: "<host-os>linux</host-os>")) == nil)
precondition(match(catalog(duplicates: 2)) == nil)

let small = home.appendingPathComponent("checksum-fixture.zip")
try Data("abc".utf8).write(to: small)
let testArchive = AndroidImageCatalog.Archive(url: endpoint, size: 3,
    checksum: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
let verifiedChecksum = try testArchive.verify(file: small)
precondition(verifiedChecksum)
try Data("abd".utf8).write(to: small)
let changedChecksum = try testArchive.verify(file: small)
precondition(!changedChecksum)
let alias = home.appendingPathComponent("alias.zip")
try fm.createSymbolicLink(at: alias, withDestinationURL: small)
let acceptedAlias = try testArchive.verify(file: alias)
precondition(!acceptedAlias)

let fakeTrash = home.appendingPathComponent("simulated-trash", isDirectory: true)
try fm.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
func moveBatch(_ folder: URL) throws {
    try fm.moveItem(at: folder, to: fakeTrash.appendingPathComponent(folder.lastPathComponent))
}

let verificationHome = home.appendingPathComponent("verification")
let verificationImage = try install(34, sdkImages: verificationHome.appendingPathComponent("Library/Android/sdk/system-images"))
try Data("Pkg.Revision=3.0.1\n".utf8).write(to: verificationImage.appendingPathComponent("source.properties"))
let verificationItem = try AndroidSystemImages.scan(home: verificationHome, environment: [:]).first!
let zip = Process()
let bundle = home.appendingPathComponent("verified-image.zip")
zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
zip.currentDirectoryURL = verificationImage.deletingLastPathComponent()
zip.arguments = ["-q", bundle.path, "arm64-v8a/system.img", "arm64-v8a/source.properties"]
try zip.run()
zip.waitUntilExit()
precondition(zip.terminationStatus == 0)
let bundleData = try Data(contentsOf: bundle)
let bundleChecksum = SHA256.hash(data: bundleData).map { String(format: "%02x", $0) }.joined()
let bundleMetadata = AndroidImageCatalog.Archive(url: endpoint, size: Int64(bundleData.count), checksum: bundleChecksum)
let recoveryFixture = AndroidImageCatalog.RecoveryArchive(package: package, archive: bundleMetadata, file: bundle)
do {
    let link = home.appendingPathComponent("download-link")
    try fm.createSymbolicLink(at: link, withDestinationURL: bundle)
    let invalid = try? AndroidImageCatalog.Temporary.stage(link, in: home, package: package, archive: bundleMetadata)
    let keptLink = (try? fm.destinationOfSymbolicLink(atPath: link.path)) == bundle.path
    let batches = (try? fm.contentsOfDirectory(atPath: home.appendingPathComponent("Glade-Android-Downloads").path)) ?? []
    print("download source preserved, leftover batches", keptLink, batches.count)
    precondition(invalid == nil && keptLink && batches.isEmpty, "Invalid download moved or left hidden batch")
    let pending = home.appendingPathComponent("verified-download")
    try bundleData.write(to: pending)
    var session: AndroidImageCatalog.RecoveryArchive? = try AndroidImageCatalog.Temporary.stage(pending, in: home, package: package, archive: bundleMetadata)
    let temporary = session!.temporary!
    withExtendedLifetime(session) {
        precondition(AndroidImageCatalog.Temporary.interrupted(in: home).isEmpty)
    }
    let sibling = temporary.folder.appendingPathComponent("unrelated")
    try Data([1]).write(to: sibling)
    session?.discard()
    precondition(fm.fileExists(atPath: sibling.path) && fm.fileExists(atPath: temporary.file.path))
    try fm.removeItem(at: sibling)
    let other = home.appendingPathComponent("cancel-download")
    try bundleData.write(to: other)
    let toCancel = try AndroidImageCatalog.Temporary.stage(other, in: home, package: package, archive: bundleMetadata)
    toCancel.discard()
    precondition(!fm.fileExists(atPath: toCancel.file.deletingLastPathComponent().path))
    print("PASS: cancellation discards only an unchanged temporary batch")
    session = nil
    let reloaded = AndroidImageCatalog.Temporary.interrupted(in: home)
    precondition(reloaded.count == 1 && reloaded[0].id == temporary.id)
    let handle = try FileHandle(forReadingFrom: temporary.file)
    precondition((try? reloaded[0].abandon(in: home, trash: moveBatch)) == nil)
    try handle.close()
    let extra = temporary.folder.appendingPathComponent("outside")
    try fm.createSymbolicLink(at: extra, withDestinationURL: home)
    precondition((try? reloaded[0].abandon(in: home, trash: moveBatch)) == nil)
    try fm.removeItem(at: extra)
    precondition((try? reloaded[0].abandon(in: home, trash: { _ in })) == nil)
    try reloaded[0].abandon(in: home, trash: moveBatch)
    precondition(AndroidImageCatalog.Temporary.interrupted(in: home).isEmpty)
    print("PASS: interrupted temporary download detected, active lease, reopened file and unexpected symlink blocked")
}
let matchedContents = try AndroidImageContents.verifyInstalledImage(verificationItem, against: recoveryFixture)
precondition(matchedContents)
let custom = verificationImage.appendingPathComponent("custom-data.bin")
try Data([1]).write(to: custom)
let matchedWithExtraFile = try AndroidImageContents.verifyInstalledImage(verificationItem, against: recoveryFixture)
precondition(!matchedWithExtraFile)
try fm.removeItem(at: custom)
try Data(repeating: 2, count: 4096).write(to: verificationImage.appendingPathComponent("system.img"))
let matchedWithModifiedFile = try AndroidImageContents.verifyInstalledImage(verificationItem, against: recoveryFixture)
precondition(!matchedWithModifiedFile)

if !CommandLine.arguments.contains("--restore-missing-parents") {
    let sdk = verificationHome.appendingPathComponent("Library/Android/sdk", isDirectory: true)
    let manager = sdk.appendingPathComponent("cmdline-tools/latest/bin/sdkmanager")
    try fm.createDirectory(at: manager.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\necho attempt >> \"$0.attempts\"\nexit 1\n".utf8).write(to: manager)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: manager.path)
    try Data(repeating: 1, count: 4096).write(to: verificationImage.appendingPathComponent("system.img"))
    var retry = verificationItem
    retry.androidRecoverySource = bundleMetadata
    for stage in [1, 2] {
        var copies = 0
        do {
            _ = try AndroidImageRemoval.remove(retry, recovery: recoveryFixture, home: verificationHome,
                environment: [:], copy: { source, destination in
                    copies += 1
                    if copies == stage {
                        if stage == 1 { try fm.createDirectory(at: destination, withIntermediateDirectories: false) }
                        else { try Data([1,2]).write(to: destination) }
                        throw CocoaError(.fileWriteOutOfSpace)
                    }
                    try fm.copyItem(at: source, to: destination)
                }, checkIdle: {})
            preconditionFailure("interrupted copy proceeded")
        } catch let error as CocoaError { precondition(error.code == .fileWriteOutOfSpace) }
        let recovered = AndroidImageRemoval.receipts(in: [sdk])
        precondition(copies == stage && recovered.count == 1)
        let partial = recovered[0]
        precondition(partial.preparing && partial.canAbandon && !partial.canRestore && !partial.archiveOnly)
        let batch = sdk.appendingPathComponent(".glade-image-recovery/" + partial.id.uuidString)
        if stage == 1 {
            let receipt = batch.appendingPathComponent("receipt.json")
            let image = batch.appendingPathComponent("image")
            let savedReceipt = verificationHome.appendingPathComponent("saved-record")
            let savedImage = verificationHome.appendingPathComponent("saved-copy")
            try fm.moveItem(at: receipt, to: savedReceipt)
            try fm.moveItem(at: image, to: savedImage)
            let retryAllowed = (try? AndroidImageRemoval.savedArchive(for: retry) == nil) == true
            let owner = batch.appendingPathComponent("owner.json")
            let savedOwner = verificationHome.appendingPathComponent("saved-owner")
            precondition(AndroidImageRemoval.history(in: [sdk]).isEmpty)
            try fm.moveItem(at: owner, to: savedOwner)
            precondition(AndroidImageRemoval.history(in: [sdk]).isEmpty)
            let emptyRetry = try AndroidImageRemoval.savedArchive(for: retry)
            precondition(emptyRetry == nil)
            try fm.moveItem(at: savedReceipt, to: receipt)
            var metadataAccepted = false
            try? AndroidImageRemoval.abandon(partial, trash: { _ in metadataAccepted = true }, checkIdle: {})
            precondition(metadataAccepted && AndroidImageRemoval.receipts(in: [sdk]).count == 1)
            try fm.moveItem(at: receipt, to: savedReceipt)
            try fm.moveItem(at: savedImage, to: image)
            precondition(AndroidImageRemoval.history(in: [sdk]).needsAttention)
            print("PASS: indexed metadata-only remnants ignored, payload still reported")
            precondition((try? AndroidImageRemoval.savedArchive(for: retry) == nil) == nil)
            try fm.moveItem(at: savedOwner, to: owner)
            let payloadBlocked = (try? AndroidImageRemoval.savedArchive(for: retry) == nil) == nil
            try fm.moveItem(at: savedReceipt, to: receipt)
            // A separate process holds the file. A pipe handshake avoids timing assumptions.
            let reader = Process()
            let input = Pipe(), ready = Pipe()
            reader.executableURL = URL(fileURLWithPath: "/bin/sh")
            reader.arguments = ["-c", #"exec 3< "$1" || exit 1; printf Y; read -r done || exit 0"#, "reader", receipt.path]
            reader.standardInput = input
            reader.standardOutput = ready
            try reader.run()
            let signal = try ready.fileHandleForReading.read(upToCount: 1)
            precondition(signal == Data("Y".utf8))
            var reachedTrash = false
            try? AndroidImageRemoval.abandon(partial, trash: { _ in reachedTrash = true }, checkIdle: {})
            try input.fileHandleForWriting.close()
            reader.waitUntilExit()
            precondition(reader.terminationStatus == 0)
            let parked = verificationHome.appendingPathComponent("first-install")
            try fm.moveItem(at: verificationImage, to: parked)
            try fm.copyItem(at: parked, to: verificationImage)
            var verified = false
            try? AndroidImageRemoval.abandon(partial, trash: { _ in verified = true }, checkIdle: {})
            try Data(repeating: 3, count: 4096).write(to: verificationImage.appendingPathComponent("system.img"))
            var changedAccepted = false
            try? AndroidImageRemoval.abandon(partial, trash: { _ in changedAccepted = true }, checkIdle: {})
            try fm.removeItem(at: verificationImage)
            try fm.moveItem(at: parked, to: verificationImage)
            print("metadata-only retry", retryAllowed, "occupied blocked", !reachedTrash, "same reinstall accepted", verified, "changed blocked", !changedAccepted)
            precondition(retryAllowed && payloadBlocked && !reachedTrash && verified && !changedAccepted)
        }
        precondition(!fm.fileExists(atPath: manager.path + ".attempts"))
        do {
            _ = try AndroidImageRemoval.savedArchive(for: retry)
            preconditionFailure("interrupted backup lost")
        } catch is CleanupError {}
        do {
            try AndroidImageRemoval.abandon(partial, trash: { _ in throw CocoaError(.fileWriteNoPermission) }, checkIdle: {})
            preconditionFailure("trash failure swallowed")
        } catch let error as CocoaError { precondition(error.code == .fileWriteNoPermission) }
        precondition(AndroidImageRemoval.receipts(in: [sdk]).count == 1)
        if stage == 2 {
            let parked = verificationHome.appendingPathComponent("previous-image")
            try fm.moveItem(at: verificationImage, to: parked)
            try fm.copyItem(at: parked, to: verificationImage)
            var handle: FileHandle?
            var checks = 0
            try? AndroidImageRemoval.abandon(partial, trash: { _ in preconditionFailure("late open ignored") }, checkIdle: {
                checks += 1
                if checks == 2 { handle = try FileHandle(forReadingFrom: batch.appendingPathComponent("official.zip")) }
            })
            precondition(checks == 2 && handle != nil)
            try handle?.close()
            try AndroidImageRemoval.abandon(partial, trash: moveBatch, checkIdle: {})
            precondition(fm.fileExists(atPath: verificationImage.appendingPathComponent("system.img").path))
            try fm.removeItem(at: verificationImage)
            try fm.moveItem(at: parked, to: verificationImage)
        } else {
            try AndroidImageRemoval.abandon(partial, trash: moveBatch, checkIdle: {})
        }
        precondition(AndroidImageRemoval.receipts(in: [sdk]).isEmpty)
    }
    print("PASS: interrupted image and ZIP copies survive reload, block retries and support reversible cancellation")
    var idleChecks = 0
    func failUninstall(_ recovery: AndroidImageCatalog.RecoveryArchive = recoveryFixture) {
        do {
            _ = try AndroidImageRemoval.remove(retry, recovery: recovery, home: verificationHome,
                                               environment: [:], checkIdle: { idleChecks += 1 })
            preconditionFailure("simulated SDK manager unexpectedly succeeded")
        } catch { print("simulated failure", error.localizedDescription) }
    }
    failUninstall()
    let journal = sdk.appendingPathComponent(".glade-image-recovery", isDirectory: true)
    let orphan = journal.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: orphan, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try Data([0]).write(to: orphan.appendingPathComponent("receipt.json"))
    let otherImage = try install(33, sdkImages: orphan)
    try fm.moveItem(at: otherImage, to: orphan.appendingPathComponent("image"))
    guard let saved = try AndroidImageRemoval.savedArchive(for: retry) else {
        throw CleanupError("missing verified retry archive")
    }
    precondition(saved.file.lastPathComponent == "official.zip")
    saved.discard()
    precondition(fm.fileExists(atPath: saved.file.path))
    failUninstall(saved)
    let records = AndroidImageRemoval.receipts(in: [sdk])
    print("retry backups", records.count)
    precondition(records.count == 1 && idleChecks == 4)
    let attempts = URL(fileURLWithPath: manager.path + ".attempts")
    let calls = try String(contentsOf: attempts, encoding: .utf8)
    precondition(calls == "attempt\nattempt\n")
    let folder = sdk.appendingPathComponent(".glade-image-recovery/" + records[0].id.uuidString)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
    let newer = try install(35, sdkImages: sdk.appendingPathComponent("system-images"))
    let discovered = try AndroidSystemImages.scan(home: verificationHome, environment: [:])
    var unrelated = item(discovered, newer)
    precondition(unrelated.androidPackage != nil && unrelated.androidPackage != retry.androidPackage)
    unrelated.androidRecoverySource = bundleMetadata
    let unaffected = try AndroidImageRemoval.savedArchive(for: unrelated)
    precondition(unaffected == nil)
    print("PASS: private ownership index isolates unrelated inaccessible image")
    let beforeRetry = try fm.contentsOfDirectory(atPath: journal.path).sorted()
    failUninstall()
    let afterRetry = try fm.contentsOfDirectory(atPath: journal.path).sorted()
    precondition(beforeRetry == afterRetry)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    print("PASS: insecure recovery directory blocks duplicate backup")
    for target in [verificationImage.appendingPathComponent("system.img"),
                   folder.appendingPathComponent("image/system.img"), folder.appendingPathComponent("official.zip")] {
        let original = try Data(contentsOf: target)
        var n = 0
        do {
            _ = try AndroidImageRemoval.remove(retry, recovery: recoveryFixture, home: verificationHome, environment: [:], checkIdle: {
                n += 1
                if n == 2 { try Data(repeating: 9, count: original.count).write(to: target) }
            })
            preconditionFailure("late mutation permitted")
        } catch is CleanupError {}
        let current = try String(contentsOf: attempts, encoding: .utf8)
        precondition(n == 2 && current == calls)
        try original.write(to: target)
    }
    print("PASS: late installed image, backup and ZIP changes stop SDK Manager")
    let receiptFile = folder.appendingPathComponent("receipt.json")
    let encoded = try Data(contentsOf: receiptFile)
    precondition(records[0].metadataDigest?.count == 32)
    try Data([0]).write(to: receiptFile)
    let damaged = AndroidImageRemoval.history(in: [sdk])
    precondition(damaged.needsAttention && damaged.issues.contains { $0.location.path == folder.path })
    precondition(!damaged.receipts.contains { $0.id == records[0].id })
    do {
        _ = try AndroidImageRemoval.savedArchive(for: retry)
        preconditionFailure("corrupt matching receipt accepted")
    } catch is CleanupError {}
    try encoded.write(to: receiptFile)
    precondition(!AndroidImageRemoval.history(in: [sdk]).issues.contains { $0.location.path == folder.path })
    print("PASS: damaged batch visible by directory and cleared after repair")
    let xml = folder.appendingPathComponent("image/package.xml")
    let valid = try Data(contentsOf: xml)
    let parked = verificationHome.appendingPathComponent("parked")
    try fm.moveItem(at: verificationImage, to: parked)
    let ready = AndroidImageRemoval.history(in: [sdk])
    precondition(ready.entries.contains { $0.folder.path == folder.path && $0.canRestore })
    let sidecar = folder.appendingPathComponent("owner.json")
    let ownerData = try Data(contentsOf: sidecar)
    try Data([0]).write(to: sidecar)
    precondition(ready.entries.contains { $0.folder.path == folder.path && $0.canRestore })
    precondition(AndroidImageRemoval.history(in: [sdk]).entries.contains { $0.folder.path == folder.path && $0.eligibility == .invalidMetadata })
    precondition((try? AndroidImageRemoval.restore(records[0], checkIdle: {})) == nil)
    try ownerData.write(to: sidecar)
    precondition(records[0].canRestore)
    print("PASS: frozen history, damaged owner blocks refresh and late restore")
    try (valid + Data([10])).write(to: xml)
    precondition((try? AndroidImageRemoval.restore(records[0], checkIdle: {})) == nil)
    precondition(!fm.fileExists(atPath: verificationImage.path) && !records[0].canRestore)
    try valid.write(to: xml)
    try fm.moveItem(at: parked, to: verificationImage)
    print("PASS: unrelated corrupt receipt isolated, matching corruption blocked, XML fingerprint enforced")
    try Data([0]).write(to: folder.appendingPathComponent("official.zip"))
    failUninstall()
    let after = try String(contentsOf: attempts, encoding: .utf8)
    precondition(after == calls && AndroidImageRemoval.receipts(in: [sdk]).count == 1)
    // The late mutation tests rewrote the original: its old receipt must no longer authorize abandonment.
    precondition((try? AndroidImageRemoval.abandon(records[0], trash: moveBatch, checkIdle: {})) == nil)
    let separate = home.appendingPathComponent("failed-uninstall")
    let sdk2 = separate.appendingPathComponent("Library/Android/sdk", isDirectory: true)
    let original2 = try install(34, sdkImages: sdk2.appendingPathComponent("system-images"))
    try Data("Pkg.Revision=3.0.1\n".utf8).write(to: original2.appendingPathComponent("source.properties"))
    let manager2 = sdk2.appendingPathComponent("cmdline-tools/latest/bin/sdkmanager")
    try fm.createDirectory(at: manager2.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.copyItem(at: manager, to: manager2)
    var row = try AndroidSystemImages.scan(home: separate, environment: [:]).first!
    row.androidRecoverySource = bundleMetadata
    let stop = DispatchWorkItem {}
    var probes = 0
    do {
        _ = try AndroidImageRemoval.remove(row, recovery: recoveryFixture, home: separate, environment: [:],
                                           stop: { stop.isCancelled }, checkIdle: {
            probes += 1
            if probes == 2 { stop.cancel() }
        })
        preconditionFailure("continued after Android stop")
    } catch {
        precondition(probes == 2 && error.localizedDescription == CleanupError.stopped.localizedDescription)
        precondition(!fm.fileExists(atPath: manager2.path + ".attempts") && fm.fileExists(atPath: original2.path))
        precondition(AndroidImageRemoval.receipts(in: [sdk2]).count == 1)
    }
    print("PASS: late stop retains Android recovery and skips SDK Manager")
    for restore in [false,true] {
        _ = try? AndroidImageRemoval.remove(row, recovery: recoveryFixture, home: separate, environment: [:], checkIdle: {})
        var failed = AndroidImageRemoval.receipts(in: [sdk2])[0]
        let batch = sdk2.appendingPathComponent(".glade-image-recovery/" + failed.id.uuidString)
        let zip = batch.appendingPathComponent("official.zip")
        precondition(failed.canAbandon && !failed.preparing)
        if !restore {
            let aside = separate.appendingPathComponent("previous.zip")
            try fm.moveItem(at: zip, to: aside)
            let missing = try AndroidImageRemoval.savedArchive(for: row)
            precondition(missing == nil, "Missing recovery must request a fresh archive")
            try fm.createSymbolicLink(at: zip, withDestinationURL: aside)
            precondition((try? AndroidImageRemoval.savedArchive(for: row) == nil) == nil)
            try fm.removeItem(at: zip)
            var partial: URL?
            do {
                _ = try AndroidImageRemoval.remove(row, recovery: recoveryFixture, home: separate, environment: [:],
                    repairWriter: { target, handle in
                        partial = target
                        try handle.write(contentsOf: Data([7]))
                        throw CocoaError(.fileWriteOutOfSpace)
                    }, checkIdle: {})
                preconditionFailure("Failed repair proceeded")
            } catch let error as CocoaError { precondition(error.code == .fileWriteOutOfSpace) }
            guard let partial else { fatalError("Repair did not start") }
            precondition(!fm.fileExists(atPath: partial.path), "Failed repair left partial ZIP")
            precondition(!fm.fileExists(atPath: zip.path))
            print("PASS: interrupted repair leaves no partial archive")
            var replaced: URL?
            _ = try? AndroidImageRemoval.remove(row, recovery: recoveryFixture, home: separate, environment: [:],
                repairWriter: { target, _ in
                    replaced = target
                    try Data([42]).write(to: target, options: .atomic)
                    throw CocoaError(.fileWriteOutOfSpace)
                }, checkIdle: {})
            guard let replaced else { fatalError("Missing replacement fixture") }
            let replacementBytes = try Data(contentsOf: replaced)
            precondition(replacementBytes == Data([42]))
            try fm.removeItem(at: replaced)
            _ = rmdir(replaced.deletingLastPathComponent().path)
            print("PASS: repair rollback preserves replacement file")
            let conflict = Data([7, 8])
            _ = try? AndroidImageRemoval.remove(row, recovery: recoveryFixture, home: separate, environment: [:],
                repairWriter: { _, handle in
                    try handle.write(contentsOf: bundleData)
                    try conflict.write(to: zip, options: .withoutOverwriting)
                }, checkIdle: {})
            let preserved = try Data(contentsOf: zip)
            precondition(preserved == conflict)
            try fm.removeItem(at: zip)
            let previousStamp = failed.archiveStamp
            let oldID = failed.id
            _ = try? AndroidImageRemoval.remove(row, recovery: recoveryFixture, home: separate, environment: [:], checkIdle: {})
            let repaired = AndroidImageRemoval.receipts(in: [sdk2])
            precondition(repaired.count == 1 && repaired[0].id == oldID)
            failed = repaired[0]
            let reused = try AndroidImageRemoval.savedArchive(for: row)
            precondition(reused?.file.path == zip.path && failed.archiveStamp != nil && failed.archiveStamp != previousStamp)
            let attempts2 = try String(contentsOfFile: manager2.path + ".attempts", encoding: .utf8)
            precondition(attempts2 == "attempt\nattempt\n")
            print("PASS: missing ZIP repaired in original batch, symlink refused, verified retry reached SDK manager")
        }
        let sidecar = batch.appendingPathComponent("owner.json")
        let savedOwner = try Data(contentsOf: sidecar)
        try Data([0]).write(to: sidecar)
        let unknown = AndroidImageRemoval.HistoryEntry(failed)
        precondition(unknown.ownershipBlocked && !unknown.canAbandon)
        precondition((try? AndroidImageRemoval.abandon(failed, trash: moveBatch, checkIdle: {})) == nil)
        try savedOwner.write(to: sidecar)
        precondition(AndroidImageRemoval.HistoryEntry(failed).canAbandon)
        print("PASS: occupied target cannot enable abandonment with a damaged owner")
        let attrs = try fm.attributesOfItem(atPath: zip.path)
        let permissions = attrs[.posixPermissions]!
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: zip.path)
        let occupiedEntry = AndroidImageRemoval.HistoryEntry(failed)
        let declined: Void? = try? AndroidImageRemoval.abandon(failed, trash: moveBatch, checkIdle: {})
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: zip.path)
        precondition(occupiedEntry.archiveUnreadable && !occupiedEntry.canAbandon && declined == nil)
        precondition(AndroidImageRemoval.HistoryEntry(failed).canAbandon)
        print("PASS: intact installed image does not bypass an unreadable backup")
        if restore {
            let parked = separate.appendingPathComponent("parked")
            try fm.moveItem(at: original2, to: parked)
            precondition(failed.canRestore && !failed.canAbandon)
            let readyEntry = AndroidImageRemoval.HistoryEntry(failed)
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: zip.path)
            let inaccessible = AndroidImageRemoval.HistoryEntry(failed)
            try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: zip.path)
            precondition(inaccessible.archiveUnreadable && !inaccessible.canRestore && failed.canRestore)
            print("PASS: archive access error distinct from damage, permission recovery rechecked")
            try Data(repeating: 9, count: bundleData.count).write(to: zip)
            let corrupt = AndroidImageRemoval.history(in: [sdk2]).entries.first!
            print("same-size damaged archive offered for initial restore", corrupt.canRestore)
            precondition(corrupt.eligibility == .invalidArchive && !corrupt.canRestore)
            precondition(readyEntry.canRestore && (try? AndroidImageRemoval.restore(failed, checkIdle: {})) == nil)
            try bundleData.write(to: zip)
            precondition(AndroidImageRemoval.HistoryEntry(failed).canRestore)
            precondition((try? AndroidImageRemoval.abandon(failed, trash: moveBatch, checkIdle: {})) == nil)
            let swapped = separate.appendingPathComponent("swapped")
            try fm.moveItem(at: zip, to: swapped)
            precondition(failed.eligibility == .invalidArchive && AndroidImageRemoval.history(in: [sdk2]).needsAttention)
            try fm.copyItem(at: swapped, to: zip)
            precondition((try? AndroidImageRemoval.restore(failed, checkIdle: {})) == nil && !failed.canRestore)
            try fm.removeItem(at: zip)
            try fm.moveItem(at: swapped, to: zip)
            var opened: FileHandle?
            let state = try AndroidImageRemoval.restore(failed, finalization: .init(mark: { marker in
                try Data().write(to: marker)
                opened = try FileHandle(forReadingFrom: zip)
            }, discard: { _ in preconditionFailure("late open was ignored") }), checkIdle: {})
            precondition(state == .pending && failed.archiveOnly)
            try opened?.close()
            func canDiscard() -> Bool {
                var attempted = false
                _ = try? AndroidImageRemoval.restore(failed, finishOnly: true, finalization: .init(discard: { _ in
                    attempted = true
                    return false
                }), checkIdle: {})
                return attempted
            }
            try Data([0]).write(to: sidecar)
            let ownerChanged = AndroidImageRemoval.HistoryEntry(failed)
            let reachedDiscard = canDiscard()
            precondition(ownerChanged.ownershipBlocked && !ownerChanged.canFinish && !reachedDiscard,
                         "Invalid owner still offers finalization")
            try savedOwner.write(to: sidecar)
            precondition(AndroidImageRemoval.HistoryEntry(failed).canFinish)
            print("PASS: damaged owner blocks finalization in history and execution until repaired")
            let held = try FileHandle(forReadingFrom: zip)
            let occupiedBlocked = !canDiscard()
            try held.close()
            let retryAllowed = canDiscard()
            let silentFailure = try AndroidImageRemoval.restore(failed, finishOnly: true,
                finalization: .init(discard: { _ in true }), checkIdle: {})
            precondition(silentFailure == .pending && failed.pendingFinalization)
            try fm.moveItem(at: zip, to: swapped)
            try fm.copyItem(at: swapped, to: zip)
            let replacementBlocked = !canDiscard()
            let swappedEntry = AndroidImageRemoval.history(in: [sdk2]).entries.first!
            precondition(swappedEntry.archiveBlocked && !swappedEntry.canFinish && !swappedEntry.canAbandon)
            precondition(swappedEntry.finalizationHint.contains("official.zip"))
            print("occupied blocked", occupiedBlocked, "retry allowed", retryAllowed, "identical replacement blocked", replacementBlocked)
            precondition(occupiedBlocked && retryAllowed && replacementBlocked)
            precondition((try? AndroidImageRemoval.abandon(failed, trash: moveBatch, checkIdle: {})) == nil)
            try Data([9]).write(to: zip)
            precondition((try? AndroidImageRemoval.abandon(failed, trash: moveBatch, checkIdle: {})) == nil)
            try fm.removeItem(at: zip)
            try fm.moveItem(at: swapped, to: zip)
            precondition(AndroidImageRemoval.HistoryEntry(failed).canFinish)
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: zip.path)
            let unreadable = AndroidImageRemoval.HistoryEntry(failed)
            let discarded: Void? = try? AndroidImageRemoval.abandon(failed, trash: moveBatch, checkIdle: {})
            try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: zip.path)
            precondition(unreadable.archiveUnreadable && !unreadable.canAbandon && !unreadable.canFinish && discarded == nil)
            precondition(AndroidImageRemoval.HistoryEntry(failed).canFinish)
            print("PASS: unreadable original blocks finalization and abandonment until readable")
            try Data(repeating: 9, count: bundleData.count).write(to: zip)
            let damaged = AndroidImageRemoval.HistoryEntry(failed)
            precondition(damaged.archiveBlocked && !damaged.canFinish && damaged.canAbandon)
            try Data([0]).write(to: zip)
            print("PASS: replacement blocked, original restored, same-size damage allows only indexed abandonment")
        }
        if !restore {
            let payload = original2.appendingPathComponent("system.img")
            let data = try Data(contentsOf: payload)
            try Data(repeating: 17, count: data.count).write(to: payload)
            precondition((try? AndroidImageRemoval.abandon(failed, trash: moveBatch, checkIdle: {})) == nil)
            try data.write(to: payload)
            precondition((try? AndroidImageRemoval.abandon(failed, trash: { _ in }, checkIdle: {})) == nil)
            print("PASS: changed original and silent trash failure blocked before verified retry")
        }
        let identity = AndroidImagePackage.DirectoryIdentity(original2)
        try AndroidImageRemoval.abandon(failed, trash: moveBatch, checkIdle: {})
        precondition(identity != nil && identity == AndroidImagePackage.DirectoryIdentity(original2))
        precondition(fm.fileExists(atPath: fakeTrash.appendingPathComponent(failed.id.uuidString + "/official.zip").path))
        precondition(AndroidImageRemoval.receipts(in: [sdk2]).isEmpty)
    }
    print("PASS: verified failed uninstall cancellation, changed source and sole backup blocked, damaged owned ZIP reversible, replacement blocked")
}

if CommandLine.arguments.contains("--restore-missing-parents") {
    let sdk = verificationHome.appendingPathComponent("Library/Android/sdk", isDirectory: true)
    let journal = sdk.appendingPathComponent(".glade-image-recovery", isDirectory: true)
    let id = UUID()
    let folder = journal.appendingPathComponent(id.uuidString, isDirectory: true)
    for directory in [journal, folder] {
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    let original = Data(repeating: 1, count: 4096)
    try original.write(to: verificationImage.appendingPathComponent("system.img"))
    let backup = folder.appendingPathComponent("image", isDirectory: true)
    try fm.moveItem(at: verificationImage, to: backup)
    try fm.copyItem(at: bundle, to: folder.appendingPathComponent("official.zip"))
    let receipt = AndroidImageRemoval.Receipt(id: id, item: verificationItem, sdk: sdk,
        archive: bundleMetadata, backupIdentity: AndroidImagePackage.DirectoryIdentity(backup)!)
    try JSONEncoder().encode(receipt).write(to: folder.appendingPathComponent("receipt.json"))
    let images = sdk.appendingPathComponent("system-images", isDirectory: true)
    let zipForLaunch = folder.appendingPathComponent("official.zip")
    let held = verificationHome.appendingPathComponent("held.zip")
    let beforeLaunch = AndroidImageCatalog.Archive.PreviewCache.shared.digestCount
    try fm.moveItem(at: zipForLaunch, to: held)
    precondition(AndroidImageRemoval.history(in: [sdk], summaryOnly: true).needsAttention, "Missing ZIP at launch")
    precondition(AndroidImageRemoval.history(in: [sdk]).needsAttention)
    try fm.moveItem(at: held, to: zipForLaunch)
    precondition(!AndroidImageRemoval.history(in: [sdk], summaryOnly: true).needsAttention)
    precondition(AndroidImageCatalog.Archive.PreviewCache.shared.digestCount == beforeLaunch)
    print("PASS: launch notices missing ZIP without hashing")
    let stale = folder.appendingPathComponent("restored")
    try Data().write(to: stale)
    let cache = AndroidImageCatalog.Archive.PreviewCache.shared
    let startCount = cache.digestCount
    let summary = AndroidImageRemoval.history(in: [sdk], summaryOnly: true)
    precondition(summary.entries.isEmpty && cache.digestCount == startCount)
    let withStaleMarker = AndroidImageRemoval.history(in: [sdk])
    precondition(cache.digestCount == startCount + 1)
    precondition(AndroidImageRemoval.history(in: [sdk]).entries.first?.canRestore == true)
    precondition(cache.digestCount == startCount + 1)
    let legacyZip = folder.appendingPathComponent("official.zip")
    try Data(repeating: 7, count: bundleData.count).write(to: legacyZip)
    precondition(!receipt.canRestore && cache.digestCount == startCount + 2)
    try bundleData.write(to: legacyZip)
    precondition(receipt.canRestore && cache.digestCount == startCount + 3)
    print("PASS: ZIP digest counts launch 0, open 1, refresh 1, change 2, repair 3")
    precondition(withStaleMarker.receipts.first?.restored == false && receipt.canRestore)
    precondition(!receipt.pendingFinalization && receipt.estimatedBackupBytes != bundleMetadata.size)
    try fm.removeItem(at: stale)
    print("PASS: stale empty marker cannot hide the original backup")
    try fm.removeItem(at: images)
    let xml = backup.appendingPathComponent("package.xml")
    let originalXML = try String(contentsOf: xml, encoding: .utf8)
    let conflictingABI = originalXML.replacingOccurrences(of: "</localPackage>",
        with: "<type-details><abi>x86_64</abi></type-details></localPackage>")
    for bad in ["broken", conflictingABI, originalXML.replacingOccurrences(of: "arm64-v8a", with: "x86_64"),
                originalXML.replacingOccurrences(of: "<major>3", with: "<major>4")] {
        try Data(bad.utf8).write(to: xml)
        precondition((try? AndroidImageRemoval.restore(receipt, checkIdle: {})) == nil)
        precondition(!receipt.canRestore && !fm.fileExists(atPath: images.path))
    }
    try Data(originalXML.utf8).write(to: xml)
    print("PASS: legacy XML malformed, ABI and revision mismatches blocked")
    let outside = home.appendingPathComponent("other-sdk-images", isDirectory: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: false)
    try fm.createSymbolicLink(at: images, withDestinationURL: outside)
    precondition((try? AndroidImageRemoval.restore(receipt, checkIdle: {})) == nil && receipt.eligibility == .invalidPath)
    let outsideFiles = try fm.contentsOfDirectory(atPath: outside.path)
    precondition(outsideFiles.isEmpty)
    try fm.removeItem(at: images)

    try fm.createDirectory(at: verificationImage, withIntermediateDirectories: true)
    let collision = verificationImage.appendingPathComponent("new-content")
    try Data([9]).write(to: collision)
    precondition((try? AndroidImageRemoval.restore(receipt, checkIdle: {})) == nil)
    let retained = try Data(contentsOf: collision)
    precondition(retained == Data([9]))
    try fm.removeItem(at: images)

    let busyFixture = CleanupError("Android tools became busy during verification")
    var idleChecks = 0
    do {
        try AndroidImageRemoval.restore(receipt) {
            idleChecks += 1
            if idleChecks == 2 { throw busyFixture }
        }
        preconditionFailure("The final idle check must block restore")
    } catch let error as CleanupError {
        precondition(error.errorDescription == busyFixture.errorDescription)
    }
    precondition(idleChecks == 2 && receipt.canRestore && !fm.fileExists(atPath: images.path))

    for (file, content) in [(xml, Data(originalXML.utf8)), (backup.appendingPathComponent("system.img"), original)] {
        var checks = 0
        let blocked = try? AndroidImageRemoval.restore(receipt) {
            checks += 1
            if checks == 2 { try Data(repeating: 2, count: content.count).write(to: file) }
        }
        precondition(checks == 2 && blocked == nil && receipt.canRestore == (file != xml))
        try content.write(to: file)
    }
    print("PASS: late XML and payload mutations blocked")
    let receiptFile = folder.appendingPathComponent("receipt.json")
    let savedReceipt = try Data(contentsOf: receiptFile)
    var receiptChecks = 0
    let staleRestore = try? AndroidImageRemoval.restore(receipt, finalization: .init(discard: { _ in false })) {
        receiptChecks += 1
        if receiptChecks == 2 { try Data([7]).write(to: receiptFile, options: .atomic) }
    }
    precondition(receiptChecks == 2 && staleRestore == nil && fm.fileExists(atPath: backup.path),
                 "Restore moved image after receipt replacement")
    try savedReceipt.write(to: receiptFile, options: .atomic)
    print("PASS: changed receipt blocks restore before image move")
    let livePayload = verificationImage.appendingPathComponent("system.img")
    var discardedAfterChange = false
    let changedDuringMark = try AndroidImageRemoval.restore(receipt, finalization: .init(mark: { marker in
        try Data().write(to: marker)
        try Data(repeating: 4, count: original.count).write(to: livePayload)
    }, discard: { _ in discardedAfterChange = true; return false }), checkIdle: {})
    print("changed after rename blocked", !discardedAfterChange)
    precondition(changedDuringMark == .pending && !discardedAfterChange)
    try original.write(to: livePayload)
    var finalChecks = 0
    let changedDuringRetry = try AndroidImageRemoval.restore(receipt, finishOnly: true,
        finalization: .init(discard: { _ in discardedAfterChange = true; return false }), checkIdle: {
            finalChecks += 1
            if finalChecks == 2 { try Data([0]).write(to: verificationImage.appendingPathComponent("extra")) }
        })
    print("changed during retry blocked", !discardedAfterChange)
    precondition(changedDuringRetry == .pending && finalChecks == 2 && !discardedAfterChange)
    try fm.removeItem(at: verificationImage.appendingPathComponent("extra"))
    print("PASS: late target edits retain the verified archive for retry")
    var changedReceiptChecks = 0
    let staleFinish = try AndroidImageRemoval.restore(receipt, finishOnly: true,
        finalization: .init(discard: { _ in discardedAfterChange = true; return false })) {
            changedReceiptChecks += 1
            if changedReceiptChecks == 2 { try Data([8]).write(to: receiptFile, options: .atomic) }
        }
    precondition(staleFinish == .pending && changedReceiptChecks == 2 && !discardedAfterChange,
                 "Finalization discarded archive after receipt replacement")
    try savedReceipt.write(to: receiptFile, options: .atomic)
    print("PASS: changed receipt retains ZIP during finalization")
    let marker = folder.appendingPathComponent("restored")
    let unrelated = Data("unrelated".utf8)
    try unrelated.write(to: marker)
    precondition(receipt.markerConflict && !receipt.canAbandon)
    let conflict = try AndroidImageRemoval.restore(receipt, finishOnly: true, finalization: .init(discard: { _ in false }), checkIdle: {})
    let alternate = folder.appendingPathComponent("restored-" + id.uuidString)
    precondition(fm.fileExists(atPath: alternate.path))
    let unchanged = try Data(contentsOf: marker)
    precondition(conflict == .pending && unchanged == unrelated && receipt.archiveOnly)
    precondition((try? AndroidImageRemoval.abandon(receipt, trash: moveBatch, checkIdle: {})) == nil)
    try fm.removeItem(at: alternate)
    try unrelated.write(to: alternate)
    let blocked = try AndroidImageRemoval.restore(receipt, finishOnly: true, checkIdle: {})
    let secondFile = try Data(contentsOf: alternate)
    precondition(blocked == .pending && receipt.markersBlocked && receipt.archiveOnly && secondFile == unrelated)
    precondition(receipt.finalizationHint.contains("restored"))
    precondition(AndroidImageRemoval.history(in: [sdk]).needsAttention)
    try fm.removeItem(at: alternate)
    try fm.removeItem(at: marker)
    let silentMark = try AndroidImageRemoval.restore(receipt, finishOnly: true, finalization: .init(mark: { _ in }), checkIdle: {})
    precondition(silentMark == .pending && receipt.archiveOnly)
    print("PASS: conflicting and unwritten restore markers keep the recovery archive")
    let pending = try AndroidImageRemoval.restore(receipt, finishOnly: true, finalization: .init(mark: { _ in
        throw CocoaError(.fileWriteOutOfSpace)
    }), checkIdle: {})
    let loaded = AndroidImageRemoval.receipts(in: [sdk]).first!
    precondition(pending == .pending && loaded.restored && loaded.pendingFinalization && !loaded.canRestore)
    precondition(loaded.estimatedBackupBytes == bundleMetadata.size)
    var next = verificationItem
    next.androidRecoverySource = bundleMetadata
    do {
        _ = try AndroidImageRemoval.savedArchive(for: next)
        preconditionFailure("pending finalization allowed another backup")
    } catch let error as CleanupError {
        precondition(error.errorDescription == L("镜像已恢复，请在清理记录中重试收尾。"))
    }
    let retainedZip = try AndroidImageRemoval.restore(loaded, finishOnly: true,
        finalization: .init(discard: { _ in false }), checkIdle: {})
    precondition(retainedZip == .pending && loaded.pendingFinalization)
    let archive = folder.appendingPathComponent("official.zip")
    let parkedZip = folder.appendingPathComponent("parked-zip")
    try fm.moveItem(at: archive, to: parkedZip)
    precondition(!AndroidImageRemoval.HistoryEntry(loaded).canFinish)
    try fm.removeItem(at: marker)
    let markerOnly = AndroidImageRemoval.HistoryEntry(loaded)
    precondition(markerOnly.canFinish && !markerOnly.canAbandon)
    try fm.moveItem(at: parkedZip, to: archive)
    try Data([0]).write(to: archive)
    let damagedLegacy = AndroidImageRemoval.HistoryEntry(loaded)
    precondition(damagedLegacy.archiveBlocked && !damagedLegacy.canFinish && !damagedLegacy.canAbandon)
    print("PASS: missing marker alone permits retry, corrupted legacy archive blocks both actions")
    precondition((try? AndroidImageRemoval.restore(loaded, finishOnly: true, checkIdle: {})) == nil)
    precondition(fm.fileExists(atPath: archive.path))
    try Data(contentsOf: bundle).write(to: archive)
    try unrelated.write(to: marker)
    let completed = try AndroidImageRemoval.restore(loaded, finishOnly: true, checkIdle: {})
    let reopened = AndroidImageRemoval.history(in: [sdk])
    let preservedMarker = try Data(contentsOf: marker)
    precondition(reopened.receipts.first?.restored == true && preservedMarker == unrelated && fm.fileExists(atPath: alternate.path))
    precondition(!reopened.needsAttention)
    print("PASS: conflicting file preserved through finalization and restart")
    precondition(completed == .complete && !loaded.pendingFinalization && loaded.estimatedBackupBytes == nil)
    precondition(!fm.fileExists(atPath: archive.path))
    let reusable = try AndroidImageRemoval.savedArchive(for: next)
    precondition(reusable == nil)
    print("PASS: marker failure, archive failure, changed archive blocked and retry after reload")
    let restored = try Data(contentsOf: verificationImage.appendingPathComponent("system.img"))
    precondition(restored == original && receipt.restored && !receipt.canRestore)
    let replacement = verificationImage.appendingPathComponent("replacement")
    let parkedImage = verificationHome.appendingPathComponent("previous-image")
    try fm.moveItem(at: verificationImage, to: parkedImage)
    try fm.createDirectory(at: verificationImage, withIntermediateDirectories: true)
    try Data([7]).write(to: replacement)
    try Data([3]).write(to: archive)
    precondition((try? AndroidImageRemoval.abandon(receipt, trash: moveBatch, checkIdle: {})) == nil)
    try bundleData.write(to: archive)
    precondition((try? AndroidImageRemoval.restore(receipt, finishOnly: true, checkIdle: {})) == nil)
    try fm.removeItem(at: folder.appendingPathComponent("restored"))
    try fm.removeItem(at: alternate)
    let historical = AndroidImageRemoval.receipts(in: [sdk]).first!
    precondition(historical.archiveOnly && !historical.restored && !historical.canRestore)
    var rounds = 0
    let interrupted: Void? = try? AndroidImageRemoval.abandon(historical, trash: moveBatch) {
        rounds += 1
        if rounds == 2 { try Data([8]).write(to: archive) }
    }
    precondition(interrupted == nil && rounds == 2 && fm.fileExists(atPath: archive.path))
    try bundleData.write(to: archive)
    try AndroidImageRemoval.abandon(historical, trash: moveBatch, checkIdle: {})
    let replacementBytes = try Data(contentsOf: replacement)
    let afterReinstall = try AndroidImageRemoval.savedArchive(for: next)
    precondition(!fm.fileExists(atPath: archive.path) && replacementBytes == Data([7]) && afterReinstall == nil)
    print("PASS: orphan ZIP detected after reinstall, invalid and changed ZIP blocked, replacement untouched")
    print("PASS: Android restore rechecked tool activity and recreated removed SDK parents without following symlinks or overwriting an image")
}

if CommandLine.arguments.contains("--live-catalog") {
    let liveID = "system-images;android-35;google_apis;arm64-v8a"
    let exact = AndroidImagePackage(id: liveID, revision: AndroidImagePackage.Revision(
        try XMLElement(xmlString: "<revision><major>9</major></revision>"))!)
    let prior = AndroidImagePackage(id: liveID, revision: AndroidImagePackage.Revision(
        try XMLElement(xmlString: "<revision><major>8</major></revision>"))!)
    let input = [exact, prior].map { identity in
        DevelopmentCleanupItem(kind: .androidImage, title: "catalog-only sample", detail: "",
            path: "", bytes: nil, recommendation: "可预览 · 未发现 AVD 引用", canPreview: true,
            androidPackage: identity)
    }
    let catalogRows = try await AndroidImageCatalog.annotate(input)
    precondition(catalogRows[0].detail.contains("文件可访问"), "Current revision: \(catalogRows[0].recommendation)")
    precondition(catalogRows[1].recommendation.contains("无法确认同修订版下载"), "Prior revision rejected")
    print("PASS: live Google SDK catalog and archive HEAD, current revision 9 verified, unlisted revision 8 retained")
}

if CommandLine.arguments.contains("--full-recovery") {
    let exact = AndroidImagePackage(id: "system-images;android-21;default;arm64-v8a",
        revision: AndroidImagePackage.Revision(try XMLElement(xmlString: "<revision><major>4</major></revision>"))!)
    let item = DevelopmentCleanupItem(kind: .androidImage, title: "isolated recovery sample", detail: "", path: "",
        bytes: nil, recommendation: "", canPreview: true, androidPackage: exact)
    let checked = try await AndroidImageCatalog.annotate([item])
    guard let archive = checked[0].androidRecoverySource else { fatalError("Exact archive was not found") }
    let recovery = try await AndroidImageCatalog.prepareRecovery(exact, expected: archive, in: home)
    defer { recovery.discard() }
    let checkedFile = try archive.verify(file: recovery.file)
    precondition(checkedFile && archive.size == 211_426_314)
    print("PASS: Glade fetched and verified all 211426314 official bytes for Android 21 ARM64 revision 4.")
}

let managerProbeStart = DispatchTime.now()
do {
    try AndroidImageRemoval.run(URL(fileURLWithPath: "/bin/sleep"), ["10"], environment: [:],
                                timeout: .milliseconds(100))
    preconditionFailure("A stalled SDK Manager process must time out")
} catch let error as CleanupError {
    precondition(error.localizedDescription.contains("超时"), "The stalled tool must report a timeout")
}
precondition(DispatchTime.now() < managerProbeStart + .seconds(6), "The timeout must stop the local process")
print("PASS: local images and AVD protection, exact catalog revision and channel, archive scope, ambiguous and unsupported downloads, SDK Manager timeout")

do {
    let preview = AndroidImageCatalog.Archive.PreviewCache()
    var info = stat()
    precondition(lstat(bundle.path, &info) == 0)
    let identity = CleanupIdentity(info)
    let keys = (0...128).map { home.appendingPathComponent("preview-\($0)") }
    for key in keys {
        _ = try preview.result(for: key, identity: identity, archive: bundleMetadata) { true }
    }
    let hits = keys.filter { key in
        (try? preview.result(for: key, identity: identity, archive: bundleMetadata) {
            throw CocoaError(.fileReadUnknown)
        }) == true
    }
    precondition(hits.count == 128, "Cache overflow must evict only one entry")
    print("PASS: 129th preview preserves 128 entries")
}

do {
    let cache = AndroidImageCatalog.Archive.PreviewCache()
    var info = stat()
    precondition(lstat(bundle.path, &info) == 0)
    let identity = CleanupIdentity(info)
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    let owner = Task.detached {
        try cache.result(for: bundle, identity: identity, archive: bundleMetadata) {
            started.signal()
            return release.wait(timeout: .now() + 5) == .success
        }
    }
    precondition(started.wait(timeout: .now() + 3) == .success)
    let waiter = Task.detached {
        do {
            _ = try cache.result(for: bundle, identity: identity, archive: bundleMetadata) { false }
            return false
        } catch { return error is CancellationError }
    }
    try await Task.sleep(for: .milliseconds(50))
    waiter.cancel()
    let cancelled = await waiter.value
    release.signal()
    let valid = try await owner.value
    precondition(valid && cancelled && cache.digestCount == 1)
    print("PASS: cancelling a preview waiter leaves the active digest intact")
}
