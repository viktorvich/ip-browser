import XCTest

@testable import IPBrowser

/// The server's protection against password guessing (fail2ban from the installer) as the app reads it.
final class GuessingProtectionTests: XCTestCase {
    private func read(_ code: String, _ host: String, port: Int = 22, known: Bool = false) -> String {
        InstallProblem(code: code, detail: "", host: host).throughGuessingProtection(port: port, knownServer: known).code
    }

    /// Behind a VPN app on the device a banned address sees a reset before SSH starts (17.12, a VPN client on a Mac):
    /// after this app's own wrong password that is the ban, before it the network.
    func testResetAfterOwnWrongPasswordIsTheBan() {
        let host = "ban-\(UUID().uuidString).test"
        XCTAssertEqual(read("reset", host, known: true), "reset")
        XCTAssertEqual(read("auth", host), "auth")
        XCTAssertEqual(read("reset", host), "banned")
        XCTAssertEqual(read("timeout", host), "banned")
        XCTAssertEqual(read("refused", host), "banned")
        // another port of the same host, and another host, keep their own reading
        XCTAssertEqual(read("reset", host, port: 2222), "reset")
        XCTAssertEqual(read("refused", "other-\(host)"), "refused")
        XCTAssertEqual(read("refused", "other-\(host)", known: true), "banned")
    }
}
