import JavaScriptCore
import XCTest

final class LeakTestVerdictTests: XCTestCase {
    private let facts = [
        "exit": "192.0.2.87", "zone": "Asia/Kolkata", "phone": "Europe/Helsinki",
        "profile": "iPhone-profile", "dnsGuard": "1", "clockMode": "server",
    ]

    private func measured(
        zone: String = "Asia/Calcutta", offset: Int = -330, noon: Int = 17
    ) -> [String: Any] {
        let frame: [String: Any] = [
            "z": zone, "o": offset, "h": noon,
            "rtc": "undefined", "wrtc": "undefined", "wt": "undefined", "pkc": "undefined",
        ]
        let contexts = ["main", "staticFrame", "dynamicFrame", "crossRealm", "srcdoc", "sandboxed", "worker"]
        return [
            "contexts": Dictionary(uniqueKeysWithValues: contexts.map { ($0, frame) }),
            "candidates": [String](), "exit": "192.0.2.87", "address64": "192.0.2.87",
            "geo": "denied:1", "storageOK": true, "profile": ["stored": "iPhone-profile"],
        ]
    }

    private func verdict(_ results: [String: Any], facts: [String: String]? = nil) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "selftest", withExtension: "html"))
        let page = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(page.range(of: "// verdict:begin")).lowerBound
        let end = try XCTUnwrap(page.range(of: "// verdict:end")).lowerBound
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript(String(page[start..<end]))
        let value = js.objectForKeyedSubscript("verdictOf").call(withArguments: [results, facts ?? self.facts])
        XCTAssertNil(js.exception?.toString())
        return try XCTUnwrap(value?.toDictionary() as? [String: Any])
    }

    /// «Напрямую»: the phone's own addresses are what websites should see there, not «unconfirmed»; the walls stay judged.
    func testDirectTellsThePhonesOwnAddressAndStillJudgesTheWalls() throws {
        var results = measured(zone: "Europe/Helsinki", offset: -TimeZone(identifier: "Europe/Helsinki")!.secondsFromGMT(for: Date()) / 60, noon: 14)
        results["exit"] = "198.51.100.7"
        results["address64"] = "2001:db8::7"
        let direct = ["exit": "", "direct": "1", "zone": "", "phone": "Europe/Helsinki", "profile": "iPhone-profile",
                      "dnsGuard": "1", "clockMode": "server"]
        let v = try verdict(results, facts: direct)
        XCTAssertEqual(v["failed"] as? Bool, false)
        XCTAssertEqual(v["incomplete"] as? Bool, false)
        XCTAssertEqual(v["zone"] as? String, "Europe/Helsinki", "the phone's clock is the expected one")
        results["candidates"] = ["main: candidate:1 1 udp 2122260223 198.51.100.7 50000 typ srflx raddr 0.0.0.0 rport 0"]
        XCTAssertEqual(try verdict(results, facts: direct)["failed"] as? Bool, true)
        results["candidates"] = [String]()
        XCTAssertEqual(try verdict(results, facts: ["exit": "198.51.100.7", "zone": "Europe/Helsinki", "profile": "iPhone-profile",
                                                    "dnsGuard": "1", "clockMode": "server"])["ipv6State"] as? String, "bad",
                       "a server profile still treats a second address as a way around the server")
    }

    func testRealAliasStillRequiresBothClockMeasurements() throws {
        let good = try verdict(measured())
        XCTAssertEqual(good["failed"] as? Bool, false)
        XCTAssertEqual(good["incomplete"] as? Bool, false)
        for reading in [measured(offset: -300), measured(noon: 16)] {
            XCTAssertEqual(try verdict(reading)["clockState"] as? String, "bad")
        }
        var sameOffsetFacts = facts
        sameOffsetFacts["zone"] = "Europe/Prague"
        let bratislava = TimeZone(identifier: "Europe/Bratislava")!
        XCTAssertEqual(
            try verdict(measured(zone: bratislava.identifier, offset: -bratislava.secondsFromGMT() / 60, noon: 13),
                        facts: sameOffsetFacts)["clockState"] as? String, "bad")
    }

    func testMissingPinClockOrStorageAndLocationTimeoutAreIncomplete() throws {
        var facts = self.facts
        facts["exit"] = nil
        facts["zone"] = nil
        var results = measured()
        results["address64"] = nil
        results["geo"] = "denied:3"
        results["storageOK"] = false
        let unknown = try verdict(results, facts: facts)
        XCTAssertEqual(unknown["failed"] as? Bool, false)
        XCTAssertEqual(unknown["incomplete"] as? Bool, true)
        for field in ["exitState", "ipv6State", "clockState", "geoState", "ownData"] {
            XCTAssertEqual(unknown[field] as? String, "unknown")
        }

        let helsinki = TimeZone(identifier: "Europe/Helsinki")!
        facts = self.facts
        facts["zone"] = nil
        facts["clockMode"] = "phone"
        let phoneClock = measured(zone: helsinki.identifier, offset: -helsinki.secondsFromGMT() / 60, noon: 14)
        XCTAssertEqual(try verdict(phoneClock, facts: facts)["clockState"] as? String, "ok")
    }

    func testPartialWebKitContextDoesNotCountAsMeasured() throws {
        var results = measured()
        var contexts = try XCTUnwrap(results["contexts"] as? [String: [String: Any]])
        contexts["worker"] = ["wt": "undefined", "z": "Asia/Kolkata"]
        contexts["srcdoc"]?["wrtc"] = nil
        results["contexts"] = contexts
        let partial = try verdict(results)
        XCTAssertEqual(partial["failed"] as? Bool, false)
        XCTAssertEqual(partial["incomplete"] as? Bool, true)
        XCTAssertEqual(partial["noClock"] as? [String], ["worker"])
        XCTAssertEqual(partial["unmeasuredAPIs"] as? [String], ["srcdoc"])
    }

    func testIPv6AndAnUnexpectedProfileMarkerAreFailures() throws {
        var results = measured()
        results["address64"] = "2001:db8::1"
        results["profile"] = ["stored": "another-profile"]
        let leak = try verdict(results)
        XCTAssertEqual(leak["failed"] as? Bool, true)
        XCTAssertEqual(leak["ipv6State"] as? String, "bad")
        XCTAssertEqual(leak["ownData"] as? String, "bad")
    }

    func testWebKitRulesStayPlatformSpecific() throws {
        var results = measured()
        var contexts = try XCTUnwrap(results["contexts"] as? [String: [String: Any]])
        contexts["worker"]?["wt"] = "function"
        results["contexts"] = contexts
        XCTAssertEqual(try verdict(results)["failed"] as? Bool, true)
        var ios27 = facts
        ios27["wtProxySafe"] = "1"
        XCTAssertEqual(try verdict(results, facts: ios27)["failed"] as? Bool, false)
        contexts["dataURL"] = contexts["main"]
        results["contexts"] = contexts
        XCTAssertEqual(try verdict(results, facts: ios27)["failed"] as? Bool, true)
    }
}
