import SwiftUI
import AppKit

@main
enum EntryPoint {
    @MainActor static func main() async {
        let arguments = CommandLine.arguments
        if let option = arguments.firstIndex(of: "--project-space") {
            do {
                let operands = Array(arguments.dropFirst(option + 1))
                guard (1...2).contains(operands.count) else {
                    throw CocoaError(.fileReadInvalidFileName, userInfo: [
                        NSLocalizedDescriptionKey: "Usage: Glade --project-space PROJECT [PREVIOUS_REPORT.json]"
                    ])
                }
                let root = URL(fileURLWithPath: operands[0], isDirectory: true)
                let previous = try operands.dropFirst().first.map {
                    try JSONDecoder().decode(ProjectSpaceBaseline.self,
                                             from: Data(contentsOf: URL(fileURLWithPath: $0))).snapshot
                }
                let report = ProjectSpaceReport(usage: try ProjectUsage.scan(root), previous: previous)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(report), as: UTF8.self))
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        if let option = arguments.firstIndex(of: "--project-usage") {
            do {
                guard arguments.indices.contains(option + 1) else {
                    throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: L("用法：Glade --project-usage 项目路径 [子目录名 …]")])
                }
                let project = try ProjectInspection.scan(URL(fileURLWithPath: arguments[option + 1], isDirectory: true))
                let usage = project.usage
                var folder = 0
                var levels: [ProjectUsageLevel] = []
                for child in arguments.dropFirst(option + 2) {
                    levels.append(ProjectUsageLevel(project: project, index: folder))
                    guard let next = usage.folders[folder].children.first(where: {
                        usage.folders[$0].url.lastPathComponent == child
                    }) else {
                        throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: L("未在当前层找到子目录：%@", child)])
                    }
                    folder = next
                }
                levels.append(ProjectUsageLevel(project: project, index: folder))
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(levels), as: UTF8.self))
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        if arguments.contains("--development-cleanup") {
            do {
                let findings = try await DevelopmentCleanupInventory.scan()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(findings), as: UTF8.self))
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        if arguments.contains("--scan") {
            do {
                let result = try Scanner.run(gradleHome: configuredHome("GRADLE_USER_HOME"), codexHome: configuredHome("CODEX_HOME"))
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(result), as: UTF8.self))
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                exit(1)
            }
            return
        }
        runApplication(arguments: arguments)
    }

    @MainActor private static func runApplication(arguments: [String]) {
        let app = NSApplication.shared
        let debugDisplay = CommandLine.arguments.dropFirst().first { $0.hasPrefix("--debug-display=") }
            .map { String($0.dropFirst("--debug-display=".count)) }
        let debugProject = arguments.first { $0.hasPrefix("--debug-project=") }
            .map { URL(fileURLWithPath: String($0.dropFirst("--debug-project=".count)), isDirectory: true) }
        let reviewPaths = arguments.filter { $0.hasPrefix("--specialty-review=") }
            .map { URL(fileURLWithPath: String($0.dropFirst("--specialty-review=".count))) }
        let controller = MenuBarController(debugDisplay: debugDisplay, debugProject: debugProject,
                                           specialtyReviewPaths: debugDisplay == nil ? [] : reviewPaths,
                                           debugPopover: arguments.contains("--debug-popover"))
        app.setActivationPolicy(controller.preferences.dockVisible ? .regular : .accessory)
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}

private struct ProjectSpaceBaseline: Decodable {
    let snapshot: ProjectSpaceSnapshot
}

private struct ProjectUsageLevel: Encodable {
    let path: String
    let bytes: Int64
    let skipped: Int
    let reachedLimit: Bool
    let rows: [ProjectUsage.Row]
    let gradle: GradleProjectUsage?

    init(project: ProjectInspection, index: Int) {
        let usage = project.usage
        gradle = index == 0 ? project.gradle : nil
        path = usage.folders[index].url.path
        bytes = usage.folders[index].bytes
        skipped = usage.skipped
        reachedLimit = usage.reachedLimit
        rows = usage.rows(in: index)
    }
}

@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: ScanModel
    private let scheduledChecks: ScheduledChecks
    let preferences: GladePreferences
    private let popover = NSPopover()
    private var item: NSStatusItem?
    private var fallback: NSWindow?
    private var directoryPicker: NSOpenPanel?
    private var localPopoverMonitor: Any?
    private var globalPopoverMonitor: Any?
    private let debugDisplay: String?
    private let debugProject: URL?
    private let debugPopover: Bool

    init(debugDisplay: String?, debugProject: URL?, specialtyReviewPaths: [URL], debugPopover: Bool) {
        model = ScanModel(specialtyReviewPaths: specialtyReviewPaths)
        let scheduledChecks = ScheduledChecks()
        self.scheduledChecks = scheduledChecks
        preferences = GladePreferences(scheduledChecks: scheduledChecks)
        self.debugDisplay = debugDisplay
        self.debugProject = debugDisplay == nil ? nil : debugProject
        self.debugPopover = debugDisplay != nil && debugPopover
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let debugProject { model.scanProject(debugProject) }
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item = statusItem
        if let button = statusItem.button {
            button.image = preferences.menuBarImage
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("Glade")
            button.toolTip = "Glade"
            button.target = self
            button.action = #selector(togglePanel)
        }
        preferences.menuBarIconChanged = { [weak self] in
            guard let self else { return }
            self.item?.button?.image = self.preferences.menuBarImage
        }
        popover.behavior = .applicationDefined
        popover.delegate = self
        popover.contentViewController = makeHost()
        popover.contentSize = Panel.size
        scheduledChecks.canCheck = { [weak model = self.model] in
            guard let model else { return false }
            return !model.running && !model.projectRunning && !model.developmentLoading && !model.cleanupRunning
        }
        scheduledChecks.showSettings = { [weak self] in self?.openPreferences(.scheduled) }
        if !model.specialtyReadOnly { scheduledChecks.start() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.showPanel() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !preferences.focusVisibleWindow() && !popover.isShown { showPanel() }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.cleanupWriting ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        scheduledChecks.stop()
        model.discardAndroidRecovery()
    }

    @objc private func togglePanel() {
        if debugPopover, let debugDisplay {
            let mouse = NSEvent.mouseLocation
            let eventDisplay = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            NSLog("Glade status click: cursor=%@, position=%@, event=%@, anchor=%@, shown=%@",
                  eventDisplay?.localizedName ?? "unknown", NSStringFromPoint(mouse),
                  String(describing: NSApp.currentEvent?.type),
                  item?.button?.window?.screen?.localizedName ?? "unknown", String(popover.isShown))
            if popover.isShown {
                popover.performClose(nil)
                NSLog("Glade native popover after toggle: shown=%@", String(popover.isShown))
            } else if !showStatusPopover(on: debugDisplay) {
                NSLog("Glade: status item could not open a native popover on %@", debugDisplay)
            }
        } else if debugDisplay != nil && fallback?.isVisible == true {
            fallback?.orderOut(nil)
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        if let debugDisplay {
            if debugPopover && showStatusPopover(on: debugDisplay) { return }
            guard let screen = NSScreen.screens.first(where: { $0.localizedName == debugDisplay }) else {
                NSLog("Glade: debug display unavailable: %@", debugDisplay)
                return
            }
            let panel = fallback ?? makeFallbackPanel()
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2,
                                         y: frame.midY - panel.frame.height / 2))
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            NSLog("Glade debug window: display=%@, visible=%@, key=%@, frame=%@",
                  panel.screen?.localizedName ?? "unknown", String(panel.isVisible),
                  String(panel.isKeyWindow), NSStringFromRect(panel.frame))
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        if !showStatusPopover() {
            let panel = fallback ?? makeFallbackPanel()
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    @discardableResult
    private func showStatusPopover(on display: String? = nil) -> Bool {
        guard let button = item?.button, let window = button.window, window.isVisible,
              NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }),
              display == nil || window.screen?.localizedName == display else { return false }
        fallback?.orderOut(nil)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        let panel = popover.contentViewController?.view.window
        panel?.makeKey()
        if popover.isShown { monitorPopoverDismissal() }
        NSLog("Glade native popover: requested=%@, actual=%@, frame=%@",
              display ?? "status item", panel?.screen?.localizedName ?? "unknown",
              NSStringFromRect(panel?.frame ?? .zero))
        return popover.isShown
    }

    private func monitorPopoverDismissal() {
        guard localPopoverMonitor == nil else { return }
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localPopoverMonitor = NSEvent.addLocalMonitorForEvents(matching: buttons.union(.keyDown)) { [weak self] event in
            guard let self, self.directoryPicker == nil else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 && event.window === self.popover.contentViewController?.view.window {
                    self.popover.performClose(nil)
                    return nil
                }
            } else {
                self.dismissPopoverOutside(NSEvent.mouseLocation)
            }
            return event
        }
        globalPopoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: buttons) { [weak self] _ in
            self?.dismissPopoverOutside(NSEvent.mouseLocation)
        }
    }

    private func dismissPopoverOutside(_ point: NSPoint) {
        guard directoryPicker == nil, popover.isShown, let panel = popover.contentViewController?.view.window,
              !panel.frame.contains(point) else { return }
        if let button = item?.button, let anchor = button.window,
           anchor.convertToScreen(button.convert(button.bounds, to: nil)).contains(point) {
            return
        }
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        if let localPopoverMonitor { NSEvent.removeMonitor(localPopoverMonitor) }
        if let globalPopoverMonitor { NSEvent.removeMonitor(globalPopoverMonitor) }
        localPopoverMonitor = nil
        globalPopoverMonitor = nil
    }

    private func makeHost() -> NSHostingController<Panel> {
        NSHostingController(rootView: Panel(model: model, preferences: preferences, startsInProject: debugProject != nil,
                                            showPreferences: { [weak self] page in self?.openPreferences(page) }) { [weak self] completion in
            self?.chooseProject(completion)
        })
    }

    private func openPreferences(_ page: GladePreferences.Page) {
        let parent = popover.isShown ? popover.contentViewController?.view.window : fallback
        preferences.show(page, parent: parent)
    }

    private func chooseProject(_ completion: @escaping (URL) -> Void) {
        guard directoryPicker == nil else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = L("盘点")
        picker.directoryURL = model.projectRoot?.deletingLastPathComponent()
        directoryPicker = picker
        picker.begin { [weak self] response in
            guard let self else { return }
            self.directoryPicker = nil
            if self.popover.isShown { self.popover.contentViewController?.view.window?.makeKey() }
            if response == .OK, let url = picker.url { completion(url) }
        }
    }

    private func makeFallbackPanel() -> NSWindow {
        let rect = NSRect(origin: .zero, size: Panel.size)
        let window: NSWindow
        if let debugDisplay {
            window = NSWindow(contentRect: rect, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Glade · \(debugDisplay)"
            window.collectionBehavior = [.moveToActiveSpace]
        } else {
            window = NSPanel(contentRect: rect, styleMask: [.titled, .closable, .utilityWindow],
                             backing: .buffered, defer: false)
            window.title = "Glade"
        }
        let host = makeHost()
        host.sizingOptions = []
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentViewController = host
        window.setContentSize(Panel.size)
        window.isReleasedWhenClosed = false
        fallback = window
        return window
    }

}

private func configuredHome(_ key: String) -> URL? {
    guard let path = ProcessInfo.processInfo.environment[key], path.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
}

@MainActor
final class ScanModel: ObservableObject {
    @Published var result: ScanResult?
    @Published var running = false
    @Published var error: String?
    @Published private(set) var selected = Set<URL>()
    @Published private(set) var cleanupPlan: CleanupPlan?
    @Published private(set) var gradleCacheWaiting = false
    @Published private(set) var cleanupReceipts: [CleanupReceipt] = []
    private enum CleanupActivity { case preview, move, restore, history }
    @Published private var cleanupActivity: CleanupActivity?
    @Published private(set) var cleanupMessage: String?
    @Published private(set) var cleanupHistoryMessage: String?
    var cleanupRunning: Bool { cleanupActivity != nil }
    var cleanupHistoryRunning: Bool { cleanupActivity == .history || cleanupActivity == .restore }
    var cleanupMoving: Bool { cleanupActivity == .move }
    var cleanupWriting: Bool { cleanupMoving || cleanupActivity == .restore }
    @Published private(set) var specialtyCandidates: [SpecialtyCandidate] = []
    @Published private(set) var specialtyReceipts: [SpecialtyReceipt] = []
    @Published private(set) var specialtySelection = Set<String>()
    @Published private(set) var specialtyLoading = false
    let specialtyReviewPaths: [URL]
    var specialtyReadOnly: Bool { !specialtyReviewPaths.isEmpty }
    @Published private(set) var specialtyChecked = false
    @Published private(set) var specialtyPartial = false

    private let cleanup: CleanupStorage
    private let inventory: @Sendable () throws -> ScanResult
    private var task: Task<Void, Never>?
    @Published private(set) var repositories: [GitRepository] = []
    @Published private(set) var repositoriesLoading = false
    @Published private(set) var repositoriesLimited = false
    @Published private(set) var project: ProjectInspection?
    @Published private(set) var projectSpace: ProjectSpaceReport?
    @Published private(set) var projectRoot: URL?
    @Published private(set) var projectRunning = false
    @Published private(set) var projectError: String?
    private var projectTask: Task<Void, Never>?
    private var projectRequest: UUID?
    private let projectSpaceKey = "projectSpaceBaselinesV1"

    init(cleanup: CleanupStorage = .personal, specialtyReviewPaths: [URL] = [], inventory: @escaping @Sendable () throws -> ScanResult = {
        try Scanner.run(gradleHome: configuredHome("GRADLE_USER_HOME"), codexHome: configuredHome("CODEX_HOME"))
    }) {
        self.cleanup = cleanup
        self.inventory = inventory
        self.specialtyReviewPaths = specialtyReviewPaths
    }

    struct ProjectSummary {
        let bytes: Int64
        let partial: Bool
    }

    @Published private(set) var suggestedProjects: [GitRepository]?
    @Published private(set) var discoveringProjects = false
    @Published private(set) var suggestedProjectSizes: [String: ProjectSummary] = [:]

    func discoverProjects() {
        guard suggestedProjects == nil && !discoveringProjects else { return }
        discoveringProjects = true
        let current = projectRoot
        Task {
            var discovered: [String: GitRepository] = [:]
            await withTaskGroup(of: GitRepositoryInventory.self) { group in
                for location in GitRepositoryInventory.searchLocations {
                    group.addTask(priority: .utility) {
                        GitRepositoryInventory.scan(projectRoot: current, locations: [location])
                    }
                }
                for await result in group {
                    for item in result.repositories {
                        discovered[item.root.standardizedFileURL.path] = item
                    }
                    suggestedProjects = GitRepositoryInventory(repositories: Array(discovered.values)).sorted().repositories
                }
            }
            discoveringProjects = false
            for item in (suggestedProjects ?? []).prefix(8) {
                let path = item.root.standardizedFileURL.path
                guard suggestedProjectSizes[path] == nil else { continue }
                let probe = Task.detached(priority: .background) {
                    try? ProjectUsage.scan(item.root, limit: 40_000)
                }
                if let usage = await probe.value, suggestedProjectSizes[path] == nil {
                    suggestedProjectSizes[path] = ProjectSummary(
                        bytes: usage.folders[0].bytes, partial: usage.isPartial
                    )
                }
            }
        }
    }

    @Published private(set) var developmentItems: [DevelopmentCleanupItem]?
    @Published private(set) var developmentLoading = false
    @Published private(set) var androidRecoveryItem: String?
    @Published private(set) var androidRecovery: AndroidImageCatalog.RecoveryArchive?
    @Published private(set) var androidRecoveryError: String?
    @Published private(set) var androidReceipts: [AndroidImageRemoval.Receipt] = []
    private var androidRecoveryTask: Task<Void, Never>?
    @Published private(set) var developmentError: String?

    func scanDevelopmentCleanup() {
        guard !developmentLoading else { return }
        developmentLoading = true
        developmentError = nil
        let worker = Task.detached(priority: .utility) {
            try await DevelopmentCleanupInventory.scan()
        }
        Task {
            defer { developmentLoading = false }
            do {
                let items = try await worker.value
                if !cleanupWriting, let id = androidRecoveryItem,
                   !items.contains(where: { $0.id == id && $0.canPreview && $0.androidRecoverySource != nil }) {
                    discardAndroidRecovery()
                }
                developmentItems = items
            } catch {
                developmentItems = nil
                developmentError = error.localizedDescription
            }
        }
    }

    func prepareAndroidRecovery(_ item: DevelopmentCleanupItem) {
        guard !specialtyReadOnly, androidRecoveryTask == nil, !developmentLoading, !cleanupRunning, !running, item.canPreview,
              let package = item.androidPackage, let source = item.androidRecoverySource else { return }
        androidRecovery?.discard()
        androidRecovery = nil
        androidRecoveryError = nil
        androidRecoveryItem = item.id
        androidRecoveryTask = Task {
            defer { androidRecoveryTask = nil }
            do {
                let archive = try await AndroidImageCatalog.prepareRecovery(package, expected: source,
                    in: FileManager.default.temporaryDirectory)
                do {
                    let inventory = Task.detached(priority: .utility) {
                        let home = FileManager.default.homeDirectoryForCurrentUser
                        let before = try AndroidSystemImages.revalidatePreviews([item], home: home)
                        guard before.first?.canPreview == true else { return before }
                        guard try AndroidImageContents.verifyInstalledImage(item, against: archive) else {
                            throw CleanupError(L("镜像包含无法核实的内容，已保留。"))
                        }
                        return try AndroidSystemImages.revalidatePreviews([item], home: home)
                    }
                    let fresh = try await withTaskCancellationHandler {
                        try await inventory.value
                    } onCancel: {
                        inventory.cancel()
                    }
                    try Task.checkCancellation()
                    guard fresh.first?.canPreview == true else {
                        developmentItems = developmentItems?.map { $0.id == item.id ? (fresh.first ?? $0) : $0 }
                        androidRecoveryItem = nil
                        archive.discard()
                        return
                    }
                    androidRecovery = archive
                } catch {
                    archive.discard()
                    throw error
                }
            } catch {
                if Task.isCancelled { androidRecoveryItem = nil }
                else { androidRecoveryError = error.localizedDescription }
            }
        }
    }

    func discardAndroidRecovery() {
        androidRecoveryTask?.cancel()
        androidRecovery?.discard()
        androidRecovery = nil
        androidRecoveryItem = nil
        androidRecoveryError = nil
    }

    func removeAndroidImage(_ item: DevelopmentCleanupItem) {
        guard !specialtyReadOnly, !cleanupRunning, !running, !developmentLoading,
              androidRecoveryItem == item.id, let recovery = androidRecovery else { return }
        cleanupPlan = nil
        runCleanup(activity: .move, refreshInventory: true) { _ in
            let result = Result {
                try AndroidImageRemoval.remove(item, recovery: recovery, home: FileManager.default.homeDirectoryForCurrentUser)
            }
            return (result, AndroidImageRemoval.receipts(in: AndroidSystemImages.recoverySDKRoots()))
        } finished: { result, receipts in
            self.androidReceipts = receipts
            switch result {
            case .success:
                self.discardAndroidRecovery()
                self.cleanupMessage = L("已卸载 Android 系统镜像，可从清理记录恢复。")
            case .failure(let error): self.cleanupMessage = error.localizedDescription
            }
            self.scanDevelopmentCleanup()
        }
    }

    func clearCleanupSelection() {
        guard !cleanupRunning, !running else { return }
        selected.removeAll()
        cleanupPlan = nil
        gradleCacheWaiting = false
    }

    func restoreAndroidImage(_ receipt: AndroidImageRemoval.Receipt) {
        guard !specialtyReadOnly, !cleanupRunning, !running else { return }
        cleanupPlan = nil
        runCleanup(activity: .restore, refreshInventory: true) { _ in
            let result = Result { try AndroidImageRemoval.restore(receipt) }
            return (result, AndroidImageRemoval.receipts(in: AndroidSystemImages.recoverySDKRoots()))
        } finished: { result, receipts in
            self.androidReceipts = receipts
            switch result {
            case .success: self.cleanupMessage = L("已原位恢复 Android 系统镜像。")
            case .failure(let error): self.cleanupMessage = error.localizedDescription
            }
            self.scanDevelopmentCleanup()
        }
    }

    func loadRepositories() {
        guard !repositoriesLoading else { return }
        repositoriesLoading = true
        let current = projectRoot
        let worker = Task.detached(priority: .utility) { GitRepositoryInventory.scan(projectRoot: current) }
        Task {
            let inventory = await worker.value
            repositories = inventory.repositories
            repositoriesLimited = inventory.limited
            repositoriesLoading = false
        }
    }

    func scanProject(_ root: URL) {
        projectTask?.cancel()
        let request = UUID()
        projectRequest = request
        projectRoot = root
        project = nil
        projectSpace = nil
        projectError = nil
        projectRunning = true
        let stored = UserDefaults.standard.data(forKey: projectSpaceKey)
        let baselines = stored.flatMap { try? JSONDecoder().decode([String: ProjectSpaceSnapshot].self, from: $0) } ?? [:]
        let baseline = baselines[root.standardizedFileURL.path]
        let worker = Task.detached(priority: .utility) {
            let inspection = try ProjectInspection.scan(root)
            return (inspection, ProjectSpaceReport(usage: inspection.usage, previous: baseline))
        }
        projectTask = Task {
            defer {
                if projectRequest == request {
                    projectRunning = false
                    projectTask = nil
                }
            }
            do {
                let (result, report) = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard projectRequest == request else { return }
                project = result
                projectSpace = report
                if !report.snapshot.partial {
                    var updated = baselines
                    updated[report.snapshot.root] = report.snapshot
                    let recent = updated.values.sorted { $0.measuredAt > $1.measuredAt }.prefix(32)
                    if let encoded = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: recent.map { ($0.root, $0) })) {
                        UserDefaults.standard.set(encoded, forKey: projectSpaceKey)
                    }
                }
                suggestedProjectSizes[root.standardizedFileURL.path] = ProjectSummary(
                    bytes: result.usage.folders[0].bytes, partial: result.usage.isPartial
                )
            } catch is CancellationError {
                if projectRequest == request { projectError = L("项目盘点已取消") }
            } catch {
                if projectRequest == request { projectError = error.localizedDescription }
            }
        }
    }

    func cancelProject() { projectTask?.cancel() }

    private var hasExecutableSelection: Bool { cleanupPlan?.isXcode == true || !selected.isEmpty }

    func isCleanupSource(_ candidate: Candidate) -> Bool {
        candidate.url.standardizedFileURL.path == cleanup.source.standardizedFileURL.path
    }

    func toggleCleanupSelection(_ candidate: Candidate) {
        guard !running, !cleanupRunning, isCleanupSource(candidate) else { return }
        if cleanupPlan?.isXcode == true { cleanupPlan = nil }
        if selected.contains(candidate.id) { selected.removeAll() }
        else { selected = [candidate.id] }
        prepareCleanup()
    }

    func toggleXcodeCleanup(_ item: DevelopmentCleanupItem) {
        guard !running, !cleanupRunning, !developmentLoading, item.xcodePreview != nil else { return }
        if cleanupPlan?.isXcode == true && cleanupPlan?.source.path == item.path {
            cleanupPlan = nil
            return
        }
        selected.removeAll()
        cleanupPlan = nil
        gradleCacheWaiting = false
        let output = URL(fileURLWithPath: item.path, isDirectory: true)
        runCleanup { try $0.previewXcode(at: output) } finished: { plan in
            if plan.entries.isEmpty {
                self.cleanupMessage = L("本次没有符合条件的 Xcode 编译文件。")
            } else {
                self.cleanupPlan = plan
            }
        }
    }

    func retryGradleCleanup() {
        guard gradleCacheWaiting, !selected.isEmpty else { return }
        prepareCleanup()
    }

    private func prepareCleanup() {
        guard !running, !cleanupRunning else { return }
        cleanupPlan = nil
        cleanupMessage = nil
        gradleCacheWaiting = false
        guard hasExecutableSelection else { return }
        runCleanup { storage in
            Result { try storage.preview() }
        } finished: { result in
            switch result {
            case let .success(plan) where !plan.entries.isEmpty:
                self.cleanupPlan = plan
            case .success:
                self.selected.removeAll()
                self.cleanupMessage = L("本次没有符合条件的构建缓存文件。")
            case let .failure(error):
                self.gradleCacheWaiting = error is GradleCacheBusy
                if !self.gradleCacheWaiting { self.selected.removeAll() }
                self.cleanupMessage = error.localizedDescription
            }
        }
    }

    func performCleanup() {
        guard !specialtyReadOnly, !running, !cleanupRunning, let plan = cleanupPlan, hasExecutableSelection else { return }
        cleanupPlan = nil
        runCleanup(activity: .move, refreshInventory: true) { storage in
            let outcome = try storage.execute(plan)
            let remainingGradleFiles: Int?
            if !plan.isXcode && outcome.note == nil && outcome.unexpected == 0 {
                remainingGradleFiles = try? storage.preview().eligibleCount
            } else {
                remainingGradleFiles = nil
            }
            return (outcome, remainingGradleFiles)
        } finished: { outcome, remainingGradleFiles in
            if let note = outcome.note {
                self.cleanupMessage = L("废纸篓移动失败。%@ 请在「清理记录」核对并恢复暂存文件。", String(describing: note))
            } else if outcome.unexpected > 0 {
                self.cleanupMessage = L("检测到文件身份异常，请核对清理记录。")
            } else {
                let message = outcome.skipped == 0
                    ? L("已移到废纸篓 %@ 项。", String(describing: outcome.done))
                    : L("已移到废纸篓 %@ 项，跳过 %@ 项。", String(describing: outcome.done), String(describing: outcome.skipped))
                if let remainingGradleFiles {
                    self.cleanupMessage = remainingGradleFiles == 0
                        ? L("%@ 当前没有符合条件的 Gradle 文件。", message)
                        : L("%@ 还有 %@ 项可分批清理。", message, remainingGradleFiles.formatted())
                } else {
                    self.cleanupMessage = message
                }
            }
            if plan.isXcode { self.scanDevelopmentCleanup() }
        }
    }


    func inspectSpecialty() {
        guard !specialtyLoading, !cleanupWriting else { return }
        specialtySelection.removeAll()
        specialtyCandidates.removeAll()
        cleanupMessage = nil
        specialtyLoading = true
        let project = projectRoot
        let reviewPaths = specialtyReviewPaths
        let store = cleanup.specialtyStore
        Task {
            let worker = Task.detached(priority: .utility) {
                let discovery = reviewPaths.isEmpty ? SpecialtyInspection.discover(project: project)
                    : SpecialtyInspection.Discovery(paths: SpecialtyInspection.expand(reviewPaths), partial: false)
                return (discovery, reviewPaths.isEmpty ? try? store.specialtyReceipts() : nil)
            }
            let (discovery, receipts) = await worker.value
            if let receipts { specialtyReceipts = receipts }
            var rows: [SpecialtyCandidate] = []
            await withTaskGroup(of: SpecialtyCandidate?.self) { group in
                var paths = discovery.paths.makeIterator()
                func enqueue() {
                    guard let url = paths.next() else { return }
                    group.addTask(priority: .utility) {
                        await SpecialtyInspection.candidate(at: url, readOnly: !reviewPaths.isEmpty)
                    }
                }
                for _ in 0..<2 { enqueue() }
                for await row in group {
                    if let row {
                        rows.append(row)
                        specialtyCandidates = rows
                    }
                    enqueue()
                }
            }
            specialtyCandidates = rows
            specialtySelection.removeAll()
            specialtyPartial = discovery.partial
            specialtyChecked = true
            specialtyLoading = false
        }
    }

    var specialtyBatch: [SpecialtyArtifact] {
        specialtyCandidates.compactMap { specialtySelection.contains($0.id) ? $0.artifact : nil }
    }

    func toggleSpecialty(_ rows: [SpecialtyCandidate]) {
        guard !specialtyReadOnly, !specialtyLoading, !cleanupRunning,
              !rows.isEmpty, rows.allSatisfy({ $0.artifact != nil }) else { return }
        let ids = Set(rows.map(\.id))
        if ids.isSubset(of: specialtySelection) { specialtySelection.subtract(ids) }
        else { specialtySelection.formUnion(ids) }
    }

    func performSpecialtyCleanup() {
        let batch = specialtyBatch
        guard !specialtyReadOnly, !running, !cleanupRunning, !specialtyLoading, !batch.isEmpty else { return }
        specialtySelection.removeAll()
        runCleanup(activity: .move) { storage in
            let store = storage.specialtyStore
            let outcome = Result { try store.moveSpecialty(batch) }
            return (outcome, try? store.specialtyReceipts())
        } finished: { outcome, receipts in
            if let receipts { self.specialtyReceipts = receipts }
            switch outcome {
            case .success:
                self.cleanupMessage = L("已移到废纸篓 %@ 项。", batch.count.formatted())
            case let .failure(error): self.cleanupMessage = error.localizedDescription
            }
            self.specialtyCandidates.removeAll { row in batch.contains { $0.id == row.id } }
            if let current = self.result { self.result = Scanner.refreshCapacity(current) }
        }
    }

    func restoreSpecialty(_ receipt: SpecialtyReceipt) {
        guard !specialtyReadOnly, !running, !cleanupRunning else { return }
        runCleanup(activity: .restore) { storage in
            let store = storage.specialtyStore
            let outcome = Result { try store.restoreSpecialty(receipt.id) }
            return (outcome, try? store.specialtyReceipts())
        } finished: { outcome, receipts in
            if let receipts { self.specialtyReceipts = receipts }
            switch outcome {
            case let .success(restored):
                self.cleanupMessage = restored == receipt.remaining ? L("已恢复 %@ 项。", restored.formatted())
                    : L("已恢复 %@ 项；原路径有冲突或已变化的项目保留在原批次。", restored.formatted())
            case let .failure(error): self.cleanupMessage = error.localizedDescription
            }
            if let current = self.result { self.result = Scanner.refreshCapacity(current) }
        }
    }

    func loadCleanupReceipts() {
        guard !cleanupRunning else { return }
        runCleanup(activity: .history) { storage in
            (Result { try storage.history() }, AndroidImageRemoval.receipts(in: AndroidSystemImages.recoverySDKRoots()),
             Result { try storage.specialtyStore.specialtyReceipts() })
        } finished: { legacy, android, specialty in
            self.updateCleanupReceipts(legacy)
            self.androidReceipts = android
            switch specialty {
            case let .success(receipts): self.specialtyReceipts = receipts
            case let .failure(error): self.cleanupHistoryMessage = error.localizedDescription
            }
        }
    }

    func restoreCleanup(_ receipt: CleanupReceipt) {
        guard !specialtyReadOnly, !running, !cleanupRunning else { return }
        cleanupPlan = nil
        cleanupHistoryMessage = nil
        runCleanup(activity: .restore, refreshInventory: true) { storage in
            let outcome = try storage.restore(receipt)
            return (outcome, Result { try storage.history() })
        } finished: { outcome, receipts in
            let pending = outcome.skipped + outcome.unexpected
            self.cleanupMessage = pending == 0
                ? L("已恢复 %@ 项。", String(describing: outcome.done))
                : L("已恢复 %@ 项，保留 %@ 项供核对。", String(describing: outcome.done), String(describing: pending))
            self.updateCleanupReceipts(receipts)
            if receipt.plan.isXcode { self.scanDevelopmentCleanup() }
        }
    }

    private func updateCleanupReceipts(_ receipts: Result<CleanupHistory, Error>) {
        switch receipts {
        case let .success(updated):
            cleanupReceipts = updated.receipts
            cleanupHistoryMessage = updated.unavailable > 0
                ? L("有 %@ 条清理记录无法读取。", String(updated.unavailable))
                : nil
        case let .failure(error):
            cleanupHistoryMessage = error.localizedDescription
        }
    }

    private func runCleanup<T: Sendable>(
        activity: CleanupActivity = .preview, refreshInventory: Bool = false,
        _ operation: @escaping @Sendable (CleanupStorage) throws -> T,
        finished: @escaping (T) -> Void
    ) {
        cleanupActivity = activity
        if activity == .history { cleanupHistoryMessage = nil }
        else { cleanupMessage = nil }
        let service = cleanup
        let worker = Task.detached(priority: .utility) { try operation(service) }
        Task {
            do { finished(try await worker.value) }
            catch {
                if activity == .history { cleanupHistoryMessage = error.localizedDescription }
                else {
                    if activity == .preview { selected.removeAll() }
                    cleanupMessage = error.localizedDescription
                }
            }
            cleanupActivity = nil
            if refreshInventory { scan(preservingCleanupMessages: true) }
        }
    }

    func scan(preservingCleanupMessages: Bool = false) {
        guard !running, !cleanupRunning else { return }
        cleanupPlan = nil
        gradleCacheWaiting = false
        if preservingCleanupMessages {
            result = nil
        } else {
            cleanupMessage = nil
        }
        running = true
        error = nil
        selected.removeAll()
        let worker = Task.detached(priority: .utility, operation: inventory)
        task = Task {
            defer { running = false }
            do {
                let scanned = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                result = scanned
                if !preservingCleanupMessages && specialtyChecked { inspectSpecialty() }
                if !preservingCleanupMessages, !specialtyReadOnly,
                   let candidate = scanned.tools.lazy.flatMap(\.candidates).first(where: isCleanupSource) {
                    running = false
                    toggleCleanupSelection(candidate)
                }
            } catch is CancellationError {
                error = L("扫描已取消")
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func cancel() { task?.cancel() }
}
