import AppKit
import OpenEQKit
import SwiftUI

/// Shows the device-switch confirmation as a floating Liquid Glass panel at the top of the
/// screen the pointer is on, above full-screen apps, without activating OpenEQ.
@MainActor
final class SwitchPromptController {
    private var panel: NSPanel?
    private var shownID: UUID?

    func update(_ model: AppModel) {
        guard let p = model.pendingSwitch, !p.minimized else {
            panel?.orderOut(nil)
            shownID = nil
            return
        }
        let panel = self.panel ?? makePanel(model)
        self.panel = panel
        layout(panel)
        guard shownID != p.id || !panel.isVisible else { return }
        shownID = p.id
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func makePanel(_ model: AppModel) -> NSPanel {
        let hosting = NSHostingView(rootView: SwitchPromptView().environment(model))
        hosting.sizingOptions = [.intrinsicContentSize]
        let panel = PromptPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 260),
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        panel.contentView = hosting
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .alertPanel
        return panel
    }

    private func layout(_ panel: NSPanel) {
        guard let content = panel.contentView else { return }
        let size = content.fittingSize
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 6)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }
}

private final class PromptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

struct SwitchPromptView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let p = model.pendingSwitch {
                card(p)
            }
        }
        .padding(24)   // room for the glass shadow inside the transparent panel
    }

    private func card(_ p: PendingSwitch) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: icon(p))
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .glassEffect(.regular.tint(tint(p)), in: .circle)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title(p)).font(.headline)
                    Text(subtitle(p)).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            if model.outputHeld {
                Label("All audio is paused until you choose", systemImage: "pause.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(p.usesHardwareVolume ? "Start \(p.target.name) at" : "Start at (OpenEQ volume)")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { p.volume }, set: { model.setPendingVolume($0) }), in: 0...1)
                    Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    Text("\(Int((p.volume * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 42, alignment: .trailing)
                }
            }

            if p.kind == .newDevice {
                Toggle("Always switch to \(p.target.name) without asking",
                       isOn: Binding(get: { p.trust }, set: { model.setPendingTrust($0) }))
                    .toggleStyle(.checkbox)
                    .font(.callout)
            }

            HStack(spacing: 10) {
                Spacer()
                Button(secondaryTitle(p)) { model.declinePendingSwitch() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button(primaryTitle(p)) { model.confirmPendingSwitch() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 440)
        .glassEffect(.regular, in: .rect(cornerRadius: 30))
    }

    private func icon(_ p: PendingSwitch) -> String {
        switch p.kind {
        case .newDevice: return p.target.symbolName
        case .fallback: return "speaker.slash.fill"
        }
    }

    private func tint(_ p: PendingSwitch) -> Color {
        p.kind == .newDevice ? .accentColor : .orange
    }

    private func title(_ p: PendingSwitch) -> String {
        switch p.kind {
        case .newDevice: return "\(p.target.name) connected"
        case .fallback(let lost, _): return "\(lost) disconnected"
        }
    }

    private func subtitle(_ p: PendingSwitch) -> String {
        switch p.kind {
        case .newDevice:
            let via = p.target.transportName
            return "Switch the sound output to this \(via) device?"
        case .fallback:
            return "Sound would now come out of \(p.target.name). Play there, or stay silent?"
        }
    }

    private func primaryTitle(_ p: PendingSwitch) -> String {
        switch p.kind {
        case .newDevice: return "Switch"
        case .fallback: return "Play on \(p.target.name)"
        }
    }

    private func secondaryTitle(_ p: PendingSwitch) -> String {
        switch p.kind {
        case .newDevice:
            if let previous = p.previous { return "Keep \(previous.name)" }
            return "Stay Silent"
        case .fallback: return "Stay Silent"
        }
    }
}
