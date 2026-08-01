import SwiftUI

struct ContentView: View {
    @ObservedObject var controller: KanataController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: controller.status.sfSymbolName)
                    .foregroundStyle(statusColor)
                Text("Kanata Status: \(controller.status.rawValue)")
                    .font(.headline)
                Spacer()
            }

            if !controller.lastMessage.isEmpty {
                Text(controller.lastMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            if !controller.recentOutput.isEmpty {
                GroupBox("Runtime Output") {
                    ScrollView {
                        Text(controller.recentOutput)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 80, maxHeight: 140)
                }
            }

            GroupBox("Kanata Command") {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledField(title: "Binary Path", text: $controller.kanataBinaryPath)
                    LabeledField(title: "Config Path", text: $controller.kanataConfigPath)
                    LabeledField(title: "Extra Args", text: $controller.kanataExtraArguments)
                }
                .padding(.vertical, 4)
            }

            GroupBox("Sudo Keychain") {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledField(title: "Keychain Service", text: $controller.keychainService)
                    LabeledField(title: "Keychain Account", text: $controller.keychainAccount)
                }
                .padding(.vertical, 4)
            }

            GroupBox("Behavior") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Auto-start Kanata when app launches", isOn: $controller.autoStartKanataOnAppLaunch)
                    Toggle("Auto-restart Kanata if it exits", isOn: $controller.autoRestartKanata)
                    Toggle("Launch KanataManager at login", isOn: Binding(
                        get: { controller.launchAtLoginEnabled },
                        set: { controller.setLaunchAtLogin($0) }
                    ))
                }
                .padding(.vertical, 4)
            }

            HStack {
                Button("Save") {
                    controller.saveSettings()
                }

                Button("Start") {
                    Task { await controller.startKanata() }
                }
                .disabled(controller.status == .starting || controller.status == .running)

                Button("Stop") {
                    Task { await controller.stopKanata() }
                }
                .disabled(controller.status == .stopping || controller.status == .stopped)

                Button("Restart") {
                    Task { await controller.restartKanata() }
                }

                Spacer()

                Button("Refresh") {
                    controller.refreshRuntimeStatus()
                    controller.refreshLaunchAtLoginStatus()
                }
            }
        }
        .padding(16)
    }

    private var statusColor: Color {
        switch controller.status {
        case .running:
            return .green
        case .starting, .stopping:
            return .orange
        case .stopped:
            return .secondary
        case .error:
            return .red
        }
    }
}

private struct LabeledField: View {
    let title: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(title, text: $text)
                .textFieldStyle(.roundedBorder)
        }
    }
}

#Preview {
    ContentView(controller: KanataController())
}
