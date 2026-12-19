#if DEBUG
import UIKit
import WebKit
import NIOSSH
import SwiftUI

/// Measurement hooks of Debug builds only (never compiled into a release). Each one runs when the app is
/// launched with its argument, e.g. `xcrun simctl launch --console <device> app.ipbrowser -labreturn`,
/// and prints IPB_* lines; docs/TESTING.md lists them and what each one proves.
extension BrowserController {
    /// `-strict`: strict mode on; `-phoneclock`: pages keep the phone's clock (the unprotected baseline).
    func applyLabSwitches() {
        let args = ProcessInfo.processInfo.arguments
        UserDefaults.standard.set(args.contains("-strict"), forKey: "strictMode")
        Region.shared.followsServer = !args.contains("-phoneclock")
    }

    func runLabHooks() {
        self.labInstall()
        self.labWebTransport()
        self.labProbeKinds()
        self.labManage()
        self.labReturn()
        self.labNetChange()
        self.labClock()
        self.labProfiles()
        self.labFailover()
        self.labPending()
        self.labKeyTrial()
        self.labChrome()
        self.labV2()
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-ui"),
            i + 1 < ProcessInfo.processInfo.arguments.count
        {
            let screen = ProcessInfo.processInfo.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                switch screen {
                case "servers": self.showServers()
                case "catalog":
                    self.present(UIHostingController(rootView: NavigationStack { ServersView() }), animated: false)
                case "picker":
                    if let p = ProfileStore.shared.active { self.pickServer(for: p.id) }
                case "pickerask":  // the warning before another server, for the first server the profile does not use
                    if let p = ProfileStore.shared.active {
                        self.pickServer(for: p.id, asking: ProfileStore.shared.servers.first { $0.id != p.serverID })
                    }
                case "connection": self.showConnection()
                case "install": self.present(UIHostingController(rootView: InstallView { _ in }), animated: false)
                case "import": self.present(UIHostingController(rootView: ImportView { _ in }), animated: false)
                case "settings": self.showSettings()
                case "tabs": self.showTabs()
                case "library": self.showLibrary()
                case "home": break
                default: break
                }
            }
        }
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-open"),
            i + 1 < ProcessInfo.processInfo.arguments.count,
            let u = URL(string: ProcessInfo.processInfo.arguments[i + 1])
        {
            self.labOpen(u)
        }
    }

    /// Lab: the exact install path of the «Install on my server» screen, without typing.
    func labInstall() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-labinstall"), i + 3 < args.count else { return }
        let target = args[i + 1].split(separator: ":")
        let user = args[i + 2]
        // "@/path" = read the password from a file (never on a command line)
        let password =
            args[i + 3].hasPrefix("@")
            ? ((try? String(contentsOfFile: String(args[i + 3].dropFirst()), encoding: .utf8))?.trimmingCharacters(
                in: .whitespacesAndNewlines) ?? "") : args[i + 3]
        let host = String(target[0])
        let port = target.count > 1 ? Int(target[1]) ?? 22 : 22
        // "device" = this device's own key; "@key:/path" = an SSH private key file (Kit reads it)
        var login: SSHExec.Auth?
        if args[i + 3] == "device", let k = try? DeviceKey.key() {
            login = .key(NIOSSHPrivateKey(ed25519Key: k))
        } else if args[i + 3].hasPrefix("@key:") {
            let text = (try? String(contentsOfFile: String(args[i + 3].dropFirst(5)), encoding: .utf8)) ?? ""
            do { login = .key(try Kit.sshKey(text, passphrase: "").key) } catch {
                print("IPB_INSTALL key \(error.localizedDescription)")
                return
            }
        }
        // -labrepeat N: the same attempt N times in one run, as a person retrying a wrong password would
        // (the server's protection against password guessing answers the later ones).
        let repeats = args.firstIndex(of: "-labrepeat").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 1
        Task {
            for attempt in 1...max(repeats, 1) {
                do {
                    let started = Date()
                    let p = try await ServerInstaller.install(
                        host: host, port: port, user: user, password: login == nil ? password : "", login: login,
                        name: "Lab VM"
                    ) { pr in
                        print("IPB_INSTALL step \(pr.step)/\(pr.total) \(pr.text)")
                    }
                    print(
                        "IPB_INSTALL ok attempt=\(attempt) seconds=\(Int(Date().timeIntervalSince(started))) kinds=\(p.kinds) managed=\(p.management != nil)"
                    )
                    let stored = try ProfileStore.shared.upsert(p)
                    self.switchProfile(to: stored.id)
                    self.pendingSelfTest = true
                    return
                } catch {
                    print(
                        "IPB_INSTALL failed attempt=\(attempt) \((error as? InstallProblem)?.code ?? "-") \(error.localizedDescription.replacingOccurrences(of: "\n", with: " ⏎ "))"
                    )
                }
            }
            print("IPB_INSTALL done")
        }
    }

    /// Lab: try WebTransport from the window and from a dedicated worker to a target;
    /// the target host observes whether any UDP from this device arrives directly.
    func labWebTransport() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-wtprobe"), i + 1 < args.count else { return }
        let target = args[i + 1]
        guard ready, let w = webView else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.labWebTransport() }
            return
        }
        let js =
            "const T=" + "\"" + target + "\"" + ";window.__wt={};"
            + "try{if(typeof WebTransport==='function'){const t=new WebTransport(T);t.ready.then(()=>__wt.window='ready').catch(e=>__wt.window='rejected:'+e)}else __wt.window='absent'}catch(e){__wt.window='threw:'+e}"
            + "try{const src=\"let r;try{if(typeof WebTransport==='function'){const t=new WebTransport('\"+T+\"');t.ready.then(()=>postMessage('ready')).catch(e=>postMessage('rejected:'+e))}else postMessage('absent')}catch(e){postMessage('threw:'+e)}\";"
            + "const wk=new Worker(URL.createObjectURL(new Blob([src],{type:'text/javascript'})));wk.onmessage=e=>__wt.worker=e.data}catch(e){__wt.worker='threw:'+e}"
        let html = "<!doctype html><body>wt probe<script>" + js + "</script></body>"
        showWeb()
        w.loadHTMLString(html, baseURL: URL(string: "https://selftest.ipbrowser.invalid/")!)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            w.evaluateJavaScript("JSON.stringify(window.__wt)") { v, _ in
                print("IPB_WTPROBE target=\(target) \(v ?? "?")")
            }
        }
    }

    /// Lab: the page clock, seen through every Date/Intl entry a site uses, printed for comparison
    /// (unpatched vs. patched to the simulator's own zone must print the same text).
    func labClock() {
        guard ProcessInfo.processInfo.arguments.contains("-clock") else { return }
        guard ready, let w = webView else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.labClock() }
            return
        }
        let js = #"""
            const out = [];
            const instants = [Date.UTC(2026,10,20,22,15,30,123), Date.UTC(2026,2,29,0,30), Date.UTC(2026,9,25,0,30), Date.UTC(1999,11,31,23,59,59), Date.UTC(1970,0,1), -1e12, Date.UTC(2026,6,1,12)];
            for (const t of instants) { const d = new Date(t);
              out.push([t, d.getFullYear(), d.getMonth(), d.getDate(), d.getDay(), d.getHours(), d.getMinutes(), d.getSeconds(), d.getTimezoneOffset(), d.toString(), d.toDateString(), d.toTimeString(), d.toLocaleString(), d.toLocaleDateString('en-US', {weekday: 'long'}), d.toLocaleTimeString(), `${d}`].join(' | ')); }
            out.push('resolved ' + Intl.DateTimeFormat().resolvedOptions().timeZone + ' ' + new Intl.DateTimeFormat('en-US', {timeZone: 'UTC'}).resolvedOptions().timeZone);
            for (const a of [[2026,10,20,10,0], [2026,2,29,2,30], [2026,9,25,2,30], [99,0,1], [2026,0]]) out.push('ctor ' + a + ' ' + new Date(...a).getTime());
            for (const s of ['2026-11-20T10:00', '2026-11-20T10:00:00Z', '2026-11-20', 'Nov 20 2026 10:00', '2026/11/20 10:00:00', 'Fri, 20 Nov 2026 10:00:00 GMT', '2026-11-20T10:00:00+05:00', 'garbage'])
              out.push('parse ' + s + ' ' + Date.parse(s) + ' ' + new Date(s).getTime());
            const d = new Date(Date.UTC(2026,10,20,22,15)); d.setHours(3); out.push('setHours ' + d.getTime()); d.setDate(31); out.push('setDate ' + d.getTime());
            d.setFullYear(2027, 2, 14); out.push('setFullYear ' + d.getTime()); d.setMinutes(90); out.push('setMinutes ' + d.getTime());
            out.push('natives ' + [Date, Date.prototype.getHours, Date.prototype.toString, Intl.DateTimeFormat, Function.prototype.toString, Blob, Node.prototype.appendChild,
              Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype, 'contentWindow').get, window.open].map(f => Function.prototype.toString.call(f).replace(/\s+/g, ' ')).join(' ; '));
            out.push('names ' + [Date.name, Date.length, Date.prototype.getHours.name, Date.prototype.setHours.length, Intl.DateTimeFormat.length, typeof Date(), new Date() instanceof Date, Object.keys(window).length].join(','));
            out.push('lastModified-ok ' + /^\d\d\/\d\d\/\d{4} \d\d:\d\d:\d\d$/.test(document.lastModified));
            out.push('ua ' + navigator.userAgent);
            const wk = new Worker(URL.createObjectURL(new Blob(['postMessage([new Intl.DateTimeFormat().resolvedOptions().timeZone, new Date(1795212930123).toString(), Function.prototype.toString.call(Date)].join(" | "))'], {type: 'text/javascript'})));
            return await new Promise(r => { wk.onmessage = e => { out.push('worker ' + e.data); r(out.join('\n')); }; setTimeout(() => r(out.join('\n') + '\nworker timeout'), 4000); });
            """#
        showWeb()
        w.loadHTMLString(
            "<!doctype html><title>clock</title><body>clock</body>",
            baseURL: URL(string: "https://selftest.ipbrowser.invalid/")!)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            w.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { result in
                let text = (try? result.get()) as? String ?? "error \(result)"
                for line in text.split(separator: "\n") { print("IPB_CLOCK \(line)") }
                print("IPB_CLOCK done")
            }
        }
    }

    /// Lab: profiles are separate browsers. In the first profile a site sets a cookie and a
    /// storage value; every other profile must see neither (and its own exit and clock); back in
    /// the first profile both are still there. Printed as IPB_PROFILES lines.
    func labProfiles() {
        guard ProcessInfo.processInfo.arguments.contains("-labprofiles") else { return }
        let all = ProfileStore.shared.profiles
        guard all.count >= 2, let first = ProfileStore.shared.active else {
            print("IPB_PROFILES need two profiles")
            return
        }
        let order = [first] + all.filter { $0.id != first.id } + [first]
        let site = URL(string: "https://httpbin.org/cookies")!
        func whenReady(_ then: @escaping () -> Void) {
            if ready, webView != nil {
                then()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { whenReady(then) }
            }
        }
        func step(_ i: Int) {
            guard i < order.count else {
                print("IPB_PROFILES done")
                return
            }
            let p = order[i]
            if session?.profile != p.id { switchProfile(to: p.id) }
            whenReady { [weak self] in
                guard let self, let w = self.webView else { return }
                let mark = "p" + p.id.uuidString.prefix(6)
                let url = i == 0 ? URL(string: "https://httpbin.org/cookies/set?ipb=" + mark)! : site
                w.load(URLRequest(url: url))
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                    let js =
                        (i == 0 ? "localStorage.setItem('ipb', '\(mark)');" : "")
                        + "JSON.stringify({body: document.body ? document.body.innerText.replace(/\\s+/g, ' ') : '', storage: localStorage.getItem('ipb'), tz: Intl.DateTimeFormat().resolvedOptions().timeZone})"
                    w.evaluateJavaScript(js) { v, e in
                        var exit = "?"
                        if case .verified(let ip) = TunnelController.shared.state { exit = ip }
                        print(
                            "IPB_PROFILES step=\(i) profile=\(p.title) mark=\(mark) exit=\(exit) page=\((v as? String) ?? "error \(String(describing: e))")"
                        )
                        step(i + 1)
                    }
                }
            }
        }
        step(0)
    }

    /// Lab (review 21.11): A → B → A. A page opened in profile A, another page in profile B; back
    /// in A, A's selected tab must show its page again by itself. Printed as IPB_RETURN lines.
    func labReturn() {
        guard ProcessInfo.processInfo.arguments.contains("-labreturn") else { return }
        let all = ProfileStore.shared.profiles
        guard all.count >= 2, let a = ProfileStore.shared.active, let b = all.first(where: { $0.id != a.id }) else {
            print("IPB_RETURN need two profiles")
            return
        }
        func when(_ ok: @escaping () -> Bool, _ seconds: Int, _ then: @escaping (Bool) -> Void) {
            if ok() {
                then(true)
            } else if seconds <= 0 {
                then(false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { when(ok, seconds - 1, then) }
            }
        }
        let loaded = { (host: String) -> Bool in
            self.ready && self.webView?.isLoading == false && self.webView?.url?.host == host
                && self.webView?.title?.isEmpty == false
        }
        when({ self.ready && self.webView != nil }, 60) { _ in
            self.navigate(URL(string: "https://example.com/")!)
            when({ loaded("example.com") }, 60) { ok in
                print("IPB_RETURN A=\(a.title) example.com loaded=\(ok)")
                self.switchProfile(to: b.id)
                when({ self.ready && self.webView != nil }, 60) { _ in
                    self.navigate(URL(string: "https://www.iana.org/help/example-domains")!)
                    when({ loaded("www.iana.org") }, 60) { ok in
                        print("IPB_RETURN B=\(b.title) iana loaded=\(ok)")
                        let back = Date()
                        self.switchProfile(to: a.id)
                        when({ loaded("example.com") }, 60) { ok in
                            print(
                                "IPB_RETURN back in A: restored=\(ok) title=\(self.webView?.title ?? "") after=\(String(format: "%.1f", Date().timeIntervalSince(back))) s"
                            )
                        }
                    }
                }
            }
        }
    }

    /// Lab (review 21.11): a network change. A fresh core starts closed; a page that asks during
    /// the reconnect waits in LocalGate and goes out only after every answering kind's exit was
    /// verified. Printed as IPB_NETCHANGE lines.
    func labNetChange() {
        guard ProcessInfo.processInfo.arguments.contains("-labnetchange") else { return }
        guard ready, let w = webView else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.labNetChange() }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            let t0 = Date()
            TunnelController.shared.restartCore(keepingPages: true)
            print("IPB_NETCHANGE restarted; websites open right after = \(TunnelController.shared.isOpen)")
            var openedAt: TimeInterval?
            self.showWeb()
            w.load(URLRequest(url: URL(string: "https://api.ipify.org/")!))  // a page asking DURING the reconnect (text/plain)
            func poll(_ n: Int) {
                if openedAt == nil, TunnelController.shared.isOpen { openedAt = Date().timeIntervalSince(t0) }
                if n % 100 == 0 {
                    print(
                        "IPB_NETCHANGE poll url=\(w.url?.absoluteString ?? "nil") loading=\(w.isLoading) progress=\(w.estimatedProgress) shown=\(w === self.webView) superview=\(w.superview != nil)"
                    )
                }
                if (w.url?.host == "api.ipify.org" && !w.isLoading) || n == 0 {
                    w.evaluateJavaScript("document.body ? document.body.innerText : ''") { v, _ in
                        print(
                            "IPB_NETCHANGE websites open after \(openedAt.map { String(format: "%.2f s", $0) } ?? "never"); page finished after \(String(format: "%.2f", Date().timeIntervalSince(t0))) s: \((v as? String) ?? "?")"
                        )
                    }
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { poll(n - 1) }
            }
            poll(600)
        }
    }

    /// Lab (review of build 20, 21.11): a kind is lost while browsing. A first page opens; then the
    /// lab stops that kind's packets (a relay on the Mac, see docs/TESTING.md) and a NEW page must open
    /// by itself through the other kind, without a retry or a restart. Printed as IPB_FAILOVER lines.
    func labFailover() {
        guard ProcessInfo.processInfo.arguments.contains("-labfailover") else { return }
        func when(_ ok: @escaping () -> Bool, _ seconds: Double, _ then: @escaping (Bool) -> Void) {
            if ok() {
                then(true)
            } else if seconds <= 0 {
                then(false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { when(ok, seconds - 0.25, then) }
            }
        }
        // Every page has its own address (never from WebKit's cache). The second is on the host of the
        // first, so WebKit sends it into the connection it already has (HTTP/2); the third is a new host.
        let token = String(UUID().uuidString.prefix(8))
        let loaded = { (url: URL) -> Bool in
            self.webView?.isLoading == false && self.webView?.url == url && self.webView?.title?.isEmpty == false
        }
        func open(_ address: String, _ label: String, then: @escaping () -> Void) {
            let url = URL(string: address + "?ipb=" + token)!
            let started = Date()
            navigate(url)
            when({ loaded(url) }, 60) { ok in
                print(
                    "IPB_FAILOVER \(label): loaded=\(ok) after=\(String(format: "%.1f", Date().timeIntervalSince(started))) s"
                )
                then()
            }
        }
        when({ self.ready && self.webView != nil }, 90) { _ in
            open("https://www.iana.org/help/example-domains", "baseline page") {
                print("IPB_FAILOVER baseline loaded: stop the first kind now")
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                    open("https://www.iana.org/domains/reserved", "after the loss, same host (open connection)") {
                        open("https://example.com/", "after the loss, new host") {
                            print("IPB_FAILOVER done state=\(TunnelController.shared.state)")
                        }
                    }
                }
            }
        }
    }

    /// Lab (review of build 20): on a phone with no server yet, an address typed first opens by itself
    /// in the first server added. The key comes from Documents/lab-pending-key.txt through the same
    /// path as «Add» on the import screen. Printed as IPB_PENDING lines.
    func labPending() {
        guard ProcessInfo.processInfo.arguments.contains("-labpending") else { return }
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("lab-pending-key.txt")
        guard ProfileStore.shared.profiles.isEmpty, let text = try? String(contentsOf: file, encoding: .utf8) else {
            print("IPB_PENDING needs a phone without servers and Documents/lab-pending-key.txt")
            return
        }
        try? FileManager.default.removeItem(at: file)
        let url = URL(string: "https://example.com/?ipb=" + UUID().uuidString.prefix(8))!
        navigate(url)
        print("IPB_PENDING typed before any server: \(url.host ?? ""), pending=\(pendingTarget != nil)")
        do {
            let profile = try AccessKey.decode(text)
            let started = Date()
            added(profile)
            func check(_ left: Int) {
                if webView?.url == url, webView?.isLoading == false {
                    let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                    print(
                        "IPB_PENDING opened in the first server by itself after \(seconds) s: \(webView?.title ?? "")")
                } else if left == 0 {
                    print("IPB_PENDING not opened (url=\(webView?.url?.host ?? "nil"))")
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { check(left - 1) }
                }
            }
            check(120)
        } catch {
            print("IPB_PENDING key refused: \(error.localizedDescription)")
        }
    }

    /// Lab (regression test): «Update» with a new key for the same server tries it first. The saved
    /// key comes from Documents/lab-key.txt (added if the phone has no server), the new one from
    /// Documents/lab-next.txt (both files are deleted on reading). Printed as IPB_KEYTRIAL lines: the chip,
    /// the route, whether the stored profile still holds the saved key, the «did not connect» dialog, then
    /// a page through the profile. No key material is printed.
    func labKeyTrial() {
        guard ProcessInfo.processInfo.arguments.contains("-labkeytrial") else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        func take(_ name: String) -> String? {
            let file = docs.appendingPathComponent(name)
            defer { try? FileManager.default.removeItem(at: file) }
            return try? String(contentsOf: file, encoding: .utf8)
        }
        let saved = take("lab-key.txt")
        guard let next = take("lab-next.txt"), let candidate = try? AccessKey.decode(next) else {
            print("IPB_KEYTRIAL needs Documents/lab-next.txt with a key")
            return
        }
        if ProfileStore.shared.profiles.isEmpty, let saved, let base = try? AccessKey.decode(saved),
            let stored = try? ProfileStore.shared.insertNew(base)
        {
            use(stored.id)
        }
        let started = Date()
        func seconds() -> String { String(format: "%.0f", Date().timeIntervalSince(started)) }
        func state() -> String {
            if case .verified(let ip) = TunnelController.shared.state { return "verified \(ip)" }
            return "\(TunnelController.shared.state)"
        }
        func whenVerified(_ left: Int, _ then: @escaping () -> Void) {
            if ready { return then() }
            guard left > 0 else { return print("IPB_KEYTRIAL t=\(seconds()) not verified: \(state())") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { whenVerified(left - 1, then) }
        }
        whenVerified(60) { [weak self] in
            guard let self, let profile = ProfileStore.shared.active,
                ProfileStore.shared.existing(for: candidate)?.id == profile.id
            else { return print("IPB_KEYTRIAL the new key is not for the active server") }
            let before = profile.links
            print("IPB_KEYTRIAL t=\(seconds()) saved key: \(state()) · \(TunnelController.shared.verificationTitle)")
            let shown = TunnelController.shared.onKeyTrialFailed
            TunnelController.shared.onKeyTrialFailed = { tried, id in
                print("IPB_KEYTRIAL t=\(seconds()) dialog «\(L("key.trial.failed.title"))»")
                shown?(tried, id)
            }
            TunnelController.shared.tryKey(candidate, for: profile.id)
            self.use(profile.id)
            var last = ""
            func watch(_ left: Int) {
                let links = ProfileStore.shared.profiles.first { $0.id == profile.id }?.links
                let line = "\(TunnelController.shared.verificationTitle) · \(state()) · stored=\(links == before ? "saved key" : "new key")"
                if line != last {
                    print("IPB_KEYTRIAL t=\(seconds()) \(line)")
                    last = line
                }
                guard left > 0 else { return page() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { watch(left - 1) }
            }
            func page() {
                let url = URL(string: "https://example.com/?ipb=" + UUID().uuidString.prefix(8))!
                let asked = Date()
                self.navigate(url)
                func loaded(_ left: Int) {
                    if self.webView?.url == url, self.webView?.isLoading == false, self.webView?.title?.isEmpty == false {
                        print("IPB_KEYTRIAL t=\(seconds()) page «\(self.webView?.title ?? "")» in \(String(format: "%.1f", Date().timeIntervalSince(asked))) s")
                    } else if left == 0 {
                        print("IPB_KEYTRIAL t=\(seconds()) page not loaded: \(state())")
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { loaded(left - 1) }
                    }
                }
                loaded(40)
            }
            watch(70)
        }
    }

    /// Lab: once verified, try every masked kind on its own and print where each exits.
    func labProbeKinds() {
        guard ProcessInfo.processInfo.arguments.contains("-probekinds") else { return }
        guard ready else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.labProbeKinds() }
            return
        }
        TunnelController.shared.witnessKinds { results in
            print("IPB_KINDS " + results.map { "\($0.kind)=\($0.ip ?? "no-answer")" }.joined(separator: " "))
        }
    }

    /// Lab: the «key for a new device» / «revoke» buttons' code against the active server.
    func labManage() {
        guard ProcessInfo.processInfo.arguments.contains("-labmanage"), let p = ProfileStore.shared.active else {
            return
        }
        Task {
            do {
                let before = try await ServerInstaller.devices(p)
                let links = try await ServerInstaller.addDevice(p, name: "lab-extra")
                let added = try await ServerInstaller.devices(p)
                let key = AccessKey.encode(name: p.name, exit: p.exitIPv4, links: links)
                let decoded = try AccessKey.decode(key)
                try await ServerInstaller.revoke(p, device: "lab-extra")
                let after = try await ServerInstaller.devices(p)
                print(
                    "IPB_MANAGE before=\(before.count) added=\(added.contains("lab-extra")) newKeyKinds=\(decoded.kinds) revoked=\(!after.contains("lab-extra")) after=\(after.count)"
                )
            } catch {
                print("IPB_MANAGE failed \(error.localizedDescription.replacingOccurrences(of: "\n", with: " ⏎ "))")
            }
        }
    }

    /// Lab: verify expanded vs collapsed chrome layout, nested overflow scrollers, real input keyboard, and viewport metrics.
    func labChrome() {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-labchrome") || args.contains("-labchrome-collapsed") || args.contains("-labchrome-nested") else { return }
        labChromeActive = true
        let wantCollapsed = args.contains("-labchrome-collapsed")
        let nestedMode = args.contains("-labchrome-nested")
        if ProfileStore.shared.profiles.isEmpty {
            let demo1 = ServerProfile(
                name: "My server", links: ["hy2://demo:pass@203.0.113.10:443/?sni=example.net&obfs=salamander&obfs-password=x#HOP"],
                exitIPv4: "203.0.113.10", origin: .imported)
            let demo2 = ServerProfile(
                name: "Second server", links: ["hy2://demo:pass@203.0.113.11:443/?sni=example.net&obfs=salamander&obfs-password=x#HOP"],
                exitIPv4: "203.0.113.11", origin: .imported)
            _ = try? ProfileStore.shared.upsert(demo1)
            _ = try? ProfileStore.shared.upsert(demo2)
            ProfileStore.shared.activeID = demo1.id
            updateChromeMetadata()
        }
        let c = WKWebViewConfiguration()
        PageScrollObserver.install(in: c.userContentController, owner: self)
        let w = makeWebView(c)
        switchTo(w)
        showWeb()
        address.text = "example.com"
        let paras = (1...55).map { "<p>Message \($0) — testing full-screen scrolling content area in IPSurf.</p>" }.joined()
        let meterJS = """
        <script>
        function upd(){
          var f=document.getElementById('feed');
          var el=document.getElementById('stat');
          if(el) el.textContent='height '+window.innerHeight+', y '+Math.round(window.scrollY)+', list '+(f?Math.round(f.scrollTop):0);
        }
        window.addEventListener('resize',upd);
        window.addEventListener('scroll',upd,{passive:true});
        document.addEventListener('scroll',upd,{capture:true,passive:true});
        setInterval(upd,250); upd();
        </script>
        """
        let html: String
        if nestedMode {
            html = """
            <!doctype html><html><head><meta name='viewport' content='width=device-width,initial-scale=1,viewport-fit=cover'>
            <style>
            html,body{margin:0;padding:0;height:100%;overflow:hidden;font:16px/1.5 -apple-system;background:#fff;color:#111}
            #shell{display:flex;flex-direction:column;height:100dvh}
            #hdr{flex:0 0 44px;background:#1a73e8;color:#fff;display:flex;align-items:center;justify-content:space-between;padding:0 16px;font-weight:600}
            #stat{font-size:12px;font-weight:400;opacity:.95}
            #feed{flex:1 1 auto;overflow-y:auto;-webkit-overflow-scrolling:touch;padding:12px 16px}
            #ftr{flex:0 0 52px;background:#f1f3f4;border-top:1px solid #ddd;display:flex;align-items:center;padding:6px 12px}
            #composer{width:100%;height:36px;font-size:16px;padding:0 12px;border:1px solid #ccc;border-radius:18px}
            </style></head><body>
            <div id='shell'>
              <div id='hdr'><span>Nested scrolling</span><span id='stat'>height 0, y 0, list 0</span></div>
              <div id='feed'>\(paras)</div>
              <div id='ftr'><input id='composer' placeholder='Website input' aria-label='Website input'></div>
            </div>\(meterJS)</body></html>
            """
        } else {
            html = """
            <!doctype html><html><head><meta name='viewport' content='width=device-width,initial-scale=1,viewport-fit=cover'>
            <style>
            body{margin:0;padding:56px 16px 76px;font:16px/1.5 -apple-system;background:#fff;color:#111}
            #hdr{position:fixed;top:0;left:0;right:0;height:44px;background:#1a73e8;color:#fff;display:flex;align-items:center;justify-content:space-between;padding:0 16px;font-weight:600;z-index:10}
            #stat{font-size:12px;font-weight:400;opacity:.95}
            #ftr{position:fixed;bottom:0;left:0;right:0;height:52px;background:#f1f3f4;border-top:1px solid #ddd;display:flex;align-items:center;padding:6px 12px;z-index:10}
            #composer{width:100%;height:36px;font-size:16px;padding:0 12px;border:1px solid #ccc;border-radius:18px}
            </style></head><body>
            <div id='hdr'><span>Document scrolling</span><span id='stat'>height 0, y 0, list 0</span></div>
            \(paras)
            <div id='ftr'><input id='composer' placeholder='Website input' aria-label='Website input'></div>
            \(meterJS)</body></html>
            """
        }
        w.loadHTMLString(html, baseURL: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak w] in
            guard let self, let w else { return }
            self.currentStatusSymbol = "checkmark.shield.fill"
            self.currentStatusColor = .systemGreen
            self.updateChromeMetadata()
            if wantCollapsed {
                w.scrollView.setContentOffset(CGPoint(x: 0, y: 260), animated: false)
                self.chromeScroll.reset(collapsed: true)
                self.syncChromeLayout(animated: false)
            } else {
                self.chromeScroll.reset(collapsed: false)
                self.syncChromeLayout(animated: false)
            }
        }
    }

    /// Lab: open a page once the exit is verified and print its visible text after 25 s.
    func labOpen(_ url: URL) {
        guard ready else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.labOpen(url) }
            return
        }
        navigate(url)
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            self?.webView?.evaluateJavaScript("document.body ? document.body.innerText : ''") { value, _ in
                let probe = "({sw: 'serviceWorker' in navigator, shared: typeof SharedWorker, idb: typeof indexedDB})"
                self?.webView?.evaluateJavaScript("JSON.stringify(\(probe))") { p, _ in
                    print(
                        "IPB_LABPAGE \(url.absoluteString) features=\(p ?? "?") text=\(((value as? String) ?? "").replacingOccurrences(of: "\n", with: " | "))"
                    )
                }
            }
        }
    }

    /// Lab (1.0.5). `-labdevicekey`: this device's public key line. `-labdirect`: switch to «Напрямую».
    /// `-labsub @/path [n]`: add the subscription whose link is in the file (never on a command line) through the
    /// active profile's proven door, print its servers' names and doors, and with n make a profile on its n-th
    /// server and switch to it. `-labassign <server name>`: change the active profile's server, as the picker does.
    /// `-labseen`: what the location services say about the verified exit. `-labuse <profile>`: switch to it.
    /// Printed as IPB_V2 lines.
    func labV2() {
        let args = ProcessInfo.processInfo.arguments
        let store = ProfileStore.shared
        if args.contains("-labdevicekey") { print("IPB_V2 devicekey \((try? DeviceKey.publicLine()) ?? "error")") }
        if let i = args.firstIndex(of: "-labuse"), i + 1 < args.count,
            let p = store.profiles.first(where: { $0.title == args[i + 1] })
        {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { ProfileStore.requestSwitch(to: p.id) }
        }
        if args.contains("-labdirect"), let d = store.directProfile {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                ProfileStore.requestSwitch(to: d.id)
                print("IPB_V2 direct switched profiles=\(store.profiles.count)")
                self.pendingSelfTest = true
            }
        }
        func whenProven(_ waited: Int = 0, _ then: @escaping () -> Void) {
            if TunnelController.shared.provenDoor != nil { then(); return }
            guard waited < 90 else { print("IPB_V2 no proven door after 90 s"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { whenProven(waited + 1, then) }
        }
        if let i = args.firstIndex(of: "-labsub"), i + 1 < args.count, args[i + 1].hasPrefix("@") {
            let file = String(args[i + 1].dropFirst())
            let pick = i + 2 < args.count ? Int(args[i + 2]) : nil
            whenProven {
                Task { @MainActor in
                    let text = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
                    guard let url = Subscriptions.link(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                        print("IPB_V2 sub: no link in the file")
                        return
                    }
                    let started = Date()
                    do {
                        let source = try await Subscriptions.refresh(nil, url: url)
                        let servers = store.servers(of: source.id)
                        print("IPB_V2 sub ok seconds=\(Int(Date().timeIntervalSince(started))) title=\(source.name) hours=\(source.hours) servers=\(servers.count)")
                        for (n, s) in servers.enumerated() {
                            print("IPB_V2 sub server \(n) \(s.name) doors=\(s.doorNames.joined(separator: ","))")
                        }
                        if let pick, pick < servers.count {
                            let p = try store.newProfile(named: servers[pick].name, server: servers[pick].id)
                            ProfileStore.requestSwitch(to: p.id)
                            print("IPB_V2 sub profile \(p.title) on \(servers[pick].name)")
                            self.pendingSelfTest = true
                        }
                    } catch {
                        print("IPB_V2 sub failed \(error.localizedDescription)")
                    }
                }
            }
        }
        if let i = args.firstIndex(of: "-labassign"), i + 1 < args.count {
            let name = args[i + 1]
            whenProven {
                guard let p = store.active, let s = store.servers.first(where: { $0.name == name }) else {
                    print("IPB_V2 assign: no server \(name)")
                    return
                }
                do {
                    let moved = try store.assign(p.id, server: s.id)
                    ProfileStore.requestSwitch(to: p.id)
                    print("IPB_V2 assign profile=\(moved.title) server=\(s.name) store-kept=\(moved.dataStoreID == p.dataStoreID)")
                    self.pendingSelfTest = true
                } catch {
                    print("IPB_V2 assign failed \(error.localizedDescription)")
                }
            }
        }
        if args.contains("-labseen") {
            func seen(_ waited: Int) {
                if case .verified(let ip) = TunnelController.shared.state, let l = Region.shared.located(ip) {
                    print("IPB_V2 seen ip=\(ip) country=\(l.country) votes=\(l.votes)/\(l.total) zone=\(l.zone) google=\(l.google ?? "-")")
                    return
                }
                guard waited < 120 else { print("IPB_V2 seen: nothing after 120 s"); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { seen(waited + 1) }
            }
            seen(0)
        }
    }
}
#endif
