import AppKit

enum MenuBarIcon: String, CaseIterable {
    case broom, drive, stack, sparkles, custom

    var title: String {
        switch self {
        case .broom: L("扫帚")
        case .drive: L("磁盘")
        case .stack: L("文件堆叠")
        case .sparkles: L("星光")
        case .custom: L("自定义")
        }
    }

    @MainActor
    func image(customSymbol: String? = nil) -> NSImage {
        let name: String?
        switch self {
        case .broom: name = nil
        case .drive: name = "internaldrive"
        case .stack: name = "square.stack.3d.up"
        case .sparkles: name = "sparkles"
        case .custom: name = customSymbol ?? "plus"
        }
        if let symbol = Self.symbolImage(named: name)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium)) {
            let size = symbol.size
            let longestSide = max(size.width, size.height)
            if longestSide > 18 {
                let scale = 18 / longestSide
                symbol.size = NSSize(width: size.width * scale, height: size.height * scale)
            }
            symbol.isTemplate = true
            return symbol
        }
        let broom = BroomIcon.makeImage()
        broom.size = NSSize(width: 17, height: 17)
        return broom
    }

    static func symbolImage(named name: String?) -> NSImage? {
        guard let name, let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        image.isTemplate = true
        return image
    }
}
