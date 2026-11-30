import Foundation
import Security

/// Profiles (with their credentials) are kept in the Keychain of this device
/// only: never iCloud, never a backup, never a file in the container.
final class ProfileStore {
    enum LoadState: Equatable {
        case empty
        case loaded
        case unavailable(String)
        case corrupted(String)
    }

    static let shared = ProfileStore()
    /// A profile was removed (object: the removed ServerProfile): its pages, website data,
    /// tabs, favourites and history go with it.
    static let removed = Notification.Name("ProfileStore.removed")
    /// Make this profile the active one (object: its UUID). The browser switches the pages,
    /// the website data and the tunnel together.
    static let switchRequest = Notification.Name("ProfileStore.switch")
    /// The WebKit store every page used before profiles were separate (build ≤ 16).
    static let legacyStoreID = UUID(uuidString: "5B0E8C1C-6B2E-4D57-9E0A-1F7A9C3D2B10")!
    private let service: String
    private let defaults: UserDefaults
    private let account = "v1"
    private let activeKey = "activeProfile"

    private(set) var profiles: [ServerProfile] = []
    private(set) var loadState: LoadState = .empty
    var activeID: UUID? {
        get { defaults.string(forKey: activeKey).flatMap(UUID.init) }
        set { defaults.set(newValue?.uuidString, forKey: activeKey) }
    }
    var active: ServerProfile? { profiles.first { $0.id == activeID } ?? profiles.first }

    init(service: String = "app.ipbrowser.profiles", defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
        // iOS keeps Keychain items after an app is deleted; UserDefaults go with it.
        // A reinstalled app starts clean, as a person expects after «Delete App».
        if !defaults.bool(forKey: "installMarker") {
            SecItemDelete(query as CFDictionary)
            defaults.set(true, forKey: "installMarker")
        }
        reloadFromKeychain()
        // Build 17: every profile became a separate browser. The profile in use until now
        // keeps the old shared website data, favourites and history; the others start clean.
        // Only mark migration completed once Keychain read succeeded and migration persisted.
        if case .loaded = loadState, !defaults.bool(forKey: "profilesSeparate") {
            if var a = active, !profiles.contains(where: { $0.storeID == Self.legacyStoreID }) {
                a.storeID = Self.legacyStoreID
                if (try? upsert(a, updating: a.id)) != nil {
                    BrowserLibrary.adoptLegacy(into: a.id)
                    defaults.set(true, forKey: "profilesSeparate")
                }
            } else {
                defaults.set(true, forKey: "profilesSeparate")
            }
        } else if case .empty = loadState, !defaults.bool(forKey: "profilesSeparate") {
            defaults.set(true, forKey: "profilesSeparate")
        }
    }

    private func reloadFromKeychain() {
        do {
            let (loaded, found) = try load()
            var seen = Set<UUID>()
            profiles = loaded.filter { seen.insert($0.id).inserted }
            loadState = found ? .loaded : .empty
        } catch let err as LoadFailure {
            profiles = []
            switch err {
            case .unavailable(let msg): loadState = .unavailable(msg)
            case .corrupted(let msg): loadState = .corrupted(msg)
            }
        } catch {
            profiles = []
            loadState = .unavailable(error.localizedDescription)
        }
    }

    /// Ask the browser to switch to a profile (pages, data and tunnel together).
    static func requestSwitch(to id: UUID) { NotificationCenter.default.post(name: switchRequest, object: id) }

    /// Match an existing profile for safe in-place update:
    /// 1. Same profile UUID
    /// 2. Identical non-empty share links
    /// 3. Same exitIPv4 ONLY when dial endpoints also intersect (two distinct servers behind
    ///    a shared NAT exit IP never silently overwrite each other).
    func existing(for profile: ServerProfile) -> ServerProfile? {
        if let sameID = profiles.first(where: { $0.id == profile.id }) { return sameID }
        if !profile.links.isEmpty {
            let exact = profiles.filter { Set($0.links) == Set(profile.links) }
            if !exact.isEmpty { return exact.first { $0.id == activeID } ?? exact.first }
        }
        guard let exit = profile.exitIPv4 else { return nil }
        let newHosts = profile.dialHosts
        let sameServer = profiles.filter { candidate in
            guard candidate.exitIPv4 == exit else { return false }
            let oldHosts = candidate.dialHosts
            if !newHosts.isEmpty && !oldHosts.isEmpty {
                return !newHosts.isDisjoint(with: oldHosts)
            }
            return newHosts.isEmpty && oldHosts.isEmpty
        }
        return sameServer.first { $0.id == activeID } ?? sameServer.first
    }

    /// Always add as a brand-new profile with its own browser identity and website store.
    @discardableResult
    func insertNew(_ profile: ServerProfile) throws -> ServerProfile {
        try ensureWritable()
        var fresh = profile
        if profiles.contains(where: { $0.id == fresh.id }) {
            fresh.id = UUID()
            fresh.storeID = nil
        }
        let list = profiles + [fresh]
        try save(list)
        profiles = list
        loadState = .loaded
        return fresh
    }

    /// Adds or updates a profile (`updating` pins an explicit target profile when chosen by the user).
    /// Management credentials are only preserved if the updated links still dial the managed host.
    @discardableResult
    func upsert(_ profile: ServerProfile, updating targetID: UUID? = nil) throws -> ServerProfile {
        try ensureWritable()
        var list = profiles
        var stored = profile
        let old =
            targetID.flatMap { id in list.first(where: { $0.id == id }) }
            ?? existing(for: profile)
        if let old, let i = list.firstIndex(where: { $0.id == old.id }) {
            if old.id != profile.id {
                stored.id = old.id
                stored.storeID = old.storeID
                stored.name = old.name  // the person's own name stays
                stored.created = old.created
                if stored.exitIPv4 == nil { stored.exitIPv4 = old.exitIPv4 }
                if stored.management == nil, let oldMgmt = old.management {
                    let hosts = stored.dialHosts
                    if hosts.contains(oldMgmt.host.lowercased()) {
                        stored.management = oldMgmt
                    }
                }
            }
            list[i] = stored
        } else {
            list.append(profile)
        }
        try save(list)
        profiles = list
        loadState = .loaded
        return stored
    }

    /// Copy only server access, with a fresh browser identity. No website data, tabs,
    /// library, or SSH administration key is copied; deletion remains local to this copy.
    @discardableResult
    func duplicate(_ id: UUID) throws -> ServerProfile {
        try ensureWritable()
        guard let source = profiles.first(where: { $0.id == id }) else {
            throw AppError.message(L("profiles.missing"))
        }
        let base = String(format: L("profiles.copy.name"), source.title)
        var name = base
        var suffix = 2
        while profiles.contains(where: { $0.title == name }) {
            name = "\(base) \(suffix)"
            suffix += 1
        }
        let copy = source.isolatedCopy(named: name)
        let list = profiles + [copy]
        try save(list)  // deliberately not upsert: equal credentials must not merge copies
        profiles = list
        loadState = .loaded
        return copy
    }

    func remove(_ id: UUID) throws {
        try ensureWritable()
        guard let gone = profiles.first(where: { $0.id == id }) else { return }
        let list = profiles.filter { $0.id != id }
        try save(list)
        profiles = list
        if activeID == id { activeID = list.first?.id }
        NotificationCenter.default.post(name: Self.removed, object: gone)
    }

    /// Fail closed: never overwrite an unreadable or corrupted Keychain blob with an empty list + 1 item.
    private func ensureWritable() throws {
        switch loadState {
        case .empty, .loaded:
            return
        case .unavailable:
            reloadFromKeychain()
            switch loadState {
            case .empty, .loaded: return
            case .unavailable(let msg), .corrupted(let msg): throw AppError.message(msg)
            }
        case .corrupted(let msg):
            throw AppError.message(msg)
        }
    }

    private enum LoadFailure: Error {
        case unavailable(String)
        case corrupted(String)
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false,
        ]
    }

    private func load() throws -> (profiles: [ServerProfile], found: Bool) {
        var read = query
        read[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &out)
        if status == errSecItemNotFound { return ([], false) }
        guard status == errSecSuccess, let data = out as? Data else {
            throw LoadFailure.unavailable(L("keychain.read") + " (\(status))")
        }
        do {
            return (try JSONDecoder().decode([ServerProfile].self, from: data), true)
        } catch {
            throw LoadFailure.corrupted(L("keychain.read") + " (decode)")
        }
    }

    private func save(_ list: [ServerProfile]) throws {
        let data = try JSONEncoder().encode(list)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw AppError.message(L("keychain.write") + " (\(status))") }
    }
}
