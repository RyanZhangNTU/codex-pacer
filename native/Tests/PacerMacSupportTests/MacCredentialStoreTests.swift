import Foundation
import PacerMacSupport
import PacerTestSupport
import Security
import XCTest

final class MacCredentialStoreTests: XCTestCase {
    func testFailedRemovalPersistsAcrossStoresAndBlocksReadsUntilDeletionSucceeds() throws {
        let suite = defaultsSuite()
        let keychain = KeychainFixture()
        let store = try nativeStore(suite, keychain)
        XCTAssertTrue(store.exists)
        keychain.deleteStatus = errSecInteractionNotAllowed
        store.remove()
        let reopened = try nativeStore(suite, keychain)
        XCTAssertNil(reopened.read())
        XCTAssertFalse(reopened.exists)
        XCTAssertEqual(keychain.readCount, 1)
        XCTAssertEqual(keychain.deleteCount, 3)
        XCTAssertTrue(try nativeStore(suite, KeychainFixture(), site: "other").exists)

        keychain.deleteStatus = errSecSuccess
        XCTAssertNil(reopened.read())
        XCTAssertFalse(reopened.exists)
        XCTAssertEqual(keychain.deleteCount, 4)
        XCTAssertEqual(keychain.readCount, 2)
    }

    func testAlreadyMissingItemClearsPendingRemoval() throws {
        let suite = defaultsSuite()
        let keychain = KeychainFixture()
        let store = try nativeStore(suite, keychain)
        keychain.deleteStatus = errSecNotAvailable
        store.remove()
        keychain.deleteStatus = errSecItemNotFound

        XCTAssertFalse(store.exists)
        XCTAssertNil(store.read())
        XCTAssertEqual(keychain.deleteCount, 2)
        XCTAssertEqual(keychain.readCount, 1)
    }

    func testSuccessfulSaveClearsPendingRemovalEvenIfDeletionStillFails() throws {
        let suite = defaultsSuite()
        let keychain = KeychainFixture()
        let store = try nativeStore(suite, keychain)
        keychain.deleteStatus = errSecInteractionNotAllowed
        store.remove()
        keychain.updateStatus = errSecNotAvailable
        let replacement = Data([2])
        XCTAssertFalse(store.save(replacement))
        XCTAssertNil(store.read())

        keychain.updateStatus = errSecSuccess
        keychain.replacement = replacement
        XCTAssertTrue(store.save(replacement))
        let reopened = try nativeStore(suite, keychain)
        XCTAssertTrue(reopened.exists)
        XCTAssertEqual(reopened.read(), replacement)
        XCTAssertEqual(keychain.deleteCount, 2)
    }

    private func defaultsSuite() -> String {
        let name = testDefaultsName("MacCredentialStoreTests")
        addTeardownBlock { removeTestDefaults(name) }
        return name
    }

    private func nativeStore(_ suite: String, _ keychain: KeychainFixture, site: String = "fixture") throws -> MacCredentialStore {
        try .nativeAccount(provider: .deepseek, site: site, defaults: XCTUnwrap(UserDefaults(suiteName: suite)), keychain: keychain.api)
    }

    /// Accessed synchronously by each test and its store.
    private final class KeychainFixture: @unchecked Sendable {
        var deleteStatus = errSecSuccess
        var updateStatus = errSecSuccess
        var replacement = Data()
        private var item: Data? = Data([1])
        private(set) var deleteCount = 0
        private(set) var readCount = 0

        var api: MacCredentialStore.Keychain {
            var keychain = MacCredentialStore.Keychain()
            keychain.copyMatching = { _, result in
                self.readCount += 1
                guard let item = self.item else { return errSecItemNotFound }
                result?.pointee = item as CFData
                return errSecSuccess
            }
            keychain.update = { _, _ in
                if self.updateStatus == errSecSuccess { self.item = self.replacement }
                return self.updateStatus
            }
            keychain.add = { _ in XCTFail("Unexpected Keychain add"); return errSecNotAvailable }
            keychain.delete = { _ in
                self.deleteCount += 1
                if self.deleteStatus == errSecSuccess || self.deleteStatus == errSecItemNotFound { self.item = nil }
                return self.deleteStatus
            }
            return keychain
        }
    }
}
