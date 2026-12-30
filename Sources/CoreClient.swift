import Darwin
import Foundation

struct ProxyGroupInfo: Sendable {
    let name: String
    let type: String
    let now: String
    let all: [String]
}

struct CoreSnapshot: Sendable {
    var mode: String = "unknown"
    var mixedPort: Int = 7890
    var activeConnections: Int = 0
    var groups: [ProxyGroupInfo] = []
    var coreReachable: Bool = false
}

actor CoreClient {
    private let session: URLSession
    private var baseURL: URL?
    private var secret: String

    init(controllerAddress: String, secret: String) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 5.0
        config.httpMaximumConnectionsPerHost = 4
        self.session = URLSession(configuration: config)
        self.baseURL = Self.makeBaseURL(from: controllerAddress)
        self.secret = secret
    }

    func updateEndpoint(controllerAddress: String, secret: String) {
        self.baseURL = Self.makeBaseURL(from: controllerAddress)
        self.secret = secret
    }

    func fetchSnapshot() async -> CoreSnapshot {
        var snap = CoreSnapshot()

        async let cfgReq = fetchJSON(path: "/configs")
        async let proxiesReq = fetchJSON(path: "/proxies")
        async let connsReq = fetchJSON(path: "/connections")

        let (cfg, proxies, conns) = await (cfgReq, proxiesReq, connsReq)

        if let cfg {
            snap.coreReachable = true
            snap.mode = (cfg["mode"] as? String)?.lowercased() ?? "rule"
            if let mp = cfg["mixed-port"] as? Int, mp > 0, mp <= 65535 {
                snap.mixedPort = mp
            }
        }

        if let conns, let list = conns["connections"] as? [[String: Any]] {
            snap.activeConnections = list.count
        }

        if let proxies, let dict = proxies["proxies"] as? [String: [String: Any]] {
            var groups: [ProxyGroupInfo] = []
            for (name, obj) in dict {
                let type = (obj["type"] as? String) ?? ""
                guard let all = obj["all"] as? [String], !all.isEmpty else { continue }
                let now = (obj["now"] as? String) ?? ""
                if type == "Selector" || type == "URLTest" || type == "Fallback" || type == "LoadBalance" {
                    groups.append(ProxyGroupInfo(name: name, type: type, now: now, all: all))
                }
            }
            groups.sort { lhs, rhs in
                if lhs.name == "GLOBAL" { return false }
                if rhs.name == "GLOBAL" { return true }
                if lhs.type != rhs.type { return lhs.type == "Selector" }
                return lhs.name < rhs.name
            }
            snap.groups = groups
        }

        return snap
    }

    func setMode(_ mode: String) async -> Bool {
        guard let body = try? JSONSerialization.data(withJSONObject: ["mode": mode]) else { return false }
        return await send(path: "/configs", method: "PATCH", body: body)
    }

    func selectProxy(group: String, name: String) async -> Bool {
        guard let encoded = group.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let body = try? JSONSerialization.data(withJSONObject: ["name": name]) else {
            return false
        }
        return await send(path: "/proxies/\(encoded)", method: "PUT", body: body)
    }

    func flushDNS() async -> Bool {
        await send(path: "/cache/dns/flush", method: "POST")
    }

    func flushFakeIP() async -> Bool {
        await send(path: "/cache/fakeip/flush", method: "POST")
    }

    func closeAllConnections() async -> Bool {
        await send(path: "/connections", method: "DELETE")
    }

    private func makeRequest(path: String, method: String = "GET", body: Data? = nil) -> URLRequest? {
        guard let baseURL,
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = path
        guard let url = components.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if !secret.isEmpty {
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func fetchJSON(path: String) async -> [String: Any]? {
        guard let req = makeRequest(path: path) else { return nil }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func send(path: String, method: String, body: Data? = nil) async -> Bool {
        guard let req = makeRequest(path: path, method: method, body: body) else { return false }
        do {
            let (_, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    private static func makeBaseURL(from controllerAddress: String) -> URL? {
        let trimmed = controllerAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        return URL(string: "http://\(trimmed)")
    }

    /// Reads exact `ri_phys_footprint` matching macOS `footprint` with zero subprocess overhead.
    nonisolated static func physFootprintMB(pid: pid_t) -> Double {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rptr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rptr)
            }
        }
        guard rc == 0 else { return 0 }
        return Double(info.ri_phys_footprint) / 1024.0 / 1024.0
    }
}
