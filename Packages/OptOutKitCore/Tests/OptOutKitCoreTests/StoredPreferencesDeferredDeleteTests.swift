import CryptoKit
import XCTest
@testable import OptOutKitCore

final class StoredPreferencesDeferredDeleteTests: XCTestCase {
    private var url: URL!

    override func setUp() { url = FileManager.default.temporaryDirectory.appendingPathComponent("ook-prefs-del-\(UUID()).sqlite") }
    override func tearDown() {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try? FileManager.default.removeItem(at: url)
    }

    func testAPreferenceRemovedWhileLockedIsDeletedFromTheDatabaseAtReload() throws {
        let initial = StoredPreferences(database: UserDatabase(url: url))
        initial.set("old", forKey: "removedKey")
        initial.set("keep", forKey: "keptKey")

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        let locked = StoredPreferences(database: UserDatabase(url: url))
        locked.removeObject(forKey: "removedKey")
        XCTAssertNil(locked.string(forKey: "removedKey"))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        locked.reload()
        XCTAssertNil(locked.string(forKey: "removedKey"))
        XCTAssertEqual(locked.string(forKey: "keptKey"), "keep")

        let reopened = StoredPreferences(database: UserDatabase(url: url))
        XCTAssertNil(reopened.string(forKey: "removedKey"), "deferred delete must persist in SQLite after unlock")
        XCTAssertEqual(reopened.string(forKey: "keptKey"), "keep")
    }

    func testEvidenceStoreReadsKeyOncePerSaveAndLoad() throws {
        final class CountingKey: KeyProviding {
            private let secret = SealedStore.newKey()
            var calls = 0
            func key() throws -> SymmetricKey { calls += 1; return secret }
        }
        let keys = CountingKey()
        let store = EvidenceStore(database: UserDatabase(url: url), keys: keys)
        let person = UUID()
        let payload = Data("jpeg-bytes".utf8)

        try store.save(payload, person: person, site: "example.com")
        XCTAssertEqual(keys.calls, 1)

        XCTAssertEqual(store.load(person: person, site: "example.com"), payload)
        XCTAssertEqual(keys.calls, 2)
    }
}
