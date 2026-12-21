import Foundation
import CryptoKit

let fm = FileManager.default
let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
let imageRoot = home.appendingPathComponent("Library/Android/sdk/system-images")
let avdRoot = home.appendingPathComponent(".android/avd")
try fm.createDirectory(at: avdRoot, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: home) }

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
    try fm.removeItem(at: images)
    let outside = home.appendingPathComponent("other-sdk-images", isDirectory: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: false)
    try fm.createSymbolicLink(at: images, withDestinationURL: outside)
    precondition((try? AndroidImageRemoval.restore(receipt, checkIdle: {})) == nil && receipt.canRestore)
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

    try AndroidImageRemoval.restore(receipt, checkIdle: {})
    let restored = try Data(contentsOf: verificationImage.appendingPathComponent("system.img"))
    precondition(restored == original && receipt.restored && !receipt.canRestore)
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
