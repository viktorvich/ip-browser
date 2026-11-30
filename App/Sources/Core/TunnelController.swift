import Foundation
import Network
import UIKit

/// What the witnesses saw through one kind's own door of the core.
struct KindWitness: Equatable {
    let kind: String
    let port: Int
    let ip: String?
    let seconds: TimeInterval
    /// IPv4 observations reported by independent witnesses through this door.
    let witnesses: [String]
    let reachedWitness: Bool

    init(
        kind: String, port: Int, ip: String?, seconds: TimeInterval,
        witnesses: [String]? = nil, reachedWitness: Bool = false
    ) {
        self.kind = kind
        self.port = port
        self.ip = ip
        self.seconds = seconds
        self.witnesses = witnesses ?? (ip.map { [$0] } ?? [])
        self.reachedWitness = reachedWitness || !self.witnesses.isEmpty
    }
}

/// Collect replies from the three independent services on one door. A result
/// becomes final once there is agreement, a conflict, or no request left.
struct WitnessRound {
    private var remaining: Int
    private(set) var observations: [String] = []
    private(set) var reachedWitness = false
    private(set) var finished = false

    init(requests: Int) { remaining = requests }

    mutating func receive(_ ip: String?, reached: Bool) -> Bool {
        guard !finished else { return false }
        remaining -= 1
        reachedWitness = reachedWitness || reached
        if let ip { observations.append(ip) }
        finished = remaining == 0 || observations.count >= 2
        return finished
    }

    var agreedIP: String? {
        guard observations.count >= 2 && Set(observations).count == 1 else { return nil }
        return observations.first
    }
}

/// The decision over one round of witnesses (unit-tested): websites open only when every kind
/// that answered left from one address (confirmed by agreeing witnesses) and it is the profile's.
enum ExitVerdict: Equatable {
    /// None of the services returned a response through any door.
    case silent
    /// A service responded through the tunnel, but its address could not be confirmed.
    case unconfirmed
    /// Witnesses or kinds of one key leave from different addresses (split egress or misconfigured
    /// key/server): nothing the person could accept.
    case kindsDiffer(String)
    /// A kind leaves from another address than the profile's.
    case mismatch(kind: String, expected: String, seen: String)
    /// The exit, and the doors that showed it, fastest first.
    case open(exit: String, doors: [KindWitness])

    static func decide(_ results: [KindWitness], expected: String?) -> ExitVerdict {
        let observed = results.filter { !$0.witnesses.isEmpty }
        if Set(observed.flatMap(\.witnesses)).count > 1 {
            let detail = observed.map { result in
                let ips = Set(result.witnesses).sorted().joined(separator: " / ")
                return "\(result.kind) → \(ips)"
            }.joined(separator: ", ")
            return .kindsDiffer(detail)
        }
        let answered = results.filter { $0.ip != nil }
        guard let first = answered.first?.ip else {
            return results.contains(where: \.reachedWitness) ? .unconfirmed : .silent
        }
        let exit = expected ?? first
        if let wrong = answered.first(where: { $0.ip != exit }) {
            return .mismatch(kind: wrong.kind, expected: exit, seen: wrong.ip ?? "?")
        }
        return .open(exit: exit, doors: answered.sorted { $0.seconds < $1.seconds })
    }
}

/// The whole route of this browser: WebKit -> LocalGate (loopback) -> in-app core -> the
/// profile's server -> the internet from ONE address.
///
/// Websites open only after independent exit witnesses, sent concurrently through each masked
/// kind's own door of the exact running core instance, agree on the profile's exit address;
/// a page then passes only through a kind whose exit was seen (LocalGate). Every new core
/// (a switch, a network change) starts closed. Verification rounds are strictly bound to
/// `(generation, verifyRound, activeCore.id)` so stale callbacks can never open the gate.
final class TunnelController {
    enum VerificationIssue: Equatable {
        case noReply(kinds: [String], websiteResponded: Bool)
        case noAgreement
        case localGateway
    }

    enum State: Equatable {
        case noProfile
        case starting
        case verified(ip: String)
        case reconnecting(VerificationIssue? = nil)
        case mismatch(expected: String, seen: String)
        case failed(String)
    }

    static let shared = TunnelController()
    let gate = LocalGate()
    private var routeState: State = .starting { didSet { if routeState != oldValue { notify() } } }
    private var gatewayWasReady = false
    private var gatewayReady = false

    var state: State {
        if gatewayWasReady, !gatewayReady, profileID != nil { return .reconnecting(.localGateway) }
        return routeState
    }

    /// Both the stable listener and the current core's admission are required for a new page.
    private var admittedExit: String?
    private var confirmedDoors: [Int: KindWitness] = [:]
    var isOpen: Bool { gatewayReady && admittedExit != nil }
    /// The profile the tunnel runs for now: only its pages may pass the gate.
    private(set) var profileID: UUID?
    private var witnessSession: URLSession?
    /// Main-thread snapshot of the core running for the current generation (never reads global XrayEngine.current).
    private var activeCore: XrayEngine.Running?
    private var generation = 0
    private var verifyRound = 0
    private var checking = false
    private var verifyAgain = false
    private var restartTask: DispatchWorkItem?
    private var needsRestart = false
    private var retryDelay: TimeInterval = 1
    private var retry: DispatchWorkItem?
    private var backgroundedAt: Date?
    /// Wi-Fi ↔ mobile, a VPN app switched on or off: the route to the server changed, so the
    /// exit is verified again at once instead of showing an old «verified».
    private let pathMonitor = NWPathMonitor()
    private var lastPath: String?
    var onChange: [(State) -> Void] = []
    /// The phone itself has no network (airplane mode, no signal): said as it is.
    private(set) var offline = false { didSet { if offline != oldValue { notify() } } }
    private var periodicCheck: DispatchWorkItem?
    private var previousProof = ""
    private var troubleCheck: DispatchWorkItem?
    private var lastTroubleCheck: TimeInterval = -.infinity

    var verificationTitle: String {
        if offline { return L("chip.offline") }
        if case .reconnecting(let issue?) = state {
            switch issue {
            case .localGateway: return L("chip.gatewayRecovering")
            case .noReply(_, false): return L("chip.noResponse")
            case .noReply, .noAgreement: return L("chip.exitCheckUnavailable")
            }
        }
        return L(isOpen ? "chip.recheckingExit" : "chip.reconnecting")
    }

    var diagnosis: String? {
        guard case .reconnecting(let issue?) = state else { return nil }
        let cause: String
        switch issue {
        case .localGateway:
            return L("diag.localGateway")
        case .noAgreement:
            cause = L("diag.insufficientWitnesses")
        case .noReply(let kinds, let websiteResponded):
            let summary = kinds.map { "\($0): " + L("diag.noReply") }.joined(separator: " · ")
            cause = summary + "\n" + L(websiteResponded ? "diag.checkOnlySilent" : "diag.witnessesSilent")
        }
        let consequence = admittedExit.map { String(format: L("diag.lastVerified"), $0) }
            ?? L("diag.waitingForProof")
        return cause + "\n\n" + consequence
    }

    /// The profile as stored now (its pinned exit can change while the tunnel runs).
    private var profile: ServerProfile? {
        profileID.flatMap { id in ProfileStore.shared.profiles.first { $0.id == id } }
    }

    private func setAdmission(_ exit: String?) {
        admittedExit = exit
        gate.setProfile(profileID, open: exit != nil)
    }

    private func revokeAdmission() {
        setAdmission(nil)
        confirmedDoors.removeAll()
        gate.setVerified([])
    }

    private func notify() { for f in onChange { f(state) } }
    private func log(_ text: String) { ConnectionLog.shared.add(text) }

    /// Start the gate. `ready(true)`: profiles' proxies can be made; the browser then activates
    /// the active profile (pages, data and tunnel together).
    func boot(_ ready: @escaping (Bool) -> Void) {
        gate.upstreamFailure = { [weak self] _ in self?.recheckSoon() }
        gate.availabilityChanged = { [weak self] available in
            guard let self else { return }
            self.gatewayReady = available
            if available { self.gatewayWasReady = true }
            self.log(available ? "local gateway listening" : "local gateway restarting")
            self.notify()
        }
        gate.checkStall = { [weak self] check, done in
            guard let self, self.admittedExit != nil, let core = self.activeCore else {
                done([])
                return
            }
            let gen = self.generation
            RouteProbes.checkStall(check, in: core) { [weak self] responsive in
                guard let self, self.generation == gen, self.activeCore?.id == core.id else {
                    done([])
                    return
                }
                done(responsive)
            }
        }
        gate.start { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let witness):
                let c = URLSessionConfiguration.ephemeral
                c.proxyConfigurations = [witness]
                c.timeoutIntervalForRequest = 12
                c.timeoutIntervalForResource = 15
                c.urlCache = nil
                c.requestCachePolicy = .reloadIgnoringLocalCacheData
                self.witnessSession = URLSession(configuration: c)
                Self.importProvisionedKey()
                ready(true)
            case .failure(let error):
                self.routeState = .failed(error.localizedDescription)
                ready(false)
            }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let signature =
                path.availableInterfaces.map { "\($0.type)\($0.index)" }.joined(separator: ",")
                + "|\(path.status)"
            DispatchQueue.main.async { self?.pathChanged(path, signature: signature) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "app.ipbrowser.path"))
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) {
            [weak self] _ in
            guard let self else { return }
            self.backgroundedAt = Date()
            self.gate.setForeground(false)
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) {
            [weak self] _ in
            guard let self, self.backgroundedAt != nil else { return }
            self.gatewayReady = false
            self.gate.setForeground(true)
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) {
            [weak self] _ in
            guard let self, let since = self.backgroundedAt else { return }
            self.backgroundedAt = nil
            if Date().timeIntervalSince(since) > 25 {
                self.log("back after \(Int(Date().timeIntervalSince(since))) s: exit will be rechecked")
                self.needsRestart = true
            }
            if self.needsRestart { self.scheduleCoreRestart() }
        }
    }

    private func pathChanged(_ path: NWPath, signature: String) {
        offline =
            path.status != .satisfied
            || !path.availableInterfaces.contains { [.wifi, .cellular, .wiredEthernet].contains($0.type) }
        defer { lastPath = signature }
        guard lastPath != signature else { return }
        log("network: " + ConnectionLog.describe(path))
        if lastPath != nil { scheduleCoreRestart() }
    }

    /// Resume and network changes share a single restart after the path settles.
    private func scheduleCoreRestart() {
        guard profileID != nil else { return }
        needsRestart = true
        restartTask?.cancel()
        restartTask = nil
        guard backgroundedAt == nil, !offline else { return }
        if admittedExit != nil { routeState = .reconnecting() }
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.backgroundedAt == nil, !self.offline else { return }
            self.log("network/resume settled: fresh core")
            self.restartCore(keepingPages: true)
        }
        restartTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: task)
    }

    private func cancelScheduledChecks() {
        retry?.cancel()
        retry = nil
        periodicCheck?.cancel()
        periodicCheck = nil
        troubleCheck?.cancel()
        troubleCheck = nil
        restartTask?.cancel()
        restartTask = nil
        needsRestart = false
        confirmedDoors.removeAll()
        retryDelay = 1
        previousProof = ""
        lastTroubleCheck = -.infinity
    }

    /// Start (or switch to) a profile. Existing website connections are closed: a connection
    /// must never continue on another server's exit.
    func activate(_ profile: ServerProfile?) {
        cancelScheduledChecks()
        generation += 1
        verifyRound += 1
        let gen = generation
        activeCore = nil
        verifyAgain = false
        profileID = profile?.id
        setAdmission(nil)
        gate.setUpstream(nil)
        guard let profile else {
            XrayEngine.stop()
            routeState = .noProfile
            log("no server")
            return
        }
        log("server «\(profile.title)»: start (\(profile.kinds))")
        routeState = .starting
        XrayEngine.start(links: profile.links) { [weak self] result in
            guard let self, gen == self.generation else { return }
            switch result {
            case .success(let running):
                self.activeCore = running
                self.gate.setUpstream(running)
                self.verify(gen: gen, core: running)
            case .failure(let error):
                self.log("core did not start: \(error.localizedDescription)")
                self.routeState = .failed(error.localizedDescription)
            }
        }
    }

    /// Verify the exit again, showing «reconnecting» meanwhile (a resume, a manual retry).
    func check(reason: String) {
        guard ProfileStore.shared.active != nil, let core = activeCore else { return }
        switch routeState {
        case .verified: routeState = .reconnecting()
        case .mismatch, .noProfile: return
        default: break
        }
        verify(gen: generation, core: core)
    }

    /// Page failures coalesce into one proof round. Committed stalls use their own short check.
    func recheckSoon() {
        guard admittedExit != nil, let core = activeCore, troubleCheck == nil else { return }
        let gen = generation
        let delay = max(0, lastTroubleCheck + 15 - ProcessInfo.processInfo.systemUptime)
        let task = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation, self.activeCore?.id == core.id else { return }
            self.troubleCheck = nil
            guard self.admittedExit != nil else { return }
            self.lastTroubleCheck = ProcessInfo.processInfo.systemUptime
            self.verify(gen: gen, core: core)
        }
        troubleCheck = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    func retryConnection() {
        if gatewayWasReady, !gatewayReady {
            gate.resumeListening()
        } else if admittedExit != nil {
            check(reason: "manual")
        } else {
            activate(ProfileStore.shared.active)
        }
    }

    /// A fresh core for the same server after a network change. Pages and forms stay as they
    /// are; new requests wait (LocalGate holds them) until the new core's kinds are verified
    /// again. If the new core does not start within 10 s the person sees it.
    func restartCore(keepingPages: Bool) {
        guard let profile = ProfileStore.shared.active else { return }
        cancelScheduledChecks()
        generation += 1
        verifyRound += 1
        let gen = generation
        activeCore = nil
        verifyAgain = false
        setAdmission(nil)
        routeState = .starting
        gate.setUpstream(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, gen == self.generation, self.activeCore == nil else { return }
            self.log("core did not restart within 10 s")
            self.routeState = .failed(L("core.stuck"))
        }
        XrayEngine.start(links: profile.links) { [weak self] result in
            guard let self, gen == self.generation else { return }
            switch result {
            case .success(let running):
                self.activeCore = running
                self.gate.setUpstream(running)
                self.verify(gen: gen, core: running)
            case .failure(let error):
                self.log("core did not restart: \(error.localizedDescription)")
                self.routeState = .failed(error.localizedDescription)
            }
        }
    }

    private func verify(gen: Int, core: XrayEngine.Running, missingDoorDelay: TimeInterval = 30) {
        // One round at a time. A queued request runs against the core current when this round finishes.
        guard !checking else {
            verifyAgain = true
            return
        }
        retry?.cancel()
        retry = nil
        periodicCheck?.cancel()
        periodicCheck = nil
        checking = true
        verifyRound += 1
        let round = verifyRound
        let started = ProcessInfo.processInfo.systemUptime
        RouteProbes.verify(core, expected: profile?.exitIPv4 ?? admittedExit, settleEarly: true) { [weak self] results in
            guard let self else { return }
            self.checking = false
            let again = self.verifyAgain
            self.verifyAgain = false
            if gen == self.generation, round == self.verifyRound, self.activeCore?.id == core.id,
                let profile = self.profile
            {
                self.applyProof(results, profile: profile, gen: gen, core: core, since: started, delay: missingDoorDelay)
            }
            if again, let current = self.activeCore {
                if case .mismatch = self.routeState { return }
                self.verify(gen: self.generation, core: current)
            }
        }
    }

    private func applyProof(
        _ results: [KindWitness], profile: ServerProfile, gen: Int, core: XrayEngine.Running,
        since started: TimeInterval, delay: TimeInterval
    ) {
        let verdict = ExitVerdict.decide(results, expected: profile.exitIPv4 ?? admittedExit)
        switch verdict {
        case .silent, .unconfirmed:
            let reached = verdict == .unconfirmed
            let outcome = reached ? "insufficient agreement" : "no witness responded"
            let elapsed = Int(ProcessInfo.processInfo.systemUptime - started)
            // Missing evidence neither grants admission nor revokes a verified current route.
            log("exit check: \(outcome) (\(elapsed) s), route \(admittedExit != nil ? "kept" : "waiting")")
            let recent = max(started - 2, ProcessInfo.processInfo.systemUptime - 4)
            let issue: VerificationIssue = reached
                ? .noAgreement : .noReply(kinds: results.map(\.kind), websiteResponded: gate.heardWebsite(since: recent))
            routeState = .reconnecting(issue)
            scheduleRetry(gen: gen, core: core)
        case .kindsDiffer(let list):
            revokeAdmission()
            log("exit check: split egress / differing addresses (\(list)) — websites closed")
            routeState = .failed(String(format: L("exit.kindsDiffer"), list))
            scheduleRetry(gen: gen, core: core)
        case .mismatch(let kind, let expected, let seen):
            revokeAdmission()
            log("exit check: \(kind) leaves from \(seen), the profile's address is \(expected) — websites closed")
            routeState = .mismatch(expected: expected, seen: seen)
        case .open(let exit, let doors):
            confirmExit(exit, doors: doors, results: results, profile: profile, gen: gen, core: core,
                        since: started, delay: delay)
        }
    }

    private func confirmExit(
        _ exit: String, doors: [KindWitness], results: [KindWitness], profile: ServerProfile,
        gen: Int, core: XrayEngine.Running, since started: TimeInterval, delay: TimeInterval
    ) {
        for door in doors { confirmedDoors[door.port] = door }
        var verifiedDoors = confirmedDoors.values.sorted { $0.seconds < $1.seconds }
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-preferkind"), i + 1 < args.count {
            verifiedDoors = verifiedDoors.filter { $0.kind.contains(args[i + 1]) }
                + verifiedDoors.filter { !$0.kind.contains(args[i + 1]) }
        }
        #endif
        let observedAt = Dictionary(uniqueKeysWithValues: doors.map { ($0.port, started + $0.seconds) })
        gate.setVerified(verifiedDoors.map { (port: $0.port, seconds: $0.seconds) }, observedAt: observedAt)
        let proof = Self.summary(results)
        if case .verified = routeState {
            if proof != previousProof { log("kinds re-checked: " + proof) }
        } else {
            log("exit check: \(exit) — " + proof + (admittedExit != nil ? "" : " — websites open"))
        }
        previousProof = proof
        retryDelay = 1
        if profile.exitIPv4 == nil {
            var pinned = profile
            pinned.exitIPv4 = exit
            try? ProfileStore.shared.upsert(pinned, updating: profile.id)
        }
        let round = verifyRound
        let open = { [weak self] in
            guard let self, gen == self.generation, round == self.verifyRound, self.activeCore?.id == core.id
            else { return }
            self.setAdmission(exit)
            self.routeState = .verified(ip: exit)
            self.scheduleRecheck(gen: gen, core: core, missing: results.contains { $0.ip == nil }, delay: delay)
        }
        if !Region.shared.isKnown(exit), let session = witnessSession {
            Region.shared.lookup(exit, through: session) { [weak self] zone in
                self?.log("time zone of the exit: " + (zone ?? "not known yet, pages see the phone's clock"))
                open()
            }
        } else {
            open()
        }
    }

    private func scheduleRetry(gen: Int, core: XrayEngine.Running) {
        retry?.cancel()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 15)
        let round = verifyRound
        let task = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation, self.activeCore?.id == core.id, round == self.verifyRound
            else { return }
            self.verify(gen: gen, core: core)
        }
        retry = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func scheduleRecheck(gen: Int, core: XrayEngine.Running, missing: Bool, delay: TimeInterval) {
        let round = verifyRound
        let task = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation, self.activeCore?.id == core.id, round == self.verifyRound
            else { return }
            self.verify(gen: gen, core: core, missingDoorDelay: missing ? min(delay * 2, 300) : 30)
        }
        periodicCheck = task
        DispatchQueue.main.asyncAfter(deadline: .now() + (missing ? delay : 600), execute: task)
    }

    private static func summary(_ results: [KindWitness]) -> String {
        results.map { r in
            if r.ip != nil { return "\(r.kind) " + String(format: "%.1f s", r.seconds) }
            if Set(r.witnesses).count > 1 { return "\(r.kind) split(\(Set(r.witnesses).sorted().joined(separator: "/")))" }
            return "\(r.kind) no answer"
        }.joined(separator: ", ")
    }

    /// Ask the exit's time zone again (Settings turned «server's clock» on for an exit not asked yet).
    func learnZone() {
        guard case .verified(let ip) = routeState, !Region.shared.isKnown(ip), let session = witnessSession else { return }
        Region.shared.lookup(ip, through: session) { [weak self] zone in
            self?.log("time zone of the exit: " + (zone ?? "not known yet, pages see the phone's clock"))
        }
    }

    private static func importProvisionedKey() {
        let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("import-key.txt")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: file)
        do {
            let profile = try ProfileStore.shared.upsert(try AccessKey.decode(text))
            ProfileStore.shared.activeID = profile.id
            print("IPB_IMPORT ok kinds=\(profile.kinds)")
        } catch {
            print("IPB_IMPORT failed \(error.localizedDescription)")
        }
    }

    func witnessKinds(_ done: @escaping ([KindWitness]) -> Void) {
        guard let core = activeCore ?? XrayEngine.current else {
            done([])
            return
        }
        witnessKinds(for: core, done: done)
    }

    func witnessKinds(for core: XrayEngine.Running, done: @escaping ([KindWitness]) -> Void) {
        RouteProbes.verify(core, expected: nil, settleEarly: false, done: done)
    }

    /// Accept a new exit address the person confirmed (e.g. the server moved).
    func acceptExit(_ ip: String) {
        guard var profile = ProfileStore.shared.active else { return }
        profile.exitIPv4 = ip
        try? ProfileStore.shared.upsert(profile, updating: profile.id)
        activate(profile)
    }
}
