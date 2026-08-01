import AppKit
import SwiftUI

@main
struct KanataManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = KanataController()

    var body: some Scene {
        MenuBarExtra {
            MenuPanelView(controller: controller)
        } label: {
            Image(controller.menuBarAssetName)
                .renderingMode(.template)
                .accessibilityLabel("Kanata")
        }
        .menuBarExtraStyle(.menu)

        Window("Kanata Manager", id: "control-panel") {
            ContentView(controller: controller)
        }
        .defaultSize(width: 620, height: 640)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
