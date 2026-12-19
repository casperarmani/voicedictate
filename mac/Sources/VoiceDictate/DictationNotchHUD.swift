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
    private var isIPhone = false
    private var isFallbackNotice = false
    private var hideGeneration = 0

    private static let visibleWidth: CGFloat = 116
    private static let notchOverlap: CGFloat = 16
    private static let panelWidth: CGFloat = visibleWidth + notchOverlap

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

    func update(visible: Bool, speaking: Bool, rejected: Bool, isIPhone: Bool = false, fallbackNotice: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            self?.applyUpdate(
                visible: visible,
                speaking: speaking,
                rejected: rejected,
                isIPhone: isIPhone,
                fallbackNotice: fallbackNotice
            )
        }
    }

    func hideImmediately() {
        hideGeneration &+= 1
        isVisible = false
        wingView?.setVisible(false, animated: false)
        panel?.orderOut(nil)
    }

    private func applyUpdate(visible: Bool, speaking: Bool, rejected: Bool, isIPhone: Bool, fallbackNotice: Bool) {
        isSpeaking = speaking
        isRejected = rejected
        self.isIPhone = isIPhone
        self.isFallbackNotice = fallbackNotice

        if visible {
            hideGeneration &+= 1
            ensurePanel()
            reposition()
            wingView?.updateState(
                speaking: speaking,
                rejected: rejected,
                isIPhone: isIPhone,
                fallbackNotice: fallbackNotice
            )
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
        let overlap: CGFloat
        if hasNotch, let leftArea = screen.auxiliaryTopLeftArea {
            notchH = max(28, min(38, screen.safeAreaInsets.top))
            overlap = Self.notchOverlap
            // Tuck 16pt behind the physical notch so its ~10pt curved bottom corner is 100% flush with zero gap
            xPos = leftArea.maxX - Self.panelWidth + overlap
        } else {
            notchH = 26
            overlap = 0
            xPos = sFrame.midX - Self.visibleWidth - 16
        }

        let targetWidth = Self.visibleWidth + overlap
        let targetFrame = NSRect(x: xPos, y: sFrame.maxY - notchH, width: targetWidth, height: notchH)
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: false)
        }
        let localBounds = NSRect(origin: .zero, size: targetFrame.size)
        if wingView.frame != localBounds {
            wingView.frame = localBounds
        }
        wingView.layoutWing(size: targetFrame.size, notchOverlap: overlap)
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
    private let rimLayer = CAShapeLayer()
    private let glyphLayer = CATextLayer()
    private let textLayer = CATextLayer()
    private let waveLayer = CATextLayer()

    private var currentSpeaking = false
    private var currentRejected = false
    private var currentIPhone = false
    private var currentFallbackNotice = false
    private var visibleState = false
    private var cachedVisibleWidth: CGFloat = 116
    private var cachedHeight: CGFloat = 32
    private var cadenceTimer: Timer?
    private var cadenceTick = 0

    // Neondock Ethereal palette (#0b090d obsidian, #b6b1c4 alabaster, #e06c75 rose-ink, #7e7a8c muted)
    private static let obsidian = NSColor(srgbRed: 11/255, green: 9/255, blue: 13/255, alpha: 1.0)
    private static let hairline = NSColor(srgbRed: 46/255, green: 42/255, blue: 58/255, alpha: 0.90)
    private static let textInk = NSColor(srgbRed: 214/255, green: 210/255, blue: 226/255, alpha: 0.94)
    private static let mutedInk = NSColor(srgbRed: 126/255, green: 122/255, blue: 140/255, alpha: 0.90)
    private static let roseInk = NSColor(srgbRed: 224/255, green: 108/255, blue: 117/255, alpha: 1.0)
    private static let skyInk = NSColor(srgbRed: 130/255, green: 196/255, blue: 235/255, alpha: 1.0)
    private static let amberInk = NSColor(srgbRed: 217/255, green: 164/255, blue: 91/255, alpha: 1.0)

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

        rimLayer.fillColor = nil
        rimLayer.lineWidth = 0.75
        rimLayer.strokeColor = Self.hairline.cgColor
        container.addSublayer(rimLayer)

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
    func layoutWing(size: CGSize, notchOverlap: CGFloat = 16) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let w = size.width
        let h = size.height
        let visibleW = max(60, w - notchOverlap)
        cachedVisibleWidth = visibleW
        cachedHeight = h
        container.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        container.position = CGPoint(x: w * 0.5, y: h * 0.5)

        let fullRect = CGRect(x: 0, y: 0, width: w, height: h)
        bgLayer.path = Self.leftWingFillPath(in: fullRect, radius: 10)
        rimLayer.path = Self.leftWingRimPath(in: fullRect, radius: 10, inset: 0.375)

        layoutTextLayers()

        CATransaction.commit()
    }

    private func layoutTextLayers() {
        let cy = cachedHeight * 0.5
        let showingFallbackBanner = currentFallbackNotice && !currentRejected && !currentSpeaking && !currentIPhone
        glyphLayer.frame = CGRect(x: 9, y: cy - 7.5, width: 14, height: 15)
        if showingFallbackBanner {
            textLayer.frame = CGRect(x: 24, y: cy - 7.0, width: max(48, cachedVisibleWidth - 30), height: 14)
        } else {
            textLayer.frame = CGRect(x: 24, y: cy - 7.0, width: 46, height: 14)
        }
        waveLayer.frame = CGRect(x: cachedVisibleWidth - 38, y: cy - 7.0, width: 32, height: 14)
    }

    func updateState(speaking: Bool, rejected: Bool, isIPhone: Bool, fallbackNotice: Bool) {
        let changed = (
            speaking != currentSpeaking
            || rejected != currentRejected
            || isIPhone != currentIPhone
            || fallbackNotice != currentFallbackNotice
        )
        currentSpeaking = speaking
        currentRejected = rejected
        currentIPhone = isIPhone
        currentFallbackNotice = fallbackNotice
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
        layoutTextLayers()
        if currentRejected {
            glyphLayer.string = "×"
            glyphLayer.foregroundColor = Self.amberInk.cgColor
            textLayer.string = "lock"
            textLayer.foregroundColor = Self.amberInk.cgColor
            waveLayer.string = "···"
            waveLayer.foregroundColor = Self.mutedInk.cgColor
            rimLayer.strokeColor = Self.amberInk.withAlphaComponent(0.35).cgColor
        } else if currentFallbackNotice && !currentSpeaking && !currentIPhone {
            glyphLayer.string = "↩"
            glyphLayer.foregroundColor = Self.amberInk.cgColor
            textLayer.string = "no iPhone"
            textLayer.foregroundColor = Self.amberInk.cgColor
            waveLayer.string = ""
            waveLayer.foregroundColor = Self.mutedInk.cgColor
            rimLayer.strokeColor = Self.amberInk.withAlphaComponent(0.35).cgColor
        } else if currentSpeaking {
            let accent = currentIPhone ? Self.skyInk : Self.roseInk
            glyphLayer.string = "✦"
            glyphLayer.foregroundColor = accent.cgColor
            textLayer.string = currentIPhone ? "iPhone" : "mic"
            textLayer.foregroundColor = Self.textInk.cgColor
            waveLayer.string = Self.speakFrames[cadenceTick % Self.speakFrames.count]
            waveLayer.foregroundColor = accent.cgColor
            rimLayer.strokeColor = accent.withAlphaComponent(0.38).cgColor
        } else if currentIPhone {
            glyphLayer.string = "·"
            glyphLayer.foregroundColor = Self.skyInk.cgColor
            textLayer.string = "iPhone"
            textLayer.foregroundColor = Self.skyInk.withAlphaComponent(0.86).cgColor
            waveLayer.string = "⣀⣀⣀"
            waveLayer.foregroundColor = Self.mutedInk.withAlphaComponent(0.65).cgColor
            rimLayer.strokeColor = Self.skyInk.withAlphaComponent(0.28).cgColor
        } else {
            glyphLayer.string = "·"
            glyphLayer.foregroundColor = Self.roseInk.cgColor
            textLayer.string = "mic"
            textLayer.foregroundColor = Self.mutedInk.cgColor
            waveLayer.string = "⣀⣀⣀"
            waveLayer.foregroundColor = Self.mutedInk.withAlphaComponent(0.65).cgColor
            rimLayer.strokeColor = Self.hairline.cgColor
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

    /// Flat top & right edge (tucked deep under the black physical notch), crisp rounded bottom-left.
    private static func leftWingFillPath(in r: CGRect, radius: CGFloat) -> CGPath {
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

    /// Open hairline stroke along ONLY the outer-left and bottom edges (zero seam line against the notch).
    private static func leftWingRimPath(in r: CGRect, radius: CGFloat, inset: CGFloat) -> CGPath {
        let cr = min(radius, r.height * 0.5, r.width * 0.5)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX + inset, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + inset, y: r.minY + cr))
        p.addQuadCurve(
            to: CGPoint(x: r.minX + cr, y: r.minY + inset),
            control: CGPoint(x: r.minX + inset, y: r.minY + inset)
        )
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + inset))
        return p
    }
}
