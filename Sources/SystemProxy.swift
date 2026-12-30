import Darwin
import Foundation

struct ProxyStateSnapshot: Codable, Sendable {
    let service: String
    let webEnabled: Bool
    let webHost: String
    let webPort: String
    let secureEnabled: Bool
    let secureHost: String
    let securePort: String
    let socksEnabled: Bool
    let socksHost: String
    let socksPort: String
}

struct SystemProxyStatus: Sendable {
    let service: String?
    let pointingToTargetPort: Bool
}

final class SystemProxyManager: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.circlecrop.concordbar.proxy")
    private var savedState: ProxyStateSnapshot?
    private var managedByUs = false

    init() {
        loadSavedStateFromDisk()
    }

    func queryStatus(port: Int) -> SystemProxyStatus {
        queue.sync {
            guard let service = activeNetworkService() else {
                return SystemProxyStatus(service: nil, pointingToTargetPort: false)
            }
            let state = readState(service: service)
            return SystemProxyStatus(
                service: service,
                pointingToTargetPort: isState(state, pointingTo: port)
            )
        }
    }

    @discardableResult
    func toggle(port: Int) -> SystemProxyStatus {
        queue.sync {
            guard let service = activeNetworkService() else {
                return SystemProxyStatus(service: nil, pointingToTargetPort: false)
            }
            let current = readState(service: service)
            if isState(current, pointingTo: port) {
                disableLocked(currentService: service)
                return SystemProxyStatus(service: service, pointingToTargetPort: false)
            } else {
                let ok = enableLocked(service: service, currentState: current, port: port)
                return SystemProxyStatus(service: service, pointingToTargetPort: ok)
            }
        }
    }

    func restoreIfManaged() {
        queue.sync {
            guard managedByUs, let saved = savedState else { return }
            applyState(saved)
            clearSavedStateLocked()
        }
    }

    private func enableLocked(service: String, currentState: ProxyStateSnapshot, port: Int) -> Bool {
        // If switching from another managed network service, restore it first.
        if managedByUs, let saved = savedState, saved.service != service {
            applyState(saved)
            clearSavedStateLocked()
        }
        if !managedByUs {
            persistSavedStateLocked(currentState)
        }
        let p = String(port)
        let ok1 = run("/usr/sbin/networksetup", ["-setwebproxy", service, "127.0.0.1", p]) != nil
        let ok2 = run("/usr/sbin/networksetup", ["-setsecurewebproxy", service, "127.0.0.1", p]) != nil
        let ok3 = run("/usr/sbin/networksetup", ["-setsocksfirewallproxy", service, "127.0.0.1", p]) != nil
        let ok4 = run("/usr/sbin/networksetup", ["-setwebproxystate", service, "on"]) != nil
        let ok5 = run("/usr/sbin/networksetup", ["-setsecurewebproxystate", service, "on"]) != nil
        let ok6 = run("/usr/sbin/networksetup", ["-setsocksfirewallproxystate", service, "on"]) != nil
        let ok = ok1 && ok2 && ok3 && ok4 && ok5 && ok6
        if !ok {
            clearSavedStateLocked()
        }
        return ok
    }

    private func disableLocked(currentService: String) {
        if managedByUs, let saved = savedState {
            applyState(saved)
            clearSavedStateLocked()
            if saved.service == currentService {
                return
            }
        }
        _ = run("/usr/sbin/networksetup", ["-setwebproxystate", currentService, "off"])
        _ = run("/usr/sbin/networksetup", ["-setsecurewebproxystate", currentService, "off"])
        _ = run("/usr/sbin/networksetup", ["-setsocksfirewallproxystate", currentService, "off"])
    }

    private func isState(_ state: ProxyStateSnapshot, pointingTo port: Int) -> Bool {
        let targetPort = String(port)
        return state.webEnabled && state.webHost == "127.0.0.1" && state.webPort == targetPort
            && state.secureEnabled && state.secureHost == "127.0.0.1" && state.securePort == targetPort
            && state.socksEnabled && state.socksHost == "127.0.0.1" && state.socksPort == targetPort
    }

    private func persistSavedStateLocked(_ snapshot: ProxyStateSnapshot) {
        savedState = snapshot
        managedByUs = true
        do {
            try ConfigManager.ensureHomeDirectory()
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: ConfigManager.proxyStateURL, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: ConfigManager.proxyStateURL.path
            )
        } catch {
            // Keep in-memory copy even if disk write fails.
        }
    }

    private func clearSavedStateLocked() {
        savedState = nil
        managedByUs = false
        try? FileManager.default.removeItem(at: ConfigManager.proxyStateURL)
    }

    private func loadSavedStateFromDisk() {
        guard let data = try? Data(contentsOf: ConfigManager.proxyStateURL),
              let decoded = try? JSONDecoder().decode(ProxyStateSnapshot.self, from: data) else {
            return
        }
        savedState = decoded
        managedByUs = true
    }

    private func applyState(_ s: ProxyStateSnapshot) {
        if !s.webHost.isEmpty && !s.webPort.isEmpty {
            _ = run("/usr/sbin/networksetup", ["-setwebproxy", s.service, s.webHost, s.webPort])
        }
        _ = run("/usr/sbin/networksetup", ["-setwebproxystate", s.service, s.webEnabled ? "on" : "off"])

        if !s.secureHost.isEmpty && !s.securePort.isEmpty {
            _ = run("/usr/sbin/networksetup", ["-setsecurewebproxy", s.service, s.secureHost, s.securePort])
        }
        _ = run("/usr/sbin/networksetup", ["-setsecurewebproxystate", s.service, s.secureEnabled ? "on" : "off"])

        if !s.socksHost.isEmpty && !s.socksPort.isEmpty {
            _ = run("/usr/sbin/networksetup", ["-setsocksfirewallproxy", s.service, s.socksHost, s.socksPort])
        }
        _ = run("/usr/sbin/networksetup", ["-setsocksfirewallproxystate", s.service, s.socksEnabled ? "on" : "off"])
    }

    private func readState(service: String) -> ProxyStateSnapshot {
        let web = parseProxyOutput(run("/usr/sbin/networksetup", ["-getwebproxy", service]) ?? "")
        let sec = parseProxyOutput(run("/usr/sbin/networksetup", ["-getsecurewebproxy", service]) ?? "")
        let socks = parseProxyOutput(run("/usr/sbin/networksetup", ["-getsocksfirewallproxy", service]) ?? "")
        return ProxyStateSnapshot(
            service: service,
            webEnabled: web.enabled, webHost: web.host, webPort: web.port,
            secureEnabled: sec.enabled, secureHost: sec.host, securePort: sec.port,
            socksEnabled: socks.enabled, socksHost: socks.host, socksPort: socks.port
        )
    }

    private func parseProxyOutput(_ text: String) -> (enabled: Bool, host: String, port: String) {
        var enabled = false
        var host = ""
        var port = ""
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("Enabled:") {
                enabled = line.contains("Yes")
            } else if line.hasPrefix("Server:") {
                host = line.replacingOccurrences(of: "Server:", with: "").trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("Port:") {
                port = line.replacingOccurrences(of: "Port:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
        return (enabled, host, port)
    }

    private func activeNetworkService() -> String? {
        guard let routeOut = run("/sbin/route", ["-n", "get", "default"]) else { return nil }
        var iface: String?
        for line in routeOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("interface:") {
                iface = trimmed.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
                break
            }
        }
        guard let device = iface,
              let orderOut = run("/usr/sbin/networksetup", ["-listnetworkserviceorder"]) else {
            return nil
        }

        var lastService: String?
        for line in orderOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("("), let closeIdx = trimmed.firstIndex(of: ")"), !trimmed.hasPrefix("(Hardware Port:") {
                let name = String(trimmed[trimmed.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    lastService = name
                }
            } else if trimmed.hasPrefix("(Hardware Port:") && trimmed.contains("Device: \(device))") {
                return lastService
            }
        }
        return nil
    }

    /// Runs a short system command with a hard timeout so configd stalls cannot hang callers forever.
    private func run(_ path: String, _ args: [String], timeout: TimeInterval = 2.0) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }

        do {
            try proc.run()
        } catch {
            return nil
        }

        let waitResult = done.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            proc.terminate()
            _ = done.wait(timeout: .now() + 0.5)
            try? pipe.fileHandleForReading.close()
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        try? pipe.fileHandleForReading.close()
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
