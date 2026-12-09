import Darwin
import Foundation

public struct HerdrAgent: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable, Equatable {
        case working, blocked, done, idle, unknown
    }

    public let id: String
    public let terminal: String
    public let app: String?
    public let name: String?
    public let machine: String?
    public let space: String
    public let tab: String
    public let status: Status
    public let title: String?

    public init(id: String, terminal: String, app: String?, name: String?, machine: String?,
                space: String, tab: String, status: Status, title: String? = nil) {
        self.id = id
        self.terminal = terminal
        self.app = app
        self.name = name
        self.machine = machine
        self.space = space
        self.tab = tab
        self.status = status
        self.title = Self.displayText(title)
    }

    public var displayTitle: String {
        let tabName = Self.displayText(tab).flatMap { $0.allSatisfy(\.isNumber) ? nil : $0 }
        return title ?? Self.displayText(name) ?? tabName ?? Self.displayText(space) ?? app ?? "Agent"
    }

    private static func displayText(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(240))
    }
}

public enum HerdrAppError: Error, Sendable, Equatable {
    case mainThreadIO
    case invalidSocketPath
    case connectionFailed
    case writeFailed
    case readFailed
    case timedOut
    case responseTooLarge
    case truncatedResponse
    case invalidResponse
    case focusFailed
}

public enum HerdrSnapshot {
    public static func decode(_ data: Data) throws -> [HerdrAgent] {
        let snapshot: Snapshot
        do {
            snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        } catch {
            throw HerdrAppError.invalidResponse
        }
        return snapshot.spaces.flatMap { space in
            space.tabs.flatMap { tab in
                tab.terminals.compactMap { terminal -> HerdrAgent? in
                    guard let status = terminal.status else { return nil }
                    let components = [space.id, tab.id, terminal.pane, terminal.terminal]
                    let id = components.map { "\($0.utf8.count):\($0)" }.joined()
                    return HerdrAgent(id: id, terminal: terminal.terminal, app: terminal.app,
                                      name: terminal.name, machine: space.machine,
                                      space: space.name, tab: tab.name,
                                      status: HerdrAgent.Status(rawValue: status) ?? .unknown, title: terminal.title)
                }
            }
        }
    }

    private struct Snapshot: Decodable {
        let spaces: [Space]
    }

    private struct Space: Decodable {
        let id: String
        let name: String
        let machine: String?
        let tabs: [Tab]
    }

    private struct Tab: Decodable {
        let id: String
        let name: String
        let terminals: [Terminal]
    }

    private struct Terminal: Decodable {
        let terminal: String
        let pane: String
        let status: String?
        let app: String?
        let name: String?
        let title: String?
    }
}

public enum HerdrAppClient {
    public static func socketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let directory: URL
        if let override = environment["HERDR_APP_HOME"], !override.isEmpty {
            directory = URL(fileURLWithPath: override, isDirectory: true)
        } else if let config = environment["XDG_CONFIG_HOME"], !config.isEmpty {
            directory = URL(fileURLWithPath: config, isDirectory: true).appendingPathComponent("herdr-app")
        } else {
            directory = home.appendingPathComponent(".config/herdr-app")
        }
        return directory.appendingPathComponent("herdr-app.sock").path
    }

    /// 只定位已有 core 的 socket，不启动或修改 Herdr 的服务。
    public static func coreSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        if let path = environment["HC_SOCKET"], !path.isEmpty { return path }
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home.appendingPathComponent(".local/state")
        return state.appendingPathComponent("herdr-core/default/default.sock").path
    }

    /// 标题来源不可用时保留状态快照，继续使用可读的备用名称。
    public static func read(socketPath: String, coreSocketPath: String? = nil) throws -> [HerdrAgent] {
        let agents = try HerdrSnapshot.decode(readResponse(socketPath: socketPath, request: "{\"ls\":true}\n"))
        guard agents.contains(where: { $0.machine != nil && $0.app == "codex" }),
              let core = coreSocketPath ?? (socketPath == Self.socketPath() ? Self.coreSocketPath() : nil),
              let data = try? readResponse(socketPath: core,
                  request: "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"terminal.list\",\"params\":{}}\n") else { return agents }
        return applyingTerminalTitles(data, to: agents)
    }

    public static func applyingTerminalTitles(_ data: Data, to agents: [HerdrAgent]) -> [HerdrAgent] {
        // 只取匹配终端的标题；命令参数、屏幕内容等字段不进入任务模型。
        guard let response = try? JSONDecoder().decode(CoreResponse.self, from: data), response.id == 1 else { return agents }
        var titles: [String: String] = [:]
        for terminal in response.result.terminals where terminal.status?.app == "codex" {
            if let title = terminal.title { titles[terminal.address] = title }
        }
        return agents.map { agent in
            if agent.title != nil { return agent }
            guard agent.machine != nil, agent.app == "codex", let title = titles[agent.terminal],
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return agent }
            return HerdrAgent(id: agent.id, terminal: agent.terminal, app: agent.app, name: agent.name,
                machine: agent.machine, space: agent.space, tab: agent.tab, status: agent.status, title: title)
        }
    }

    private struct CoreResponse: Decodable {
        let id: Int
        let result: CoreResult
    }
    private struct CoreResult: Decodable { let terminals: [CoreTerminal] }
    private struct CoreTerminal: Decodable {
        let address: String
        let title: String?
        let status: CoreStatus?
    }
    private struct CoreStatus: Decodable { let app: String? }

    /// 只切换已存在的远端 Codex 终端；确认 Herdr 的实际焦点后才算跳转成功。
    public static func focus(terminal: String, socketPath: String) throws {
        try focusTerminal(terminal, socketPath: socketPath) { $0.machine != nil && $0.app == "codex" }
    }

    /// 列表中的本地、远端 Agent 共用定位流程，并核对当前终端仍属于点击的列表项。
    public static func focusAgent(_ agent: HerdrAgent, socketPath: String) throws {
        try focusTerminal(agent.terminal, socketPath: socketPath) { $0.id == agent.id && $0.app == agent.app }
    }

    private static func focusTerminal(_ terminal: String, socketPath: String, matches: (HerdrAgent) -> Bool) throws {
        guard !Thread.isMainThread else { throw HerdrAppError.mainThreadIO }
        guard !terminal.isEmpty, terminal.utf8.count <= 512,
              !terminal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw HerdrAppError.focusFailed }
        try Task.checkCancellation()
        let agents = try HerdrSnapshot.decode(readResponse(socketPath: socketPath, request: "{\"ls\":true}\n"))
        guard agents.contains(where: { $0.terminal == terminal && matches($0) }) else {
            throw HerdrAppError.focusFailed
        }
        let command = try JSONSerialization.data(withJSONObject: ["do": "agent.focus", "args": ["terminal": terminal]])
        try Task.checkCancellation()
        let responseData = try readResponse(socketPath: socketPath, request: String(decoding: command, as: UTF8.self) + "\n")
        guard let response = try? JSONDecoder().decode(FocusResponse.self, from: responseData), response.ok else {
            throw HerdrAppError.focusFailed
        }
        try Task.checkCancellation()
        let statusData = try readResponse(socketPath: socketPath, request: "{\"status\":true}\n")
        guard let status = try? JSONDecoder().decode(FocusStatus.self, from: statusData), status.agent == terminal else {
            throw HerdrAppError.focusFailed
        }
    }

    private struct FocusResponse: Decodable { let ok: Bool }
    private struct FocusStatus: Decodable { let agent: String? }

    private static func readResponse(socketPath: String, request: String) throws -> Data {
        guard !Thread.isMainThread else { throw HerdrAppError.mainThreadIO }
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        var address = sockaddr_un()
        let path = Array(socketPath.utf8)
        guard !path.isEmpty, !path.contains(0), path.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw HerdrAppError.invalidSocketPath
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path + [0])
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HerdrAppError.connectionFailed }
        defer { Darwin.close(fd) }
        var noSignal: Int32 = 1
        guard Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                                socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
              Darwin.fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            throw HerdrAppError.connectionFailed
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS || errno == EINTR else { throw HerdrAppError.connectionFailed }
            try wait(fd, events: Int16(POLLOUT), deadline: deadline, failure: .connectionFailed)
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: socketError))
            guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0,
                  socketError == 0 else { throw HerdrAppError.connectionFailed }
        }

        let request = Array(request.utf8)
        var sent = 0
        while sent < request.count {
            try checkDeadline(deadline)
            let count = request.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: sent), request.count - sent, 0)
            }
            if count > 0 {
                sent += count
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                try wait(fd, events: Int16(POLLOUT), deadline: deadline, failure: .writeFailed)
            } else {
                throw HerdrAppError.writeFailed
            }
        }

        let limit = 2 * 1_024 * 1_024
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            try checkDeadline(deadline)
            let count = buffer.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if count > 0 {
                let chunk = buffer.prefix(count)
                if let newline = chunk.firstIndex(of: 10) {
                    guard response.count + newline <= limit else { throw HerdrAppError.responseTooLarge }
                    response.append(contentsOf: chunk.prefix(newline))
                    try checkDeadline(deadline)
                    return response
                }
                guard response.count + count <= limit else { throw HerdrAppError.responseTooLarge }
                response.append(contentsOf: chunk)
            } else if count == 0 {
                throw HerdrAppError.truncatedResponse
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try wait(fd, events: Int16(POLLIN), deadline: deadline, failure: .readFailed)
            } else {
                throw HerdrAppError.readFailed
            }
        }
    }

    private static func checkDeadline(_ deadline: UInt64) throws {
        guard DispatchTime.now().uptimeNanoseconds < deadline else { throw HerdrAppError.timedOut }
    }

    private static func wait(_ fd: Int32, events: Int16, deadline: UInt64,
                             failure: HerdrAppError) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw HerdrAppError.timedOut }
            let remaining = deadline - now
            let milliseconds = Int32((remaining + 999_999) / 1_000_000)
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = Darwin.poll(&descriptor, 1, milliseconds)
            if result > 0 {
                guard descriptor.revents & Int16(POLLNVAL) == 0 else { throw failure }
                return
            }
            if result == 0 { throw HerdrAppError.timedOut }
            if errno != EINTR { throw failure }
        }
    }
}
