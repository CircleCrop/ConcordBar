import Darwin
import Foundation

final class CoreSupervisor {
    static let defaultCorePath = "/Applications/FlClash.app/Contents/MacOS/FlClashCore"
    /// Soft memory watchdog ceiling (128 MiB). Concord sheds pools/caches before hitting this.
    static let defaultMemoryLimitBytes: UInt64 = 128 * 1024 * 1024

    private let corePath: String
    private var process: Process?
    private var logHandle: FileHandle?
    private var stopping = false
    private var restartAttempts = 0
    private var lastStartTime: Date?
    private let queue = DispatchQueue(label: "com.circlecrop.concordbar.supervisor")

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

    init(corePath: String = CoreSupervisor.defaultCorePath) {
        self.corePath = corePath
    }

    func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func stop(synchronous: Bool = false) {
        let block = { [weak self] in
            guard let self else { return }
            self.stopping = true
            self.terminateLocked()
            self.closeLogLocked()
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
            self.terminateLocked()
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
        guard FileManager.default.isExecutableFile(atPath: corePath) else {
            notifyState()
            return
        }
        do {
            try ConfigManager.ensureHomeDirectory()
            if !ConfigManager.hasConfig() {
                try ConfigManager.syncFromFlClash()
            }
        } catch {
            appendLog("[ConcordBar] config init error: \(error)\n")
            notifyState()
            return
        }

        stopping = false
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: corePath)
        proc.arguments = [
            "run",
            "-c", ConfigManager.configURL.path,
            "-d", ConfigManager.homeURL.path,
            "--memory-watchdog",
            "--memory-limit", String(Self.defaultMemoryLimitBytes),
        ]

        let handle = openLogLocked()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = handle ?? FileHandle.nullDevice
        proc.standardError = handle ?? FileHandle.nullDevice

        proc.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                if self.process === finished {
                    self.process = nil
                }
                self.notifyState()
                guard !self.stopping else { return }

                let uptime = self.lastStartTime.map { Date().timeIntervalSince($0) } ?? 0
                if uptime > 30 {
                    self.restartAttempts = 0
                }
                self.restartAttempts += 1
                guard self.restartAttempts <= 5 else {
                    self.appendLog("[ConcordBar] core exited \(finished.terminationStatus); max restarts reached\n")
                    return
                }
                let delay = min(pow(2.0, Double(self.restartAttempts - 1)), 16.0)
                self.appendLog("[ConcordBar] core exited \(finished.terminationStatus); restarting in \(delay)s\n")
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.stopping else { return }
                    self.startLocked()
                }
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.lastStartTime = Date()
            notifyState()
        } catch {
            appendLog("[ConcordBar] failed to launch core: \(error)\n")
            notifyState()
        }
    }

    private func terminateLocked() {
        guard let proc = process else { return }
        if proc.isRunning {
            let target = proc.processIdentifier
            Darwin.kill(target, SIGTERM)
            let deadline = Date().addingTimeInterval(2.5)
            while proc.isRunning && Date() < deadline {
                usleep(50_000)
            }
            if proc.isRunning {
                Darwin.kill(target, SIGKILL)
            }
        }
        process = nil
    }

    private func openLogLocked() -> FileHandle? {
        closeLogLocked()
        let fm = FileManager.default
        let path = ConfigManager.logURL.path
        // Truncate log if it grew past 1 MiB to keep disk usage tiny.
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = attrs[.size] as? UInt64,
           size > 1024 * 1024 {
            try? Data().write(to: ConfigManager.logURL)
        }
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try? FileHandle(forWritingTo: ConfigManager.logURL)
        _ = try? handle?.seekToEnd()
        logHandle = handle
        return handle
    }

    private func closeLogLocked() {
        try? logHandle?.close()
        logHandle = nil
    }

    private func appendLog(_ text: String) {
        if logHandle == nil {
            _ = openLogLocked()
        }
        if let data = text.data(using: .utf8) {
            try? logHandle?.write(contentsOf: data)
        }
    }

    private func notifyState() {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?()
        }
    }
}
