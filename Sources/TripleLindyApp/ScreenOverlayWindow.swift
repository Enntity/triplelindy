// SPDX-License-Identifier: Apache-2.0
import AppKit
import SwiftUI
import TripleLindyCore

/// Transparent, click-through full-display overlay window (`sharingType = .none` so it is
/// invisible to ScreenCaptureKit) rendering live click ripples, on-screen annotations, and a
/// subtle active-control border glow.
@MainActor
final class ScreenOverlayController {
    private var window: NSWindow?
    private var hostingView: NSHostingView<ScreenOverlayView>?

    func attach(engine: TripleLindyEngine) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = .screenSaver
        win.sharingType = .none
        win.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]

        let root = ScreenOverlayView(engine: engine)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: frame.size)
        host.autoresizingMask = [.width, .height]
        win.contentView = host
        win.orderFrontRegardless()

        self.window = win
        self.hostingView = host
    }

    func syncFrame(to displayBounds: CGRect) {
        guard let win = window,
              let screen = NSScreen.screens.first(where: { screenMatches($0, cgBounds: displayBounds) }) ?? NSScreen.main else {
            return
        }
        if win.frame != screen.frame {
            win.setFrame(screen.frame, display: true)
        }
    }

    private func screenMatches(_ screen: NSScreen, cgBounds: CGRect) -> Bool {
        abs(screen.frame.width - cgBounds.width) < 4 && abs(screen.frame.height - cgBounds.height) < 4
    }
}

struct ScreenOverlayView: View {
    @ObservedObject var engine: TripleLindyEngine

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if engine.phase.isRunning {
                    if let focus = engine.activeFocusBounds,
                       engine.activeDisplayBounds.width > 0,
                       engine.activeDisplayBounds.height > 0 {
                        let fx = ((focus.origin.x - engine.activeDisplayBounds.origin.x) / engine.activeDisplayBounds.width) * geo.size.width
                        let fy = ((focus.origin.y - engine.activeDisplayBounds.origin.y) / engine.activeDisplayBounds.height) * geo.size.height
                        let fw = (focus.width / engine.activeDisplayBounds.width) * geo.size.width
                        let fh = (focus.height / engine.activeDisplayBounds.height) * geo.size.height

                        ZStack(alignment: .topLeading) {
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [
                                            Color.cyan.opacity(0.75),
                                            Color.mint.opacity(0.65),
                                            Color.blue.opacity(0.55),
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 2.5
                                )
                            if !engine.activeFocusAppName.isEmpty {
                                let badgeText = engine.activeFocusAppName == "Zoom"
                                    ? "Retina Zoom"
                                    : "Fovea · \(engine.activeFocusAppName)"
                                Text(badgeText)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule()
                                            .fill(Color.black.opacity(0.76))
                                            .overlay(Capsule().stroke(Color.cyan.opacity(0.65), lineWidth: 1))
                                    )
                                    .padding(8)
                            }
                        }
                        .frame(width: max(40, fw), height: max(40, fh))
                        .position(x: fx + fw * 0.5, y: fy + fh * 0.5)
                        .allowsHitTesting(false)
                    } else {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.cyan.opacity(0.65),
                                        Color.blue.opacity(0.45),
                                        Color.mint.opacity(0.65),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 3
                            )
                            .padding(2)
                            .allowsHitTesting(false)
                    }
                }

                // Persistent on-screen visual annotations (`annotate` tool).
                ForEach(engine.activeAnnotations) { ann in
                    let x = (ann.x / 1000.0) * geo.size.width
                    let y = (ann.y / 1000.0) * geo.size.height
                    let w = max(36.0, (ann.width / 1000.0) * geo.size.width)
                    let h = max(28.0, (ann.height / 1000.0) * geo.size.height)

                    AnnotationOverlayItem(annotation: ann, width: w, height: h)
                        .position(x: x, y: y)
                }

                // Transient click target ripples.
                ForEach(engine.activeRipples) { ripple in
                    let norm = CoordinateMapper.displayPointToNormalized(
                        point: ripple.displayPoint,
                        displayBounds: engine.activeDisplayBounds
                    )
                    let x = (Double(norm.x) / 1000.0) * geo.size.width
                    let y = (Double(norm.y) / 1000.0) * geo.size.height

                    ClickRippleView(label: ripple.label)
                        .position(x: x, y: y)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
    }
}

private struct AnnotationOverlayItem: View {
    let annotation: ScreenAnnotation
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                switch annotation.style {
                case .ring:
                    Circle()
                        .stroke(Color.cyan, lineWidth: 3)
                        .background(Circle().fill(Color.cyan.opacity(0.14)))
                        .frame(width: max(width, height), height: max(width, height))
                        .shadow(color: Color.cyan.opacity(0.6), radius: 8)

                case .box:
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.cyan, lineWidth: 2.5)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.cyan.opacity(0.12)))
                        .frame(width: width, height: height)
                        .shadow(color: Color.cyan.opacity(0.55), radius: 8)

                case .arrow:
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.right.circle.fill")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(Color.cyan)
                            .shadow(color: .black.opacity(0.6), radius: 4)
                    }
                }
            }

            if !annotation.label.isEmpty {
                Text(annotation.label)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(Color.black.opacity(0.82))
                            .overlay(Capsule().stroke(Color.cyan.opacity(0.75), lineWidth: 1))
                    )
                    .shadow(color: .black.opacity(0.45), radius: 6)
            }
        }
    }
}

private struct ClickRippleView: View {
    let label: String
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(Color.cyan.opacity(expanded ? 0.0 : 0.95), lineWidth: 3)
                    .frame(width: expanded ? 58 : 16, height: expanded ? 58 : 16)
                Circle()
                    .fill(Color.cyan.opacity(expanded ? 0.15 : 0.85))
                    .frame(width: 10, height: 10)
            }
            if !label.isEmpty {
                Text(label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
            }
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.6)) {
                expanded = true
            }
        }
    }
}
