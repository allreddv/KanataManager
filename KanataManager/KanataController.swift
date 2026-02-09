import Foundation
import Combine
import ServiceManagement

@MainActor
final class KanataController: ObservableObject {
    enum Status: String {
        case stopped = "Stopped"
        case starting = "Starting"
        case running = "Running"
        case stopping = "Stopping"
        case error = "Error"

        var sfSymbolName: String {
            switch self {
            case .stopped:
                return "stop.circle"
            case .starting:
                return "hourglass"
            case .running:
                return "checkmark.circle"
            case .stopping:
                return "pause.circle"
            case .error:
                return "xmark.octagon"
            }
        }
    }

    @Published var status: Status = .stopped
    @Published var lastMessage = ""

    @Published var kanataBinaryPath: String
    @Published var kanataConfigPath: String
    @Published var kanataExtraArguments: String
    @Published var keychainService: String
    @Published var keychainAccount: String
    @Published var autoStartKanataOnAppLaunch: Bool
    @Published var autoRestartKanata: Bool

    @Published var launchAtLoginEnabled = false

    private let defaults = UserDefaults.standard
    private var launchProcess: Process?
    private var monitorTask: Task<Void, Never>?
    private var desiredRunning = false

    var menuBarAssetName: String {
        "MenuBarIcon"
    }

    init() {
        self.kanataBinaryPath = defaults.string(forKey: Keys.kanataBinaryPath) ?? "/opt/homebrew/bin/kanata"
        self.kanataConfigPath = defaults.string(forKey: Keys.kanataConfigPath) ?? "\(NSHomeDirectory())/.config/kanata/kanata.kbd"
        self.kanataExtraArguments = defaults.string(forKey: Keys.kanataExtraArguments) ?? "--nodelay"
        self.keychainService = defaults.string(forKey: Keys.keychainService) ?? "kanata_sudo"
        self.keychainAccount = defaults.string(forKey: Keys.keychainAccount) ?? NSUserName()
        self.autoStartKanataOnAppLaunch = defaults.object(forKey: Keys.autoStartKanataOnAppLaunch) as? Bool ?? true
        self.autoRestartKanata = defaults.object(forKey: Keys.autoRestartKanata) as? Bool ?? true

        let runningAtLaunch = Self.isKanataProcessRunning()
        desiredRunning = runningAtLaunch

        refreshLaunchAtLoginStatus()
        refreshRuntimeStatus()
        startMonitoring()

        if autoStartKanataOnAppLaunch && !runningAtLaunch {
            desiredRunning = true
            Task { await startKanata() }
        }
    }

    deinit {
        monitorTask?.cancel()
    }

    func saveSettings() {
        defaults.set(kanataBinaryPath, forKey: Keys.kanataBinaryPath)
        defaults.set(kanataConfigPath, forKey: Keys.kanataConfigPath)
        defaults.set(kanataExtraArguments, forKey: Keys.kanataExtraArguments)
        defaults.set(keychainService, forKey: Keys.keychainService)
        defaults.set(keychainAccount, forKey: Keys.keychainAccount)
        defaults.set(autoStartKanataOnAppLaunch, forKey: Keys.autoStartKanataOnAppLaunch)
        defaults.set(autoRestartKanata, forKey: Keys.autoRestartKanata)
        lastMessage = "Settings saved"
    }

    func refreshRuntimeStatus() {
        if Self.isKanataProcessRunning() {
            status = .running
            if lastMessage.isEmpty {
                lastMessage = "Kanata is running"
            }
        } else if status != .starting && status != .stopping {
            status = .stopped
        }
    }

    func startKanata() async {
        saveSettings()
        desiredRunning = true

        if Self.isKanataProcessRunning() {
            status = .running
            lastMessage = "Kanata is already running"
            return
        }

        status = .starting

        do {
            let password = try await readPasswordFromKeychain()

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = ["-S", "-k"] + launchArguments()
            process.standardOutput = Pipe()
            process.standardError = Pipe()

            let stdinPipe = Pipe()
            process.standardInput = stdinPipe

            process.terminationHandler = { [weak self] process in
                Task { @MainActor [weak self] in
                    self?.handleLaunchProcessTermination(status: process.terminationStatus)
                }
            }

            try process.run()
            if let data = "\(password)\n".data(using: .utf8) {
                stdinPipe.fileHandleForWriting.write(data)
            }
            stdinPipe.fileHandleForWriting.closeFile()

            launchProcess = process

            try await Task.sleep(nanoseconds: 600_000_000)
            if Self.isKanataProcessRunning() {
                status = .running
                lastMessage = "Kanata started"
            } else {
                status = .error
                lastMessage = "Start command ran but Kanata was not detected"
            }
        } catch {
            status = .error
            lastMessage = error.localizedDescription
        }
    }

    func stopKanata() async {
        saveSettings()
        desiredRunning = false

        if !Self.isKanataProcessRunning() {
            status = .stopped
            lastMessage = "Kanata already stopped"
            return
        }

        status = .stopping

        do {
            let password = try await readPasswordFromKeychain()
            let result = await runProcess(
                executable: "/usr/bin/sudo",
                arguments: ["-S", "-k", "/usr/bin/pkill", "-9", "kanata"],
                stdin: "\(password)\n"
            )

            try await Task.sleep(nanoseconds: 400_000_000)
            if Self.isKanataProcessRunning() {
                status = .error
                lastMessage = summarizeFailure(prefix: "Stop command ran but Kanata is still running", details: result.stderr)
            } else {
                launchProcess?.terminate()
                launchProcess = nil
                status = .stopped
                lastMessage = "Kanata stopped"
            }
        } catch {
            status = .error
            lastMessage = error.localizedDescription
        }
    }

    func restartKanata() async {
        desiredRunning = true
        await stopKanata()
        try? await Task.sleep(nanoseconds: 500_000_000)
        desiredRunning = true
        await startKanata()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginEnabled = enabled
            lastMessage = enabled ? "Launch at login enabled" : "Launch at login disabled"
        } catch {
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
            lastMessage = "Failed to update launch-at-login: \(error.localizedDescription)"
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    private func handleLaunchProcessTermination(status exitCode: Int32) {
        launchProcess = nil

        if status == .stopping {
            return
        }

        if Self.isKanataProcessRunning() {
            status = .running
            return
        }

        status = .stopped
        lastMessage = "Kanata exited (status: \(exitCode))"

        if desiredRunning && autoRestartKanata {
            Task {
                try? await Task.sleep(nanoseconds: 700_000_000)
                await startKanata()
            }
        }
    }

    private func startMonitoring() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self.refreshRuntimeStatus()

                if self.desiredRunning,
                   self.autoRestartKanata,
                   self.status == .stopped {
                    await self.startKanata()
                }
            }
        }
    }

    private func launchArguments() -> [String] {
        var args = [kanataBinaryPath, "-c", kanataConfigPath]
        let extras = kanataExtraArguments
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        args.append(contentsOf: extras)
        return args
    }

    private func readPasswordFromKeychain() async throws -> String {
        let result = await runProcess(
            executable: "/usr/bin/security",
            arguments: ["find-generic-password", "-w", "-s", keychainService, "-a", keychainAccount]
        )

        if result.exitCode != 0 {
            throw KanataError.keychainReadFailed("Could not read Keychain item '\(keychainService)' for account '\(keychainAccount)'.")
        }

        let password = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if password.isEmpty {
            throw KanataError.keychainReadFailed("Keychain returned an empty password.")
        }

        return password
    }

    private func summarizeFailure(prefix: String, details: String) -> String {
        let trimmed = details.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return prefix }
        let singleLine = trimmed.replacingOccurrences(of: "\n", with: " | ")
        return "\(prefix): \(singleLine)"
    }

    private func runProcess(executable: String, arguments: [String], stdin: String? = nil) async -> ProcessResult {
        await Task.detached(priority: .userInitiated) {
            Self.runProcessSync(executable: executable, arguments: arguments, stdin: stdin)
        }.value
    }

    nonisolated private static func runProcessSync(executable: String, arguments: [String], stdin: String? = nil) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        if let stdin {
            let input = Pipe()
            process.standardInput = input
            do {
                try process.run()
                if let data = stdin.data(using: .utf8) {
                    input.fileHandleForWriting.write(data)
                }
                input.fileHandleForWriting.closeFile()
                process.waitUntilExit()
            } catch {
                return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
            }
        } else {
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
            }
        }

        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()

        return ProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }

    nonisolated private static func isKanataProcessRunning() -> Bool {
        runProcessSync(executable: "/usr/bin/pgrep", arguments: ["-x", "kanata"]).exitCode == 0
    }

    private enum Keys {
        static let kanataBinaryPath = "kanata_binary_path"
        static let kanataConfigPath = "kanata_config_path"
        static let kanataExtraArguments = "kanata_extra_arguments"
        static let keychainService = "kanata_keychain_service"
        static let keychainAccount = "kanata_keychain_account"
        static let autoStartKanataOnAppLaunch = "kanata_auto_start_on_app_launch"
        static let autoRestartKanata = "kanata_auto_restart"
    }
}

struct ProcessResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

enum KanataError: LocalizedError {
    case keychainReadFailed(String)

    var errorDescription: String? {
        switch self {
        case let .keychainReadFailed(message):
            return message
        }
    }
}
