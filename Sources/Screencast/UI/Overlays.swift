import AppKit
import SwiftUI
import QuartzCore

/// Non-activating floating panel that's hidden from screen capture.
final class OverlayPanel: NSPanel {
    init(rect: NSRect, interactive: Bool) {
        super.init(contentRect: rect,
                   styleMask: interactive ? [.nonactivatingPanel, .borderless] : [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = interactive
        hidesOnDeactivate = false
        ignoresMouseEvents = !interactive
        isMovableByWindowBackground = interactive
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        sharingType = .none
    }

    override var canBecomeKey: Bool { false }
}

// MARK: - HUD

@MainActor
final class HUDController {
    private var panel: OverlayPanel?

    func show(session: SessionController, on screen: NSScreen) {
        let size = NSSize(width: 380, height: 56)
        let vf = screen.visibleFrame
        let rect = NSRect(x: vf.midX - size.width / 2, y: vf.maxY - size.height - 12, width: size.width, height: size.height)
        let panel = OverlayPanel(rect: rect, interactive: true)
        let host = NSHostingView(rootView: HUDView(session: session))
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
    }
}

struct HUDView: View {
    @ObservedObject var session: SessionController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 10, height: 10)
                    .opacity(session.blink ? 1 : 0.35)
                Text("REC")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.red)
                Text(formatDuration(session.elapsed))
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                if session.targetDuration > 0 {
                    Text("/ \(formatDuration(session.targetDuration))")
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(session.elapsed > session.targetDuration ? .red : .secondary)
                }
                Spacer()
                Button {
                    session.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .help("Stop (⌥⌘S)")
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Countdown

@MainActor
final class CountdownController {
    private var panel: OverlayPanel?
    private var label: NSTextField?

    func run(seconds: Int, on screen: NSScreen) async {
        guard seconds > 0 else { return }
        let size = NSSize(width: 180, height: 180)
        let f = screen.frame
        let panel = OverlayPanel(rect: NSRect(x: f.midX - 90, y: f.midY - 90, width: size.width, height: size.height),
                                 interactive: false)
        let view = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        view.material = .hudWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 40
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 96, weight: .bold)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 30, width: size.width, height: 120)
        view.addSubview(label)
        panel.contentView = view
        panel.orderFrontRegardless()
        self.panel = panel
        for n in stride(from: seconds, through: 1, by: -1) {
            label.stringValue = "\(n)"
            try? await Task.sleep(for: .seconds(1))
        }
        panel.orderOut(nil)
        self.panel = nil
    }
}
