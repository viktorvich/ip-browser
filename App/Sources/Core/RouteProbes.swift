import Foundation
import Network

/// Both probes are confined to a core door and the existing HTTPS check services.
/// Address confirmation requires agreement. Liveness only requires an HTTP reply.
enum RouteProbes {
    private static let urls = [
        "https://checkip.amazonaws.com/",
        "https://api.ipify.org/",
        "https://ipv4.icanhazip.com/",
    ].compactMap(URL.init(string:))

    private struct DoorObservation {
        let door: XrayEngine.Door
        var witness = WitnessRound(requests: RouteProbes.urls.count)
        var seconds: TimeInterval = 0

        var result: KindWitness {
            KindWitness(kind: door.kind, port: door.port, ip: witness.agreedIP, seconds: seconds,
                        witnesses: witness.observations, reachedWitness: witness.reachedWitness, host: door.host)
        }
    }

    private static func session(for door: XrayEngine.Door, of core: XrayEngine.Running,
                                timeout: TimeInterval) -> URLSession {
        var proxy = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(door.port))!))
        proxy.allowFailover = false
        proxy.applyCredential(username: core.user, password: core.password)
        let c = URLSessionConfiguration.ephemeral
        c.proxyConfigurations = [proxy]
        c.timeoutIntervalForRequest = timeout
        c.timeoutIntervalForResource = timeout + 2
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }

    /// Collect each reply on main so a disagreement already observed in a partial
    /// round cannot be lost when we finish early.
    /// `carrying`: the doors pages use now. A conflicting answer ends the round at once (the browser closes), unless
    /// it comes through a door of another server that carries nothing: with the server's exit known such a door is
    /// left out rather than closing the server (ExitVerdict.decide), so the round waits for the server's own doors.
    static func verify(_ core: XrayEngine.Running, expected: String?, settleEarly: Bool, carrying: Set<Int> = [],
                       done: @escaping ([KindWitness]) -> Void) {
        guard !core.doors.isEmpty else {
            done([])
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        let sessions = core.doors.map { session(for: $0, of: core, timeout: 10) }
        var observed = core.doors.map { DoorObservation(door: $0) }
        var deadline: DispatchWorkItem?
        var grace: DispatchWorkItem?
        var finished = false

        func finish() {
            guard !finished else { return }
            finished = true
            deadline?.cancel()
            deadline = nil
            grace?.cancel()
            grace = nil
            sessions.forEach { $0.invalidateAndCancel() }
            done(observed.map(\.result))
        }

        func receive(_ index: Int, _ ip: String?, _ responded: Bool) {
            guard !finished, !observed[index].witness.finished else { return }
            if observed[index].witness.receive(ip, reached: responded) {
                observed[index].seconds = ProcessInfo.processInfo.systemUptime - started
                sessions[index].invalidateAndCancel()
            }
            if observed.allSatisfy({ $0.witness.finished }) {
                finish()
                return
            }
            switch ExitVerdict.decide(observed.map(\.result), expected: expected) {
            case .kindsDiffer, .mismatch:
                // Wait for the server's own doors only while every other answer looks like another server's door
                // (it sees exactly the address it dials) and none of them carries pages now.
                let anotherServerOnly = observed.allSatisfy { o in
                    let seen = Set(o.witness.observations)
                    return seen.isEmpty || seen == [expected]
                        || (o.door.host.map { seen == [$0] && !carrying.contains(o.door.port) } ?? false)
                }
                if expected == nil || !anotherServerOnly { finish() }
            case .open(_, let confirmed):
                if settleEarly, grace == nil, let first = confirmed.first {
                    let task = DispatchWorkItem { finish() }
                    grace = task
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + min(8, max(2.5, first.seconds * 2.5)), execute: task)
                }
            case .silent, .unconfirmed:
                break
            }
        }

        let limit = DispatchWorkItem { finish() }
        deadline = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: limit)
        for (index, client) in sessions.enumerated() {
            for url in urls {
                client.dataTask(with: url) { data, response, error in
                    let http = response as? HTTPURLResponse
                    let body = data.flatMap { String(data: $0, encoding: .utf8) }?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let ip = error == nil && http?.statusCode == 200 ? body.flatMap(IPv4Address.init) : nil
                    DispatchQueue.main.async { receive(index, ip.map { String(describing: $0) }, http != nil) }
                }.resume()
            }
        }
    }

    /// The stalled door and its already verified alternatives are checked together.
    /// HEAD keeps channel reachability independent of the address returned by a service.
    static func checkStall(_ check: LocalGate.StallCheck, in core: XrayEngine.Running,
                           done: @escaping (Set<Int>) -> Void) {
        let ports = Set([check.port] + check.alternatives)
        let doors = core.doors.filter { ports.contains($0.port) }
        let sessions = doors.map { session(for: $0, of: core, timeout: check.timeout) }
        var outstanding = Dictionary(uniqueKeysWithValues: doors.map { ($0.port, urls.count) })
        var responding: Set<Int> = []
        var finished = false
        var deadline: DispatchWorkItem?

        func finish() {
            guard !finished else { return }
            finished = true
            deadline?.cancel()
            deadline = nil
            sessions.forEach { $0.invalidateAndCancel() }
            done(responding)
        }

        let limit = DispatchWorkItem { finish() }
        deadline = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + check.timeout, execute: limit)
        for (door, client) in zip(doors, sessions) {
            for url in urls {
                var request = URLRequest(url: url)
                request.httpMethod = "HEAD"
                client.dataTask(with: request) { _, response, _ in
                    DispatchQueue.main.async {
                        guard !finished, let left = outstanding[door.port] else { return }
                        if response is HTTPURLResponse {
                            responding.insert(door.port)
                            outstanding.removeValue(forKey: door.port)
                            client.invalidateAndCancel()
                        } else if left > 1 {
                            outstanding[door.port] = left - 1
                        } else {
                            outstanding.removeValue(forKey: door.port)
                        }
                        if responding.contains(check.port) || outstanding.isEmpty { finish() }
                    }
                }.resume()
            }
        }
    }
}
