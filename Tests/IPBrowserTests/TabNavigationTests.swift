import WebKit
import XCTest

@testable import IPBrowser

final class TabNavigationTests: XCTestCase {
    @MainActor
    func testOldNavigationFailureDoesNotReplaceNewLoad() throws {
        let browser = BrowserController()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let tab = WKWebView(frame: .zero, configuration: configuration)
        let profile = UUID()
        let session = ProfileSession(profile: profile, configuration: configuration, library: BrowserLibrary.of(profile))
        session.tabs = [tab]
        browser.session = session
        browser.webView = tab

        var previous: WKNavigation?
        browser.performNavigation(in: tab) {
            previous = tab.loadHTMLString("Previous", baseURL: nil)
            return previous
        }
        let previousNavigation = try XCTUnwrap(previous)
        var current: WKNavigation?
        browser.performNavigation(in: tab) {
            current = tab.loadHTMLString("Current", baseURL: nil)
            return current
        }
        let currentNavigation = try XCTUnwrap(current)

        browser.webView(tab, didStartProvisionalNavigation: previousNavigation)
        let error = NSError(
            domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
            userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://previous.example/")!])
        browser.webView(tab, didFailProvisionalNavigation: previousNavigation, withError: error)

        XCTAssertTrue(session.navigation(for: tab)?.owns(currentNavigation) == true)
        XCTAssertNil(browser.restoring[ObjectIdentifier(tab)])
    }
}
