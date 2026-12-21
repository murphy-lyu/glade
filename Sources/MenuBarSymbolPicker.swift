import AppKit

// Adapted from Shadefall's SF Symbols picker.
@MainActor
private final class MenuBarSymbolTileBackground: NSView {
    var highlighted = false {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard highlighted else { return }
        NSColor.labelColor.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
    }
}

@MainActor
private final class MenuBarSymbolTile: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("MenuBarSymbolTile")
    private let glyph = NSImageView()

    override func loadView() {
        view = MenuBarSymbolTileBackground()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.cell)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        glyph.imageScaling = .scaleProportionallyDown
        glyph.setAccessibilityElement(false)
        view.addSubview(glyph)
        NSLayoutConstraint.activate([
            glyph.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 29),
            glyph.heightAnchor.constraint(equalToConstant: 29),
        ])
        applySelection()
    }

    override var isSelected: Bool {
        didSet { if isViewLoaded { applySelection() } }
    }

    func apply(symbol: String, image: NSImage?) {
        glyph.image = image
        view.toolTip = symbol
        view.setAccessibilityLabel(symbol)
        applySelection()
    }

    private func applySelection() {
        view.setAccessibilitySelected(isSelected)
        (view as? MenuBarSymbolTileBackground)?.highlighted = isSelected
        glyph.contentTintColor = isSelected ? .labelColor : .secondaryLabelColor
    }
}

@MainActor
final class MenuBarSymbolPicker: NSObject, NSWindowDelegate, NSSearchFieldDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate {
    static func present(symbolName: String?, parent: NSWindow, completion: @escaping (String?) -> Void) {
        guard parent.isVisible, parent.attachedSheet == nil else {
            completion(nil)
            return
        }
        let picker = MenuBarSymbolPicker(title: L("选择 SF Symbol"), symbolName: symbolName)
        picker.panel.appearance = parent.appearance
        picker.size(on: parent)
        parent.beginSheet(picker.panel) { response in
            completion(response == .OK ? picker.selectedName : nil)
        }
        picker.scrollToSelection()
    }

    private static let preferredSize = NSSize(width: 660, height: 502)
    private static let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 23, weight: .regular)
    private let panel = NSPanel(contentRect: NSRect(origin: .zero, size: preferredSize),
                                styleMask: [.titled, .fullSizeContentView, .closable], backing: .buffered, defer: false)
    private let search = NSSearchField()
    private let gallery = NSCollectionView()
    private let scroll = NSScrollView()
    private let empty = NSTextField(labelWithString: "")
    private let selectedGlyph = NSImageView()
    private let selectedLabel = NSTextField(labelWithString: "")
    private let save = NSButton(title: L("保存"), target: nil, action: nil)
    private let cache = NSCache<NSString, NSImage>()
    private var visibleNames: [String] = []
    private var selectedName: String?

    private init(title: String, symbolName: String?) {
        super.init()
        if MenuBarIcon.symbolImage(named: symbolName) != nil {
            selectedName = symbolName
        }
        panel.title = title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.backgroundColor = .windowBackgroundColor
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        cache.countLimit = 320
        configureGallery()
        configureLayout(title: title)
        updateSelection()
        updateResults(query: "")
        panel.initialFirstResponder = search
        panel.defaultButtonCell = save.cell as? NSButtonCell
    }

    private func configureGallery() {
        let flow = NSCollectionViewFlowLayout()
        flow.itemSize = NSSize(width: 47, height: 44)
        flow.minimumInteritemSpacing = 6
        flow.minimumLineSpacing = 7
        flow.sectionInset = NSEdgeInsets(top: 9, left: 10, bottom: 9, right: 10)
        gallery.collectionViewLayout = flow
        gallery.isSelectable = true
        gallery.allowsEmptySelection = false
        gallery.backgroundColors = [.clear]
        gallery.register(MenuBarSymbolTile.self, forItemWithIdentifier: MenuBarSymbolTile.identifier)
        gallery.dataSource = self
        gallery.delegate = self
        gallery.setAccessibilityLabel(L("SF Symbols"))
        gallery.autoresizingMask = [.width]
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = gallery
    }

    private func configureLayout(title: String) {
        let heading = NSTextField(wrappingLabelWithString: title)
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        search.placeholderString = L("搜索图标")
        search.setAccessibilityLabel(L("搜索图标"))
        search.delegate = self
        let header = NSStackView(views: [heading, search])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 12
        header.edgeInsets = NSEdgeInsets(top: 16, left: 22, bottom: 14, right: 22)
        for view in [heading, search] {
            view.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -44).isActive = true
        }

        let browse = NSBox()
        browse.wantsLayer = true
        browse.boxType = .custom
        browse.titlePosition = .noTitle
        browse.cornerRadius = 10
        browse.borderWidth = 0
        browse.fillColor = NSColor.labelColor.withAlphaComponent(0.05)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        browse.addSubview(scroll)
        empty.font = .systemFont(ofSize: 13)
        empty.textColor = .secondaryLabelColor
        empty.maximumNumberOfLines = 2
        empty.alignment = .center
        empty.translatesAutoresizingMaskIntoConstraints = false
        browse.addSubview(empty)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: browse.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: browse.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: browse.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: browse.bottomAnchor),
            empty.centerYAnchor.constraint(equalTo: browse.centerYAnchor),
            empty.leadingAnchor.constraint(equalTo: browse.leadingAnchor, constant: 20),
            empty.trailingAnchor.constraint(equalTo: browse.trailingAnchor, constant: -20),
        ])

        let cancel = NSButton(title: L("取消"), target: self, action: #selector(dismiss))
        cancel.keyEquivalent = "\u{1B}"
        save.target = self
        save.action = #selector(accept)
        save.keyEquivalent = "\r"
        selectedGlyph.imageScaling = .scaleProportionallyDown
        selectedGlyph.contentTintColor = .secondaryLabelColor
        selectedGlyph.setAccessibilityElement(false)
        selectedLabel.lineBreakMode = .byTruncatingMiddle
        selectedLabel.textColor = .secondaryLabelColor
        selectedLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        selectedLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [selectedGlyph, selectedLabel, NSView(), cancel, save])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets(top: 13, left: 22, bottom: 13, right: 22)
        selectedGlyph.widthAnchor.constraint(equalToConstant: 24).isActive = true
        selectedGlyph.heightAnchor.constraint(equalToConstant: 24).isActive = true
        for button in [cancel, save] {
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
        }
        search.nextKeyView = gallery
        gallery.nextKeyView = cancel
        cancel.nextKeyView = save
        save.nextKeyView = search

        let divider = NSBox()
        divider.boxType = .separator
        let body = NSView()
        for view in [header, browse, divider, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: body.topAnchor),
            header.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            browse.topAnchor.constraint(equalTo: header.bottomAnchor),
            browse.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 22),
            browse.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -22),
            browse.bottomAnchor.constraint(equalTo: divider.topAnchor, constant: -14),
            divider.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        panel.contentView = body
    }

    private func size(on parent: NSWindow) {
        guard let screen = parent.screen ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        let size = NSSize(width: min(Self.preferredSize.width, area.width - 32),
                          height: min(Self.preferredSize.height, area.height - 64))
        panel.setContentSize(size)
        panel.setFrameOrigin(NSPoint(x: min(max(parent.frame.midX - size.width / 2, area.minX + 16),
                                            area.maxX - size.width - 16),
                                     y: min(max(parent.frame.midY - size.height / 2, area.minY + 16),
                                            area.maxY - size.height - 16)))
    }

    private func displayImage(named name: String) -> NSImage? {
        if let image = cache.object(forKey: name as NSString) { return image }
        let image = MenuBarIcon.symbolImage(named: name)?.withSymbolConfiguration(Self.symbolConfiguration)
        if let image { cache.setObject(image, forKey: name as NSString) }
        return image
    }

    private func updateResults(query: String) {
        visibleNames = MenuBarSymbolCatalog.names(query: query)
        gallery.reloadData()
        if let selectedName, let index = visibleNames.firstIndex(of: selectedName) {
            gallery.selectionIndexPaths = [IndexPath(item: index, section: 0)]
        } else {
            gallery.selectionIndexPaths = []
        }
        empty.stringValue = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? L("没有可用的系统图标") : L("未找到匹配的图标")
        empty.isHidden = !visibleNames.isEmpty
        scroll.isHidden = visibleNames.isEmpty
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func scrollToSelection() {
        guard let path = gallery.selectionIndexPaths.first else { return }
        gallery.layoutSubtreeIfNeeded()
        gallery.scrollToItems(at: [path], scrollPosition: .centeredVertically)
    }

    private func updateSelection() {
        selectedGlyph.image = selectedName.flatMap(displayImage(named:))
        selectedLabel.stringValue = selectedName ?? ""
        selectedLabel.toolTip = selectedName
        selectedGlyph.isHidden = selectedName == nil
        selectedLabel.isHidden = selectedName == nil
        save.isEnabled = selectedName != nil
    }

    func controlTextDidChange(_ notification: Notification) {
        updateResults(query: search.currentEditor()?.string ?? search.stringValue)
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        visibleNames.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: MenuBarSymbolTile.identifier, for: indexPath)
        guard let tile = item as? MenuBarSymbolTile else { return item }
        let name = visibleNames[indexPath.item]
        tile.apply(symbol: name, image: displayImage(named: name))
        return tile
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard let path = indexPaths.first, visibleNames.indices.contains(path.item) else { return }
        let name = visibleNames[path.item]
        guard displayImage(named: name) != nil else { return }
        selectedName = name
        updateSelection()
    }

    private func finish(_ code: NSApplication.ModalResponse) {
        if let parent = panel.sheetParent { parent.endSheet(panel, returnCode: code) }
    }

    @objc private func accept() {
        guard selectedName != nil else { return }
        finish(.OK)
    }

    @objc private func dismiss() { finish(.cancel) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dismiss()
        return false
    }
}
