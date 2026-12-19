import Crypto
import Foundation
import LibXray
import NIOSSH
import Security

/// Kit (Kit/, the Go part IPSurf for iPhone, Mac and Android share), linked into LibXray beside the core: a
/// subscription or a pasted text as servers, the User-Agent a subscription server needs, SSH keys in every
/// common format. It never logs keys or links.
enum Kit {
    struct Found {
        let format: String
        let servers: [ProfileStore.Choice]
        let skipped: Int
    }

    /// Servers in a subscription document or a pasted text (mihomo/Clash or Stash YAML, Xray JSON, Base64, share
    /// links): only those the app can reach with encryption to the server, each as the links of one host.
    static func servers(_ text: String) throws -> Found {
        var error: NSError?
        let json = IpsurfkitServers(text, &error)
        if error != nil { throw AppError.message(L("kit.none")) }
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
            let list = o["servers"] as? [[String: Any]]
        else { throw AppError.message(L("kit.none")) }
        var out: [ProfileStore.Choice] = []
        for s in list {
            guard let host = s["host"] as? String, let links = s["links"] as? [String], !links.isEmpty,
                (try? XrayEngine.validate(links: links)) != nil
            else { continue }
            out.append(
                .init(name: (s["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? host, host: host, links: links,
                      doors: s["doors"] as? [String] ?? []))
        }
        guard !out.isEmpty else { throw AppError.message(L("kit.none")) }
        return Found(format: o["format"] as? String ?? "", servers: out,
                     skipped: (o["skipped"] as? Int ?? 0) + list.count - out.count)
    }

    /// The User-Agent the subscription at `url` answers its full document to.
    static func agent(_ url: String) -> String { IpsurfkitSubscriptionAgent(url) + " (IPSurf)" }

    enum KeyProblem: LocalizedError {
        case passphrase, rsa, unreadable
        var errorDescription: String? {
            switch self {
            case .passphrase: return L("sshkey.passphrase")
            case .rsa: return L("sshkey.rsa")
            case .unreadable: return L("sshkey.invalid")
            }
        }
    }

    struct SSHKey {
        let key: NIOSSHPrivateKey
        /// «Ed25519», «ECDSA P-256»…
        let kind: String
        let fingerprint: String
    }

    /// A private key a person has: OpenSSH (encrypted too), PEM PKCS#1/PKCS#8/SEC1 (encrypted too), PuTTY .ppk.
    /// Ed25519 and ECDSA P-256/384/521 log in; RSA is read but swift-nio-ssh has no RSA client keys.
    static func sshKey(_ text: String, passphrase: String) throws -> SSHKey {
        var error: NSError?
        let json = IpsurfkitSSHKey(text, passphrase, &error)
        if let error {
            throw error.localizedDescription.contains("passphrase") ? KeyProblem.passphrase : KeyProblem.unreadable
        }
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
            let type = o["type"] as? String, let raw = (o["private"] as? String).flatMap({ Data(base64Encoded: $0) })
        else { throw KeyProblem.unreadable }
        let fingerprint = o["fingerprint"] as? String ?? ""
        do {
            switch type {
            case "ssh-ed25519":
                return SSHKey(key: NIOSSHPrivateKey(ed25519Key: try .init(rawRepresentation: raw)), kind: "Ed25519",
                              fingerprint: fingerprint)
            case "ecdsa-sha2-nistp256":
                return SSHKey(key: NIOSSHPrivateKey(p256Key: try .init(rawRepresentation: raw)), kind: "ECDSA P-256",
                              fingerprint: fingerprint)
            case "ecdsa-sha2-nistp384":
                return SSHKey(key: NIOSSHPrivateKey(p384Key: try .init(rawRepresentation: raw)), kind: "ECDSA P-384",
                              fingerprint: fingerprint)
            case "ecdsa-sha2-nistp521":
                return SSHKey(key: NIOSSHPrivateKey(p521Key: try .init(rawRepresentation: raw)), kind: "ECDSA P-521",
                              fingerprint: fingerprint)
            case "ssh-rsa":
                throw KeyProblem.rsa
            default:
                throw KeyProblem.unreadable
            }
        } catch let problem as KeyProblem {
            throw problem
        } catch {
            throw KeyProblem.unreadable
        }
    }
}

/// This iPhone's own SSH key: made once, kept in the Keychain of this device only, its public line given to the
/// hoster (or the server's authorized_keys) so the app can install a server without its password.
enum DeviceKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.ipbrowser.devicekey",
        kSecAttrAccount as String: "ssh-ed25519", kSecAttrSynchronizable as String: false,
    ]

    static func key() throws -> Curve25519.Signing.PrivateKey {
        var read = query
        read[kSecReturnData as String] = true
        var out: CFTypeRef?
        if SecItemCopyMatching(read as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
            let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
        {
            return key
        }
        let key = Curve25519.Signing.PrivateKey()
        var add = query
        add[kSecValueData as String] = key.rawRepresentation
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemDelete(query as CFDictionary)
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw AppError.message(L("keychain.write") + " (\(status))") }
        return key
    }

    /// «ssh-ed25519 AAAA… ipsurf-iphone»
    static func publicLine() throws -> String {
        String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: try key()).publicKey) + " ipsurf-iphone"
    }
}
