import AppKit
import SwiftUI

/// Ethereal Dynamic-Island-style floating indicator tucked cleanly onto the LEFT ear of the
/// MacBook Pro notch (or top-center-left on external displays).
///
/// Visible across ALL Spaces and full-screen apps (even when the menu bar is hidden and only
/// Apple's orange mic dot is showing), completely click-through, and vanishes smoothly into the
/// notch whenever Voice Dictate is paused.
@MainActor
final class DictationNotchHUD {
    @MainActor
    final class Model: ObservableObject {
        @Published var visible = false
        @Published var speaking = false
        @Published var voiceLockRejected = false
        @Published var notchHeight: CGFloat = 32
    }

    private let model = Model()
    private var panel: NSPanel?
    private var screenObserver: NSObjectProtocol?

    private static let panelWidth: CGFloat = 134
    private static let extraVerticalGlow: CGFloat = 8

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
        model.speaking = speaking
        model.voiceLockRejected = rejected

        if visible {
            ensurePanel()
            reposition()
            if !model.visible {
                panel?.orderFrontRegardless()
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    model.visible = true
                }
            }
        } else if model.visible {
            withAnimation(.easeIn(duration: 0.22)) {
                model.visible = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [weak self] in
                guard let self, !self.model.visible else { return }
                self.panel?.orderOut(nil)
            }
        }
    }

    func hideImmediately() {
        model.visible = false
        panel?.orderOut(nil)
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 42),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false

        let host = NSHostingView(rootView: DictationWingView(model: model))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = host
        panel = p
    }

    private func targetScreen() -> NSScreen? {
        // Prefer the built-in notched display when available, else main screen.
        if let notched = NSScreen.screens.first(where: {
            $0.safeAreaInsets.top > 0 && $0.auxiliaryTopLeftArea != nil && $0.auxiliaryTopRightArea != nil
        }) {
            return notched
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func reposition() {
        guard let panel, let screen = targetScreen() else { return }
        let frame = screen.frame
        let hasNotch = screen.safeAreaInsets.top > 0
            && screen.auxiliaryTopLeftArea != nil
            && screen.auxiliaryTopRightArea != nil

        let notchH: CGFloat
        let xPos: CGFloat
        if hasNotch, let leftArea = screen.auxiliaryTopLeftArea {
            notchH = max(28, min(40, screen.safeAreaInsets.top))
            // Flush against the left edge of the physical notch (slight 6pt overlap into notch edge
            // so the wing merges seamlessly out of the black hardware notch!)
            xPos = leftArea.maxX - Self.panelWidth + 6
        } else {
            notchH = 28
            // Non-notch external monitor: gracefully left of top-center
            xPos = frame.midX - Self.panelWidth - 18
        }

        model.notchHeight = notchH
        let totalH = notchH + Self.extraVerticalGlow
        let yPos = frame.maxY - totalH
        panel.setFrame(NSRect(x: xPos, y: yPos, width: Self.panelWidth, height: totalH), display: true)
    }
}

private struct DictationWingView: View {
    @ObservedObject var model: DictationNotchHUD.Model

    private var accentColor: Color {
        if model.voiceLockRejected {
            return Color(red: 1.0, green: 0.72, blue: 0.28) // warm amber lock shimmer
        }
        return model.speaking
            ? Color(red: 1.0, green: 0.36, blue: 0.52)       // radiant ethereal rose-coral
            : Color(red: 0.96, green: 0.44, blue: 0.56)      // soft rose luminescence
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !model.visible)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let breathe = 0.55 + 0.45 * sin(t * (model.speaking ? 5.2 : 2.1))

            HStack(spacing: 7) {
                // Luminous orb + subtle halo
                ZStack {
                    Circle()
                        .fill(accentColor.opacity(0.28 + 0.22 * breathe))
                        .frame(width: 14, height: 14)
                        .blur(radius: 3)
                    Circle()
                        .fill(accentColor)
                        .frame(width: 6.5, height: 6.5)
                        .shadow(color: accentColor.opacity(0.9), radius: 4)
                }

                // Micro-label
                Text(model.voiceLockRejected ? "LOCKED" : "DICTATE")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(Color.white.opacity(0.92))

                // Ethereal 3-bar live voice shimmer
                HStack(spacing: 2.2) {
                    ForEach(0..<3, id: \.self) { idx in
                        let phase = t * (model.speaking ? 9.5 : 2.6) + Double(idx) * 1.15
                        let amp = model.speaking
                            ? (0.35 + 0.65 * abs(sin(phase)))
                            : (0.25 + 0.18 * abs(sin(phase)))
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [accentColor, Color.white.opacity(0.85)],
                                    startPoint: .bottom,
                                    endPoint: .top
                                )
                            )
                            .frame(width: 2.2, height: max(3.5, 11.5 * amp))
                    }
                }
                .frame(height: 12)
            }
            .padding(.leading, 11)
            .padding(.trailing, 14)
            .frame(height: model.notchHeight)
            .background(
                ZStack {
                    // Deep obsidian notch surface (#0b090d) matching Neondock's notch
                    LeftWingShape(cornerRadius: 12)
                        .fill(Color(red: 11/255, green: 9/255, blue: 13/255).opacity(0.94))
                    // Ethereal soft radial aura along the left rim
                    LeftWingShape(cornerRadius: 12)
                        .fill(
                            RadialGradient(
                                colors: [
                                    accentColor.opacity(model.speaking ? 0.24 : 0.12),
                                    Color.clear,
                                ],
                                center: .leading,
                                startRadius: 2,
                                endRadius: 84
                            )
                        )
                    // Whisper-thin luminous hairline rim
                    LeftWingShape(cornerRadius: 12)
                        .stroke(
                            LinearGradient(
                                colors: [
                                    accentColor.opacity(model.speaking ? 0.65 : 0.36),
                                    Color.white.opacity(0.12),
                                    Color.clear,
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            lineWidth: 0.8
                        )
                }
            )
            .shadow(color: accentColor.opacity(model.speaking ? 0.25 : 0.10), radius: 8, x: -2, y: 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .offset(x: model.visible ? 0 : 38)
            .opacity(model.visible ? 1 : 0)
        }
        .ignoresSafeArea()
    }
}

/// Seamless left ear growing out of the physical notch (flat top & right edge, rounded bottom-left).
private struct LeftWingShape: Shape {
    var cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = min(cornerRadius, rect.height * 0.5, rect.width * 0.5)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - r),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        p.closeSubpath()
        return p
    }
}
