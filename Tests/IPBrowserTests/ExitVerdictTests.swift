import XCTest

@testable import IPBrowser

/// Websites open only when every kind that answered left from one address, and it is the profile's.
final class ExitVerdictTests: XCTestCase {
    private func seen(_ kind: String, _ port: Int, _ ip: String?, _ seconds: TimeInterval = 1) -> KindWitness {
        KindWitness(kind: kind, port: port, ip: ip, seconds: seconds)
    }

    func testFastestVerifiedKindFirst() {
        let verdict = ExitVerdict.decide(
            [seen("HOP", 1, "203.0.113.10", 2.1), seen("XHTTP", 2, "203.0.113.10", 0.8)],
            expected: "203.0.113.10")
        guard case .open(let exit, let doors) = verdict else { return XCTFail("\(verdict)") }
        XCTAssertEqual(exit, "203.0.113.10")
        XCTAssertEqual(doors.map(\.port), [2, 1])
    }

    func testSilentKindDoesNotCarryPages() {
        let verdict = ExitVerdict.decide(
            [seen("HOP", 1, nil), seen("XHTTP", 2, "203.0.113.10")], expected: "203.0.113.10")
        guard case .open(_, let doors) = verdict else { return XCTFail("\(verdict)") }
        XCTAssertEqual(doors.map(\.port), [2])
    }

    func testPreviouslyProvenTransportGetsOneRepairPerLoss() {
        var recovery = TransportRecovery()
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 0), .regular)
        XCTAssertEqual(recovery.observe(proven: ["TCP", "UDP"], now: 1), .regular)
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 2), .recheck(after: 20))
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 21), .recheck(after: 1))
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 22), .restart(kinds: ["UDP"]))
        recovery.repair()
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 50), .regular)
        XCTAssertEqual(recovery.observe(proven: ["TCP", "UDP"], now: 60), .regular)
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 61), .recheck(after: 20))
    }

    func testRepairCanBeRetriedWhenTheReplacementStartsDuringAnOutage() {
        var recovery = TransportRecovery()
        XCTAssertEqual(recovery.observe(proven: ["TCP", "UDP"], now: 0), .regular)
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 1), .recheck(after: 20))
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 21), .restart(kinds: ["UDP"]))
        recovery.repair()
        recovery.interruptObservation()
        recovery.repairCouldNotBeChecked()
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 35), .recheck(after: 20))
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 55), .restart(kinds: ["UDP"]))
        recovery.repair()
        recovery.interruptObservation()
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 57), .regular)
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 80), .regular)
    }

    /// A rebuild that waits for quiet pages stays due, and counts only once it starts (regression test).
    func testDueRepairWaitsUntilItStarts() {
        var recovery = TransportRecovery()
        XCTAssertEqual(recovery.observe(proven: ["TCP", "UDP"], now: 0), .regular)
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 1), .recheck(after: 20))
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 21), .restart(kinds: ["UDP"]))
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 40), .restart(kinds: ["UDP"]), "still due while pages were busy")
        recovery.repair()
        XCTAssertEqual(recovery.observe(proven: ["TCP"], now: 60), .regular, "one rebuild per loss")
    }

    func testNoAnswer() {
        XCTAssertEqual(ExitVerdict.decide([seen("HOP", 1, nil)], expected: "203.0.113.10"), .silent)
        XCTAssertEqual(ExitVerdict.decide([], expected: nil), .silent)
    }

    func testKindsOfOneKeyDisagree() {
        let verdict = ExitVerdict.decide(
            [seen("HOP", 1, "203.0.113.10"), seen("XHTTP", 2, "198.51.100.7")], expected: nil)
        guard case .kindsDiffer = verdict else { return XCTFail("\(verdict)") }
    }

    func testAnotherExitThanTheProfiles() {
        XCTAssertEqual(
            ExitVerdict.decide([seen("HOP", 1, "198.51.100.7")], expected: "203.0.113.10"),
            .mismatch(kind: "HOP", expected: "203.0.113.10", seen: "198.51.100.7"))
    }

    /// A raw key names no exit: the first one seen is accepted, and once pinned a later round
    /// showing another address is a mismatch (the controller reads the pinned, stored profile).
    func testRawKeyPinsTheFirstExit() {
        guard case .open(let first, _) = ExitVerdict.decide([seen("HOP", 1, "203.0.113.10")], expected: nil) else {
            return XCTFail("first round")
        }
        XCTAssertEqual(
            ExitVerdict.decide([seen("HOP", 1, "198.51.100.7"), seen("XHTTP", 2, "198.51.100.7")], expected: first),
            .mismatch(kind: "HOP", expected: "203.0.113.10", seen: "198.51.100.7"))
    }

    func testSplitEgressWithinSingleDoorIsRejected() {
        let split = KindWitness(
            kind: "UDP", port: 1, ip: nil, seconds: 0.7, witnesses: ["203.0.113.10", "198.51.100.7"])
        let verdict = ExitVerdict.decide([split], expected: "203.0.113.10")
        guard case .kindsDiffer(let detail) = verdict else { return XCTFail("expected kindsDiffer, got \(verdict)") }
        XCTAssertTrue(detail.contains("203.0.113.10"))
        XCTAssertTrue(detail.contains("198.51.100.7"))
    }

    func testSingleWitnessDistinguishesInsufficientConfirmation() {
        let oneOnly = KindWitness(kind: "UDP", port: 1, ip: nil, seconds: 0, witnesses: ["203.0.113.10"])
        XCTAssertEqual(ExitVerdict.decide([oneOnly], expected: "203.0.113.10"), .unconfirmed)
    }

    func testTwoMatchingAnswersFinishBeforeAThirdService() {
        var round = WitnessRound(requests: 3)
        XCTAssertFalse(round.receive("203.0.113.10", reached: true))
        XCTAssertTrue(round.receive("203.0.113.10", reached: true))
        XCTAssertEqual(round.agreedIP, "203.0.113.10")
        XCTAssertFalse(round.receive(nil, reached: false))
    }

    /// «Example profile» (18.12.2026): primary host's HOP and XHTTP leave from the accepted 192.0.2.26, the key's «reserve»
    /// HOP (second host) agrees on 198.51.100.92. The server opens through its own doors; the other door carries nothing.
    func testADoorOfAnotherServerIsLeftOut() {
        let tdcHop = KindWitness(kind: "UDP", port: 1, ip: "203.0.113.10", seconds: 0.4,
                                 witnesses: ["203.0.113.10", "203.0.113.10"], host: "203.0.113.10")
        let tdcXhttp = KindWitness(kind: "TCP", port: 2, ip: "203.0.113.10", seconds: 0.9,
                                   witnesses: ["203.0.113.10", "203.0.113.10"], host: "203.0.113.10")
        let cudyHop = KindWitness(kind: "UDP", port: 3, ip: "198.51.100.7", seconds: 0.2,
                                  witnesses: ["198.51.100.7", "198.51.100.7"], host: "198.51.100.7")
        XCTAssertEqual(ExitVerdict.decide([tdcHop, tdcXhttp, cudyHop], expected: "203.0.113.10"),
                       .open(exit: "203.0.113.10", doors: [tdcHop, tdcXhttp]))
        // One witness through the other server is enough: it sees the address that door dials.
        let cudyOne = KindWitness(kind: "UDP", port: 3, ip: nil, seconds: 0.2, witnesses: ["198.51.100.7"],
                                  host: "198.51.100.7")
        XCTAssertEqual(ExitVerdict.decide([tdcHop, cudyOne], expected: "203.0.113.10"),
                       .open(exit: "203.0.113.10", doors: [tdcHop]))
        // Before an exit is accepted nothing says which address is the server's: closed, as before.
        guard case .kindsDiffer = ExitVerdict.decide([tdcHop, cudyHop], expected: nil) else {
            return XCTFail("no accepted exit: two addresses are a conflict")
        }
        // Only the other door answers: the server's exit is not seen, so it is a mismatch, nothing opens.
        XCTAssertEqual(ExitVerdict.decide([cudyHop], expected: "203.0.113.10"),
                       .mismatch(kind: "UDP", expected: "203.0.113.10", seen: "198.51.100.7"))
    }

    /// The same server leaving from another address through one of its doors is split egress: everything closes.
    func testSplitEgressOfTheSameServerStillCloses() {
        let hop = KindWitness(kind: "UDP", port: 1, ip: "203.0.113.10", seconds: 0.4,
                              witnesses: ["203.0.113.10", "203.0.113.10"], host: "203.0.113.10")
        let xhttp = KindWitness(kind: "TCP", port: 2, ip: "198.51.100.7", seconds: 0.9,
                                witnesses: ["198.51.100.7", "198.51.100.7"], host: "203.0.113.10")
        guard case .kindsDiffer = ExitVerdict.decide([hop, xhttp], expected: "203.0.113.10") else {
            return XCTFail("a door of the same server leaving elsewhere must close the server")
        }
        // A door dialing a name (its address unknown here) is not taken for another server either.
        let named = KindWitness(kind: "TCP", port: 2, ip: "198.51.100.7", seconds: 0.9,
                                witnesses: ["198.51.100.7", "198.51.100.7"], host: "x.example.net")
        guard case .kindsDiffer = ExitVerdict.decide([hop, named], expected: "203.0.113.10") else {
            return XCTFail("a door by name leaving elsewhere must close the server")
        }
    }

    func testKnownConflictClosesEvenWhenAnotherDoorHasConsensus() {
        let lead = seen("HOP", 1, "203.0.113.10")
        let other = KindWitness(kind: "XHTTP", port: 2, ip: nil, seconds: 1, witnesses: ["198.51.100.7"])
        guard case .kindsDiffer = ExitVerdict.decide([lead, other], expected: "203.0.113.10") else {
            return XCTFail("conflicting observation should keep the browser closed")
        }
    }
}
