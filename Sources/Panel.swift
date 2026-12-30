import SwiftUI
import AppKit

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

struct Panel: View {
    static let size = NSSize(width: 640, height: 560)

    @ObservedObject var model: ScanModel
    @ObservedObject var preferences: GladePreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let startsInProject: Bool
    let showPreferences: (GladePreferences.Page) -> Void
    let chooseProject: (@escaping (URL) -> Void) -> Void
    @SwiftUI.State private var expansionOverrides: [String: Bool] = [:]
    @SwiftUI.State private var scanScrollRequest = false
    @SwiftUI.State private var showingCleanupHistory = false
    @SwiftUI.State private var showingSpecialty = false
    @SwiftUI.State private var showReviewProgress = false
    @SwiftUI.State private var expandedCleanupPlan: UUID?
    @SwiftUI.State private var selectedReceiptID: UUID?
    @SwiftUI.State private var showingDevelopmentCleanup = false
    @SwiftUI.State private var developmentScrollRequest = false
    @SwiftUI.State private var showingRepositories = false
    @SwiftUI.State private var showingSessions = false
    @SwiftUI.State private var showingProject = false
    @SwiftUI.State private var showingProjectDetail = false
    @SwiftUI.State private var showingAllProjects = false
    @SwiftUI.State private var projectFolder = 0
    @SwiftUI.State private var projectScrollRequest = false
    @SwiftUI.State private var androidRemovalItem: DevelopmentCleanupItem?
    @SwiftUI.State private var selectedAndroidID: String?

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
    private let toolCardSpacing: CGFloat = 8
    private enum Section: Hashable { case top, development, project }
    private let toolSizeWidth: CGFloat = 94
    private let toolCleanupWidth: CGFloat = 164
    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header.padding(.bottom, 11)
                rule
                overviewPage
                rule
                if showingSpecialty || model.specialtyReadOnly { specialtyFooter.padding(.top, 11) }
                else if showingProject && showingProjectDetail {
                    Text(L("项目盘点为只读"))
                        .font(.system(size: 12)).foregroundStyle(muted)
                        .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
                        .padding(.top, 8)
                } else { footer.padding(.top, 11) }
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
            if model.result == nil && model.error == nil { model.scan() }
            if model.specialtyReadOnly { model.inspectSpecialty() }
        }
        .onChange(of: model.cleanupPlan?.id) { plan in if plan != nil { selectedAndroidID = nil } }
        .alert(L("卸载此 Android 系统镜像？"), isPresented: Binding(
            get: { androidRemovalItem != nil }, set: { if !$0 { androidRemovalItem = nil } }
        ), presenting: androidRemovalItem) { item in
            Button(L("卸载系统镜像"), role: .destructive) { model.removeAndroidImage(item) }
            Button(L("取消"), role: .cancel) {}
        } message: { item in
            Text(item.title + "\n" + item.path + "\n\n" + L("Glade 会重新核对 AVD 引用。恢复副本会保留，暂不会释放全部空间。"))
        }
    }

    private var overviewPage: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) {
                    if model.running {
                        diskScanCard.padding(.vertical, 12)
                    } else if let result = model.result {
                        specialtyDisk(result)
                        specialtyMetrics
                        if !showingSpecialty {
                            inventory(result) {
                                setDevelopmentCleanupExpanded(true)
                                developmentScrollRequest.toggle()
                            }
                            if let plan = model.cleanupPlan { cleanupDetails(plan) }
                        }
                        specialtySection
                    } else if showingSpecialty {
                        specialtySection
                    }
                    if let message = model.cleanupMessage, !model.gradleCacheWaiting || showingSpecialty {
                        Text(message).font(.system(size: 12)).foregroundStyle(muted)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10)
                    }
                    if let error = model.error {
                        Text(error).font(.system(size: 12)).foregroundStyle(muted)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10)
                    }
                    if !showingSpecialty {
                        developmentCleanupSection.id(Section.development)
                        rule
                        projectSection.id(Section.project)
                        protected
                    }
                }
                .padding(.horizontal, 1)
                .id(Section.top)
            }
            .onChange(of: scanScrollRequest) { _ in scroll.scrollTo(Section.top, anchor: .top) }
            .onChange(of: developmentScrollRequest) { _ in scroll.scrollTo(Section.development, anchor: .top) }
            .onChange(of: projectScrollRequest) { _ in scroll.scrollTo(Section.project, anchor: .top) }
            .onChange(of: projectFolder) { _ in scroll.scrollTo(Section.project, anchor: .top) }
        }
    }

    private func specialtyDisk(_ result: ScanResult) -> some View {
        let used = max(0, result.capacity - result.free)
        let fraction = result.capacity > 0 ? min(1, Double(used) / Double(result.capacity)) : 0
        return VStack(alignment: .leading, spacing: 7) {
            Text(result.volumeName).font(.system(size: 17, weight: .semibold))
            Text(L("总容量 %@ · 可用 %@", sizeText(result.capacity), sizeText(result.free)))
                .font(.system(size: 13)).foregroundStyle(muted)
            GeometryReader { bounds in
                Capsule().fill(inset)
                    .overlay(alignment: .leading) { Capsule().fill(accent.opacity(0.72)).frame(width: bounds.size.width * fraction) }
            }
            .frame(height: 10)
            .accessibilityLabel(L("磁盘已用 %@", percentage(used, of: result.capacity)))
        }
        .padding(.vertical, 12)
    }

    private struct SpecialtyGroup: Identifiable {
        let rows: [SpecialtyCandidate]
        var id: String { rows[0].id }
    }

    private var specialtyGroups: [[SpecialtyCandidate]] {
        let groups = Dictionary(grouping: model.specialtyCandidates) { candidate in
            candidate.kind == .xcodeCache ? candidate.url.deletingLastPathComponent().path : candidate.id
        }
        return groups.values.sorted {
            let order: [SpecialtyKind] = [.ndk27, .ndk25, .xcodeCache, .android35]
            let first = order.firstIndex(of: $0[0].kind) ?? 0
            let second = order.firstIndex(of: $1[0].kind) ?? 0
            return first == second ? $0[0].id < $1[0].id : first < second
        }
    }

    private var specialtyEligible: Int64 {
        specialtyGroups.filter { $0.allSatisfy { $0.artifact != nil } }.flatMap { $0 }.reduce(0) { $0 + $1.bytes }
    }

    private var specialtySelectedBytes: Int64 { model.specialtyBatch.reduce(0) { $0 + $1.bytes } }

    private var specialtyMetrics: some View {
        let released = model.specialtyReceipts.first?.releasedBytes
        let visiblePlan = showingSpecialty || model.specialtyReadOnly ? nil : model.cleanupPlan
        let batchBytes = visiblePlan?.bytes ?? specialtySelectedBytes
        let batchCount = visiblePlan?.entries.count ?? model.specialtyBatch.count
        return HStack(spacing: 0) {
            specialtyMetric(L("专项可处理总量"), model.specialtyChecked ? sizeText(specialtyEligible) : "—",
                            model.specialtyLoading ? L("正在扫描…")
                            : model.specialtyChecked ? L("已通过安全核对") : L("展开后自动扫描"))
            Rectangle().fill(line).frame(width: 1, height: 43)
            specialtyMetric(L("本批大小"), sizeText(batchBytes), visiblePlan?.title ?? L("本批已选 %@ 项", batchCount.formatted()))
            Rectangle().fill(line).frame(width: 1, height: 43)
            specialtyMetric(L("实际释放空间"), released.map(sizeText) ?? "—",
                            released == nil ? L("尚无已核实的释放记录") : L("本批仍在废纸篓"))
        }
        .padding(.vertical, 9)
        .background(surface, in: RoundedRectangle(cornerRadius: 8))
        .padding(.bottom, 8)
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

    private var specialtySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showingSpecialty.toggle()
                if showingSpecialty {
                    scanScrollRequest.toggle()
                    if !model.specialtyChecked { model.inspectSpecialty() }
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L("GB 级专项清理")).font(.system(size: 14, weight: .semibold))
                        if !showingSpecialty {
                            Text(L("下载压缩包和 Xcode 编译缓存")).font(.system(size: 11)).foregroundStyle(muted)
                        }
                    }
                    Spacer()
                    if !specialtyGroups.isEmpty {
                        let listed = specialtyGroups.flatMap { $0 }.reduce(Int64(0)) { $0 + $1.bytes }
                        Text(L("%@ 项 · %@", specialtyGroups.count.formatted(), sizeText(listed)))
                            .font(.system(size: 11)).foregroundStyle(muted)
                    }
                    Image(systemName: showingSpecialty ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(muted)
                }
                .padding(10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("specialty-disclosure")
            .background { if !showingSpecialty { cardSurface } }
            if showingSpecialty {
                if model.specialtyLoading {
                    Text(L("正在核对专项清理…")).font(.system(size: 12)).foregroundStyle(muted).padding(10)
                }
                ForEach(specialtyGroups.map { SpecialtyGroup(rows: $0) }) { group in
                    specialtyRow(group.rows)
                }
                if !model.specialtyLoading && model.specialtyChecked {
                    if specialtyGroups.isEmpty {
                        Text(L("在常用开发目录中未发现清理候选。"))
                            .font(.system(size: 12)).foregroundStyle(muted).padding(10)
                    }
                    if model.specialtyPartial {
                        Text(L("部分开发目录未能完整扫描。"))
                            .font(.system(size: 11)).foregroundStyle(muted).padding(10)
                    }
                }
            }
        }.padding(.vertical, 6)
    }

    private func specialtyRow(_ group: [SpecialtyCandidate]) -> some View {
        let first = group[0]
        let eligible = group.allSatisfy { $0.artifact != nil }
        let selected = group.allSatisfy { model.specialtySelection.contains($0.id) }
        let detail = group.first(where: { $0.artifact == nil })?.reason ?? first.reason
        let home = FileManager.default.homeDirectoryForCurrentUser
        let project = GitRepositoryInventory.searchLocations.lazy.compactMap { location -> String? in
            let prefix = home.appendingPathComponent(location).path + "/"
            guard first.url.path.hasPrefix(prefix) else { return nil }
            return first.url.path.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
        }.first
        let title = project.map { $0 + " · " + first.kind.title } ?? first.kind.title
        return VStack(spacing: 0) {
            rule
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(detail).font(.system(size: 11)).foregroundStyle(muted)
                }
                Spacer()
                Text(sizeText(group.reduce(0) { $0 + $1.bytes }))
                    .font(.system(size: 12)).foregroundStyle(muted).monospacedDigit()
                if eligible {
                    Toggle(L("选择 %@ 清理", first.kind.title), isOn: Binding(
                        get: { selected }, set: { _ in model.toggleSpecialty(group) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(model.specialtyLoading || model.cleanupRunning)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .help(group.map { $0.url.path }.joined(separator: "\n"))
        }
    }

    private var specialtyFooter: some View {
        let hasSelection = !model.specialtyBatch.isEmpty
        let canAct = !model.specialtyReadOnly && !model.specialtyLoading && !model.running && !model.cleanupRunning
        let hasEligible = specialtyEligible > 0
        let enabled = canAct && (hasSelection || !hasEligible)
        let title = model.cleanupMoving ? L("清理中…")
            : model.specialtyLoading ? L("扫描中…")
            : hasSelection || hasEligible || model.specialtyReadOnly ? L("移到废纸篓") : L("重新扫描")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.specialtyReadOnly ? L("只读验收 · 0 项可选") : L("本批 %@ 项 · %@",
                     model.specialtyBatch.count.formatted(), sizeText(specialtySelectedBytes)))
                    .font(.system(size: 14, weight: .semibold))
                Text(model.specialtyReadOnly ? L("真实文件保留原位")
                     : hasSelection ? L("可从清理记录原位恢复")
                     : hasEligible ? L("勾选要清理的项目") : L("只读扫描"))
                    .font(.system(size: 11)).foregroundStyle(muted)
            }
            Spacer()
            Button(role: hasSelection ? .destructive : nil) {
                if hasSelection { model.performSpecialtyCleanup() }
                else { model.inspectSpecialty() }
            } label: {
                Label(title, systemImage: hasEligible || model.specialtyReadOnly ? "trash" : "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(accentInk)
                    .frame(width: 205, height: 38).background(accent, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.4)
            .accessibilityIdentifier("specialty-primary-action")
        }
    }

    private var diskScanCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 25, weight: .medium))
                    .foregroundStyle(muted)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("正在盘点磁盘占用"))
                        .font(.system(size: 16, weight: .semibold))
                    Text(L("读取磁盘容量、Xcode 和 Gradle 的占用"))
                        .font(.system(size: 12))
                        .foregroundStyle(muted)
                }
            }
            DiskScanIndicator(reduceMotion: reduceMotion)
                .frame(height: 3)
                .accessibilityHidden(true)
            Label(L("只读扫描"), systemImage: "lock")
                .font(.system(size: 11)).foregroundStyle(muted)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { cardSurface }
    }

    private func setDevelopmentCleanupExpanded(_ expanded: Bool) {
        showingDevelopmentCleanup = expanded
        if expanded && model.developmentItems == nil { model.scanDevelopmentCleanup() }
    }

    private var developmentCleanupSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                setDevelopmentCleanupExpanded(!showingDevelopmentCleanup)
            } label: {
                sectionLabel(L("开发产物与模拟器"), icon: "shippingbox", expanded: showingDevelopmentCleanup)
            }.buttonStyle(.plain)
                .accessibilityValue(showingDevelopmentCleanup ? L("已展开") : L("已收起"))

            if showingDevelopmentCleanup {
                VStack(alignment: .leading, spacing: 12) {
                    if model.developmentLoading {
                        Text(L("正在读取编译产物、运行时及系统镜像…")).foregroundStyle(muted)
                    } else if let error = model.developmentError {
                        Text(error).foregroundStyle(muted)
                    } else if let items = model.developmentItems {
                        Text(L("模拟器设备数据始终保留")).foregroundStyle(muted)
                        ForEach(DevelopmentCleanupKind.allCases, id: \.self) { kind in
                            let group = items.filter { $0.kind == kind }
                            VStack(alignment: .leading, spacing: 6) {
                                Text(kind.title).font(.system(size: 13, weight: .semibold))
                                if kind == .xcodeBuild && group.allSatisfy({ !$0.canPreview && !$0.path.isEmpty }) {
                                    Text(L("未发现符合清理条件的 Xcode 编译文件。")).foregroundStyle(muted)
                                } else if group.isEmpty {
                                    Text(L("未发现条目")).foregroundStyle(muted)
                                }
                                ForEach(group) { developmentCleanupRow($0) }
                            }
                        }
                    }
                    if !model.developmentLoading {
                        compactAction(L("刷新开发产物"), icon: "arrow.clockwise", enabled: !model.cleanupWriting) {
                            model.scanDevelopmentCleanup()
                        }
                    }
                }
                .font(.system(size: 12))
                .padding(.horizontal, 8).padding(.bottom, 10)
            }
        }
    }

    private func developmentCleanupRow(_ item: DevelopmentCleanupItem) -> some View {
        HStack(alignment: .top, spacing: 14) {
            developmentCleanupDisclosure(item)
            if item.xcodePreview != nil {
                checkBox(label: L("选择 %@ 编译产物", String(describing: item.title)),
                         checked: model.cleanupPlan?.isXcode == true && model.cleanupPlan?.source.path == item.path,
                         disabled: model.running || model.cleanupRunning || model.developmentLoading) {
                    model.toggleXcodeCleanup(item)
                }
            } else if canSelectAndroid(item) {
                checkBox(label: L("选择 Android 系统镜像"), checked: selectedAndroidID == item.id,
                         disabled: model.running || model.cleanupRunning || model.developmentLoading) {
                    if selectedAndroidID == item.id { selectedAndroidID = nil }
                    else { model.clearCleanupSelection(); selectedAndroidID = item.id }
                }
            }
        }.padding(.horizontal, 7).padding(.vertical, 8)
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
                } else if item.canPreview && item.kind != .androidImage {
                    Text(L("清理尚未开放"))
                }
                if item.canPreview, let archive = item.androidRecoverySource {
                    if model.androidRecoveryItem == item.id, let recovery = model.androidRecovery {
                        Text(L("同修订版恢复归档已核验 · %@", sizeText(recovery.archive.size)))
                        if AndroidImageRemoval.tools(for: item) == nil {
                            Text(L("此 SDK 没有可核实的 SDK Manager，镜像保持原位。"))
                        }
                        compactAction(L("移除临时归档"), icon: "xmark", enabled: !model.cleanupRunning) { model.discardAndroidRecovery() }
                    } else if model.androidRecoveryItem == item.id && model.androidRecoveryError == nil {
                        compactAction(L("取消下载"), icon: "xmark") { model.discardAndroidRecovery() }
                    } else {
                        if model.androidRecoveryItem == item.id, let error = model.androidRecoveryError { Text(error) }
                        compactAction(L("下载并验证恢复归档 · %@", sizeText(archive.size)), icon: "arrow.down.circle",
                                      enabled: !model.cleanupRunning && !model.running) {
                            model.prepareAndroidRecovery(item)
                        }
                    }
                }
            }.foregroundStyle(muted).padding(.top, 6)
        } label: {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).fontWeight(.medium)
                    Text(item.recommendation).font(.system(size: 11)).foregroundStyle(muted)
                }
                Spacer()
                if let bytes = item.bytes {
                    Text(sizeText(bytes)).monospacedDigit().foregroundStyle(muted)
                }
            }
        }
    }

    private func canSelectAndroid(_ item: DevelopmentCleanupItem) -> Bool {
        item.canPreview && model.androidRecoveryItem == item.id && model.androidRecovery != nil
            && AndroidImageRemoval.tools(for: item) != nil
    }

    private var selectedAndroid: DevelopmentCleanupItem? {
        model.developmentItems?.first { $0.id == selectedAndroidID && canSelectAndroid($0) }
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
                .padding(.horizontal, 8).padding(.bottom, 10)
            }
        }.padding(.top, 8)
    }

    private var projectList: some View {
        let projects = model.suggestedProjects ?? []
        let rows = showingAllProjects ? projects[...] : projects.prefix(8)
        return VStack(alignment: .leading, spacing: 0) {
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
                        if let summary = model.suggestedProjectSizes[project.root.standardizedFileURL.path] {
                            Text((summary.partial ? "≥ " : "") + sizeText(summary.bytes))
                                .monospacedDigit().foregroundStyle(muted)
                                .help(summary.partial ? L("快速盘点的下限。点击查看项目明细。") : L("已分配空间"))
                        }
                        Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(muted)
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
            Text(L("项目空间变化")).font(.system(size: 13, weight: .semibold))
            if let change = report.change, let previousAt = report.previousAt {
                Text(L("自 %@ · %@", previousAt.formatted(date: .abbreviated, time: .shortened),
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
                Button(L("清理记录"), action: openCleanupHistory).disabled(model.cleanupRunning)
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

    private func inventory(_ result: ScanResult, reviewXcode: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("项目")); Spacer()
                Text(L("扫描结果")).frame(width: toolSizeWidth)
                Text(L("清理选项")).frame(width: toolCleanupWidth)
            }.font(.system(size: 11)).foregroundStyle(muted).padding(.horizontal, 8)
                .frame(height: 25)
                .background(surface, in: RoundedRectangle(cornerRadius: 6))
            ForEach(result.tools, id: \.name) { tool in
                toolRow(tool, reviewXcode: reviewXcode)
            }
        }
    }

    private func toolRow(_ tool: ToolResult, reviewXcode: @escaping () -> Void) -> some View {
        let candidate = tool.candidates.first(where: model.isCleanupSource)
        let expanded = expansionOverrides[tool.name] ?? (candidate.map { model.selected.contains($0.url) } ?? false)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    expansionOverrides[tool.name] = !expanded
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).frame(width: 11)
                        toolIcon(tool.name)
                        Text(tool.name).font(.system(size: 15, weight: .semibold))
                        Spacer(minLength: 4)
                        Text(tool.available == 0 ? L("未找到目录") : sizeText(tool.bytes))
                            .font(.system(size: 12)).frame(width: toolSizeWidth)
                    }.frame(height: 31).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(L("%@ 路径详情", String(describing: tool.name)))
                    .accessibilityValue(expanded ? L("已展开") : L("已收起"))
                Group {
                    if tool.name == "Xcode" {
                        compactAction(L("查看编译产物"), icon: "arrow.right", height: 24, action: reviewXcode)
                            .padding(.vertical, 6)
                            .accessibilityHint(L("开发产物与模拟器"))
                    } else if let candidate {
                        HStack(spacing: 8) {
                            Text(L("缓存占用 %@", sizeText(candidate.bytes))).font(.system(size: 12, weight: .medium))
                            checkBox(label: L("选择 %@ 候选", String(describing: tool.name)),
                                     checked: model.selected.contains(candidate.id),
                                     disabled: model.running || model.cleanupRunning) {
                                model.toggleCleanupSelection(candidate)
                            }
                        }
                    } else {
                        Text(tool.issues == 0 ? L("没有可清理的缓存") : L("暂无法核实可清理的缓存"))
                            .font(.system(size: 12)).foregroundStyle(muted)
                    }
                }
                .frame(width: toolCleanupWidth)
            }.padding(.horizontal, 8)
            rule
            if expanded {
                if tool.candidates.isEmpty {
                    if let root = tool.roots.first {
                        Text(root.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .foregroundStyle(muted).frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                } else {
                    ForEach(tool.candidates) { candidate in
                        candidateRow(candidate).padding(.top, toolCardSpacing)
                    }
                }
                if tool.issues > 0 {
                    Text(L("%@ 处未计入或无法核实", String(describing: tool.issues))).font(.system(size: 11))
                        .foregroundStyle(muted).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                }
            }
        }
    }

    private static let xcodeIcon: NSImage? = {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") else { return nil }
        return workspace.icon(forFile: url.path)
    }()

    private static let gradleIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "GradleIcon", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    private func toolIcon(_ tool: String) -> some View {
        let toolImage: NSImage?
        switch tool {
        case "Xcode": toolImage = Self.xcodeIcon
        case "Gradle": toolImage = Self.gradleIcon
        default: toolImage = nil
        }

        return Group {
            if let icon = toolImage {
                Image(nsImage: icon)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .padding(tool == "Gradle" ? 2 : 0)
            } else {
                Image(systemName: tool == "Xcode" ? "hammer.fill" : "shippingbox.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(muted)
            }
        }
        .frame(width: 23, height: 23)
        .accessibilityHidden(true)
    }

    private func checkBox(label: String, checked: Bool, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(checked ? accent : .clear)
                RoundedRectangle(cornerRadius: 4).strokeBorder(checked ? accent.opacity(0.42) : muted.opacity(0.52))
                if checked { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(accentInk) }
            }.frame(width: 16, height: 16).frame(width: 22, height: 25).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(disabled)
            .opacity(disabled ? 0.35 : 1)
            .accessibilityLabel(label).accessibilityValue(checked ? L("已选") : L("未选"))
    }

    private func candidateRow(_ item: Candidate) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 18)).foregroundStyle(muted).frame(width: 22)
                .padding(.top, 3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text(item.url.lastPathComponent).font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 8)
                    Text(L("%@ 个文件", String(describing: item.files.formatted()))).font(.system(size: 11)).foregroundStyle(muted)
                        .monospacedDigit().fixedSize()
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([item.url])
                    } label: {
                        Image(systemName: "folder").font(.system(size: 11)).frame(width: 20, height: 23)
                    }.buttonStyle(.plain).help(L("在访达中显示")).accessibilityLabel(L("在访达中显示"))
                }
                Text(displayPath(item.url)).font(.system(size: 10)).foregroundStyle(muted)
                    .textSelection(.enabled).help(item.url.path)
                Text(model.isCleanupSource(item) ? item.impact : L("仅供查看")).font(.system(size: 11)).foregroundStyle(muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background { cardSurface }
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
            if let sessions = model.result?.protectedSessions {
                Button {
                    showingSessions.toggle()
                } label: {
                    protectedRow(L("AI 会话"), detail: L("保留对话历史、生成内容与上下文"),
                                 symbol: "sparkle", color: accent, expanded: showingSessions)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityValue(showingSessions ? L("已展开") : L("已收起"))
                if showingSessions {
                    ForEach(sessions, id: \.name) { session in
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
            .padding(.leading, 45).padding(.trailing, 8).padding(.bottom, 10)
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
            .padding(.leading, 45)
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
                HStack(spacing: 5) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 9)
                        .accessibilityHidden(true)
                    Text(title)
                }
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? L("已展开") : L("已收起"))
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text(displayPath(plan.source))
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    Text(L("可从清理记录恢复。清空废纸篓后才会释放空间。"))
                    if plan.isXcode {
                        Text(L("请先退出 Xcode 并结束命令行构建。下次构建会重新生成这些文件。"))
                    }
                    if plan.eligibleCount > plan.entries.count {
                        Text(L("本批为 %@ 个符合条件的文件中占用最大的 %@ 个。", plan.eligibleCount.formatted(), String(plan.entries.count)))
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
                .padding(.top, 8)
            }
        }
        .font(.system(size: 12))
        .padding(12)
        .background { cardSurface }
        .padding(.top, toolCardSpacing)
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
                    if model.cleanupReceipts.isEmpty && model.androidReceipts.isEmpty && model.specialtyReceipts.isEmpty && !model.cleanupHistoryRunning && model.cleanupHistoryMessage == nil {
                        Text(L("暂无清理记录。")).foregroundStyle(muted)
                    }
                    if restorableReceipts.count > 1 && activeReceipt == nil {
                        Text(L("选择要恢复的批次。")).foregroundStyle(muted)
                    }
                    ForEach(model.specialtyReceipts) { receipt in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("GB 级专项清理")).fontWeight(.semibold)
                            Text(receipt.batch.date, format: .dateTime.month().day().hour().minute())
                            if receipt.restored > 0 {
                                Text(L("已恢复 %@ 项", receipt.restored.formatted()))
                            }
                            if receipt.remaining > 0 {
                                compactAction(L("恢复 %@ 项", receipt.remaining.formatted()), icon: "arrow.uturn.backward",
                                              enabled: !model.running && !model.cleanupRunning && !model.specialtyReadOnly) {
                                    model.restoreSpecialty(receipt)
                                }
                            } else if receipt.restored < receipt.batch.artifacts.count {
                                Text(L("当前没有可恢复的专项文件")).foregroundStyle(muted)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).background(surface, in: RoundedRectangle(cornerRadius: 8))
                    }
                    ForEach(model.androidReceipts) { receipt in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(receipt.item.title).fontWeight(.semibold)
                            Text(receipt.item.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            if receipt.restored {
                                Text(L("已原位恢复 Android 系统镜像。"))
                            } else if receipt.canRestore {
                                compactAction(L("恢复 Android 系统镜像"), icon: "arrow.uturn.backward",
                                              enabled: !model.running && !model.cleanupRunning) { model.restoreAndroidImage(receipt) }
                            } else {
                                Text(L("恢复位置已有内容，恢复副本已保留。"))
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
            Text(receipt.plan.created, format: .dateTime.month().day().hour().minute())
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
        case scan, rescan, cancelScan, review, retryGradle, move, history, trash, android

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
            case .android: return (L("卸载系统镜像…"), "externaldrive.badge.minus")
            }
        }
    }

    private var currentFooterAction: FooterAction {
        if model.running { return .cancelScan }
        if model.cleanupMoving { return .move }
        if model.cleanupHistoryRunning { return .history }
        if model.cleanupRunning { return .review }
        if selectedAndroid != nil { return .android }
        if model.cleanupPlan != nil { return .trash }
        if model.gradleCacheWaiting && !model.selected.isEmpty { return .retryGradle }
        if model.result != nil || model.error != nil || model.cleanupMessage != nil { return .rescan }
        return .scan
    }

    private var footerAction: some View {
        let action = currentFooterAction
        let reviewing = action == .review
        let label = (reviewing ? FooterAction.trash : action).label
        let available: Bool
        switch action {
        case .review, .move, .history: available = false
        case .android: available = !model.developmentLoading
        case .scan, .rescan, .cancelScan, .trash, .retryGradle: available = true
        }

        return Button(role: action == .trash || action == .android ? .destructive : nil) {
            if let event = NSApp.currentEvent {
                if event.type == .keyDown && event.isARepeat { return }
                // Do not let a second click on the scan button cancel or trash.
                if action == .cancelScan || action == .trash,
                   event.type == .leftMouseUp, event.clickCount > 1 { return }
            }
            switch action {
            case .scan, .rescan:
                scanScrollRequest.toggle()
                model.scan()
            case .cancelScan:
                model.cancel()
            case .retryGradle:
                model.retryGradleCleanup()
            case .trash:
                model.performCleanup()
            case .android:
                androidRemovalItem = selectedAndroid
            case .review, .move, .history:
                break
            }
        } label: {
            HStack(spacing: 9) {
                Text(label.title)
                Image(systemName: label.icon).font(.system(size: 14, weight: .semibold))
                    .accessibilityHidden(true)
            }.font(.system(size: 16, weight: .semibold)).foregroundStyle(accentInk)
                .frame(width: 205, height: 38)
                .background(accent, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).disabled(!available).opacity(available || reviewing ? 1 : 0.47)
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

    private var footerSummary: some View {
        HStack(spacing: 12) {
            Image(systemName: "cylinder").font(.system(size: 24)).foregroundStyle(muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let image = selectedAndroid {
                    Text(image.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(L("Android 系统镜像")).font(.system(size: 11)).foregroundStyle(muted)
                } else if let plan = model.cleanupPlan {
                    Text(L("本批 %@ 项 · %@", plan.entries.count.formatted(), sizeText(plan.bytes)))
                        .font(.system(size: 16, weight: .semibold)).monospacedDigit()
                    Text(plan.eligibleCount > plan.entries.count
                         ? L("%@ · 共 %@ 项符合条件，可分批清理", plan.title, plan.eligibleCount.formatted())
                         : L("%@ · 可从清理记录恢复", plan.title))
                        .font(.system(size: 11)).foregroundStyle(muted)
                } else if let message = model.cleanupMessage {
                    Text(message).font(.system(size: 13, weight: .medium))
                        .lineLimit(2).help(message)
                } else if model.running {
                    Text(L("正在扫描…")).font(.system(size: 13, weight: .medium)).foregroundStyle(muted)
                } else if currentFooterAction == .review && showReviewProgress {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small).tint(muted).accessibilityHidden(true)
                        Text(L("核对中…")).font(.system(size: 13, weight: .medium))
                    }.foregroundStyle(muted)
                } else if !model.running && !model.cleanupRunning {
                    Text(model.error ?? L("未选择要清理的文件"))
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
