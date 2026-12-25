import CryptoKit
import Security
import XCTest

@testable import IPBrowser

/// 1.0.5: profiles apart from servers, subscriptions, «Напрямую», the country most location services give, SSH keys.
@MainActor
final class V2Tests: XCTestCase {
    private func freshStore() -> (ProfileStore, String, UserDefaults) {
        let service = "app.ipbrowser.v2-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: service)!
        defaults.set(true, forKey: "installMarker")
        return (ProfileStore(service: service, defaults: defaults), service, defaults)
    }

    private func clean(_ service: String, _ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: service)
        for account in ["v1", "v2"] {
            let q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false,
            ]
            SecItemDelete(q as CFDictionary)
        }
    }

    func testMissingServerKeepsTheBindingAndNeverBecomesDirect() throws {
        var library = ProfileStore.Library()
        let missing = UUID(), protectedID = UUID(), directID = UUID()
        library.profiles = [
            .init(id: protectedID, name: "Protected", server: missing, created: Date()),
            .init(id: directID, name: "Direct", server: nil, created: Date()),
        ]
        let service = "app.ipbrowser.v2-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: service)!
        defer { clean(service, defaults) }
        defaults.set(true, forKey: "installMarker")
        defaults.set(true, forKey: "profilesSeparate")
        defaults.set(protectedID.uuidString, forKey: "activeProfile")
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: "v2", kSecAttrSynchronizable as String: false,
            kSecValueData as String: try JSONEncoder().encode(library),
        ]
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        let store = ProfileStore(service: service, defaults: defaults)
        let selected = try XCTUnwrap(store.active)
        XCTAssertEqual(selected.id, protectedID)
        XCTAssertEqual(store.directProfile?.id, directID)
        XCTAssertFalse(selected.isDirect)
        XCTAssertEqual(selected.serverID, missing)
        XCTAssertTrue(selected.links.isEmpty)
    }

    func testVersion1ProfilesMoveTheirServerOutOnce() throws {
        let service = "app.ipbrowser.v1-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: service)!
        defer { clean(service, defaults) }
        defaults.set(true, forKey: "installMarker")
        defaults.set(true, forKey: "profilesSeparate")
        var a = ServerProfile(name: "Example", links: ["hy2://a:b@203.0.113.87:443/#HOP"], exitIPv4: "203.0.113.87", origin: .installed)
        a.management = .init(host: "203.0.113.87", port: 22, user: "root", hostKey: "ssh-ed25519 AAA", privateKeyPEM: "k", device: "d1")
        a.storeID = UUID()
        let b = ServerProfile(name: "LV", links: ["vless://u@203.0.113.9:443?security=reality&type=tcp#R"], exitIPv4: "203.0.113.9", origin: .imported)
        let v1: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: "v1", kSecAttrSynchronizable as String: false,
            kSecValueData as String: try JSONEncoder().encode([a, b]),
        ]
        XCTAssertEqual(SecItemAdd(v1 as CFDictionary, nil), errSecSuccess)
        defaults.set(a.id.uuidString, forKey: "activeProfile")

        let store = ProfileStore(service: service, defaults: defaults)
        XCTAssertEqual(store.loadState, .loaded)
        let moved = store.profiles.filter { !$0.isDirect }
        XCTAssertEqual(moved.map(\.id), [a.id, b.id], "the profiles keep their ids (their website data)")
        XCTAssertEqual(moved.map(\.serverID), [a.id, b.id], "each server moves out under its profile's id")
        XCTAssertEqual(moved[0].management, a.management)
        XCTAssertEqual(moved[0].dataStoreID, a.storeID)
        XCTAssertEqual(moved[0].links, a.links)
        XCTAssertEqual(store.profiles.filter(\.isDirect).count, 1)
        XCTAssertEqual(store.active?.id, a.id)
        var read: [String: Any] = v1
        read.removeValue(forKey: kSecValueData as String)
        XCTAssertEqual(SecItemCopyMatching(read as CFDictionary, nil), errSecItemNotFound, "the old item goes")
        let again = ProfileStore(service: service, defaults: defaults)
        XCTAssertEqual(again.profiles.map(\.id), store.profiles.map(\.id), "moved once: the same library after a restart")
    }

    func testSubscriptionRefreshKeepsServersInUseAndNumbersNames() throws {
        let (store, service, defaults) = freshStore()
        defer { clean(service, defaults) }
        let fi = ProfileStore.Choice(name: "FI-1", host: "fi.example", links: ["hy2://x@fi.example:443#HOP"], doors: ["HOP"])
        let lv = ProfileStore.Choice(name: "LV-2", host: "lv.example", links: ["vless://x@lv.example:443?security=reality#R"], doors: ["REALITY"])
        let source = try store.setSource(nil, name: "family", url: "https://sub.example/a", hours: 12, servers: [fi, lv])
        XCTAssertEqual(store.servers(of: source.id).map(\.name), ["FI-1", "LV-2"])
        XCTAssertEqual(store.servers(of: source.id).map(\.doorNames), [["HOP"], ["REALITY"]])
        let fiServer = store.servers(of: source.id)[0]
        let p = try store.newProfile(named: fiServer.name, server: fiServer.id)
        XCTAssertEqual(p.serverName, "FI-1")
        // The owner drops both: the one a profile uses stays (marked), the other goes.
        let refreshed = try store.setSource(source.id, name: "renamed by owner", url: source.url, hours: 6, servers: [])
        XCTAssertEqual(refreshed.name, "family", "a refresh keeps the name the person sees")
        XCTAssertEqual(store.servers(of: source.id).map(\.name), ["FI-1"])
        XCTAssertEqual(store.servers(of: source.id).first?.gone, true)
        // It comes back with the same host and name: the same server (its proven exit stays).
        _ = try store.setSource(source.id, name: "family", url: source.url, hours: 6, servers: [fi])
        XCTAssertEqual(store.servers(of: source.id).first?.id, fiServer.id)
        XCTAssertNil(store.servers(of: source.id).first?.gone)
        let second = try store.setSource(nil, name: "family", url: "https://sub.example/b", hours: 12, servers: [lv])
        XCTAssertEqual(second.name, "family 2")
        try store.removeSource(source.id)
        XCTAssertEqual(store.profiles.first { $0.id == p.id }?.serverID, fiServer.id, "a profile keeps its chosen server")
    }

    func testChangingServerKeepsTheProfileAndFollowsAServerName() throws {
        let (store, service, defaults) = freshStore()
        defer { clean(service, defaults) }
        let own = try store.upsert(ServerProfile(name: "Example", links: ["hy2://a@203.0.113.87:443#HOP"], exitIPv4: "203.0.113.87", origin: .installed))
        let src = try store.setSource(nil, name: "s", url: "https://sub.example", hours: 12, servers: [
            .init(name: "FI-1", host: "fi.example", links: ["hy2://x@fi.example:443#HOP"], doors: ["HOP"]),
        ])
        let fi = store.servers(of: src.id)[0]
        let moved = try store.assign(own.id, server: fi.id)
        XCTAssertEqual(moved.id, own.id)
        XCTAssertEqual(moved.dataStoreID, own.dataStoreID, "website data, tabs and favourites stay")
        XCTAssertEqual(moved.name, "FI-1", "a profile called after its server takes the new server's name")
        XCTAssertEqual(moved.links, fi.links)
        XCTAssertNil(moved.exitIPv4, "a subscription's server proves its exit first")
        XCTAssertEqual(store.servers.count, 2, "the old server stays in «Мои серверы»")
        try store.upsert({ var p = moved; p.name = "Работа"; return p }(), updating: moved.id)
        let back = try store.assign(own.id, server: own.serverID!)
        XCTAssertEqual(back.name, "Работа", "a name the person gave stays")
        XCTAssertThrowsError(try store.assign(store.directProfile!.id, server: fi.id), "«Напрямую» has no server")
    }

    func testCountryIsWhatMostServicesSayAndGoogleIsShownApart() {
        func a(_ s: String, _ c: String, _ z: String? = nil) -> Region.Answer { .init(source: s, country: c, zone: z) }
        let helsinki = Region.decide([
            a("ipinfo", "FI", "Europe/Helsinki"), a("ipwho.is", "FI", "Europe/Helsinki"), a("MaxMind", "US", "America/Chicago"),
            a("IP2Location", "FI"), a("Cloudflare", "FI"), a("Apple", "FI"), a("Google", "GB"),
        ])
        XCTAssertEqual(helsinki?.country, "FI")
        XCTAssertEqual(helsinki?.votes, 5)
        XCTAssertEqual(helsinki?.total, 7)
        XCTAssertEqual(helsinki?.zone, "Europe/Helsinki")
        XCTAssertEqual(helsinki?.google, "GB")
        XCTAssertNil(Region.decide([a("ipinfo", "FI"), a("Apple", "FI")]), "two answers are not a majority of anything")
        XCTAssertEqual(Region.decide([a("ipinfo", "DE"), a("ipwho.is", "NL"), a("Apple", "NL")])?.country, "NL")
        // Review regression test: one vote of three, or two against two, decides nothing, in any order.
        for order in [["FI", "GB", "US"], ["US", "GB", "FI"], ["GB", "FI", "US"]] {
            XCTAssertNil(Region.decide(zip(["ipinfo", "Google", "MaxMind"], order).map { a($0, $1) }), "\(order)")
        }
        let split = [a("ipinfo", "FI"), a("Apple", "FI"), a("MaxMind", "US"), a("IP2Location", "US"), a("Google", "GB")]
        XCTAssertNil(Region.decide(split))
        XCTAssertEqual(Region.tally(split), "FI 2 · US 2 · GB 1")
        XCTAssertEqual(Region.tally([a("ipinfo", "FI")]), "1/7")
        XCTAssertEqual(Region.decide([a("MaxMind", "US"), a("IP2Location", "US"), a("Apple", "FI")])?.zone, "America/New_York")
        XCTAssertEqual(Region.answer("Google", Data(#")]}'\n[["en-GB","GB",null,"203.0.113.87"]]"#.utf8))?.country, "GB")
        XCTAssertEqual(Region.answer("Cloudflare", Data("fl=1\nip=203.0.113.87\nloc=FI\ntls=TLSv1.3\n".utf8))?.country, "FI")
        XCTAssertEqual(Region.answer("ipwho.is", Data(#"{"country_code":"FI","timezone":{"id":"Europe/Helsinki"}}"#.utf8))?.zone, "Europe/Helsinki")
        XCTAssertNil(Region.answer("Apple", Data("XX".utf8)))
        XCTAssertTrue(LocalGate.witnessHosts.contains("www.youtube.com:443"), "the gate lets the location services through")
        XCTAssertFalse(LocalGate.witnessHosts.contains("ipapi.co:443"))
    }

    func testDirectGoesTheDevicesWayButNeverLocalAndServersNever() throws {
        let json = try XrayEngine.directConfiguration(user: "u", password: "p", port: 10808)
        let o = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        let outbounds = o["outbounds"] as! [[String: Any]]
        XCTAssertEqual(outbounds.map { $0["protocol"] as! String }, ["freedom", "blackhole"])
        let finals = ((outbounds[0]["settings"] as! [String: Any])["finalRules"] as! [[String: Any]])
        XCTAssertTrue(finals.contains { ($0["network"] as? String) == "udp" }, "QUIC and STUN stay closed")
        XCTAssertTrue(XrayEngine.localCIDRs.contains("192.168.0.0/16"))
        XCTAssertFalse(XrayEngine.localCIDRs.contains("198.18.0.0/15"), "fake-IP answers of a VPN app must open")
        XCTAssertFalse(XrayEngine.localCIDRs.contains { $0.hasPrefix("::ffff") }, "Xray refuses a /96 of IPv4-mapped addresses")
        let reality = "vless://11111111-2222-3333-4444-555555555555@203.0.113.10:443?encryption=none&security=reality"
            + "&sni=example.com&fp=chrome&pbk=Q0J6GSASPrbVeF_HGpCjqmkihL7Tim3aFjOtML1zMSY&sid=01&type=tcp#REALITY"
        let server = try XrayEngine.configuration(links: [reality], user: "u", password: "p", doorPorts: [1])
        XCTAssertFalse(server.contains("freedom"), "a server profile never goes the device's way")
        XCTAssertEqual(XrayEngine.kind(of: "trojan://p@h:443#T"), "TCP")
        XCTAssertEqual(XrayEngine.kind(of: "hysteria2://p@h:443#H"), "UDP")
        XCTAssertEqual(ServerProfile.doorNames(["vless://u@h:443?security=reality&type=grpc#G", "vless://u@h:443?type=xhttp&security=tls#X"]), ["gRPC", "XHTTP"])
    }

    func testKitReadsSubscriptionsAndKeys() throws {
        let yaml = """
            proxies:
              - {name: FI-1 HOP, type: hysteria2, server: 203.0.113.10, port: 443, password: p, sni: example.com}
              - {name: FI-1 XHTTP, type: vless, server: 203.0.113.10, port: 443, uuid: 11111111-2222-3333-4444-555555555555, tls: true, servername: example.com, network: xhttp, xhttp-opts: {path: /x}}
              - {name: plain, type: http, server: 203.0.113.11, port: 8080}
            """
        let found = try Kit.servers(yaml)
        XCTAssertEqual(found.servers.count, 1, "one host, its UDP and TCP doors together; plain HTTP is not a server")
        XCTAssertEqual(found.servers[0].links.count, 2)
        XCTAssertThrowsError(try Kit.servers("hello"))
        XCTAssertTrue(Kit.agent("https://sub.example/stash.yaml").hasPrefix("Stash/"))
        XCTAssertNotNil(Subscriptions.link(" https://sub.example/s/abc "))
        XCTAssertNil(Subscriptions.link("http://sub.example/s"))
        XCTAssertEqual(Subscriptions.title("base64:" + Data("Семья".utf8).base64EncodedString(), disposition: nil, url: URL(string: "https://x.example")!), "Семья")
        XCTAssertEqual(Subscriptions.hours("6"), 6)
        XCTAssertEqual(Subscriptions.hours("0"), 12)
        let p256 = P256.Signing.PrivateKey()
        let key = try Kit.sshKey(p256.pemRepresentation, passphrase: "")
        XCTAssertEqual(key.kind, "ECDSA P-256")
        XCTAssertTrue(key.fingerprint.hasPrefix("SHA256:"))
        XCTAssertThrowsError(try Kit.sshKey("not a key", passphrase: ""))
    }

    /// Real gateway and tunnel core. A lost binding must close even a previously working Direct path.
    @MainActor
    func testLostServerClosesDirectAndKeepsRetriesBlocked() async throws {
        var library = ProfileStore.Library()
        let missing = UUID(), protectedID = UUID(), directID = UUID()
        library.profiles = [
            .init(id: protectedID, name: "Protected", server: missing, created: Date()),
            .init(id: directID, name: "Direct", server: nil, created: Date()),
        ]
        let service = "app.ipbrowser.v2-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: service)!
        defer { clean(service, defaults) }
        defaults.set(true, forKey: "installMarker")
        defaults.set(true, forKey: "profilesSeparate")
        defaults.set(protectedID.uuidString, forKey: "activeProfile")
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: "v2", kSecAttrSynchronizable as String: false,
            kSecValueData as String: try JSONEncoder().encode(library),
        ]
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        let store = ProfileStore(service: service, defaults: defaults)
        let direct = try XCTUnwrap(store.directProfile)
        let blocked = try XCTUnwrap(store.active)
        let controller = TunnelController()
        let ready = expectation(description: "Local gateway")
        controller.boot { if $0 { ready.fulfill() } }
        defer { controller.activate(nil) }
        await fulfillment(of: [ready], timeout: 8)
        let gate = controller.gate
        gate.holdLimit = 0.1
        let port = try XCTUnwrap(gate.port?.rawValue)
        func checkBrowser(_ id: UUID, expecting code: Int) async throws {
            _ = gate.browserProxy(for: id)
            let space = URLProtectionSpace(
                proxyHost: "127.0.0.1", port: Int(port), type: NSURLProtectionSpaceHTTPSProxy,
                realm: nil, authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
            let credential = try XCTUnwrap(gate.credential(for: space, profile: id))
            let auth = "Basic " + Data("\(try XCTUnwrap(credential.user)):\(try XCTUnwrap(credential.password))".utf8).base64EncodedString()
            let client = Client(port: port)
            defer { client.close() }
            // Only exercise admission. This loopback destination is also blocked by the direct core.
            let request = "CONNECT 127.0.0.1:9 HTTP/1.1\r\nHost: 127.0.0.1:9\r\nProxy-Authorization: \(auth)\r\n\r\n"
            client.send(Data(request.utf8))
            let head = await client.receiveHead()
            XCTAssertTrue(head.hasPrefix("HTTP/1.1 \(code) "))
        }
        func settle() async throws {
            for _ in 0..<250 {
                guard controller.state == .starting else { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        for _ in 0..<2 {
            controller.activate(direct)
            try await settle()
            XCTAssertEqual(controller.state, .direct)
            XCTAssertTrue(controller.isOpen)
            XCTAssertEqual(controller.gate.verifiedPorts().count, 1)
            try await checkBrowser(directID, expecting: 200)
            for _ in 0..<2 {
                controller.activate(blocked)
                XCTAssertFalse(controller.isOpen)
                try await settle()
                XCTAssertEqual(controller.state, .failed(L("profiles.chooseServer")))
                try await checkBrowser(protectedID, expecting: 503)
                XCTAssertNil(XrayEngine.current)
                XCTAssertTrue(controller.gate.verifiedPorts().isEmpty)
                XCTAssertFalse(controller.isOpen)
            }
        }
    }
}
