import Security
import WebKit
import XCTest

@testable import IPBrowser

@MainActor
final class ProfileCopyTests: XCTestCase {
    private func cookies(_ store: WKHTTPCookieStore) async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
    }

    func testCopiesSurviveReloadAndUpdatingOrDeletingOneKeepsTheOther() throws {
        let service = "app.ipbrowser.copy-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: service)!
        defer { defaults.removePersistentDomain(forName: service) }
        let store = ProfileStore(service: service, defaults: defaults)
        let original = try store.upsert(ServerProfile(name: "KZ", links: ["hy2://test.invalid"], exitIPv4: "203.0.113.1", origin: .imported))
        let copy = try store.duplicate(original.id)
        let third = try store.duplicate(original.id)
        XCTAssertNotEqual(copy.name, third.name)
        let reloaded = ProfileStore(service: service, defaults: defaults)
        XCTAssertEqual(Set(reloaded.profiles.map(\.id)), [original.id, copy.id, third.id])
        reloaded.activeID = copy.id
        let updated = try reloaded.upsert(ServerProfile(name: "import", links: ["hy2://device2:secret@test.invalid"], exitIPv4: original.exitIPv4, origin: .imported))
        XCTAssertEqual(updated.id, copy.id, "an imported replacement for the same server updates the active copy only")
        XCTAssertEqual(reloaded.profiles.first { $0.id == original.id }?.links, original.links)
        try reloaded.remove(copy.id)
        let afterRemoval = ProfileStore(service: service, defaults: defaults)
        XCTAssertEqual(Set(afterRemoval.profiles.map(\.id)), [original.id, third.id])
        for p in afterRemoval.profiles { try afterRemoval.remove(p.id) }
    }

    func testDifferentEndpointsWithSameExitDoNotMergeOrInheritManagement() throws {
        let service = "app.ipbrowser.nat-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: service)!
        defer { defaults.removePersistentDomain(forName: service) }
        let store = ProfileStore(service: service, defaults: defaults)
        var serverA = ServerProfile(
            name: "Server A", links: ["hy2://dev1:pass@203.0.113.10:443/?obfs=salamander&obfs-password=x#HOP"],
            exitIPv4: "198.51.100.1", origin: .installed)
        serverA.management = .init(
            host: "203.0.113.10", port: 22, user: "root", hostKey: "ssh-ed25519 AAA", privateKeyPEM: "pem",
            device: "dev1")
        let storedA = try store.upsert(serverA)

        let serverB = ServerProfile(
            name: "Server B", links: ["hy2://dev2:pass@203.0.113.20:443/?obfs=salamander&obfs-password=y#HOP"],
            exitIPv4: "198.51.100.1", origin: .imported)
        XCTAssertNil(store.existing(for: serverB), "distinct dial endpoints behind a shared NAT exit must not merge")
        let storedB = try store.upsert(serverB)
        XCTAssertNotEqual(storedA.id, storedB.id)
        XCTAssertNil(storedB.management)

        // Even an explicit target update to a different dial host must strip stale management credentials.
        let replaced = try store.upsert(serverB, updating: storedA.id)
        XCTAssertEqual(replaced.id, storedA.id)
        XCTAssertNil(replaced.management, "stale SSH management must never attach to a different dial endpoint")
        for p in store.profiles { try store.remove(p.id) }
    }

    func testCorruptedKeychainFailsClosedWithoutOverwriting() throws {
        let service = "app.ipbrowser.corrupt-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: service)!
        defer {
            defaults.removePersistentDomain(forName: service)
            let q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: "v1", kSecAttrSynchronizable as String: false,
            ]
            SecItemDelete(q as CFDictionary)
        }
        defaults.set(true, forKey: "installMarker")
        let badQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: "v1", kSecAttrSynchronizable as String: false,
            kSecValueData as String: Data("not-valid-json".utf8),
        ]
        XCTAssertEqual(SecItemAdd(badQuery as CFDictionary, nil), errSecSuccess)

        let store = ProfileStore(service: service, defaults: defaults)
        if case .corrupted = store.loadState {
        } else {
            XCTFail("expected corrupted loadState, got \(store.loadState)")
        }
        XCTAssertTrue(store.profiles.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: "profilesSeparate"), "migration flag must not be set on failed load")
        XCTAssertThrowsError(
            try store.upsert(ServerProfile(name: "New", links: ["hy2://a:b@1.2.3.4:443/#HOP"], exitIPv4: "1.2.3.4", origin: .imported)),
            "corrupted Keychain must refuse writes instead of overwriting stored data")
    }

    func testCopyHasFreshPersistentWebKitAndBrowserStorage() async throws {
        var original = ServerProfile(name: "KZ", links: [], exitIPv4: "203.0.113.1", origin: .installed)
        original.storeID = UUID() // covers migrated profiles whose store is not their profile UUID
        let copy = original.isolatedCopy(named: "KZ copy")
        XCTAssertNotEqual(original.id, copy.id)
        XCTAssertNotEqual(original.dataStoreID, copy.dataStoreID)
        XCTAssertNil(copy.management)
        let first = WKWebsiteDataStore(forIdentifier: original.dataStoreID)
        let second = WKWebsiteDataStore(forIdentifier: copy.dataStoreID)
        let cookie = HTTPCookie(properties: [.domain: "isolation.example", .path: "/", .name: "login", .value: "original-session"])!
        await first.httpCookieStore.setCookie(cookie)
        let originalCookies = await cookies(first.httpCookieStore)
        let copyCookies = await cookies(second.httpCookieStore)
        XCTAssertEqual(originalCookies.first { $0.name == "login" }?.value, "original-session")
        XCTAssertFalse(copyCookies.contains { $0.name == "login" })
        let library = BrowserLibrary.of(original.id)
        let url = URL(string: "https://isolation.example/original")!
        library.recordVisit(title: "original", url: url)
        library.saveTabs(.init(urls: [url], selected: 0))
        XCTAssertTrue(BrowserLibrary.of(copy.id).history.isEmpty)
        XCTAssertNil(BrowserLibrary.of(copy.id).savedTabs)
        await second.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        let stillPresent = await cookies(first.httpCookieStore)
        XCTAssertTrue(stillPresent.contains { $0.name == "login" }, "clearing a copy must not sign the original out")
        await first.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        BrowserLibrary.forget(original.id)
        BrowserLibrary.forget(copy.id)
    }
}
