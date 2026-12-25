import Foundation
import Security

/// Profiles, servers and subscriptions (with their credentials) are kept in the Keychain of this device
/// only: never iCloud, never a backup, never a file in the container.
///
/// A profile is a browser (its website data, tabs, favourites, history and clock) going out through one server;
/// servers are the person's own (installed or added by key) and those of subscriptions. One profile, «Напрямую»,
/// always exists and has no server: the device's own way. Up to 1.0.4 a profile kept its server inside it
/// (Keychain item "v1"); it moves out once, under the same id, and the old item goes.
final class ProfileStore {
    enum LoadState: Equatable {
        case empty
        case loaded
        case unavailable(String)
        case corrupted(String)
    }

    /// What the Keychain item holds.
    struct Library: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var id: UUID
            var name: String
            /// nil: «Напрямую».
            var server: UUID?
            var storeID: UUID?
            var created: Date
        }
        var profiles: [Entry] = []
        var servers: [Server] = []
        var sources: [Source] = []
    }

    static let shared = ProfileStore()
    /// A profile was removed (object: the removed ServerProfile): its pages, website data,
    /// tabs, favourites and history go with it.
    static let removed = Notification.Name("ProfileStore.removed")
    /// Make this profile the active one (object: its UUID). The browser switches the pages,
    /// the website data and the tunnel together.
    static let switchRequest = Notification.Name("ProfileStore.switch")
    /// Servers or subscriptions changed (lists in Settings follow).
    static let changed = Notification.Name("ProfileStore.changed")
    /// The WebKit store every page used before profiles were separate (build ≤ 16).
    static let legacyStoreID = UUID(uuidString: "5B0E8C1C-6B2E-4D57-9E0A-1F7A9C3D2B10")!
    private let service: String
    private let defaults: UserDefaults
    private let legacyAccount = "v1"
    private let account = "v2"
    private let activeKey = "activeProfile"

    private(set) var library = Library()
    private(set) var loadState: LoadState = .empty

    /// Every profile joined with its server, in the order they were made.
    var profiles: [ServerProfile] { library.profiles.map(view) }
    var servers: [Server] { library.servers }
    var sources: [Source] { library.sources }

    var activeID: UUID? {
        get { defaults.string(forKey: activeKey).flatMap(UUID.init) }
        set { defaults.set(newValue?.uuidString, forKey: activeKey) }
    }
    /// The chosen profile; without a choice the first with a server. «Напрямую» is never chosen for the person:
    /// with no server at all the start page welcomes them.
    var active: ServerProfile? {
        let all = profiles
        return all.first { $0.id == activeID } ?? all.first { !$0.isDirect }
    }
    var directProfile: ServerProfile? { profiles.first(where: \.isDirect) }
    /// A profile other than «Напрямую» exists.
    var hasServerProfile: Bool { library.profiles.contains { $0.server != nil } }

    init(service: String = "app.ipbrowser.profiles", defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
        // iOS keeps Keychain items after an app is deleted; UserDefaults go with it.
        // A reinstalled app starts clean, as a person expects after «Delete App».
        if !defaults.bool(forKey: "installMarker") {
            SecItemDelete(query(legacyAccount) as CFDictionary)
            SecItemDelete(query(account) as CFDictionary)
            defaults.set(true, forKey: "installMarker")
        }
        reloadFromKeychain()
        // Build 17: every profile became a separate browser. The profile in use until now
        // keeps the old shared website data, favourites and history; the others start clean.
        // Only mark migration completed once Keychain read succeeded and migration persisted.
        if case .loaded = loadState, !defaults.bool(forKey: "profilesSeparate") {
            if let a = active, !library.profiles.contains(where: { $0.storeID == Self.legacyStoreID }),
                let i = library.profiles.firstIndex(where: { $0.id == a.id })
            {
                var next = library
                next.profiles[i].storeID = Self.legacyStoreID
                if (try? save(next)) != nil {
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

    private func view(_ e: Library.Entry) -> ServerProfile {
        guard let sid = e.server, let s = library.servers.first(where: { $0.id == sid }) else {
            // Keep a broken binding visible and editable. Only an unbound profile is Direct.
            return ServerProfile(
                id: e.id, name: e.name, links: [], exitIPv4: nil, origin: .imported, created: e.created,
                management: nil, storeID: e.storeID, serverID: e.server, serverName: nil, direct: e.server == nil)
        }
        return ServerProfile(
            id: e.id, name: e.name, links: s.links, exitIPv4: s.exitIPv4, origin: s.origin, created: e.created,
            management: s.management, storeID: e.storeID, serverID: s.id, serverName: s.name, direct: nil)
    }

    private func reloadFromKeychain() {
        do {
            var (loaded, found) = try load()
            var seen = Set<UUID>()
            loaded.profiles = loaded.profiles.filter { seen.insert($0.id).inserted }
            // «Напрямую» always exists (its id is its website data's, so it is stored at once).
            if !loaded.profiles.contains(where: { $0.server == nil }) {
                loaded.profiles.append(.init(id: UUID(), name: L("profile.direct"), server: nil, created: Date()))
                try save(loaded)
                found = true
            }
            library = loaded
            loadState = loaded.profiles.contains { $0.server != nil } || found ? .loaded : .empty
        } catch let err as LoadFailure {
            library = Library()
            switch err {
            case .unavailable(let msg): loadState = .unavailable(msg)
            case .corrupted(let msg): loadState = .corrupted(msg)
            }
        } catch {
            library = Library()
            loadState = .unavailable(error.localizedDescription)
        }
    }

    /// Ask the browser to switch to a profile (pages, data and tunnel together).
    static func requestSwitch(to id: UUID) { NotificationCenter.default.post(name: switchRequest, object: id) }

    /// Match an existing profile with a server for safe in-place update:
    /// 1. Same profile UUID
    /// 2. Identical non-empty share links
    /// 3. Same exitIPv4 ONLY when dial endpoints also intersect (two distinct servers behind
    ///    a shared NAT exit IP never silently overwrite each other).
    func existing(for profile: ServerProfile) -> ServerProfile? {
        let all = profiles.filter { !$0.isDirect }
        if let sameID = all.first(where: { $0.id == profile.id }) { return sameID }
        if !profile.links.isEmpty {
            let exact = all.filter { Set($0.links) == Set(profile.links) }
            if !exact.isEmpty { return exact.first { $0.id == activeID } ?? exact.first }
        }
        guard let exit = profile.exitIPv4 else { return nil }
        let newHosts = profile.dialHosts
        let sameServer = all.filter { candidate in
            guard candidate.exitIPv4 == exit else { return false }
            let oldHosts = candidate.dialHosts
            if !newHosts.isEmpty && !oldHosts.isEmpty {
                return !newHosts.isDisjoint(with: oldHosts)
            }
            return newHosts.isEmpty && oldHosts.isEmpty
        }
        return sameServer.first { $0.id == activeID } ?? sameServer.first
    }

    /// A server for this access: the person's own one with exactly these links, else a new one.
    private func ownServer(for profile: ServerProfile, in next: inout Library) -> UUID {
        if let same = next.servers.first(where: { $0.source == nil && Set($0.links) == Set(profile.links) }) {
            return same.id
        }
        let server = Server(
            name: profile.name, links: profile.links, exitIPv4: profile.exitIPv4, origin: profile.origin,
            management: profile.management)
        next.servers.append(server)
        return server.id
    }

    /// Always add as a brand-new profile with its own browser identity and website store.
    @discardableResult
    func insertNew(_ profile: ServerProfile) throws -> ServerProfile {
        try ensureWritable()
        var next = library
        var id = profile.id
        if next.profiles.contains(where: { $0.id == id }) { id = UUID() }
        let server = ownServer(for: profile, in: &next)
        next.profiles.append(.init(id: id, name: profile.name, server: server, storeID: nil, created: Date()))
        try commit(next)
        return profiles.first { $0.id == id }!
    }

    /// Adds or updates a profile (`updating` pins an explicit target profile when chosen by the user). The access
    /// (links, exit, management) belongs to the profile's server: every profile through it gets it. Management
    /// credentials are only preserved if the updated links still dial the managed host.
    @discardableResult
    func upsert(_ profile: ServerProfile, updating targetID: UUID? = nil) throws -> ServerProfile {
        try ensureWritable()
        var next = library
        let old = (targetID.flatMap { id in profiles.first(where: { $0.id == id }) } ?? existing(for: profile))
            .flatMap { $0.isDirect ? nil : $0 }
        guard let old, let i = next.profiles.firstIndex(where: { $0.id == old.id }),
            let sid = next.profiles[i].server, let s = next.servers.firstIndex(where: { $0.id == sid })
        else {
            let server = ownServer(for: profile, in: &next)
            let id = next.profiles.contains(where: { $0.id == profile.id }) ? UUID() : profile.id
            next.profiles.append(.init(id: id, name: profile.name, server: server, storeID: nil, created: Date()))
            try commit(next)
            return profiles.first { $0.id == id }!
        }
        if old.id == profile.id { next.profiles[i].name = profile.name }  // else the person's own name stays
        var server = next.servers[s]
        server.links = profile.links
        server.origin = profile.origin
        if let exit = profile.exitIPv4 { server.exitIPv4 = exit }
        if let m = profile.management {
            server.management = m
        } else if let m = server.management, !profile.dialHosts.contains(m.host.lowercased()) {
            server.management = nil
        }
        server.gone = nil
        next.servers[s] = server
        try commit(next)
        return profiles.first { $0.id == old.id }!
    }

    /// A new profile (its own browser) going out through the same server as `id`. No website data, tabs or library
    /// are copied.
    @discardableResult
    func duplicate(_ id: UUID) throws -> ServerProfile {
        guard let source = profiles.first(where: { $0.id == id }), let server = source.serverID else {
            throw AppError.message(L("profiles.missing"))
        }
        let base = String(format: L("profiles.copy.name"), source.title)
        var name = base
        var suffix = 2
        while profiles.contains(where: { $0.title == name }) {
            name = "\(base) \(suffix)"
            suffix += 1
        }
        return try newProfile(named: name, server: server)
    }

    /// A new profile (its own browser) going out through this server.
    @discardableResult
    func newProfile(named name: String, server: UUID) throws -> ServerProfile {
        try ensureWritable()
        guard library.servers.contains(where: { $0.id == server }) else { throw AppError.message(L("profiles.missing")) }
        var next = library
        let id = UUID()
        next.profiles.append(.init(id: id, name: name, server: server, storeID: nil, created: Date()))
        try commit(next)
        return profiles.first { $0.id == id }!
    }

    /// The profile goes out through another server from now on; its website data, tabs and favourites stay. A
    /// profile still called after its server (never renamed by the person) takes the new server's name.
    @discardableResult
    func assign(_ profileID: UUID, server: UUID) throws -> ServerProfile {
        try ensureWritable()
        var next = library
        guard let i = next.profiles.firstIndex(where: { $0.id == profileID }), next.profiles[i].server != nil,
            let target = next.servers.first(where: { $0.id == server })
        else { throw AppError.message(L("profiles.missing")) }
        let before = next.servers.first { $0.id == next.profiles[i].server }
        if let before, next.profiles[i].name == before.name { next.profiles[i].name = target.name }
        next.profiles[i].server = server
        try commit(next)
        return profiles.first { $0.id == profileID }!
    }

    /// Profiles going out through this server.
    func users(of server: UUID) -> [ServerProfile] { profiles.filter { $0.serverID == server } }

    func remove(_ id: UUID) throws {
        try ensureWritable()
        guard let gone = profiles.first(where: { $0.id == id }), !gone.isDirect else { return }
        var next = library
        next.profiles.removeAll { $0.id == id }
        // Its own server goes with it when no other profile uses it, as before servers were shared.
        if let sid = gone.serverID, !next.profiles.contains(where: { $0.server == sid }),
            next.servers.first(where: { $0.id == sid })?.source == nil
        {
            next.servers.removeAll { $0.id == sid }
        }
        try commit(next)
        if activeID == id { activeID = next.profiles.first { $0.server != nil }?.id }
        NotificationCenter.default.post(name: Self.removed, object: gone)
    }

    func renameDirect(_ name: String) throws {
        try ensureWritable()
        var next = library
        guard let i = next.profiles.firstIndex(where: { $0.server == nil }) else { return }
        next.profiles[i].name = name
        try commit(next)
    }

    // MARK: servers and subscriptions

    func renameServer(_ id: UUID, to name: String) throws {
        try ensureWritable()
        var next = library
        guard let i = next.servers.firstIndex(where: { $0.id == id }) else { return }
        // Profiles called after it follow its name.
        for p in next.profiles.indices where next.profiles[p].server == id && next.profiles[p].name == next.servers[i].name {
            next.profiles[p].name = name
        }
        next.servers[i].name = name
        try commit(next)
    }

    /// A server no profile uses. Returns it (its management key goes with it).
    @discardableResult
    func removeServer(_ id: UUID) throws -> Server? {
        try ensureWritable()
        guard users(of: id).isEmpty, let server = library.servers.first(where: { $0.id == id }) else { return nil }
        var next = library
        next.servers.removeAll { $0.id == id }
        try commit(next)
        return server
    }

    /// One server of a subscription or a pasted list, as Kit read it.
    struct Choice: Equatable {
        let name: String
        let host: String
        let links: [String]
        let doors: [String]
    }

    /// A subscription and its servers: new ones are added, those it no longer has go unless a profile uses them, the
    /// rest keep their id and proven exit while their links stay the same. A refresh keeps the name the person sees;
    /// a new subscription is numbered when another already has its name. Returns the subscription.
    @discardableResult
    func setSource(_ id: UUID?, name: String, url: String, hours: Int, servers list: [Choice]) throws -> Source {
        try ensureWritable()
        var next = library
        let old = id.flatMap { id in next.sources.first { $0.id == id } }
        var source = old ?? Source(name: name, url: url, hours: hours)
        if old == nil {
            let taken = Set(next.sources.map(\.name))
            var n = 2
            while taken.contains(source.name) {
                source.name = "\(name) \(n)"
                n += 1
            }
        }
        source.url = url
        source.hours = hours
        source.updated = Date()
        source.tried = nil
        source.error = nil
        var kept: [String: UUID] = [:]  // name|host -> server
        for s in next.servers where s.source == source.id { kept[s.name + "|" + (s.host ?? "")] = s.id }
        var seen = Set<UUID>()
        for c in list {
            if let sid = kept[c.name + "|" + c.host], !seen.contains(sid),
                let i = next.servers.firstIndex(where: { $0.id == sid })
            {
                if next.servers[i].links != c.links {
                    next.servers[i].links = c.links
                }
                next.servers[i].doors = c.doors
                next.servers[i].gone = nil
                seen.insert(sid)
            } else {
                let s = Server(name: c.name, links: c.links, exitIPv4: nil, origin: .imported, source: source.id,
                               doors: c.doors)
                next.servers.append(s)
                seen.insert(s.id)
            }
        }
        for sid in kept.values where !seen.contains(sid) {
            if next.profiles.contains(where: { $0.server == sid }) {
                if let i = next.servers.firstIndex(where: { $0.id == sid }) { next.servers[i].gone = true }
            } else {
                next.servers.removeAll { $0.id == sid }
            }
        }
        if let i = next.sources.firstIndex(where: { $0.id == source.id }) {
            next.sources[i] = source
        } else {
            next.sources.append(source)
        }
        try commit(next)
        return source
    }

    func sourceFailed(_ id: UUID, error: String) {
        guard let i = library.sources.firstIndex(where: { $0.id == id }), (try? ensureWritable()) != nil else { return }
        var next = library
        next.sources[i].error = error
        next.sources[i].tried = Date()
        try? commit(next)
    }

    func renameSource(_ id: UUID, to name: String) throws {
        try ensureWritable()
        var next = library
        guard let i = next.sources.firstIndex(where: { $0.id == id }) else { return }
        next.sources[i].name = name
        try commit(next)
    }

    /// Its servers leave the list; profiles that chose one of them keep going out through it.
    func removeSource(_ id: UUID) throws {
        try ensureWritable()
        var next = library
        for s in next.servers where s.source == id {
            if next.profiles.contains(where: { $0.server == s.id }) {
                if let i = next.servers.firstIndex(where: { $0.id == s.id }) { next.servers[i].gone = true }
            } else {
                next.servers.removeAll { $0.id == s.id }
            }
        }
        next.sources.removeAll { $0.id == id }
        try commit(next)
    }

    func servers(of source: UUID) -> [Server] { library.servers.filter { $0.source == source } }
    var ownServers: [Server] { library.servers.filter { $0.source == nil } }

    // MARK: Keychain

    private func commit(_ next: Library) throws {
        try save(next)
        library = next
        loadState = .loaded
        NotificationCenter.default.post(name: Self.changed, object: nil)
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

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false,
        ]
    }

    private func read(_ account: String) throws -> Data? {
        var read = query(account)
        read[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else {
            throw LoadFailure.unavailable(L("keychain.read") + " (\(status))")
        }
        return data
    }

    private func load() throws -> (library: Library, found: Bool) {
        if let data = try read(account) {
            do { return (try JSONDecoder().decode(Library.self, from: data), true) } catch {
                throw LoadFailure.corrupted(L("keychain.read") + " (decode)")
            }
        }
        guard let data = try read(legacyAccount) else { return (Library(), false) }
        let old: [ServerProfile]
        do { old = try JSONDecoder().decode([ServerProfile].self, from: data) } catch {
            throw LoadFailure.corrupted(L("keychain.read") + " (decode)")
        }
        // Version 1: each profile carried its server. The server moves out under the profile's id.
        var lib = Library()
        for p in old {
            lib.servers.append(
                Server(
                    id: p.id, name: p.name, links: p.links, exitIPv4: p.exitIPv4, origin: p.origin,
                    management: p.management, created: p.created))
            lib.profiles.append(.init(id: p.id, name: p.name, server: p.id, storeID: p.storeID, created: p.created))
        }
        lib.profiles.append(.init(id: UUID(), name: L("profile.direct"), server: nil, created: Date()))
        do { try save(lib) } catch { throw LoadFailure.unavailable(error.localizedDescription) }
        SecItemDelete(query(legacyAccount) as CFDictionary)
        return (lib, true)
    }

    private func save(_ lib: Library) throws {
        let data = try JSONEncoder().encode(lib)
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw AppError.message(L("keychain.write") + " (\(status))") }
    }
}
