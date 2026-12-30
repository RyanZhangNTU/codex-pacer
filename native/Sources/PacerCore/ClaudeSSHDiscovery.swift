import Foundation
import CryptoKit

/// Reads the host lists managed by Codex and Claude. Route lookup uses `ssh -G`
/// only; discovery never authenticates, reads keys or writes either client's files.
public actor ClaudeSSHDiscovery {
    private struct Configuration: Sendable {
        let id: String
        let name: String
        let host: String
        let port: Int?
        let identity: String?
    }
    private let files = FileSignatureCache<[Configuration]>()
    private struct RouteKey: Hashable { let host: String; let port: Int?; let userHome: String }
    private struct CachedRoute { let route: ClaudeSSHRoute?; let signature: String?; let resolvedAt: TimeInterval }
    private let configurationSignature: SSHConfigurationSignature
    private var networkGeneration: UInt64 = 0

    public func invalidateRoutes() {
        networkGeneration &+= 1
        routes.removeAll()
    }

    private var routes: [RouteKey: CachedRoute] = [:]
    private let resolve: @Sendable (String, Int?) async -> ClaudeSSHRoute?
    private let validDestination: @Sendable (String) -> Bool
    private let validIdentityFile: @Sendable (String) -> Bool
    private let sshConfigFiles: [URL]?
    private let uptime: @Sendable () -> TimeInterval

    public init(uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                resolve: @escaping @Sendable (String, Int?) async -> ClaudeSSHRoute?,
                validDestination: @escaping @Sendable (String) -> Bool,
                validIdentityFile: (@Sendable (String) -> Bool)? = nil, sshConfigFiles: [URL]? = nil,
                pathRules: SSHPathRules = .posix) {
        self.resolve = resolve; self.validDestination = validDestination
        self.validIdentityFile = validIdentityFile ?? { RemoteActivityTarget.validIdentityFile($0) }
        self.sshConfigFiles = sshConfigFiles
        self.uptime = uptime
        configurationSignature = SSHConfigurationSignature(rules: pathRules)
    }

    public func configured(codexHome: URL, claudeHome: URL, userHome: URL, desktopFile: URL? = nil) async -> [RemoteActivityTarget] {
        return SSHHostMonitoring().monitored(await discovered(codexHome: codexHome, claudeHome: claudeHome, userHome: userHome, desktopFile: desktopFile))
    }

    public func discovered(codexHome: URL, claudeHome: URL, userHome: URL, desktopFile: URL? = nil) async -> [RemoteActivityTarget] {
        let codex = RemoteActivityTarget.claudeCodexTargets(home: codexHome)
        let desktopFile = desktopFile ?? userHome.appendingPathComponent("Library/Application Support/Claude/ssh_configs.json")
        let settingsFile = claudeHome.appendingPathComponent("settings.json")
        let desktop = configurations(desktopFile, field: "configs")
        let settings = configurations(settingsFile, field: "sshConfigs")
        // Claude's user settings override a Desktop entry with the same ID.
        let overridden = Set(settings.map(\.id))
        let saved = (settings + desktop.filter { !overridden.contains($0.id) }).prefix(32)
        guard !codex.isEmpty || !saved.isEmpty else { return [] }
        let signature = sshSignature(userHome: userHome)
        var result: [RemoteActivityTarget] = [], keys: [String: Int] = [:]
        for var target in codex {
            let (key, route) = await routeKey(host: target.effectiveSSHHost, port: target.sshPort, userHome: userHome, signature: signature)
            guard !Task.isCancelled else { return [] }
            target.historyRoute = route
            if keys[key] == nil { keys[key] = result.count; result.append(target) }
        }
        for config in saved {
            let (key, route) = await routeKey(host: config.host, port: config.port, userHome: userHome, signature: signature)
            guard !Task.isCancelled else { return [] }
            if let index = keys[key] {
                // Preserve the existing Codex source identity and its SSH alias.
                // Claude's explicit key still applies to Claude collection.
                if result[index].sshIdentityFile == nil { result[index].sshIdentityFile = config.identity }
                continue
            }
            let simple = config.port == nil && config.identity == nil &&
                config.host.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,128}\z"#, options: .regularExpression) != nil
            let alias = simple ? config.host : "claude-" + digest(key)
            keys[key] = result.count
            result.append(.init(id: "remote-ssh-discovered:" + alias, name: config.name, alias: alias, home: "~/.claude",
                sshDestination: simple ? nil : config.host, sshPort: config.port, sshIdentityFile: config.identity))
            result[result.count - 1].historyRoute = route
        }
        return result
    }

    private func configurations(_ file: URL, field: String) -> [Configuration] {
        files.value(for: file) {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= 2 * 1024 * 1024,
                  let data = try? Data(contentsOf: file), data.count <= 2 * 1024 * 1024,
                  let root = try? JSONFieldView.document(data),
                  let rows = try? root.fields([field])[field]?.elements(maximumCount: 256) else { return [] }
            return rows.prefix(64).compactMap { row in
                guard let fields = try? row.fields(["id", "name", "sshHost", "sshPort", "sshIdentityFile"]),
                      let host = fields["sshHost"]?.string(), validDestination(host) else { return nil }
                let port: Int?
                if let value = fields["sshPort"], !value.isNull {
                    guard let number = value.integer(), (1...65535).contains(number) else { return nil }
                    port = number
                } else { port = nil }
                let identity: String?
                if let value = fields["sshIdentityFile"], !value.isNull {
                    guard let path = value.string(), validIdentityFile(path) else { return nil }
                    identity = path
                } else { identity = nil }
                let id = fields["id"]?.string() ?? host + ":" + String(port ?? 22)
                guard id.utf8.count <= 256 else { return nil }
                let name = fields["name"]?.string().flatMap { value -> String? in
                    let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    return !name.isEmpty && name.utf8.count <= 256 &&
                        !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } ? name : nil
                } ?? host
                return Configuration(id: id, name: name, host: host, port: port, identity: identity)
            }
        }
    }

    private func routeKey(host: String, port: Int?, userHome: URL, signature: String?) async -> (String, String?) {
        let key = RouteKey(host: host, port: port, userHome: userHome.path)
        let generation = networkGeneration
        let route: ClaudeSSHRoute?
        if let cached = routes[key], cached.signature == signature,
           signature != nil || uptime() - cached.resolvedAt < 300 {
            route = cached.route
        } else {
            route = await resolve(host, port)
            guard !Task.isCancelled else { return ("", nil) }
            if generation == networkGeneration {
                if routes.count >= 512 { routes.removeAll() }
                routes[key] = .init(route: route, signature: signature, resolvedAt: uptime())
            }
        }
        if let route {
            let key = [route.hostname, route.user, String(route.port)].joined(separator: "\u{0}")
            return (key, digest(key))
        }
        // A safe saved host still appears as retrying if its SSH config is broken.
        return ([host, String(port ?? 22)].joined(separator: "\u{0}"), nil)
    }
    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    /// Uses the same canonical route keys while retaining Codex's remote home.
    /// An SSH config alias and a host added in Desktop can reach the same
    /// account; the first entry keeps the helper and lists the others.
    public func configuredCodex(home: URL, userHome: URL) async -> [RemoteActivityTarget] {
        let targets = RemoteActivityTarget.configured(home: home)
        guard !targets.isEmpty else { return [] }
        let signature = sshSignature(userHome: userHome)
        var keys: [String: Int] = [:], result: [RemoteActivityTarget] = []
        for var target in targets {
            let (key, route) = await routeKey(host: target.effectiveSSHHost, port: target.sshPort, userHome: userHome, signature: signature)
            guard !Task.isCancelled else { return [] }
            if let index = keys[key] { result[index].sameMachineIDs.append(target.id); continue }
            target.historyRoute = route
            keys[key] = result.count; result.append(target)
        }
        return result
    }
    private func sshSignature(userHome: URL) -> String? {
        configurationSignature.signature(roots: sshConfigFiles ?? [userHome.appendingPathComponent(".ssh/config"),
            URL(fileURLWithPath: "/etc/ssh/ssh_config")], userHome: userHome)
    }
}
