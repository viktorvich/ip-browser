import Foundation
import Network

/// A profile as the app uses it: the browser (its id, name and website data) joined with the server it goes out
/// through (links, proven exit, management). Profiles are separate browsers like Safari profiles: their own website
/// data (cookies, storage, caches, service workers), tabs, favourites, history and clock (the exit's time zone).
/// Several profiles can share one server; a profile's server can change while its data stays (ProfileStore keeps
/// them apart). «Напрямую» is the profile without a server: the device's own way. Only the active profile has
/// pages and a tunnel. Every outbound of a server ends on the same machine, so its kinds share one exit address.
struct ServerProfile: Codable, Identifiable, Equatable {
    enum Origin: String, Codable { case installed, imported }

    var id = UUID()
    var name: String
    /// Share links (hy2:// = HOP, vless:// = XHTTP fallback). They contain
    /// credentials, so the whole profile list lives only in the Keychain.
    var links: [String]
    /// The exit address the browser must see before any website opens.
    /// Installed servers report it; imported keys pin the first verified one.
    var exitIPv4: String?
    var origin: Origin
    var created = Date()
    /// Management access for servers this app installed (SSH host, port,
    /// user, pinned host key, the app's own key). Nil for imported keys.
    var management: Management?
    /// The WebKit website data store of this profile (nil = the profile's own id). The
    /// profile that was active when profiles became separate keeps the old shared store,
    /// so its logins stay where the person left them.
    var storeID: UUID?
    /// The server this profile goes out through (nil for a profile not stored yet, and for «Напрямую»).
    var serverID: UUID?
    /// That server's own name (as the person or its subscription calls it).
    var serverName: String?
    /// «Напрямую»: no server, the device's own way.
    var direct: Bool?

    var dataStoreID: UUID { storeID ?? id }
    var isDirect: Bool { direct == true }

    /// What the profile bar shows: the person's own name, or the exit's country when the
    /// name is only an address («Финляндия», «Латвия»).
    var title: String {
        if isDirect { return name.isEmpty ? L("profile.direct") : name }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let bare =
            trimmed.isEmpty || IPv4Address(trimmed) != nil || trimmed == management?.host
            || trimmed == L("server.default")
        if bare, let code = Region.shared.knownCountry(for: exitIPv4),
            let country = Locale.current.localizedString(forRegionCode: code)
        {
            return country
        }
        return trimmed.isEmpty ? L("server.default") : trimmed
    }

    /// The exit country's flag, or nil while the country is not known.
    var flag: String? { isDirect ? nil : Region.flag(Region.shared.knownCountry(for: exitIPv4)) }

    struct Management: Codable, Equatable {
        var host: String
        var port: Int
        var user: String
        var hostKey: String  // OpenSSH public host key, pinned on first install
        var privateKeyPEM: String  // the app's own ed25519 key, added to authorized_keys
        var device: String  // this device's credential name on the server
    }

    var kinds: [String] { links.map(XrayEngine.kind(of:)) }

    /// A server's own entry seen as a profile (sharing its access, managing its devices).
    static func of(_ s: Server) -> ServerProfile {
        ServerProfile(
            id: s.id, name: s.name, links: s.links, exitIPv4: s.exitIPv4, origin: s.origin, created: s.created,
            management: s.management, storeID: nil, serverID: s.id, serverName: s.name, direct: nil)
    }

    /// What each door is called in the app: HOP, XHTTP, REALITY, TLS, gRPC, WS, SS…
    static func doorNames(_ links: [String]) -> [String] {
        links.map { link in
            let scheme = link.prefix { $0 != ":" }.lowercased()
            let query = URLComponents(string: link)?.queryItems ?? []
            func q(_ k: String) -> String { query.first { $0.name == k }?.value?.lowercased() ?? "" }
            switch scheme {
            case "hy2", "hysteria2", "hysteria": return "HOP"
            case "tuic": return "TUIC"
            case "ss": return "SS"
            default:
                switch q("type") {
                case "xhttp", "splithttp": return "XHTTP"
                case "grpc": return "gRPC"
                case "ws": return "WS"
                case "httpupgrade": return "HTTPUpgrade"
                default: return q("security") == "reality" ? "REALITY" : "TLS"
                }
            }
        }
    }

    /// Normalized dial endpoints parsed from share links (distinct from the NAT/exit IPv4).
    var dialHosts: Set<String> {
        Set(links.compactMap { AccessKey.Link($0)?.host })
    }
}

/// Where a profile's connections leave: the person's own server (installed by this app or added by key) or a
/// server of a subscription. Kept in the Keychain with the profiles (its links hold credentials).
struct Server: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var links: [String]
    /// The exit address sites see, proven by the app (installed servers report it; others pin the first proven one).
    var exitIPv4: String?
    var origin: ServerProfile.Origin
    var management: ServerProfile.Management?
    /// The subscription it came from (nil: the person's own).
    var source: UUID?
    /// The subscription no longer lists it; it stays while a profile goes out through it.
    var gone: Bool?
    var created = Date()
    /// Its doors as its subscription names them (Kit).
    var doors: [String]?

    var doorNames: [String] { doors ?? ServerProfile.doorNames(links) }

    var flag: String? { Region.flag(Region.shared.knownCountry(for: exitIPv4)) }
    var kinds: [String] { links.map(XrayEngine.kind(of:)) }
    var host: String? { links.lazy.compactMap { AccessKey.Link($0)?.host }.first }
}

/// A subscription: an https link to a list of servers its owner keeps current (Stash, Clash/mihomo, v2rayNG,
/// Xray). Fetched through the active profile's proven exit; refreshed after the interval its owner gives.
struct Source: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var url: String
    var hours: Int
    var updated: Date?
    var tried: Date?
    var error: String?
}

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case let .message(text) = self { return text }
        return nil
    }
}

func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }
