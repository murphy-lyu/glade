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
        func reopenedScope() -> Set<ScanCategory> {
            ScanModel(cleanup: storage, defaults: UserDefaults(suiteName: suite)!).scope
        }
        precondition(model.scope == ScanCategory.defaults && !model.allScopeSelected)
        model.toggleAllScope()
        precondition(model.allScopeSelected && reopenedScope() == Set(ScanCategory.allCases))
        model.toggleScope(.desktop)
        precondition(!model.allScopeSelected && reopenedScope() == Set(ScanCategory.allCases).subtracting([.desktop]))
        model.toggleAllScope()
        model.toggleAllScope()
        precondition(model.scope.isEmpty && reopenedScope().isEmpty)
        model.scan()
        precondition(!model.running)
        for category in ScanCategory.defaults { model.toggleScope(category) }
        model.toggleScope(.runtimes)
        let savedScope = model.scope
        print("PASS: initial, all, partial and empty scan scopes persist across model recreation")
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
        model.toggleAllScope()
        precondition(model.scope == savedScope && reopenedScope() == savedScope)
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
        model.toggleScope(.downloads)
        model.toggleScope(.desktop)
        func download(_ name: String, manual: Bool = false, desktop: Bool = false) -> SpecialtyCandidate {
            let file = SpecialtyArtifact(url: root.appendingPathComponent(name), kind: .testPackage,
                                         identity: identity, parent: identity, fingerprint: name, bytes: 4096)
            return SpecialtyCandidate(url: file.url, kind: file.kind, bytes: file.bytes,
                                      artifact: manual ? nil : file, reason: "",
                                      manualArtifact: manual ? file : nil, desktop: desktop)
        }
        let one = download("one.apk"), two = download("two.apk")
        let keep = download("release.apk", manual: true), desk = download("desk.apk", desktop: true)
        let busy = SpecialtyCandidate(url: root.appendingPathComponent("busy.apk"), kind: .testPackage,
                                      bytes: 4096, artifact: nil, reason: "busy")
        let scan = HomeScan(artifacts: [one, two, keep, desk, busy], development: [a])
        model.applyScan(scan)
        let ids = scan.ids(for: .downloads)
        precondition(ids == [one.id, two.id, keep.id] && scan.eligible(.downloads) == 12288 && model.selection.isEmpty)
        model.toggleRuntime(a)
        model.toggleSelection([desk.id])
        model.toggleSelection([one.id, busy.id])
        precondition(model.selection == [desk.id])
        model.toggleSelection([keep.id])
        model.toggleSelection([one.id])
        precondition(model.selection.intersection(ids) == [one.id, keep.id])
        model.toggleSelection(ids)
        precondition(model.selection == [desk.id, keep.id, one.id, two.id])
        precondition(model.batch.bytes == 16384)
        model.toggleSelection(ids)
        precondition(model.selection == [desk.id] && model.runtimeSelection == [a.id])
        let single = HomeScan(artifacts: [keep, busy])
        model.applyScan(single)
        precondition(model.selection.isEmpty && single.ids(for: .downloads) == [keep.id])
        model.toggleSelection(single.ids(for: .downloads))
        precondition(model.selection == [keep.id] && model.batch.bytes == 4096)
        model.toggleSelection(single.ids(for: .downloads))
        precondition(model.selection.isEmpty && model.batch.bytes == 0)
        print("PASS: manual-only category, select all, partial, blocked files, desktop and runtime independence")
        print("PASS: independent files and runtimes, totals, stale confirmation, scope reset")
    }
}
