import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class GladePreferences: ObservableObject {
    enum Page: String, CaseIterable { case general, about }

    @Published private(set) var dockVisible: Bool
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published private(set) var language = GladeLanguage.selected
    @Published var page: Page = .general
    @Published var error: String?
    private let dockKey = "showDockIcon"
    private var window: NSWindow?

    init(defaultDockVisible: Bool) {
        dockVisible = UserDefaults.standard.object(forKey: dockKey) as? Bool ?? defaultDockVisible
    }

    func applyDock(_ visible: Bool) {
        guard NSApp.setActivationPolicy(visible ? .regular : .accessory) else {
            error = L("无法更改 Dock 图标设置。")
            return
        }
        dockVisible = visible
        UserDefaults.standard.set(visible, forKey: dockKey)
    }

    func refreshLogin() { loginStatus = SMAppService.mainApp.status }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            refreshLogin()
            if loginStatus != .requiresApproval { self.error = error.localizedDescription }
        }
        refreshLogin()
    }

    func setLanguage(_ target: GladeLanguage) {
        guard language != target else { return }
        UserDefaults.standard.set(target.rawValue, forKey: GladeLanguage.key)
        language = target
        window?.title = L("Glade 设置")
    }

    func show(_ page: Page, parent: NSWindow?) {
        self.page = page
        refreshLogin()
        let panel: NSWindow
        if let window { panel = window }
        else {
            panel = NSWindow(contentViewController: NSHostingController(rootView: PreferencesView(preferences: self)))
            panel.styleMask = [.titled, .closable]
            panel.isReleasedWhenClosed = false
            panel.title = L("Glade 设置")
            panel.setContentSize(NSSize(width: 440, height: 286))
            window = panel
        }
        if !panel.isVisible, let screen = parent?.screen {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
}

private struct PreferencesView: View {
    @ObservedObject var preferences: GladePreferences

    var body: some View {
        TabView(selection: $preferences.page) {
            Form {
                Toggle(L("在 Dock 中显示 Glade"), isOn: Binding(get: { preferences.dockVisible }, set: preferences.applyDock))
                Toggle(L("登录时启动"), isOn: Binding(get: {
                    [.enabled, .requiresApproval].contains(preferences.loginStatus)
                }, set: preferences.setLogin))
                if preferences.loginStatus == .requiresApproval {
                    Button(L("在系统设置中允许启动")) { SMAppService.openSystemSettingsLoginItems() }
                }
                Picker(L("界面语言"), selection: Binding(get: { preferences.language }, set: preferences.setLanguage)) {
                    ForEach(GladeLanguage.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label(L("通用"), systemImage: "gearshape") }
            .tag(GladePreferences.Page.general)

            VStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 64, height: 64)
                Text("Glade").font(.title2.weight(.semibold))
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                Text(L("版本 %@", version)).font(.callout).foregroundStyle(.secondary)
                Text(L("开发项目与缓存占用")).font(.callout)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .tabItem { Label(L("关于"), systemImage: "info.circle") }
            .tag(GladePreferences.Page.about)
        }
        .padding(14)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            preferences.refreshLogin()
        }
        .alert(L("无法应用设置"), isPresented: Binding(get: { preferences.error != nil }, set: { if !$0 { preferences.error = nil } })) {
            Button(L("好"), role: .cancel) { preferences.error = nil }
        } message: { Text(preferences.error ?? "") }
    }
}
