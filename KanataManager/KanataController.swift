import Foundation
import Combine
import ApplicationServices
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
    @Published private(set) var recentOutput = ""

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
    private var launchStdoutPipe: Pipe?
    private var launchStderrPipe: Pipe?
    private var monitorTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var desiredRunning = false
    private var startInProgress = false
    private var restartAttempt = 0

    private static let readinessMessage = "keyboard grabbed, entering event processing loop"
    private static let maximumOutputCharacters = 20_000
    private static let ansiEscapePattern = "\u{001B}\\[[0-9;]*m"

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
        restartTask?.cancel()
    }

    func saveSettings() {
        persistSettings()
        lastMessage = "Settings saved"
    }

    private func persistSettings() {
        defaults.set(kanataBinaryPath, forKey: Keys.kanataBinaryPath)
        defaults.set(kanataConfigPath, forKey: Keys.kanataConfigPath)
        defaults.set(kanataExtraArguments, forKey: Keys.kanataExtraArguments)
        defaults.set(keychainService, forKey: Keys.keychainService)
        defaults.set(keychainAccount, forKey: Keys.keychainAccount)
        defaults.set(autoStartKanataOnAppLaunch, forKey: Keys.autoStartKanataOnAppLaunch)
        defaults.set(autoRestartKanata, forKey: Keys.autoRestartKanata)
    }

    func refreshRuntimeStatus() {
        if Self.isKanataProcessRunning() {
            // For a process launched by this app, output confirms that the HID
            // backend is actually ready. pgrep alone also matches a stuck process.
            if launchProcess == nil {
                status = .running
            }
            if lastMessage.isEmpty && status == .running {
                lastMessage = "Kanata is running"
            }
        } else if launchProcess == nil,
                  status != .starting,
                  status != .stopping,
                  status != .error {
            status = .stopped
        }
    }

    func startKanata() async {
        persistSettings()
        desiredRunning = true
        cancelScheduledRestart()
        restartAttempt = 0
        await performStart()
    }

    private func performStart() async {
        guard !startInProgress else {
            lastMessage = "Kanata is already starting"
            return
        }

        if Self.isKanataProcessRunning() {
            status = .running
            lastMessage = "Kanata is already running"
            restartAttempt = 0
            return
        }

        startInProgress = true
        status = .starting
        lastMessage = "Starting Kanata…"
        recentOutput = ""

        defer {
            startInProgress = false
            if desiredRunning,
               autoRestartKanata,
               launchProcess == nil,
               !Self.isKanataProcessRunning() {
                let reason = status == .error && !lastMessage.isEmpty
                    ? lastMessage
                    : "Kanata did not stay running"
                scheduleRestart(reason: reason)
            }
        }

        do {
            guard requestAccessibilityPermissionIfNeeded() else {
                status = .error
                lastMessage = "KanataManager needs Accessibility permission. Enable KanataManager in System Settings → Privacy & Security → Accessibility, then quit and relaunch the app."
                return
            }

            let password = try await readPasswordFromKeychain()
            guard desiredRunning else { return }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = ["-S", "-k"] + launchArguments()

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            installOutputHandler(on: stdoutPipe, source: "stdout")
            installOutputHandler(on: stderrPipe, source: "stderr")

            let stdinPipe = Pipe()
            process.standardInput = stdinPipe

            process.terminationHandler = { [weak self] process in
                Task { @MainActor [weak self] in
                    self?.handleLaunchProcessTermination(process: process, status: process.terminationStatus)
                }
            }

            try process.run()
            launchProcess = process
            launchStdoutPipe = stdoutPipe
            launchStderrPipe = stderrPipe

            if let data = "\(password)\n".data(using: .utf8) {
                stdinPipe.fileHandleForWriting.write(data)
            }
            stdinPipe.fileHandleForWriting.closeFile()

            // The DriverKit backend can take several seconds to become ready.
            // Output handlers mark the launch successful as soon as Kanata grabs
            // the keyboard; this timeout prevents a stuck process looking healthy.
            for _ in 0..<30 {
                try await Task.sleep(nanoseconds: 500_000_000)
                guard launchProcess === process else { return }
                if status == .running || !process.isRunning {
                    return
                }
            }

            if process.isRunning {
                status = .error
                lastMessage = "Kanata is running, but its keyboard backend did not become ready. See Runtime Output."
            }
        } catch {
            status = .error
            lastMessage = error.localizedDescription
        }
    }

    func stopKanata() async {
        persistSettings()
        desiredRunning = false
        cancelScheduledRestart()
        restartAttempt = 0

        if !Self.isKanataProcessRunning(), launchProcess == nil {
            cleanUpLaunchProcess()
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

            launchProcess?.terminate()
            try await Task.sleep(nanoseconds: 400_000_000)
            if Self.isKanataProcessRunning() {
                status = .error
                lastMessage = summarizeFailure(prefix: "Stop command ran but Kanata is still running", details: result.stderr)
            } else {
                cleanUpLaunchProcess()
                status = .stopped
                lastMessage = "Kanata stopped"
            }
        } catch {
            status = .error
            lastMessage = error.localizedDescription
        }
    }

    func restartKanata() async {
        cancelScheduledRestart()
        await stopKanata()
        try? await Task.sleep(nanoseconds: 500_000_000)
        await startKanata()
    }

    func prepareForQuit() {
        desiredRunning = false
        cancelScheduledRestart()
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

    private func handleLaunchProcessTermination(process: Process, status exitCode: Int32) {
        // Ignore a delayed callback from an older launch. It must never clear or
        // restart over a newer process that the controller now owns.
        guard launchProcess === process else { return }
        cleanUpLaunchProcess()

        if status == .stopping || !desiredRunning {
            return
        }

        if Self.isKanataProcessRunning() {
            status = .running
            return
        }

        status = .error
        let detail = lastMeaningfulOutputLine()
        lastMessage = detail.isEmpty
            ? "Kanata exited (status: \(exitCode))"
            : "Kanata exited (status: \(exitCode)): \(detail)"

        if desiredRunning && autoRestartKanata {
            scheduleRestart(reason: "Kanata exited")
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
                   self.launchProcess == nil,
                   !self.startInProgress,
                   !Self.isKanataProcessRunning() {
                    self.scheduleRestart(reason: "Kanata is not running")
                }
            }
        }
    }

    private func scheduleRestart(reason: String) {
        guard desiredRunning,
              autoRestartKanata,
              restartTask == nil,
              !startInProgress,
              launchProcess == nil,
              !Self.isKanataProcessRunning() else { return }

        let delaySeconds = min(30, 1 << min(restartAttempt, 5))
        restartAttempt += 1
        lastMessage = "\(reason). Retrying in \(delaySeconds)s (attempt \(restartAttempt))."

        restartTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            } catch {
                return
            }

            guard let self else { return }
            self.restartTask = nil
            guard self.desiredRunning, self.autoRestartKanata else { return }
            await self.performStart()
        }
    }

    private func cancelScheduledRestart() {
        restartTask?.cancel()
        restartTask = nil
    }

    private func installOutputHandler(on pipe: Pipe, source: String) {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.recordOutput(text, source: source)
            }
        }
    }

    private func recordOutput(_ text: String, source: String) {
        let cleanText = text.replacingOccurrences(
            of: Self.ansiEscapePattern,
            with: "",
            options: .regularExpression
        )
        recentOutput.append(cleanText)
        if recentOutput.count > Self.maximumOutputCharacters {
            recentOutput = String(recentOutput.suffix(Self.maximumOutputCharacters))
        }

        if recentOutput.localizedCaseInsensitiveContains(Self.readinessMessage) {
            status = .running
            lastMessage = "Kanata started"
            restartAttempt = 0
        } else if source == "stderr",
                  status == .starting,
                  let line = meaningfulLines(in: cleanText).last {
            lastMessage = line
        }
    }

    private func requestAccessibilityPermissionIfNeeded() -> Bool {
        if AXIsProcessTrusted() {
            return true
        }

        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private func cleanUpLaunchProcess() {
        launchStdoutPipe?.fileHandleForReading.readabilityHandler = nil
        launchStderrPipe?.fileHandleForReading.readabilityHandler = nil
        launchStdoutPipe = nil
        launchStderrPipe = nil
        launchProcess = nil
    }

    private func meaningfulLines(in text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "Password:" }
    }

    private func lastMeaningfulOutputLine() -> String {
        meaningfulLines(in: recentOutput).last ?? ""
    }

    private func launchArguments() -> [String] {
        var args = [kanataBinaryPath, "-c", kanataConfigPath]
        var extras = kanataExtraArguments
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        if !extras.contains("--no-wait") {
            extras.append("--no-wait")
        }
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
