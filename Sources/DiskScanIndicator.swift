import AppKit
import QuartzCore
import SwiftUI

struct DiskScanIndicator: NSViewRepresentable {
    let reduceMotion: Bool

    func makeNSView(context: Context) -> ScanIndicatorView { ScanIndicatorView() }

    func updateNSView(_ view: ScanIndicatorView, context: Context) {
        view.reduceMotion = reduceMotion
        view.dark = context.environment.colorScheme == .dark
    }
}

final class ScanIndicatorView: NSView {
    private let highlight = CALayer()
    private let animationKey = "scan-position"
    private var lastBounds = CGRect.zero
    var dark = true {
        didSet {
            if oldValue != dark { updateColors() }
        }
    }
    var reduceMotion = false {
        didSet {
            if oldValue != reduceMotion {
                highlight.removeAnimation(forKey: animationKey)
                needsLayout = true
            }
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(highlight)
        updateColors()
    }

    private func updateColors() {
        let gray: CGFloat = dark ? 1 : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = CGColor(gray: gray, alpha: dark ? 0.09 : 0.14)
        highlight.backgroundColor = CGColor(gray: gray, alpha: dark ? 0.67 : 0.63)
        CATransaction.commit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            highlight.removeAnimation(forKey: animationKey)
        } else {
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0 && bounds.height > 0 else {
            highlight.removeAnimation(forKey: animationKey)
            return
        }
        let resized = lastBounds != bounds
        lastBounds = bounds

        let width = min(92, bounds.width * 0.28)
        let start = width / 2
        let travel = bounds.width - width
        let radius = bounds.height / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = radius
        highlight.cornerRadius = radius
        highlight.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        highlight.position = CGPoint(x: start + (reduceMotion ? travel * 0.22 : 0), y: bounds.midY)
        CATransaction.commit()

        guard !reduceMotion, window != nil else { return }
        guard resized || highlight.animation(forKey: animationKey) == nil else { return }

        // Core Animation interpolates on the compositor without a SwiftUI tick per frame.
        let scan = CABasicAnimation(keyPath: "position.x")
        scan.fromValue = start
        scan.toValue = start + travel
        scan.duration = 1.2
        scan.autoreverses = true
        scan.repeatCount = .infinity
        scan.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        highlight.add(scan, forKey: animationKey)
    }
}
