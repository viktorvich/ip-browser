import Foundation

/// Where websites think this browser is. The IP address already says «the server's
/// country»; the clock must say the same, or a page sees a Moscow clock behind a Tashkent
/// address. The time zone and the country of the exit address are asked once per address
/// (seven location services at once, the majority decides) through the tunnel itself (the
/// services see only the exit address, like any website) and kept on the phone. Pages then get that zone in every window, frame and script
/// worker (Shield); the profile bar shows the country.
final class Region {
    static let shared = Region()
    static let changed = Notification.Name("Region.changed")

    /// What sites take one exit address for: the country most of seven independent location services give (the
    /// ones big sites use), the time zone the services agreeing on it give most often, and Google's own country when
    /// it differs (Google decides alone what language and region its services show). Measured 18.12.2026 for a
    /// Helsinki VPS: FI 5, US 1 (MaxMind), GB 1 (Google) — one service alone (ipapi.co until 1.0.4) can be the odd one.
    struct Located: Codable, Equatable {
        let country: String
        let zone: String
        let votes: Int
        let total: Int
        /// Google's country when it is not `country`.
        let google: String?
        var at = Date()
    }

    /// The seven services, in the order that breaks a tie.
    static let services: [(name: String, url: URL)] = [
        ("ipinfo", URL(string: "https://ipinfo.io/json")!),
        ("ipwho.is", URL(string: "https://ipwho.is/?fields=country_code,timezone")!),
        ("MaxMind", URL(string: "https://api.ip.sb/geoip")!),
        ("IP2Location", URL(string: "https://api.ip2location.io/")!),
        ("Cloudflare", URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!),
        ("Apple", URL(string: "https://gspe1-ssl.ls.apple.com/pep/gcc")!),
        ("Google", URL(string: "https://www.youtube.com/sw.js_data")!),
    ]

    private let defaults = UserDefaults.standard
    private let locatedKey = "exitLocated"  // [exit IPv4: Located JSON]
    private let followKey = "zoneFromServer"
    private var asking: Set<String> = []

    init() {
        // Until 1.0.4 the first service that answered decided alone: asked again by all seven.
        defaults.removeObject(forKey: "exitZones")
        defaults.removeObject(forKey: "exitCountries")
    }

    /// On by default: pages see the server's clock. Off: the phone's own clock.
    var followsServer: Bool {
        get { defaults.object(forKey: followKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: followKey)
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }

    private var all: [String: Data] {
        get { defaults.dictionary(forKey: locatedKey) as? [String: Data] ?? [:] }
        set { defaults.set(newValue, forKey: locatedKey) }
    }

    /// What the services said about this exit address (kept a week, then asked again).
    func located(_ ip: String?) -> Located? {
        guard let ip, let data = all[ip], let l = try? JSONDecoder().decode(Located.self, from: data) else { return nil }
        return l
    }
    /// The zone of this exit address, if known (whether or not pages get it).
    func knownZone(for ip: String?) -> String? { located(ip)?.zone }
    /// The country of this exit address, if known.
    func knownCountry(for ip: String?) -> String? { located(ip)?.country }
    /// Known and recent: nothing to ask.
    func isKnown(_ ip: String) -> Bool {
        guard let l = located(ip) else { return false }
        return Date().timeIntervalSince(l.at) < 7 * 24 * 3600
    }

    /// The zone pages get for this exit, or nil = the phone's own clock.
    func zone(for ip: String?) -> String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments  // lab: force a zone
        if let i = args.firstIndex(of: "-zone"), i + 1 < args.count { return args[i + 1] }
        #endif
        return followsServer ? knownZone(for: ip) : nil
    }

    /// «Asia/Tashkent · UTC+5» for Settings.
    static func describe(_ zone: String) -> String {
        guard let tz = TimeZone(identifier: zone) else { return zone }
        let s = tz.secondsFromGMT()
        let h = abs(s) / 3600
        let m = abs(s) % 3600 / 60
        return zone + " · UTC" + (s < 0 ? "−" : "+") + "\(h)" + (m > 0 ? String(format: ":%02d", m) : "")
    }

    /// 🇫🇮 from «FI».
    static func flag(_ code: String?) -> String? {
        guard let code, code.count == 2 else { return nil }
        var s = ""
        for u in code.uppercased().unicodeScalars {
            guard let f = UnicodeScalar(127397 + u.value) else { return nil }
            s.unicodeScalars.append(f)
        }
        return s
    }

    /// «Финляндия» for «FI» in the phone's language.
    static func country(_ code: String?) -> String? { code.flatMap { Locale.current.localizedString(forRegionCode: $0) } }

    struct Answer: Equatable {
        let source: String
        let country: String
        let zone: String?
    }

    /// One service's country (ISO 3166 alpha-2) and IANA time zone, read from its own format.
    static func answer(_ source: String, _ data: Data) -> Answer? {
        let body = String(decoding: data, as: UTF8.self)
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        var country: String?
        var zone: String?
        switch source {
        case "ipinfo":
            country = o?["country"] as? String
            zone = o?["timezone"] as? String
        case "ipwho.is":
            country = o?["country_code"] as? String
            zone = (o?["timezone"] as? [String: Any])?["id"] as? String ?? o?["timezone"] as? String
        case "MaxMind":
            country = o?["country_code"] as? String
            zone = o?["timezone"] as? String
        case "IP2Location":
            country = o?["country_code"] as? String
        case "Cloudflare":
            country = body.split(separator: "\n").first { $0.hasPrefix("loc=") }.map { String($0.dropFirst(4)) }
        case "Apple":
            country = body.trimmingCharacters(in: .whitespacesAndNewlines)
        case "Google":
            // )]}' then [["en-GB","GB",null,"<address>",...: the second string is the country Google chose.
            if let r = body.range(of: #"\[\["[A-Za-z-]+","([A-Z]{2})""#, options: .regularExpression) {
                country = String(body[r].suffix(3).prefix(2))
            }
        default: break
        }
        guard let c = country?.trimmingCharacters(in: .whitespaces).uppercased(), c.count == 2,
            c.allSatisfy({ $0.isASCII && $0.isLetter }), c != "XX", c != "T1"
        else { return nil }
        let z = zone.flatMap { $0.contains("/") && TimeZone(identifier: $0) != nil ? $0 : nil }
        return Answer(source: source, country: c, zone: z)
    }

    /// The country most answers give — a real majority: at least three answers, at least two services for it and
    /// more than for any other country (regression test: one vote of three is a guess, two against two
    /// too). Then the zone most of the agreeing services give (ties: the service asked first), else the country's
    /// main zone. Nothing decided: pages that follow the server's clock wait (the owner, 18.12: «если так нельзя
    /// сделать, то он должен блокировать выход»).
    static func decide(_ answers: [Answer]) -> Located? {
        guard answers.count >= 3 else { return nil }
        var votes: [String: Int] = [:]
        for a in answers { votes[a.country, default: 0] += 1 }
        let order = services.map(\.name)
        let ranked = answers.sorted { (order.firstIndex(of: $0.source) ?? 99) < (order.firstIndex(of: $1.source) ?? 99) }
        let counts = votes.values.sorted(by: >)
        guard let best = counts.first, best >= 2, counts.count == 1 || counts[1] < best,
            let country = votes.first(where: { $0.value == best })?.key
        else { return nil }
        var zones: [String: Int] = [:]
        var zone: String?
        for a in ranked where a.country == country {
            guard let z = a.zone else { continue }
            zones[z, default: 0] += 1
            if zone == nil || zones[z]! > zones[zone!]! { zone = z }
        }
        guard let zone = zone ?? mainZone(country) else { return nil }
        let google = answers.first { $0.source == "Google" }?.country
        return Located(country: country, zone: zone, votes: best, total: answers.count,
                       google: google == country ? nil : google)
    }

    /// What the services said when they decided nothing: «2/7» (too few answered) or «FI 2 · US 2 · GB 1».
    static func tally(_ answers: [Answer]) -> String {
        guard answers.count >= 3 else { return "\(answers.count)/\(services.count)" }
        var votes: [String: Int] = [:]
        for a in answers { votes[a.country, default: 0] += 1 }
        return votes.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.key) \($0.value)" }.joined(separator: " · ")
    }

    /// Why the last look at an exit address decided nothing (shown while pages wait), and when it was.
    private var undecided: [String: (said: String, at: Date)] = [:]
    func unsettled(_ ip: String?) -> String? { ip.flatMap { undecided[$0]?.said } }

    /// The zone most people of a country live in, for a country no agreeing service gave a zone for.
    private static func mainZone(_ country: String) -> String? {
        let known: [String: String] = [
            "FI": "Europe/Helsinki", "SE": "Europe/Stockholm", "DE": "Europe/Berlin", "NL": "Europe/Amsterdam",
            "LV": "Europe/Riga", "LT": "Europe/Vilnius", "EE": "Europe/Tallinn", "PL": "Europe/Warsaw",
            "GB": "Europe/London", "FR": "Europe/Paris", "UZ": "Asia/Tashkent", "KZ": "Asia/Almaty",
            "TR": "Europe/Istanbul", "AE": "Asia/Dubai", "RU": "Europe/Moscow", "US": "America/New_York",
            "JP": "Asia/Tokyo", "SG": "Asia/Singapore", "AM": "Asia/Yerevan", "GE": "Asia/Tbilisi",
        ]
        return known[country]
    }

    /// Ask the seven services about `ip` through the tunnel, all at once. `done` is called once: with the zone, or
    /// with nil after `wait` seconds (the answer is still stored when it comes later, and pages get it from their
    /// next load).
    func lookup(_ ip: String, through session: URLSession, wait: TimeInterval = 7, done: @escaping (String?) -> Void) {
        var finished = false
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            if !finished {
                finished = true
                done(nil)
            }
        }
        guard !asking.contains(ip) else { return }
        // Undecided a moment ago: asked again after 30 s, not on every check (pages wait meanwhile).
        if let last = undecided[ip], Date().timeIntervalSince(last.at) < 30 {
            finished = true
            done(nil)
            return
        }
        asking.insert(ip)
        var answers: [Answer] = []
        var left = Self.services.count
        let settle = {
            self.asking.remove(ip)
            let decided = Self.decide(answers)
            self.undecided[ip] = decided == nil ? (Self.tally(answers), Date()) : nil
            if let decided, let data = try? JSONEncoder().encode(decided) {
                var all = self.all
                if all.count > 64 { all.removeAll() }
                all[ip] = data
                self.all = all
                NotificationCenter.default.post(name: Self.changed, object: nil)
            }
            if !finished {
                finished = true
                done(decided?.zone)
            }
        }
        for service in Self.services {
            var request = URLRequest(url: service.url, timeoutInterval: 6)
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            session.dataTask(with: request) { data, response, error in
                let ok = error == nil && (response as? HTTPURLResponse)?.statusCode == 200
                let answer = ok ? data.flatMap { Self.answer(service.name, $0) } : nil
                DispatchQueue.main.async {
                    if let answer { answers.append(answer) }
                    left -= 1
                    if left == 0 { settle() }
                }
            }.resume()
        }
    }
}
