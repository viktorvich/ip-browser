import SwiftUI
import UIKit
import WebKit

/// One profile's browser: its own website store (cookies, storage, caches, service workers),
/// its configuration (the shield carrying the profile exit's clock), its tabs and library.
/// Only the active profile has a session; another profile's pages do not exist meanwhile.
final class ProfileSession {
    let profile: UUID
    var configuration: WKWebViewConfiguration
    let library: BrowserLibrary
    var tabs: [WKWebView] = []
    var navigations: [ObjectIdentifier: TabNavigation] = [:]
    var appliedZone: String?
    init(profile: UUID, configuration: WKWebViewConfiguration, library: BrowserLibrary) {
        self.profile = profile
        self.configuration = configuration
        self.library = library
    }

    func navigation(for page: WKWebView) -> TabNavigation? {
        guard tabs.contains(page) else { return nil }
        let id = ObjectIdentifier(page)
        if let existing = navigations[id] { return existing }
        let state = TabNavigation()
        navigations[id] = state
        return state
    }
}

/// Profiles: each server is a separate browser with its own website store, tabs and library.
extension BrowserController {
    func profileMenuItems() -> [UIMenuElement] {
        let store = ProfileStore.shared
        var groups: [UIMenuElement] = []
        if !store.profiles.isEmpty {
            let choices = store.profiles.map { profile in
                let title = profile.flag.map { "\($0) \(profile.title)" } ?? profile.title
                return UIAction(title: title, state: profile.id == store.activeID ? .on : .off) {
                    [weak self] _ in
                    guard let self else { return }
                    if profile.id == self.session?.profile {
                        self.showConnection()
                    } else {
                        self.switchProfile(to: profile.id)
                    }
                }
            }
            groups.append(UIMenu(title: L("profiles.switch"), options: .displayInline, children: choices))
        }
        groups.append(
            UIMenu(
                options: .displayInline,
                children: [
                    UIAction(title: L("servers.install"), image: UIImage(systemName: "server.rack")) {
                        [weak self] _ in self?.presentInstall()
                    },
                    UIAction(title: L("servers.import"), image: UIImage(systemName: "qrcode.viewfinder")) {
                        [weak self] _ in self?.presentImport()
                    },
                    UIAction(title: L("profiles.manage"), image: UIImage(systemName: "slider.horizontal.3")) {
                        [weak self] _ in self?.showServers()
                    },
                ]))
        if let active = store.active, !active.isDirect, store.servers.count > 1 {
            groups.insert(
                UIAction(title: L("profiles.server"), image: UIImage(systemName: "arrow.triangle.swap")) {
                    [weak self] _ in self?.pickServer(for: active.id)
                }, at: groups.count - 1)
        }
        return groups
    }

    /// Another server for this profile (its address and country change; the person is told before).
    func pickServer(for id: UUID, asking: Server? = nil) {
        var host: UIViewController?
        host = UIHostingController(
            rootView: NavigationStack {
                ServerPicker(purpose: .assign(id), asking: asking) { host?.dismiss(animated: true) }
            })
        present(host!, animated: true)
    }

    /// Switch the whole browser to a profile: the old profile's pages close (their tabs are
    /// kept for later), the gate closes, the new profile's own website store, tabs, library
    /// and clock come up, and its server's tunnel starts. Nothing of one profile is ever
    /// visible to, or carried by, another.
    func switchProfile(to id: UUID?, force: Bool = false) {
        let target =
            id.flatMap { id in ProfileStore.shared.profiles.first { $0.id == id } } ?? ProfileStore.shared.active
        if !force, let s = session, s.profile == target?.id { return }
        dismissMenus()
        // An address typed before there was any server opens in the first one added (review 21.11);
        // one typed in another profile never follows into this one.
        let carried = session == nil ? pendingTarget : nil
        closeSession()
        pendingTarget = nil
        ProfileStore.shared.activeID = target?.id
        // The tunnel switches first: the old profile's route is closed and the new one is not
        // open until its own exit is verified, so the restored tab waits for it instead of
        // loading through the old route (an empty page on returning, review 21.11).
        TunnelController.shared.activate(target)
        if let target {
            openSession(target)
            if let carried { pendingTarget = carried }
        } else {
            BrowserLibrary.deactivate()
            startHost.rootView = StartPageView(model: startModel, library: BrowserLibrary.shared)
            showStart()
        }
        render(TunnelController.shared.state)
    }

    func dismissMenus() { view.endEditing(true) }

    /// The website store of a profile; nil if the gate cannot give it a proxy (then the
    /// profile gets no pages at all: a store without the proxy would go straight out).
    func store(for p: ServerProfile) -> WKWebsiteDataStore? {
        if let s = Self.stores[p.dataStoreID] { return s }
        guard let proxy = TunnelController.shared.gate.browserProxy(for: p.id) else { return nil }
        let s = WKWebsiteDataStore(forIdentifier: p.dataStoreID)
        s.proxyConfigurations = [proxy]
        Self.stores[p.dataStoreID] = s
        return s
    }

    func openSession(_ p: ServerProfile) {
        guard let rules, let store = store(for: p) else {
            Self.log.error("IPB no proxy for the profile store")
            return
        }
        let c = WKWebViewConfiguration()
        c.websiteDataStore = store
        Shield.harden(c, strict: strict)
        let s = ProfileSession(profile: p.id, configuration: c, library: BrowserLibrary.of(p.id))
        BrowserLibrary.activate(p.id)
        session = s
        s.appliedZone = Region.shared.zone(for: p.exitIPv4)
        if shieldOn { Shield.install(into: c.userContentController, zone: s.appliedZone) }
        PageScrollObserver.install(in: c.userContentController, owner: self)
        c.userContentController.add(rules)
        startHost.rootView = StartPageView(model: startModel, library: s.library)
        // The tabs this profile had: each loads its address when it is shown.
        let saved = s.library.savedTabs
        let urls: [URL?] = (saved?.urls.isEmpty == false ? saved!.urls : [nil])
        s.tabs = urls.map { _ in makeWebView(c) }
        for (w, u) in zip(s.tabs, urls) { if let u { restoring[ObjectIdentifier(w)] = u } }
        switchTo(s.tabs[min(max(saved?.selected ?? 0, 0), s.tabs.count - 1)])
    }

    /// The tabs of the active profile, kept in its library (switching away, the background).
    func saveTabs() {
        guard let s = session else { return }
        let urls: [URL?] = s.tabs.map { w in
            let u = restoring[ObjectIdentifier(w)] ?? w.url
            return u.flatMap {
                ["http", "https"].contains($0.scheme ?? "") && $0.host != "selftest.ipbrowser.invalid" ? $0 : nil
            }
        }
        let selected = webView.flatMap { s.tabs.firstIndex(of: $0) } ?? 0
        s.library.saveTabs(.init(urls: urls, selected: selected))
    }

    func closeSession() {
        guard let s = session else { return }
        stopObservingPage()
        uploads.cancel(sessionID: s.profile)
        cancelDownloads(for: s.profile)
        saveTabs()
        if presentedViewController != nil { dismiss(animated: false) }
        for w in s.tabs {
            w.stopLoading()
            w.removeFromSuperview()
            w.navigationDelegate = nil
            w.uiDelegate = nil
        }
        s.tabs = []
        restoring.removeAll()
        observation = nil
        webView = nil
        session = nil
    }

    func cancelDownloads(for profileID: UUID) {
        let active = downloads.filter { $0.value.sessionID == profileID }
        for (dl, entry) in active {
            downloads.removeValue(forKey: dl)
            downloadSessions.removeValue(forKey: ObjectIdentifier(dl))
            dl.cancel()
            try? FileManager.default.removeItem(at: entry.directory)
        }
        for entry in completedDownloads where entry.sessionID == profileID {
            try? FileManager.default.removeItem(at: entry.directory)
        }
        completedDownloads.removeAll { $0.sessionID == profileID }
        if completedDownloads.isEmpty {
            shareRetry?.cancel()
            shareRetry = nil
        }
        downloadSessions = downloadSessions.filter { $0.value != profileID }
    }

    private static let pendingRemovalsKey = "pendingStoreRemovals"

    private func recordPendingStoreRemoval(_ id: UUID) {
        var list = UserDefaults.standard.stringArray(forKey: Self.pendingRemovalsKey) ?? []
        if !list.contains(id.uuidString) {
            list.append(id.uuidString)
            UserDefaults.standard.set(list, forKey: Self.pendingRemovalsKey)
        }
    }

    private func markStoreRemoved(_ id: UUID) {
        var list = UserDefaults.standard.stringArray(forKey: Self.pendingRemovalsKey) ?? []
        list.removeAll { $0 == id.uuidString }
        UserDefaults.standard.set(list, forKey: Self.pendingRemovalsKey)
    }

    /// Retry any website store removals that failed previously (e.g. while a WebContent process was still exiting).
    func purgePendingStores() {
        let activeIDs = Set(ProfileStore.shared.profiles.map(\.dataStoreID))
        let pending = (UserDefaults.standard.stringArray(forKey: Self.pendingRemovalsKey) ?? [])
            .compactMap(UUID.init)
            .filter { !activeIDs.contains($0) }
        for id in pending {
            WKWebsiteDataStore.remove(forIdentifier: id) { [weak self] error in
                DispatchQueue.main.async {
                    if let error {
                        Self.log.notice("IPB store purge retry failed: \(error.localizedDescription, privacy: .public)")
                    } else {
                        self?.markStoreRemoved(id)
                    }
                }
            }
        }
    }

    /// A removed profile: its pages, website data, tabs, favourites and history go.
    func forget(_ gone: ServerProfile) {
        let wasCurrent = session?.profile == gone.id
        if wasCurrent { closeSession() }
        BrowserLibrary.forget(gone.id)
        let storeID = gone.dataStoreID
        recordPendingStoreRemoval(storeID)
        let store = Self.stores.removeValue(forKey: storeID) ?? WKWebsiteDataStore(forIdentifier: storeID)
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                WKWebsiteDataStore.remove(forIdentifier: storeID) { error in
                    DispatchQueue.main.async {
                        if let error {
                            Self.log.notice("IPB store remove: \(error.localizedDescription, privacy: .public)")
                        } else {
                            self?.markStoreRemoved(storeID)
                        }
                    }
                }
            }
        }
        if wasCurrent || session == nil {
            switchProfile(to: ProfileStore.shared.active?.id, force: true)
        } else {
            updateChromeMetadata()
        }
    }

    /// The active profile's website data only; other profiles keep theirs.
    /// Scoped to the initiating session so switching profiles during async cleanup never resets another profile's tabs.
    func clearData() {
        guard let targetSession = session else { return }
        uploads.cancel(sessionID: targetSession.profile)
        cancelDownloads(for: targetSession.profile)
        let targetStore = targetSession.configuration.websiteDataStore
        let targetConfig = targetSession.configuration
        targetStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast
        ) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.session === targetSession else { return }
                for w in targetSession.tabs {
                    w.stopLoading()
                    w.removeFromSuperview()
                }
                targetSession.tabs = []
                targetSession.navigations.removeAll()
                self.restoring.removeAll()
                let w = self.makeWebView(targetConfig)
                targetSession.tabs = [w]
                self.switchTo(w)
                self.saveTabs()
            }
        }
    }

    /// Lockdown can be switched on per navigation but never off again inside one
    /// configuration, so a change rebuilds the configuration and reopens the tabs
    /// (same store: cookies and logins stay).
    func rebuildForStrictMode() {
        guard let old = configuration else { return }
        let c = WKWebViewConfiguration()
        c.websiteDataStore = old.websiteDataStore
        c.userContentController = old.userContentController
        Shield.harden(c, strict: strict)
        session?.configuration = c
        let urls = tabs.map { restoring[ObjectIdentifier($0)] ?? $0.url }
        restoring.removeAll()
        let selected = webView.flatMap { tabs.firstIndex(of: $0) } ?? 0
        for w in tabs {
            w.stopLoading()
            w.removeFromSuperview()
        }
        session?.navigations.removeAll()
        tabs = urls.map { _ in makeWebView(c) }
        for (w, u) in zip(tabs, urls) {
            if let u, ["http", "https"].contains(u.scheme ?? "") {
                performNavigation(in: w) { w.load(URLRequest(url: u)) }
            }
        }
        switchTo(tabs[min(selected, tabs.count - 1)])
    }
}
