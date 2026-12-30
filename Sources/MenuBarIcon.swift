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

struct TaskFeedback: Sendable {
    static let identifiers = ["glade.scan.finished", "glade.cleanup.finished"]
    let identifier: String
    let title: String
    let body: String
    let warning: Bool

    static func scan(_ report: HomeScan?) -> Self {
        guard let report else {
            return Self(identifier: identifiers[0], title: L("扫描失败"), body: L("打开 Glade 查看原因。"), warning: true)
        }
        let partial = report.partial
        let summary = report.totalBytes > 0 ? L("可选清理 %@", sizeText(report.totalBytes)) : L("未发现可选文件")
        return Self(identifier: identifiers[0], title: L("扫描完成"),
                    body: partial ? summary + " · " + L("部分项目未通过核对，请展开查看") : summary,
                    warning: partial)
    }

    static func cleanup(_ summary: String?, partial: String? = nil) -> Self {
        Self(identifier: identifiers[1], title: summary == nil ? L("清理未全部完成") : L("清理完成"),
             body: summary ?? partial ?? L("请打开 Glade 核对清理结果。"), warning: summary == nil)
    }
}

extension MenuBarIcon {
    @MainActor static func badged(_ image: NSImage, warning: Bool) -> NSImage {
        let result = NSImage(size: NSSize(width: 20, height: 20))
        result.lockFocus()
        let scale = 16 / max(image.size.width, image.size.height, 1)
        let width = image.size.width * scale, height = image.size.height * scale
        image.draw(in: NSRect(x: (16-width)/2, y: (16-height)/2, width: width, height: height))
        NSGraphicsContext.current?.compositingOperation = .clear
        NSBezierPath(ovalIn: NSRect(x: 8, y: 8, width: 13, height: 13)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        NSColor.black.setFill()
        NSBezierPath(ovalIn: NSRect(x: 9, y: 9, width: 11, height: 11)).fill()
        NSGraphicsContext.current?.compositingOperation = .clear
        let path = NSBezierPath()
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        if warning {
            path.move(to: NSPoint(x: 14.5, y: 17.5))
            path.line(to: NSPoint(x: 14.5, y: 14))
            NSBezierPath(ovalIn: NSRect(x: 13.7, y: 11, width: 1.6, height: 1.6)).fill()
        } else {
            path.move(to: NSPoint(x: 11.7, y: 14.5))
            path.line(to: NSPoint(x: 13.7, y: 12.5))
            path.line(to: NSPoint(x: 17.1, y: 16.5))
        }
        path.stroke()
        result.unlockFocus()
        result.isTemplate = true
        return result
    }
}
