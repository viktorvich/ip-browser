import Network
import XCTest

@testable import IPBrowser

/// On an IPv6-only network every IPv4 literal the core dials becomes the synthesized IPv6 address, while the
/// TLS name stays; on any other network nothing changes.
final class NAT64Tests: XCTestCase {
    private let hop: [String: Any] = [
        "protocol": "hysteria",
        "settings": ["address": "203.0.113.10", "port": 443],
        "streamSettings": [
            "security": "tls", "tlsSettings": ["serverName": "example.net"],
            "finalmask": [
                "udp": [["type": "udphop", "settings": ["remoteIPs": ["203.0.113.10"], "remotePorts": "20000-29999"]]]
            ],
        ],
    ]
    private let xhttp: [String: Any] = [
        "protocol": "vless",
        "settings": ["address": "203.0.113.10", "port": 443],
        "streamSettings": ["security": "tls", "tlsSettings": [String: Any]()],
    ]
    private let synthesize: (String) -> String? = { "64:ff9b::" + $0 }

    func testIPv6OnlyNetworkDialsTheSynthesizedAddress() throws {
        let out = NAT64.rewrite(hop, resolve: synthesize)
        let settings = try XCTUnwrap(out["settings"] as? [String: Any])
        XCTAssertEqual(settings["address"] as? String, "64:ff9b::203.0.113.10")
        let stream = try XCTUnwrap(out["streamSettings"] as? [String: Any])
        XCTAssertEqual((stream["tlsSettings"] as? [String: Any])?["serverName"] as? String, "example.net")
        let hopList =
            ((stream["finalmask"] as? [String: Any])?["udp"] as? [[String: Any]])?.first?["settings"] as? [String: Any]
        XCTAssertEqual(hopList?["remoteIPs"] as? [String], ["64:ff9b::203.0.113.10"])
        XCTAssertEqual(hopList?["remotePorts"] as? String, "20000-29999")
    }

    func testTlsNameStaysTheIPv4Address() throws {
        let out = NAT64.rewrite(xhttp, resolve: synthesize)
        let stream = try XCTUnwrap(out["streamSettings"] as? [String: Any])
        XCTAssertEqual(
            (stream["tlsSettings"] as? [String: Any])?["serverName"] as? String, "203.0.113.10",
            "the certificate is checked for the server's own address")
    }

    func testNoIPv4RouteDespiteAnIPv4Result() throws {
        let ip = try XCTUnwrap(IPv4Address("10.64.0.33"))
        var queries = 0
        let resolver = NAT64.Resolver {
            queries += 1
            return ["fd63:64:ff::c000:aa", "fd63:64:ff::c000:ab"].compactMap { IPv6Address($0) }
        }
        XCTAssertNil(resolver.resolve(ip, system: [], noRoute: false))
        XCTAssertNil(resolver.address(for: "server.ipsurf.test"))
        XCTAssertNil(resolver.address(for: "2001:db8::1"))
        let native = try XCTUnwrap(IPv6Address("2001:db8::a40:21"))
        XCTAssertEqual(resolver.resolve(ip, system: [native], noRoute: true), "2001:db8::a40:21")
        XCTAssertEqual(queries, 0)
        let mapped = try XCTUnwrap(IPv6Address("::ffff:10.64.0.33"))
        XCTAssertEqual(resolver.resolve(ip, system: [mapped], noRoute: true), "fd63:64:ff::a40:21")
        XCTAssertEqual(resolver.resolve(ip, system: [], noRoute: true), "fd63:64:ff::a40:21")
        XCTAssertEqual(queries, 1)
        let next = NAT64.Resolver { [native] }
        XCTAssertNil(next.resolve(ip, system: [], noRoute: true), "never retain a prefix across configurations")
    }

    func testDiscoveryUnderstandsAllRFC6052Layouts() throws {
        let server = try XCTUnwrap(IPv4Address("10.64.0.33"))
        let records = [
            ("2001:db8:c000:aa::", "2001:db8:a40:21::"),
            ("2001:db8:12c0:0:aa::", "2001:db8:120a:4000:21::"),
            ("2001:db8:1234:c000:0:aa00::", "2001:db8:1234:a40:0:2100::"),
            ("2001:db8:1234:56c0:0:aa::", "2001:db8:1234:560a:40:21::"),
            ("2001:db8:1234:5678:c0:0:aa00:0", "2001:db8:1234:5678:a:4000:2100:0"),
            ("fd63:64:ff::c000:aa", "fd63:64:ff::a40:21"),
        ]
        for (marker, expected) in records {
            let prefix = try XCTUnwrap(NAT64.Prefix.discover(in: [try XCTUnwrap(IPv6Address(marker))]), marker)
            XCTAssertEqual(prefix.embed(server), IPv6Address(expected), marker)
        }
    }

    func testNoDiscoveryFromMalformedOrConflictingRecords() throws {
        let malformed = [
            "::ffff:192.0.0.170", "::192.0.0.171", "fe80::c000:aa", "ff02::c000:aa",
            "fd63:64:ff::c000:ac", "2001:db8:c000:aa::1", "2001:db8:1234:5678:1c0:0:aa00:0",
        ].compactMap { IPv6Address($0) }
        XCTAssertEqual(malformed.count, 7)
        XCTAssertNil(NAT64.Prefix.discover(in: malformed))
        let mixed = ["fd63:64:ff::c000:aa", "2001:db8::c000:ab"].compactMap { IPv6Address($0) }
        XCTAssertNil(NAT64.Prefix.discover(in: mixed))
        let noDNS64 = NAT64.Resolver { [] }
        XCTAssertNil(noDNS64.resolve(try XCTUnwrap(IPv4Address("10.64.0.33")), system: [], noRoute: true))
    }

    func testOtherNetworksChangeNothing() throws {
        let out = NAT64.rewrite(hop, resolve: { _ in nil })
        XCTAssertEqual((out["settings"] as? [String: Any])?["address"] as? String, "203.0.113.10")
        XCTAssertNil(NAT64.address(for: "example.com"), "names are left to the system resolver")
    }
}
