import Darwin
import Foundation

struct ProxyGroupInfo {
    let name: String
    let type: String
    let now: String
    let all: [String]
}

struct CoreSnapshot {
    var mode: String = "unknown"
    var mixedPort: Int = 7890
    var activeConnections: Int = 0
    var groups: [ProxyGroupInfo] = []
    var coreReachable: Bool = false
    var coreFootprintMB: Double = 0
    var barFootprintMB: Double = 0
}

final class CoreClient {
    private let session: URLSession
    private var baseURL: URL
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
        self.baseURL = URL(string: "http://\(controllerAddress)")!
        self.secret = secret
    }

    func updateEndpoint(controllerAddress: String, secret: String) {
        if let url = URL(string: "http://\(controllerAddress)") {
            self.baseURL = url
        }
        self.secret = secret
    }

    private func makeRequest(path: String, method: String = "GET", body: Data? = nil, query: [URLQueryItem]? = nil) -> URLRequest {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = path
        components.queryItems = query
        var req = URLRequest(url: components.url!)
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

    func fetchSnapshot(corePID: pid_t?) async -> CoreSnapshot {
        var snap = CoreSnapshot()
        snap.barFootprintMB = Self.physFootprintMB(pid: getpid())
        if let corePID, corePID > 0 {
            snap.coreFootprintMB = Self.physFootprintMB(pid: corePID)
        }

        async let cfgReq = fetchJSON(path: "/configs")
        async let proxiesReq = fetchJSON(path: "/proxies")
        async let connsReq = fetchJSON(path: "/connections")

        let (cfg, proxies, conns) = await (cfgReq, proxiesReq, connsReq)

        if let cfg {
            snap.coreReachable = true
            snap.mode = (cfg["mode"] as? String)?.lowercased() ?? "rule"
            if let mp = cfg["mixed-port"] as? Int, mp > 0 {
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

    func testDelay(name: String, url: String = "https://www.gstatic.com/generate_204", timeoutMs: Int = 5000) async -> Int? {
        guard let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        let json = await fetchJSON(
            path: "/proxies/\(encoded)/delay",
            query: [
                URLQueryItem(name: "url", value: url),
                URLQueryItem(name: "timeout", value: String(timeoutMs)),
            ]
        )
        return json?["delay"] as? Int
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

    private func fetchJSON(path: String, query: [URLQueryItem]? = nil) async -> [String: Any]? {
        let req = makeRequest(path: path, query: query)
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
        let req = makeRequest(path: path, method: method, body: body)
        do {
            let (_, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    /// Reads exact `ri_phys_footprint` matching macOS `footprint` with zero subprocess overhead.
    static func physFootprintMB(pid: pid_t) -> Double {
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
