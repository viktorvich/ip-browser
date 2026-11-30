import UIKit
import WebKit

/// WebKit can deliver callbacks for an earlier navigation after another has been requested.
final class TabNavigation {
    private var current: WKNavigation?
    private let superseded = NSHashTable<WKNavigation>(options: [.weakMemory, .objectPointerPersonality])

    func replace(with navigation: WKNavigation?) {
        if let current, current !== navigation { superseded.add(current) }
        current = navigation
    }

    func started(_ navigation: WKNavigation) {
        guard !superseded.contains(navigation) else { return }
        replace(with: navigation)
    }

    func owns(_ navigation: WKNavigation?) -> Bool {
        guard let navigation else { return false }
        return current === navigation
    }
}

/// What WebKit asks the browser: navigation policy, proxy credentials, windows, panels, files.
/// Completes a WebKit callback once, including when a profile or tab disappears.
final class PageDialog {
    let panel: UIAlertController
    private var fallback: (() -> Void)?

    init(panel: UIAlertController, fallback: @escaping () -> Void) {
        self.panel = panel
        self.fallback = fallback
    }

    func finish(_ action: (() -> Void)? = nil) {
        guard let fallback else { return }
        self.fallback = nil
        (action ?? fallback)()
    }

    deinit { fallback?() }
}

extension BrowserController: WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    // MARK: WKNavigationDelegate

    /// Record browser-initiated navigation when it is issued, before its first delegate callback.
    func performNavigation(in webView: WKWebView, _ operation: () -> WKNavigation?) {
        if let navigation = operation() {
            session?.navigation(for: webView)?.replace(with: navigation)
        }
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        if strict { preferences.isLockdownModeEnabled = true }
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        // Only web schemes; never hand a link to another app (it would leave this route).
        guard ["http", "https", "about", "blob", "data"].contains(scheme) else {
            decisionHandler(.cancel, preferences)
            return
        }
        // A data: document is a fresh origin the shield cannot be relied on to reach first.
        if scheme == "data", navigationAction.targetFrame?.isMainFrame != true {
            decisionHandler(.cancel, preferences)
            return
        }
        // While the route is being (re)verified (a network change, a switch) LocalGate holds the
        // request until a verified kind carries it (up to 12 s): a tapped link is not lost. With no
        // route at all (another exit seen, a failure, no server) nothing starts.
        if ["http", "https"].contains(scheme), !ready {
            switch TunnelController.shared.state {
            case .starting, .reconnecting: break
            default:
                decisionHandler(.cancel, preferences)
                return
            }
        }
        decisionHandler(.allow, preferences)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        registerDownload(download, for: webView)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        registerDownload(download, for: webView)
    }

    private func registerDownload(_ download: WKDownload, for webView: WKWebView) {
        guard let s = session, s.tabs.contains(webView) else {
            download.cancel()
            return
        }
        downloadSessions[ObjectIdentifier(download)] = s.profile
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let navigation { session?.navigation(for: webView)?.started(navigation) }
        #if DEBUG
        print("IPB_NAV start \(webView.url?.absoluteString ?? "")")
        #endif
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let state = session?.navigation(for: webView), navigation == nil || state.owns(navigation) else { return }
        #if DEBUG
        print("IPB_NAV commit \(webView.url?.absoluteString ?? "")")
        #endif
        if webView.url?.scheme != "about" { restoring[ObjectIdentifier(webView)] = nil }
        if webView === self.webView, webView.url?.scheme != "about" {
            showWeb()
            if !address.isFirstResponder { address.text = shownAddress(webView.url) }
            updateChromeMetadata()
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let state = session?.navigation(for: webView), navigation == nil || state.owns(navigation) else { return }
        if webView === self.webView {
            if !address.isFirstResponder { address.text = shownAddress(webView.url) }
            progress.isHidden = true
            updatePageCanvas()
            updateChromeMetadata()
        }
        // Only this profile's own pages write into its history.
        if let url = webView.url, let s = session, s.tabs.contains(webView) {
            s.library.recordVisit(title: webView.title ?? "", url: url)
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(webView, navigation: navigation, error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(webView, navigation: navigation, error)
    }

    private func failed(_ webView: WKWebView, navigation: WKNavigation?, _ error: Error) {
        let e = error as NSError
        guard !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled), e.code != 102 else { return }
        guard webView === self.webView, session?.navigation(for: webView)?.owns(navigation) == true else {
            #if DEBUG
            print("IPB_NAV stale failure ignored")
            #endif
            return
        }
        Self.log.notice("IPB_NAV_FAIL domain=\(e.domain, privacy: .public) code=\(e.code, privacy: .public)")
        #if DEBUG
        print("IPB_NAV_FAIL \(e.domain) \(e.code) \(webView.url?.absoluteString ?? "")")
        #endif
        progress.isHidden = true
        let reason: String
        switch e.code {
        case NSURLErrorTimedOut: reason = L("error.timeout")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: reason = L("error.dns")
        case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, 310, -1200...(-1000):
            reason = L("error.connect")
        default: reason = String(format: L("error.other"), e.code)
        }
        let failedURL = e.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        let displayedURL = (failedURL?.absoluteString ?? "")
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let html =
            "<!doctype html><meta name=viewport content='width=device-width'><body style='font:16px -apple-system;padding:40px 24px;color:#555'><h2>"
            + L("error.title") + "</h2><p>" + reason + "</p><p style='opacity:.6'>"
            + displayedURL + "</p></body>"
        // The tab keeps the address it could not open: «reload» and the route opening again retry it.
        if let failing = failedURL,
            ["http", "https"].contains(failing.scheme ?? "")
        {
            restoring[ObjectIdentifier(webView)] = failing
        }
        performNavigation(in: webView) { webView.loadHTMLString(html, baseURL: nil) }
        TunnelController.shared.recheckSoon()
    }

    /// iOS reclaims a background tab's web process routinely: reload it, keep the route.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView.url != nil { performNavigation(in: webView) { webView.reload() } }
    }

    func webView(
        _ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.isProxy() {
            // The credential of the profile this page belongs to; a page of no live profile gets none.
            guard challenge.previousFailureCount < 2, let s = session, s.tabs.contains(webView),
                let credential = TunnelController.shared.gate.credential(
                    for: challenge.protectionSpace, profile: s.profile)
            else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, credential)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard tabs.count < 12, let s = session, s.tabs.contains(webView) else { return nil }
        // WebKit hands us a configuration derived from the opener's: same store, same proxy, same shield.
        let popup = makeWebView(configuration)
        tabs.append(popup)
        switchTo(popup)
        showWeb()
        return popup
    }
    func webViewDidClose(_ webView: WKWebView) {
        uploads.cancel(webView: webView)
        guard tabs.count > 1, let i = tabs.firstIndex(of: webView) else { return }
        tabs.remove(at: i)
        session?.navigations[ObjectIdentifier(webView)] = nil
        switchTo(tabs[max(0, i - 1)])
    }
    func webView(
        _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) { decisionHandler(.deny) }
    func webView(
        _ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) { decisionHandler(.deny) }
    private func preparePageDialog(
        in page: WKWebView, title: String, message: String, fallback: @escaping () -> Void
    ) -> PageDialog? {
        guard page === webView, !startVisible, viewIfLoaded?.window != nil,
            presentedViewController == nil, pageDialog == nil,
            UIApplication.shared.applicationState == .active
        else {
            fallback()
            return nil
        }
        let dialog = PageDialog(
            panel: UIAlertController(title: title, message: message, preferredStyle: .alert),
            fallback: fallback)
        pageDialog = dialog
        return dialog
    }

    private func finishPageDialog(_ dialog: PageDialog, action: (() -> Void)? = nil) {
        guard pageDialog === dialog else { return }
        pageDialog = nil
        dialog.finish(action)
    }

    func cancelPageDialog() {
        guard let dialog = pageDialog else { return }
        finishPageDialog(dialog)
        dialog.panel.dismiss(animated: false)
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        guard let dialog = preparePageDialog(
            in: webView, title: frame.securityOrigin.host, message: message, fallback: completionHandler)
        else { return }
        dialog.panel.addAction(UIAlertAction(title: "OK", style: .default) { [weak self, weak dialog] _ in
            if let dialog { self?.finishPageDialog(dialog) }
        })
        present(dialog.panel, animated: true)
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard let dialog = preparePageDialog(
            in: webView, title: frame.securityOrigin.host, message: message, fallback: { completionHandler(false) })
        else { return }
        dialog.panel.addAction(UIAlertAction(title: L("cancel"), style: .cancel) { [weak self, weak dialog] _ in
            if let dialog { self?.finishPageDialog(dialog) }
        })
        dialog.panel.addAction(UIAlertAction(title: "OK", style: .default) { [weak self, weak dialog] _ in
            if let dialog { self?.finishPageDialog(dialog) { completionHandler(true) } }
        })
        present(dialog.panel, animated: true)
    }

    // MARK: uploads (photo metadata is stripped on both ways in)

    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void
    ) {
        guard let s = session, s.tabs.contains(webView) else {
            completionHandler(nil)
            return
        }
        uploads.present(
            from: self, sourceView: content, multiple: parameters.allowsMultipleSelection,
            sessionID: s.profile, webView: webView, completion: completionHandler)
    }

    // MARK: downloads (through the same store and proxy, isolated per profile and request)

    func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let key = ObjectIdentifier(download)
        guard let profileID = downloadSessions[key], session?.profile == profileID else {
            downloadSessions.removeValue(forKey: key)
            completionHandler(nil)
            return
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("downloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            downloadSessions.removeValue(forKey: key)
            completionHandler(nil)
            return
        }
        let cleanName = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        let fileName = (cleanName.isEmpty || cleanName == "." || cleanName == "..") ? "download" : cleanName
        let url = dir.appendingPathComponent(fileName)
        downloads[download] = DownloadEntry(sessionID: profileID, directory: dir, fileURL: url)
        completionHandler(url)
    }
    func downloadDidFinish(_ download: WKDownload) {
        downloadSessions.removeValue(forKey: ObjectIdentifier(download))
        guard let entry = downloads.removeValue(forKey: download) else { return }
        guard session?.profile == entry.sessionID else {
            try? FileManager.default.removeItem(at: entry.directory)
            return
        }
        completedDownloads.append(entry)
        presentCompletedDownload()
    }

    func presentCompletedDownload() {
        shareRetry?.cancel()
        shareRetry = nil
        guard !completedDownloads.isEmpty, UIApplication.shared.applicationState == .active else { return }
        var presenter: UIViewController = self
        while let child = presenter.presentedViewController { presenter = child }
        guard presenter.viewIfLoaded?.window != nil, !presenter.isBeingPresented, !presenter.isBeingDismissed,
            !(presenter is UIAlertController), !(presenter is UIActivityViewController)
        else {
            let retry = DispatchWorkItem { [weak self] in self?.presentCompletedDownload() }
            shareRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: retry)
            return
        }

        let entry = completedDownloads.removeFirst()
        let sheet = UIActivityViewController(activityItems: [entry.fileURL], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = presenter.view
        sheet.completionWithItemsHandler = { [weak self] _, _, _, _ in
            try? FileManager.default.removeItem(at: entry.directory)
            DispatchQueue.main.async { self?.presentCompletedDownload() }
        }
        presenter.present(sheet, animated: true)
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadSessions.removeValue(forKey: ObjectIdentifier(download))
        if let entry = downloads.removeValue(forKey: download) {
            try? FileManager.default.removeItem(at: entry.directory)
        }
    }
}
