import Security
import SwiftUI

@MainActor
enum Vault {
    #if DEBUG && targetEnvironment(simulator)
    private static var isolated: Profiles?
    #endif
    static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.lantai.reader", kSecAttrAccount as String: "session",
        ]
    }

    static func profiles() throws -> Profiles {
        #if DEBUG && targetEnvironment(simulator)
        if AppWords.fixtureRun != nil {
            if let isolated { return isolated }
            var value = Profiles()
            if [.shelf, .offline, .denied, .invalidLogin].contains(OfflineCatalog.scenario) {
                value.save(try OfflineCatalog.ticket())
            }
            isolated = value
            return value
        }
        #endif
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound {
            return Profiles()
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw Failure.storage
        }
        return try Profiles.decode(data)
    }

    static func save(_ ticket: Ticket) throws {
        try update { $0.save(ticket) }
    }

    static func update(_ change: (inout Profiles) -> Void) throws {
        #if DEBUG && targetEnvironment(simulator)
        if AppWords.fixtureRun != nil {
            var value = try profiles()
            change(&value)
            isolated = value
            return
        }
        #endif
        var value = try profiles()
        change(&value)
        let data = try JSONEncoder().encode(value)
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attrs) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw Failure.storage
        }
    }

}

@MainActor
struct Account {
    let id = UUID()
    let session: Session
    let store: Store
    let offline: Bool
    let heartbeat: Bool
    let transfers: Transfers
    let resume: Card?
    var snapshotOnly = false
}

@MainActor @Observable
final class Login {
    var account: Account?
    var validationKey: String?
    var loginFailure: Failure?
    var message = "" {
        didSet {
            validationKey = nil
            loginFailure = nil
        }
    }
    var busy = false
    var launched = false
    var restoring = false
    private var interrupted: (scope: String, card: Card)?
    var address = ""
    var alias = ""
    var servers =
        (try? JSONDecoder().decode(
            [ServerAlias].self, from: AppWords.preferences.data(forKey: "servers") ?? Data())) ?? []
    var name = ""
    var password = ""
    var incognito = false
    private var current: Session?

    var saved: [Ticket] = []
    private var selected: String?

    func refresh() {
        do { saved = try Vault.profiles().tickets } catch { message = error.localizedDescription }
    }

    func switchProfile() {
        do {
            try Vault.update { $0.detach() }
            selected = nil
            interrupted = nil
            reset()
            address = ""
        } catch { message = error.localizedDescription }
    }

    func remove(_ ticket: Ticket) {
        do {
            try Vault.update { $0.remove(ticket.scope) }
            refresh()
        } catch { message = error.localizedDescription }
    }

    func edit(_ old: ServerAlias?, remove: Bool = false) {
        do {
            var next = servers.filter { $0.address != old?.address }
            if !remove {
                next = ServerAlias.remembering(try Session.normalized(address), name: alias, in: next)
            }
            if let old, !next.contains(where: { $0.address == old.address }) {
                try Vault.update { profiles in
                    for item in profiles.tickets where item.base.absoluteString == old.address {
                        profiles.remove(item.scope)
                    }
                }
                refresh()
            }
            AppWords.preferences.set(try JSONEncoder().encode(next), forKey: "servers")
            servers = next
            message = ""
        } catch { message = error.localizedDescription }
    }

    func reset(_ reason: String = "") {
        current?.close()
        alias = ""
        current = nil
        account = nil
        message = reason
        password = ""
        incognito = false
        name = ""
        if let selected {
            do { try Vault.update { $0.remove(selected) } } catch { message = tr("无法删除会话，请解锁设备重试") }
        }
        selected = nil
        refresh()
    }

    func logout() {
        interrupted = nil
        let saved = account?.offline == false ? current?.ticket : nil
        reset()
        if let saved {
            Task {
                do {
                    try await Session.logout(saved)
                } catch {
                    if current == nil {
                        message = tr("本机已退出，服务器注销未确认")
                    }
                }
            }
        }
    }

    func connect(restore: Bool, localOnly: Bool = false, scope: String? = nil) async {
        guard !busy else {
            return
        }
        busy = true
        restoring = restore
        message = ""
        defer {
            busy = false
            restoring = false
        }
        do {
            if !restore && address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                validationKey = "请填写服务器地址"
                return
            }
            if !restore && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                validationKey = "请填写用户名"
                return
            }
            let profiles = try Vault.profiles()
            let saved = restore ? profiles.tickets.first { $0.scope == (scope ?? profiles.active) } : nil
            selected = saved?.scope
            if restore && saved == nil {
                if localOnly { validationKey = "没有可用的本机会话，请先联网登录" }
                return
            }
            if let saved {
                if localOnly && scope == nil && !address.isEmpty
                    && (try? Session.normalized(address)) != saved.base
                {
                    throw Failure.invalid
                }
                address = saved.base.absoluteString
            }
            current?.close()
            account = nil
            let session = try Session(address: address)
            current = session
            session.onExpire = { [weak self, weak session] in
                if self?.current === session {
                    self?.reset()
                    self?.loginFailure = .expired
                }
            }
            var offline = localOnly
            if let saved {
                do { try await session.restore(saved, localOnly: localOnly) } catch Failure.offline {
                    offline = true
                }
            } else {
                try Vault.update { $0.detach() }
                let secret = password
                password = ""
                try await session.authenticate(name: name, password: secret, device: UUID().uuidString)
            }
            guard let ticket = session.ticket, current === session else {
                throw Failure.expired
            }
            selected = ticket.scope
            let root = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            #if DEBUG && targetEnvironment(simulator)
            let store = try Store(root: OfflineCatalog.root ?? root, scope: ticket.scope)
            #else
            let store = try Store(root: root, scope: ticket.scope)
            #endif
            let heartbeat = offline ? false : try await session.activate(save: Vault.save)
            try session.check()
            if offline { try Vault.save(ticket) }
            self.saved = []
            if !restore {
                servers = ServerAlias.remembering(ticket.base, name: alias, in: servers)
                AppWords.preferences.set(try JSONEncoder().encode(servers), forKey: "servers")
                alias = ""
            }
            session.onExpire = { [weak self, weak session, scope = ticket.scope] in
                guard let self, let session, self.current === session else { return }
                self.interrupted = session.readingCard.map { (scope, $0) }
                self.reset()
                self.loginFailure = .expired
            }
            let resume = interrupted?.scope == ticket.scope && !offline ? interrupted?.card : nil
            interrupted = nil
            account = Account(
                session: session, store: store, offline: offline, heartbeat: heartbeat,
                transfers: Transfers(store: store, session: session), resume: resume)
        } catch {
            current?.close()
            current = nil
            if restore, let problem = error as? Failure, problem == .denied || problem == .expired {
                reset()
            }
            message = error.localizedDescription
            loginFailure = error as? Failure
        }
    }
}

extension Color {
    static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(
            uiColor: UIColor { traits in
                let c = traits.userInterfaceStyle == .dark ? dark : light
                return UIColor(
                    red: CGFloat(c >> 16) / 255, green: CGFloat((c >> 8) & 255) / 255,
                    blue: CGFloat(c & 255) / 255, alpha: 1)
            })
    }
    static let paper = adaptive(0xf2eee3, 0x121313)
    static let panel = adaptive(0xfffdf6, 0x1b1e1e)
    static let gold = adaptive(0x8a651f, 0xc9a24b)
}

@main
struct LantaiApp: App {
    @AppStorage("language", store: AppWords.preferences) private var language = "zh-Hans"
    @AppStorage("appearance", store: AppWords.preferences) private var appearance = 0
    @State private var login = Login()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            Group {
                if let account = login.account {
                    Shelf(account: account, login: login).id(account.id)
                        .onChange(of: phase, initial: true) {
                            account.session.setForeground(phase == .active)
                            if !account.offline && phase != .inactive {
                                account.transfers.setForeground(phase == .active)
                            }
                        }
                } else if login.restoring {
                    ProgressView().controlSize(.large).frame(width: 30, height: 30)
                        .accessibilityIdentifier("login.restoring")
                } else {
                    LoginView(login: login).id(language)
                }
            }
            .defaultAppStorage(AppWords.preferences)
            .environment(\.locale, Locale(identifier: language))
            .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
            .tint(.gold)
            .task {
                if !login.launched
                    && (AppWords.fixtureRun != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil)
                {
                    login.launched = true
                    #if DEBUG && targetEnvironment(simulator)
                    let disconnected = AppWords.fixtureRun != nil && OfflineCatalog.scenario == .offline
                    await login.connect(restore: true, localOnly: disconnected)
                    #else
                    await login.connect(restore: true)
                    #endif
                }
            }
        }
    }
}

struct LoginView: View {
    @Bindable var login: Login
    @State private var manage = false
    @FocusState private var passwordFocused: Bool
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Spacer()
                    Menu {
                        AppearanceMenu()
                    } label: {
                        Label(tr("语言"), systemImage: "globe")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.gold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.panel, in: Capsule())
                            .overlay(Capsule().stroke(Color.secondary.opacity(0.24)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("login.language")
                }
                VStack(spacing: 10) {
                    Image("BrandLogo")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.gold.opacity(0.4)))
                    Text(tr("兰台阅读")).font(.system(size: 26, weight: .semibold, design: .serif))
                    Text(tr("连接你自己的兰台服务器")).font(.subheadline).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).padding(.vertical, 16)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(tr("服务器地址")).font(.caption)
                        Spacer()
                        Button(tr("账号与服务器")) { manage = true }
                            .sheet(isPresented: $manage) { ServerPanel(login: login) }
                    }
                    if !login.servers.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(login.servers) { server in
                                    let selected = server.matches(login.address)
                                    Button {
                                        login.address = server.address
                                        login.alias = ""
                                        login.password = ""
                                        login.message = ""
                                    } label: {
                                        Text(server.name).lineLimit(1).padding(.horizontal, 12).padding(
                                            .vertical, 8
                                        )
                                        .foregroundStyle(selected ? Color(uiColor: .systemBackground) : Color.secondary)
                                        .background(selected ? Color.gold : Color.panel, in: Capsule())
                                    }.accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                        }
                    }
                    Group {
                        TextField("https://example.org/lantai", text: $login.address).keyboardType(.URL)
                            .textContentType(.URL).accessibilityIdentifier("login.address")
                            .onChange(of: login.address) {
                                login.message = ""
                                login.password = ""
                                login.alias = ""
                            }
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(12).background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                        Text(tr("用户名")).font(.caption).foregroundStyle(.secondary)
                        TextField(tr("用户名"), text: $login.name).textContentType(.username)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(12).background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                        Text(tr("密码")).font(.caption).foregroundStyle(.secondary)
                        SecureField(tr("密码"), text: $login.password).textContentType(.password)
                            .focused($passwordFocused)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(12).background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                    }
                    if let key = login.validationKey {
                        Text(tr(key)).foregroundStyle(.red)
                    } else if let failure = login.loginFailure {
                        Text(failure.localizedDescription).foregroundStyle(.red)
                    } else if !login.message.isEmpty {
                        Text(login.message).foregroundStyle(.red)
                    }
                    Button {
                        Task {
                            await login.connect(restore: false)
                            if login.loginFailure == .expired {
                                passwordFocused = true
                            }
                        }
                    } label: {
                        Text(login.busy ? tr("连接中…") : tr("登录"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(Color.gold, in: RoundedRectangle(cornerRadius: 11))
                    }
                    .buttonStyle(.plain)
                    Button {
                        Task { await login.connect(restore: true, localOnly: true) }
                    } label: {
                        Text(tr("离线阅读"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 11))
                            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.secondary.opacity(0.28)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
                DeviceEntry()
                Text(tr("使用 HTTPS。连接内网时请允许局域网访问。断网重启后仅显示上次登录账号已缓存的书。")).font(.footnote).foregroundStyle(
                    .secondary)
            }.disabled(login.busy).padding(20).frame(maxWidth: 480).frame(maxWidth: .infinity)
        }.background(Color.paper)
    }
}
