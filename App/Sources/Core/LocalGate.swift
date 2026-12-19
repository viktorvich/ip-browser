import Foundation
import Network

/// The loopback door WebKit is configured with (`WKWebsiteDataStore.proxyConfigurations`,
/// `allowFailover = false`). Its port and credentials stay the same for the whole app session
/// while the tunnel core behind it restarts or switches servers, because WebKit applies a
/// proxy only to a data store configured before its first load.
///
/// Two roles with separate credentials: the browser (website CONNECTs, allowed only while the
/// gate is open) and the exit witness (only the IP-echo hosts). Other apps on the phone can
/// reach 127.0.0.1 too; without the session credential they get 407.
///
/// Every profile's website store carries its own browser credential, and the gate is open for
/// one profile at a time: a page, a worker or a leftover connection of another profile can
/// never ride the active profile's server.
///
/// Behind the gate the core has one door per masked kind. A page passes only through a door
/// whose own exit was verified to be the profile's address since this core started (the
/// TunnelController's witness, per kind). The core answers a CONNECT before it has reached
/// anything, so a door is trusted with a connection only once the site's first bytes came
/// back through it ("commit"). Until then the gate keeps what the browser sent and gives it to
/// the next verified door if this one closes without an answer and what it got cannot have had an
/// effect at the site (`isReplaySafe`), or, for a TLS handshake, also runs the next door alongside a
/// door that stays silent for longer than it should. A door that lost a
/// connection is tried last and reported, and the witness re-checks it.
///
/// A connection the browser keeps open (HTTP/2) cannot be handed over: when a request through it
/// hears nothing for longer than its door's patience while nothing at all comes through that door,
/// the gate checks that channel's responsiveness and can reopen the stalled connection
/// through an already verified, responding alternative.
final class LocalGate {
    struct Upstream: Equatable {
        let port: Int
        let authorization: String
        /// How long the site's first answer may take through this door before the next door
        /// is tried alongside it (TLS only).
        let patience: TimeInterval
    }

    struct StallCheck {
        let port: Int
        let alternatives: [Int]
        let timeout: TimeInterval
    }

    private struct PendingStall {
        let id = UUID()
        let started: TimeInterval
    }

    private struct StallCooldown {
        let until: TimeInterval
        let lastReply: TimeInterval
    }

    private enum ListenerProblem: Error { case unexpectedPort, cancelled, unresponsive }

    private struct ListenerCheck {
        let connection: NWConnection
        let header: Data
        let deadline: DispatchWorkItem
    }

    enum Admission: Equatable {
        case through([Upstream])
        case wait, refuse
    }

    /// The IP-echo hosts, and the location services asked once per exit address (Region).
    static let witnessHosts: Set<String> = Set([
        "checkip.amazonaws.com:443", "api.ipify.org:443", "ipv4.icanhazip.com:443",
    ]).union(Region.services.map { $0.url.host! + ":443" })

    /// How long a page's CONNECT waits for its profile's route to be verified.
    var holdLimit: TimeInterval = 12

    private let queue = DispatchQueue(label: "app.ipbrowser.gate", qos: .userInitiated)
    private var listener: NWListener?
    private var starting: ((Result<ProxyConfiguration, Error>) -> Void)?
    private var inForeground = true
    private var listening = false
    private var listenerCheck: ListenerCheck?
    private var reopenTask: DispatchWorkItem?
    private var reopenDelay: TimeInterval = 0.25
    var availabilityChanged: ((Bool) -> Void)?
    private var bridges: [UUID: Bridge] = [:]
    private let witnessPassword = UUID().uuidString + UUID().uuidString
    /// Browser credentials of this app run: Basic authorization -> profile.
    private var profileOf: [String: UUID] = [:]
    private var passwords: [UUID: String] = [:]
    /// The profile the tunnel runs for, and whether its pages may pass now.
    private var profile: UUID?
    private var open = false
    /// The core's doors (one per kind) and those verified, fastest first, with their latency.
    private var doors: [XrayEngine.Door] = []
    private var authorization = ""
    private var verified: [Int] = []
    private var latency: [Int: TimeInterval] = [:]
    private var held: [(bridge: Bridge, since: Date)] = []
    private(set) var port: NWEndpoint.Port?
    /// A connection failed before the site answered, or no door could carry it (nil).
    var upstreamFailure: ((Int?) -> Void)?
    /// A running website stream is stalled. Probe independently of the exit audit.
    var checkStall: ((StallCheck, @escaping (Set<Int>) -> Void) -> Void)?
    private var suspended: [Int: TimeInterval] = [:]
    private var deprioritized: [Int: TimeInterval] = [:]
    private var pendingStalls: [Int: PendingStall] = [:]
    private var cooldowns: [Int: StallCooldown] = [:]
    private var siteReplies: [Int: TimeInterval] = [:]
    private var availableDoors: [Int] {
        let active = verified.filter { suspended[$0] == nil }
        return active.filter { deprioritized[$0] == nil } + active.filter { deprioritized[$0] != nil }
    }
    private var sweepScheduled = false

    func start(completion: @escaping (Result<ProxyConfiguration, Error>) -> Void) {
        queue.async {
            self.starting = completion
            self.listen()
        }
    }

    /// WebKit keeps the proxy's original endpoint and credential for the lifetime of its data store.
    private func listen() {
        guard inForeground else { return }
        stopListening()
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port ?? .any)
            parameters.allowLocalEndpointReuse = true
            let next = try NWListener(using: parameters)
            listener = next
            next.stateUpdateHandler = { [weak self, weak next] state in
                guard let self, let next, self.listener === next else { return }
                switch state {
                case .ready:
                    guard let bound = next.port, self.port == nil || self.port == bound else {
                        self.listenerLost(ListenerProblem.unexpectedPort)
                        return
                    }
                    if self.port == nil { self.port = bound }
                    self.reopenTask?.cancel()
                    self.reopenTask = nil
                    self.reopenDelay = 0.25
                    self.setListening(true)
                    self.finishStart(.success(Self.proxy(port: bound, user: "witness", password: self.witnessPassword)))
                case .waiting:
                    if self.port != nil {
                        self.setListening(false)
                        self.scheduleListen(after: 2)
                    }
                case .failed(let error):
                    self.listenerLost(error)
                case .cancelled:
                    self.listenerLost(ListenerProblem.cancelled)
                default:
                    break
                }
            }
            next.newConnectionHandler = { [weak self, weak next] client in
                guard let self, let next, self.listener === next, self.bridges.count < 160 else {
                    client.cancel()
                    return
                }
                let id = UUID()
                let bridge = Bridge(client: client, queue: self.queue, gate: self) { [weak self] in
                    self?.bridges.removeValue(forKey: id)
                }
                self.bridges[id] = bridge
                bridge.start()
            }
            next.start(queue: queue)
        } catch {
            listenerLost(error)
        }
    }

    private func finishStart(_ result: Result<ProxyConfiguration, Error>) {
        guard let done = starting else { return }
        starting = nil
        DispatchQueue.main.async { done(result) }
    }

    private func setListening(_ value: Bool) {
        guard value != listening else { return }
        listening = value
        DispatchQueue.main.async { [weak self] in self?.availabilityChanged?(value) }
    }

    private func stopListening() {
        cancelListenerCheck()
        reopenTask?.cancel()
        reopenTask = nil
        let previous = listener
        listener = nil
        previous?.cancel()
        setListening(false)
    }

    private func listenerLost(_ error: Error) {
        stopListening()
        if port == nil {
            finishStart(.failure(error))
            return
        }
        scheduleListen(after: reopenDelay)
        reopenDelay = min(reopenDelay * 2, 8)
    }

    private func scheduleListen(after delay: TimeInterval) {
        guard inForeground, reopenTask == nil else { return }
        let task = DispatchWorkItem { [weak self] in self?.listen() }
        reopenTask = task
        queue.asyncAfter(deadline: .now() + delay, execute: task)
    }

    /// Keep the published endpoint available while WebKit has work in the background.
    /// When the app returns, check our actual accept path before trusting listener state.
    func setForeground(_ value: Bool) {
        queue.async {
            guard self.inForeground != value else { return }
            self.inForeground = value
            if value {
                self.checkListener()
            } else {
                self.cancelListenerCheck()
                self.reopenTask?.cancel()
                self.reopenTask = nil
            }
        }
    }

    func resumeListening() {
        queue.async {
            guard !self.listening else { return }
            self.checkListener()
        }
    }

    private func checkListener() {
        guard inForeground, listenerCheck == nil else { return }
        guard let port, listener != nil else {
            listen()
            return
        }
        setListening(false)
        // Send only a fresh marker. The check can succeed solely when our own Bridge sees it.
        // A TCP connection or bytes returned by an unrelated listener do not establish readiness.
        let header = Data("IPSurf listener \(UUID().uuidString)".utf8)
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let deadline = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection, self.listenerCheck?.connection === connection else { return }
            self.listenerLost(ListenerProblem.unresponsive)
        }
        listenerCheck = ListenerCheck(connection: connection, header: header, deadline: deadline)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.listenerCheck?.connection === connection else { return }
            switch state {
            case .ready:
                connection.send(content: header + Data("\r\n\r\n".utf8), completion: .idempotent)
            case .waiting(.posix(.ECONNREFUSED)), .failed(.posix(.ECONNREFUSED)):
                // A refused loopback connection has already proved the port is not accepting.
                // Network may leave the connection in .waiting indefinitely.
                self.listen()
            case .failed(let error):
                self.listenerLost(error)
            default:
                break
            }
        }
        queue.asyncAfter(deadline: .now() + 1, execute: deadline)
        connection.start(queue: queue)
    }

    private func cancelListenerCheck() {
        let check = listenerCheck
        listenerCheck = nil
        check?.deadline.cancel()
        check?.connection.cancel()
    }

    fileprivate func acceptListenerCheck(_ header: Data) -> Bool {
        guard let check = listenerCheck, check.header == header else { return false }
        cancelListenerCheck()
        reopenTask?.cancel()
        reopenTask = nil
        setListening(true)
        return true
    }

    #if DEBUG
    func interruptListenerForTesting(reportFailure: Bool = true) {
        queue.async {
            if !reportFailure { self.listener?.stateUpdateHandler = nil }
            self.listener?.cancel()
        }
    }
    #endif

    private static func proxy(port: NWEndpoint.Port, user: String, password: String) -> ProxyConfiguration {
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.allowFailover = false
        proxy.excludedDomains = []
        proxy.matchDomains = []
        proxy.applyCredential(username: user, password: password)
        return proxy
    }

    /// The proxy of one profile's website store (main thread; once per profile per app run:
    /// WebKit takes a store's proxy only before its first load).
    func browserProxy(for profile: UUID) -> ProxyConfiguration? {
        guard let port else { return nil }
        let password = queue.sync { () -> String in
            if let existing = passwords[profile] { return existing }
            let created = UUID().uuidString + UUID().uuidString
            passwords[profile] = created
            profileOf[Self.basic(Self.user(profile), created)] = profile
            return created
        }
        return Self.proxy(port: port, user: Self.user(profile), password: password)
    }

    private static func user(_ profile: UUID) -> String { "p-" + profile.uuidString.prefix(8).lowercased() }
    private static func basic(_ user: String, _ password: String) -> String {
        "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }

    func credential(for space: URLProtectionSpace, profile: UUID) -> URLCredential? {
        guard space.isProxy(), space.host == "127.0.0.1", space.port == Int(port?.rawValue ?? 0),
            let password = queue.sync(execute: { passwords[profile] })
        else { return nil }
        return URLCredential(user: Self.user(profile), password: password, persistence: .forSession)
    }

    /// A replacement core starts with no verified door. In-flight streams belong to the old
    /// core, but requests still waiting for the active profile can use the replacement.
    func setUpstream(_ running: XrayEngine.Running?) {
        queue.async {
            self.doors = running?.doors ?? []
            self.authorization = running?.authorization ?? ""
            self.verified = []
            self.latency = [:]
            self.suspended = [:]
            self.deprioritized = [:]
            self.pendingStalls = [:]
            self.cooldowns = [:]
            self.siteReplies = [:]
            if running == nil {
                for bridge in Array(self.bridges.values) where bridge.isWitness || bridge.admittedThrough {
                    bridge.stop()
                }
            }
        }
    }

    /// The doors pages may use now, best first.
    func verifiedPorts() -> [Int] { queue.sync { availableDoors } }

    /// The doors whose exit the witness saw as the profile's address, fastest first, with the
    /// time the witness took through each.
    func setVerified(_ list: [(port: Int, seconds: TimeInterval)], observedAt: [Int: TimeInterval] = [:]) {
        queue.async {
            let known = list.filter { item in self.doors.contains { $0.port == item.port } }
            let revoked = Set(self.verified).subtracting(known.map(\.port))
            self.verified = known.map(\.port)
            if !revoked.isEmpty {
                for bridge in Array(self.bridges.values) where !bridge.isWitness {
                    bridge.revokeDoors(revoked)
                }
                for port in revoked {
                    self.pendingStalls.removeValue(forKey: port)
                    self.cooldowns.removeValue(forKey: port)
                    self.siteReplies.removeValue(forKey: port)
                }
            }
            // A proof collected before suspension cannot restore the door just because it arrived later.
            self.suspended = self.suspended.filter { port, since in
                self.verified.contains(port) && (observedAt[port] ?? 0) <= since
            }
            self.deprioritized = self.deprioritized.filter { port, since in
                self.verified.contains(port) && (observedAt[port] ?? 0) <= since
            }
            self.latency = Dictionary(known.map { ($0.port, $0.seconds) }, uniquingKeysWith: { first, _ in first })
            self.release()
            self.sweep()
        }
    }

    fileprivate func scheduleSweep() {
        guard !sweepScheduled else { return }
        sweepScheduled = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.sweepScheduled = false
            self?.sweep()
        }
    }

    /// Recent site traffic distinguishes a silent check from a silent route.
    func heardWebsite(since: TimeInterval) -> Bool {
        queue.sync { siteReplies.values.contains { $0 >= since } }
    }

    /// The verified doors through which a site's bytes arrived since `since` (system uptime): a slow link
    /// full of a download keeps them working while a witness round times out on it.
    func carryingDoors(since: TimeInterval) -> [Int] {
        queue.sync { verified.filter { (siteReplies[$0] ?? -.infinity) >= since } }
    }

    /// Withdraw every verified door except these, keeping their measured times.
    func keepVerified(_ ports: Set<Int>) {
        queue.async {
            let kept = self.verified.filter { ports.contains($0) }.map { (port: $0, seconds: self.latency[$0] ?? 1) }
            self.setVerified(kept)
        }
    }

    /// Pages are exchanging bytes: a connection still choosing its door after the browser spoke, or bytes
    /// either way in the last 5 s. A fresh core would end them, so a rebuild waits (regression test).
    func pagesBusy() -> Bool {
        queue.sync {
            let now = ProcessInfo.processInfo.systemUptime
            return bridges.values.contains { bridge in
                !bridge.isWitness && (bridge.choosing || (bridge.admittedThrough && now - bridge.activeAt < 5))
            }
        }
    }

    fileprivate func siteAnswered(on port: Int) {
        guard verified.contains(port) else { return }
        siteReplies[port] = ProcessInfo.processInfo.systemUptime
        deprioritized.removeValue(forKey: port)
    }

    private func sweep() {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        var byPort: [Int: [Bridge]] = [:]
        for bridge in bridges.values where !bridge.isWitness {
            if let port = bridge.committedPort { byPort[port, default: []].append(bridge) }
        }
        guard !byPort.isEmpty else { return }
        let available = availableDoors
        for (port, list) in byPort {
            let patience = Self.patience(after: latency[port])
            if !available.contains(port) {
                guard !available.isEmpty else { continue }
                for bridge in list where now.timeIntervalSince(bridge.heardAt) > patience { bridge.stop() }
                continue
            }
            let alternatives = available.filter { $0 != port }
            let heard = list.map(\.heardAt).max() ?? .distantPast
            guard pendingStalls[port] == nil,
                let asked = list.compactMap(\.askedAt).min(),
                now.timeIntervalSince(max(heard, asked)) > max(2, patience),
                let probe = checkStall
            else { continue }
            let lastReply = siteReplies[port] ?? 0
            if let cooldown = cooldowns[port], uptime < cooldown.until, lastReply <= cooldown.lastReply { continue }
            let pending = PendingStall(started: uptime)
            pendingStalls[port] = pending
            let timeout = min(8, max(2.5, 2.5 * (latency[port] ?? 1)))
            let check = StallCheck(port: port, alternatives: alternatives, timeout: timeout)
            DispatchQueue.main.async { [weak self] in
                probe(check) { responding in
                    self?.queue.async { [weak self] in self?.applyStall(check, pending: pending, responding: responding) }
                }
            }
        }
        scheduleSweep()
    }

    private func applyStall(_ check: StallCheck, pending: PendingStall, responding: Set<Int>) {
        let port = check.port
        guard pendingStalls[port]?.id == pending.id else { return }
        pendingStalls.removeValue(forKey: port)
        let lastReply = siteReplies[port] ?? 0
        let healthy = responding.contains(port) || lastReply >= pending.started
        // A successful check cools down this stall. Subsequent site bytes allow a new stall to be checked.
        cooldowns[port] = StallCooldown(
            until: ProcessInfo.processInfo.systemUptime + (healthy ? 60 : 5), lastReply: lastReply)
        guard !healthy, availableDoors.contains(port) else { return }
        let canSwitch = availableDoors.contains { other in
            other != port && (responding.contains(other) || (siteReplies[other] ?? 0) >= pending.started)
        }
        if canSwitch {
            suspended[port] = ProcessInfo.processInfo.systemUptime
            release()
            sweep()
        }
        DispatchQueue.main.async { [weak self] in self?.upstreamFailure?(canSwitch ? port : nil) }
    }

    /// The profile the tunnel runs for, open or still being verified (nil = none). Every
    /// website connection of any other profile is cut; while not open, its own pages wait.
    func setProfile(_ id: UUID?, open: Bool) {
        queue.async {
            self.profile = id
            self.open = open && id != nil
            for bridge in Array(self.bridges.values) where !bridge.isWitness {
                let foreign = id == nil || bridge.profile != id
                if foreign || (!self.open && bridge.admittedThrough) { bridge.stop() }
            }
            self.release()
        }
    }

    /// A door lost a connection before the site answered through it: try it last from now on
    /// and let the witness look at it.
    fileprivate func doorFailed(_ port: Int) {
        if verified.contains(port) { deprioritized[port] = ProcessInfo.processInfo.systemUptime }
        DispatchQueue.main.async { self.upstreamFailure?(port) }
    }

    /// No verified door could carry a connection.
    fileprivate func routeFailed() { DispatchQueue.main.async { self.upstreamFailure?(nil) } }

    fileprivate func hold(_ bridge: Bridge) {
        held.append((bridge, Date()))
        queue.asyncAfter(deadline: .now() + holdLimit) { [weak self, weak bridge] in
            guard let self, let bridge, let i = self.held.firstIndex(where: { $0.bridge === bridge }) else { return }
            self.held.remove(at: i)
            bridge.admit()
        }
    }

    /// Held CONNECTs go on once their profile is open with a verified door (or are refused).
    private func release() {
        guard !held.isEmpty, open, !availableDoors.isEmpty else { return }
        let waiting = held
        held.removeAll()
        for item in waiting { item.bridge.admit() }
    }

    func closeAll() { queue.async { self.closeAll(includingWitness: true) } }

    private func closeAll(includingWitness: Bool) {
        for bridge in Array(bridges.values) where includingWitness || !bridge.isWitness { bridge.stop() }
    }

    /// Which role an authorization is: the witness, a profile's browser, or nothing (407).
    fileprivate func role(of authorization: String) -> (witness: Bool, profile: UUID?)? {
        if authorization == Self.basic("witness", witnessPassword) { return (true, nil) }
        if let p = profileOf[authorization] { return (false, p) }
        return nil
    }

    /// Where a CONNECT may go: the witness through any door (verified first; it only reaches the
    /// IP-echo and time-zone services), a page only through verified doors of the open profile;
    /// the active profile's pages wait while its exit is being verified.
    fileprivate func admission(witness: Bool, profile: UUID?, mayWait: Bool) -> Admission {
        Self.admission(
            witness: witness, profile: profile, mayWait: mayWait, activeProfile: self.profile, open: open,
            doors: doors.map(\.port), verified: availableDoors, latency: latency, authorization: authorization)
    }

    /// The admission rule itself, without state (unit-tested).
    static func admission(
        witness: Bool, profile: UUID?, mayWait: Bool, activeProfile: UUID?, open: Bool, doors: [Int],
        verified: [Int], latency: [Int: TimeInterval], authorization: String
    ) -> Admission {
        func upstream(_ port: Int) -> Upstream {
            Upstream(port: port, authorization: authorization, patience: patience(after: latency[port]))
        }
        if witness {
            let ordered = verified + doors.filter { !verified.contains($0) }
            return ordered.isEmpty ? .refuse : .through(ordered.map(upstream))
        }
        guard let profile, profile == activeProfile else { return .refuse }
        if open, !verified.isEmpty { return .through(verified.map(upstream)) }
        return mayWait ? .wait : .refuse
    }

    /// Bytes that may be sent to a site a second time: TLS handshake records only (a ClientHello: nothing
    /// has happened at the site before its answer; early application data is not), or one request of an
    /// idempotent HTTP method (RFC 9110 9.2.2). A plain POST and anything after it are never repeated.
    static func isReplaySafe(_ data: Data) -> Bool { isHandshakeOnly(data) || isIdempotentRequest(data) }

    static func isHandshakeOnly(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return false }
        var offset = 0
        while offset < bytes.count {
            guard bytes[offset] == 0x16 else { return false }
            guard offset + 5 <= bytes.count else { return true }  // the rest of this record is still coming
            offset += 5 + (Int(bytes[offset + 3]) << 8 | Int(bytes[offset + 4]))
        }
        return true
    }

    static func isIdempotentRequest(_ data: Data) -> Bool {
        guard let space = data.firstIndex(of: 0x20), space - data.startIndex <= 8,
            let method = String(data: data[data.startIndex..<space], encoding: .ascii),
            ["GET", "HEAD", "OPTIONS", "TRACE"].contains(method)
        else { return false }
        // exactly one request, nothing pipelined after it
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return true }
        return end.upperBound == data.endIndex
    }

    /// A TLS server answers a ClientHello within about the time the witness's whole request
    /// took through the same door; twice that, within 1.5-6 s, before the next door joins in.
    static func patience(after witnessSeconds: TimeInterval?) -> TimeInterval {
        guard let witnessSeconds else { return 3 }
        return min(max(witnessSeconds * 2, 1.5), 6)
    }
}

/// One browser connection: the CONNECT request, the admission, then the doors tried for it
/// until one carries the site's answer.
private final class Bridge {
    /// One try through one door of the core.
    private final class Attempt {
        let upstream: LocalGate.Upstream
        let connection: NWConnection
        /// The core accepted the CONNECT: what the browser sent goes to this door too.
        var accepted = false
        var sent = 0
        var sending = false
        var patienceArmed = false
        init(upstream: LocalGate.Upstream, connection: NWConnection) {
            self.upstream = upstream
            self.connection = connection
        }
    }

    private static let replayLimit = 256 * 1024

    private let client: NWConnection
    private let queue: DispatchQueue
    private weak var gate: LocalGate?
    private let finish: () -> Void
    private var header = Data()
    private var stopped = false
    private var waited = false
    private var target = ""
    /// What the browser sent before a door was committed (bounded to `replayLimit`; replayed only while safe).
    private var pending = Data()
    private var replayable = true
    private var singleRecipient = false
    private var readPaused = false
    /// A door that closed before answering was given one more try (when it was the only one left).
    private var retried = false
    private var candidates: [LocalGate.Upstream] = []
    private var attempts: [Attempt] = []
    private var committed: Attempt?
    private(set) var isWitness = false
    /// The door carrying this connection once committed, when it last sent anything, and since when
    /// the browser has been waiting for it (nil = not waiting).
    private(set) var committedPort: Int?
    private(set) var heardAt = Date()
    private(set) var askedAt: Date?
    /// The browser was told «connected» (a door was chosen for it).
    private(set) var admittedThrough = false
    /// When the browser or the site last sent bytes through this connection (system uptime).
    private(set) var activeAt = ProcessInfo.processInfo.systemUptime
    private var spoke = false
    /// The browser has spoken and no door has answered yet.
    var choosing: Bool { !stopped && admittedThrough && committed == nil && spoke }
    /// The profile whose page opened this connection (nil for the witness).
    private(set) var profile: UUID?

    init(client: NWConnection, queue: DispatchQueue, gate: LocalGate, finish: @escaping () -> Void) {
        self.client = client
        self.queue = queue
        self.gate = gate
        self.finish = finish
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.stop() }
        }
        client.start(queue: queue)
        // WebKit may open an idle local socket and never send CONNECT, and a connection whose
        // doors all stay silent must end too.
        queue.asyncAfter(deadline: .now() + 40) { [weak self] in
            guard let self, self.committed == nil else { return }
            if self.admittedThrough { self.gate?.routeFailed() }
            self.stop()
        }
        readHeader()
    }

    private func readHeader() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            guard let self, !self.stopped else { return }
            if let data { self.header.append(data) }
            guard self.header.count <= 32_768 else {
                self.reject(431)
                return
            }
            if let range = self.header.range(of: Data("\r\n\r\n".utf8)) {
                self.request(header: self.header[..<range.lowerBound], remainder: self.header[range.upperBound...])
            } else if done || error != nil {
                self.stop()
            } else {
                self.readHeader()
            }
        }
    }

    private func request(header: Data.SubSequence, remainder: Data.SubSequence) {
        if remainder.isEmpty, gate?.acceptListenerCheck(header) == true {
            stop()
            return
        }
        guard let text = String(data: header, encoding: .utf8) else {
            reject(400)
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3, first[0] == "CONNECT", first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0" else {
            reject(405)
            return
        }
        let auths = lines.dropFirst().filter { $0.lowercased().hasPrefix("proxy-authorization:") }
        guard auths.count == 1,
            let authorization = auths[0].split(separator: ":", maxSplits: 1).last?
                .trimmingCharacters(in: .whitespaces),
            let role = gate?.role(of: authorization)
        else {
            reject(407)
            return
        }
        let target = String(first[1])
        guard target.utf8.count < 300, !target.contains("@"), !target.contains("/"),
            let colon = target.lastIndex(of: ":"), let port = Int(target[target.index(after: colon)...]),
            (1...65535).contains(port)
        else {
            reject(400)
            return
        }
        isWitness = role.witness
        profile = role.profile
        if isWitness, !LocalGate.witnessHosts.contains(target.lowercased()) {
            reject(403)
            return
        }
        self.target = target
        pending = Data(remainder)
        self.header.removeAll()
        admit()
    }

    /// Ask the gate where this CONNECT may go (again after a wait).
    func admit() {
        guard !stopped, let gate else { return }
        let decision = gate.admission(witness: isWitness, profile: profile, mayWait: !waited)
        trace(decision)
        switch decision {
        case .refuse: reject(503)
        case .wait:
            waited = true
            gate.hold(self)
        case .through(let list):
            candidates = list
            // The browser sends its first bytes (a TLS ClientHello) only after «connected»; they
            // are kept until a door carries the answer.
            admittedThrough = true
            client.send(
                content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8),
                completion: .contentProcessed { [weak self] error in
                    guard let self, !self.stopped else { return }
                    if error != nil {
                        self.stop()
                        return
                    }
                    self.readClient()
                    self.tryNextDoor()
                })
        }
    }

    // MARK: doors

    /// Dial the next candidate door; with nothing left and nothing running, the connection ends.
    private func tryNextDoor() {
        guard !stopped, committed == nil else { return }
        guard !candidates.isEmpty, replayable else {
            if attempts.isEmpty {
                gate?.routeFailed()
                stop()
            }
            return
        }
        let upstream = candidates.removeFirst()
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredInterfaceType = .loopback
        let connection = NWConnection(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(upstream.port))!,
            using: parameters)
        let attempt = Attempt(upstream: upstream, connection: connection)
        attempts.append(attempt)
        connection.stateUpdateHandler = { [weak self, weak attempt] state in
            guard let self, let attempt, !self.stopped else { return }
            switch state {
            case .ready:
                let request =
                    "CONNECT \(self.target) HTTP/1.1\r\nHost: \(self.target)\r\n"
                    + "Proxy-Authorization: \(upstream.authorization)\r\n\r\n"
                connection.send(
                    content: Data(request.utf8),
                    completion: .contentProcessed { [weak self] error in
                        guard let self, !self.stopped else { return }
                        if error != nil {
                            self.lost(attempt)
                            return
                        }
                        self.readCoreReply(attempt)
                    })
            case .failed: self.lost(attempt)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    /// A TLS site answers the ClientHello at once; a door silent for longer than its patience
    /// after receiving the handshake gets the next door alongside (never for other protocols).
    private func armPatience(_ attempt: Attempt) {
        guard !attempt.patienceArmed else { return }
        attempt.patienceArmed = true
        queue.asyncAfter(deadline: .now() + attempt.upstream.patience) { [weak self, weak attempt] in
            guard let self, let attempt, !self.stopped, self.committed == nil, !self.singleRecipient,
                self.attempts.last === attempt, self.replayable, LocalGate.isHandshakeOnly(self.pending)
            else {
                return
            }
            if self.candidates.isEmpty { self.gate?.routeFailed() }
            self.tryNextDoor()
        }
    }

    /// Guarantee a single upstream recipient whenever non-handshake bytes arrive (or buffer reaches its limit):
    /// cancel any parallel speculative door BEFORE those bytes can ever be sent to more than one door.
    private func enforceSingleRecipient(disableReplay: Bool) {
        singleRecipient = true
        if disableReplay { replayable = false }
        guard attempts.count > 1 else { return }
        let keeper = attempts.first(where: { $0.accepted }) ?? attempts[0]
        for other in attempts where other !== keeper {
            other.connection.cancel()
        }
        attempts = [keeper]
    }

    /// The core's own reply to the CONNECT («200» comes before it reached anything).
    private func readCoreReply(_ attempt: Attempt, buffer: Data = Data()) {
        attempt.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
            [weak self, weak attempt] data, _, done, error in
            guard let self, let attempt, !self.stopped, self.attempts.contains(where: { $0 === attempt }) else {
                return
            }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: buffer[..<range.lowerBound], encoding: .utf8) ?? ""
                guard head.split(separator: " ").dropFirst().first == "200" else {
                    self.lost(attempt)
                    return
                }
                attempt.accepted = true
                self.forward(to: attempt)
                let rest = Data(buffer[range.upperBound...])
                if !rest.isEmpty { self.commit(attempt, first: rest) } else { self.awaitAnswer(attempt) }
            } else if done || error != nil || buffer.count > 16_384 {
                self.lost(attempt)
            } else {
                self.readCoreReply(attempt, buffer: buffer)
            }
        }
    }

    /// The site's first bytes through this door decide it.
    private func awaitAnswer(_ attempt: Attempt) {
        attempt.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
            [weak self, weak attempt] data, _, done, error in
            guard let self, let attempt, !self.stopped, self.attempts.contains(where: { $0 === attempt }) else {
                return
            }
            if let data, !data.isEmpty {
                self.commit(attempt, first: data)
            } else if done || error != nil {
                self.lost(attempt)
            } else {
                self.awaitAnswer(attempt)
            }
        }
    }

    /// A door closed or failed before the site answered through it.
    private func lost(_ attempt: Attempt) {
        guard let i = attempts.firstIndex(where: { $0 === attempt }) else { return }
        attempts.remove(at: i)
        attempt.connection.cancel()
        // What already went through this door may have reached the site: it is given to another door
        // only if that cannot have had an effect there.
        if attempt.sent > 0, !LocalGate.isReplaySafe(pending) { replayable = false }
        // The only door left closed before answering (a stream lost on the way, not a dead path - a dead path
        // is the stall probe's business): what may be repeated is tried through it once more, after a moment.
        if attempts.isEmpty, candidates.isEmpty, replayable, !retried {
            retried = true
            candidates = [attempt.upstream]
            queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.tryNextDoor() }
            return
        }
        gate?.doorFailed(attempt.upstream.port)
        #if DEBUG
        if !isWitness { print("IPB_GATE \(target) door \(attempt.upstream.port) lost before an answer") }
        #endif
        if attempts.isEmpty { tryNextDoor() }
    }

    private func commit(_ attempt: Attempt, first: Data) {
        guard committed == nil else { return }
        committed = attempt
        for other in attempts where other !== attempt {
            other.connection.cancel()
            // It was asked first and stayed silent while this one answered.
            gate?.doorFailed(other.upstream.port)
        }
        attempts = [attempt]
        pending = Data()
        attempt.sent = 0
        committedPort = attempt.upstream.port
        heardAt = Date()
        askedAt = nil
        if !isWitness { gate?.siteAnswered(on: attempt.upstream.port) }
        gate?.scheduleSweep()
        #if DEBUG
        if !isWitness { print("IPB_GATE \(target) committed to door \(attempt.upstream.port)") }
        #endif
        client.send(
            content: first,
            completion: .contentProcessed { [weak self] error in
                guard let self, !self.stopped else { return }
                if error != nil {
                    self.stop()
                    return
                }
                self.resumeClientReadIfNeeded()
                self.relayAnswers(from: attempt.connection)
            })
    }

    // MARK: bytes

    private func shouldPauseClientRead() -> Bool {
        if pending.count >= Self.replayLimit { return true }
        if !replayable, attempts.contains(where: { $0.sending }) { return true }
        return false
    }

    private func resumeClientReadIfNeeded() {
        guard !stopped, readPaused else { return }
        if committed != nil || !shouldPauseClientRead() {
            readPaused = false
            readClient()
        }
    }

    /// What the browser sends: bounded handshake/replay buffer with backpressure until a door commits,
    /// and strict single-recipient forwarding once non-handshake application data arrives.
    private func readClient() {
        guard !stopped, !readPaused else { return }
        client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.spoke = true
                self.activeAt = ProcessInfo.processInfo.systemUptime
                if let committed = self.committed {
                    if self.askedAt == nil { self.askedAt = Date() }
                    committed.connection.send(
                        content: data,
                        completion: .contentProcessed { [weak self] error in
                            guard let self, !self.stopped else { return }
                            if error != nil || done { self.stop() } else { self.readClient() }
                        })
                    return
                }
                self.pending.append(data)
                let overLimit = self.pending.count > Self.replayLimit
                let handshakeOnly = !overLimit && LocalGate.isHandshakeOnly(self.pending)
                if overLimit || !handshakeOnly {
                    // Non-handshake bytes must never go to two parallel doors; if they are also not
                    // replay-safe (or exceed the replay buffer), forbid all future replays too.
                    let canStillReplay = !overLimit && self.attempts.count <= 1 && LocalGate.isReplaySafe(self.pending)
                    self.enforceSingleRecipient(disableReplay: !canStillReplay)
                }
                for attempt in self.attempts where attempt.accepted { self.forward(to: attempt) }
                if done || error != nil {
                    self.stop()
                    return
                }
                if self.shouldPauseClientRead() {
                    self.readPaused = true
                    return
                }
                self.readClient()
                return
            }
            if done || error != nil { self.stop() } else { self.readClient() }
        }
    }

    /// Bring a door up to date with what the browser has sent so far, applying write backpressure.
    private func forward(to attempt: Attempt) {
        guard !attempt.sending, pending.count > attempt.sent else { return }
        if attempts.count > 1, !LocalGate.isHandshakeOnly(pending) {
            enforceSingleRecipient(disableReplay: true)
            guard attempts.contains(where: { $0 === attempt }) else { return }
        }
        let chunk = pending.subdata(in: attempt.sent..<pending.count)
        if !replayable, attempts.count == 1 {
            // Single-recipient non-replayable stream: release sent bytes immediately so pending stays bounded.
            pending.removeAll(keepingCapacity: false)
            attempt.sent = 0
        } else {
            attempt.sent = pending.count
        }
        attempt.sending = true
        if !singleRecipient, replayable, LocalGate.isHandshakeOnly(pending) {
            armPatience(attempt)
        }
        attempt.connection.send(
            content: chunk,
            completion: .contentProcessed { [weak self, weak attempt] error in
                guard let self, let attempt, !self.stopped else { return }
                attempt.sending = false
                if error != nil {
                    if self.committed !== attempt { self.lost(attempt) } else { self.stop() }
                    return
                }
                if self.committed == nil, self.attempts.contains(where: { $0 === attempt }), self.pending.count > attempt.sent {
                    self.forward(to: attempt)
                } else {
                    self.resumeClientReadIfNeeded()
                }
            })
    }

    /// The site's bytes to the browser, noting that the door is alive.
    private func relayAnswers(from upstream: NWConnection) {
        upstream.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.heardAt = Date()
                self.activeAt = ProcessInfo.processInfo.systemUptime
                self.askedAt = nil
                if !self.isWitness, let port = self.committedPort { self.gate?.siteAnswered(on: port) }
                self.client.send(
                    content: data,
                    completion: .contentProcessed { [weak self] sendError in
                        guard let self, !self.stopped else { return }
                        if sendError != nil || error != nil || done {
                            self.stop()
                        } else {
                            self.relayAnswers(from: upstream)
                        }
                    })
            } else if done || error != nil {
                self.stop()
            } else {
                self.relayAnswers(from: upstream)
            }
        }
    }

    private func reject(_ status: Int) {
        let auth = status == 407 ? "Proxy-Authenticate: Basic realm=\"local\"\r\n" : ""
        let reply = "HTTP/1.1 \(status) Unavailable\r\n\(auth)Content-Length: 0\r\nConnection: close\r\n\r\n"
        client.send(content: Data(reply.utf8), completion: .contentProcessed { [weak self] _ in self?.stop() })
    }

    /// A withdrawn door cannot carry new bytes or receive a retry from an already admitted stream. Before the
    /// site answered, only the tries through withdrawn doors end: a try through a door that stays goes on, and
    /// with none left the connection moves to a staying door when that is safe (regression test).
    func revokeDoors(_ ports: Set<Int>) {
        guard admittedThrough else { return }
        candidates.removeAll { ports.contains($0.port) }
        if let committed {
            if ports.contains(committed.upstream.port) { stop() }
            return
        }
        for attempt in attempts where ports.contains(attempt.upstream.port) {
            attempts.removeAll { $0 === attempt }
            attempt.connection.cancel()
            if attempt.sent > 0, !LocalGate.isReplaySafe(pending) { replayable = false }
        }
        guard attempts.isEmpty else { return }
        if candidates.isEmpty || !replayable { stop() } else { tryNextDoor() }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        #if DEBUG
        if !isWitness, !target.isEmpty { print("IPB_GATE \(target) closed committed=\(committed != nil)") }
        #endif
        client.cancel()
        for attempt in attempts { attempt.connection.cancel() }
        attempts.removeAll()
        finish()
    }

    private func trace(_ decision: LocalGate.Admission) {
        #if DEBUG
        guard !isWitness else { return }
        switch decision {
        case .through(let list): print("IPB_GATE \(target) through \(list.count) verified door(s)")
        case .wait: print("IPB_GATE \(target) wait")
        case .refuse: print("IPB_GATE \(target) refuse")
        }
        #endif
    }
}
