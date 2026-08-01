import AppKit
import SwiftUI

struct MenuPanelView: View {
    @ObservedObject var controller: KanataController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("Status: \(controller.status.rawValue)")

        Button("Start Kanata") {
            Task { await controller.startKanata() }
        }
        .disabled(controller.status == .running || controller.status == .starting)

        Button("Stop Kanata") {
            Task { await controller.stopKanata() }
        }
        .disabled(controller.status == .stopped || controller.status == .stopping)

        Button("Restart Kanata") {
            Task { await controller.restartKanata() }
        }

        Divider()

        Button("Open Control Panel") {
            openWindow(id: "control-panel")
            NSApp.activate(ignoringOtherApps: true)
        }

        Button("Quit KanataManager") {
            controller.prepareForQuit()
            NSApp.terminate(nil)
        }
    }
}
