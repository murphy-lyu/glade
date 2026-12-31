import Foundation

let inventory = Data("""
{"runtimes":[
  {"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-17-0","name":"iOS 17.0","platform":"iOS","version":"17.0","buildversion":"21A","bundlePath":"/runtimes/older","isAvailable":true},
  {"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-0","name":"iOS 18.0","platform":"iOS","version":"18.0","buildversion":"22A","bundlePath":"/runtimes/referenced","isAvailable":true},
  {"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-19-0","name":"iOS 19.0","platform":"iOS","version":"19.0","buildversion":"23A","bundlePath":"/runtimes/latest","isAvailable":true},
  {"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-0-variant","name":"iOS 18.0","platform":"iOS","version":"18.0","buildversion":"22B","bundlePath":"/runtimes/variant","isAvailable":true}
],"devices":{
  "com.apple.CoreSimulator.SimRuntime.iOS-18-0":[{"state":"Shutdown"}]
}}
""".utf8)
let images = Data("""
{
 "2B193A55-2ED6-4F14-AF85-59D692B85450":{"identifier":"2B193A55-2ED6-4F14-AF85-59D692B85450","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-17-0","build":"21A","version":"17.0","runtimeBundlePath":"/runtimes/older","path":"/images/older","sizeBytes":100,"lastUsedAt":"2026-01-01T00:00:00Z","deletable":true,"state":"Ready"},
 "referenced":{"runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-0","build":"22A","runtimeBundlePath":"/runtimes/referenced","path":"/images/referenced","sizeBytes":200,"lastUsedAt":"2026-01-01T00:00:00Z","deletable":true,"state":"Ready"},
 "latest":{"runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-19-0","build":"23A","runtimeBundlePath":"/runtimes/latest","path":"/images/latest","sizeBytes":300,"lastUsedAt":"2026-01-01T00:00:00Z","deletable":true,"state":"Ready"},
 "FDCFF44C-4161-4462-9265-1123E48E214B":{"identifier":"FDCFF44C-4161-4462-9265-1123E48E214B","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-0-variant","build":"22B","version":"18.0","runtimeBundlePath":"/runtimes/variant","path":"/images/variant","sizeBytes":400,"lastUsedAt":"2026-01-01T00:00:00Z","deletable":true,"state":"Ready"}
}
""".utf8)
let time = ISO8601DateFormatter().date(from: "2026-12-18T00:00:00Z")!
let results = AppleSimulatorRuntimes.inspect(listing: inventory, images: images, now: time)
precondition(results.count == 4)
precondition(results.map(\.bytes) == [100, 200, 300, 400])
precondition(results.filter(\.canPreview).map(\.path) == ["/images/older", "/images/variant"])
precondition(results[1].simulatorCount == 1 && !results[1].canPreview)
precondition(results[3].canPreview && !results[3].runtimeSelectable)
let identity = results[0].appleRuntime!
let commandOutput = "Would delete P: 2B193A55-2ED6-4F14-AF85-59D692B85450 iOS (17.0 - 21A) (Ready)"
precondition(identity.matchesDryRun(Data((commandOutput + "\n").utf8)))
precondition(!identity.matchesDryRun(Data((commandOutput + "\n" + commandOutput).utf8)))
precondition(!identity.matchesDryRun(Data(commandOutput.replacingOccurrences(of: "21A", with: "21B").utf8)))
precondition(!identity.matchesDryRun(Data(commandOutput.replacingOccurrences(of: "Ready", with: "Unusable").utf8)))
let mismatchedIdentity = Data(String(decoding: images, as: UTF8.self)
    .replacingOccurrences(of: "\"identifier\":\"2B193A55-2ED6-4F14-AF85-59D692B85450\"",
                          with: "\"identifier\":\"FDCFF44C-4161-4462-9265-1123E48E214B\"").utf8)
precondition(!AppleSimulatorRuntimes.inspect(listing: inventory, images: mismatchedIdentity, now: time)[0].canPreview)

let inUse = Data(String(decoding: inventory, as: UTF8.self)
    .replacingOccurrences(of: "Shutdown", with: "Booted").utf8)
precondition(AppleSimulatorRuntimes.inspect(listing: inUse, images: images, now: time)[1]
    .recommendation.contains("正在运行"))

let missingDevices = Data("{\"runtimes\":[]}".utf8)
precondition(AppleSimulatorRuntimes.inspect(listing: missingDevices, images: images, now: time)
    .allSatisfy { !$0.canPreview })
precondition(AppleSimulatorRuntimes.inspect(listing: inventory, images: nil, now: time)
    .allSatisfy { !$0.canPreview })

let mismatchedBuilds = Data(String(decoding: images, as: UTF8.self)
    .replacingOccurrences(of: "\"21A\"", with: "\"unexpected\"").utf8)
let ignored = AppleSimulatorRuntimes.inspect(listing: inventory, images: mismatchedBuilds, now: time)
precondition(ignored[0].bytes == nil && !ignored[0].canPreview)
precondition(ignored.last?.title == "未匹配的模拟器映像" && ignored.last?.canPreview == false)

var duplicatedImages = try JSONSerialization.jsonObject(with: images) as! [String: [String: Any]]
let duplicateID = "76297C81-BD5A-4715-877F-BBE7E984C747"
var duplicate = duplicatedImages[identity.uuid.uuidString]!
duplicate["identifier"] = duplicateID
duplicate["state"] = "Unusable"
duplicatedImages[duplicateID] = duplicate
let withDuplicate = AppleSimulatorRuntimes.inspect(listing: inventory,
    images: try JSONSerialization.data(withJSONObject: duplicatedImages), now: time)
precondition(withDuplicate.count == results.count && withDuplicate[0].path == "/images/older")
precondition(withDuplicate[0].bytes == 100 && !withDuplicate[0].canPreview && withDuplicate[0].appleRuntime == nil)
precondition(withDuplicate[0].recommendation.contains("运行时身份有重叠"))

let unprovenUsage = Data(String(decoding: images, as: UTF8.self)
    .replacingOccurrences(of: "2026-01-01T00:00:00Z", with: "0001-01-01T00:00:00Z").utf8)
precondition(AppleSimulatorRuntimes.inspect(listing: inventory, images: unprovenUsage, now: time)
    .allSatisfy { !$0.runtimeSelectable })

func review(dryRunHelp: Bool, devices: Data = inventory) throws -> ([DevelopmentCleanupItem], [[String]]) {
    var commands: [[String]] = []
    let result = try AppleSimulatorRuntimes.scan(now: time) { args, includesHelp in
        commands.append(args)
        switch args {
        case ["list", "-j"]: return devices
        case ["runtime", "list", "-j"]: return images
        case ["help", "runtime"]:
            precondition(includesHelp)
            let help = dryRunHelp ? "delete (<identifier>|--outdated) [--dry-run]" : "delete (<identifier>|--outdated)"
            return Data(help.utf8)
        case ["runtime", "delete", results[3].appleRuntime!.uuid.uuidString, "--dry-run"]:
            return Data("Would delete P: FDCFF44C-4161-4462-9265-1123E48E214B iOS (18.0 - 22B) (Ready)".utf8)
        case ["runtime", "delete", identity.uuid.uuidString, "--dry-run"]:
            precondition(!includesHelp)
            return Data(commandOutput.utf8)
        default: fatalError("Unexpected simctl command: \(args)")
        }
    }
    return (result, commands)
}
let supported = try review(dryRunHelp: true)
precondition(supported.0[0].canPreview && supported.0[0].detail.contains("系统预演"))
precondition(supported.1.contains(["runtime", "delete", identity.uuid.uuidString, "--dry-run"]))
let unsupported = try review(dryRunHelp: false)
precondition(!unsupported.0[0].canPreview && !unsupported.1.contains(where: { $0.contains("delete") }))
let occupied = Data(String(decoding: inventory, as: UTF8.self).replacingOccurrences(of: "\"devices\":{", with:
    "\"devices\":{\"com.apple.CoreSimulator.SimRuntime.iOS-17-0\":[{\"state\":\"Shutdown\"}],").utf8)
let protected = try review(dryRunHelp: true, devices: occupied)
precondition(protected.0[0].canPreview && protected.0[0].recommendation.contains("关联 1 台模拟器"))
let booted = try review(dryRunHelp: true, devices: Data(String(decoding: occupied, as: UTF8.self)
    .replacingOccurrences(of: "Shutdown", with: "Booted").utf8))
precondition(!booted.0[0].canPreview)
var selected = protected.0[0]
selected.runtimeDownloadBytes = 700
var variant = protected.0[3]
variant.runtimeDownloadBytes = 900
func verifyBlocked(_ stale: [DevelopmentCleanupItem], busy: Bool = false) {
    do {
        _ = try AppleSimulatorRuntimes.remove([selected], refresh: { _ in stale }, confirm: { _,_ in }, busy: { busy },
            request: { _,_ in fatalError("Blocked action reached simctl") })
        fatalError("Unexpected success")
    } catch { precondition(error is CleanupError) }
}
verifyBlocked(booted.0)
verifyBlocked(protected.0, busy: true)
verifyBlocked(unsupported.0)
verifyBlocked([variant])
verifyBlocked(supported.0)
do {
    _ = try AppleSimulatorRuntimes.remove([selected], refresh: { _ in protected.0 },
        confirm: { _,_ in throw CleanupError("late boot") }, busy: { false },
        request: { _,_ in fatalError("Device booted after dry run") })
    fatalError("Expected late boot guard")
} catch { precondition(error.localizedDescription == "late boot") }
// Use the same cooperative signal as the mixed cleanup footer.
for phase in ["before", "preflight", "during", "second-preflight", "unverified"] {
    let signal = DispatchWorkItem {}
    if phase == "before" { signal.cancel() }
    var probes = 0
    var deletes = [String]()
    var lists = 0
    do {
        _ = try AppleSimulatorRuntimes.remove([selected, variant], stop: { signal.isCancelled }, refresh: { _ in
            probes += 1
            return protected.0
        }, confirm: { _,_ in }, busy: {
            if phase == "preflight" || (phase == "second-preflight" && probes == 2) { signal.cancel() }
            return false
        }, request: { args,_ in
            if args == ["runtime", "list", "-j"] {
                lists += 1
                return phase == "unverified" ? images : Data("{}".utf8)
            }
            deletes.append(args.last!)
            if phase == "during" || phase == "unverified" { signal.cancel() }
            return Data()
        })
        preconditionFailure("continued after stop")
    } catch {
        let started = phase != "before" && phase != "preflight"
        precondition(probes == (phase == "before" ? 0 : phase == "second-preflight" ? 2 : 1))
        precondition(deletes == (started ? [selected.appleRuntime!.uuid.uuidString] : []) && lists == deletes.count)
        let expected = phase == "unverified" ? L("未能确认移除结果，请重新扫描。")
            : (started ? L("已移除 %@ 个运行时。", 1.formatted()) + " " : "") + CleanupError.stopped.localizedDescription
        precondition(error.localizedDescription == expected)
    }
}
print("PASS: stop before, during and between runtime operations, preserving verification and partial counts")
var attempted: [[String]] = []
let count = try AppleSimulatorRuntimes.remove([selected, variant], refresh: { _ in protected.0 }, confirm: { _,_ in }, busy: { false }) { args,_ in
    if args == ["runtime", "list", "-j"] { return Data("{}".utf8) }
    attempted.append(args)
    return Data()
}
precondition(count == 2 && attempted == [selected, variant].map { ["runtime", "delete", $0.appleRuntime!.uuid.uuidString] })
do {
    _ = try AppleSimulatorRuntimes.remove([selected], refresh: { _ in protected.0 }, confirm: { _,_ in }, busy: { false }) { args,_ in
        args == ["runtime", "list", "-j"] ? images : Data()
    }
    fatalError("Still-installed runtime reported removed")
} catch { precondition(error is CleanupError) }


let custom = URL(fileURLWithPath: "/path/to/isolated device set", isDirectory: true)
func reviewCustomSet(_ response: Data?) throws -> [DevelopmentCleanupItem] {
    try AppleSimulatorRuntimes.scan(now: time, sets: .init(paths: [custom])) { args, _ in
        switch args {
        case ["list", "-j"]: return inventory
        case ["runtime", "list", "-j"]: return images
        case ["--set", custom.path, "list", "devices", "-j"]: return response
        case ["help", "runtime"]: return Data("delete (<identifier>) [--dry-run]".utf8)
        case ["runtime", "delete", identity.uuid.uuidString, "--dry-run"]: return Data(commandOutput.utf8)
        default: return nil
        }
    }
}
let extra = try reviewCustomSet(Data("""
{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-17-0":[{"state":"Shutdown"}]}}
""".utf8))
precondition(extra[0].canPreview && extra[0].detail.contains("1 条引用"))
let unreadable = try reviewCustomSet(nil)
precondition(!unreadable[0].canPreview && unreadable[0].recommendation.contains("无法完整核对"))
let invalid = try reviewCustomSet(Data("{}".utf8))
precondition(!invalid[0].canPreview)

let fs = FileManager.default
let home = fs.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Glade-Device-Check-\(UUID())")
try fs.createDirectory(at: home, withIntermediateDirectories: false)
defer { try? fs.removeItem(at: home) }
let previews = home.appendingPathComponent("Library/Developer/Xcode/UserData/Previews/Simulator Devices", isDirectory: true)
let uuid = UUID().uuidString
let device = previews.appendingPathComponent(uuid, isDirectory: true)
try fs.createDirectory(at: device, withIntermediateDirectories: true)
try PropertyListSerialization.data(fromPropertyList: ["UDID": uuid, "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-17-0"],
    format: .binary, options: 0).write(to: device.appendingPathComponent("device.plist"))
let discovered = AppleSimulatorRuntimes.DeviceSets.discover(home: home, environment: ["GLADE_SIMULATOR_DEVICE_SETS": previews.path])
precondition(discovered.complete && discovered.paths.map(\.path) == [previews.path])
let missing = AppleSimulatorRuntimes.DeviceSets.discover(home: home, environment: ["GLADE_SIMULATOR_DEVICE_SETS": home.path + "/missing"])
precondition(!missing.complete)

let listed = AppleSimulatorRuntimes.PreviewIdentity(uuid: UUID(), build: "21A100", version: "17.0", platform: "iOS", architectures: ["arm64"])
let wrongArchitecture = AppleSimulatorRuntimes.PreviewIdentity(uuid: UUID(), build: "21A100", version: "17.0", platform: "iOS", architectures: ["arm64", "x86_64"])
let wrongBuild = AppleSimulatorRuntimes.PreviewIdentity(uuid: UUID(), build: "21A101", version: "17.0", platform: "iOS", architectures: ["arm64"])
let listing: [String: Any] = ["category": "simulator", "platform": "com.apple.platform.iphoneos",
    "simulatorVersion": ["buildUpdate": "21A100", "version": "17.0"], "fileSize": 700, "architectures": ["arm64"]]
let localCatalog = try PropertyListSerialization.data(fromPropertyList: ["downloadables": [listing]], format: .binary, options: 0)
precondition(AppleRuntimeCatalog.listedSizes(in: localCatalog, matching: [listed, wrongArchitecture, wrongBuild]) == [listed: 700])
let ambiguousCatalog = try PropertyListSerialization.data(fromPropertyList: ["downloadables": [listing, listing]], format: .binary, options: 0)
precondition(AppleRuntimeCatalog.listedSizes(in: ambiguousCatalog, matching: [listed]) == [:])

if let path = CommandLine.arguments.dropFirst().first {
    let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
    let identities = Set(["24B8117", "24B91016s"].map {
        AppleSimulatorRuntimes.PreviewIdentity(uuid: UUID(), build: $0, version: "27.2", platform: "iOS", architectures: ["arm64"])
    })
    let matches = AppleRuntimeCatalog.listedSizes(in: bytes, matching: identities)
    precondition(matches?.count == 2)
    print("PASS: official Apple index identifies both installed iOS 27.2 ARM64 builds uniquely")
}
print("PASS: runtime image identity, manual selection, shutdown, build and late-use guards, scoped removal and incomplete evidence")
