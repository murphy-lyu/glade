import SwiftUI
import AppKit

private extension View {
    @ViewBuilder
    func whenChanged<Value: Equatable>(_ value: Value, perform action: @escaping () -> Void) -> some View {
        if #available(macOS 14, *) {
            onChange(of: value) { action() }
        } else {
            onChange(of: value) { _ in action() }
        }
    }
}

private struct PanelBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// Keep the disclosure gutter separate from the text and selection columns.
private enum OutlineMetrics {
    static let edge: CGFloat = 10
    static let gap: CGFloat = 10
    static let arrow: CGFloat = 10
    static let icon: CGFloat = 23
    static let step = arrow + gap
    static let detailInset: CGFloat = 4
    static let childArrow: CGFloat = 8
    static let childGap: CGFloat = 4
    static let indent = childArrow + childGap
    static let title = edge + step + icon + gap
    static let selectionWidth: CGFloat = 22
    static let selectionSlot = selectionWidth + gap
    static let sectionChild: CGFloat = 8 + 25 + 12 + step
}

// A multiline label exports its title center through the nested stacks.
private extension VerticalAlignment {
    enum ResultTitle: AlignmentID {
        static func defaultValue(in dimensions: ViewDimensions) -> CGFloat {
            dimensions[VerticalAlignment.center]
        }
    }
    static let resultTitle = VerticalAlignment(ResultTitle.self)
}

private struct ResultDisclosureLabel<Content: View>: View {
    let expanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .resultTitle, spacing: OutlineMetrics.childGap) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: OutlineMetrics.childArrow, height: OutlineMetrics.childArrow)
                .accessibilityHidden(true)
            content()
        }
    }
}

private struct ResultDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { configuration.isExpanded.toggle() } label: {
                ResultDisclosureLabel(expanded: configuration.isExpanded) {
                    configuration.label
                }
                .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? L("已展开") : L("已收起"))
            if configuration.isExpanded {
                configuration.content.padding(.leading, 2 * OutlineMetrics.indent)
            }
        }
    }
}

struct Panel: View {
    static let size = NSSize(width: 640, height: 560)

    @ObservedObject var model: ScanModel
    @ObservedObject var preferences: GladePreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var checks: ScheduledChecks
    let startsInProject: Bool
    let showPreferences: (GladePreferences.Page) -> Void
    let chooseProject: (@escaping (URL) -> Void) -> Void
    @AppStorage(DocumentAudit.thresholdKey) private var largeMB = 100
    @SwiftUI.State private var expanded = Set<ScanCategory>()
    @SwiftUI.State private var expandedProductIDs = Set<String>()
    @SwiftUI.State private var scanScrollRequest = false
    @SwiftUI.State private var showingCleanupHistory = false
    @SwiftUI.State private var showReviewProgress = false
    @SwiftUI.State private var expandedCleanupPlan: UUID?
    @SwiftUI.State private var selectedReceiptID: UUID?
    @SwiftUI.State private var showingRepositories = false
    @SwiftUI.State private var showingSessions = false
    @SwiftUI.State private var showingProject = false
    @SwiftUI.State private var showingProjectDetail = false
    @SwiftUI.State private var showingAllProjects = false
    @SwiftUI.State private var projectFolder = 0
    @SwiftUI.State private var projectScrollRequest = false
    @SwiftUI.State private var downloadToDiscard: AndroidImageCatalog.Temporary?
    @SwiftUI.State private var backupToDiscard: AndroidImageRemoval.Receipt?
    @SwiftUI.State private var confirmation: HomeSelection?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var dark: Bool { scheme == .dark }
    private var background: Color { Color(white: dark ? 0.115 : 0.965) }
    private var surface: Color { dark ? .white.opacity(0.055) : .black.opacity(0.035) }
    private var inset: Color { dark ? .black.opacity(0.22) : .black.opacity(0.05) }
    private var line: Color { dark ? .white.opacity(0.115) : .black.opacity(0.105) }
    private var primaryText: Color { Color(white: dark ? 0.965 : 0.14) }
    private var muted: Color { Color(white: dark ? 0.72 : 0.34) }
    private var accent: Color { Color(white: dark ? 0.89 : 0.23) }
    private var accentInk: Color { Color(white: dark ? 0.14 : 0.98) }
    private enum Section: Hashable { case top, project }
    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header.padding(.bottom, 11)
                rule
                overviewPage
                rule
                footer.padding(.top, 11)
            }
            .opacity(showingCleanupHistory ? 0 : 1)
            .allowsHitTesting(!showingCleanupHistory)
            .accessibilityHidden(showingCleanupHistory)
            if showingCleanupHistory { historyPage }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(width: Self.size.width, height: Self.size.height)
        .foregroundStyle(primaryText)
        .tint(accent)
        .background {
            let outline = RoundedRectangle(cornerRadius: 15)
            ZStack {
                if !reduceTransparency {
                    PanelBackdrop()
                }
                outline.fill(background.opacity(reduceTransparency ? 1 : (dark ? 0.63 : 0.61)))
            }
            .clipShape(outline)
            .overlay { outline.strokeBorder(line, lineWidth: 1) }
        }
        .scrollIndicators(.hidden)
        .onAppear { if startsInProject { showingProject = true; showingProjectDetail = true } }
        .task {
            if model.specialtyReadOnly && model.report == nil { model.scan() }
        }
        .alert(L("将未使用的临时归档移到废纸篓？"), isPresented: Binding(
            get: { downloadToDiscard != nil }, set: { if !$0 { downloadToDiscard = nil } }
        ), presenting: downloadToDiscard) { download in
            Button(L("移到废纸篓"), role: .destructive) { model.abandonDownload(download) }
            Button(L("取消"), role: .cancel) {}
        } message: { download in
            Text(L("仅移走 Glade 临时下载的 Android 压缩包（%@），不影响已安装的镜像和恢复副本。", sizeText(download.proof.file.size)))
        }
        .alert(L("将这份 Android 备份移到废纸篓？"), isPresented: Binding(
            get: { backupToDiscard != nil }, set: { if !$0 { backupToDiscard = nil } }
        ), presenting: backupToDiscard) { receipt in
            Button(L("移到废纸篓"), role: .destructive) { model.abandonAndroidBackup(receipt) }
            Button(L("取消"), role: .cancel) {}
        } message: { receipt in
            Text(L("仅移走 %@ 的本批备份和记录，可能包含不完整或损坏的文件。当前镜像和设备数据不变。此后无法从 Glade 恢复该批次。",
                   receipt.item.title))
        }
        .alert(confirmationTitle, isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { request in
            Button(request.mixed || !request.documents.isEmpty || !request.dependencies.isEmpty ? L("确认处理") : (request.android == nil ? L("移除运行时") : L("卸载系统镜像")),
                   role: .destructive) {
                if request.systemItems.isEmpty { model.performCleanup(confirmed: request) }
                else { model.confirmRemoval(request) }
            }
            Button(L("取消"), role: .cancel) {}
        } message: { request in
            Text(confirmationMessage(request))
        }
    }

    private var confirmationTitle: String {
        if confirmation?.dependencies.isEmpty == false || confirmation?.documents.isEmpty == false { return L("确认移走所选文件？") }
        if confirmation?.mixed == true { return L("处理所选项目？") }
        return confirmation?.android == nil ? L("移除所选模拟器运行时？") : L("卸载此 Android 系统镜像？")
    }

    private func confirmationMessage(_ request: HomeSelection) -> String {
        var sections = [String]()
        if request.trash.count > 0 {
            sections.append(L("本批 %@ 项 · %@", request.trash.count.formatted(), sizeText(request.trash.bytes)) +
                            "\n" + L("移到废纸篓，可从清理记录恢复"))
        }
        if !request.dependencies.isEmpty {
            sections.append(L("重复工具链或测试文件仍可能被脚本引用。移走后如构建失败，可从清理记录恢复。") + "\n" +
                request.dependencies.prefix(4).map { displayPath($0.url) }.joined(separator: "\n") +
                (request.dependencies.count > 4 ? "\n…" : ""))
        }
        if !request.documents.isEmpty {
            sections.append(L("这些文件可能仍被引用。请核对路径，文件大小不代表实际释放空间。") + "\n" +
                request.documents.prefix(5).map { displayPath($0.url) }.joined(separator: "\n") +
                (request.documents.count > 5 ? "\n…" : ""))
        }
        if let image = request.android {
            sections.append(L("卸载系统镜像") + " · " + image.title + "\n" + image.path + "\n" +
                            L("Glade 会重新核对 AVD 引用。恢复副本会保留，暂不会释放全部空间。"))
        }
        if !request.runtimes.isEmpty {
            sections.append(L("移除运行时") + "\n" + request.runtimes.map(\.title).joined(separator: "\n") + "\n" +
                            L("不会删除模拟器设备数据。关联的模拟器和预览将不可用，需通过 Xcode 重新下载。此操作无法从清理记录恢复。"))
        }
        return sections.joined(separator: "\n\n")
    }

    private var overviewPage: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) {
                    if model.running {
                        scanProgressList
                    } else {
                        if let result = model.result { specialtyDisk(result) }
                        metrics(model.report)
                        if let count = model.report?.replacedCount, count > 0 {
                            Text(L("上次移走后，%@ 个原路径出现了新文件或目录。", count.formatted()))
                                .font(.caption).foregroundStyle(muted).padding(.top, 6)
                        }
                        scanList
                        if let error = model.error {
                            Text(error).font(.system(size: 12)).foregroundStyle(muted).padding(.vertical, 8)
                        }
                        projectSection.id(Section.project)
                        protected
                    }
                }
                .padding(.horizontal, 1)
                .id(Section.top)
            }
            .whenChanged(scanScrollRequest) { scroll.scrollTo(Section.top, anchor: .top) }
            .whenChanged(projectScrollRequest) { scroll.scrollTo(Section.project, anchor: .top) }
            .whenChanged(projectFolder) { scroll.scrollTo(Section.project, anchor: .top) }
        }
    }

    private func specialtyDisk(_ result: ScanResult) -> some View {
        let used = max(0, result.capacity - result.free)
        let fraction = result.capacity > 0 ? min(1, Double(used) / Double(result.capacity)) : 0
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(result.volumeName).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(L("总容量 %@ · 可用 %@", sizeText(result.capacity), sizeText(result.free)))
                    .font(.system(size: 12)).foregroundStyle(muted)
            }
            GeometryReader { bounds in
                Capsule().fill(inset)
                    .overlay(alignment: .leading) { Capsule().fill(accent.opacity(0.72)).frame(width: bounds.size.width * fraction) }
            }
            .frame(height: 10)
            .accessibilityLabel(L("磁盘已用 %@", percentage(used, of: result.capacity)))
        }
        .padding(.vertical, 12)
    }

    private func metrics(_ report: HomeScan?) -> some View {
        let batch = model.homeSelection
        let manual = report?.artifacts.contains { ($0.kind.isDownload || $0.kind.document || $0.kind.projectCopy) && $0.selectable != nil && !$0.recommended } == true
        let detail = (report?.systemBytes ?? 0) > 0
            ? L("含可选系统组件")
            : (manual ? L("含需手动确认的文件") : L("已通过安全核对"))
        return HStack(spacing: 0) {
            specialtyMetric(L("可清理总量"), report.map { sizeText($0.totalBytes) } ?? "—",
                            report.map { !$0.partial ? detail : L("部分扫描结果不可用") } ?? L("扫描后显示"))
            Rectangle().fill(line).frame(width: 1, height: 43)
            specialtyMetric(L("本批大小"), report == nil ? "—" : sizeText(batch.bytes),
                            report == nil ? L("选择清理项后显示") : L("本批已选 %@ 项", batch.count.formatted()))
            Rectangle().fill(line).frame(width: 1, height: 43)
            specialtyMetric(L("上次移到废纸篓"), model.lastMovedBytes.map(sizeText) ?? "—", L("清空废纸篓后释放"))
        }
        .lineLimit(1).minimumScaleFactor(0.85)
        .frame(height: 71)
        .background(surface, in: RoundedRectangle(cornerRadius: 8))
    }

    private func specialtyMetric(_ label: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(muted)
            Text(value).font(.system(size: 20, weight: .semibold)).monospacedDigit()
            Text(detail).font(.system(size: 10)).foregroundStyle(muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .accessibilityElement(children: .combine)
    }

    private var scanList: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.report == nil ? L("扫描范围") : L("扫描结果")).fontWeight(.semibold)
                Spacer()
                if model.report != nil && !model.specialtyReadOnly {
                    Button {
                        expanded.removeAll()
                        expandedProductIDs.removeAll()
                        model.editScope()
                    } label: { Label(L("修改扫描范围"), systemImage: "slider.horizontal.3") }
                    .buttonStyle(.plain).disabled(model.cleanupRunning)
                } else if !model.specialtyReadOnly {
                    checkBox(label: L("全选"), checked: model.allScopeSelected,
                             partial: !model.scope.isEmpty && !model.allScopeSelected,
                             showLabel: true, disabled: model.running || model.cleanupRunning) {
                        model.toggleAllScope()
                    }
                }
            }.font(.system(size: 12)).foregroundStyle(muted).padding(.horizontal, 10).frame(height: 32)
            ForEach(ScanCategory.allCases) { category in
                rule
                categoryRow(category)
                if let report = model.report, model.scope.contains(category),
                   (category == .projects ? !expanded.contains(category) : expanded.contains(category)) {
                    categoryDetails(category, report)
                }
            }
            rule
        }
    }

    private func categoryRow(_ category: ScanCategory) -> some View {
        let report = model.report
        let skipped = report != nil && !model.scope.contains(category)
        let ids = report?.ids(for: category) ?? []
        let checked = report == nil ? model.scope.contains(category) : !ids.isEmpty && ids.isSubset(of: model.selection)
        let partial = !checked && !ids.isDisjoint(with: model.selection)
        let bytes = report?.eligible(category) ?? 0
        let removable = model.developmentItems?.filter(\.runtimeSelectable).compactMap(\.bytes).reduce(0, +) ?? 0
        let inspected = model.developmentItems?.filter { $0.kind == category.developmentKind }.compactMap(\.bytes).reduce(0, +) ?? 0
        return HStack(spacing: OutlineMetrics.gap) {
            Button {
                if report == nil { model.toggleScope(category) }
                else if !expanded.insert(category).inserted { expanded.remove(category) }
            } label: {
                HStack(spacing: OutlineMetrics.gap) {
                    Image(systemName: (expanded.contains(category) != (category == .projects)) ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).frame(width: OutlineMetrics.arrow)
                        .opacity(report == nil || skipped ? 0 : 1).accessibilityHidden(true)
                    categoryIcon(category)
                    Text(category.title).font(.system(size: 14, weight: .medium))
                    Spacer()
                    if skipped { Text(L("未扫描")) }
                    else if let report {
                        if report.hasIssue(category) && bytes > 0 {
                            Image(systemName: "exclamationmark.circle").help(L("部分扫描结果不可用"))
                        }
                        if !ids.isEmpty || bytes > 0 {
                            Text(sizeText(bytes)).monospacedDigit()
                        } else if report.hasIssue(category) { Text(category == .gradle && report.gradleBusy ? L("缓存占用中") : L("查看原因")) }
                        else if category == .largeFiles && report.duplicateLargeCount > 0 && report.files(for: category).isEmpty {
                            Text(L("已归入重复文件"))
                        }
                        else if category == .runtimes && removable > 0 {
                            Text(L("选择移除 · %@", sizeText(removable)))
                        } else if inspected > 0 { Text(L("保留 · %@", sizeText(inspected))) }
                        else if category == .projects && !report.projects.isEmpty { Text(L("保留")) }
                        else if !report.files(for: category).isEmpty { Text(L("保留")) }
                        else { Text(L("无可清理项")) }
                    }
                }.lineLimit(1).minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, minHeight: 31).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(skipped)
            if report == nil && category == .largeFiles {
                Picker(L("大文件"), selection: $largeMB) {
                    ForEach(DocumentAudit.limits, id: \.self) { value in Text("≥ \(value) MB").tag(value) }
                }.labelsHidden().frame(width: 116).tint(primaryText)
            }
            if report == nil || (!skipped && !ids.isEmpty && !category.documents) {
                checkBox(label: report != nil && category.userFolder ? L("全选%@中的可选文件", category.title) : category.title,
                         checked: checked, partial: partial, disabled: model.cleanupRunning || model.specialtyReadOnly) {
                    if report == nil { model.toggleScope(category) }
                    else { model.toggleSelection(ids) }
                }
            } else if !skipped && category == .gradle && report?.gradleBusy == true {
                Button { model.retryGradleCleanup() } label: { Image(systemName: "arrow.clockwise").frame(width: OutlineMetrics.selectionWidth, height: 25) }
                    .buttonStyle(.plain).help(L("重新核对")).disabled(model.cleanupRunning)
            } else { Color.clear.frame(width: OutlineMetrics.selectionWidth, height: 1) }
        }.font(.system(size: 12)).padding(.horizontal, OutlineMetrics.edge)
            .foregroundStyle(skipped ? muted : primaryText)
    }

    private func categoryIcon(_ category: ScanCategory) -> some View {
        let symbol: String
        switch category {
        case .builds: symbol = "hammer"
        case .projects: symbol = "folder.badge.gearshape"
        case .gradle: symbol = "shippingbox"
        case .downloads: symbol = "arrow.down.circle"
        case .desktop: symbol = "desktopcomputer"
        case .duplicates: symbol = "doc.on.doc"
        case .largeFiles: symbol = "doc.text.magnifyingglass"
        case .archives: symbol = "doc.zipper"
        case .caches: symbol = "square.stack.3d.up"
        case .runtimes: symbol = "iphone"
        case .images: symbol = "externaldrive"
        }
        return Image(systemName: symbol)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 16, weight: .regular))
            .frame(width: OutlineMetrics.icon, height: OutlineMetrics.icon)
            .accessibilityHidden(true)
    }

    private func projectProductRows(_ project: ProjectProducts) -> some View {
        let kinds: [SpecialtyKind] = [.swiftModules, .androidIntermediate, .testDependency, .testCopy, .privateNDK]
        let title = project.root.lastPathComponent
        let open = expandedProductIDs.contains(project.id)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: OutlineMetrics.gap) {
                Button {
                    if open { expandedProductIDs.remove(project.id) }
                    else { expandedProductIDs.insert(project.id) }
                } label: {
                    ResultDisclosureLabel(expanded: open) {
                        Text(title).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(primaryText).lineLimit(1).truncationMode(.middle)
                        if project.gitCheckFailed || project.incomplete {
                            Image(systemName: "exclamationmark.circle")
                                .accessibilityLabel(L("数据不完整"))
                        }
                        Spacer(minLength: 0)
                    }.frame(minHeight: 35).contentShape(Rectangle())
                }.buttonStyle(.plain).help(displayPath(project.root))
                if project.products.isEmpty {
                    Text(L("保留")).padding(.trailing, OutlineMetrics.selectionSlot)
                } else {
                    productSelection(title, project.products).fontWeight(.semibold)
                }
            }
            if open {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(kinds, id: \.rawValue) { kind in
                        let files = project.products.filter { $0.kind == kind }
                        if kind == .privateNDK {
                            ForEach(files.sorted { $0.id < $1.id }) { file in
                                projectProductToggle(kind.title + " · " + file.url.lastPathComponent, [file])
                            }
                        } else if !files.isEmpty {
                            projectProductToggle(kind.title, files)
                        }
                    }
                    projectRetention(project)
                }
                .padding(.leading, OutlineMetrics.indent)
                .overlay(alignment: .leading) {
                    Rectangle().fill(line).frame(width: 1).padding(.vertical, 3)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                .padding(.leading, OutlineMetrics.indent)
                .padding(.bottom, 8)
            }
        }
    }

    private func projectRetention(_ project: ProjectProducts) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if project.gitCheckFailed {
                Label(L("Git 核对失败，已保留无法确认归属的项目文件。"), systemImage: "exclamationmark.circle")
                ForEach(project.failedRepositories.sorted { $0.path < $1.path }, id: \.self) { repo in
                    Text(displayPath(repo)).textSelection(.enabled)
                }
            }
            if project.incomplete { Text(L("数据不完整")) }
            if project.devices > 0 { Text(L("镜像、设备与 NDK · 保留 %@", sizeText(project.devices))) }
            if project.evidence > 0 { Text(L("验收与交付文件 · 保留 %@", sizeText(project.evidence))) }
            if project.held > 0 { Text(L("在用或无法验证 · 保留 %@ 个目录", project.held.formatted())) }
            if project.products.contains(where: { $0.kind.projectCopy }) {
                Text(L("保留相同副本，原路径如需使用可从清理记录恢复。"))
            }
        }.font(.system(size: 11)).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
    }

    private func projectProductToggle(_ title: String, _ files: [SpecialtyArtifact]) -> some View {
        HStack(spacing: OutlineMetrics.gap) {
            Text(title).foregroundStyle(primaryText).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            productSelection(title, files)
        }.help(files.prefix(8).map { displayPath($0.url) }.joined(separator: "\n"))
    }

    private func productSelection(_ title: String, _ files: [SpecialtyArtifact]) -> some View {
        let ids = Set(files.map(\.id))
        let checked = ids.isSubset(of: model.selection)
        return HStack(spacing: OutlineMetrics.gap) {
            Text(sizeText(files.reduce(0) { $0 + $1.bytes })).monospacedDigit().fixedSize()
            checkBox(label: title, checked: checked,
                     partial: !checked && !ids.isDisjoint(with: model.selection),
                     disabled: model.cleanupRunning || model.specialtyReadOnly) {
                model.toggleSelection(ids)
            }
        }
    }

    private func categoryDetails(_ category: ScanCategory, _ report: HomeScan) -> some View {
        let plans = report.plans(for: category)
        let rows = report.files(for: category)
        let items = (model.developmentItems ?? []).filter { $0.kind == category.developmentKind && $0.emptyResult != true }
        return VStack(alignment: .leading, spacing: 6) {
            if category == .projects && !report.projects.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(report.projects) { project in
                        if project.id != report.projects.first?.id { rule.padding(.leading, OutlineMetrics.indent) }
                        projectProductRows(project)
                    }
                }
            }
            if let issues = report.issuesByCategory[category], !issues.isEmpty {
                DisclosureGroup(L("%@ 处未完成扫描 · 查看原因", issues.count.formatted())) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(issues.keys.sorted(), id: \.self) { path in
                            Text((path as NSString).abbreviatingWithTildeInPath)
                                .textSelection(.enabled)
                            Text(issues[path] ?? "").foregroundStyle(muted)
                        }
                    }.padding(.vertical, 6)
                }.font(.caption)
            }
            if let notice = report.notices[category] { Text(notice).padding(.leading, OutlineMetrics.indent) }
            if category == .largeFiles, report.duplicateLargeCount > 0 {
                Text(L("另有 %@ 个大文件副本已归入「重复文件」", report.duplicateLargeCount.formatted())).padding(.leading, OutlineMetrics.indent)
            }
            if (category != .projects || report.projects.isEmpty) && plans.isEmpty && rows.isEmpty && items.isEmpty && !report.hasIssue(category) && !(category == .largeFiles && report.duplicateLargeCount > 0) {
                Text(L("未发现条目")).padding(.leading, OutlineMetrics.indent)
            }
            ForEach(plans) { plan in
                HStack(spacing: OutlineMetrics.gap) {
                    Text(displayPath(plan.source)).lineLimit(1).truncationMode(.middle).help(plan.source.path)
                    Spacer()
                    if plan.entries.count > 128 {
                        Text(L("共 %@ 项，分批处理", plan.eligibleCount.formatted()))
                    }
                    if plans.count > 1 {
                        checkBox(label: plan.source.path, checked: model.selection.contains(plan.source.path), disabled: model.cleanupRunning) {
                            model.toggleSelection([plan.source.path])
                        }
                    }
                }.padding(.leading, OutlineMetrics.indent)
                cleanupDetails(plan)
            }
            if category.documents && !rows.isEmpty {
                Text(category == .duplicates ? L("仅列出内容完全相同的副本，至少保留一份。") : L("仅按大小列出，请确认无需保留"))
                    .padding(.leading, OutlineMetrics.indent)
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in specialtyRow([row]) }
                }
            } else if category.userFolder {
                ForEach([L("推荐清理"), L("可选清理"), L("建议保留")], id: \.self) { label in
                    let group = rows.filter { row in
                        label == (row.artifact == nil ? L("建议保留") : row.recommended ? L("推荐清理") : L("可选清理"))
                    }
                    if !group.isEmpty {
                        HStack {
                            Text(label + " · " + group.count.formatted()).fontWeight(.semibold)
                            if group.contains(where: { $0.manualArtifact != nil }) {
                                Text(L("默认不选，分类全选时包含")).font(.system(size: 11))
                            }
                        }.padding(.leading, OutlineMetrics.indent).padding(.top, 2)
                        LazyVStack(spacing: 0) {
                            ForEach(group) { row in specialtyRow([row]) }
                        }
                    }
                }
            } else {
                ForEach(category == .projects ? [] : rows) { row in
                    specialtyRow([row], divider: row.id != rows.first?.id)
                }
            }
            ForEach(items.filter { item in !plans.contains { $0.source.path == item.path } }) { developmentCleanupRow($0) }
        }.font(.system(size: 12)).foregroundStyle(muted).frame(maxWidth: .infinity, alignment: .leading)
            .disclosureGroupStyle(ResultDisclosureStyle())
            .padding(.leading, OutlineMetrics.detailInset)
            .padding(.trailing, OutlineMetrics.edge)
            .padding(.vertical, 6)
            .background(surface, in: RoundedRectangle(cornerRadius: 8))
            .padding(.leading, OutlineMetrics.title - OutlineMetrics.detailInset).padding(.bottom, 8)
    }

    private func specialtyRow(_ group: [SpecialtyCandidate], divider: Bool = true) -> some View {
        let first = group[0]
        let eligible = group.allSatisfy { $0.selectable != nil }
        let selected = group.allSatisfy { model.selection.contains($0.id) }
        let detail = group.first(where: { $0.artifact == nil })?.reason ?? first.reason
        let home = FileManager.default.homeDirectoryForCurrentUser
        let project = GitRepositoryInventory.searchLocations.lazy.compactMap { location -> String? in
            let prefix = home.appendingPathComponent(location).path + "/"
            guard first.url.path.hasPrefix(prefix) else { return nil }
            return first.url.path.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
        }.first
        let title = first.kind.isDownload || first.kind.document ? first.url.lastPathComponent : (project.map { $0 + " · " + first.kind.title } ?? first.kind.title)
        return VStack(spacing: 0) {
            if divider { rule }
            HStack(spacing: OutlineMetrics.gap) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(primaryText).lineLimit(1).truncationMode(.middle)
                    if !first.kind.isDownload {
                        Text(displayPath(first.url)).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                    } else if let root = first.selectable?.download?.root, first.url.deletingLastPathComponent().path != root.path {
                        Text(displayPath(first.url.deletingLastPathComponent())).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                    }
                    Text(detail).font(.system(size: 11)).foregroundStyle(muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if first.artifact?.download?.keeper != nil {
                        Button(L("改为保留此份")) { model.retainDownload(first.url) }
                            .buttonStyle(.plain).disabled(model.cleanupRunning).underline()
                    }
                }
                Spacer(minLength: 0)
                Text(sizeText(group.reduce(0) { $0 + $1.bytes }))
                    .font(.system(size: 12)).foregroundStyle(muted).monospacedDigit()
                    .fixedSize()
                if eligible {
                    checkBox(label: L("选择 %@ 清理", title), checked: selected,
                             disabled: model.cleanupRunning || model.specialtyReadOnly) {
                        model.toggleSelection(Set(group.map(\.id)))
                    }
                } else {
                    Color.clear.frame(width: OutlineMetrics.selectionWidth, height: 1)
                }
            }
            .padding(.vertical, 7)
            .help(group.map { $0.url.path }.joined(separator: "\n"))
        }.padding(.leading, OutlineMetrics.indent)
    }

    private var scanProgressList: some View {
        let state = model.scanProgress
        let categories = ScanCategory.allCases.filter { model.scope.contains($0) }
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive").foregroundStyle(muted)
                Text(L("正在扫描")).font(.system(size: 17, weight: .semibold))
                Spacer()
                Text(L("已完成 %@ / %@", String(state.completed.count), String(categories.count)))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(muted)
            }
            .padding(.top, 16)
            GeometryReader { geometry in
                Capsule().fill(inset)
                    .overlay(alignment: .leading) {
                        Capsule().fill(accent)
                            .frame(width: geometry.size.width * CGFloat(state.completed.count) / CGFloat(max(1, categories.count)))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: state.completed.count)
                    }
            }.frame(height: 3).padding(.vertical, 14)
            ForEach(categories) { category in
                scanProgressRow(category, state, height: min(46, 288 / CGFloat(max(1, categories.count))))
                if category != categories.last { rule }
            }
            Label(L("只读扫描"), systemImage: "lock")
                .font(.system(size: 11)).foregroundStyle(muted)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
        }
    }

    private func scanProgressRow(_ category: ScanCategory, _ state: HomeScan.Progress, height: CGFloat) -> some View {
        let active = state.active == category
        let complete = state.completed.contains(category)
        let bytes = state.snapshot.eligible(category)
        let items = state.snapshot.development.filter { $0.kind == category.developmentKind }
        let held = items.compactMap(\.bytes).reduce(0, +)
        return HStack(spacing: 10) {
            categoryIcon(category)
            Text(category.title).font(.system(size: 14, weight: active ? .semibold : .medium))
            Spacer()
            if active {
                Text(L("正在核对"))
                if reduceMotion { Image(systemName: "hourglass") }
                else { ProgressView().controlSize(.small).tint(accent) }
            } else if complete {
                if bytes > 0 { Text(sizeText(bytes)) }
                else if state.snapshot.hasIssue(category) {
                    Text(category == .gradle && state.snapshot.gradleBusy ? L("缓存占用中") : L("部分跳过"))
                } else if category == .largeFiles && state.snapshot.duplicateLargeCount > 0 && state.snapshot.files(for: category).isEmpty {
                    Text(L("已归入重复文件"))
                }
                else if held > 0 { Text(L("占用 %@", sizeText(held))) }
                else if !state.snapshot.files(for: category).isEmpty { Text(L("保留")) }
                else { Text(L("无可清理项")) }
                Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
            } else { Text(L("等待中")) }
        }
        .font(.system(size: 12)).monospacedDigit()
        .foregroundStyle(active || complete ? primaryText : muted)
        .padding(.horizontal, 10).frame(height: height)
        .background(active ? surface : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private func developmentCleanupRow(_ item: DevelopmentCleanupItem) -> some View {
        HStack(alignment: .top, spacing: OutlineMetrics.gap) {
            developmentCleanupDisclosure(item)
            if item.runtimeSelectable {
                checkBox(label: item.title, checked: model.runtimeSelection.contains(item.id),
                         disabled: model.running || model.cleanupRunning || model.developmentLoading) {
                    model.toggleRuntime(item)
                }
            } else if model.canSelectAndroid(item) {
                checkBox(label: L("选择 Android 系统镜像"), checked: model.selectedAndroidID == item.id,
                         disabled: model.running || model.cleanupRunning || model.developmentLoading) {
                    model.toggleAndroid(item)
                }
            } else {
                Color.clear.frame(width: OutlineMetrics.selectionWidth, height: 1)
            }
        }.padding(.vertical, 4)
    }

    private func developmentCleanupDisclosure(_ item: DevelopmentCleanupItem) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.detail)
                if !item.path.isEmpty {
                    Text(item.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
                if let preview = item.xcodePreview {
                    XcodeBuildFileList(preview: preview)
                } else if item.runtimeSelectable {
                    Text(L("仅移除运行时，保留模拟器设备数据。需要时通过 Xcode 重新下载。"))
                } else if item.canPreview && item.kind != .androidImage {
                    Text(L("清理尚未开放"))
                }
                if item.canPreview, let archive = item.androidRecoverySource {
                    if model.androidRecoveryItem == item.id, let recovery = model.androidRecovery {
                        Text(L("同修订版恢复归档已核验 · %@", sizeText(recovery.archive.size)))
                        if AndroidImageRemoval.tools(for: item) == nil {
                            Text(L("此 SDK 没有可核实的 SDK Manager，镜像保持原位。"))
                        }
                        compactAction(recovery.temporaryFolder == nil ? L("取消选择") : L("移除临时归档"), icon: "xmark", enabled: !model.cleanupRunning) { model.discardAndroidRecovery() }
                    } else if model.androidRecoveryItem == item.id && model.androidRecoveryError == nil {
                        compactAction(L("取消验证"), icon: "xmark") { model.discardAndroidRecovery() }
                    } else {
                        if model.androidRecoveryItem == item.id, let error = model.androidRecoveryError { Text(error) }
                        compactAction(L("验证恢复归档，缺失时下载 · %@", sizeText(archive.size)), icon: "arrow.down.circle",
                                      enabled: !model.cleanupRunning && !model.running && !model.developmentLoading) {
                            model.prepareAndroidRecovery(item)
                        }
                    }
                }
            }.foregroundStyle(muted).padding(.top, 6)
        } label: {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.system(size: 13, weight: .medium)).foregroundStyle(primaryText)
                        .lineLimit(1).truncationMode(.middle).help(item.title)
                        .alignmentGuide(.resultTitle) { $0[VerticalAlignment.center] }
                    Text(item.recommendation).font(.system(size: 11)).foregroundStyle(muted)
                }
                Spacer()
                if let bytes = item.bytes {
                    Text(sizeText(bytes)).monospacedDigit().foregroundStyle(muted).fixedSize()
                }
            }
        }
    }



    private var projectSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showingProject.toggle()
                if showingProject {
                    model.discoverProjects()
                    projectScrollRequest.toggle()
                }
            } label: {
                sectionLabel(L("项目占用"), icon: "folder", expanded: showingProject)
            }.buttonStyle(.plain)
                .accessibilityValue(showingProject ? L("已展开") : L("已收起"))
            if showingProject {
                Group {
                    if showingProjectDetail {
                        projectDetail
                    } else {
                        projectList
                    }
                }
                .padding(.leading, OutlineMetrics.sectionChild).padding(.trailing, 8).padding(.bottom, 10)
            }
        }.padding(.top, 8)
    }

    private var projectList: some View {
        let snapshot = checks.snapshot
        let growth = snapshot?.growth ?? []
        let byPath = Dictionary(uniqueKeysWithValues: growth.map { ($0.id, $0) })
        let ranks = Dictionary(uniqueKeysWithValues: growth.enumerated().map { ($0.element.id, $0.offset) })
        let projects = (model.suggestedProjects ?? []).sorted {
            (ranks[$0.root.path] ?? Int.max) < (ranks[$1.root.path] ?? Int.max)
        }
        let rows = showingAllProjects ? projects[...] : projects.prefix(8)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Group {
                    if let snapshot {
                        let current = projectCheckDate(snapshot.checkedAt)
                        Text(snapshot.previousCheckedAt.map { L("对照 %@ 至 %@", projectCheckDate($0), current) }
                             ?? L("检查时间 %@", current))
                    } else {
                        Text(L("首次检查会建立基线，下次检查后可比较占用变化。"))
                    }
                }.foregroundStyle(muted).font(.system(size: 11.5))
                Spacer(minLength: 0)
                if checks.checking { ProgressView().controlSize(.small).accessibilityLabel(L("正在检查项目占用…")) }
                compactAction(L("现在检查"), icon: "arrow.clockwise",
                              enabled: !checks.checking && !model.cleanupRunning, height: 26) {
                    checks.checkNow()
                }
            }.padding(.bottom, 6)
            if let suggestion = checks.suggestion {
                Text(suggestion.title).fontWeight(.semibold)
                Text(L("启动盘可用 %@，本批可移到废纸篓 %@。", sizeText(suggestion.availableBytes), sizeText(suggestion.bytes)))
                    .textSelection(.enabled)
            }
            if let error = checks.error {
                Text(error).font(.caption).foregroundStyle(muted).padding(.bottom, 5)
            }
            if snapshot?.limited == true {
                Text(L("本次仅检查已发现项目中的一部分。")).font(.caption).foregroundStyle(muted).padding(.bottom, 5)
            }
            if !projects.isEmpty {
                HStack(spacing: 9) {
                    Text(L("项目"))
                    Spacer()
                    Text(L("占用"))
                    Text(L("较上次变化")).frame(width: 100, alignment: .trailing)
                    Color.clear.frame(width: 10, height: 1)
                }.font(.system(size: 11, weight: .medium)).foregroundStyle(muted)
                    .padding(.horizontal, 7).frame(height: 25).background(surface, in: RoundedRectangle(cornerRadius: 5))
            }
            if projects.isEmpty && model.discoveringProjects {
                Text(L("正在查找项目…")).font(.system(size: 12)).foregroundStyle(muted).padding(.vertical, 8)
            } else if projects.isEmpty {
                Text(L("常用目录中未发现 Git 项目。")).font(.system(size: 12)).foregroundStyle(muted).padding(.vertical, 8)
            }
            ForEach(rows) { project in
                Button {
                    startProject(project.root)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "folder").frame(width: 16).foregroundStyle(muted)
                        Text(project.root.lastPathComponent).lineLimit(1)
                        Spacer()
                        let path = project.root.standardizedFileURL.path
                        let item = byPath[path]
                        let summary = model.suggestedProjectSizes[path]
                        let bytes = item?.bytes ?? summary?.bytes
                        let partial = item?.partial ?? summary?.partial ?? false
                        Text(bytes.map { (partial ? "≥ " : "") + sizeText($0) } ?? "—")
                            .monospacedDigit().foregroundStyle(muted).fixedSize()
                            .help(partial ? L("快速盘点的下限。点击查看项目明细。") : L("已分配空间"))
                        Text(growthTitle(item)).monospacedDigit()
                            .foregroundStyle(item?.change == nil ? muted : primaryText)
                            .lineLimit(1).minimumScaleFactor(0.8).frame(width: 100, alignment: .trailing)
                        Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(muted).frame(width: 10)
                    }.font(.system(size: 12)).padding(.horizontal, 7).padding(.vertical, 8)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help(project.root.path)
                rule
            }
            if projects.count > 8 && !showingAllProjects {
                projectListAction(L("显示全部 %@ 个项目", String(describing: projects.count)), icon: "list.bullet") { showingAllProjects = true }
            }
            projectListAction(L("浏览其他目录…"), icon: "folder.badge.plus") { chooseProject(startProject) }
        }
    }

    private func growthTitle(_ item: ScheduledProjectGrowth?) -> String {
        guard let item else { return L("暂无对照") }
        if item.partial { return L("数据不完整") }
        guard let change = item.change else { return L("暂无对照") }
        if change == 0 { return L("无变化") }
        return (change > 0 ? "+" : "−") + sizeText(Int64(clamping: change.magnitude))
    }

    private var projectDetail: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                projectListAction(L("所有项目"), icon: "chevron.left") {
                    if model.projectRunning { model.cancelProject() }
                    model.discoverProjects()
                    showingProjectDetail = false
                    projectScrollRequest.toggle()
                }
                Spacer()
                if !model.projectRunning, let root = model.projectRoot {
                    projectListAction(L("重新盘点"), icon: "arrow.clockwise") { startProject(root) }
                }
            }
            if let project = model.project {
                projectContents(project)
            } else if model.projectRunning {
                projectLoading
            } else if let error = model.projectError {
                Text(error).font(.system(size: 12)).foregroundStyle(muted)
            }
        }
    }

    private func projectListAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(muted).padding(.horizontal, 7).padding(.vertical, 8)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func sectionLabel(_ title: String, icon: String, expanded: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(muted).frame(width: 25).accessibilityHidden(true)
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer()
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(muted).accessibilityHidden(true)
        }.padding(.horizontal, 8).padding(.vertical, 12).contentShape(Rectangle())
    }

    private func compactAction(_ title: String, icon: String, enabled: Bool = true, height: CGFloat = 32,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10).frame(height: height)
                .background { cardSurface }
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.47)
    }

    private var projectLoading: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.projectRoot?.lastPathComponent ?? L("项目占用"))
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)
            TimelineView(.animation(minimumInterval: 1.0 / 15, paused: reduceMotion)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate * 2.8
                VStack(spacing: 0) {
                    ForEach(Array([116.0, 104.0, 92.0, 80.0].enumerated()), id: \.offset) { index, width in
                        HStack(spacing: 11) {
                            RoundedRectangle(cornerRadius: 4).frame(width: 16, height: 10)
                            Capsule().frame(width: width, height: 7)
                            Spacer()
                            Capsule().frame(width: 46, height: 7)
                        }
                        .foregroundStyle(line)
                        .opacity(reduceMotion ? 0.8 : 0.78 + 0.18 * sin(phase - Double(index) * 0.4))
                        .frame(height: 29)
                        .padding(.horizontal, 4)
                    }
                }.accessibilityHidden(true)
            }
            HStack {
                Text(L("正在读取目录…")).font(.system(size: 12)).foregroundStyle(muted)
                Spacer()
                Button(L("取消盘点")) {
                    model.cancelProject()
                }.buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background { cardSurface }
            }
        }
    }

    private func projectContents(_ project: ProjectInspection) -> some View {
        let usage = project.usage
        let folder = usage.folders[projectFolder]
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                if let parent = folder.parent {
                    Button {
                        projectFolder = parent
                    } label: {
                        Image(systemName: "arrow.up").padding(3)
                    }.buttonStyle(.plain).accessibilityLabel(L("上一级"))
                }
                Text(folder.url.lastPathComponent).font(.system(size: 16, weight: .semibold))
                Spacer()
                Text(sizeText(folder.bytes)).font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
            }
            Text(displayPath(folder.url))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(muted).textSelection(.enabled)
            if usage.skipped > 0 || usage.reachedLimit {
                Text(usage.reachedLimit ? L("已达到扫描上限 · 下方为部分统计") : L("%@ 个条目未计入 · 包含链接或无法读取的条目", String(describing: usage.skipped.formatted())))
                    .font(.system(size: 11)).foregroundStyle(muted)
            }
            rule
            LazyVStack(spacing: 0) {
                if projectFolder == 0, let report = model.projectSpace {
                    projectSpaceSummary(report)
                }
                if projectFolder == 0, let gradle = project.gradle {
                    projectGradle(gradle, root: folder.url)
                }
                ForEach(usage.rows(in: projectFolder)) { row in
                    if let child = row.folder {
                        Button {
                            projectFolder = child
                        } label: {
                            projectRow(row)
                        }.buttonStyle(.plain)
                            .accessibilityLabel(L("%@，%@，打开目录", String(describing: row.name), String(describing: sizeText(row.bytes))))
                    } else {
                        projectRow(row)
                    }
                    rule
                }
            }
            Text(L("已分配空间 · 硬链接仅统计一次 · 每层最多显示 30 个最大的文件"))
                .font(.system(size: 11)).foregroundStyle(muted)
        }
    }

    private func projectSpaceSummary(_ report: ProjectSpaceReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("项目空间变化")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(L("项目盘点为只读")).font(.system(size: 11)).foregroundStyle(muted)
            }
            if let change = report.change, let previousAt = report.previousAt {
                Text(L("自 %@ · %@", projectCheckDate(previousAt),
                       change == 0 ? L("无变化") : (change > 0 ? "+" : "−") + sizeText(abs(change))))
                    .monospacedDigit()
                ForEach(report.growingFolders.prefix(3)) { item in
                    HStack {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("+" + sizeText(item.bytes)).monospacedDigit()
                    }
                }
            } else {
                Text(report.snapshot.partial ? L("盘点不完整，暂不比较增长。") : L("已记录基线，下次完整盘点后显示变化。"))
            }
            if !report.findings.isEmpty {
                DisclosureGroup(L("只读清理建议")) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(report.findings) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(item.advice.title).fontWeight(.semibold)
                                    Spacer()
                                    Text(sizeText(item.bytes)).monospacedDigit()
                                }
                                Text(item.path).font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                Text(item.reason).foregroundStyle(muted)
                            }
                        }
                        Text(L("父目录与子项可能重叠，容量不可相加。")).foregroundStyle(muted)
                    }.padding(.top, 6)
                }
            }
        }
        .font(.system(size: 12))
        .padding(10)
        .background(surface, in: RoundedRectangle(cornerRadius: 8))
        .padding(.vertical, 7)
    }

    private func projectGradle(_ gradle: GradleProjectUsage, root: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(L("Gradle 缓存"), systemImage: "shippingbox")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(gradle.homeOverride ?? "scripts/build-local.sh")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(muted)
            }
            gradleLocation(L("项目专用 Gradle Home"), gradle.home)
            gradleLocation(gradle.projectCache.url.path.hasPrefix(root.path + "/") ? L("项目内缓存") : L("项目配置的缓存"), gradle.projectCache)
            if let shared = gradle.sharedDependencies {
                rule
                gradleLocation(gradle.usesGlobalDependencyCache ? L("全局只读依赖") : L("共享只读依赖"), shared)
                Text(L("供构建读取 · 项目范围外的依赖容量单独显示"))
                    .font(.system(size: 11)).foregroundStyle(muted)
            }
        }.padding(10)
            .background(surface, in: RoundedRectangle(cornerRadius: 8))
            .padding(.vertical, 7)
    }

    private func gradleLocation(_ title: String, _ location: GradleProjectUsage.Location) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).fontWeight(.semibold)
                Spacer()
                if let bytes = location.bytes {
                    Text(sizeText(bytes)).foregroundStyle(accent).monospacedDigit()
                }
                if let note = location.note {
                    Text(note).foregroundStyle(muted)
                }
            }.font(.system(size: 12))
            Text(displayPath(location.url)).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(muted).textSelection(.enabled)
        }
    }

    private func projectRow(_ row: ProjectUsage.Row) -> some View {
        HStack(spacing: 9) {
            Image(systemName: row.folder == nil ? "doc" : "folder").frame(width: 16)
            Text(row.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(sizeText(row.bytes)).monospacedDigit()
            Image(systemName: "chevron.right").opacity(row.folder == nil ? 0 : 1)
        }.font(.system(size: 12)).padding(.horizontal, 7).padding(.vertical, 7)
            .contentShape(Rectangle())
    }

    private func startProject(_ url: URL) {
        showingProjectDetail = true
        projectFolder = 0
        model.scanProject(url)
    }

    private var rule: some View { Rectangle().fill(line).frame(height: 1) }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Glade").font(.system(size: 23, weight: .bold))
                Text(L("开发项目与缓存占用"))
                    .font(.system(size: 12)).foregroundStyle(muted)
            }
            Spacer(minLength: 10)
            protectionBadge(L("Git 仓库"), icon: "point.3.connected.trianglepath.dotted")
            protectionBadge(L("AI 会话"), icon: "sparkle")
            Menu {
                Button(!model.interruptedDownloads.isEmpty || model.androidHistory.needsAttention ? L("清理记录 · 有待处理的备份") : L("清理记录"), action: openCleanupHistory).disabled(model.cleanupRunning || model.running)
                Divider()
                Button(L("设置…")) { showPreferences(.general) }.keyboardShortcut(",")
                Button(L("关于 Glade")) { showPreferences(.about) }
                Divider()
                Button(L("退出Glade")) { NSApp.terminate(nil) }.keyboardShortcut("q")
                    .disabled(model.cleanupWriting)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(primaryText)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 36, height: 36)
                .background {
                    RoundedRectangle(cornerRadius: 8).fill(surface)
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(muted.opacity(0.35)) }
                }
                .help(L("更多操作"))
                .accessibilityLabel(L("更多操作"))
        }
    }

    private func protectionBadge(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 11, weight: .semibold))
                Label(L("受保护"), systemImage: "lock").font(.system(size: 9)).foregroundStyle(muted)
            }
        }.padding(.horizontal, 7).frame(height: 36)
            .background { cardSurface }
    }

    private var cardSurface: some View {
        RoundedRectangle(cornerRadius: 8).fill(surface)
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(line) }
    }

    private func checkBox(label: String, checked: Bool, partial: Bool = false,
                          showLabel: Bool = false, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if showLabel { Text(label) }
                ZStack {
                    RoundedRectangle(cornerRadius: 4).fill(checked || partial ? accent : .clear)
                    RoundedRectangle(cornerRadius: 4).strokeBorder(checked || partial ? accent.opacity(0.42) : muted.opacity(0.52))
                    if checked || partial { Image(systemName: partial ? "minus" : "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(accentInk) }
                }.frame(width: 16, height: 16).frame(width: OutlineMetrics.selectionWidth, height: 25)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(disabled)
            .opacity(disabled ? 0.35 : 1)
            .accessibilityLabel(label).accessibilityValue(partial ? L("部分已选") : checked ? L("已选") : L("未选"))
    }

    private var protected: some View {
        VStack(spacing: 0) {
            rule.padding(.top, 10)
            Button {
                showingRepositories.toggle()
                if showingRepositories { model.loadRepositories() }
            } label: {
                protectedRow(L("Git 仓库"), detail: L("保留代码仓库、提交记录与分支"),
                             symbol: "point.3.connected.trianglepath.dotted", color: muted,
                             expanded: showingRepositories)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityValue(showingRepositories ? L("已展开") : L("已收起"))
            if showingRepositories { repositories }
            rule
            if model.result != nil {
                Button {
                    showingSessions.toggle()
                    if showingSessions { model.loadSessions() }
                } label: {
                    protectedRow(L("AI 会话"), detail: L("保留对话历史、生成内容与上下文"),
                                 symbol: "sparkle", color: accent, expanded: showingSessions)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityValue(showingSessions ? L("已展开") : L("已收起"))
                if showingSessions {
                    if model.sessions == nil { ProgressView().controlSize(.small) }
                    ForEach(model.sessions ?? [], id: \.name) { session in
                        sessionRow(session)
                    }
                }
            } else {
                protectedRow(L("AI 会话"), detail: L("保留对话历史、生成内容与上下文"),
                             symbol: "sparkle", color: accent)
            }
        }
    }

    private var repositories: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.repositoriesLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在查找 Git 仓库…"))
                }
            } else if model.repositories.isEmpty {
                Text(L("常用项目目录中没有发现 Git 仓库。"))
            }
            ForEach(model.repositories) { repository in
                Button {
                    showingProject = true
                    startProject(repository.root)
                    projectScrollRequest.toggle()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(repository.root.lastPathComponent).fontWeight(.semibold)
                            Text(displayPath(repository.root)).font(.system(size: 11, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .accessibilityHidden(true)
                    }.padding(.vertical, 3).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if model.repositoriesLimited {
                Text(L("已达到本次查找范围。可从「项目占用」打开其他仓库。"))
            }
        }.font(.system(size: 12)).foregroundStyle(muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, OutlineMetrics.sectionChild).padding(.trailing, 8).padding(.bottom, 10)
    }

    private func sessionRow(_ session: ProtectedUsage) -> some View {
        let status = session.files > 0
            ? L("%@ · %@ 个文件", String(describing: sizeText(session.bytes)), String(describing: session.files))
            : session.issues > 0 ? L("未能完整盘点") : L("未发现会话文件")
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(session.name).fontWeight(.semibold)
                Spacer()
                Text(status)
            }.font(.system(size: 12))
            Text(displayPath(session.root)).font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
            if session.issues > 0 && session.files > 0 {
                Text(L("部分条目未计入")).font(.system(size: 11))
            }
        }.foregroundStyle(muted)
            .padding(.vertical, 6)
            .padding(.leading, OutlineMetrics.sectionChild)
            .padding(.trailing, 8)
    }

    private func protectedRow(_ title: String, detail: String, symbol: String, color: Color,
                              expanded: Bool? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 19, weight: .medium))
                .foregroundStyle(color).frame(width: 25).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(L("受保护")).font(.system(size: 9)).foregroundStyle(accent)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(accent.opacity(0.15), in: Capsule())
                }
                Text(detail).font(.system(size: 11)).foregroundStyle(muted)
            }
            Spacer()
            if let expanded {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(muted)
                    .accessibilityHidden(true)
            }
        }.padding(.horizontal, 8).padding(.vertical, 12)
    }

    private func cleanupDetails(_ plan: CleanupPlan) -> some View {
        let expanded = expandedCleanupPlan == plan.id
        let title = L("清理明细 · %@ 项 · %@", String(plan.entries.count), sizeText(plan.bytes))
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                // Remove the file rows and their height in the same layout update.
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { expandedCleanupPlan = expanded ? nil : plan.id }
            } label: {
                ResultDisclosureLabel(expanded: expanded) {
                    Text(title)
                }
                .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? L("已展开") : L("已收起"))
            if expanded {
                LazyVStack(alignment: .leading, spacing: 6) {
                    Text(displayPath(plan.source))
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    Text(L("可从清理记录恢复。清空废纸篓后才会释放空间。"))
                    if plan.isXcode {
                        Text(L("请先退出 Xcode 并结束命令行构建。下次构建会重新生成这些文件。"))
                    }
                    ForEach(plan.entries) { entry in
                        HStack {
                            Text(entry.name).lineLimit(1).truncationMode(.middle)
                                .font(.system(size: 10, design: .monospaced))
                            Spacer()
                            Text(sizeText(entry.identity.allocated)).monospacedDigit()
                        }
                    }
                }
                .foregroundStyle(muted)
                .padding(.leading, 2 * OutlineMetrics.indent)
                .padding(.trailing, OutlineMetrics.selectionSlot)
                .padding(.top, 6)
            }
        }
        .font(.system(size: 12))
        .id(plan.id)
    }

    private var restorableReceipts: [CleanupReceipt] {
        model.cleanupReceipts.filter { $0.remaining > 0 }
    }

    private var activeReceipt: CleanupReceipt? {
        if restorableReceipts.count == 1 { return restorableReceipts.first }
        return restorableReceipts.first { $0.id == selectedReceiptID }
    }

    private func openCleanupHistory() {
        showingCleanupHistory = true
        selectedReceiptID = nil
        model.loadCleanupReceipts()
    }

    private var historyPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                compactAction(L("返回概览"), icon: "chevron.left") { showingCleanupHistory = false }
                    .keyboardShortcut(.escape, modifiers: [])
                Text(L("清理记录")).font(.system(size: 18, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                compactAction(L("刷新记录"), icon: "arrow.clockwise", enabled: !model.cleanupRunning) {
                    model.loadCleanupReceipts()
                }
                if let receipt = activeReceipt {
                    compactAction(L("恢复 %@ 项", String(describing: receipt.remaining)), icon: "arrow.uturn.backward",
                                  enabled: !model.running && !model.cleanupRunning) {
                        model.restoreCleanup(receipt)
                    }
                }
            }
            .padding(.bottom, 11)
            rule
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if model.cleanupHistoryRunning {
                        Text(L("正在处理清理记录…")).foregroundStyle(muted)
                    }
                    if let message = model.cleanupMessage {
                        Text(message).foregroundStyle(muted).textSelection(.enabled)
                    }
                    if let message = model.cleanupHistoryMessage {
                        Text(message).foregroundStyle(muted).textSelection(.enabled)
                    }
                    ForEach(model.issueReports, id: \.date) { report in
                        DisclosureGroup(report.date.formatted() + " · " + report.summary) {
                            ForEach(report.issues.indices, id: \.self) { index in
                                let issue = report.issues[index]
                                VStack(alignment: .leading, spacing: 3) {
                                    Text((issue.path as NSString).abbreviatingWithTildeInPath)
                                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    Text((issue.failed ? L("失败") : L("跳过")) + " · " + sizeText(issue.bytes) + " · " + issue.reason)
                                        .foregroundStyle(muted)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                            }
                        }
                    }
                    if model.issueReports.isEmpty && model.cleanupReceipts.isEmpty && model.androidHistory.isEmpty && model.interruptedDownloads.isEmpty && model.specialtyReceipts.isEmpty && !model.cleanupHistoryRunning && model.cleanupHistoryMessage == nil {
                        Text(L("暂无清理记录。")).foregroundStyle(muted)
                    }
                    if restorableReceipts.count > 1 && activeReceipt == nil {
                        Text(L("选择要恢复的批次。")).foregroundStyle(muted)
                    }
                    ForEach(model.specialtyReceipts) { receipt in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(Set(receipt.batch.artifacts.map { $0.kind.title }).sorted().joined(separator: " · ")).fontWeight(.semibold)
                            Text(projectCheckDate(receipt.batch.date))
                            if receipt.restored > 0 {
                                Text(L("已恢复 %@ 项", receipt.restored.formatted()))
                            }
                            if receipt.remaining > 0 {
                                if !receipt.inTrash { Text(L("仍在暂存区，请从清理记录恢复。")).foregroundStyle(muted) }
                                compactAction(L("恢复 %@ 项", receipt.remaining.formatted()), icon: "arrow.uturn.backward",
                                              enabled: !model.running && !model.cleanupRunning && !model.specialtyReadOnly) {
                                    model.restoreSpecialty(receipt)
                                }
                            } else if receipt.restored < receipt.batch.artifacts.count {
                                Text(L("当前没有可恢复的文件")).foregroundStyle(muted)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).background(surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                    ForEach(model.interruptedDownloads) { download in
                        HStack {
                            Text(L("Android 临时下载 · %@", sizeText(download.proof.file.size)))
                            Spacer()
                            compactAction(L("移到废纸篓"), icon: "trash",
                                          enabled: !model.running && !model.cleanupRunning && !model.specialtyReadOnly && !model.developmentLoading) {
                                downloadToDiscard = download
                            }
                        }
                        .padding(10).background(surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                    ForEach(model.androidHistory.issues) { issue in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("Android 恢复批次异常")).fontWeight(.semibold)
                            Text(issue.reason).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
                            Text(issue.location.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            compactAction(L("在访达中显示"), icon: "folder") {
                                NSWorkspace.shared.activateFileViewerSelecting([issue.location])
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).background(surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                    ForEach(model.androidHistory.entries, id: \.folder) { receipt in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(receipt.record.item.title).fontWeight(.semibold)
                            Text(receipt.record.item.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            if let bytes = receipt.estimatedBackupBytes {
                                Text(L("恢复副本约 %@", sizeText(bytes))).foregroundStyle(muted)
                            }
                            if receipt.markerConflict || receipt.unavailable || receipt.archiveBlocked || receipt.ownershipBlocked {
                                Group {
                                    if receipt.archiveUnreadable {
                                        Text(receipt.finalizationHint)
                                    } else if receipt.archiveBlocked || receipt.eligibility == .invalidArchive {
                                        Text(L("恢复归档缺失或已变化，请核对 official.zip。"))
                                    } else if receipt.ownershipBlocked || receipt.eligibility == .invalidMetadata {
                                        Text(L("无法核实镜像信息或备份归属，请检查批次目录。"))
                                    } else if receipt.eligibility == .invalidPath {
                                        Text(L("无法安全访问恢复路径，请检查目录和权限。"))
                                    } else if receipt.markersBlocked {
                                        Text(receipt.finalizationHint)
                                    } else if receipt.pendingFinalization || receipt.canRestore {
                                        Text(L("恢复标记重名。收尾时会保留原文件，另存标记。"))
                                    } else if receipt.restored {
                                        Text(L("已保留重名文件。"))
                                    } else {
                                        Text(L("已保留重名文件。请在访达中核对后刷新记录。"))
                                    }
                                }
                                .foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
                                compactAction(L("在访达中显示"), icon: "folder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([receipt.folder])
                                }
                            }
                            if receipt.preparing {
                                Text(L("备份准备中断，尚未执行卸载。")).foregroundStyle(muted)
                            } else if receipt.retired {
                                Text(L("旧镜像归档已移除。"))
                            } else if receipt.pendingFinalization && !receipt.canFinish {
                                Text(L("镜像已恢复，归档暂时保留。")).foregroundStyle(muted)
                            } else if receipt.canFinish {
                                compactAction(receipt.markerConflict ? L("保留重名文件并收尾") : L("镜像已恢复，重试收尾"), icon: "arrow.clockwise",
                                              enabled: !model.running && !model.cleanupRunning && !model.specialtyReadOnly) {
                                    model.restoreAndroidImage(receipt.record, finishOnly: true)
                                }
                            } else if receipt.archiveOnly {
                                Text(L("仅剩旧归档，无法原位恢复。")).foregroundStyle(muted)
                            } else if receipt.restored {
                                Text(L("已原位恢复 Android 系统镜像。"))
                            } else if receipt.canRestore {
                                compactAction(L("恢复 Android 系统镜像"), icon: "arrow.uturn.backward",
                                              enabled: !model.running && !model.cleanupRunning && !model.specialtyReadOnly) { model.restoreAndroidImage(receipt.record) }
                            } else if !receipt.unavailable {
                                Text(L("恢复位置已有内容，恢复副本已保留。"))
                            }
                            if receipt.canAbandon {
                                compactAction(receipt.archiveOnly ? L("将旧归档移到废纸篓…") : L("撤销备份…"), icon: "trash",
                                              enabled: !model.running && !model.cleanupRunning && !model.specialtyReadOnly && !model.developmentLoading) {
                                    backupToDiscard = receipt.record
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).background(surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                    ForEach(model.cleanupReceipts) { receipt in
                        if receipt.remaining > 0 && restorableReceipts.count > 1 {
                            Button {
                                selectedReceiptID = receipt.id
                            } label: {
                                cleanupReceiptRow(receipt)
                            }.buttonStyle(.plain)
                                .disabled(model.cleanupRunning)
                                .accessibilityAddTraits(activeReceipt?.id == receipt.id ? .isSelected : [])
                        } else {
                            cleanupReceiptRow(receipt)
                        }
                    }
                }
                .font(.system(size: 12))
                .padding(.vertical, 12)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func cleanupReceiptRow(_ receipt: CleanupReceipt) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(projectCheckDate(receipt.plan.created))
                .fontWeight(.semibold)
            if receipt.restored > 0 {
                Text(L("已恢复 %@ 项", String(describing: receipt.restored)))
                    .fontWeight(.semibold)
                if receipt.remaining > 0 {
                    Text(L("仍可恢复 %@ 项 · %@", String(describing: receipt.remaining), String(describing: sizeText(receipt.remainingBytes))))
                        .foregroundStyle(muted)
                } else if let moved = receipt.moved, moved > receipt.restored {
                    Text(L("本批曾移动 %@ 项 · 其余文件不可恢复", String(describing: moved)))
                        .foregroundStyle(muted)
                }
            } else if let moved = receipt.moved, receipt.remaining == 0 {
                Text(L("本批曾移动 %@ 项 · 没有可恢复的文件", String(describing: moved)))
            } else if let moved = receipt.moved {
                Text(L("本批移动 %@ 项 · %@ · 可恢复 %@ 项 · %@", String(describing: moved), String(describing: receipt.location ?? L("无可见批次")), String(describing: receipt.remaining), String(describing: sizeText(receipt.remainingBytes))))
            } else {
                Text(L("批次未完成 · 当前可恢复 %@ 项 · %@", String(describing: receipt.remaining), String(describing: sizeText(receipt.remainingBytes))))
            }
            if receipt.unexpected > 0 {
                Text(L("废纸篓中有 %@ 项身份不一致，请手动核对批次 %@。", String(describing: receipt.unexpected), String(describing: receipt.plan.trashName)))
            }
            Text(displayPath(receipt.plan.source)).font(.system(size: 11, design: .monospaced))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if activeReceipt?.id == receipt.id {
                RoundedRectangle(cornerRadius: 8).strokeBorder(accent, lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
    }

    private var footer: some View {
        HStack(spacing: 12) {
            footerSummary
            Spacer(minLength: 10)
            Rectangle().fill(line).frame(width: 1, height: 34).padding(.trailing, 10)
            footerAction
        }
        .frame(minHeight: 38)
    }

    private enum FooterAction {
        case scan, rescan, cancelScan, review, retryGradle, move, history, trash, android, runtime, mixed

        var label: (title: String, icon: String) {
            switch self {
            case .scan: return (L("扫描"), "arrow.clockwise")
            case .rescan: return (L("重新扫描"), "arrow.clockwise")
            case .cancelScan: return (L("取消扫描"), "xmark")
            case .review: return (L("核对中…"), "arrow.clockwise")
            case .retryGradle: return (L("重新核对"), "arrow.clockwise")
            case .move: return (L("清理中…"), "trash")
            case .history: return (L("处理中…"), "arrow.clockwise")
            case .trash: return (L("移到废纸篓"), "trash")
            case .mixed: return (L("处理所选…"), "checklist")
            case .runtime: return (L("移除运行时"), "externaldrive.badge.minus")
            case .android: return (L("卸载系统镜像…"), "externaldrive.badge.minus")
            }
        }
    }

    private var currentFooterAction: FooterAction {
        if model.running { return .cancelScan }
        if model.cleanupMoving { return .move }
        if model.cleanupHistoryRunning { return .history }
        if model.cleanupRunning { return .review }
        let selected = model.homeSelection
        if selected.mixed { return .mixed }
        if !selected.runtimes.isEmpty { return .runtime }
        if selected.android != nil { return .android }
        if selected.trash.count > 0 { return .trash }
        if model.report?.gradleBusy == true { return .retryGradle }
        return model.offersRescan ? .rescan : .scan
    }

    private struct CleanupIndicator: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var rotating = false

        var body: some View {
            Group {
                if reduceMotion {
                    Image(systemName: "hourglass")
                } else {
                    ZStack {
                        Circle().stroke(lineWidth: 2).opacity(0.24)
                        Circle().trim(from: 0, to: 0.31)
                            .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(rotating ? 360 : 0))
                            .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: rotating)
                    }
                    .onAppear { rotating = true }
                    .onDisappear { rotating = false }
                }
            }.frame(width: 15, height: 15).accessibilityHidden(true)
        }
    }

    private struct FooterButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
        }
    }

    private var footerAction: some View {
        let action = currentFooterAction
        let reviewing = action == .review
        var label = action.label
        if action == .trash { label.title = L("清理 %@", sizeText(model.batch.bytes)) }
        let available: Bool
        switch action {
        case .review, .move, .history: available = false
        case .android, .runtime, .mixed: available = !model.developmentLoading
        case .scan, .rescan: available = !model.scope.isEmpty
        case .cancelScan, .trash, .retryGradle: available = true
        }

        return Button(role: action == .trash || action == .android || action == .runtime || action == .mixed ? .destructive : nil) {
            if let event = NSApp.currentEvent {
                if event.type == .keyDown && event.isARepeat { return }
                // Do not let a second click on the scan button cancel or trash.
                if action == .cancelScan || action == .trash || action == .scan || action == .rescan,
                   event.type == .leftMouseUp, event.clickCount > 1 { return }
            }
            switch action {
            case .scan, .rescan:
                expanded.removeAll()
                expandedProductIDs.removeAll()
                scanScrollRequest.toggle()
                model.scan()
            case .cancelScan:
                model.cancel()
            case .retryGradle:
                model.retryGradleCleanup()
            case .trash:
                if !model.homeSelection.needsConfirmation { model.performCleanup() }
                else { confirmation = model.homeSelection }
            case .runtime, .android, .mixed:
                confirmation = model.homeSelection
            case .review, .move, .history:
                break
            }
        } label: {
            HStack(spacing: 9) {
                Text(label.title).lineLimit(1).minimumScaleFactor(0.8)
                if action == .move {
                    CleanupIndicator()
                } else {
                    Image(systemName: label.icon).font(.system(size: 14, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }.font(.system(size: 16, weight: .semibold)).foregroundStyle(accentInk)
                .frame(width: 205, height: 38)
                .background(accent, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(FooterButtonStyle()).disabled(!available)
            .opacity(available || reviewing || action == .move ? 1 : 0.47)
            .accessibilityLabel(reviewing ? action.label.title : label.title)
            .accessibilityIdentifier("disk-primary-action")
            .task(id: reviewing) {
                showReviewProgress = false
                guard reviewing else { return }
                // Show feedback for slower checks without changing the action button.
                do { try await Task.sleep(nanoseconds: 300_000_000) }
                catch { return }
                showReviewProgress = true
            }
    }

    private var footerHint: String {
        if let error = model.error { return error }
        if model.specialtyReadOnly { return L("真实文件保留原位") }
        if model.scope.isEmpty { return L("请至少选择一类") }
        guard let report = model.report else { return L("已选 %@ 类", model.scope.count.formatted()) }
        if !report.discoveryIssues.isEmpty { return L("部分扫描结果不可用") }
        if report.gradleBusy { return L("缓存占用中") }
        if report.partial { return L("部分项目未通过核对，请展开查看") }
        return report.totalBytes > 0 ? L("未选择要清理的文件") : L("无可清理项")
    }

    private var footerSummary: some View {
        let selected = model.homeSelection
        return HStack(spacing: 12) {
            Image(systemName: "cylinder").font(.system(size: 24)).foregroundStyle(muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if model.cleanupMoving || selected.mixed {
                    Text(L("本批 %@ 项 · %@", selected.count.formatted(), sizeText(selected.bytes)))
                        .font(.system(size: 16, weight: .semibold)).monospacedDigit()
                    if model.canStop {
                        Button(L("处理完当前批次后停止")) { model.stopAfterBatch() }.font(.system(size: 11))
                    } else if model.stopping {
                        Text(L("正在停止…")).font(.system(size: 11))
                    } else if selected.mixed {
                        Text(selected.runtimes.isEmpty ? L("含已选系统组件") : L("保留设备数据 · 需重新下载才能使用"))
                            .font(.system(size: 11)).foregroundStyle(muted)
                    }
                } else if !selected.runtimes.isEmpty {
                    Text(L("已选 %@ 个运行时 · %@", selected.runtimes.count.formatted(),
                           sizeText(selected.bytes)))
                        .font(.system(size: 15, weight: .semibold))
                    Text(L("保留设备数据 · 需重新下载才能使用")).font(.system(size: 11)).foregroundStyle(muted)
                } else if let image = selected.android {
                    Text(image.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(DevelopmentCleanupKind.androidImage.title).font(.system(size: 11)).foregroundStyle(muted)
                } else if selected.trash.count > 0 {
                    Text(L("本批 %@ 项 · %@", selected.count.formatted(), sizeText(selected.bytes)))
                        .font(.system(size: 16, weight: .semibold)).monospacedDigit()
                    Text(L("移到废纸篓，可从清理记录恢复")).font(.system(size: 11)).foregroundStyle(muted)
                } else if let message = model.cleanupMessage {
                    if model.incompleteMove {
                        Button(action: openCleanupHistory) {
                            Label(L("清理未全部完成") + " · " + L("查看原因"), systemImage: "exclamationmark.circle")
                                .font(.system(size: 13, weight: .semibold))
                        }.buttonStyle(.plain)
                    }
                    Text(message).font(.system(size: model.incompleteMove ? 11 : 13, weight: .medium))
                        .lineLimit(2).help(message)
                    if !model.incompleteMove, let change = model.freeSpaceChange {
                        Text(L("磁盘可用空间变化") + " " + (change < 0 ? "−" : "+") + sizeText(abs(change)))
                            .font(.system(size: 11)).foregroundStyle(muted)
                    }
                } else if model.running {
                    Text(L("已发现可清理空间")).font(.system(size: 11)).foregroundStyle(muted)
                    Text(sizeText(model.scanProgress.snapshot.totalBytes))
                        .font(.system(size: 16, weight: .semibold)).monospacedDigit()
                } else if currentFooterAction == .review && showReviewProgress {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small).tint(muted).accessibilityHidden(true)
                        Text(L("核对中…")).font(.system(size: 13, weight: .medium))
                    }.foregroundStyle(muted)
                } else if !model.running && !model.cleanupRunning {
                    Text(footerHint)
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(muted)
                }
            }
        }.frame(minHeight: 34, alignment: .leading)
    }

    private func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
    }

    private func percentage(_ bytes: Int64, of capacity: Int64) -> String {
        guard capacity > 0 else { return "—" }
        return (Double(bytes) / Double(capacity)).formatted(.percent.precision(.fractionLength(1)))
    }
}

private struct XcodeBuildFileList: View {
    let preview: XcodeBuildPreview
    @State private var visibleCount = 12

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(preview.files.prefix(visibleCount)) { file in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(file.relativePath).font(.system(size: 11, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle).help(file.relativePath)
                        Spacer(minLength: 0)
                        Text(sizeText(file.bytes)).monospacedDigit()
                    }
                }
                if visibleCount < preview.files.count {
                    Button(L("显示更多文件")) { visibleCount += 12 }.buttonStyle(.plain)
                }
            }.padding(.top, 6)
        } label: {
            Text(L("编译文件（%@）· %@", String(describing: preview.files.count), String(describing: sizeText(preview.bytes))))
        }
    }
}
