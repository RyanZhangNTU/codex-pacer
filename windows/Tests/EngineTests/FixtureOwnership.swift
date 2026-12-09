import Foundation
import WinSDK
import XCTest
@testable import PacerEngineSupport

extension XCTestCase {
    /// Some credentials Pacer reads must belong to the user, as the apps that
    /// write them leave them. An elevated runner (GitHub's Windows images) makes
    /// Administrators the owner of every file a test creates, so hand a fixture
    /// tree back to the user before reading it.
    func giveToUser(_ root: URL, file: StaticString = #filePath, line: UInt = #line) {
        var token: HANDLE?
        guard OpenProcessToken(GetCurrentProcess(), DWORD(TOKEN_QUERY), &token), let token else {
            return XCTFail("Could not open the process token", file: file, line: line)
        }
        defer { _ = CloseHandle(token) }
        var size: DWORD = 0
        _ = GetTokenInformation(token, TokenUser, nil, 0, &size)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(max(size, 1)), alignment: MemoryLayout<TOKEN_USER>.alignment)
        defer { buffer.deallocate() }
        guard size > 0, GetTokenInformation(token, TokenUser, buffer, size, &size),
              let user = buffer.assumingMemoryBound(to: TOKEN_USER.self).pointee.User.Sid else {
            return XCTFail("Could not read the token user", file: file, line: line)
        }
        let items = [root] + (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
        for item in items {
            var path = WindowsFiles.wide(item)
            XCTAssertEqual(SetNamedSecurityInfoW(&path, SE_FILE_OBJECT, DWORD(OWNER_SECURITY_INFORMATION), user, nil, nil, nil),
                           DWORD(ERROR_SUCCESS), item.lastPathComponent, file: file, line: line)
        }
    }
}
