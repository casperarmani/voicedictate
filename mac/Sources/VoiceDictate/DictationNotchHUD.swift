import AppKit
import QuartzCore

/// Ethereal Dynamic-Island-style floating indicator tucked cleanly onto the LEFT ear of the
/// MacBook Pro notch (or top-center-left on external displays).
///
/// Built with pure AppKit + GPU QuartzCore layers (zero SwiftUI / AutoLayout constraints) so it
/// renders at 120fps with ~0% CPU and can never trigger SwiftUI graph/constraint crashes across
/// macOS full-screen Spaces.
@MainActor
final class DictationNotchHUD {
    private var panel: NSPanel?
    private var wingView: LeftWingLayerView?
    private var screenObserver: NSObjectProtocol?

    private var isVisible = false
    private var isSpeaking = false
    private var isRejected = false

    private static let panelWidth: CGFloat = 138
    private static let extraGlowHeight: CGFloat = 10

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reposition()
            }
        }
    }

    deinit {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func update(visible: Bool, speaking: Bool, rejected: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.applyUpdate(visible: visible, speaking: speaking, rejected: rejected)
        }
    }

    func hideImmediately() {
        isVisible = false
        wingView?.setVisible(false, animated: false)
        panel?.orderOut(nil)
    }

    private func applyUpdate(visible: Bool, speaking: Bool, rejected: Bool) {
        isSpeaking = speaking
        isRejected = rejected

        if visible {
            ensurePanel()
            reposition()
            wingView?.updateState(speaking: speaking, rejected: rejected)
            if !isVisible {
                isVisible = true
                panel?.orderFrontRegardless()
                wingView?.setVisible(true, animated: true)
            }
        } else if isVisible {
            isVisible = false
            wingView?.setVisible(false, animated: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, !self.isVisible else { return }
                self.panel?.orderOut(nil)
            }
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: 42)
        let p = NonActivatingHUDPanel(contentRect: frame)
        let view = LeftWingLayerView(frame: NSRect(origin: .zero, size: frame.size))
        p.contentView = view
        panel = p
        wingView = view
    }

    private func targetScreen() -> NSScreen? {
        if let notched = NSScreen.screens.first(where: {
            $0.safeAreaInsets.top > 0 && $0.auxiliaryTopLeftArea != nil && $0.auxiliaryTopRightArea != nil
        }) {
            return notched
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func reposition() {
        guard let panel, let wingView, let screen = targetScreen() else { return }
        let sFrame = screen.frame
        let hasNotch = screen.safeAreaInsets.top > 0
            && screen.auxiliaryTopLeftArea != nil
            && screen.auxiliaryTopRightArea != nil

        let notchH: CGFloat
        let xPos: CGFloat
        if hasNotch, let leftArea = screen.auxiliaryTopLeftArea {
            notchH = max(28, min(40, screen.safeAreaInsets.top))
            xPos = leftArea.maxX - Self.panelWidth + 6
        } else {
            notchH = 28
            xPos = sFrame.midX - Self.panelWidth - 18
        }

        let totalH = notchH + Self.extraGlowHeight
        let yPos = sFrame.maxY - totalH
        let targetFrame = NSRect(x: xPos, y: yPos, width: Self.panelWidth, height: totalH)
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: false)
        }
        wingView.frame = NSRect(origin: .zero, size: targetFrame.size)
        wingView.layoutWing(notchHeight: notchH)
    }
}

@MainActor
private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isMovable = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
    }
}

@MainActor
private final class LeftWingLayerView: NSView {
    private let container = CALayer()
    private let bgLayer = CAShapeLayer()
    private let auraLayer = CAGradientLayer()
    private let auraMask = CAShapeLayer()
    private let rimLayer = CAShapeLayer()
    private let orbHalo = CALayer()
    private let orbCore = CALayer()
    private let labelLayer = CATextLayer()
    private var barLayers: [CALayer] = []

    private var notchHeight: CGFloat = 32
    private var currentSpeaking = false
    private var currentRejected = false
    private var visibleState = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        setupLayers()
    }

    required init?(coder: NSCoder) { nil }

    private func setupLayers() {
        guard let root = layer else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0

        container.opacity = 0
        container.masksToBounds = false
        root.addSublayer(container)

        // Deep obsidian notch body (#0b090d) matching Neondock's physical notch
        bgLayer.fillColor = NSColor(srgbRed: 11/255, green: 9/255, blue: 13/255, alpha: 0.94).cgColor
        container.addSublayer(bgLayer)

        // Ethereal radial/horizontal glow sheen from left edge
        auraLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        auraLayer.endPoint = CGPoint(x: 0.85, y: 0.5)
        auraLayer.mask = auraMask
        container.addSublayer(auraLayer)

        // Whisper-thin luminous hairline rim
        rimLayer.fillColor = nil
        rimLayer.lineWidth = 0.85
        container.addSublayer(rimLayer)

        // Luminous breathing orb + halo
        orbHalo.cornerRadius = 7
        container.addSublayer(orbHalo)

        orbCore.cornerRadius = 3.25
        orbCore.shadowOffset = .zero
        orbCore.shadowOpacity = 0.95
        orbCore.shadowRadius = 4.5
        container.addSublayer(orbCore)

        // Crisp rounded tracking label
        labelLayer.contentsScale = scale
        labelLayer.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        labelLayer.fontSize = 10
        labelLayer.foregroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        labelLayer.alignmentMode = .left
        labelLayer.truncationMode = .none
        labelLayer.string = "DICTATE"
        container.addSublayer(labelLayer)

        // 3 silky ethereal bars
        for _ in 0..<3 {
            let bar = CALayer()
            bar.cornerRadius = 1.2
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            container.addSublayer(bar)
            barLayers.append(bar)
        }

        applyColors(speaking: false, rejected: false)
    }

    func layoutWing(notchHeight h: CGFloat) {
        self.notchHeight = h
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let w = bounds.width
        let wingRect = CGRect(x: 8, y: bounds.height - h, width: w - 8, height: h)
        container.frame = bounds

        let path = Self.leftWingPath(in: wingRect, radius: 12)
        bgLayer.path = path
        auraLayer.frame = wingRect
        auraMask.path = Self.leftWingPath(in: CGRect(origin: .zero, size: wingRect.size), radius: 12)
        rimLayer.path = path

        let cy = wingRect.midY
        orbHalo.frame = CGRect(x: wingRect.minX + 10, y: cy - 7, width: 14, height: 14)
        orbCore.frame = CGRect(x: wingRect.minX + 13.75, y: cy - 3.25, width: 6.5, height: 6.5)

        labelLayer.frame = CGRect(x: wingRect.minX + 28, y: cy - 6.5, width: 58, height: 13)

        let barsStartX = wingRect.minX + 91
        for (i, bar) in barLayers.enumerated() {
            bar.bounds = CGRect(x: 0, y: 0, width: 2.3, height: 11)
            bar.position = CGPoint(x: barsStartX + CGFloat(i) * 4.8, y: cy)
        }

        CATransaction.commit()
    }

    func updateState(speaking: Bool, rejected: Bool) {
        let changed = (speaking != currentSpeaking || rejected != currentRejected)
        currentSpeaking = speaking
        currentRejected = rejected
        if changed || visibleState {
            applyColors(speaking: speaking, rejected: rejected)
            updateAnimations(active: visibleState, speaking: speaking)
        }
    }

    func setVisible(_ show: Bool, animated: Bool) {
        visibleState = show
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? (show ? 0.28 : 0.20) : 0.0)
        CATransaction.setAnimationTimingFunction(
            CAMediaTimingFunction(name: show ? .easeOut : .easeIn)
        )
        container.opacity = show ? 1.0 : 0.0
        container.transform = show
            ? CATransform3DIdentity
            : CATransform3DMakeTranslation(30, 0, 0)
        CATransaction.commit()
        updateAnimations(active: show, speaking: currentSpeaking)
    }

    private func applyColors(speaking: Bool, rejected: Bool) {
        let accent: NSColor
        if rejected {
            accent = NSColor(srgbRed: 1.0, green: 0.72, blue: 0.28, alpha: 1.0)
        } else if speaking {
            accent = NSColor(srgbRed: 1.0, green: 0.36, blue: 0.52, alpha: 1.0)
        } else {
            accent = NSColor(srgbRed: 0.96, green: 0.44, blue: 0.56, alpha: 1.0)
        }

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        auraLayer.colors = [
            accent.withAlphaComponent(speaking ? 0.28 : 0.14).cgColor,
            NSColor.clear.cgColor,
        ]
        rimLayer.strokeColor = accent.withAlphaComponent(speaking ? 0.62 : 0.34).cgColor
        orbHalo.backgroundColor = accent.withAlphaComponent(speaking ? 0.36 : 0.22).cgColor
        orbCore.backgroundColor = accent.cgColor
        orbCore.shadowColor = accent.cgColor
        labelLayer.string = rejected ? "LOCKED" : "DICTATE"
        for bar in barLayers {
            bar.backgroundColor = accent.withAlphaComponent(speaking ? 0.95 : 0.65).cgColor
        }
        CATransaction.commit()
    }

    private func updateAnimations(active: Bool, speaking: Bool) {
        if !active {
            orbHalo.removeAllAnimations()
            for bar in barLayers { bar.removeAllAnimations() }
            return
        }

        // Ethereal breathing halo
        let pulse = CABasicAnimation(keyPath: "transform.scale")
        pulse.fromValue = 0.85
        pulse.toValue = speaking ? 1.35 : 1.15
        pulse.duration = speaking ? 0.55 : 1.5
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        orbHalo.add(pulse, forKey: "breathe")

        // 3 staggered ethereal waveform bars
        let durations: [CFTimeInterval] = speaking ? [0.32, 0.26, 0.38] : [1.1, 0.9, 1.3]
        let minScales: [CGFloat] = speaking ? [0.35, 0.45, 0.30] : [0.25, 0.35, 0.22]
        let maxScales: [CGFloat] = speaking ? [1.05, 1.15, 0.95] : [0.48, 0.60, 0.44]

        for (i, bar) in barLayers.enumerated() {
            let anim = CABasicAnimation(keyPath: "transform.scale.y")
            anim.fromValue = minScales[i]
            anim.toValue = maxScales[i]
            anim.duration = durations[i]
            anim.beginTime = CACurrentMediaTime() + Double(i) * 0.09
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bar.add(anim, forKey: "wave")
        }
    }

    /// AppKit non-flipped coordinates (y=0 bottom, y=maxY top): flat top & right edge, rounded bottom-left.
    private static func leftWingPath(in r: CGRect, radius: CGFloat) -> CGPath {
        let cr = min(radius, r.height * 0.5, r.width * 0.5)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + cr, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.minY + cr), control: CGPoint(x: r.minX, y: r.minY))
        p.closeSubpath()
        return p
    }
}
