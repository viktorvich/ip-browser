import Foundation
import Network

/// Subscriptions: a link (https://…) to a list of servers its owner keeps current. It is fetched through the
/// active profile's proven door (on «Напрямую» that is the device's own way), so its owner sees the server's
/// address, not the phone's; only when the person adds one and there is no proven door does it go the device's
/// own way, after the person agreed to that.
enum Subscriptions {
    static let limit = 4 << 20
    static let defaultHours = 12

    struct Fetched {
        let text: String
        let title: String
        let hours: Int
    }

    /// A subscription link, not a key: https with a host and no user part.
    static func link(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.contains(where: \.isWhitespace), let url = URL(string: t), url.scheme?.lowercased() == "https",
            let host = url.host, !host.isEmpty, url.user == nil
        else { return nil }
        return url
    }

    /// `door`: the proven door of the running core; nil: the device's own way (only on the person's word).
    static func fetch(_ url: URL, through door: (door: XrayEngine.Door, user: String, password: String)?) async throws
        -> Fetched
    {
        let c = URLSessionConfiguration.ephemeral
        if let door {
            var proxy = ProxyConfiguration(
                httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(door.door.port))!))
            proxy.allowFailover = false
            proxy.applyCredential(username: door.user, password: door.password)
            c.proxyConfigurations = [proxy]
        }
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 45
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: c)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue(Kit.agent(url.absoluteString), forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AppError.message(L("sub.failed")) }
        guard http.statusCode == 200 else {
            throw AppError.message("HTTP \(http.statusCode) " + HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
        guard data.count <= limit else { throw AppError.message(L("sub.tooBig")) }
        return Fetched(
            text: String(decoding: data, as: UTF8.self),
            title: title(http.value(forHTTPHeaderField: "profile-title"),
                         disposition: http.value(forHTTPHeaderField: "content-disposition"), url: http.url ?? url),
            hours: hours(http.value(forHTTPHeaderField: "profile-update-interval")))
    }

    /// The name its owner gave (Profile-Title, plain or «base64:…», else the file name), else its host.
    static func title(_ header: String?, disposition: String?, url: URL) -> String {
        var t = (header ?? "").trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("base64:") {
            t = Data(base64Encoded: String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        if t.isEmpty, let d = disposition,
            let r = d.range(of: #"filename\*?=(UTF-8'')?"?[^";]+"#, options: .regularExpression)
        {
            var name = String(d[r]).replacingOccurrences(
                of: #"^filename\*?=(UTF-8'')?"?"#, with: "", options: .regularExpression)
            name = name.removingPercentEncoding ?? name
            t = name.replacingOccurrences(of: #"\.(ya?ml|json|txt)$"#, with: "", options: .regularExpression)
        }
        t = String(t.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        if t.count > 60 { t = String(t.prefix(60)) }
        return t.isEmpty ? (url.host ?? "") : t
    }

    static func hours(_ header: String?) -> Int {
        guard let h = header.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), h >= 1, h <= 24 * 7 else {
            return defaultHours
        }
        return h
    }

    /// Fetch and store one subscription (new: `id` nil). Throws what the person should read.
    @MainActor
    static func refresh(_ id: UUID?, url: URL, deviceWay: Bool = false) async throws -> Source {
        let door = TunnelController.shared.serverDoor
        if door == nil, !deviceWay { throw AppError.message(L("sub.noExit")) }
        do {
            let fetched = try await fetch(url, through: door)
            let found = try Kit.servers(fetched.text)
            return try ProfileStore.shared.setSource(
                id, name: fetched.title, url: url.absoluteString, hours: fetched.hours, servers: found.servers)
        } catch {
            if let id { ProfileStore.shared.sourceFailed(id, error: error.localizedDescription) }
            throw error
        }
    }

    private static var refreshing = false

    /// Subscriptions whose owner's interval passed are fetched again once a server's exit is proven — never quietly
    /// on «Напрямую». Failures are kept on the subscription and tried again after an hour.
    @MainActor
    static func refreshDue() {
        guard !refreshing, TunnelController.shared.serverDoor != nil else { return }
        let now = Date()
        let due = ProfileStore.shared.sources.filter { s in
            let last = max(s.updated ?? .distantPast, s.tried ?? .distantPast)
            let wait = s.error != nil && (s.tried ?? .distantPast) > (s.updated ?? .distantPast)
                ? 3600 : TimeInterval(s.hours) * 3600
            return now.timeIntervalSince(last) >= wait
        }
        guard !due.isEmpty else { return }
        refreshing = true
        Task { @MainActor in
            for s in due {
                guard let url = URL(string: s.url) else { continue }
                _ = try? await refresh(s.id, url: url)
            }
            refreshing = false
        }
    }
}
