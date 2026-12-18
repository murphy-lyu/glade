import AppKit

@MainActor
enum BroomIcon {
    static func makeImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { _ in
            NSColor.white.setFill()
            NSColor.white.setStroke()
            let handle = NSBezierPath()
            handle.move(to: NSPoint(x: 13, y: 12))
            handle.line(to: NSPoint(x: 20.5, y: 21))
            handle.lineWidth = 3.6
            handle.lineCapStyle = .round
            handle.stroke()

            let head = NSBezierPath()
            head.move(to: NSPoint(x: 8.2, y: 12.4))
            head.curve(to: NSPoint(x: 16.8, y: 8.3),
                       controlPoint1: NSPoint(x: 11.0, y: 13.0), controlPoint2: NSPoint(x: 15.8, y: 10.7))
            head.curve(to: NSPoint(x: 13.4, y: 2.2),
                       controlPoint1: NSPoint(x: 16.4, y: 5.7), controlPoint2: NSPoint(x: 15.2, y: 4.0))
            head.line(to: NSPoint(x: 10.2, y: 3.0))
            head.line(to: NSPoint(x: 11.5, y: 5.8))
            head.line(to: NSPoint(x: 8.5, y: 3.5))
            head.curve(to: NSPoint(x: 2.3, y: 6.5),
                       controlPoint1: NSPoint(x: 6.1, y: 3.7), controlPoint2: NSPoint(x: 3.8, y: 4.8))
            head.curve(to: NSPoint(x: 8.2, y: 12.4),
                       controlPoint1: NSPoint(x: 5.5, y: 7.5), controlPoint2: NSPoint(x: 6.9, y: 9.3))
            head.close()
            head.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Glade"
        return image
    }
}
