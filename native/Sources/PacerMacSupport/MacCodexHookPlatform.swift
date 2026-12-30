import CoreFoundation
import Darwin
import Foundation
import os
import PacerCore

public struct MacCodexHookPlatform: CodexHookPlatform {
    package typealias ExecutableSelectionObserver = @Sendable (CodexHookTarget, URL?) -> Void

    private static let log = Logger(subsystem: "com.codexpacer.app", category: "CodexHooks")
    private static let maximumInputBytes = 4 * 1024 * 1024
    private let fileSystem = MacFileSystem()
    private let didSelectExecutable: ExecutableSelectionObserver?
    public let launcher: any CodexHookLauncher
    public let paths: CodexHookPathRule = .macOS
    public let storage: any ClaudeHookStorage = MacClaudeHookStorage()
    public let executables: any ExecutablePlatform = MacExecutablePlatform()
    public var files: any CodexHookInspectionFiles { fileSystem }

    public init(launcher: MacCodexHookLauncher = .init()) {
        self.init(launcher: launcher, didSelectExecutable: nil)
    }

    package init(launcher: MacCodexHookLauncher, didSelectExecutable: ExecutableSelectionObserver?) {
        self.launcher = launcher
        self.didSelectExecutable = didSelectExecutable
    }

    public func executable(for target: CodexHookTarget) -> URL? {
        let executable = MacCodexHookSetup.discover(customExecutable: target.customExecutable).selected?.url
        didSelectExecutable?(target, executable)
        return executable
    }

    public func makeClient(home: URL, executable: URL, timeout: TimeInterval) -> CodexClient {
        CodexClient(executable: executable, home: home, timeout: timeout)
    }

    public func hostFacts(home: URL) -> CodexHookHostFacts? {
        let launcherURL = CodexHookProgram.launcher(home: home)
        let bin = launcherURL.deletingLastPathComponent()
        let pacer = bin.deletingLastPathComponent()
        do {
            try checkDirectory(pacer)
            try checkDirectory(bin)
            let launcher = try installationFile(launcherURL)
            let program = try installationFile(CodexHookProgram.script(home: home))
            return .init(launcherSHA256: launcher?.digest, launcherUsable: launcher.map { $0.mode & S_IXUSR != 0 } ?? false,
                         runtimeAvailable: runtimeAvailable, programSHA256: program?.digest, policySnapshot: try policySnapshot(),
                         programCurrent: program?.digest == CodexHookProgram.source.map(ClaudeQuotaDecoder.digest))
        } catch {
            return nil
        }
    }

    public func record(_ failure: CodexHookFailure) {
        Self.log.error("stage=\(failure.stage.rawValue, privacy: .public) category=\(failure.category.rawValue, privacy: .public) code=\(failure.code.rawValue, privacy: .public) attempt=\(failure.attempt, privacy: .public)")
    }

    private var runtimeAvailable: Bool {
        // The launcher uses the shell's PATH lookup. Inspect candidates without
        // running the interpreter or relying on the hook's working directory.
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return path.split(separator: ":").filter { $0.hasPrefix("/") }.contains { directory in
            executables.isExecutableFile(URL(fileURLWithPath: String(directory)).appendingPathComponent("python3"))
        }
    }

    private func checkDirectory(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadUnknown) }
        } else if errno != ENOENT {
            throw CocoaError(.fileReadUnknown)
        }
    }

    private func installationFile(_ url: URL) throws -> (digest: String, mode: mode_t)? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        let data = try fileSystem.readRegularFile(url, maximumBytes: Self.maximumInputBytes)
        return (ClaudeQuotaDecoder.digest(data), info.st_mode)
    }

    private static let policyDirectory = URL(fileURLWithPath: "/etc/codex", isDirectory: true)
    package static let policyFiles = ["requirements.toml", "managed_config.toml", "config.toml"]
        .map { policyDirectory.appendingPathComponent($0) }

    private func policySnapshot() throws -> Data {
        try checkDirectory(Self.policyDirectory)
        var snapshot = Data()
        func append(_ bytes: Data?) {
            snapshot.append(bytes == nil ? 0 : 1)
            var length = UInt64(bytes?.count ?? 0).bigEndian
            withUnsafeBytes(of: &length) { snapshot.append(contentsOf: $0) }
            if let bytes { snapshot.append(bytes) }
        }
        for file in Self.policyFiles {
            do {
                append(try fileSystem.readRegularFile(file, maximumBytes: Self.maximumInputBytes))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                append(nil)
            }
        }
        let domain = "com.openai.codex" as CFString
        for key in ["config_toml_base64", "requirements_toml_base64"] {
            guard CFPreferencesAppValueIsForced(key as CFString, domain) else { append(nil); continue }
            guard let value = CFPreferencesCopyAppValue(key as CFString, domain) as? String else { throw CocoaError(.fileReadUnknown) }
            guard value.utf8.count <= Self.maximumInputBytes else { throw CocoaError(.fileReadTooLarge) }
            append(Data(value.utf8))
        }
        return snapshot
    }
}
