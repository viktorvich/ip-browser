import SwiftUI
import UIKit
import WebKit
import os

/// The browser hosts the active profile's page or start screen above its navigation dock.
final class BrowserController: UIViewController, UITextFieldDelegate {
    static let log = Logger(subsystem: "app.ipbrowser", category: "browser")
    /// One persistent website store per profile, made once per app run with that profile's
    /// own gate credential as its proxy (WebKit ignores a proxy added to a store already in use).
    static var stores: [UUID: WKWebsiteDataStore] = [:]

    let accent = UIColor {
        $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.35, green: 0.62, blue: 1, alpha: 1) : UIColor(red: 0.05, green: 0.36, blue: 0.86, alpha: 1)
    }
    let content = UIView()
    let statusArea = UIView()
    lazy var contentAtRest = if #available(iOS 26.0, *) {
        content.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    } else {
        content.bottomAnchor.constraint(equalTo: chrome.topAnchor)
    }
    lazy var contentAtKeyboard = content.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
    lazy var chrome = BrowserChromeView(accent: accent)
    var address: UITextField { chrome.address }
    let progress = UIProgressView(progressViewStyle: .bar)
    let startModel = StartPageModel()
    lazy var startHost = UIHostingController(rootView: StartPageView(model: startModel, library: BrowserLibrary.shared))
    var chromeScroll = ChromeScroll()
    var pagePanStartedAt: TimeInterval = 0
    var pageColorObservation: NSKeyValueObservation?
    lazy var pagePan = makePagePan()
    var editingAddress = false
    var keyboardVisible = false
    var findNavigatorVisible = false
    var findVisibilityTimer: Timer?
    lazy var contentAtScreenEdge = content.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    var pageDialog: PageDialog?
    var completedDownloads: [DownloadEntry] = []
    var shareRetry: DispatchWorkItem?
    var currentStatusSymbol = "shield.lefthalf.filled"
    var currentStatusColor: UIColor = .systemOrange
    var pageStatusBarStyle: UIStatusBarStyle = .default
    var statusSamplePending = false
    var restingDockInset: CGFloat = 0
    lazy var chromeAtRest = chrome.rows.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6)
    lazy var chromeAtCompact = chrome.rows.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8)
    lazy var chromeAtKeyboard = chrome.rows.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -7)
    var session: ProfileSession?
    var rules: WKContentRuleList?
    /// Tabs brought back from a profile's saved state: their address loads when the tab is shown.
    var restoring: [ObjectIdentifier: URL] = [:]
    var configuration: WKWebViewConfiguration? { session?.configuration }
    var webView: WKWebView?
    var tabs: [WKWebView] {
        get { session?.tabs ?? [] }
        set { session?.tabs = newValue }
    }
    var observation: NSKeyValueObservation?
    var loadingObservation: NSKeyValueObservation?
    var pendingTarget: URL?
    /// The route was open at the last render (to notice the moment it opens).
    var wasReady = false
    struct DownloadEntry {
        let sessionID: UUID
        let directory: URL
        let fileURL: URL
    }

    let uploads = UploadPicker()
    var downloads: [WKDownload: DownloadEntry] = [:]
    var downloadSessions: [ObjectIdentifier: UUID] = [:]
    var strict: Bool { UserDefaults.standard.bool(forKey: "strictMode") || Shield.webTransportLeaks }
    var ready: Bool { TunnelController.shared.isOpen }
    #if DEBUG
    var shieldOn: Bool { !ProcessInfo.processInfo.arguments.contains("-shieldoff") }
    var labChromeActive = false
    #else
    let shieldOn = true
    #endif
    /// The time zone the page scripts carry now (nil = the phone's clock).
    var appliedZone: String? {
        get { session?.appliedZone }
        set { session?.appliedZone = newValue }
    }

    /// Pages see the verified exit's time zone (or the phone's, if the person chose so).
    /// The scripts apply to every document loaded from now on; the open page is reloaded
    /// when its clock changes, so a page never mixes two zones.
    func applyRegion() {
        guard let c = configuration, shieldOn else { return }
        var ip: String?
        if case .verified(let seen) = TunnelController.shared.state {
            ip = seen
        } else {
            ip = ProfileStore.shared.active?.exitIPv4
        }
        let zone = Region.shared.zone(for: ip)
        guard zone != appliedZone else { return }
        appliedZone = zone
        Shield.install(into: c.userContentController, zone: zone)
        PageScrollObserver.install(in: c.userContentController, owner: self)
        if ready {
            for w in tabs where w.url != nil && w.url?.host != "selftest.ipbrowser.invalid" {
                performNavigation(in: w) { w.reload() }
            }
        }
        updateChromeMetadata()
    }
    var startVisible: Bool { !startHost.view.isHidden }

    /// The browser on screen (Settings hand it a server they added).
    static weak var current: BrowserController?

    override func viewDidLoad() {
        super.viewDidLoad()
        Self.current = self
        buildInterface()
        setupChromeObservers()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.presentCompletedDownload() }
        wireStartPage()
        TunnelController.shared.onChange.append { [weak self] state in self?.render(state) }
        TunnelController.shared.onKeyTrialFailed = { [weak self] tried, id in self?.keyTrialFailed(tried, for: id) }
        let center = NotificationCenter.default
        center.addObserver(forName: Region.changed, object: nil, queue: .main) { [weak self] _ in self?.applyRegion() }
        center.addObserver(forName: ProfileStore.switchRequest, object: nil, queue: .main) { [weak self] n in
            if let id = n.object as? UUID { self?.use(id) }
        }
        center.addObserver(forName: ProfileStore.removed, object: nil, queue: .main) { [weak self] n in
            if let gone = n.object as? ServerProfile { self?.forget(gone) }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) {
            [weak self] _ in self?.saveTabs()
        }
        TunnelController.shared.boot { [weak self] ok in self?.makeEngine(ok) }
        render(TunnelController.shared.state)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { pageStatusBarStyle }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        chromeAtCompact.constant = -max(8, view.safeAreaInsets.bottom / 2)
        requestStatusBarContrast()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updatePageViewport()
    }

    // MARK: interface

    func buildInterface() {
        view.backgroundColor = .systemBackground
        content.clipsToBounds = true
        statusArea.isUserInteractionEnabled = false
        address.delegate = self
        chrome.revealButton.addTarget(self, action: #selector(expandChrome), for: .touchUpInside)
        for direction in [UISwipeGestureRecognizer.Direction.down, .up] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(handleDockSwipe(_:)))
            swipe.direction = direction
            chrome.addGestureRecognizer(swipe)
        }
        chrome.cancelButton.addTarget(self, action: #selector(cancelAddressEditing), for: .touchUpInside)
        chrome.reloadButton.addTarget(self, action: #selector(reloadPage), for: .touchUpInside)
        chrome.statusButton.addTarget(self, action: #selector(showConnection), for: .touchUpInside)
        chrome.banner.addTarget(self, action: #selector(showConnection), for: .touchUpInside)
        chrome.backButton.addTarget(self, action: #selector(back), for: .touchUpInside)
        chrome.forwardButton.addTarget(self, action: #selector(forward), for: .touchUpInside)
        chrome.tabsButton.addTarget(self, action: #selector(showTabs), for: .touchUpInside)
        chrome.menuButton.showsMenuAsPrimaryAction = true
        chrome.menuButton.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] done in done(self?.menuItems() ?? []) }
        ])
        for button in [chrome.profileButton, chrome.compactProfileButton] {
            button.menu = UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] done in done(self?.profileMenuItems() ?? []) }
            ])
        }

        let safe = view.safeAreaLayoutGuide
        for child in [statusArea, content, progress, chrome] as [UIView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        let dockWidth = chrome.rows.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -24)
        dockWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            contentAtRest,
            statusArea.topAnchor.constraint(equalTo: view.topAnchor),
            statusArea.bottomAnchor.constraint(equalTo: safe.topAnchor),
            statusArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: safe.topAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progress.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            progress.topAnchor.constraint(equalTo: safe.topAnchor),
            chrome.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            chrome.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            chrome.rows.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            chrome.rows.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 12),
            chrome.rows.widthAnchor.constraint(lessThanOrEqualToConstant: 540),
            dockWidth,
            chromeAtRest,
        ])

        addChild(startHost)
        startHost.view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(startHost.view)
        NSLayoutConstraint.activate([
            startHost.view.topAnchor.constraint(equalTo: safe.topAnchor),
            startHost.view.bottomAnchor.constraint(equalTo: chrome.topAnchor),
            startHost.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            startHost.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
        startHost.didMove(toParent: self)
        progress.isHidden = true
        updateChromeMetadata()
    }

    func wireStartPage() {
        startModel.open = { [weak self] url in self?.navigate(url) }
        startModel.install = { [weak self] in self?.presentInstall() }
        startModel.haveKey = { [weak self] in self?.presentImport() }
        startModel.servers = { [weak self] in self?.showServers() }
        startModel.acceptExit = { ip in TunnelController.shared.acceptExit(ip) }
        startModel.direct = { if let d = ProfileStore.shared.directProfile { ProfileStore.requestSwitch(to: d.id) } }
        startModel.retry = { TunnelController.shared.retryConnection() }
    }

    func render(_ state: TunnelController.State) {
        let tunnel = TunnelController.shared
        let name = ProfileStore.shared.active?.title ?? ""
        var symbol = "shield.lefthalf.filled"
        var color = UIColor.systemOrange
        var bannerText: String?
        switch state {
        case .noProfile:
            startModel.status = .noServer
            symbol = "shield.slash"
            color = .secondaryLabel
            bannerText = L("chip.noServer")
        case .starting, .reconnecting:
            bannerText = tunnel.verificationTitle
            if tunnel.offline {
                startModel.status = .offline(server: name)
            } else {
                let diagnosis = tunnel.diagnosis
                let title = tunnel.isOpen || diagnosis != nil
                    ? tunnel.verificationTitle : String(format: L("start.connecting"), name)
                let detail = diagnosis ?? (tunnel.isOpen ? "" : L(pendingTarget == nil ? "home.connecting" : "home.pending"))
                startModel.status = .connecting(title: title, detail: detail)
            }
        case .verified(let ip):
            applyRegion()
            startModel.status = .verified(server: name, ip: ip)
            symbol = "checkmark.shield.fill"
            color = .systemGreen
            bannerText = nil
            Subscriptions.refreshDue()
        case .direct:
            applyRegion()
            startModel.status = .direct
            symbol = "network"
            color = .systemBlue
            bannerText = nil
            Subscriptions.refreshDue()
        case .mismatch(let expected, let seen):
            startModel.status = .mismatch(expected: expected, seen: seen)
            symbol = "xmark.shield.fill"
            color = .systemRed
            bannerText = L("chip.mismatch")
        case .failed(let message):
            startModel.status = .failed(message)
            symbol = "xmark.shield.fill"
            color = .systemRed
            bannerText = L("chip.failed")
        }
        currentStatusSymbol = symbol
        currentStatusColor = color
        if startVisible { bannerText = nil }
        #if DEBUG
        if labChromeActive {
            bannerText = nil
            currentStatusSymbol = "checkmark.shield.fill"
            currentStatusColor = .systemGreen
        }
        #endif
        chrome.setWarning(bannerText, color: color)
        updateChromeMetadata()
        syncChromeLayout(animated: false)
        // (navigate → showWeb → render: wasReady is updated first, so this runs once per opening)
        let opened = ready && !wasReady
        wasReady = ready
        if ready, let target = pendingTarget {
            pendingTarget = nil
            navigate(target)
        }
        // The shown tab still waits to be restored (its first attempt failed): when the route
        // opens again, try it again.
        else if opened, let w = webView, !w.isLoading, let u = restoring[ObjectIdentifier(w)] {
            navigate(u)
        }
    }

    /// Store a server added from the start page or the profile menu, then switch to it.
    /// Imported keys matching an existing profile ask whether to update it or add a new profile.
    func added(_ profile: ServerProfile) {
        let apply = { [weak self] in
            guard let self else { return }
            if profile.origin == .imported, let old = ProfileStore.shared.existing(for: profile) {
                let a = UIAlertController(
                    title: String(format: L("key.update.title"), old.title),
                    message: L("key.update.detail"), preferredStyle: .alert)
                a.addAction(UIAlertAction(title: L("cancel"), style: .cancel))
                a.addAction(
                    UIAlertAction(title: L("key.update"), style: .default) { [weak self] _ in
                        // Tried first: the saved key stays until the new one reaches its exit.
                        TunnelController.shared.tryKey(profile, for: old.id)
                        self?.use(old.id)
                    })
                a.addAction(
                    UIAlertAction(title: L("key.addAsNew"), style: .default) { [weak self] _ in
                        guard let stored = try? ProfileStore.shared.insertNew(profile) else { return }
                        self?.use(stored.id)
                    })
                self.present(a, animated: true)
                return
            }
            guard let stored = try? ProfileStore.shared.upsert(profile) else { return }
            self.use(stored.id)
        }
        if presentedViewController != nil {
            dismiss(animated: true, completion: apply)
        } else {
            apply()
        }
    }

    /// Make a profile the active one. The active profile updated with a new key (same exit,
    /// new links) keeps its pages and data; only its tunnel restarts with the new key.
    func use(_ id: UUID) {
        if session?.profile == id, let p = ProfileStore.shared.profiles.first(where: { $0.id == id }) {
            TunnelController.shared.activate(p)
            render(TunnelController.shared.state)
        } else {
            switchProfile(to: id)
        }
    }
    func presentInstall() {
        present(UIHostingController(rootView: InstallView { [weak self] p in self?.added(p) }), animated: true)
    }
    func presentImport() {
        present(UIHostingController(rootView: ImportView { [weak self] p in self?.added(p) }), animated: true)
    }

    // MARK: engine

    func makeEngine(_ ok: Bool) {
        guard ok else { return }
        #if DEBUG
        applyLabSwitches()
        #endif
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: Shield.ruleListID, encodedContentRuleList: Shield.contentRules
        ) { [weak self] list, _ in
            guard let self else { return }
            guard let list else {
                let alert = UIAlertController(title: L("error.title"), message: L("protection.failed"), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
                return
            }
            self.rules = list
            self.purgePendingStores()
            self.switchProfile(to: ProfileStore.shared.active?.id, force: true)
            if ProcessInfo.processInfo.arguments.contains("-selftest") { self.pendingSelfTest = true }
            #if DEBUG
            self.runLabHooks()
            #endif
            self.render(TunnelController.shared.state)
        }
    }

    var pendingSelfTest = false { didSet { if pendingSelfTest { runSelfTestWhenReady() } } }
    func runSelfTestWhenReady() {
        guard pendingSelfTest else { return }
        if ready {
            pendingSelfTest = false
            openSelfTest(report: true)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.runSelfTestWhenReady() }
        }
    }

    func makeWebView(_ c: WKWebViewConfiguration) -> WKWebView {
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        w.allowsLinkPreview = false
        w.isFindInteractionEnabled = true
        w.isInspectable = false
        w.accessibilityIdentifier = "browserContent"
        return w
    }

    func switchTo(_ w: WKWebView) {
        stopObservingPage()
        webView?.removeFromSuperview()
        observation = nil
        loadingObservation = nil
        webView = w
        w.translatesAutoresizingMaskIntoConstraints = false
        content.insertSubview(w, at: 0)
        NSLayoutConstraint.activate([
            w.topAnchor.constraint(equalTo: content.topAnchor),
            w.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            w.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            w.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        resetChrome(animated: false)
        observeActivePage(w)
        let syncProgress: (WKWebView) -> Void = { [weak self] w in
            guard let self else { return }
            self.progress.progress = Float(w.estimatedProgress)
            self.progress.isHidden = !w.isLoading || w.estimatedProgress >= 1.0 || self.startVisible
        }
        observation = w.observe(\.estimatedProgress, options: [.new]) { w, _ in syncProgress(w) }
        loadingObservation = w.observe(\.isLoading, options: [.new]) { w, _ in syncProgress(w) }
        syncProgress(w)
        pendingTarget = nil
        if let u = restoring[ObjectIdentifier(w)] {  // now, or once the tunnel is open
            if w.isLoading {
                showWeb()
                address.text = shownAddress(u)
            } else {
                navigate(u)
            }
        } else if w.url == nil {
            showStart()
        } else {
            showWeb()
            address.text = shownAddress(w.url)
        }
        updateChromeMetadata()
        view.layoutIfNeeded()
        updatePageViewport()
    }

    func showStart() {
        startHost.view.isHidden = false
        webView?.isHidden = true
        updatePageCanvas()
        progress.isHidden = true
        if !address.isFirstResponder {
            address.text = nil
            address.setNeedsLayout()
        }
        resetChrome(animated: false)
        render(TunnelController.shared.state)
    }
    func showWeb() {
        startHost.view.isHidden = true
        webView?.isHidden = false
        updatePageCanvas()
        syncChromeLayout(animated: false)
        render(TunnelController.shared.state)
    }

    // MARK: navigation

    func navigate(_ url: URL) {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return }
        view.endEditing(true)
        resetChrome(animated: true)
        address.text = shownAddress(url)
        updateChromeMetadata()
        guard ready, let w = webView else {
            if let w = webView {
                session?.navigation(for: w)?.replace(with: nil)
                w.stopLoading()
            }
            pendingTarget = url
            showStart()
            return
        }
        showWeb()
        // A tab being restored keeps its address until the page has really arrived
        // (didCommit): a failed attempt is tried again, never lost.
        if restoring[ObjectIdentifier(w)] != url { restoring[ObjectIdentifier(w)] = nil }
        performNavigation(in: w) { w.load(URLRequest(url: url)) }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        let raw = (textField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return true }
        if raw.contains("://"), let u = URL(string: raw), u.host != nil {
            navigate(u)
        } else if !raw.contains(" "), raw.contains("."), let u = URL(string: "https://" + raw), u.host != nil {
            navigate(u)
        } else if let u = Settings.search(raw) {
            navigate(u)
        }
        return true
    }
    func textFieldDidBeginEditing(_ textField: UITextField) {
        editingAddress = true
        chromeScroll.endPan()
        syncChromeLayout(animated: false)
        textField.text =
            startVisible
            ? "" : webView?.url.flatMap { shownAddress($0) == L("selftest") ? nil : editableAddress($0) } ?? ""
        DispatchQueue.main.async { textField.selectAll(nil) }
    }
    func textFieldDidEndEditing(_ textField: UITextField) {
        editingAddress = false
        syncChromeLayout(animated: false)
        if startVisible { textField.text = nil } else { textField.text = shownAddress(webView?.url) }
    }

    @objc func cancelAddressEditing() {
        address.resignFirstResponder()
    }

    @objc func showHome() {
        pendingTarget = nil
        if let w = webView {
            session?.navigation(for: w)?.replace(with: nil)
            w.stopLoading()
        }
        view.endEditing(true)
        showStart()
    }
    @objc func back() {
        guard let w = webView else { return }
        if startVisible, w.url != nil { showWeb() } else { performNavigation(in: w) { w.goBack() } }
    }
    @objc func forward() {
        guard let w = webView else { return }
        performNavigation(in: w) { w.goForward() }
    }
    @objc func reloadPage() {
        if startVisible {
            TunnelController.shared.check(reason: "manual")
            return
        }
        guard let w = webView else { return }
        if w.url?.host == "selftest.ipbrowser.invalid" {
            openSelfTest()
        } else if let failed = restoring[ObjectIdentifier(w)] {
            navigate(failed)
        } else {
            performNavigation(in: w) { w.reload() }
        }
    }

    func newTab() {
        guard let c = configuration, tabs.count < 30 else { return }
        let w = makeWebView(c)
        tabs.append(w)
        switchTo(w)
    }

    func openSelfTest(report: Bool = false) {
        TunnelController.shared.check(reason: "selftest")
        guard ready else {
            showStart()
            return
        }
        guard let w = webView, let file = Bundle.main.url(forResource: "selftest", withExtension: "html"),
            let html = try? String(contentsOf: file, encoding: .utf8)
        else { return }
        showWeb()
        // A local document with an https origin: the probes run without any site.
        // The page cannot see the iOS version (WebKit freezes it in the user agent).
        let zone = appliedZone?.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let phone = TimeZone.current.identifier.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let facts =
            "#ios=\(Shield.iosVersion)&strict=\(strict ? 1 : 0)&wtProxySafe=\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? 1 : 0)"
            + "&dnsGuard=\(rules != nil ? 1 : 0)"
            + "&zone=\(zone)&phone=\(phone)"
            + "&clockMode=\(Region.shared.followsServer ? "server" : "phone")"
            + "&profile=\(session.map { String($0.profile.uuidString.prefix(8)) } ?? "")"
            + "&exit=\(ProfileStore.shared.active?.exitIPv4 ?? "")"
            // «Напрямую» has no server: the page tells the phone's own address and clock instead of comparing them.
            + "&direct=\(ProfileStore.shared.active?.isDirect == true ? 1 : 0)"
            + "&lang=\(Bundle.main.preferredLocalizations.first?.hasPrefix("ru") == true ? "ru" : "en")"
        performNavigation(in: w) { w.loadHTMLString(html, baseURL: URL(string: "https://selftest.ipbrowser.invalid/" + facts)!) }
        address.text = L("selftest")
        guard report else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            w.callAsyncJavaScript("return JSON.stringify(window.__selftest)", arguments: [:], in: nil, in: .page) {
                result in
                let text = (try? result.get()) as? String ?? "error \(result)"
                Self.log.notice(
                    "IPB_SELFTEST mode=\(self.strict ? "strict" : "shield", privacy: .public) \(text, privacy: .public)"
                )
                print("IPB_SELFTEST mode=\(self.strict ? "strict" : "shield") \(text)")
            }
        }
    }

    // MARK: tabs, library, menu

    @objc func showTabs() {
        let group = DispatchGroup()
        var images: [ObjectIdentifier: UIImage] = [:]
        for w in tabs where w.url != nil && !(w === webView && startVisible) {
            group.enter()
            let c = WKSnapshotConfiguration()
            c.snapshotWidth = 320
            w.takeSnapshot(with: c) { image, _ in
                if let image { images[ObjectIdentifier(w)] = image }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in self?.presentTabs(images) }
    }

    func presentTabs(_ images: [ObjectIdentifier: UIImage]) {
        let items = tabs.map { w -> TabsView.Item in
            let waiting = restoring[ObjectIdentifier(w)]
            let start = waiting == nil && (w.url == nil || (w === webView && startVisible))
            let title =
                start
                ? L("tab.start")
                : waiting.map { $0.host ?? "" } ?? (w.title?.isEmpty == false ? w.title! : (w.url?.host ?? ""))
            return TabsView.Item(
                id: ObjectIdentifier(w), title: title, host: (waiting ?? w.url)?.host ?? "",
                image: start ? nil : images[ObjectIdentifier(w)], current: w === webView)
        }
        let profile = ProfileStore.shared.active.map { ($0.flag.map { $0 + " " } ?? "") + $0.title }
        let view = TabsView(
            items: items, profile: profile,
            onSelect: { [weak self] id in
                guard let self, let w = self.tabs.first(where: { ObjectIdentifier($0) == id }) else { return }
                self.dismiss(animated: true)
                self.switchTo(w)
            },
            onClose: { [weak self] id in self?.closeTab(id) },
            onNew: { [weak self] in
                self?.dismiss(animated: true) { self?.newTab() }
            },
            onDone: { [weak self] in self?.dismiss(animated: true) })
        let host = UIHostingController(rootView: view)
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
    }

    func closeTab(_ id: ObjectIdentifier) {
        guard let i = tabs.firstIndex(where: { ObjectIdentifier($0) == id }) else { return }
        let w = tabs.remove(at: i)
        uploads.cancel(webView: w)
        restoring[ObjectIdentifier(w)] = nil
        session?.navigations[ObjectIdentifier(w)] = nil
        w.stopLoading()
        w.removeFromSuperview()
        if tabs.isEmpty { newTab() } else if w === webView { switchTo(tabs[max(0, i - 1)]) }
    }

    @objc func showLibrary() {
        let host = UIHostingController(
            rootView: LibraryView(
                onOpen: { [weak self] url in
                    self?.dismiss(animated: true)
                    self?.navigate(url)
                }, onDone: { [weak self] in self?.dismiss(animated: true) }))
        present(host, animated: true)
    }

    func menuItems() -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        if let w = webView, let url = w.url, !startVisible, url.host != "selftest.ipbrowser.invalid",
            ["http", "https"].contains(url.scheme ?? "")
        {
            let favorite = BrowserLibrary.shared.isFavorite(url)
            items.append(
                UIMenu(
                    options: .displayInline,
                    children: [
                        UIAction(
                            title: favorite ? L("menu.unfavorite") : L("menu.favorite"),
                            image: UIImage(systemName: favorite ? "star.slash" : "star")
                        ) { _ in
                            BrowserLibrary.shared.toggleFavorite(title: w.title ?? "", url: url)
                        },
                        UIAction(title: L("share"), image: UIImage(systemName: "square.and.arrow.up")) {
                            [weak self] _ in self?.share(url)
                        },
                        UIAction(title: L("find"), image: UIImage(systemName: "doc.text.magnifyingglass")) {
                            [weak self] _ in
                            self?.findOnPage()
                        },
                    ]))
        }
        items.append(
            UIMenu(
                options: .displayInline,
                children: [
                    UIAction(title: L("tab.new"), image: UIImage(systemName: "plus.square.on.square")) {
                        [weak self] _ in self?.newTab()
                    },
                    UIAction(title: L("home"), image: UIImage(systemName: "house")) { [weak self] _ in self?.showHome()
                    },
                    UIAction(title: L("library.title"), image: UIImage(systemName: "book")) { [weak self] _ in
                        self?.showLibrary()
                    },
                ]))
        if currentChromeState().canCollapse {
            items.append(
                UIAction(title: L("chrome.hide"), image: UIImage(systemName: "chevron.down")) {
                    [weak self] _ in self?.hideChrome()
                })
        }
        items.append(
            UIAction(title: L("settings"), image: UIImage(systemName: "gearshape")) { [weak self] _ in
                self?.showSettings()
            })
        return items
    }

    func share(_ url: URL) {
        let a = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        a.popoverPresentationController?.sourceView = chrome.menuButton
        present(a, animated: true)
    }

    @objc func showConnection() {
        let tunnel = TunnelController.shared
        var message: String
        switch tunnel.state {
        case .verified(let ip):
            let p = ProfileStore.shared.active
            message = String(format: L("connection.exit"), ip) + "\n" + (p?.title ?? "")
            if let name = p?.serverName, name != p?.title { message += " · " + name }
            if let l = Region.shared.located(ip), let country = Region.country(l.country) {
                message += "\n" + String(format: L("connection.country"), (Region.flag(l.country) ?? "") + " " + country,
                                         l.votes, l.total)
                if let g = l.google, let gc = Region.country(g) {
                    message += "\n" + String(format: L("settings.seen.google"), (Region.flag(g) ?? "") + " " + gc)
                }
            }
            if let zone = Region.shared.zone(for: ip) { message += "\n" + Region.describe(zone) }
        case .direct:
            message = L("connection.direct")
        case .noProfile: message = L("chip.noServer")
        case .failed(let text): message = text
        case .mismatch(let expected, let seen): message = String(format: L("mismatch.detail"), seen, expected)
        case .starting, .reconnecting:
            message = tunnel.verificationTitle
            if !tunnel.offline, let diagnosis = tunnel.diagnosis {
                message += "\n\n" + diagnosis
            }
        }
        if let w = webView, let url = w.url, !startVisible, ["http", "https"].contains(url.scheme ?? "") {
            let secure = url.scheme == "https" && w.hasOnlySecureContent && w.serverTrust != nil
            message += "\n\n" + (url.host ?? "—") + "\n" + (secure ? L("connection.secure") : L("connection.insecure"))
            if let trust = w.serverTrust, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                let leaf = chain.first
            {
                message += "\n" + ((SecCertificateCopySubjectSummary(leaf) as String?) ?? "—")
            }
        }
        let alert = UIAlertController(title: L("connection.title"), message: message, preferredStyle: .alert)
        switch tunnel.state {
        case .verified, .noProfile, .mismatch, .direct: break
        default:
            alert.addAction(
                UIAlertAction(title: L("retry"), style: .default) { _ in tunnel.retryConnection() })
        }
        alert.addAction(UIAlertAction(title: L("profiles"), style: .default) { [weak self] _ in self?.showServers() })
        alert.addAction(UIAlertAction(title: L("close"), style: .cancel))
        present(alert, animated: true)
    }

    /// The new key did not reach its exit: the profile went on with its saved access.
    private func keyTrialFailed(_ tried: ServerProfile, for id: UUID) {
        guard let old = ProfileStore.shared.profiles.first(where: { $0.id == id }) else { return }
        let a = UIAlertController(
            title: L("key.trial.failed.title"),
            message: String(format: L("key.trial.failed.detail"), Int(TunnelController.keyTrialPatience), old.title),
            preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("cancel"), style: .cancel))
        a.addAction(
            UIAlertAction(title: L("key.replaceAnyway"), style: .destructive) { [weak self] _ in
                guard let stored = try? ProfileStore.shared.upsert(tried, updating: id) else { return }
                self?.use(stored.id)
            })
        (presentedViewController ?? self).present(a, animated: true)
    }

    func offerKey(_ text: String) {
        do {
            let profile = try AccessKey.decode(text)
            let old = ProfileStore.shared.existing(for: profile)
            let a = UIAlertController(
                title: old.map { String(format: L("key.update.title"), $0.title) } ?? L("key.offer.title"),
                message: old != nil
                    ? L("key.update.detail")
                    : String(format: L("key.offer.detail"), profile.name, profile.exitIPv4 ?? "—"),
                preferredStyle: .alert)
            a.addAction(UIAlertAction(title: L("cancel"), style: .cancel))
            if let old {
                a.addAction(
                    UIAlertAction(title: L("key.update"), style: .default) { [weak self] _ in
                        // Tried first: the saved key stays until the new one reaches its exit.
                        TunnelController.shared.tryKey(profile, for: old.id)
                        self?.use(old.id)
                    })
                a.addAction(
                    UIAlertAction(title: L("key.addAsNew"), style: .default) { [weak self] _ in
                        guard let stored = try? ProfileStore.shared.insertNew(profile) else { return }
                        self?.use(stored.id)
                    })
            } else {
                a.addAction(
                    UIAlertAction(title: L("import.add"), style: .default) { [weak self] _ in
                        guard let stored = try? ProfileStore.shared.insertNew(profile) else { return }
                        self?.use(stored.id)
                    })
            }
            (presentedViewController ?? self).present(a, animated: true)
        } catch {
            let a = UIAlertController(
                title: L("error.title"), message: error.localizedDescription, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .cancel))
            present(a, animated: true)
        }
    }

    @objc func showServers() {
        let host = UIHostingController(
            rootView: NavigationStack {
                ProfilesView(onDone: { [weak self] in
                    self?.updateChromeMetadata()
                    self?.dismiss(animated: true)
                })
            })
        present(host, animated: true)
    }

    func showSettings() {
        let host = UIHostingController(
            rootView: SettingsView(
                onDone: { [weak self] in self?.dismiss(animated: true) },
                onLeakTest: { [weak self] in self?.dismiss(animated: true) { self?.openSelfTest() } },
                onClearData: { [weak self] in self?.clearData() },
                onStrictChanged: { [weak self] in self?.rebuildForStrictMode() },
                onOpen: { [weak self] url in
                    self?.dismiss(animated: true) {
                        self?.newTab()
                        self?.navigate(url)
                    }
                }))
        present(host, animated: true)
    }

    /// Like Safari: the site's name while browsing, the whole (readable) address while editing.
    func shownAddress(_ url: URL?) -> String? {
        guard let url else { return nil }
        if url.host == "selftest.ipbrowser.invalid" { return L("selftest") }
        guard let host = url.host, ["http", "https"].contains(url.scheme ?? "") else { return url.absoluteString }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
    func editableAddress(_ url: URL) -> String { url.absoluteString.removingPercentEncoding ?? url.absoluteString }
}
