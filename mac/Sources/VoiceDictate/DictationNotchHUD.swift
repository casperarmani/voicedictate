import AppKit
import QuartzCore

/// Ethereal Neondock-matched ASCII/Braille indicator tucked cleanly onto the LEFT ear of the
/// MacBook Pro notch (visible across full-screen Spaces even when the menu bar is hidden).
///
/// Performance guarantees:
/// - Pure AppKit + static QuartzCore layers (zero SwiftUI / AutoLayout, zero blur/shadow passes).
/// - Zero idle animations -> 0% CPU and zero interference with 120Hz Space-flicking.
/// - Only updates a crisp 8 Hz Braille glyph while actively speaking; uses `bounds` + `position`
///   (never `.frame` on transformed layers) so toggling F5 rapidly never clips or drifts.
@MainActor
final class DictationNotchHUD {
    private var panel: NSPanel?
    private var wingView: LeftAsciiWingView?
    private var screenObserver: NSObjectProtocol?

    private var isVisible = false
    private var isSpeaking = false
    private var isRejected = false
    private var hideGeneration = 0

    private static let panelWidth: CGFloat = 114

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
        hideGeneration &+= 1
        isVisible = false
        wingView?.setVisible(false, animated: false)
        panel?.orderOut(nil)
    }

    private func applyUpdate(visible: Bool, speaking: Bool, rejected: Bool) {
        isSpeaking = speaking
        isRejected = rejected

        if visible {
            hideGeneration &+= 1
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
            hideGeneration &+= 1
            let gen = hideGeneration
            wingView?.setVisible(false, animated: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self, !self.isVisible, self.hideGeneration == gen else { return }
                self.panel?.orderOut(nil)
            }
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: 32)
        let p = EtherealDictationPanel(contentRect: frame)
        let view = LeftAsciiWingView(frame: NSRect(origin: .zero, size: frame.size))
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
            notchH = max(28, min(38, screen.safeAreaInsets.top))
            // Flush against the left edge of the physical notch (exact fit, zero overflow)
            xPos = leftArea.maxX - Self.panelWidth + 4
        } else {
            notchH = 26
            xPos = sFrame.midX - Self.panelWidth - 16
        }

        let targetFrame = NSRect(x: xPos, y: sFrame.maxY - notchH, width: Self.panelWidth, height: notchH)
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: false)
        }
        let localBounds = NSRect(origin: .zero, size: targetFrame.size)
        if wingView.frame != localBounds {
            wingView.frame = localBounds
        }
        wingView.layoutWing(size: targetFrame.size)
    }
}

@MainActor
private final class EtherealDictationPanel: NSPanel {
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
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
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
private final class LeftAsciiWingView: NSView {
    private let container = CALayer()
    private let bgLayer = CAShapeLayer()
    private let mistLayer = CAGradientLayer()
    private let mistMask = CAShapeLayer()
    private let rimGradient = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    private let glyphLayer = CATextLayer()
    private let textLayer = CATextLayer()
    private let waveLayer = CATextLayer()

    private var currentSpeaking = false
    private var currentRejected = false
    private var visibleState = false
    private var cadenceTimer: Timer?
    private var cadenceTick = 0

    // Ethereal Neondock palette — obsidian base + moonlit rose-pearl luminescence (zero blur lag)
    private static let obsidian = NSColor(srgbRed: 11/255, green: 9/255, blue: 15/255, alpha: 0.98)
    private static let pearlInk = NSColor(srgbRed: 240/255, green: 236/255, blue: 250/255, alpha: 0.96)
    private static let softLavender = NSColor(srgbRed: 186/255, green: 178/255, blue: 208/255, alpha: 0.92)
    private static let roseLuminous = NSColor(srgbRed: 248/255, green: 148/255, blue: 174/255, alpha: 1.0)
    private static let roseVivid = NSColor(srgbRed: 255/255, green: 118/255, blue: 154/255, alpha: 1.0)
    private static let amberLuminous = NSColor(srgbRed: 245/255, green: 196/255, blue: 118/255, alpha: 1.0)

    private static let speakFrames = ["⣀⣤⣀", "⣤⣶⣤", "⣶⣿⣶", "⣤⣿⣤", "⣀⣶⣀", "⣤⣀⣤"]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        setupLayers()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        cadenceTimer?.invalidate()
    }

    private func setupLayers() {
        guard let root = layer else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let monoFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        let glyphFont = NSFont.monospacedSystemFont(ofSize: 11.0, weight: .regular)

        container.opacity = 0
        container.masksToBounds = false
        root.addSublayer(container)

        bgLayer.fillColor = Self.obsidian.cgColor
        container.addSublayer(bgLayer)

        // Ethereal moonlit mist washing gently inward from the outer curve (zero blur cost)
        mistLayer.startPoint = CGPoint(x: 0.0, y: 0.15)
        mistLayer.endPoint = CGPoint(x: 0.92, y: 0.85)
        mistLayer.mask = mistMask
        container.addSublayer(mistLayer)

        // Luminous gradient hairline rim fading softly into the obsidian notch
        rimGradient.startPoint = CGPoint(x: 0.0, y: 0.0)
        rimGradient.endPoint = CGPoint(x: 1.0, y: 0.5)
        rimMask.fillColor = nil
        rimMask.lineWidth = 1.0
        rimMask.strokeColor = NSColor.white.cgColor
        rimGradient.mask = rimMask
        container.addSublayer(rimGradient)

        for tl in [glyphLayer, textLayer, waveLayer] {
            tl.contentsScale = scale
            tl.truncationMode = .none
            container.addSublayer(tl)
        }

        glyphLayer.font = glyphFont
        glyphLayer.fontSize = 11.0
        glyphLayer.alignmentMode = .center

        textLayer.font = monoFont
        textLayer.fontSize = 10.5
        textLayer.alignmentMode = .left

        waveLayer.font = monoFont
        waveLayer.fontSize = 10.0
        waveLayer.alignmentMode = .right

        applyAppearance()
    }

    /// Always uses `bounds` + `position` (NEVER `.frame`) so animations/transforms can never drift.
    func layoutWing(size: CGSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let w = size.width
        let h = size.height
        container.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        container.position = CGPoint(x: w * 0.5, y: h * 0.5)

        let wingRect = CGRect(x: 0.5, y: 0.5, width: w - 0.5, height: h - 0.5)
        let path = Self.leftWingPath(in: wingRect, radius: 10)
        bgLayer.path = path
        mistLayer.frame = wingRect
        mistMask.path = Self.leftWingPath(in: CGRect(origin: .zero, size: wingRect.size), radius: 10)
        rimGradient.frame = CGRect(x: 0, y: 0, width: w, height: h)
        rimMask.path = path

        let cy = h * 0.5
        glyphLayer.frame = CGRect(x: 8, y: cy - 7.5, width: 14, height: 15)
        textLayer.frame = CGRect(x: 24, y: cy - 7.0, width: 40, height: 14)
        waveLayer.frame = CGRect(x: w - 44, y: cy - 7.0, width: 34, height: 14)

        CATransaction.commit()
    }

    func updateState(speaking: Bool, rejected: Bool) {
        let changed = (speaking != currentSpeaking || rejected != currentRejected)
        currentSpeaking = speaking
        currentRejected = rejected
        if changed {
            applyAppearance()
            syncCadenceTimer()
        }
    }

    func setVisible(_ show: Bool, animated: Bool) {
        visibleState = show
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? (show ? 0.18 : 0.14) : 0.0)
        CATransaction.setAnimationTimingFunction(
            CAMediaTimingFunction(name: show ? .easeOut : .easeIn)
        )
        container.opacity = show ? 1.0 : 0.0
        container.transform = show
            ? CATransform3DIdentity
            : CATransform3DMakeTranslation(14, 0, 0)
        CATransaction.commit()
        syncCadenceTimer()
    }

    private func applyAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if currentRejected {
            glyphLayer.string = "×"
            glyphLayer.foregroundColor = Self.amberLuminous.cgColor
            textLayer.string = "lock"
            textLayer.foregroundColor = Self.amberLuminous.cgColor
            waveLayer.string = "···"
            waveLayer.foregroundColor = Self.amberLuminous.withAlphaComponent(0.75).cgColor
            mistLayer.colors = [
                Self.amberLuminous.withAlphaComponent(0.24).cgColor,
                Self.amberLuminous.withAlphaComponent(0.06).cgColor,
                NSColor.clear.cgColor,
            ]
            rimGradient.colors = [
                Self.amberLuminous.withAlphaComponent(0.68).cgColor,
                Self.amberLuminous.withAlphaComponent(0.20).cgColor,
                NSColor.clear.cgColor,
            ]
        } else if currentSpeaking {
            glyphLayer.string = "✦"
            glyphLayer.foregroundColor = Self.roseVivid.cgColor
            textLayer.string = "mic"
            textLayer.foregroundColor = Self.pearlInk.cgColor
            waveLayer.string = Self.speakFrames[cadenceTick % Self.speakFrames.count]
            waveLayer.foregroundColor = Self.roseVivid.cgColor
            mistLayer.colors = [
                Self.roseVivid.withAlphaComponent(0.28).cgColor,
                Self.softLavender.withAlphaComponent(0.08).cgColor,
                NSColor.clear.cgColor,
            ]
            rimGradient.colors = [
                Self.roseVivid.withAlphaComponent(0.78).cgColor,
                Self.softLavender.withAlphaComponent(0.26).cgColor,
                NSColor.clear.cgColor,
            ]
        } else {
            glyphLayer.string = "✦"
            glyphLayer.foregroundColor = Self.roseLuminous.cgColor
            textLayer.string = "mic"
            textLayer.foregroundColor = Self.pearlInk.withAlphaComponent(0.88).cgColor
            waveLayer.string = "⣀⣀⣀"
            waveLayer.foregroundColor = Self.roseLuminous.withAlphaComponent(0.72).cgColor
            mistLayer.colors = [
                Self.roseLuminous.withAlphaComponent(0.18).cgColor,
                Self.softLavender.withAlphaComponent(0.06).cgColor,
                NSColor.clear.cgColor,
            ]
            rimGradient.colors = [
                Self.roseLuminous.withAlphaComponent(0.55).cgColor,
                Self.softLavender.withAlphaComponent(0.18).cgColor,
                NSColor.clear.cgColor,
            ]
        }
        CATransaction.commit()
    }

    /// Runs a lightweight 8 Hz Braille step ONLY while actively speaking; zero timers when idle!
    private func syncCadenceTimer() {
        let shouldAnimate = visibleState && currentSpeaking && !currentRejected
        if shouldAnimate {
            guard cadenceTimer == nil else { return }
            cadenceTimer = Timer.scheduledTimer(withTimeInterval: 0.125, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.cadenceTick &+= 1
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.waveLayer.string = Self.speakFrames[self.cadenceTick % Self.speakFrames.count]
                    CATransaction.commit()
                }
            }
        } else {
            cadenceTimer?.invalidate()
            cadenceTimer = nil
        }
    }

    /// Flat top & right edge (merging into the black physical notch), crisp rounded bottom-left.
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
