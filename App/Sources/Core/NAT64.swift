import Foundation
import Network

/// Resolve only the server endpoint. The original host remains the TLS identity, the pinned
/// SSH host and the expected exit. Names and page destinations never go to this resolver.
enum NAT64 {
    static func address(for host: String) -> String? {
        Resolver().address(for: host)
    }

    /// The prefix belongs to the current network. Share discovery across a single configuration
    /// (including UDP hops), then discard it so a network change cannot reuse a stale prefix.
    final class Resolver {
        private let discover: () -> [IPv6Address]
        private lazy var prefix = Prefix.discover(in: discover())

        init(discover: @escaping () -> [IPv6Address] = { lookup("ipv4only.arpa.", family: AF_INET6) }) {
            self.discover = discover
        }

        func address(for host: String) -> String? {
            guard IPv4Literal.isValid(host), let ip = IPv4Address(host) else { return nil }
            return resolve(ip, system: lookup(host, family: AF_UNSPEC), noRoute: noIPv4Route(to: ip))
        }

        // AI_DEFAULT can return an IPv4 literal even with no IPv4 route. Only in that case
        // ask the network's DNS64 for its prefix. Never assume a fixed well-known prefix.
        func resolve(_ ip: IPv4Address, system: [IPv6Address], noRoute: @autoclosure () -> Bool) -> String? {
            if let native = system.first(where: { !$0.isIPv4Mapped }) { return numericHost(native) }
            guard noRoute() else { return nil }
            return prefix?.embed(ip).flatMap(numericHost)
        }
    }

    private static func numericHost(_ address: IPv6Address) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return address.rawValue.withUnsafeBytes { bytes in
            guard inet_ntop(AF_INET6, bytes.baseAddress, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return nil
            }
            return String(cString: buffer)
        }
    }

    /// Connecting a UDP socket selects a route locally. No packet is sent. Permissions errors
    /// and indeterminate results must not cause us to substitute a different destination.
    private static func noIPv4Route(to address: IPv4Address) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = UInt16(443).bigEndian
        target.sin_addr = address.rawValue.withUnsafeBytes { $0.loadUnaligned(as: in_addr.self) }
        return withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) < 0 else { return false }
                return errno == ENETUNREACH
            }
        }
    }

    private static func lookup(_ host: String, family: Int32) -> [IPv6Address] {
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_flags = family == AF_UNSPEC ? AI_DEFAULT : 0
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        var results = [IPv6Address]()
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            defer { cursor = info.pointee.ai_next }
            if info.pointee.ai_family == AF_INET { return [] }
            guard info.pointee.ai_family == AF_INET6, let sockaddr = info.pointee.ai_addr else { continue }
            let bytes = sockaddr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) }
            }
            if let v6 = IPv6Address(bytes) { results.append(v6) }
        }
        return results
    }

    /// RFC 7050 discovery, using the six RFC 6052 layouts. For prefixes shorter than /96
    /// the reserved octet at index 8 separates the IPv4 bytes (or precedes them for /64).
    struct Prefix: Hashable {
        private let bytes: [UInt8]

        static func discover(in answers: [IPv6Address]) -> Prefix? {
            var candidates = Set<Prefix>()
            for answer in answers where !answer.isIPv4Mapped && !answer.isMulticast && !answer.isLinkLocal {
                let raw = Array(answer.rawValue)
                guard raw[8] == 0 else { continue }
                for length in [4, 5, 6, 7, 8, 12] {
                    let prefix = Prefix(bytes: Array(raw.prefix(length)))
                    guard prefix.bytes.contains(where: { $0 != 0 }) else { continue }
                    // Match the entire record, including the reserved octet and zero suffix.
                    for last: UInt8 in [170, 171] where prefix.encoded([192, 0, 0, last]) == raw {
                        candidates.insert(prefix)
                    }
                }
            }
            return candidates.count == 1 ? candidates.first : nil
        }

        private func encoded(_ ipv4: [UInt8]) -> [UInt8] {
            var buf = bytes + ipv4
            if bytes.count < 12 { buf.insert(0, at: 8) }
            return buf + Array(repeating: 0, count: 16 - buf.count)
        }

        func embed(_ ip: IPv4Address) -> IPv6Address? {
            IPv6Address(Data(encoded(Array(ip.rawValue))))
        }
    }

    /// One core outbound with every IPv4 literal it dials (`address`, the hop list `remoteIPs`) replaced
    /// by what `resolve` gives for it; the TLS name is kept (set to the original address if it was empty),
    /// so the server's certificate is checked against the same name as on any network.
    static func rewrite(_ outbound: [String: Any], resolve: (String) -> String?) -> [String: Any] {
        var original: String?
        func walk(_ value: Any, key: String) -> Any {
            if let dict = value as? [String: Any] {
                var out: [String: Any] = [:]
                for (k, v) in dict { out[k] = walk(v, key: k) }
                return out
            }
            if let list = value as? [Any] {
                return list.map { item -> Any in
                    if key == "remoteIPs", let ip = item as? String { return resolve(ip) ?? ip }
                    return walk(item, key: "")
                }
            }
            if key == "address", let ip = value as? String, IPv4Literal.isValid(ip), let v6 = resolve(ip) {
                original = original ?? ip
                return v6
            }
            return value
        }
        guard var out = walk(outbound, key: "") as? [String: Any] else { return outbound }
        if let original, var stream = out["streamSettings"] as? [String: Any], stream["security"] as? String == "tls" {
            var tls = stream["tlsSettings"] as? [String: Any] ?? [:]
            if (tls["serverName"] as? String ?? "").isEmpty { tls["serverName"] = original }
            stream["tlsSettings"] = tls
            out["streamSettings"] = stream
        }
        return out
    }
}

enum IPv4Literal {
    static func isValid(_ text: String) -> Bool {
        var address = in_addr()
        return text.split(separator: ".").count == 4 && inet_pton(AF_INET, text, &address) == 1
    }
}
