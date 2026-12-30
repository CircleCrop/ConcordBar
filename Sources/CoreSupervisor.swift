import Darwin
import Foundation

final class CoreSupervisor: @unchecked Sendable {
    /// Soft memory watchdog ceiling (128 MiB). Concord sheds pools and caches before hitting this limit.
    static let defaultMemoryLimitBytes: UInt64 = 128 * 1024 * 1024
    /// Rotate core.log once it exceeds 1 MiB (max ~2 MiB total with core.log.1).
    private static let maxLogBytes: UInt64 = 1024 * 1024
    private static let maxBackoffSeconds: Double = 300.0

    private let explicitCorePath: String?
    private let queue = DispatchQueue(label: "com.circlecrop.concordbar.supervisor")
    private let logQueue = DispatchQueue(label: "com.circlecrop.concordbar.log")

    private var process: Process?
    private var outputPipe: Pipe?
    private var logHandle: FileHandle?
    private var logBytesWritten: UInt64 = 0
    private var stopping = false
    private var restartAttempts = 0
    private var launchEpoch: UInt64 = 0
    private var lastStartTime: Date?

    var onStateChange: (() -> Void)?

    var pid: pid_t? {
        queue.sync {
            guard let p = process, p.isRunning else { return nil }
            return p.processIdentifier
        }
    }

    var isRunning: Bool {
        pid != nil
    }

    init(corePath: String? = nil) {
        self.explicitCorePath = corePath
    }

    static func resolveCorePath(explicit: String? = nil) -> String? {
        let fm = FileManager.default
        if let explicit, fm.isExecutableFile(atPath: explicit) {
            return explicit
        }

        // 1. Bundled inside ConcordBar.app/Contents/Helpers/FlClashCore (fully standalone).
        let bundledHelpers = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/FlClashCore").path
        if fm.isExecutableFile(atPath: bundledHelpers) {
            return bundledHelpers
        }
        if let auxURL = Bundle.main.url(forAuxiliaryExecutable: "FlClashCore"),
           fm.isExecutableFile(atPath: auxURL.path) {
            return auxURL.path
        }

        // 2. User-installed core binary under ~/.config/concord-bar/bin/FlClashCore.
        let localBin = ConfigManager.homeURL.appendingPathComponent("bin/FlClashCore").path
        if fm.isExecutableFile(atPath: localBin) {
            return localBin
        }

        // 3. Development fallback: reuse FlClash's bundled core if installed.
        let flClashCore = "/Applications/FlClash.app/Contents/MacOS/FlClashCore"
        if fm.isExecutableFile(atPath: flClashCore) {
            return flClashCore
        }
        return nil
    }

    func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    /// Resets retry backoff and restarts immediately if the core is not running.
    func ensureRunning() {
        queue.async { [weak self] in
            guard let self, !self.stopping else { return }
            if let p = self.process, p.isRunning { return }
            self.restartAttempts = 0
            self.startLocked()
        }
    }

    func stop(synchronous: Bool = false) {
        let block = { [weak self] in
            guard let self else { return }
            self.stopping = true
            self.launchEpoch &+= 1
            self.terminateLocked()
            self.cleanupStaleCoreLocked()
            self.detachPipeLocked()
            self.closeLog()
        }
        if synchronous {
            queue.sync(execute: block)
        } else {
            queue.async(execute: block)
        }
    }

    func restart() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopping = true
            self.launchEpoch &+= 1
            self.terminateLocked()
            self.detachPipeLocked()
            self.stopping = false
            self.restartAttempts = 0
            self.startLocked()
        }
    }

    @discardableResult
    func reloadConfigViaSIGHUP() -> Bool {
        guard let target = pid else { return false }
        return Darwin.kill(target, SIGHUP) == 0
    }

    private func startLocked() {
        if let p = process, p.isRunning { return }
        guard let corePath = Self.resolveCorePath(explicit: explicitCorePath) else {
            appendLog("[ConcordBar] FlClashCore binary not found\n")
            notifyState()
            return
        }

        do {
            _ = try ConfigManager.ensureInitialConfig()
        } catch {
            appendLog("[ConcordBar] config init error: \(error)\n")
            notifyState()
            return
        }

        cleanupStaleCoreLocked()

        stopping = false
        launchEpoch &+= 1
        let currentEpoch = launchEpoch

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: corePath)
        proc.arguments = [
            "run",
            "-c", ConfigManager.configURL.path,
            "-d", ConfigManager.homeURL.path,
            "--memory-watchdog",
            "--memory-limit", String(Self.defaultMemoryLimitBytes),
        ]

        let pipe = Pipe()
        outputPipe = pipe
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.appendLogData(data)
        }

        proc.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                if self.outputPipe === pipe {
                    self.detachPipeLocked()
                }
                if self.process === finished {
                    self.process = nil
                    self.removePIDFileLocked()
                }
                self.notifyState()
                guard !self.stopping, currentEpoch == self.launchEpoch else { return }

                let uptime = self.lastStartTime.map { Date().timeIntervalSince($0) } ?? 0
                if uptime > 30 {
                    self.restartAttempts = 0
                }
                self.restartAttempts += 1
                let exp = min(self.restartAttempts - 1, 9)
                let delay = min(pow(2.0, Double(exp)), Self.maxBackoffSeconds)
                self.appendLog("[ConcordBar] core exited \(finished.terminationStatus); retrying in \(Int(delay))s\n")

                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.stopping, currentEpoch == self.launchEpoch else { return }
                    self.startLocked()
                }
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.lastStartTime = Date()
            self.writePIDFileLocked(proc.processIdentifier)
            notifyState()
        } catch {
            detachPipeLocked()
            appendLog("[ConcordBar] failed to launch core: \(error)\n")
            notifyState()
        }
    }

    private func terminateLocked() {
        guard let proc = process else { return }
        if proc.isRunning {
            terminatePID(proc.processIdentifier, waitSeconds: 2.5)
        }
        process = nil
        removePIDFileLocked()
    }

    private func terminatePID(_ target: pid_t, waitSeconds: TimeInterval) {
        guard target > 0, Darwin.kill(target, 0) == 0 else { return }
        Darwin.kill(target, SIGTERM)
        let deadline = Date().addingTimeInterval(waitSeconds)
        while Darwin.kill(target, 0) == 0 && Date() < deadline {
            usleep(50_000)
        }
        if Darwin.kill(target, 0) == 0 {
            Darwin.kill(target, SIGKILL)
        }
    }

    private func detachPipeLocked() {
        guard let pipe = outputPipe else { return }
        pipe.fileHandleForReading.readabilityHandler = nil
        let remaining = pipe.fileHandleForReading.readDataToEndOfFile()
        if !remaining.isEmpty {
            appendLogData(remaining)
        }
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
        outputPipe = nil
    }

    private func writePIDFileLocked(_ pid: pid_t) {
        try? ConfigManager.ensureHomeDirectory()
        try? Data("\(pid)\n".utf8).write(to: ConfigManager.pidURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ConfigManager.pidURL.path)
    }

    private func removePIDFileLocked() {
        try? FileManager.default.removeItem(at: ConfigManager.pidURL)
    }

    /// Cleans up an orphaned core left behind if a previous ConcordBar instance died abruptly.
    private func cleanupStaleCoreLocked() {
        guard let text = try? String(contentsOf: ConfigManager.pidURL, encoding: .utf8),
              let stalePID = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              stalePID > 0 else {
            return
        }
        if stalePID == process?.processIdentifier { return }
        if isOwnedCoreProcess(pid: stalePID) {
            appendLog("[ConcordBar] stopping stale core PID \(stalePID)\n")
            terminatePID(stalePID, waitSeconds: 2.0)
        }
        removePIDFileLocked()
    }

    private func isOwnedCoreProcess(pid: pid_t) -> Bool {
        guard Darwin.kill(pid, 0) == 0 else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-p", String(pid), "-o", "args="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        guard (try? proc.run()) != nil else { return false }
        if done.wait(timeout: .now() + 1.0) == .timedOut {
            proc.terminate()
            try? pipe.fileHandleForReading.close()
            return false
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        try? pipe.fileHandleForReading.close()
        let cmd = String(data: data, encoding: .utf8) ?? ""
        return cmd.contains("FlClashCore") && cmd.contains(ConfigManager.homeURL.path)
    }

    private func appendLog(_ text: String) {
        if let data = text.data(using: .utf8) {
            appendLogData(data)
        }
    }

    private func appendLogData(_ data: Data) {
        logQueue.async { [weak self] in
            self?.writeLogLocked(data)
        }
    }

    private func closeLog() {
        logQueue.sync {
            try? logHandle?.close()
            logHandle = nil
        }
    }

    private func writeLogLocked(_ data: Data) {
        if logHandle == nil {
            openLogLocked()
        }
        if logBytesWritten + UInt64(data.count) > Self.maxLogBytes {
            rotateLogLocked()
        }
        guard let handle = logHandle else { return }
        do {
            try handle.write(contentsOf: data)
            logBytesWritten += UInt64(data.count)
        } catch {
            try? handle.close()
            logHandle = nil
        }
    }

    private func openLogLocked() {
        let fm = FileManager.default
        try? ConfigManager.ensureHomeDirectory()
        let path = ConfigManager.logURL.path
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let attrs = try? fm.attributesOfItem(atPath: path)
        logBytesWritten = (attrs?[.size] as? UInt64) ?? 0
        if logBytesWritten > Self.maxLogBytes {
            rotateLogLocked()
            return
        }
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if fd >= 0 {
            logHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
    }

    private func rotateLogLocked() {
        try? logHandle?.close()
        logHandle = nil
        let fm = FileManager.default
        try? fm.removeItem(at: ConfigManager.backupLogURL)
        if fm.fileExists(atPath: ConfigManager.logURL.path) {
            try? fm.moveItem(at: ConfigManager.logURL, to: ConfigManager.backupLogURL)
        }
        fm.createFile(atPath: ConfigManager.logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        logBytesWritten = 0
        let fd = Darwin.open(ConfigManager.logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if fd >= 0 {
            logHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
    }

    private func notifyState() {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?()
        }
    }
}
