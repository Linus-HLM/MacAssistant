import AppKit
import QuartzCore

@MainActor
final class ResultWaitingView: NSView {
    private let dots: Bool
    private var lines: [CALayer] = []
    private let lineHeight: CGFloat = 8
    private let lineSpacing: CGFloat = 14
    private let verticalInset: CGFloat = 5
    private var animationStart: CFTimeInterval?

    init(label: String = "Preparing result", dots: Bool = false) {
        self.dots = dots
        super.init(frame: .zero)
        isHidden = true
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel(label)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateAnimation),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError("Use init(label:minimumLines:)") }

    override func layout() {
        super.layout()
        let pitch = lineHeight + lineSpacing
        let count = dots ? 3 : max(0, Int((bounds.height - 2 * verticalInset + lineSpacing) / pitch))
        let widths: [CGFloat] = [0.96, 0.91, 0.94, 0.84, 0.93, 0.88]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while lines.count > count { lines.removeLast().removeFromSuperlayer() }
        while lines.count < count {
            let line = CALayer()
            line.cornerRadius = 3
            line.cornerCurve = .continuous
            layer?.addSublayer(line)
            lines.append(line)
        }
        updateColors()
        for (index, line) in lines.enumerated() {
            if dots {
                line.frame = CGRect(x: 5 + CGFloat(index) * 10, y: bounds.midY - 3, width: 6, height: 6)
                continue
            }
            let offset = verticalInset + CGFloat(index) * pitch
            let width = index == lines.count - 1 ? 0.57 : widths[index % widths.count]
            line.frame = CGRect(x: 0, y: bounds.height - offset - lineHeight,
                                width: bounds.width * width, height: lineHeight)
        }
        CATransaction.commit()
        updateAnimation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAnimation()
    }

    func setVisible(_ visible: Bool) {
        guard isHidden == visible else { return }
        isHidden = !visible
        updateAnimation()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = NSColor.labelColor.withAlphaComponent(dots ? 0.55 : 0.20).cgColor
            for line in lines { line.backgroundColor = color }
        }
    }

    @objc private func updateAnimation() {
        guard !isHidden, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            animationStart = nil
            for line in lines { line.removeAnimation(forKey: "reveal") }
            return
        }

        let start = animationStart ?? CACurrentMediaTime()
        animationStart = start
        let duration: CFTimeInterval = dots ? 1.35 : 3.8
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        for (index, line) in lines.enumerated() where line.animation(forKey: "reveal") == nil {
            let delay = dots ? 0.08 + 0.14 * Double(index) : 0.08 + 1.65 * (1 - exp(-Double(index) / 12))
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.24, 0.24, 1, 1, 0.24]
            let times = dots ? [0, delay, delay + 0.28, delay + 0.34, duration]
                             : [0, delay, delay + 0.58, 1.8 + delay, duration]
            fade.keyTimes = times.map {
                NSNumber(value: $0 / duration)
            }
            fade.timingFunctions = [ease, ease, ease, ease]
            fade.beginTime = line.convertTime(start, from: nil)
            fade.duration = duration
            fade.repeatCount = .infinity
            line.add(fade, forKey: "reveal")
        }
    }
}
