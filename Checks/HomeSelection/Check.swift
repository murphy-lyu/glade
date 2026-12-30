import Foundation

@main
enum HomeSelectionCheck {
    @MainActor static func main() {
        let suite = "glade-selection-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
        let storage = CleanupStorage(source: root, trash: root, journal: root, usesSystemTrash: false)
        let model = ScanModel(cleanup: storage, defaults: defaults)
        model.toggleScope(.runtimes)
        var info = stat()
        info.st_blocks = 8
        let identity = CleanupIdentity(info)
        let plan = CleanupPlan(id: UUID(), created: Date(), source: root, directory: identity,
                               entries: [CleanupEntry(name: "cache", identity: identity)], eligibleCount: 3)
        let archive = SpecialtyArtifact(url: root.appendingPathComponent("sdk.zip"), kind: .ndk27,
                                        identity: identity, parent: identity, fingerprint: "demo", bytes: 8192)
        let row = SpecialtyCandidate(url: archive.url, kind: archive.kind, bytes: archive.bytes,
                                     artifact: archive, reason: "")
        func runtime(_ key: String) -> DevelopmentCleanupItem {
            DevelopmentCleanupItem(kind: .appleRuntime, title: key, detail: "", path: key, bytes: 8_000_000_000,
                recommendation: "", canPreview: true, appleRuntime: .init(uuid: UUID(), build: key,
                version: "27.2", platform: "iOS", architectures: nil), runtimeDownloadBytes: 1)
        }
        let a = runtime("A"), b = runtime("B")
        model.applyScan(HomeScan(plans: [plan], artifacts: [row], development: [a, b]))
        model.toggleSelection([archive.id])
        let files: Set<String> = [plan.source.path, archive.id]
        precondition(model.selection == files)
        model.toggleRuntime(a)
        model.toggleRuntime(b)
        let preview = model.homeSelection
        precondition(model.selection == files && preview.mixed && preview.count == 4)
        precondition(preview.bytes == plan.bytes + archive.bytes + 16_000_000_000)
        precondition(preview.matches(model.homeSelection))
        model.toggleSelection(files)
        precondition(model.selectedRuntimes.count == 2 && model.homeSelection.bytes == 16_000_000_000)
        precondition(!preview.matches(model.homeSelection))
        model.toggleSelection([archive.id])
        model.toggleSelection([plan.source.path])
        precondition(preview.matches(model.homeSelection))
        model.toggleRuntime(a)
        precondition(model.runtimeSelection == [b.id] && model.selection == files)
        model.toggleRuntime(runtime("unknown"))
        precondition(model.runtimeSelection == [b.id])
        model.toggleRuntime(b)
        precondition(model.selection == files && !model.homeSelection.mixed && model.homeSelection.count == 2)
        model.editScope()
        precondition(model.homeSelection.count == 0)
        print("PASS: independent files and runtimes, totals, stale confirmation, scope reset")
    }
}
