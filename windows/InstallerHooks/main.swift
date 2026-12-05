import Foundation
import WindowsInstallerSupport

let arguments = Array(CommandLine.arguments.dropFirst())
// A synchronous filesystem/provider call cannot hold a shell hook or uninstall
// helper forever. Hosts also impose their own shorter async request deadlines.
let codexCleanup = ["--check-uninstall-codex-progress", "--uninstall-codex-progress"].contains(arguments.first ?? "")
let deepseekCleanup = ["--check-uninstall-deepseek-progress", "--uninstall-deepseek-progress"].contains(arguments.first ?? "")
let harnessCleanup = ["--check-uninstall-local-harness-progress", "--uninstall-local-harness-progress"].contains(arguments.first ?? "")
DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (codexCleanup ? 20 : 9)) { exit(124) }
var result: Int32 = 2
do {
    if arguments.count == 3, ["--prepare-codex-progress", "--prepare-local-harness-progress"].contains(arguments[0]) {
        let runtime = WindowsCodexProgressRuntime(root: URL(fileURLWithPath: arguments[1], isDirectory: true))
        let home = URL(fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL
        let package = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("Python", isDirectory: true)
        let command = try runtime.prepare(home: home, package: package, stablePath: arguments[0] == "--prepare-local-harness-progress")
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(command) + Data([10]))
        result = 0
    } else if arguments.count == 3, arguments[0] == "--prepare-codex-hook" {
        // The bundled Python, the wrapped hook program and the fixed launcher that
        // Pacer's trusted Codex hook definitions start (WindowsCodexHookRuntime).
        let home = URL(fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL
        let package = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("Python", isDirectory: true)
        let launcher = try WindowsCodexHookRuntime(root: URL(fileURLWithPath: arguments[1], isDirectory: true)).prepare(home: home, package: package)
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(["launcher": launcher.path]) + Data([10]))
        result = 0
    } else if codexCleanup, (3...5).contains(arguments.count) {
        let runtime = WindowsCodexProgressRuntime(root: URL(fileURLWithPath: arguments[1], isDirectory: true))
        let homes = arguments.dropFirst(3).map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        try await runtime.unregister(homes: homes, executable: arguments[2], checkOnly: arguments[0] == "--check-uninstall-codex-progress")
        result = 0
    } else if deepseekCleanup, (2...4).contains(arguments.count) {
        try WindowsDeepSeekProgressCleanup.unregister(homes: arguments.dropFirst().map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL },
            checkOnly: arguments[0] == "--check-uninstall-deepseek-progress")
        result = 0
    } else if harnessCleanup, (4...8).contains(arguments.count) {
        try WindowsLocalHarnessProgressCleanup.unregister(executable: arguments[1], runtimeRoot: arguments[2], fixtureRoot: arguments[3],
            checkOnly: arguments[0] == "--check-uninstall-local-harness-progress",
            configuredKimiHome: arguments.count >= 5 && !arguments[4].isEmpty ? URL(fileURLWithPath: arguments[4], isDirectory: true) : nil,
            configuredZCodeHome: arguments.count >= 6 && !arguments[5].isEmpty ? URL(fileURLWithPath: arguments[5], isDirectory: true) : nil,
            configuredGrokBuildHome: arguments.count >= 7 && !arguments[6].isEmpty ? URL(fileURLWithPath: arguments[6], isDirectory: true) : nil,
            configuredMiniMaxHome: arguments.count >= 8 && !arguments[7].isEmpty ? URL(fileURLWithPath: arguments[7], isDirectory: true) : nil)
        result = 0
    } else if arguments.count == 2, ["--uninstall", "--check-uninstall"].contains(arguments[0]) {
        try WindowsClaudeHookCleanup.uninstall(home: URL(fileURLWithPath: arguments[1], isDirectory: true),
            checkOnly: arguments[0] == "--check-uninstall")
        result = 0
    } else if arguments.count >= 2, ["--uninstall-all", "--check-uninstall-all", "--uninstall-all-continue"].contains(arguments[0]) {
        guard arguments.count <= 18 else { exit(2) }
        let runtime = WindowsClaudeHookRuntime(root: URL(fileURLWithPath: arguments[1], isDirectory: true))
        try runtime.uninstall(homes: arguments.dropFirst(2).map { URL(fileURLWithPath: $0, isDirectory: true) },
            checkOnly: arguments[0] == "--check-uninstall-all", continueAfterFailure: arguments[0] == "--uninstall-all-continue")
        result = 0
    } else if arguments.count == 3, ["--ensure", "--inspect", "--uninstall-home"].contains(arguments[0]) {
        let home = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let runtime = WindowsClaudeHookRuntime(root: URL(fileURLWithPath: arguments[2], isDirectory: true))
        if arguments[0] == "--uninstall-home" {
            try runtime.uninstallHome(home); result = 0
        } else {
            let report: WindowsClaudeHookRuntime.Report
            if arguments[0] == "--inspect" { report = runtime.inspect(home: home) }
            else {
                let source = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("Python", isDirectory: true)
                report = runtime.ensure(home: home, package: source)
            }
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(report) + Data([10]))
            result = report.state == "failed" ? 1 : 0
        }
    }
} catch let failure as WindowsLocalHarnessProgressCleanup.Failure {
    result = failure.exitCode
} catch {
    // No paths, provider settings, account data or record contents in diagnostics.
    let provider = harnessCleanup || arguments.first == "--prepare-local-harness-progress" ? "local Harness" : deepseekCleanup ? "DeepSeek Harness"
        : codexCleanup || ["--prepare-codex-progress", "--prepare-codex-hook"].contains(arguments.first ?? "") ? "Codex" : "Claude"
    FileHandle.standardError.write(Data("Pacer could not safely update \(provider) configuration or its owned runtime.\n".utf8))
    result = 1
}
exit(result)
