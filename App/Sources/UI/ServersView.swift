import CoreImage.CIFilterBuiltins
import Crypto
import NIOSSH
import SwiftUI
import VisionKit

/// Profiles: separate browsers (website data, tabs, favourites, history, clock), each going out through one server;
/// «Напрямую» has none. Pick the active one, make a new one on any server, change a profile's server (its data
/// stays), rename, remove (with all its data).
struct ProfilesView: View {
    var onDone: (() -> Void)? = nil
    @State private var profiles = ProfileStore.shared.profiles
    @State private var activeID = ProfileStore.shared.active?.id
    @State private var error: String?
    @State private var renaming: ServerProfile?
    @State private var newName = ""
    @State private var removing: ServerProfile?
    @State private var picking: ServerPicker.Purpose?

    var body: some View {
        List {
            Section {
                ForEach(profiles) { p in
                    Button {
                        activate(p)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: p.id == activeID ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text((p.isDirect ? "" : (p.flag.map { $0 + " " } ?? "")) + p.title)
                                    .font(.body.weight(.semibold)).foregroundStyle(Color.primary)
                                Text(ProfilesView.subtitle(p)).font(.caption).foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            if p.isDirect { Image(systemName: "network").foregroundStyle(.secondary) }
                        }
                    }
                    .accessibilityIdentifier("profile-" + p.title)
                    .swipeActions {
                        if !p.isDirect { Button(L("delete"), role: .destructive) { removing = p } }
                        Button(L("profiles.rename")) {
                            newName = p.title
                            renaming = p
                        }.tint(.blue)
                    }
                    .contextMenu {
                        if !p.isDirect {
                            Button { picking = .assign(p.id) } label: {
                                Label(L("profiles.server"), systemImage: "server.rack")
                            }
                        }
                        Button {
                            newName = p.title
                            renaming = p
                        } label: {
                            Label(L("profiles.rename"), systemImage: "pencil")
                        }
                        if !p.isDirect {
                            Button(role: .destructive) { removing = p } label: { Label(L("delete"), systemImage: "trash") }
                        }
                    }
                }
            } footer: {
                Text(L("profiles.footer"))
            }
            Section {
                Button { picking = .newProfile } label: { Label(L("profiles.new"), systemImage: "plus.circle") }
                    .disabled(ProfileStore.shared.servers.isEmpty)
                NavigationLink { ServersView() } label: { Label(L("servers.catalog"), systemImage: "server.rack") }
            }
        }
        .navigationTitle(L("profiles"))
        .toolbar { if let onDone { ToolbarItem(placement: .confirmationAction) { Button(L("done"), action: onDone) } } }
        .onReceive(NotificationCenter.default.publisher(for: ProfileStore.changed)) { _ in refresh() }
        .onAppear(perform: refresh)
        .sheet(item: $picking) { purpose in
            NavigationStack { ServerPicker(purpose: purpose) { picking = nil; refresh() } }
        }
        .alert(L("action.failed"), isPresented: .constant(error != nil), actions: { Button("OK") { error = nil } },
               message: { Text(error ?? "") })
        .alert(L("profiles.rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L("profiles.rename"), text: $newName)
            Button(L("cancel"), role: .cancel) { renaming = nil }
            Button(L("done")) { rename() }
        }
        .confirmationDialog(
            removing.map { String(format: L("profiles.remove.title"), $0.title) } ?? "",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible
        ) {
            Button(L("delete"), role: .destructive) {
                if let p = removing { remove(p) }
                removing = nil
            }
        } message: {
            Text(L("profiles.remove.detail"))
        }
    }

    /// «Example · 203.0.113.87» / «Напрямую: сайты видят ваш адрес».
    static func subtitle(_ p: ServerProfile) -> String {
        if p.isDirect { return L("profile.direct.detail") }
        return [p.serverName != p.title ? p.serverName : nil, p.exitIPv4 ?? L("server.exitUnknown")]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func refresh() {
        profiles = ProfileStore.shared.profiles
        activeID = ProfileStore.shared.active?.id
    }
    /// The browser switches pages, website data and tunnel together.
    private func activate(_ p: ServerProfile) {
        activeID = p.id
        ProfileStore.requestSwitch(to: p.id)
    }
    private func remove(_ p: ServerProfile) {
        do { try ProfileStore.shared.remove(p.id) } catch { self.error = error.localizedDescription }  // the browser deletes its pages and data
        refresh()
    }
    private func rename() {
        guard var p = renaming else { return }
        let name = newName.trimmingCharacters(in: .whitespaces)
        renaming = nil
        guard !name.isEmpty else { return }
        p.name = name
        do {
            if p.isDirect { try ProfileStore.shared.renameDirect(name) } else { try ProfileStore.shared.upsert(p, updating: p.id) }
        } catch { self.error = error.localizedDescription }
        refresh()
        NotificationCenter.default.post(name: Region.changed, object: nil)  // the bar shows the new name
    }
}

/// Every server the app knows, mine and those of each subscription, to go out through: for a profile (its exit
/// address and country change, so the person is told before) or for a new profile.
struct ServerPicker: View {
    enum Purpose: Identifiable {
        case assign(UUID)
        case newProfile
        var id: String {
            switch self {
            case .assign(let p): p.uuidString
            case .newProfile: "new"
            }
        }
    }
    let purpose: Purpose
    let onDone: () -> Void
    @State private var asking: Server?
    @State private var error: String?

    /// `asking`: a server whose warning shows at once (the lab's screenshot of the warning).
    init(purpose: Purpose, asking: Server? = nil, onDone: @escaping () -> Void) {
        self.purpose = purpose
        self.onDone = onDone
        _asking = State(initialValue: asking)
    }

    private var profile: ServerProfile? {
        if case .assign(let id) = purpose { return ProfileStore.shared.profiles.first { $0.id == id } }
        return nil
    }

    var body: some View {
        let store = ProfileStore.shared
        List {
            if !store.ownServers.isEmpty {
                Section(L("servers.mine")) { ForEach(store.ownServers) { row($0) } }
            }
            ForEach(store.sources) { source in
                Section(source.name) { ForEach(store.servers(of: source.id)) { row($0) } }
            }
        }
        .navigationTitle(profile.map { String(format: L("picker.title"), $0.title) } ?? L("profiles.new"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("cancel"), action: onDone) } }
        .alert(
            asking.map { String(format: L("picker.confirm.title"), $0.name) } ?? "",
            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } })
        ) {
            Button(L("picker.confirm")) {
                if let s = asking { use(s) }
                asking = nil
            }
            Button(L("cancel"), role: .cancel) { asking = nil }
        } message: {
            Text(profile.map { String(format: L("picker.confirm.detail"), $0.title) } ?? "")
        }
        .alert(L("action.failed"), isPresented: .constant(error != nil), actions: { Button("OK") { error = nil } },
               message: { Text(error ?? "") })
    }

    private func row(_ s: Server) -> some View {
        Button {
            if case .assign = purpose {
                if s.id != profile?.serverID { asking = s }
            } else {
                use(s)
            }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text((s.flag.map { $0 + " " } ?? "") + s.name).foregroundStyle(Color.primary)
                    Text(ServersView.detail(s)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if s.id == profile?.serverID { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
            }
        }
        .accessibilityIdentifier("server-" + s.name)
    }

    private func use(_ s: Server) {
        do {
            switch purpose {
            case .assign(let id):
                try ProfileStore.shared.assign(id, server: s.id)
                ProfileStore.requestSwitch(to: id)  // a fresh core for the new server; the profile's pages stay
            case .newProfile:
                let p = try ProfileStore.shared.newProfile(named: s.name, server: s.id)
                ProfileStore.requestSwitch(to: p.id)
            }
            onDone()
        } catch { self.error = error.localizedDescription }
    }
}

/// Servers and subscriptions: the person's own servers (installed by this app or added by key: share, rename,
/// remove when no profile uses them) and subscriptions (refresh, rename, remove), plus the two ways to add.
struct ServersView: View {
    @State private var tick = 0
    @State private var sheet: Sheet?
    @State private var error: String?
    @State private var renaming: Server?
    @State private var newName = ""

    enum Sheet: Identifiable {
        case install, importKey
        case share(ServerProfile)
        var id: String {
            switch self {
            case .install: "i"
            case .importKey: "k"
            case .share(let p): p.id.uuidString
            }
        }
    }

    /// «🇫🇮 · 203.0.113.87 · HOP + XHTTP · в профилях: Работа».
    static func detail(_ s: Server) -> String {
        var parts = [s.exitIPv4 ?? L("server.exitUnknown"), s.doorNames.joined(separator: " + ")]
        let users = ProfileStore.shared.users(of: s.id).map(\.title)
        if !users.isEmpty { parts.append(String(format: L("servers.usedBy"), users.joined(separator: ", "))) }
        if s.gone == true { parts.append(L("servers.gone")) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        let _ = tick
        let store = ProfileStore.shared
        List {
            Section {
                if store.ownServers.isEmpty { Text(L("servers.empty")).foregroundStyle(.secondary) }
                ForEach(store.ownServers) { s in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text((s.flag.map { $0 + " " } ?? "") + s.name).font(.body.weight(.semibold))
                            Text(Self.detail(s)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            sheet = .share(ServerProfile.of(s))
                        } label: {
                            Image(systemName: "qrcode").foregroundStyle(Color.accentColor).frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }.buttonStyle(.borderless)
                    }
                    .swipeActions {
                        if store.users(of: s.id).isEmpty {
                            Button(L("delete"), role: .destructive) { removeServer(s) }
                        }
                        Button(L("profiles.rename")) {
                            newName = s.name
                            renaming = s
                        }.tint(.blue)
                    }
                }
            } header: {
                Text(L("servers.mine"))
            }
            Section {
                ForEach(store.sources) { source in
                    NavigationLink { SourceView(sourceID: source.id) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name)
                            Text(SourceView.summary(source)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if store.sources.isEmpty { Text(L("sub.none")).foregroundStyle(.secondary) }
            } header: {
                Text(L("sub.title"))
            }
            Section {
                Button { sheet = .install } label: { Label(L("servers.install"), systemImage: "server.rack") }
                Button { sheet = .importKey } label: { Label(L("servers.import"), systemImage: "qrcode.viewfinder") }
            } footer: {
                Text(L("servers.footer"))
            }
        }
        .navigationTitle(L("servers.catalog"))
        .onReceive(NotificationCenter.default.publisher(for: ProfileStore.changed)) { _ in tick += 1 }
        .sheet(item: $sheet) { s in
            switch s {
            case .install: InstallView { p in added(p) }
            case .importKey: ImportView { p in added(p) }
            case .share(let p): ShareView(profile: p)
            }
        }
        .alert(L("action.failed"), isPresented: .constant(error != nil), actions: { Button("OK") { error = nil } },
               message: { Text(error ?? "") })
        .alert(L("profiles.rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L("profiles.rename"), text: $newName)
            Button(L("cancel"), role: .cancel) { renaming = nil }
            Button(L("done")) {
                let name = newName.trimmingCharacters(in: .whitespaces)
                if let s = renaming, !name.isEmpty {
                    do { try ProfileStore.shared.renameServer(s.id, to: name) } catch { self.error = error.localizedDescription }
                }
                renaming = nil
                NotificationCenter.default.post(name: Region.changed, object: nil)
            }
        }
    }

    /// A new server or key: the browser asks whether a key to a known server updates it, then switches to it.
    private func added(_ p: ServerProfile) {
        sheet = nil
        BrowserController.current?.added(p)
    }
    private func removeServer(_ s: Server) {
        do { try ProfileStore.shared.removeServer(s.id) } catch { self.error = error.localizedDescription }
    }
}

/// One subscription: its servers, when it was refreshed, refresh now, rename, remove.
struct SourceView: View {
    let sourceID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var tick = 0
    @State private var working = false
    @State private var error: String?
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmRemove = false
    @State private var picked: Server?
    @State private var askDeviceWay: Source?

    static func summary(_ s: Source) -> String {
        let count = ProfileStore.shared.servers(of: s.id).count
        var parts = [String(format: L("sub.count"), count)]
        if let updated = s.updated {
            parts.append(String(format: L("sub.updated"), RelativeDateTimeFormatter().localizedString(for: updated, relativeTo: Date())))
        }
        if let e = s.error, (s.tried ?? .distantPast) > (s.updated ?? .distantPast) { parts.append(String(format: L("sub.lastError"), e)) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let _ = tick
        let store = ProfileStore.shared
        List {
            if let source = store.sources.first(where: { $0.id == sourceID }) {
                Section {
                    ForEach(store.servers(of: sourceID)) { s in
                        Button { picked = s } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text((s.flag.map { $0 + " " } ?? "") + s.name).foregroundStyle(Color.primary)
                                Text(ServersView.detail(s)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text(Self.summary(source) + "\n\n" + L("sub.footer"))
                }
                Section {
                    Button { refresh(source) } label: { Label(L("sub.refresh"), systemImage: "arrow.clockwise") }
                        .disabled(working)
                    Button {
                        newName = source.name
                        renaming = true
                    } label: { Label(L("profiles.rename"), systemImage: "pencil") }
                    Button(role: .destructive) { confirmRemove = true } label: {
                        Label(L("sub.remove"), systemImage: "trash")
                    }
                }
                if working { ProgressView() }
                if let error { Text(error).foregroundStyle(.red).font(.footnote) }
            }
        }
        .navigationTitle(store.sources.first { $0.id == sourceID }?.name ?? "")
        .onReceive(NotificationCenter.default.publisher(for: ProfileStore.changed)) { _ in tick += 1 }
        .confirmationDialog(
            picked.map { String(format: L("sub.use.title"), $0.name) } ?? "",
            isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } }), titleVisibility: .visible
        ) {
            if let s = picked, let p = ProfileStore.shared.active, !p.isDirect, p.serverID != s.id {
                Button(String(format: L("sub.use.profile"), p.title)) { use(s, in: p.id) }
            }
            if let s = picked {
                Button(L("profiles.new")) { use(s, in: nil) }
            }
        } message: {
            Text(L("picker.confirm.short"))
        }
        .alert(L("profiles.rename"), isPresented: $renaming) {
            TextField(L("profiles.rename"), text: $newName)
            Button(L("cancel"), role: .cancel) {}
            Button(L("done")) {
                let name = newName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { try? ProfileStore.shared.renameSource(sourceID, to: name) }
            }
        }
        .confirmationDialog(L("sub.remove.title"), isPresented: $confirmRemove, titleVisibility: .visible) {
            Button(L("sub.remove"), role: .destructive) {
                try? ProfileStore.shared.removeSource(sourceID)
                dismiss()
            }
        } message: {
            Text(L("sub.remove.detail"))
        }
        .confirmationDialog(L("sub.deviceWay.title"), isPresented: Binding(
            get: { askDeviceWay != nil }, set: { if !$0 { askDeviceWay = nil } }), titleVisibility: .visible
        ) {
            Button(L("sub.deviceWay")) { if let s = askDeviceWay { refresh(s, deviceWay: true) } }
        } message: {
            Text(L("sub.deviceWay.detail"))
        }
    }

    /// Through a server's proven exit; on «Напрямую» or without a server only on the person's word.
    private func refresh(_ source: Source, deviceWay: Bool = false) {
        guard let url = URL(string: source.url) else { return }
        if TunnelController.shared.serverDoor == nil, !deviceWay {
            askDeviceWay = source
            return
        }
        working = true
        error = nil
        Task { @MainActor in
            do { _ = try await Subscriptions.refresh(source.id, url: url, deviceWay: deviceWay) } catch {
                self.error = error.localizedDescription
            }
            working = false
        }
    }

    private func use(_ s: Server, in profile: UUID?) {
        do {
            if let profile {
                try ProfileStore.shared.assign(profile, server: s.id)
                ProfileStore.requestSwitch(to: profile)
            } else {
                let p = try ProfileStore.shared.newProfile(named: s.name, server: s.id)
                ProfileStore.requestSwitch(to: p.id)
            }
        } catch { self.error = error.localizedDescription }
    }
}

struct InstallView: View {
    let onInstalled: (ServerProfile) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var port = "22"
    @State private var user = ""
    @State private var password = ""
    @State private var name = ""
    @State private var login = Login.password
    @State private var keyText = ""
    @State private var keyPassphrase = ""
    @State private var importingKey = false
    @State private var deviceKeyLine: String?
    @State private var running = false
    @State private var steps: [String] = []
    @State private var fraction = 0.0
    @State private var error: String?
    @State private var networkBlocked = false
    /// The server showed another SSH key than the one this phone knows for it: that key, for this address and port.
    @State private var presentedKey: (host: String, port: Int, key: String)?

    /// How the app logs in once to install: the root password, the person's own SSH key, or this iPhone's key
    /// added at the hoster beforehand.
    enum Login: String, CaseIterable, Identifiable {
        case password, key, device
        var id: String { rawValue }
        var title: String { L("install.login." + rawValue) }
    }
    /// The person's key as read (never stored): its kind or why it cannot log in.
    private var readKey: Result<Kit.SSHKey, Error>? {
        let t = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : Result { try Kit.sshKey(t, passphrase: keyPassphrase) }
    }
    private var canStart: Bool {
        guard !running, !host.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch login {
        case .password: return !password.isEmpty
        case .key: return (try? readKey?.get()) != nil
        case .device: return true
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroller in
                Form {
                    Section {
                        LabeledContent(L("install.host.label")) {
                            TextField("203.0.113.10", text: $host).textInputAutocapitalization(.never)
                                .autocorrectionDisabled().keyboardType(.URL).multilineTextAlignment(.trailing)
                        }
                        LabeledContent(L("install.user")) {
                            // Empty means root: a prefilled «root» made people type «rootroot».
                            TextField("root", text: $user).textInputAutocapitalization(.never).autocorrectionDisabled()
                                .multilineTextAlignment(.trailing)
                        }
                        Picker(L("install.login"), selection: $login) {
                            ForEach(Login.allCases) { Text($0.title).tag($0) }
                        }
                        if login == .password {
                            LabeledContent(L("install.password")) {
                                SecureField(L("install.password.hint"), text: $password).multilineTextAlignment(.trailing)
                            }
                        }
                        LabeledContent(L("install.port")) {
                            TextField("22", text: $port).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                        }
                        LabeledContent(L("install.name.label")) {
                            TextField(L("install.name.hint"), text: $name).multilineTextAlignment(.trailing)
                        }
                    } header: {
                        Text(L("install.header"))
                    } footer: {
                        Text(L("install.footer"))
                    }
                    if login == .key {
                        Section {
                            TextEditor(text: $keyText).frame(minHeight: 90).font(.footnote.monospaced())
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .accessibilityIdentifier("sshKeyText")
                            Button { importingKey = true } label: { Label(L("install.key.file"), systemImage: "doc") }
                            LabeledContent(L("install.key.passphrase")) {
                                SecureField(L("install.key.passphrase.hint"), text: $keyPassphrase)
                                    .multilineTextAlignment(.trailing)
                            }
                            switch readKey {
                            case .success(let k):
                                Label(k.kind + " · " + k.fingerprint, systemImage: "checkmark.seal").font(.footnote)
                                    .foregroundStyle(.green)
                            case .failure(let e):
                                Text(e.localizedDescription).font(.footnote).foregroundStyle(.orange)
                            case nil:
                                EmptyView()
                            }
                        } header: {
                            Text(L("install.key"))
                        } footer: {
                            Text(L("install.key.footer"))
                        }
                    }
                    if login == .device {
                        Section {
                            if let line = deviceKeyLine {
                                Text(line).font(.footnote.monospaced()).textSelection(.enabled)
                                ShareLink(item: line) { Label(L("install.device.share"), systemImage: "square.and.arrow.up") }
                                Button {
                                    UIPasteboard.general.string = line
                                } label: {
                                    Label(L("install.device.copy"), systemImage: "doc.on.doc")
                                }
                            }
                        } header: {
                            Text(L("install.device"))
                        } footer: {
                            Text(L("install.device.footer"))
                        }
                        .task { deviceKeyLine = try? DeviceKey.publicLine() }
                    }
                    if !running && steps.isEmpty && error == nil {
                        Section {
                            DisclosureGroup(L("install.where")) {
                                Text(L("install.where.text")).font(.footnote).foregroundStyle(.secondary)
                            }
                            DisclosureGroup(L("install.what")) {
                                Text(L("install.what.text")).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if running || !steps.isEmpty {
                        Section(L("install.progress")) {
                            ProgressView(value: fraction)
                            ForEach(Array(steps.enumerated()), id: \.offset) { _, s in Text(s).font(.footnote) }
                            if running {
                                HStack {
                                    ProgressView()
                                    Text(L("install.wait")).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let error {
                        Section { Text(error).foregroundStyle(.red).font(.footnote).textSelection(.enabled) }.id(
                            "result")
                    }
                    if let presentedKey {
                        Section {
                            Button(role: .destructive) {
                                start(trusting: presentedKey)
                            } label: {
                                Label(L("install.trustNewKey"), systemImage: "key.horizontal")
                            }
                        } footer: {
                            Text(L("install.trustNewKey.footer"))
                        }
                    }
                    if networkBlocked {
                        Section {
                            Text(Settings.consoleCommand).font(.footnote.monospaced()).textSelection(.enabled)
                            Button {
                                UIPasteboard.general.string = Settings.consoleCommand
                            } label: {
                                Label(L("install.console.copy"), systemImage: "doc.on.doc")
                            }
                        } header: {
                            Text(L("install.console"))
                        } footer: {
                            Text(L("install.console.footer"))
                        }
                    }
                    Color.clear.frame(height: 1).listRowBackground(Color.clear).listRowInsets(EdgeInsets()).id("bottom")
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: steps.count) { withAnimation { scroller.scrollTo("bottom") } }
                .onChange(of: error) { withAnimation { scroller.scrollTo("result", anchor: .top) } }
            }
            .navigationTitle(L("install.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("cancel")) { dismiss() }.disabled(running) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("install.go")) { start() }.disabled(!canStart)
                }
            }
            .fileImporter(isPresented: $importingKey, allowedContentTypes: [.data, .text, .item]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), data.count < 64 << 10 {
                    keyText = String(decoding: data, as: UTF8.self)
                } else {
                    error = L("install.key.unreadable")
                }
            }
        }
        .interactiveDismissDisabled(running)
    }

    /// `trusting`: the key the person confirmed by its fingerprint. The retry accepts only that key - another one stops
    /// it before the password is sent - and only for the address and port it was shown for.
    private func start(trusting confirmed: (host: String, port: Int, key: String)? = nil) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        running = true
        error = nil
        steps = []
        fraction = 0
        networkBlocked = false
        presentedKey = nil
        let host = self.host.trimmingCharacters(in: .whitespaces)
        let typed = self.user.trimmingCharacters(in: .whitespaces)
        let user = typed.isEmpty ? "root" : typed
        let name = self.name.isEmpty ? host : self.name
        Task {
            do {
                let port = Int(self.port) ?? 22
                // The SSH key is checked before the password goes out: the one this phone knows for the server, or the
                // new one the person confirmed for exactly this address. A first contact remembers the key it meets.
                let pinned =
                    confirmed.flatMap { $0.host == host && $0.port == port ? $0.key : nil }
                    ?? ServerInstaller.knownHostKey(host: host, port: port)
                let auth: SSHExec.Auth? =
                    switch login {
                    case .password: nil
                    case .key: .key(try Kit.sshKey(keyText, passphrase: keyPassphrase).key)
                    case .device: .key(NIOSSHPrivateKey(ed25519Key: try DeviceKey.key()))
                    }
                let p = try await ServerInstaller.install(
                    host: host, port: port, user: user, password: login == .password ? password : "", login: auth,
                    name: name, pinnedHostKey: pinned
                ) { pr in
                    steps.append(pr.text)
                    if pr.step >= 0 { fraction = Double(pr.step) / Double(max(pr.total, 1)) }
                }
                await MainActor.run {
                    running = false
                    password = ""
                    keyText = ""
                    keyPassphrase = ""
                    onInstalled(p)
                }
            } catch {
                await MainActor.run {
                    running = false
                    self.error = error.localizedDescription
                    networkBlocked = ["timeout", "unreachable", "reset"].contains(
                        (error as? InstallProblem)?.code ?? "")
                    if let problem = error as? InstallProblem, problem.code == "host_key",
                        let key = problem.presentedHostKey
                    {
                        presentedKey = (host, Int(self.port) ?? 22, key)
                    }
                }
            }
        }
    }
}

/// «Добавить ключ или подписку»: a key from a server's owner (ipbrowser://, share links, pasted or scanned), a list
/// of servers as text (mihomo/Clash, Stash, Xray, Base64), or a subscription link (https://…) whose servers any
/// profile can then choose.
struct ImportView: View {
    let onImported: (ServerProfile) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var scanning = false
    @State private var editing = false
    @State private var error: String?
    @State private var working = false
    @State private var askDeviceWay = false
    @State private var added: Source?
    @State private var picked: Server?

    /// What the text is.
    private enum Read {
        case key(ServerProfile)
        case list([ProfileStore.Choice])
        case subscription(URL)
    }
    private var read: Result<Read, Error>? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let url = Subscriptions.link(t) { return .success(.subscription(url)) }
        if let key = try? AccessKey.decode(t) { return .success(.key(key)) }
        return Result {
            let found = try Kit.servers(t).servers
            if found.count == 1 {
                return .key(ServerProfile(name: found[0].name, links: found[0].links, exitIPv4: nil, origin: .imported))
            }
            return .list(found)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let source = added {
                    Section {
                        ForEach(ProfileStore.shared.servers(of: source.id)) { s in
                            Button { picked = s } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.name).foregroundStyle(Color.primary)
                                    Text(ServersView.detail(s)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: {
                        Text(source.name)
                    } footer: {
                        Text(String(format: L("sub.added"), ProfileStore.shared.servers(of: source.id).count))
                    }
                } else if case .success(let r) = read, !editing {
                    switch r {
                    case .key(let p):
                        Section(L("import.found")) {
                            LabeledContent(L("import.server"), value: p.name)
                            LabeledContent(L("import.exit"), value: p.exitIPv4 ?? L("server.exitUnknown"))
                            LabeledContent(L("import.ways"), value: ServerProfile.doorNames(p.links).joined(separator: ", "))
                        }
                    case .list(let list):
                        Section {
                            ForEach(list, id: \.host) { c in
                                Button {
                                    onImported(ServerProfile(name: c.name, links: c.links, exitIPv4: nil, origin: .imported))
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(c.name).foregroundStyle(Color.primary)
                                        Text(c.doors.joined(separator: " + ")).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        } header: {
                            Text(L("import.list"))
                        }
                    case .subscription(let url):
                        Section {
                            LabeledContent(L("sub.address"), value: url.host ?? "")
                        } header: {
                            Text(L("sub.one"))
                        } footer: {
                            Text(L("sub.how"))
                        }
                    }
                    Section { Button(L("import.other")) { text = ""; error = nil } }
                } else {
                    Section {
                        PasteButton(payloadType: String.self) { values in
                            Task { @MainActor in
                                text = values.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                editing = false
                                check()
                            }
                        }
                        if DataScannerViewController.isSupported {
                            Button { scanning = true } label: { Label(L("import.scan"), systemImage: "qrcode.viewfinder") }
                        }
                        DisclosureGroup(L("import.manual"), isExpanded: $editing) {
                            TextEditor(text: $text).frame(minHeight: 100).font(.footnote.monospaced())
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                    } footer: {
                        Text(L("import.footer"))
                    }
                }
                if working { ProgressView() }
                if let error { Section { Text(error).foregroundStyle(.red).font(.footnote) } }
            }
            .navigationTitle(L("import.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(added == nil ? L("cancel") : L("done")) { dismiss() } }
                if added == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L("import.add")) { add() }.disabled(working || !canAdd)
                    }
                }
            }
            .sheet(isPresented: $scanning) {
                QRScanner { code in
                    scanning = false
                    text = code
                    editing = false
                    check()
                }.ignoresSafeArea()
            }
            .confirmationDialog(L("sub.deviceWay.title"), isPresented: $askDeviceWay, titleVisibility: .visible) {
                Button(L("sub.deviceWay")) { fetch(deviceWay: true) }
            } message: {
                Text(L("sub.deviceWay.detail"))
            }
            .confirmationDialog(
                picked.map { String(format: L("sub.use.title"), $0.name) } ?? "",
                isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } }), titleVisibility: .visible
            ) {
                if let s = picked, let p = ProfileStore.shared.active, !p.isDirect {
                    Button(String(format: L("sub.use.profile"), p.title)) { use(s, in: p.id) }
                }
                if let s = picked { Button(L("profiles.new")) { use(s, in: nil) } }
            } message: {
                Text(L("picker.confirm.short"))
            }
        }
    }

    private var canAdd: Bool {
        if case .success(let r) = read, case .list = r { return false }
        return (try? read?.get()) != nil
    }
    /// Why a text is refused, in its own words (not a key at all, a key without masking, no usable server).
    private func check() {
        if case .failure(let problem) = read { error = problem.localizedDescription } else { error = nil }
    }
    private func add() {
        guard let r = try? read?.get() else { return check() }
        switch r {
        case .key(let p): onImported(p)
        case .list: break
        case .subscription: fetch(deviceWay: false)
        }
    }
    /// Through the active profile's proven exit; without one only on the person's word.
    private func fetch(deviceWay: Bool) {
        guard case .success(.subscription(let url)) = read else { return }
        if TunnelController.shared.serverDoor == nil, !deviceWay {
            askDeviceWay = true
            return
        }
        working = true
        error = nil
        Task { @MainActor in
            do { added = try await Subscriptions.refresh(nil, url: url, deviceWay: deviceWay) } catch {
                self.error = String(format: L("sub.failed.detail"), error.localizedDescription)
            }
            working = false
        }
    }
    private func use(_ s: Server, in profile: UUID?) {
        do {
            if let profile {
                try ProfileStore.shared.assign(profile, server: s.id)
                ProfileStore.requestSwitch(to: profile)
            } else {
                let p = try ProfileStore.shared.newProfile(named: s.name, server: s.id)
                ProfileStore.requestSwitch(to: p.id)
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct ShareView: View {
    let profile: ServerProfile
    @Environment(\.dismiss) private var dismiss
    @State private var key: String?
    @State private var working = false
    @State private var error: String?
    @State private var devices: [String] = []
    @State private var confirmRevokeSelf = false
    /// This phone's own name on the server.
    private var ownDevice: String? { profile.management?.device }

    var body: some View {
        NavigationStack {
            List {
                if let key {
                    Section {
                        if let image = QR.image(key) {
                            Image(uiImage: image).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 260)
                                .frame(maxWidth: .infinity)
                        }
                        ShareLink(item: key) { Label(L("share.send"), systemImage: "square.and.arrow.up") }
                        Button {
                            UIPasteboard.general.string = key
                        } label: {
                            Label(L("share.copy"), systemImage: "doc.on.doc")
                        }
                    } footer: {
                        Text(L("share.footer"))
                    }
                }
                if profile.management != nil {
                    Section {
                        Button {
                            newDevice()
                        } label: {
                            Label(L("share.newDevice"), systemImage: "plus.circle")
                        }.disabled(working)
                        ForEach(devices, id: \.self) { d in
                            HStack {
                                Text(d)
                                if d == ownDevice {
                                    Spacer()
                                    Text(L("share.thisPhone")).foregroundStyle(.secondary)
                                }
                            }
                            .swipeActions {
                                // The only device cannot go: without it the tunnel has no user (uninstall instead).
                                if devices.count > 1 {
                                    Button(L("share.revoke"), role: .destructive) {
                                        if d == ownDevice { confirmRevokeSelf = true } else { revoke(d) }
                                    }
                                }
                            }
                        }
                    } header: {
                        Text(L("share.devices"))
                    } footer: {
                        if devices.count == 1 { Text(L("share.lastDevice")) }
                    }
                } else if key == nil {
                    Section {
                        Button(L("share.thisKey")) {
                            key = AccessKey.encode(name: profile.name, exit: profile.exitIPv4, links: profile.links)
                        }
                    }
                }
                if working { ProgressView() }
                if let error { Text(error).foregroundStyle(.red).font(.footnote) }
            }
            .navigationTitle(profile.title)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("done")) { dismiss() } } }
            .task { if profile.management != nil { await loadDevices() } }
            .confirmationDialog(L("share.revokeSelf.title"), isPresented: $confirmRevokeSelf, titleVisibility: .visible)
            {
                Button(L("share.revokeSelf.confirm"), role: .destructive) { if let ownDevice { revoke(ownDevice) } }
            } message: {
                Text(L("share.revokeSelf.message"))
            }
        }
    }
    private func loadDevices() async {
        do { devices = try await ServerInstaller.devices(profile) } catch { self.error = error.localizedDescription }
    }
    private func newDevice() {
        working = true
        error = nil
        Task {
            do {
                let links = try await ServerInstaller.addDevice(
                    profile, name: "device-" + String(UUID().uuidString.prefix(4)).lowercased())
                key = AccessKey.encode(name: profile.name, exit: profile.exitIPv4, links: links)
                await loadDevices()
            } catch { self.error = error.localizedDescription }
            working = false
        }
    }
    /// Revoking a device removes its tunnel access and, on the server, its management key. This
    /// phone revoking itself has nothing left on that server: its profile goes from this phone too.
    private func revoke(_ d: String) {
        working = true
        error = nil
        Task {
            do {
                try await ServerInstaller.revoke(profile, device: d)
                if d == ownDevice {
                    if let sid = profile.serverID {
                        for p in ProfileStore.shared.users(of: sid) { try? ProfileStore.shared.remove(p.id) }
                        try? ProfileStore.shared.removeServer(sid)
                    }
                    dismiss()
                } else {
                    await loadDevices()
                }
            } catch {
                self.error = error.localizedDescription
            }
            working = false
        }
    }
}

enum QR {
    static func image(_ text: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
            let cg = CIContext().createCGImage(out, from: out.extent)
        else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct QRScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let c = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
            isHighlightingEnabled: true)
        c.delegate = context.coordinator
        try? c.startScanning()
        return c
    }
    func updateUIViewController(_ c: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(found: found) }
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found }
        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let b) in items {
                if let v = b.payloadStringValue, !done {
                    done = true
                    s.stopScanning()
                    found(v)
                }
            }
        }
    }
}

enum Settings {
    struct Engine {
        let id: String
        let name: String
        let url: String
    }
    static let engines = [
        Engine(id: "duckduckgo", name: "DuckDuckGo", url: "https://duckduckgo.com/"),
        Engine(id: "google", name: "Google", url: "https://www.google.com/search"),
        Engine(id: "bing", name: "Bing", url: "https://www.bing.com/search"),
        Engine(id: "yandex", name: "Яндекс", url: "https://yandex.ru/search/"),
    ]
    static func search(_ query: String) -> URL? {
        let id = UserDefaults.standard.string(forKey: "searchEngine") ?? "duckduckgo"
        let e = engines.first { $0.id == id } ?? engines[0]
        var c = URLComponents(string: e.url)
        c?.queryItems = [URLQueryItem(name: e.id == "yandex" ? "text" : "q", value: query)]
        return c?.url
    }
    static var privacyText: String { text(L("privacy.file")) }
    /// The public home of the project; the console command installs from it, never from us.
    static let repository = "https://github.com/viktorvich/ip-browser"
    /// The console uses exactly the installer in this build. A missing publication stops the command.
    static var consoleCommand: String { consoleCommand(for: ServerInstaller.script) }
    static func consoleCommand(for script: Data) -> String {
        let digest = SHA256.hash(data: script).map { String(format: "%02x", $0) }.joined()
        let root = "https://raw.githubusercontent.com/viktorvich/ip-browser"
        let url = "\(root)/installer-\(digest.prefix(12))/Server/install.sh"
        return "curl --proto '=https' -fsSLo ipb.sh \(url) && "
            + "echo \"\(digest)  ipb.sh\" | sha256sum -c - && $(command -v sudo) bash ipb.sh install"
    }
    static func text(_ name: String) -> String {
        Bundle.main.url(forResource: name, withExtension: "txt").flatMap {
            try? String(contentsOf: $0, encoding: .utf8)
        } ?? ""
    }
    static var versionLine: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b)) · Xray \(XrayEngine.version)"
    }
}
