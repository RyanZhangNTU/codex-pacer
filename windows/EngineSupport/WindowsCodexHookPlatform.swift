import Foundation
import PacerCore
import WinSDK

package struct WindowsCodexHookPlatform: CodexHookPlatform {
    /// The installer target owns the pinned interpreter, wrapped program and batch template.
    package struct Payload: Sendable {
        let python: URL
        let program: Data
        let launcher: @Sendable () throws -> Data

        package init(python: URL, program: Data, launcher: @escaping @Sendable () throws -> Data) {
            self.python = python
            self.program = program
            self.launcher = launcher
        }
    }

    struct PolicyPath: Sendable {
        let value: String
        var expand = false
    }

    private let runtimeRoot: URL
    private let payload: @Sendable () throws -> Payload
    var programData = WindowsEnvironment.value("ProgramData", in: ProcessInfo.processInfo.environment)
    var requirementsPath: @Sendable (DWORD) throws -> PolicyPath? = { try WindowsCodexHookPlatform.readRequirementsPath(flags: $0) }

    package init(runtimeRoot: URL, payload: @escaping @Sendable () throws -> Payload) {
        self.runtimeRoot = runtimeRoot
        self.payload = payload
    }

    package var files: any CodexHookInspectionFiles { WindowsFileSystem() }
    package var paths: CodexHookPathRule { .windows }
    package var storage: any ClaudeHookStorage { WindowsLocalProfileStorage() }
    package var launcher: any CodexHookLauncher { WindowsCodexHookLauncher() }
    package var executables: any ExecutablePlatform { WindowsExecutablePlatform() }
    package func executable(for target: CodexHookTarget) -> URL? {
        WindowsCodexExecutableDiscovery.hookExecutable(customPath: target.customExecutable)
    }
    package func makeClient(home: URL, executable: URL, timeout: TimeInterval) -> CodexClient {
        CodexClient(executable: executable, home: home, timeout: timeout)
    }

    package func prepareForRepair(home: URL) async throws {
        guard let data = await EngineInstallerHooks.run(["--prepare-codex-hook", runtimeRoot.path, home.path], runtimeRoot: runtimeRoot),
              let reply = try? JSONDecoder().decode([String: String].self, from: data), let path = reply["launcher"],
              WindowsCodexHookLauncher.samePath(path, WindowsCodexHookLauncher.launcher(home: home)) else {
            throw CodexHookFailure.Category.unavailable
        }
    }

    package func hostFacts(home: URL) -> CodexHookHostFacts? {
        do {
            let expected = try payload()
            let launcher = try readLocalFile(WindowsCodexHookLauncher.launcher(home: home).path)
            let program = try readLocalFile(CodexHookProgram.script(home: home).path)
            let available = try pythonAvailable(expected.python)
            let usable = try available && launcher != nil && launcher == expected.launcher()
            return .init(launcherSHA256: launcher.map(ClaudeQuotaDecoder.digest), launcherUsable: usable,
                         runtimeAvailable: available, programSHA256: program.map(ClaudeQuotaDecoder.digest),
                         policySnapshot: try policySnapshot(), programCurrent: program == expected.program)
        } catch { return nil }
    }

    private func pythonAvailable(_ expected: URL) throws -> Bool {
        guard let url = try localFileURL(expected.path) else { return false }
        if let python = files.metadata(url) { return python.isRegularFile }
        guard try WindowsFileSystem.attributes(url) == nil else { throw CocoaError(.fileReadUnknown) }
        return false
    }

    private func readLocalFile(_ path: String) throws -> Data? {
        guard let url = try localFileURL(path) else { return nil }
        do { return try files.readRegularFile(url, maximumBytes: CodexHookConfigReader.maximumBytes) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private var standardPolicyPaths: [String] {
        let base = programData.flatMap { $0.isEmpty ? nil : $0 } ?? #"C:\ProgramData"#
        return ["requirements.toml", "config.toml"].map { base + "\\OpenAI\\Codex\\" + $0 }
    }

    func policyFilesForWatching() -> [URL] {
        var paths = standardPolicyPaths
        if let entry = try? requirementsPath(DWORD(RRF_SUBKEY_WOW6464KEY)),
           let path = (entry.expand ? try? Self.expand(entry.value) : entry.value) { paths.append(path) }
        return paths.compactMap { try? localFileURL($0, includingMissingParents: true) }
    }

    private func policySnapshot() throws -> Data {
        var snapshot = Data()
        func append(_ bytes: Data?) {
            snapshot.append(bytes == nil ? 0 : 1)
            var length = UInt64(bytes?.count ?? 0).bigEndian
            withUnsafeBytes(of: &length) { snapshot.append(contentsOf: $0) }
            if let bytes { snapshot.append(bytes) }
        }
        for path in standardPolicyPaths { append(try localPolicyFile(path)) }
        let value = try requirementsPath(DWORD(RRF_SUBKEY_WOW6464KEY))
        append(value.map { Data($0.value.utf8) })
        append(try value.flatMap { entry in
            let path = entry.expand ? try Self.expand(entry.value) : entry.value
            return try localPolicyFile(path)
        })
        return snapshot
    }

    private enum PathError: Error { case nonLocal }

    private func localPolicyFile(_ path: String) throws -> Data? {
        do { return try readLocalFile(path) }
        catch PathError.nonLocal { return nil }
    }

    /// Check each parent from the drive root before opening its child. A drive
    /// letter can be mapped to a share and a directory junction can leave the drive.
    private func localFileURL(_ path: String, includingMissingParents: Bool = false) throws -> URL? {
        var spelling = path.replacingOccurrences(of: "/", with: "\\")
        if spelling.hasPrefix(#"\\?\"#) { spelling.removeFirst(4) }
        guard WindowsURLHandler.localDrivePath(spelling) else { throw PathError.nonLocal }
        let drive = String(spelling.prefix(3))
        switch GetDriveTypeW(Array(drive.utf16) + [0]) {
        case UINT(DRIVE_REMOTE): throw PathError.nonLocal
        case UINT(DRIVE_NO_ROOT_DIR): return nil
        case UINT(DRIVE_UNKNOWN): throw CocoaError(.fileReadUnknown)
        default: break
        }
        // Normalize dot segments lexically, before any filesystem lookup.
        var components: [Substring] = []
        for part in spelling.dropFirst(3).split(separator: "\\") {
            switch part {
            case ".": continue
            case "..": _ = components.popLast()
            default: components.append(part)
            }
        }
        guard let name = components.last, !components.contains(where: { $0.contains(":") }) else {
            throw CocoaError(.fileReadUnknown)
        }
        var parent = URL(fileURLWithPath: drive, isDirectory: true)
        for component in components.dropLast() {
            parent.appendPathComponent(String(component), isDirectory: true)
            guard let attrs = try WindowsFileSystem.attributes(parent) else {
                if includingMissingParents { continue }
                return nil
            }
            guard attrs & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) == DWORD(FILE_ATTRIBUTE_DIRECTORY) else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        return parent.appendingPathComponent(String(name), isDirectory: false)
    }

    private static func expand(_ value: String) throws -> String {
        var buffer = [UInt16](repeating: 0, count: 32768)
        let capacity = DWORD(buffer.count)
        let size = ExpandEnvironmentStringsW(Array(value.utf16) + [0], &buffer, capacity)
        guard size > 0, size <= capacity else { throw CocoaError(.fileReadUnknown) }
        return String(decoding: buffer.prefix(Int(size) - 1), as: UTF16.self)
    }

    private static func readRequirementsPath(flags: DWORD) throws -> PolicyPath? {
        let machine = HKEY(bitPattern: Int(Int32(bitPattern: 0x8000_0002)))
        let key = Array(#"SOFTWARE\Policies\OpenAI\Codex"#.utf16) + [0]
        let name = Array("RequirementsPath".utf16) + [0]
        var buffer = [UInt16](repeating: 0, count: 32768)
        var size = DWORD(buffer.count * 2), type: DWORD = 0
        let status = RegGetValueW(machine, key, name, flags | DWORD(RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND),
                                  &type, &buffer, &size)
        if status == LSTATUS(ERROR_FILE_NOT_FOUND) || status == LSTATUS(ERROR_PATH_NOT_FOUND) { return nil }
        guard status == LSTATUS(ERROR_SUCCESS), size >= 2, size % 2 == 0 else { throw CocoaError(.fileReadUnknown) }
        let units = buffer.prefix(Int(size / 2)).dropLast()
        guard !units.contains(0) else { throw CocoaError(.fileReadUnknown) }
        return PolicyPath(value: String(decoding: units, as: UTF16.self), expand: type == DWORD(REG_EXPAND_SZ))
    }

    package func record(_ failure: CodexHookFailure) {
        struct Line: Encodable {
            let type = "codexHookFailure"
            let stage: CodexHookFailure.Stage
            let category: CodexHookFailure.Category
            let code: CodexHookFailure.Code
            let attempt: Int
            let elapsedMs: Int
        }
        let line = Line(stage: failure.stage, category: failure.category, code: failure.code,
                        attempt: failure.attempt, elapsedMs: failure.elapsedMs)
        guard let bytes = try? JSONEncoder().encode(line) else { return }
        try? FileHandle.standardError.write(contentsOf: bytes + Data([10]))
        if let directory = failureLogDirectory { Self.append(bytes, to: directory) }
    }

    /// Where `record` keeps its lines for a later report: the host's Diagnostics folder.
    var failureLogDirectory: URL? = WindowsCrashReport.diagnosticsDirectory()

    /// One line per failed attempt, newest last, capped so the file never grows past 64 KB.
    /// Lines hold the time and the failure's enum names and numbers only.
    static func append(_ line: Data, to directory: URL, now: Date = Date()) {
        let file = directory.appendingPathComponent("codex-hook-failures.jsonl")
        guard var entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let stamp = ISO8601DateFormatter()
        stamp.timeZone = TimeZone(secondsFromGMT: 0)
        entry["at"] = stamp.string(from: now)
        guard let bytes = try? JSONSerialization.data(withJSONObject: entry, options: .sortedKeys) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var kept = (try? Data(contentsOf: file)) ?? Data()
        kept.append(bytes); kept.append(10)
        let limit = 64 * 1024
        if kept.count > limit {
            let tail = kept.suffix(limit / 2)
            kept = tail.firstIndex(of: 10).map { Data(tail[tail.index(after: $0)...]) } ?? Data()
        }
        try? kept.write(to: file, options: .atomic)
    }
}
