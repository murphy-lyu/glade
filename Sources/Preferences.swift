import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

@MainActor
final class GladePreferences: ObservableObject {
    enum Page: String, CaseIterable { case general, scheduled, about }

    @Published private(set) var dockVisible: Bool
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published private(set) var language = GladeLanguage.selected
    @Published private(set) var menuBarIcon: MenuBarIcon
    @Published var page: Page = .general
    @Published var error: String?
    var menuBarIconChanged: (() -> Void)?
    let scheduledChecks: ScheduledChecks
    private let dockKey = "showDockIcon"
    private static let iconKey = "menuBarIconStyle"
    private static let symbolKey = "menuBarCustomSymbol"
    private let iconDefaults: UserDefaults
    private(set) var customMenuBarSymbol: String?
    private var window: NSWindow?

    init(scheduledChecks: ScheduledChecks, iconDefaults: UserDefaults = .standard) {
        self.scheduledChecks = scheduledChecks
        dockVisible = UserDefaults.standard.bool(forKey: dockKey)
        self.iconDefaults = iconDefaults
        let storedSymbol = iconDefaults.string(forKey: Self.symbolKey)
        let symbol = MenuBarIcon.symbolImage(named: storedSymbol) == nil ? nil : storedSymbol
        customMenuBarSymbol = symbol
        let style = iconDefaults.string(forKey: Self.iconKey).flatMap(MenuBarIcon.init(rawValue:)) ?? .broom
        menuBarIcon = style == .custom && symbol == nil ? .broom : style
    }

    var menuBarImage: NSImage { menuBarIcon.image(customSymbol: customMenuBarSymbol) }

    func selectMenuBarIcon(_ icon: MenuBarIcon) {
        if icon == .custom {
            guard let window else { return }
            MenuBarSymbolPicker.present(symbolName: customMenuBarSymbol, parent: window) { [weak self] name in
                guard let name else { return }
                self?.applyCustomMenuBarSymbol(name)
            }
        } else {
            applyMenuBarIcon(icon)
        }
    }

    @discardableResult
    func applyCustomMenuBarSymbol(_ name: String) -> Bool {
        guard MenuBarIcon.symbolImage(named: name) != nil else { return false }
        customMenuBarSymbol = name
        iconDefaults.set(name, forKey: Self.symbolKey)
        applyMenuBarIcon(.custom)
        return true
    }

    private func applyMenuBarIcon(_ icon: MenuBarIcon) {
        menuBarIcon = icon
        iconDefaults.set(icon.rawValue, forKey: Self.iconKey)
        menuBarIconChanged?()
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
        if page == .scheduled { scheduledChecks.refreshNotificationStatus() }
        let panel: NSWindow
        if let window { panel = window }
        else {
            panel = NSWindow(contentViewController: NSHostingController(rootView: PreferencesView(preferences: self)))
            panel.styleMask = [.titled, .closable]
            panel.isReleasedWhenClosed = false
            panel.title = L("Glade 设置")
            panel.titlebarAppearsTransparent = true
            panel.titlebarSeparatorStyle = .line
            panel.backgroundColor = NSColor(name: nil) { appearance in
                let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return NSColor(white: dark ? 0.15 : 0.94, alpha: 1)
            }
            panel.setContentSize(NSSize(width: 520, height: 338))
            window = panel
        }
        if !panel.isVisible, let screen = parent?.screen {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func focusVisibleWindow() -> Bool {
        guard let window, window.isVisible else { return false }
        window.makeKeyAndOrderFront(nil)
        return true
    }
}

private struct PreferencesView: View {
    @ObservedObject var preferences: GladePreferences
    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }
    private var background: Color { Color(white: dark ? 0.12 : 0.98) }
    private var surface: Color { Color(white: dark ? 0.16 : 0.94) }
    private var selection: Color { Color(white: dark ? 0.24 : 0.87) }
    private var ink: Color { Color(white: dark ? 0.96 : 0.14) }
    private var muted: Color { Color(white: dark ? 0.72 : 0.35) }
    private var separator: Color { Color(white: dark ? 0.25 : 0.81) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                tab(.general, title: L("通用"), icon: "gearshape")
                tab(.scheduled, title: L("定期检查"), icon: "calendar.badge.clock")
                tab(.about, title: L("关于"), icon: "info.circle")
            }
            .padding(.top, 13)
            .padding(.bottom, 11)
            rule
            switch preferences.page {
            case .general: general
            case .scheduled: ScheduledChecksSettings(checks: preferences.scheduledChecks)
            case .about: about
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 25)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(background)
        .foregroundStyle(ink)
        .tint(ink)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            preferences.refreshLogin()
        }
        .alert(L("无法应用设置"), isPresented: Binding(get: { preferences.error != nil }, set: { if !$0 { preferences.error = nil } })) {
            Button(L("好"), role: .cancel) { preferences.error = nil }
        } message: { Text(preferences.error ?? "") }
    }

    private func tab(_ page: GladePreferences.Page, title: String, icon: String) -> some View {
        let selected = preferences.page == page
        return Button { preferences.page = page } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(selected ? ink : muted)
                .padding(.horizontal, 10)
                .frame(minWidth: 75, minHeight: 30)
                .background(selected ? selection : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var rule: some View { Rectangle().fill(separator).frame(height: 0.5) }

    private var general: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("启动与显示")).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(muted)
                .padding(.bottom, 7)
            VStack(spacing: 0) {
                settingToggle(L("登录时启动"), detail: L("登录 macOS 后自动打开 Glade"), icon: "power",
                              value: Binding(get: { [.enabled, .requiresApproval].contains(preferences.loginStatus) },
                                             set: preferences.setLogin))
                rule.padding(.horizontal, 14)
                settingToggle(L("在 Dock 中隐藏 Glade"), detail: L("隐藏后可从菜单栏打开 Glade"), icon: "dock.rectangle",
                              value: Binding(get: { !preferences.dockVisible },
                                             set: { hidden in preferences.applyDock(!hidden) }))
                rule.padding(.horizontal, 14)
                menuBarIconRow
            }
            .background(surface, in: RoundedRectangle(cornerRadius: 10))
            if preferences.loginStatus == .requiresApproval {
                Button(L("在系统设置中允许启动")) { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(.link)
                    .padding(.top, 4)
            }
            Text(L("语言")).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(muted)
                .padding(.top, preferences.loginStatus == .requiresApproval ? 5 : 12)
                .padding(.bottom, 7)
            HStack(spacing: 12) {
                rowIcon("globe")
                Text(L("界面语言")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Menu {
                    ForEach(GladeLanguage.allCases, id: \.self) { language in
                        Button { preferences.setLanguage(language) } label: {
                            if preferences.language == language { Label(language.title, systemImage: "checkmark") }
                            else { Text(language.title) }
                        }
                    }
                } label: {
                    Text(preferences.language.title)
                }
                .menuStyle(.borderlessButton)
                .font(.system(size: 12, weight: .medium))
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(minWidth: 93, minHeight: 24)
                .background(selection, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel(L("界面语言"))
                .accessibilityValue(preferences.language.title)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(surface, in: RoundedRectangle(cornerRadius: 9))
        }
        .padding(.top, 14)
    }

    private var menuBarIconRow: some View {
        HStack(spacing: 12) {
            rowIcon("menubar.rectangle").accessibilityHidden(true)
            Text(L("菜单栏图标")).font(.system(size: 13, weight: .semibold))
            Spacer()
            HStack(spacing: 4) {
                ForEach(MenuBarIcon.allCases, id: \.self) { icon in
                    menuBarIconButton(icon)
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 45)
    }

    private func menuBarIconButton(_ icon: MenuBarIcon) -> some View {
        let selected = icon == preferences.menuBarIcon
        let symbol = icon == .custom ? preferences.customMenuBarSymbol : nil
        return Button {
            preferences.selectMenuBarIcon(icon)
        } label: {
            HStack(spacing: 5) {
                Image(nsImage: icon.image(customSymbol: symbol))
                    .frame(width: 18, height: 18)
                if icon == .custom {
                    Text(icon.title)
                        .font(.system(size: 12, weight: .medium))
                        .fixedSize()
                }
            }
            .foregroundStyle(selected ? ink : muted)
            .padding(.horizontal, icon == .custom ? 9 : 6)
            .frame(height: 28)
            .background(selected ? selection : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(symbol.map { "\(icon.title) · \($0)" } ?? icon.title)
        .accessibilityLabel(icon.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func settingToggle(_ title: String, detail: String, icon: String, value: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            rowIcon(icon).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(muted)
            }.accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: value)
                .toggleStyle(MonochromeSettingsSwitch(dark: dark))
                .accessibilityHint(detail)
        }
        .padding(.leading, 14)
        .padding(.trailing, 16)
        .frame(height: 53.5)
    }

    private func rowIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .medium)).foregroundStyle(muted).frame(width: 17)
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 68, height: 68)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 7) {
                    Text("Glade").font(.system(size: 27, weight: .bold))
                    Text(L("开发环境磁盘空间管理")).font(.system(size: 13)).foregroundStyle(muted)
                }
            }
            .padding(.leading, 7)
            .frame(height: 106)
            rule
            HStack(spacing: 10) {
                rowIcon("number").accessibilityHidden(true)
                Text(L("版本")).font(.system(size: 13, weight: .medium))
                Spacer()
                Text(version).font(.system(size: 13, weight: .medium)).foregroundStyle(muted)
            }
            .padding(.horizontal, 12)
            .frame(height: 48)
            rule
            Link(destination: URL(string: "https://github.com/murphy-lyu/glade")!) {
                HStack(spacing: 10) {
                    rowIcon("link").accessibilityHidden(true)
                    Text(L("GitHub 仓库")).font(.system(size: 13, weight: .medium))
                    Spacer()
                    Text("murphy-lyu/glade").font(.system(size: 12, weight: .medium)).foregroundStyle(muted)
                    Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .medium)).foregroundStyle(muted)
                }
                .padding(.horizontal, 12)
                .frame(height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var version: String {
        let release = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return release }
        return "\(release)  (\(build))"
    }
}

private struct ScheduledChecksSettings: View {
    @ObservedObject var checks: ScheduledChecks
    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }
    private var surface: Color { Color(white: dark ? 0.16 : 0.94) }
    private var control: Color { Color(white: dark ? 0.24 : 0.87) }
    private var muted: Color { Color(white: dark ? 0.72 : 0.35) }
    private var line: Color { Color(white: dark ? 0.25 : 0.81) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                rules
                reminders
                growth
            }
            .padding(.top, 12)
            .padding(.bottom, 10)
        }
        .scrollIndicators(.hidden)
        .onAppear { checks.refreshNotificationStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            checks.refreshNotificationStatus()
        }
    }

    private var rules: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("定期检查")).font(.system(size: 13, weight: .semibold))
                    Text(L("Glade 运行时记录项目占用变化")).font(.system(size: 11.5)).foregroundStyle(muted)
                }.accessibilityHidden(true)
                Spacer()
                Toggle(L("定期检查"), isOn: setting(\.enabled))
                    .toggleStyle(MonochromeSettingsSwitch(dark: dark))
                    .accessibilityHint(L("Glade 运行时记录项目占用变化"))
            }
            .padding(.horizontal, 12).frame(minHeight: 49)
            divider
            choices(L("检查频率"), values: CheckCadence.allCases, at: \.cadence, title: cadenceTitle)
            divider
            choices(L("低空间提醒"), values: [10, 5, 1], at: \.freePercent, title: percentTitle)
        }
        .background(surface, in: RoundedRectangle(cornerRadius: 9))
    }

    private var reminders: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("启动盘低于所选阈值，且有至少 %@ 的可处理候选时提醒。",
                   sizeText(checks.config.minimumBytes)))
            if checks.config.enabled && checks.needsPermission {
                Button(L("允许系统通知"), action: checks.requestNotifications)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(control, in: RoundedRectangle(cornerRadius: 5))
            } else if checks.config.enabled && checks.notificationStatus == .denied {
                Text(L("系统通知已关闭，清理候选仍会显示在这里。"))
            }
            if let suggestion = checks.suggestion {
                Text(suggestion.title).fontWeight(.semibold)
                Text(L("启动盘可用 %@，本批可移到废纸篓 %@。", sizeText(suggestion.availableBytes), sizeText(suggestion.bytes)))
                    .textSelection(.enabled)
            }
            if let error = checks.error { Text(error).textSelection(.enabled) }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(muted)
    }

    private var growth: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(L("项目占用增长")).font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if checks.checking {
                    ProgressView().controlSize(.small).accessibilityLabel(L("正在检查项目占用…"))
                }
                Button(L("现在检查"), action: checks.checkNow)
                    .buttonStyle(.plain).disabled(checks.checking)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(control, in: RoundedRectangle(cornerRadius: 5))
            }
            Text(L("仅在手动查看项目时检查「文稿」中的项目。")).font(.system(size: 11.5)).foregroundStyle(muted)
            if let snapshot = checks.snapshot {
                let current = snapshot.checkedAt.formatted(date: .abbreviated, time: .shortened)
                let period = snapshot.previousCheckedAt.map {
                    L("对照 %@ 至 %@", $0.formatted(date: .abbreviated, time: .shortened), current)
                } ?? L("检查时间 %@", current)
                Text(period).font(.system(size: 11.5)).foregroundStyle(muted)
                if snapshot.limited {
                    Text(L("本次仅检查已发现项目中的一部分。")).font(.system(size: 11.5)).foregroundStyle(muted)
                }
                if snapshot.growth.isEmpty {
                    Text(L("本次未读取到项目占用。")).font(.system(size: 12)).foregroundStyle(muted)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(snapshot.growth) { item in
                            if item.id != snapshot.growth.first?.id { divider }
                            projectRow(item)
                        }
                    }
                    .background(surface, in: RoundedRectangle(cornerRadius: 9))
                }
            } else {
                Text(L("首次检查会建立基线，下次检查后可比较占用变化。"))
                    .font(.system(size: 11.5)).foregroundStyle(muted)
            }
        }
    }

    private func projectRow(_ item: ScheduledProjectGrowth) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "folder").foregroundStyle(muted).accessibilityHidden(true)
            Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(item.id)
            Spacer(minLength: 6)
            Text(sizeText(item.bytes)).monospacedDigit().foregroundStyle(muted)
            Text(growthTitle(item)).monospacedDigit().fontWeight(.medium)
                .frame(minWidth: 76, alignment: .trailing)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
    }

    private func growthTitle(_ item: ScheduledProjectGrowth) -> String {
        if item.partial { return L("数据不完整") }
        guard let change = item.change else { return L("暂无对照") }
        if change == 0 { return L("无变化") }
        return (change > 0 ? "+" : "−") + sizeText(Int64(change.magnitude))
    }

    private var divider: some View { Rectangle().fill(line).frame(height: 0.5).padding(.horizontal, 12) }

    private func choices<Value: Hashable>(_ label: String, values: [Value],
                                          at key: WritableKeyPath<ScheduledCheckConfiguration, Value>,
                                          title: @escaping (Value) -> String) -> some View {
        let value = checks.config[keyPath: key]
        return HStack {
            Text(label).font(.system(size: 12, weight: .medium))
            Spacer()
            Menu {
                ForEach(values, id: \.self) { option in
                    Button { setting(key).wrappedValue = option } label: {
                        if option == value { Label(title(option), systemImage: "checkmark") }
                        else { Text(title(option)) }
                    }
                }
            } label: { Text(title(value)) }
                .menuStyle(.borderlessButton).fixedSize()
                .font(.system(size: 12)).padding(.horizontal, 8).frame(minWidth: 90, minHeight: 24)
                .background(control, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityLabel(label).accessibilityValue(title(value))
        }
        .padding(.horizontal, 12).frame(minHeight: 35)
    }

    private func setting<Value>(_ key: WritableKeyPath<ScheduledCheckConfiguration, Value>) -> Binding<Value> {
        Binding(get: { checks.config[keyPath: key] }, set: { value in
            var updated = checks.config
            updated[keyPath: key] = value
            checks.update(updated)
        })
    }

    private func percentTitle(_ percent: Int) -> String { L("剩余 %@%%", String(percent)) }

    private func cadenceTitle(_ cadence: CheckCadence) -> String {
        switch cadence {
        case .daily: return L("每天")
        case .threeDays: return L("每 3 天")
        case .weekly: return L("每周")
        case .monthly: return L("每月")
        }
    }
}

private struct MonochromeSettingsSwitch: ToggleStyle {
    let dark: Bool

    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(Color(white: on ? (dark ? 0.85 : 0.22) : (dark ? 0.18 : 0.90)))
                .overlay(Capsule().strokeBorder(Color(white: dark ? 0.40 : 0.66), lineWidth: on ? 0 : 0.6))
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle().fill(Color(white: on ? (dark ? 0.19 : 0.96) : (dark ? 0.65 : 0.47)))
                        .frame(width: 12, height: 12).padding(3)
                }
                .frame(width: 32, height: 18)
                .frame(width: 36, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}
