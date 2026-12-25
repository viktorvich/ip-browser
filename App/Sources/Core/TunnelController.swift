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
    /// The server address this door dials (from its link; nil when unknown).
    let host: String?

    init(
        kind: String, port: Int, ip: String?, seconds: TimeInterval,
        witnesses: [String]? = nil, reachedWitness: Bool = false, host: String? = nil
    ) {
        self.kind = kind
        self.port = port
        self.host = host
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

/// The decision over one round of witnesses (unit-tested): websites open only when every door of the server
/// that answered left from one address (confirmed by agreeing witnesses) and it is the profile's; a door that
/// dials another server and sees that server's own address is left out and carries nothing.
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
        // One profile, one exit. A key may list another server's door beside its own («Example profile»: primary host's HOP
        // and XHTTP, and the second host's HOP as a «reserve», 18.12.2026). With the exit accepted, such a door is left out
        // and the server opens through the doors that showed its exit: it dials another address, and every witness
        // through it sees exactly that address, so it is plainly another server. A door of the same server leaving
        // from another address (split egress) still closes everything, as does any door whose witnesses disagree.
        if let expected {
            let own = results.filter { $0.ip == expected && Set($0.witnesses) == [expected] }
            let ownHosts = Set(own.compactMap(\.host))
            let rest = observed.filter { !own.contains($0) }
            if !own.isEmpty, rest.allSatisfy({ door in
                Set(door.witnesses) == [expected] || (door.host.map { Set(door.witnesses) == [$0] && $0 != expected
                    && !ownHosts.contains($0) } ?? false)
            }) {
                return .open(exit: expected, doors: own.sorted { $0.seconds < $1.seconds })
            }
        }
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
        /// The exit is proven, but not the clock pages should get: the location services did not agree on the
        /// country («FI 1 · GB 1 · US 1») or too few answered («2/7»).
        case zoneUnknown(String)
    }

    enum State: Equatable {
        case noProfile
        case starting
        case verified(ip: String)
        case reconnecting(VerificationIssue? = nil)
        case mismatch(expected: String, seen: String)
        case failed(String)
        /// «Напрямую»: no server, no exit to prove; sites see the device's own address.
        case direct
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
    /// Doors of the running server that lead to another address, as last told in the log.
    private var previousForeign: String?
    private var troubleCheck: DispatchWorkItem?
    private var lastTroubleCheck: TimeInterval = -.infinity
    private var unprovenSince: TimeInterval?
    private static let firstPatience: TimeInterval = 20
    private var unprovenPatience = TunnelController.firstPatience
    private var recovery = TransportRecovery()
    private var lastProofWasPartial = false
    /// A new key for a stored profile is tried before it replaces the saved one (regression test):
    /// it becomes the profile's key once its exit is verified; after 40 s with a network and no proof the
    /// saved key goes on and the person is asked.
    private struct KeyTrial {
        let profileID: UUID
        let candidate: ServerProfile
        var since: TimeInterval?
    }
    private var trial: KeyTrial?
    static let keyTrialPatience: TimeInterval = 40
    /// The tried key did not verify: the key and the stored profile's id, for «replace anyway».
    var onKeyTrialFailed: ((ServerProfile, UUID) -> Void)?

    var verificationTitle: String {
        if offline { return L("chip.offline") }
        if trial != nil, !isOpen { return L("chip.tryingKey") }
        if case .reconnecting(let issue?) = state {
            switch issue {
            case .localGateway: return L("chip.gatewayRecovering")
            case .noReply(_, false): return L("chip.noResponse")
            case .noReply, .noAgreement: return L("chip.exitCheckUnavailable")
            case .zoneUnknown: return L("chip.zoneUnknown")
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
        case .zoneUnknown(let said):
            return String(format: L("diag.zoneUnknown"), said)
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
            self.recovery.interruptObservation()
            self.gate.setForeground(false)
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) {
            [weak self] _ in
            guard let self, let since = self.backgroundedAt else { return }
            self.gatewayReady = false
            let elapsed = Date().timeIntervalSince(since)
            if elapsed > 25 {
                self.log("back after \(Int(elapsed)) s: exit will be rechecked")
                self.scheduleCoreRestart()
            }
            self.gate.setForeground(true)
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) {
            [weak self] _ in
            guard let self, self.backgroundedAt != nil else { return }
            self.backgroundedAt = nil
            if self.needsRestart {
                self.scheduleCoreRestart()
            } else {
                self.check(reason: "resume")
            }
        }
    }

    private func pathChanged(_ path: NWPath, signature: String) {
        offline =
            path.status != .satisfied
            || !path.availableInterfaces.contains { [.wifi, .cellular, .wiredEthernet].contains($0.type) }
        defer { lastPath = signature }
        guard lastPath != signature else { return }
        log("network: " + ConnectionLog.describe(path))
        if offline { trial?.since = nil }  // a new key gets its 40 s only with a network
        // Which kinds worked is a fact of one network: on a new one, a kind it never carried (HOP where
        // UDP is cut) must not cost a rebuild that drops what works there (regression test).
        recovery = TransportRecovery()
        if lastPath != nil { scheduleCoreRestart() }
    }

    /// Resume and network changes share a single restart after the path settles.
    private func scheduleCoreRestart() {
        guard profileID != nil else { return }
        needsRestart = true
        if admittedExit != nil {
            revokeAdmission()
            if routeState == .reconnecting() { notify() } else { routeState = .reconnecting() }
        }
        restartTask?.cancel()
        restartTask = nil
        guard backgroundedAt == nil, !offline else { return }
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
        retryDelay = 1
        previousProof = ""
        previousForeign = nil
        lastTroubleCheck = -.infinity
        unprovenSince = nil
        recovery.interruptObservation()
    }

    /// Start (or switch to) a profile. Existing website connections are closed: a connection
    /// must never continue on another server's exit.
    /// Try `candidate` as the key of the stored profile `id`: its next start runs the candidate.
    func tryKey(_ candidate: ServerProfile, for id: UUID) {
        trial = KeyTrial(profileID: id, candidate: candidate, since: nil)
    }

    /// The links a profile's core runs: a key on trial, else the stored one.
    private func links(of profile: ServerProfile) -> [String] {
        if let trial, trial.profileID == profile.id { return trial.candidate.links }
        return profile.links
    }

    private func rejectTrial(_ reason: String) {
        guard let tried = trial else { return }
        trial = nil
        log("new key: \(reason) — the saved access goes on")
        DispatchQueue.main.async { [weak self] in self?.onKeyTrialFailed?(tried.candidate, tried.profileID) }
        restartCore(keepingPages: true)
    }

    func activate(_ profile: ServerProfile?) {
        if trial?.profileID != profile?.id { trial = nil }
        cancelScheduledChecks()
        unprovenPatience = Self.firstPatience
        recovery = TransportRecovery()
        lastProofWasPartial = false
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
        if profile.isDirect {
            log("«\(profile.title)»: the device's own way")
            startDirect(gen: gen)
            return
        }
        log("server «\(profile.title)»: start (\(profile.kinds))" + (trial != nil ? ", new key on trial" : ""))
        routeState = .starting
        XrayEngine.start(links: links(of: profile)) { [weak self] result in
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

    /// «Напрямую»: the core's one door goes the device's own way; there is no exit to prove, the clock is the
    /// phone's. A core that does not start is asked again, as any other.
    private func startDirect(gen: Int) {
        routeState = .starting
        XrayEngine.start(links: [], direct: true) { [weak self] result in
            guard let self, gen == self.generation else { return }
            switch result {
            case .success(let running):
                self.activeCore = running
                self.gate.setUpstream(running)
                self.gate.setVerified(running.doors.map { (port: $0.port, seconds: 0) })
                self.setAdmission(Self.directExit)
                self.retryDelay = 1
                self.routeState = .direct
            case .failure(let error):
                self.log("core did not start: \(error.localizedDescription)")
                self.routeState = .failed(error.localizedDescription)
                let delay = self.retryDelay
                self.retryDelay = min(self.retryDelay * 2, 15)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, gen == self.generation, self.activeCore == nil else { return }
                    self.startDirect(gen: gen)
                }
            }
        }
    }
    /// The admission mark of «Напрямую» (no exit address).
    static let directExit = ""
    var isDirect: Bool { routeState == .direct }

    /// A door of the running core a request can go through now (the proven exit, or «Напрямую»'s own way), with
    /// the core's credentials: a subscription is fetched there.
    var provenDoor: (door: XrayEngine.Door, user: String, password: String)? {
        guard admittedExit != nil, let core = activeCore, let port = gate.verifiedPorts().first,
            let door = core.doors.first(where: { $0.port == port })
        else { return nil }
        return (door, core.user, core.password)
    }

    /// The door a subscription may take without asking: a server's proven exit, never «Напрямую»'s own way (its
    /// owner would see this iPhone's address; regression test).
    var serverDoor: (door: XrayEngine.Door, user: String, password: String)? { isDirect ? nil : provenDoor }

    /// Verify the exit again, showing «reconnecting» meanwhile (a resume, a manual retry).
    func check(reason: String) {
        guard ProfileStore.shared.active != nil, let core = activeCore, routeState != .direct else { return }
        switch routeState {
        case .verified: routeState = .reconnecting()
        case .mismatch, .noProfile: return
        default: break
        }
        verify(gen: generation, core: core)
    }

    /// Page failures coalesce into one proof round. Committed stalls use their own short check.
    func recheckSoon() {
        guard admittedExit != nil, routeState != .direct, let core = activeCore, troubleCheck == nil else { return }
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
        if profile.isDirect {
            startDirect(gen: gen)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, gen == self.generation, self.activeCore == nil else { return }
            self.log("core did not restart within 10 s")
            self.routeState = .failed(L("core.stuck"))
        }
        XrayEngine.start(links: links(of: profile)) { [weak self] result in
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
        guard !needsRestart, profile?.isDirect != true else { return }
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
        if trial != nil, trial?.since == nil, !offline, backgroundedAt == nil { trial?.since = started }
        RouteProbes.verify(core, expected: profile?.exitIPv4 ?? admittedExit,
                           settleEarly: !lastProofWasPartial, carrying: Set(gate.verifiedPorts())) { [weak self] results in
            guard let self else { return }
            self.checking = false
            let again = self.verifyAgain
            self.verifyAgain = false
            if !self.needsRestart, gen == self.generation, round == self.verifyRound, self.activeCore?.id == core.id,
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
            let now = ProcessInfo.processInfo.systemUptime
            // No witness agreed, yet a site's bytes kept arriving through doors of this same core while they
            // were asked (a slow link full of a download): those doors work and stay; the round is repeated
            // once pages are quiet (regression test). Differing or foreign exits close everything.
            if admittedExit != nil, case .verified = routeState {
                let carrying = gate.carryingDoors(since: started)
                if !carrying.isEmpty {
                    gate.keepVerified(Set(carrying))
                    log("exit check: \(outcome) while websites kept answering through \(carrying.count) door(s) — they stay, checked again when pages are quiet")
                    whenQuiet(gen: gen, core: core, until: now + 60, delay: delay)
                    return
                }
            }
            recovery.repairCouldNotBeChecked()
            let since = unprovenSince ?? started
            unprovenSince = since
            let recent = max(started - 2, now - 4)
            let issue: VerificationIssue = reached
                ? .noAgreement : .noReply(kinds: results.map(\.kind), websiteResponded: gate.heardWebsite(since: recent))
            revokeAdmission()
            if let tried = trial?.since, now - tried >= Self.keyTrialPatience, backgroundedAt == nil, !offline {
                rejectTrial("no verified exit in \(Int(now - tried)) s")
                return
            }
            if now - since >= unprovenPatience, backgroundedAt == nil, !offline {
                log("exit check: \(outcome), unproven for \(Int(now - since)) s — websites wait, fresh core")
                unprovenPatience = min(unprovenPatience * 2, 120)
                restartCore(keepingPages: true)
                return
            }
            log("exit check: \(outcome) (\(Int(now - started)) s), route waiting")
            if routeState == .reconnecting(issue) { notify() }
            routeState = .reconnecting(issue)
            scheduleRetry(gen: gen, core: core)
        case .kindsDiffer(let list):
            recovery.repairCouldNotBeChecked()
            revokeAdmission()
            log("exit check: split egress / differing addresses (\(list)) — websites closed")
            if trial != nil { return rejectTrial("its kinds leave from different addresses") }
            routeState = .failed(String(format: L("exit.kindsDiffer"), list))
            scheduleRetry(gen: gen, core: core)
        case .mismatch(let kind, let expected, let seen):
            recovery.repairCouldNotBeChecked()
            revokeAdmission()
            log("exit check: \(kind) leaves from \(seen), the profile's address is \(expected) — websites closed")
            if trial != nil { return rejectTrial("it leaves from \(seen), not \(expected)") }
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
        unprovenSince = nil
        unprovenPatience = Self.firstPatience
        if let tried = trial, tried.profileID == profile.id {
            // The new key reached its exit: now it replaces the saved access.
            var promoted = tried.candidate
            if promoted.exitIPv4 == nil { promoted.exitIPv4 = profile.exitIPv4 ?? exit }
            do {
                try ProfileStore.shared.upsert(promoted, updating: profile.id)
                trial = nil
                log("new key: exit \(exit) verified — it replaces the saved access")
            } catch {
                log("the new key was not saved: \(error.localizedDescription)")
            }
        } else if profile.exitIPv4 == nil {
            var pinned = profile
            pinned.exitIPv4 = exit
            do {
                try ProfileStore.shared.upsert(pinned, updating: profile.id)
            } catch {
                revokeAdmission()
                log("the exit address was not saved: \(error.localizedDescription)")
                routeState = .failed(error.localizedDescription)
                scheduleRetry(gen: gen, core: core)
                return
            }
        }
        var verifiedDoors = doors
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-preferkind"), i + 1 < args.count {
            verifiedDoors = verifiedDoors.filter { $0.kind.contains(args[i + 1]) }
                + verifiedDoors.filter { !$0.kind.contains(args[i + 1]) }
        }
        #endif
        let foreign = results.filter { door in !door.witnesses.isEmpty && !door.witnesses.contains(exit) }
        let foreignNote = foreign.map { "\($0.kind) → \($0.host ?? "?") (\($0.witnesses.first ?? "?"))" }
            .joined(separator: ", ")
        if !foreign.isEmpty, foreignNote != previousForeign {
            log("exit check: \(foreignNote) — another server, not \(exit): that door carries no page")
        }
        previousForeign = foreign.isEmpty ? nil : foreignNote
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
        lastProofWasPartial = doors.count != core.doors.count
        var repairCheck: TimeInterval?
        var repairWhenQuiet = false
        if backgroundedAt == nil, !offline {
            switch recovery.observe(proven: Set(doors.map(\.kind)), now: ProcessInfo.processInfo.systemUptime) {
            case .regular:
                break
            case .recheck(let after):
                repairCheck = after
            case .restart(let kinds) where gate.pagesBusy():
                // A fresh core ends every connection: it waits while pages exchange bytes through the door
                // that works (regression test).
                log("exit check: \(kinds.joined(separator: " + ")) still missing — fresh core once pages are quiet")
                repairWhenQuiet = true
            case .restart(let kinds):
                recovery.repair()
                log("exit check: \(kinds.joined(separator: " + ")) still missing — fresh core")
                restartCore(keepingPages: true)
                return
            }
        }
        let round = verifyRound
        let open = { [weak self] in
            guard let self, !self.needsRestart, gen == self.generation, round == self.verifyRound,
                self.activeCore?.id == core.id
            else { return }
            self.setAdmission(exit)
            self.routeState = .verified(ip: exit)
            if repairWhenQuiet {
                self.whenQuiet(gen: gen, core: core, until: ProcessInfo.processInfo.systemUptime + delay,
                               delay: min(delay * 2, 300))
                return
            }
            self.scheduleRecheck(gen: gen, core: core, missing: self.lastProofWasPartial, delay: delay,
                                 repairCheck: repairCheck)
        }
        if !Region.shared.isKnown(exit), let session = witnessSession {
            Region.shared.lookup(exit, through: session) { [weak self] zone in
                guard let self else { return }
                // Pages that follow the server's clock never get the phone's instead: without a zone for this
                // exit they wait, with the reason, and the services are asked again (regression test).
                if zone == nil, Region.shared.followsServer, Region.shared.knownZone(for: exit) == nil {
                    guard !self.needsRestart, gen == self.generation, round == self.verifyRound,
                        self.activeCore?.id == core.id
                    else { return }
                    let said = Region.shared.unsettled(exit) ?? "0/\(Region.services.count)"
                    self.log("time zone of the exit: not known (\(said)) — websites wait")
                    self.revokeAdmission()
                    self.routeState = .reconnecting(.zoneUnknown(said))
                    self.retryDelay = max(self.retryDelay, 10)
                    self.scheduleRetry(gen: gen, core: core)
                    return
                }
                self.log("time zone of the exit: " + (zone ?? Region.shared.knownZone(for: exit) ?? "the phone's (by setting)"))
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

    private func scheduleRecheck(
        gen: Int, core: XrayEngine.Running, missing: Bool, delay: TimeInterval, repairCheck: TimeInterval?
    ) {
        let round = verifyRound
        let task = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation, self.activeCore?.id == core.id, round == self.verifyRound
            else { return }
            self.verify(gen: gen, core: core, missingDoorDelay: missing ? min(delay * 2, 300) : 30)
        }
        periodicCheck = task
        let interval = missing ? min(delay, repairCheck ?? delay) : 600
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: task)
    }

    /// A check (and a rebuild it finds due) waits while pages exchange bytes, up to `until` (system uptime).
    private func whenQuiet(gen: Int, core: XrayEngine.Running, until: TimeInterval, delay: TimeInterval) {
        periodicCheck?.cancel()
        let round = verifyRound
        let task = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation, self.activeCore?.id == core.id, round == self.verifyRound
            else { return }
            self.periodicCheck = nil
            if self.gate.pagesBusy(), ProcessInfo.processInfo.systemUptime < until {
                self.whenQuiet(gen: gen, core: core, until: until, delay: delay)
                return
            }
            self.verify(gen: gen, core: core, missingDoorDelay: delay)
        }
        periodicCheck = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
    }

    private static func summary(_ results: [KindWitness]) -> String {
        results.map { r in
            if r.ip != nil { return "\(r.kind) " + String(format: "%.1f s", r.seconds) }
            if Set(r.witnesses).count > 1 { return "\(r.kind) split(\(Set(r.witnesses).sorted().joined(separator: "/")))" }
            return "\(r.kind) no answer"
        }.joined(separator: ", ")
    }

    /// Ask the exit's time zone again (Settings turned «server's clock» on for an exit not asked yet).
    /// «Время как у сервера» turned on while pages run: with the zone of this exit not known they must not keep the
    /// phone's clock — the exit is checked again and pages wait until the zone is known.
    func learnZone() {
        guard case .verified(let ip) = routeState, Region.shared.knownZone(for: ip) == nil else { return }
        check(reason: "server time turned on, its zone not known")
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
        guard case .mismatch(_, let seen) = routeState, seen == ip, self.profileID == profile.id else { return }
        profile.exitIPv4 = ip
        do {
            let stored = try ProfileStore.shared.upsert(profile, updating: profile.id)
            activate(stored)
        } catch {
            revokeAdmission()
            log("the new exit address was not saved: \(error.localizedDescription)")
            routeState = .failed(error.localizedDescription)
        }
    }
}

/// Rebuild a known transport once per outage while another one still works. A rebuild counts
/// after the fresh core proves a route; silence during the replacement leaves room for repair.
struct TransportRecovery {
    enum Step: Equatable {
        case regular
        case recheck(after: TimeInterval)
        case restart(kinds: [String])
    }

    private static let patience: TimeInterval = 20
    private var known: Set<String> = []
    private var attempted: Set<String> = []
    private var repairing: Set<String> = []
    private var missingSince: [String: TimeInterval] = [:]
    private var due: Set<String> = []

    mutating func interruptObservation() { missingSince.removeAll() }

    /// The fresh core for the kinds `observe` found due starts now (it may wait for quiet pages).
    mutating func repair() {
        repairing = due
        due.removeAll()
        interruptObservation()
    }

    mutating func repairCouldNotBeChecked() {
        interruptObservation()
        repairing.removeAll()
    }

    mutating func observe(proven: Set<String>, now: TimeInterval) -> Step {
        known.formUnion(proven)
        attempted.formUnion(repairing)
        attempted.subtract(proven)
        repairing.removeAll()
        let missing = known.subtracting(proven).subtracting(attempted)
        missingSince = missingSince.filter { missing.contains($0.key) }
        for kind in missing where missingSince[kind] == nil { missingSince[kind] = now }
        due.removeAll()
        guard let first = missingSince.values.min() else { return .regular }
        let remaining = Self.patience - (now - first)
        if remaining > 0 { return .recheck(after: remaining) }
        due = missing
        return .restart(kinds: missing.sorted())
    }
}
