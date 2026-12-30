import Foundation

struct ProxyStateSnapshot {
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

final class SystemProxyManager {
    private var savedState: ProxyStateSnapshot?
    private(set) var managedByUs = false

    func isPointingTo(port: Int) -> Bool {
        guard let service = activeNetworkService() else { return false }
        let state = readState(service: service)
        let targetPort = String(port)
        return state.webEnabled && state.webHost == "127.0.0.1" && state.webPort == targetPort
            && state.secureEnabled && state.secureHost == "127.0.0.1" && state.securePort == targetPort
            && state.socksEnabled && state.socksHost == "127.0.0.1" && state.socksPort == targetPort
    }

    func activeServiceName() -> String? {
        activeNetworkService()
    }

    @discardableResult
    func enable(port: Int) -> Bool {
        guard let service = activeNetworkService() else { return false }
        if !managedByUs {
            savedState = readState(service: service)
        }
        let p = String(port)
        let ok1 = run("/usr/sbin/networksetup", ["-setwebproxy", service, "127.0.0.1", p]) != nil
        let ok2 = run("/usr/sbin/networksetup", ["-setsecurewebproxy", service, "127.0.0.1", p]) != nil
        let ok3 = run("/usr/sbin/networksetup", ["-setsocksfirewallproxy", service, "127.0.0.1", p]) != nil
        _ = run("/usr/sbin/networksetup", ["-setwebproxystate", service, "on"])
        _ = run("/usr/sbin/networksetup", ["-setsecurewebproxystate", service, "on"])
        _ = run("/usr/sbin/networksetup", ["-setsocksfirewallproxystate", service, "on"])
        managedByUs = ok1 && ok2 && ok3
        return managedByUs
    }

    func restoreIfManaged() {
        guard managedByUs, let saved = savedState else { return }
        applyState(saved)
        savedState = nil
        managedByUs = false
    }

    func disable() {
        if managedByUs, let saved = savedState {
            applyState(saved)
            savedState = nil
            managedByUs = false
            return
        }
        guard let service = activeNetworkService() else { return }
        _ = run("/usr/sbin/networksetup", ["-setwebproxystate", service, "off"])
        _ = run("/usr/sbin/networksetup", ["-setsecurewebproxystate", service, "off"])
        _ = run("/usr/sbin/networksetup", ["-setsocksfirewallproxystate", service, "off"])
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

    private func run(_ path: String, _ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
