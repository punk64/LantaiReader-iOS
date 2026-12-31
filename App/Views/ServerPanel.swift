import SwiftUI

@MainActor @Observable
final class LocalServices: NSObject, @preconcurrency NetServiceBrowserDelegate,
    @preconcurrency NetServiceDelegate
{
    private var browser: NetServiceBrowser?
    private(set) var endpoints: [ObjectIdentifier: String] = [:]
    private var rejected = Set<ObjectIdentifier>()
    private var timeout: Task<Void, Never>?
    var services = [NetService]()
    var message = ""
    var selected: (String) -> Void = { _ in }

    func browse() {
        stop()
        #if DEBUG && targetEnvironment(simulator)
        if AppWords.fixtureRun != nil {
            message = "未发现服务，请手填地址"
            return
        }
        #endif
        services.removeAll()
        message = "正在发现 HTTPS 服务…"
        let next = NetServiceBrowser()
        browser = next
        next.delegate = self
        next.searchForServices(ofType: "_https._tcp.", inDomain: "local.")
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.browser?.stop()
            self?.browser = nil
            self?.message = self?.endpoints.isEmpty == true ? "未发现服务，请手填地址" : ""
        }
    }

    func stop() {
        timeout?.cancel()
        browser?.stop()
        browser = nil
        for service in services {
            service.delegate = nil
            service.stop()
        }
        services.removeAll()
        endpoints.removeAll()
        rejected.removeAll()
    }

    func choose(_ service: NetService) {
        guard let endpoint = endpoints[ObjectIdentifier(service)] else { return }
        stop()
        selected(endpoint)
        message = "请核对地址并补充代理路径"
    }

    func label(_ service: NetService) -> String {
        let key = ObjectIdentifier(service)
        if let endpoint = endpoints[key] { return endpoint }
        return rejected.contains(key) ? tr("无法解析服务地址") : tr("正在加载…")
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool
    ) {
        guard self.browser === browser, services.count < 100, !services.contains(service) else {
            return
        }
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool
    ) {
        guard self.browser === browser else { return }
        for item in services where item == service {
            endpoints.removeValue(forKey: ObjectIdentifier(item))
            rejected.remove(ObjectIdentifier(item))
            item.delegate = nil
            item.stop()
        }
        services.removeAll { $0 == service }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard self.browser === browser else { return }
        stop()
        services.removeAll()
        message = "请检查局域网权限，或手填地址"
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard services.contains(where: { $0 === sender }) else { return }
        rejected.insert(ObjectIdentifier(sender))
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard services.contains(where: { $0 === sender }) else { return }
        let id = ObjectIdentifier(sender)
        do {
            endpoints[id] = try Discovery.address(host: sender.hostName, port: sender.port)
            rejected.remove(id)
            message = ""
        } catch {
            endpoints[id] = nil
            rejected.insert(id)
        }
    }
}

struct ServerPanel: View {
    @Bindable var login: Login
    @Environment(\.dismiss) private var dismiss
    @State private var editing: ServerAlias?
    @State private var removal: ServerAlias?
    @State private var forget: Ticket?
    @State private var address = ""
    @State private var alias = ""
    @State private var discovery = LocalServices()
    @State private var testing = false
    @State private var result = ""
    @State private var failure: Failure?
    @State private var probeFailed = false
    @State private var probe: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    serverSection(tr("已保存的账号")) {
                        if login.saved.isEmpty {
                            Text(tr("暂无"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(login.saved, id: \.scope) { ticket in
                                Menu {
                                    Button(tr("连接")) { connect(ticket, local: false) }
                                    Button(tr("离线阅读")) { connect(ticket, local: true) }
                                    Button(tr("解绑"), role: .destructive) { forget = ticket }
                                        .disabled(ticket.scope == login.account?.store.scope)
                                } label: {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(ticket.user.id)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(ticket.base.absoluteString)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Image(systemName: "ellipsis.circle")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                                    .contentShape(Rectangle())
                                }
                            }
                        }
                    }

                    serverSection(tr("服务器地址")) {
                        ForEach(login.servers) { server in
                            Menu {
                                Button(tr("编辑")) {
                                    editing = server
                                    address = server.address
                                    alias = server.name
                                }
                                Button(tr("删除"), role: .destructive) { removal = server }
                                    .disabled(server.address == login.account?.session.base.absoluteString)
                            } label: {
                                HStack {
                                    Text(server.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                                .contentShape(Rectangle())
                            }
                        }
                        TextField("https://example.org/lantai", text: $address)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(12)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                        TextField(tr("服务器别名（可选）"), text: $alias)
                            .padding(12)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                        Button {
                            if let editing, editing.address == login.account?.session.base.absoluteString,
                                (try? Session.normalized(address).absoluteString) != editing.address
                            {
                                login.message = tr("修改当前地址前请先退出登录。")
                                return
                            }
                            login.address = address
                            login.alias = alias
                            login.password = ""
                            login.edit(editing)
                            if login.message.isEmpty {
                                dismiss()
                            }
                        } label: {
                            Text(editing == nil ? tr("保存") : tr("保存修改并解除旧地址关联"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .background(Color.gold, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        if !login.message.isEmpty {
                            Text(login.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    serverSection(tr("局域网发现")) {
                        Text(tr("仅列出 Bonjour HTTPS 服务。请确认服务器身份后再登录。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            discovery.browse()
                        } label: {
                            Text(tr("发现服务"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.gold)
                                .frame(maxWidth: .infinity, minHeight: 38)
                                .background(Color.gold.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gold.opacity(0.4)))
                        }
                        .buttonStyle(.plain)
                        if !discovery.message.isEmpty {
                            Text(tr(discovery.message))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(discovery.services, id: \.self) { service in
                            Button {
                                discovery.choose(service)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(service.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(discovery.label(service))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(discovery.endpoints[ObjectIdentifier(service)] == nil)
                        }
                    }

                    serverSection(tr("测试连接")) {
                        TextField(tr("用户名"), text: $login.name)
                            .textInputAutocapitalization(.never)
                            .padding(12)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                        SecureField(tr("密码"), text: $login.password)
                            .padding(12)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                        Button {
                            test()
                        } label: {
                            Text(tr("测试连接"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.gold)
                                .frame(maxWidth: .infinity, minHeight: 38)
                                .background(Color.gold.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gold.opacity(0.4)))
                        }
                        .buttonStyle(.plain)
                        let status = failure?.localizedDescription ?? (probeFailed ? tr("检查失败，请重试") : result)
                        if !status.isEmpty {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(probeFailed ? .red : .secondary)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Color.paper)
            .disabled(testing)
            .navigationTitle(tr("账号与服务器"))
            .toolbar { Button(tr("关闭")) { dismiss() } }
            .onAppear {
                login.refresh()
                address = login.address
                discovery.selected = { value in
                    editing = nil
                    alias = ""
                    address = value
                }
            }
            .onChange(of: address) {
                failure = nil
                probeFailed = false
                result = ""
                login.password = ""
            }
            .onDisappear {
                discovery.stop()
                discovery.selected = { _ in }
                probe?.cancel()
                login.password = ""
            }
            .confirmationDialog(
                tr("解除本机会话并保留下载？"),
                isPresented: Binding(
                    get: { forget != nil || removal != nil },
                    set: {
                        if !$0 {
                            forget = nil
                            removal = nil
                        }
                    }
                )
            ) {
                if let forget { Button(tr("解绑"), role: .destructive) { login.remove(forget) } }
                if let removal {
                    Button(tr("删除"), role: .destructive) { login.edit(removal, remove: true) }
                }
            }
        }
    }

    private func serverSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
        }
    }

    func connect(_ ticket: Ticket, local: Bool) {
        dismiss()
        Task { await login.connect(restore: true, localOnly: local, scope: ticket.scope) }
    }

    func test() {
        failure = nil
        probeFailed = false
        result = ""
        testing = true
        discovery.stop()
        let secret = login.password
        login.password = ""
        probe = Task {
            defer { testing = false }
            do {
                let session = try Session(address: address)
                defer { session.close() }
                try await session.authenticate(
                    name: login.name, password: secret, device: UUID().uuidString)
                guard let ticket = session.ticket else { throw Failure.expired }
                result = ticket.user.id + " · " + ticket.base.absoluteString
                try? await Session.logout(ticket)
            } catch {
                guard !Task.isCancelled else { return }
                failure = error as? Failure
                probeFailed = true
            }
        }
    }
}
