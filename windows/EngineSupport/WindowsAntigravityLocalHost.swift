import CWindowsSupport
import Foundation
import PacerCore
import WinSDK

struct WindowsAntigravityLocalHost: AntigravityLocalHost {
    let maximumHubDirectoryEntries = 4096
    var hubCandidateLimit: AntigravityHubCandidateLimit { .newest(32) }
    var server: @Sendable () -> URL? = {
        WindowsAntigravityInstallation.shared.resolve()?.deletingLastPathComponent()
            .appendingPathComponent(WindowsAntigravityInstallation.serverPath)
    }

    static func ownedHub(_ hub: URL) -> Bool {
        let handle = CreateFileW(WindowsFiles.wide(hub), DWORD(READ_CONTROL | FILE_READ_ATTRIBUTES),
            DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil, DWORD(OPEN_EXISTING),
            DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil)
        guard handle != INVALID_HANDLE_VALUE else { return false }
        defer { CloseHandle(handle) }
        var info = BY_HANDLE_FILE_INFORMATION(), owner: PSID?, descriptor: PSECURITY_DESCRIPTOR?
        guard GetFileType(handle) == FILE_TYPE_DISK, GetFileInformationByHandle(handle, &info),
              info.nNumberOfLinks == 1, info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) == 0,
              GetSecurityInfo(handle, SE_FILE_OBJECT, DWORD(OWNER_SECURITY_INFORMATION), &owner, nil, nil, nil, &descriptor) == ERROR_SUCCESS
        else { return false }
        defer { if let descriptor { _ = LocalFree(descriptor) } }
        guard let owner else { return false }
        // As for other profile files: the current user, or Administrators only
        // while Pacer itself runs elevated, which is how an elevated process
        // owns the files it creates.
        return (try? WindowsLocalProfileOwner.validate(owner)) != nil
    }

    func hubChangeTime(_ hub: URL) -> UInt64? {
        let file = CreateFileW(WindowsFiles.wide(hub), DWORD(FILE_READ_ATTRIBUTES),
            DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil, DWORD(OPEN_EXISTING),
            DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil)
        guard file != INVALID_HANDLE_VALUE else { return nil }
        defer { CloseHandle(file) }
        var info = FILE_BASIC_INFO()
        guard GetFileInformationByHandleEx(file, FileBasicInfo, &info, DWORD(MemoryLayout<FILE_BASIC_INFO>.size)) else { return nil }
        return UInt64(bitPattern: info.ChangeTime.QuadPart)
    }

    func processIdentity(pid: Int32) -> String? {
        guard pid > 1, let process = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid)) else { return nil }
        defer { CloseHandle(process) }
        var creation = FILETIME(), exit = FILETIME(), kernel = FILETIME(), user = FILETIME()
        guard GetProcessTimes(process, &creation, &exit, &kernel, &user) else { return nil }
        let started = UInt64(creation.dwHighDateTime) << 32 | UInt64(creation.dwLowDateTime)
        return "\(pid):\(started)"
    }

    func serverIdentity(hub: URL, pid: Int32, httpPort: UInt16) -> String? {
        guard pid > 1, httpPort != 0, Self.ownedHub(hub) else { return nil }
        var process = pacer_process_identity()
        var image = [UInt16](repeating: 0, count: 32768)
        let id = UInt32(pid)
        guard pacer_process_image(id, 0, &process, &image, image.count) != 0, let expected = server() else { return nil }
        let actual = URL(fileURLWithPath: String(decoding: image.prefix { $0 != 0 }, as: UTF16.self))
        let actualPath = Array(WindowsCodexExecutableDiscovery.path(actual.standardizedFileURL).utf16) + [0]
        let serverPath = Array(WindowsCodexExecutableDiscovery.path(expected.standardizedFileURL).utf16) + [0]
        guard CompareStringOrdinal(actualPath, -1, serverPath, -1, true) == CSTR_EQUAL,
              pacer_loopback_listener(id, httpPort) != 0, pacer_process_alive(id, process.started) != 0 else { return nil }
        return "\(pid):\(process.started)"
    }

    func post(_ request: AntigravityLocalRequest) async throws -> (Int, Data) {
        do {
            return try await WindowsLoopbackHTTP.request(port: request.port, path: request.path, headers: request.headers,
                body: request.body, maximumBytes: request.maximumBytes)
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            throw AntigravityLocalClient.Failure.oversized
        }
    }
}
