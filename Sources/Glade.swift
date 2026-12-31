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
final class MenuBarController: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model: ScanModel
    private let scheduledChecks: ScheduledChecks
    let preferences: GladePreferences
    private let popover = NSPopover()
    private var item: NSStatusItem?
    private var feedback: TaskFeedback?
    private var badgeExpiry: Task<Void,Never>?

    private func updateBadge(_ value: TaskFeedback?) {
        badgeExpiry?.cancel()
        feedback = value
        guard let button = item?.button else { return }
        let original = preferences.menuBarImage
        button.image = value.map { MenuBarIcon.badged(original, warning: $0.warning) } ?? original
        button.toolTip = value.map { $0.title + " · " + $0.body } ?? "Glade"
        button.setAccessibilityLabel(button.toolTip)
        if value != nil && (popover.isShown || fallback?.isVisible == true) {
            badgeExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.updateBadge(nil)
            }
        }
    }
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
            self.updateBadge(self.feedback)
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
        if !model.specialtyReadOnly {
            model.checkInterruptedBackups()
            scheduledChecks.showResults = { [weak self] in
                guard let self else { return }
                if self.popover.isShown { self.popover.contentViewController?.view.window?.makeKeyAndOrderFront(nil) }
                else { self.showPanel() }
                self.updateBadge(nil)
            }
            model.taskFeedback = { [weak self] value in
                self?.updateBadge(value)
                if let value { self?.scheduledChecks.notifyCompletion(value) }
            }
            scheduledChecks.start()
        }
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
            model.dismissRescanOffer()
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        defer { if popover.isShown || fallback?.isVisible == true { updateBadge(nil) } }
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
        model.dismissRescanOffer()
    }

    func windowWillClose(_ notification: Notification) {
        model.dismissRescanOffer()
    }

    private func makeHost() -> NSHostingController<Panel> {
        NSHostingController(rootView: Panel(model: model, preferences: preferences, checks: scheduledChecks, startsInProject: debugProject != nil,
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
        window.delegate = self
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
    var taskFeedback: ((TaskFeedback?) -> Void)?
    private let scanDigests = ScanDigests()
    private var lastMoved = [String: CleanupIdentity]()
    private var moveFeedback: TaskFeedback?
    var incompleteMove: Bool { moveFeedback?.warning == true && cleanupMessage != nil }
    @Published var result: ScanResult?
    @Published var running = false
    @Published private(set) var scanProgress = HomeScan.Progress()
    @Published var error: String?
    @Published private(set) var scope: Set<ScanCategory>
    @Published private(set) var report: HomeScan?
    @Published private(set) var selection = Set<String>()
    @Published private(set) var lastMovedBytes: Int64?
    @Published private(set) var freeSpaceChange: Int64?
    @Published private(set) var stopping = false
    private var stopRequest: DispatchWorkItem?
    var canStop: Bool { cleanupMoving && stopRequest != nil && !stopping }
    func stopAfterBatch() {
        guard canStop else { return }
        stopping = true
        stopRequest?.cancel()
    }
    @Published private(set) var sessions: [ProtectedUsage]?
    private let defaults: UserDefaults
    var batch: HomeBatch { (report ?? HomeScan()).batch(selection) }
    @Published private(set) var cleanupReceipts: [CleanupReceipt] = []
    private enum CleanupActivity { case preview, move, restore, history, discardBackup }
    @Published private var cleanupActivity: CleanupActivity?
    private var messageFromRestore = false
    @Published private(set) var cleanupMessage: String?
    @Published private(set) var issueReports = [CleanupReport]()
    @Published private(set) var cleanupHistoryMessage: String?
    @Published private(set) var offersRescan = false
    var cleanupRunning: Bool { cleanupActivity != nil }
    var cleanupHistoryRunning: Bool { cleanupActivity == .history || cleanupActivity == .restore || cleanupActivity == .discardBackup }
    var cleanupMoving: Bool { cleanupActivity == .move }
    var cleanupWriting: Bool { cleanupMoving || cleanupActivity == .restore || cleanupActivity == .discardBackup }
    @Published private(set) var specialtyReceipts: [SpecialtyReceipt] = []
    let specialtyReviewPaths: [URL]
    var specialtyReadOnly: Bool { !specialtyReviewPaths.isEmpty }
    private let cleanup: CleanupStorage
    private var task: Task<Void, Never>?
    private var rescanOfferExpiry: Task<Void, Never>?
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

    init(cleanup: CleanupStorage = .personal, specialtyReviewPaths: [URL] = [], defaults: UserDefaults = .standard) {
        self.cleanup = cleanup
        self.specialtyReviewPaths = specialtyReviewPaths
        self.defaults = defaults
        scope = specialtyReviewPaths.isEmpty
            ? defaults.stringArray(forKey: ScanCategory.key).map { Set($0.compactMap(ScanCategory.init(rawValue:))) } ?? ScanCategory.defaults
            : [.archives, .caches]
        // Preserve an explicit subset. Migrate the old Select All only once.
        if specialtyReviewPaths.isEmpty && !defaults.bool(forKey: "projectProductsScopeV1") {
            if scope == Set(ScanCategory.allCases).subtracting([.projects, .duplicates, .largeFiles]) {
                scope.insert(.projects)
                defaults.set(scope.map(\.rawValue).sorted(), forKey: ScanCategory.key)
            }
            defaults.set(true, forKey: "projectProductsScopeV1")
        }
        result = try? Scanner.run(includeXcode: false, includeGradle: false, includeSessions: false)
    }

    func loadSessions() {
        guard sessions == nil else { return }
        Task {
            let worker = Task.detached(priority: .utility) {
                try Scanner.sessions(home: FileManager.default.homeDirectoryForCurrentUser, codexHome: configuredHome("CODEX_HOME"))
            }
            sessions = (try? await worker.value) ?? []
        }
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
            let inventory = await Task.detached(priority: .utility) {
                WorkspaceDiscovery.scan(home: FileManager.default.homeDirectoryForCurrentUser, project: current)
            }.value
            suggestedProjects = inventory.repositories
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
    var developmentLoading: Bool { androidRecoveryTask != nil }
    @Published private(set) var androidRecoveryItem: String?
    @Published private(set) var androidRecovery: AndroidImageCatalog.RecoveryArchive?
    @Published private(set) var androidRecoveryError: String?
    @Published private(set) var interruptedDownloads: [AndroidImageCatalog.Temporary] = [] { didSet { downloadRevision &+= 1 } }
    @Published private(set) var androidHistory = AndroidImageRemoval.History() { didSet { backupRevision &+= 1 } }
    @Published private var androidRecoveryTask: Task<Void, Never>?
    func prepareAndroidRecovery(_ item: DevelopmentCleanupItem) {
        guard !specialtyReadOnly, androidRecoveryTask == nil, !developmentLoading, !cleanupRunning, !running, item.canPreview,
              let package = item.androidPackage, let source = item.androidRecoverySource else { return }
        selectedAndroidID = nil
        androidRecovery?.discard()
        androidRecovery = nil
        androidRecoveryError = nil
        androidRecoveryItem = item.id
        androidRecoveryTask = Task {
            defer { androidRecoveryTask = nil }
            do {
                let lookup = Task.detached(priority: .utility) {
                    try AndroidImageRemoval.savedArchive(for: item)
                }
                let saved = try await withTaskCancellationHandler {
                    try await lookup.value
                } onCancel: {
                    lookup.cancel()
                }
                try Task.checkCancellation()
                let archive: AndroidImageCatalog.RecoveryArchive
                if let saved {
                    archive = saved
                } else {
                    archive = try await AndroidImageCatalog.prepareRecovery(package, expected: source,
                        in: FileManager.default.temporaryDirectory)
                }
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
        selectedAndroidID = nil
        androidRecovery?.discard()
        androidRecovery = nil
        androidRecoveryItem = nil
        androidRecoveryError = nil
    }

    @Published private(set) var runtimeSelection = Set<String>()
    var selectedRuntimes: [DevelopmentCleanupItem] {
        (developmentItems ?? []).filter { $0.runtimeSelectable && runtimeSelection.contains($0.id) }
    }

    func toggleRuntime(_ item: DevelopmentCleanupItem) {
        guard !running, !cleanupRunning, !specialtyReadOnly, !developmentLoading, item.runtimeSelectable,
              developmentItems?.contains(where: {
                  $0.runtimeSelectable && $0.id == item.id && $0.appleRuntime == item.appleRuntime
              }) == true else { return }
        if !runtimeSelection.insert(item.id).inserted { runtimeSelection.remove(item.id) }
    }

    @Published private(set) var selectedAndroidID: String?

    func canSelectAndroid(_ item: DevelopmentCleanupItem) -> Bool {
        item.canPreview && androidRecoveryItem == item.id && androidRecovery != nil
            && AndroidImageRemoval.tools(for: item) != nil
    }

    func toggleAndroid(_ item: DevelopmentCleanupItem) {
        guard !running, !cleanupRunning, !specialtyReadOnly, canSelectAndroid(item) else { return }
        selectedAndroidID = selectedAndroidID == item.id ? nil : item.id
    }

    var homeSelection: HomeSelection {
        HomeSelection(trash: batch, runtimes: selectedRuntimes,
                      android: developmentItems?.first { $0.id == selectedAndroidID && canSelectAndroid($0) })
    }

    func confirmRemoval(_ request: HomeSelection,
                        lookup: @escaping @Sendable ([DevelopmentCleanupItem]) async throws -> [DevelopmentCleanupItem] = {
                            try await AppleRuntimeCatalog.annotate($0)
                        }) {
        guard !running, !cleanupRunning, !specialtyReadOnly, !developmentLoading,
              !request.systemItems.isEmpty, request.matches(homeSelection),
              request.android?.id == selectedAndroidID,
              Set(request.runtimes.map(\.id)) == runtimeSelection else { return }
        let recovery = androidRecovery
        let stop = DispatchWorkItem {}
        stopRequest = stop
        lastMoved.removeAll()
        lastMovedBytes = nil
        runCleanup(activity: .move, refreshScope: .disk) { storage in
            var messages = [String]()
            var trashResult: CleanupReport?
            var receipts: AndroidImageRemoval.History?
            do {
                let checked = request.runtimes.isEmpty ? [] : try await lookup(request.runtimes)
                guard !stop.isCancelled else { throw CleanupError.stopped }
                guard checked.count == request.runtimes.count, checked.allSatisfy(\.runtimeSelectable) else {
                    throw CleanupError(L("保留：Apple 索引未能确认同一构建与架构。"))
                }
                // Stop at the first failure. Never proceed to irreversible removal after a partial move.
                if request.trash.count > 0 {
                    let result = request.trash.execute(using: storage, stop: { stop.isCancelled })
                    trashResult = result
                    messages.append(result.summary)
                    guard !result.logFailed, result.issues.isEmpty, result.moved == request.trash.count else {
                        if stop.isCancelled && !result.logFailed && !result.issues.contains(where: \.failed) {
                            throw CleanupError.stopped
                        }
                        throw CleanupError(L("请核对清理记录。"))
                    }
                }
                guard !stop.isCancelled else { throw CleanupError.stopped }
                if let image = request.android {
                    guard let recovery else { throw CleanupError(L("请重新扫描。")) }
                    defer { receipts = AndroidImageRemoval.history(in: AndroidSystemImages.recoverySDKRoots()) }
                    _ = try AndroidImageRemoval.remove(image, recovery: recovery, home: FileManager.default.homeDirectoryForCurrentUser,
                                                       stop: { stop.isCancelled })
                    messages.append(L("已卸载 Android 系统镜像，可从清理记录恢复。"))
                }
                if !checked.isEmpty {
                    let count = try AppleSimulatorRuntimes.remove(checked, stop: { stop.isCancelled })
                    messages.append(L("已移除 %@ 个运行时。", count.formatted()))
                }
            } catch {
                messages.append(error.localizedDescription)
                return (messages.joined(separator: " "), receipts, false, trashResult)
            }
            return (messages.joined(separator: " "), receipts, true, trashResult)
        } finished: { message, receipts, success, moved in
            // A later system removal can stop after a successful file batch.
            self.lastMovedBytes = moved?.movedBytes
            if let moved { self.lastMoved = request.trash.identities(excluding: moved.issues) }
            self.moveFeedback = .cleanup(success ? message : nil, partial: message)
            if let receipts { self.androidHistory = receipts }
            self.cleanupMessage = message
        }
    }

    // A restore refreshes only Android history. A download discard refreshes
    // only temporary files. Neither supersedes the other half of a launch probe.
    private var downloadRevision: UInt64 = 0
    private var backupRevision: UInt64 = 0
    @discardableResult
    func checkInterruptedBackups(probe: @escaping @Sendable () async -> (AndroidImageRemoval.History, [AndroidImageCatalog.Temporary]) = {
        (AndroidImageRemoval.history(in: AndroidSystemImages.recoverySDKRoots(environment: [:]), summaryOnly: true),
         AndroidImageCatalog.Temporary.interrupted())
    }) -> Task<Void, Never>? {
        guard !specialtyReadOnly else { return nil }
        backupRevision &+= 1
        downloadRevision &+= 1
        let revision = backupRevision
        let downloadSnapshot = downloadRevision
        return Task {
            let (records, downloads) = await Task.detached(priority: .utility, operation: probe).value
            guard !Task.isCancelled else { return }
            if revision == backupRevision { androidHistory = records }
            if downloadSnapshot == downloadRevision { interruptedDownloads = downloads }
        }
    }

    func abandonDownload(_ download: AndroidImageCatalog.Temporary) {
        guard !specialtyReadOnly, !cleanupRunning, !running, !developmentLoading else { return }
        runCleanup(activity: .discardBackup) { _ in
            try download.abandon { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
            return AndroidImageCatalog.Temporary.interrupted()
        } finished: { remaining in
            self.interruptedDownloads = remaining
            self.cleanupHistoryMessage = L("临时归档已移到废纸篓。")
        }
    }

    func abandonAndroidBackup(_ receipt: AndroidImageRemoval.Receipt) {
        guard !specialtyReadOnly, !cleanupRunning, !running, !developmentLoading else { return }
        runCleanup(activity: .discardBackup) { _ in
            let result = Result {
                try AndroidImageRemoval.abandon(receipt, trash: { folder in
                    try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
                })
            }
            return (result, AndroidImageRemoval.history(in: AndroidSystemImages.recoverySDKRoots()))
        } finished: { result, receipts in
            self.androidHistory = receipts
            switch result {
            case .success:
                if self.androidRecoveryItem == receipt.item.id,
                   self.androidRecovery?.file.deletingLastPathComponent().lastPathComponent == receipt.id.uuidString
                    || self.androidRecovery == nil {
                    self.discardAndroidRecovery()
                }
                self.cleanupHistoryMessage = L("备份已移到废纸篓，清空后释放空间。")
            case .failure(let error): self.cleanupHistoryMessage = error.localizedDescription
            }
        }
    }

    func restoreAndroidImage(_ receipt: AndroidImageRemoval.Receipt, finishOnly: Bool = false) {
        runAndroidRestore(finishOnly: finishOnly, batch: receipt.folder) {
            let result = Result { try AndroidImageRemoval.restore(receipt, finishOnly: finishOnly) }
            return (result, AndroidImageRemoval.history(in: AndroidSystemImages.recoverySDKRoots().union([receipt.sdk])))
        }
    }

    func runAndroidRestore(finishOnly: Bool, batch: URL? = nil, operation: @escaping @Sendable () ->
        (Result<AndroidImageRemoval.RestoreResult, Error>, AndroidImageRemoval.History)) {
        guard !specialtyReadOnly, !cleanupRunning, !running else { return }
        runStorageOperation(activity: .restore, refreshScope: .disk) { _, onMove in
            let outcome = operation()
            if !finishOnly, case .success = outcome.0 { onMove() }
            return outcome
        } finished: { result, history in
            self.androidHistory = history
            switch result {
            case .success(.complete): self.cleanupMessage = L("已原位恢复 Android 系统镜像。")
            case .success(.pending):
                self.cleanupMessage = history.entries.first { $0.folder == batch }?.finalizationHint
                    ?? L("镜像已恢复，请在清理记录中重试收尾。")
            case .failure(let error): self.cleanupMessage = error.localizedDescription
            }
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
        let stored = defaults.data(forKey: projectSpaceKey)
        let decoded = stored.flatMap { try? JSONDecoder().decode([String: ProjectSpaceSnapshot].self, from: $0) } ?? [:]
        let baselines = decoded.filter { key, value in key == value.root && value.validSizes }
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
                        defaults.set(encoded, forKey: projectSpaceKey)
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

    private func clearOperationFeedback() {
        cleanupMessage = nil
        moveFeedback = nil
        freeSpaceChange = nil
        messageFromRestore = false
    }

    func editScope() {
        guard !running, !cleanupRunning else { return }
        discardAndroidRecovery()
        clearCleanupSelection()
        report = nil
        developmentItems = nil
        clearOperationFeedback()
        error = nil
    }

    var allScopeSelected: Bool { scope.count == ScanCategory.allCases.count }

    func toggleAllScope() {
        setScope(allScopeSelected ? [] : Set(ScanCategory.allCases))
    }

    func toggleScope(_ category: ScanCategory) {
        setScope(scope.symmetricDifference([category]))
    }

    private func setScope(_ categories: Set<ScanCategory>) {
        guard report == nil, !running, !cleanupRunning, !specialtyReadOnly else { return }
        scope = categories
        defaults.set(scope.map(\.rawValue).sorted(), forKey: ScanCategory.key)
        clearOperationFeedback()
        error = nil
    }

    func retainDownload(_ url: URL) {
        guard !running, !cleanupRunning, !specialtyReadOnly, var current = report else { return }
        let changed = current.retainDownload(url)
        guard !changed.isEmpty else { return }
        selection.subtract(changed)
        report = current
    }

    func toggleSelection(_ ids: Set<String>) {
        guard !running, !cleanupRunning, !specialtyReadOnly, let report, !ids.isEmpty else { return }
        let allowed = Set(scope.flatMap { report.ids(for: $0) })
        guard ids.isSubset(of: allowed) else { return }
        if ids.isSubset(of: selection) { selection.subtract(ids) }
        else { selection.formUnion(ids) }
    }

    func clearCleanupSelection() { selection.removeAll(); runtimeSelection.removeAll(); selectedAndroidID = nil }

    func retryGradleCleanup() {
        guard report?.gradleBusy == true, !running, !cleanupRunning, !specialtyReadOnly else { return }
        runCleanup(activity: .preview) { storage in
            Result { try storage.preview() }
        } finished: { outcome in
            guard var scan = self.report else { return }
            scan.gradleBusy = false
            scan.notices[.gradle] = nil
            switch outcome {
            case .success(let plan):
                if !plan.entries.isEmpty {
                    scan.plans.append(plan)
                    self.selection.insert(plan.source.path)
                }
            case .failure(let error):
                scan.gradleBusy = error is GradleCacheBusy
                scan.notices[.gradle] = error.localizedDescription
            }
            self.report = scan
        }
    }

    func performCleanup(confirmed: HomeSelection? = nil) {
        if let confirmed {
            guard confirmed.matches(homeSelection) else { return }
        } else if homeSelection.needsConfirmation { return }
        let current = batch
        guard runtimeSelection.isEmpty, selectedAndroidID == nil, !specialtyReadOnly, !running, !cleanupRunning, current.count > 0 else { return }
        let stop = DispatchWorkItem {}
        stopRequest = stop
        runCleanup(activity: .move, refreshScope: .disk) { storage in
            current.execute(using: storage, stop: { stop.isCancelled })
        } finished: { result in
            let complete = !result.logFailed && result.issues.isEmpty && result.moved == current.count
            self.cleanupMessage = result.summary
            self.moveFeedback = .cleanup(complete ? result.summary : nil, partial: result.summary)
            self.lastMovedBytes = result.movedBytes
            self.lastMoved = current.identities(excluding: result.issues)
        }
    }

    func restoreSpecialty(_ receipt: SpecialtyReceipt) {
        guard !specialtyReadOnly, !running, !cleanupRunning else { return }
        runStorageOperation(activity: .restore) { storage, onMove in
            let store = storage.specialtyStore
            let outcome = Result { try store.restoreSpecialty(receipt.id, expected: receipt.batch, onMove: onMove) }
            return (outcome, Result { try store.specialtyHistory() })
        } finished: { outcome, receipts in
            self.updateSpecialtyReceipts(receipts)
            switch outcome {
            case let .success(restored):
                self.cleanupMessage = restored == receipt.remaining ? L("已恢复 %@ 项。", restored.formatted())
                    : L("已恢复 %@ 项；原路径有冲突或已变化的项目保留在原批次。", restored.formatted())
            case let .failure(error): self.cleanupMessage = error.localizedDescription
            }
            if let current = self.result { self.result = Scanner.refreshCapacity(current) }
        }
    }

    func loadCleanupReceipts(androidRoots: Set<URL>? = nil,
                             downloadDirectory: URL = FileManager.default.temporaryDirectory) {
        guard !cleanupRunning else { return }
        runCleanup(activity: .history) { storage in
            (Result { try storage.history() }, AndroidImageRemoval.history(in: androidRoots ?? AndroidSystemImages.recoverySDKRoots()),
             Result { try storage.specialtyStore.specialtyHistory() }, Result { try storage.specialtyStore.issueHistory() },
             AndroidImageCatalog.Temporary.interrupted(in: downloadDirectory))
        } finished: { legacy, android, specialty, reports, downloads in
            self.interruptedDownloads = downloads
            self.updateCleanupReceipts(legacy)
            self.androidHistory = android
            self.updateSpecialtyReceipts(specialty)
            switch reports {
            case .success(let items):
                self.issueReports = items.reports
                self.reportUnreadableHistory(items.unreadable)
            case .failure(let error):
                self.issueReports = []
                self.appendHistoryMessage(error.localizedDescription)
            }
        }
    }

    private func appendHistoryMessage(_ message: String) {
        cleanupHistoryMessage = [cleanupHistoryMessage, message].compactMap { $0 }.joined(separator: " ")
    }

    private func reportUnreadableHistory(_ count: Int) {
        if count > 0 {
            appendHistoryMessage(L("有 %@ 条清理记录无法读取，其余批次仍可核对。", count.formatted()))
        }
    }

    private func updateSpecialtyReceipts(_ result: Result<(receipts: [SpecialtyReceipt], unreadable: Int), Error>) {
        switch result {
        case .success(let history):
            specialtyReceipts = history.receipts
            reportUnreadableHistory(history.unreadable)
        case .failure(let error):
            specialtyReceipts = []
            appendHistoryMessage(error.localizedDescription)
        }
    }

    func restoreCleanup(_ receipt: CleanupReceipt) {
        guard !specialtyReadOnly, !running, !cleanupRunning else { return }
        cleanupHistoryMessage = nil
        runStorageOperation(activity: .restore, refreshScope: receipt.plan.isXcode ? .xcode : .gradle) { storage, onMove in
            // A rename may commit before a later journal write fails.
            let outcome = Result { try storage.restore(receipt, onMove: onMove) }
            return (outcome, Result { try storage.history() })
        } finished: { result, receipts in
            self.updateCleanupReceipts(receipts)
            let outcome: CleanupOutcome
            do { outcome = try result.get() }
            catch {
                self.cleanupMessage = error.localizedDescription
                return
            }
            let pending = outcome.skipped + outcome.unexpected
            self.cleanupMessage = pending == 0
                ? L("已恢复 %@ 项。", String(describing: outcome.done))
                : L("已恢复 %@ 项，保留 %@ 项供核对。", String(describing: outcome.done), String(describing: pending))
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
            cleanupReceipts = []
            cleanupHistoryMessage = error.localizedDescription
        }
    }

    private func runCleanup<T: Sendable>(
        activity: CleanupActivity, refreshScope: Scanner.CleanupScope? = nil,
        _ operation: @escaping @Sendable (CleanupStorage) async throws -> T,
        finished: @escaping (T) -> Void
    ) {
        runStorageOperation(activity: activity, refreshScope: refreshScope, { storage, _ in
            try await operation(storage)
        }, finished: finished)
    }

    private func runStorageOperation<T: Sendable>(
        activity: CleanupActivity, refreshScope: Scanner.CleanupScope? = nil,
        _ operation: @escaping @Sendable (CleanupStorage, () -> Void) async throws -> T,
        finished: @escaping (T) -> Void
    ) {
        if activity == .move { taskFeedback?(nil) }
        cleanupActivity = activity
        if activity == .history || activity == .discardBackup || activity == .restore { cleanupHistoryMessage = nil }
        // Reloading history supersedes a restore result, but must preserve the
        // latest cleanup summary and any current unreadable-history warning.
        if activity != .history || messageFromRestore { clearOperationFeedback() }
        messageFromRestore = activity == .restore
        let service = cleanup
        let previous = result
        let worker = Task.detached(priority: .utility) {
            func freeBytes() -> Int64? {
                let path = FileManager.default.homeDirectoryForCurrentUser.path
                return (try? FileManager.default.attributesOfFileSystem(forPath: path)[.systemFreeSize] as? NSNumber)?.int64Value
            }
            let before = activity == .move ? freeBytes() : nil
            let outcome: Result<T, Error>
            // Restore may throw after a successful rename (e.g. journal write
            // failure). Invalidate stale selections only once a move happened.
            var restored = false
            do { outcome = .success(try await operation(service, { restored = true })) }
            catch { outcome = .failure(error) }
            let refreshed: ScanResult?
            if activity != .restore || restored || refreshScope == .disk, let refreshScope, let previous {
                refreshed = try? Scanner.refreshAfterCleanup(previous, scope: refreshScope)
            } else {
                refreshed = nil
            }
            return (outcome, refreshed, restored, before.flatMap { start in freeBytes().map { $0 - start } })
        }
        Task {
            let (outcome, refreshed, restored, change) = await worker.value
            if activity == .move || restored {
                freeSpaceChange = change
                stopRequest = nil
                stopping = false
            }
            do { finished(try outcome.get()) }
            catch {
                if activity == .history || activity == .discardBackup { cleanupHistoryMessage = error.localizedDescription }
                else {
                    cleanupMessage = error.localizedDescription
                }
            }
            // Finishing a previous restore can unlink the ZIP without
            // moving an image. Refresh capacity without resetting selection.
            if let refreshed { result = refreshed }
            if restored || (activity != .restore && refreshScope != nil) {
                clearCleanupSelection()
                report = nil
                developmentItems = nil
                discardAndroidRecovery()
                if activity == .restore { lastMovedBytes = nil; lastMoved.removeAll() }
                offerRescanBriefly()
            }
            cleanupActivity = nil
            if activity == .move { taskFeedback?(moveFeedback ?? .cleanup(nil)) }
        }
    }

    func applyScan(_ scanned: HomeScan) {
        var snapshot = scanned
        if !lastMoved.isEmpty {
            let inventory = HomeBatch(plans: scanned.plans, files: scanned.artifacts.compactMap(\.selectable))
            snapshot.replacedCount = inventory.identities().filter { path, item in
                guard let old = lastMoved[path] else { return false }
                return !old.sameObject(as: item)
            }.count
        }
        report = snapshot
        developmentItems = scanned.development
        selection = scanned.recommended
    }

    func scan() {
        guard !running, !cleanupRunning, !scope.isEmpty else { return }
        dismissRescanOffer()
        editScope()
        scanProgress = HomeScan.Progress()
        running = true
        taskFeedback?(nil)
        let largeMB = defaults.integer(forKey: DocumentAudit.thresholdKey)
        let categories = scope, storage = cleanup, root = projectRoot, review = specialtyReviewPaths, digests = scanDigests
        let publish: @MainActor @Sendable (HomeScan.Progress) -> Void = { [weak self] state in
            self?.scanProgress = state
        }
        let worker = Task.detached(priority: .utility) {
            try await HomeScan.inspect(categories, storage: storage, project: root, review: review, largeMB: largeMB, digests: digests) { state in
                await publish(state)
            }
        }
        task = Task {
            defer { running = false; scanProgress = HomeScan.Progress() }
            do {
                let scanned = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                applyScan(scanned)
                if let current = result { result = Scanner.refreshCapacity(current) }
                taskFeedback?(.scan(scanned))
            } catch is CancellationError {
                error = L("扫描已取消")
            } catch {
                self.error = error.localizedDescription
                if !Task.isCancelled { taskFeedback?(.scan(nil)) }
            }
        }
    }

    private func offerRescanBriefly() {
        rescanOfferExpiry?.cancel()
        offersRescan = true
        rescanOfferExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) }
            catch { return }
            self?.dismissRescanOffer()
        }
    }

    func dismissRescanOffer() {
        rescanOfferExpiry?.cancel()
        rescanOfferExpiry = nil
        if offersRescan { offersRescan = false }
    }

    func cancel() { task?.cancel() }
}
