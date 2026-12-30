import Foundation
import Security

struct CoreConfig {
    var mixedPort: Int = 7890
    var controllerAddress: String = "127.0.0.1:9097"
    var secret: String = ""
    var mode: String = "rule"
}

final class ConfigManager {
    static let homeURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/concord-bar", isDirectory: true)
    }()

    static let providersURL: URL = homeURL.appendingPathComponent("providers", isDirectory: true)
    static let configURL: URL = homeURL.appendingPathComponent("config.yaml")
    static let logURL: URL = homeURL.appendingPathComponent("core.log")
    static let flClashConfigURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.follow.clash/config.yaml")
    }()

    static let defaultControllerAddress = "127.0.0.1:9097"

    static func ensureHomeDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: homeURL.path) {
            try fm.createDirectory(
                at: homeURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } else {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: homeURL.path)
        }
    }

    static func hasConfig() -> Bool {
        FileManager.default.fileExists(atPath: configURL.path)
    }

    @discardableResult
    static func syncFromFlClash(preserveSecret: Bool = true) throws -> CoreConfig {
        try ensureHomeDirectory()
        let raw = try String(contentsOf: flClashConfigURL, encoding: .utf8)
        let existingSecret: String? = preserveSecret ? (try? loadConfig().secret) : nil
        let secret = (existingSecret?.isEmpty == false) ? existingSecret! : generateSecret()

        let fm = FileManager.default
        if !fm.fileExists(atPath: providersURL.path) {
            try fm.createDirectory(
                at: providersURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let patched = patchYAML(
            raw,
            controllerAddress: defaultControllerAddress,
            secret: secret,
            optimizeForLowMemory: true,
            relocateProviderPath: { srcPath in
                relocateProviderFile(from: srcPath)
            }
        )
        let data = Data(patched.utf8)
        try data.write(to: configURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        return try loadConfig()
    }

    static func loadConfig() throws -> CoreConfig {
        let raw = try String(contentsOf: configURL, encoding: .utf8)
        var cfg = CoreConfig()
        for line in raw.components(separatedBy: .newlines) {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), !line.hasPrefix("#") else {
                continue
            }
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let value = unquote(String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces))
            switch key {
            case "mixed-port":
                if let p = Int(value), p > 0 { cfg.mixedPort = p }
            case "external-controller":
                if !value.isEmpty { cfg.controllerAddress = value }
            case "secret":
                cfg.secret = value
            case "mode":
                if !value.isEmpty { cfg.mode = value.lowercased() }
            default:
                break
            }
        }
        return cfg
    }

    /// Minimal, deterministic top-level & nested YAML key patcher that preserves node/rule sections verbatim.
    static func patchYAML(
        _ input: String,
        controllerAddress: String,
        secret: String,
        optimizeForLowMemory: Bool,
        relocateProviderPath: ((String) -> String?)? = nil
    ) -> String {
        var topOverrides: [String: String] = [
            "external-controller": "\"\(controllerAddress)\"",
            "secret": "\"\(secret)\"",
            "external-controller-unix": "\"\"",
        ]
        var nestedOverrides: [String: [String: String]] = [:]

        if optimizeForLowMemory {
            topOverrides["find-process-mode"] = "off"
            topOverrides["geo-auto-update"] = "false"
            topOverrides["log-level"] = "warning"
            nestedOverrides["profile"] = ["store-selected": "true"]
            nestedOverrides["dns"] = ["cache-max-size": "1024"]
        }

        let lines = input.components(separatedBy: "\n")
        var out: [String] = []
        var seenTop = Set<String>()
        var seenNested: [String: Set<String>] = [:]
        var currentSection: String?

        for line in lines {
            let isTopLevel = !line.isEmpty
                && !line.hasPrefix(" ")
                && !line.hasPrefix("\t")
                && !line.hasPrefix("#")
                && !line.hasPrefix("-")

            if isTopLevel, let colonIdx = line.firstIndex(of: ":") {
                if let sec = currentSection, let wanted = nestedOverrides[sec] {
                    let already = seenNested[sec] ?? []
                    for (k, v) in wanted.sorted(by: { $0.key < $1.key }) where !already.contains(k) {
                        out.append("  \(k): \(v)")
                    }
                    seenNested[sec] = Set(wanted.keys)
                }

                let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                currentSection = key
                if let replacement = topOverrides[key] {
                    out.append("\(key): \(replacement)")
                    seenTop.insert(key)
                    continue
                }
                out.append(line)
                continue
            }

            if (currentSection == "rule-providers" || currentSection == "proxy-providers"),
               let relocate = relocateProviderPath,
               line.hasPrefix("    "),
               let colonIdx = line.firstIndex(of: ":") {
                let subKey = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                if subKey == "path" {
                    let rawVal = unquote(String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces))
                    if let relative = relocate(rawVal) {
                        out.append("    path: \(relative)")
                        continue
                    }
                }
            }

            if let sec = currentSection,
               let wanted = nestedOverrides[sec],
               line.hasPrefix("  "),
               !line.hasPrefix("   "),
               let colonIdx = line.firstIndex(of: ":") {
                let subKey = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                if let replacement = wanted[subKey] {
                    out.append("  \(subKey): \(replacement)")
                    seenNested[sec, default: []].insert(subKey)
                    continue
                }
            }

            out.append(line)
        }

        if let sec = currentSection, let wanted = nestedOverrides[sec] {
            let already = seenNested[sec] ?? []
            for (k, v) in wanted.sorted(by: { $0.key < $1.key }) where !already.contains(k) {
                out.append("  \(k): \(v)")
            }
        }

        for (k, v) in topOverrides.sorted(by: { $0.key < $1.key }) where !seenTop.contains(k) {
            out.append("\(k): \(v)")
        }

        return out.joined(separator: "\n")
    }

    private static func relocateProviderFile(from path: String) -> String? {
        guard path.hasPrefix("/"), !path.hasPrefix(homeURL.path) else {
            return nil
        }
        let fm = FileManager.default
        let srcURL = URL(fileURLWithPath: path)
        let name = srcURL.lastPathComponent
        guard !name.isEmpty else { return nil }
        let dstURL = providersURL.appendingPathComponent(name)
        if fm.fileExists(atPath: srcURL.path) {
            try? fm.removeItem(at: dstURL)
            try? fm.copyItem(at: srcURL, to: dstURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dstURL.path)
        }
        return "./providers/\(name)"
    }

    private static func unquote(_ s: String) -> String {
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            guard s.count >= 2 else { return "" }
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func generateSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
