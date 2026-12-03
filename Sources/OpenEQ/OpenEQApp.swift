import AppKit
import OpenEQKit
import SwiftUI

@main
struct OpenEQApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("OpenEQ", id: "main") {
            MainView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 660)
        }
        .defaultSize(width: 1160, height: 800)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Equalizer") {
                Button(model.powerOn ? "Turn OpenEQ Off" : "Turn OpenEQ On") { model.powerOn.toggle() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Button(model.bypass ? "Disable Bypass" : "Bypass (A/B Compare)") { model.bypass.toggle() }
                    .keyboardShortcut("b", modifiers: [.command])
                Divider()
                Button("Reset Equalizer") { model.resetCurrentEQ() }
            }
        }

        MenuBarExtra {
            MenuBarView()
                .environment(model)
        } label: {
            Image(systemName: model.pendingSwitch != nil ? "speaker.slash" : "slider.vertical.3")
                .symbolRenderingMode(.hierarchical)
                .opacity(model.powerOn && !model.bypass ? 1 : 0.55)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let model = AppModel.shared
            model.applyActivationPolicy()
            model.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.shutdown() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { NSApp.windows.first { $0.identifier?.rawValue == "main" }?.makeKeyAndOrderFront(nil) }
        return true
    }
}
