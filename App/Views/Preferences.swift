import SwiftUI

struct AppearanceMenu: View {
    @AppStorage("language", store: AppWords.preferences) private var language = "zh-Hans"
    @AppStorage("appearance", store: AppWords.preferences) private var appearance = 0

    var body: some View {
        Picker(tr("语言"), selection: $language) {
            Text(verbatim: "简体中文").tag("zh-Hans")
            Text(verbatim: "English").tag("en")
            Text(verbatim: "日本語").tag("ja")
        }
        Picker(tr("主题"), selection: $appearance) {
            Text(tr("随系统")).tag(0)
            Text(tr("浅色")).tag(1)
            Text(tr("深色")).tag(2)
        }
    }
}

struct PlatformPreferences: View {
    @AppStorage("language", store: AppWords.preferences) private var language = "zh-Hans"
    @AppStorage("appearance", store: AppWords.preferences) private var appearance = 0
    @AppStorage("hand", store: AppWords.preferences) private var hand = 0
    @AppStorage("syncProgress", store: AppWords.preferences) private var sync = true
    @State private var options = ReaderOptions()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                sectionHeader(tr("外观与语言"))
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("语言")).font(.caption).foregroundStyle(.secondary)
                        HarmonyChoiceBar(
                            items: [("zh-Hans", "简体中文"), ("en", "English"), ("ja", "日本語")],
                            selection: $language
                        )
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("主题")).font(.caption).foregroundStyle(.secondary)
                        HarmonyChoiceBar(
                            items: [(0, tr("随系统")), (1, tr("浅色")), (2, tr("深色"))],
                            selection: $appearance
                        )
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("翻页习惯")).font(.caption).foregroundStyle(.secondary)
                        HarmonyChoiceBar(
                            items: [(0, tr("右手")), (1, tr("左手")), (2, tr("关闭")), (3, tr("自动"))],
                            selection: $hand
                        )
                    }
                    if hand == 3 {
                        Text(tr("此设备不支持自动握持检测，已使用右手布局。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))

                sectionHeader(tr("同步与阅读"))
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(
                            tr("同步阅读进度"),
                            isOn: Binding(get: { sync }, set: { ProgressPermission.set($0) })
                        )
                        .tint(Color.gold)
                        if !sync {
                            Text(tr("位置保存在本机。重新开启后将核对云端记录。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    Divider().opacity(0.45).padding(.leading, 14)
                    NavigationLink {
                        SettingsPanel(options: options, text: true, combined: true)
                    } label: {
                        navRow(tr("正文") + " · " + tr("漫画"))
                    }
                    .buttonStyle(.plain)
                    Divider().opacity(0.45).padding(.leading, 14)
                    NavigationLink {
                        ReleasePanel()
                    } label: {
                        navRow(tr("关于与更新"))
                    }
                    .buttonStyle(.plain)
                }
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
            }
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.paper)
        .navigationTitle(tr("阅读偏好"))
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.system(size: 17, weight: .semibold))
    }

    private func navRow(_ title: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.primary)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 46)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
    }
}

struct ReleasePanel: View {
    @AppStorage("releaseSource", store: AppWords.preferences) private var source = ""
    @State private var address = ""
    @State private var available: ReleaseInfo?
    @State private var showSource = false
    @State private var message = ""
    @State private var busy = false
    private var installed: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 0) {
                    Button {
                        showSource = true
                    } label: {
                        HStack {
                            Text("iOS · " + installed).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "info.circle").foregroundStyle(Color.gold)
                        }
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .padding(.horizontal, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .alert(tr("关于与更新"), isPresented: $showSource) {
                        Button(tr("关闭"), role: .cancel) {}
                    } message: {
                        Text("iOS · " + installed + "\n" + tr("本地开发构建。仅检查自行配置的 HTTPS 更新源。"))
                    }
                    Divider().opacity(0.45).padding(.leading, 14)
                    Link(destination: URL(string: "https://github.com/punk64/LantaiReader-iOS/releases")!) {
                        HStack {
                            Text(tr("客户端发布页")).foregroundStyle(Color.gold)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .padding(.horizontal, 14)
                        .contentShape(Rectangle())
                    }
                    Divider().opacity(0.45).padding(.leading, 14)
                    Link(destination: URL(string: "https://github.com/punk64/Lantai/releases")!) {
                        HStack {
                            Text(tr("服务端发布页")).foregroundStyle(Color.gold)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .padding(.horizontal, 14)
                        .contentShape(Rectangle())
                    }
                }
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))

                Text(tr("更新源")).font(.system(size: 17, weight: .semibold))
                VStack(alignment: .leading, spacing: 12) {
                    TextField("HTTPS JSON", text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(busy)
                        .padding(12)
                        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                        .onChange(of: address) {
                            available = nil
                            if address != source {
                                message = ""
                            }
                        }
                    HStack(spacing: 10) {
                        Button {
                            do {
                                source = try ReleaseInfo.source(address).absoluteString
                                address = source
                                message = tr("已保存")
                            } catch {
                                message = error.localizedDescription
                            }
                        } label: {
                            Text(tr("保存"))
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.28)))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        Button {
                            Task { await check() }
                        } label: {
                            Text(tr("检查更新"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(Color.gold, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy || source != address || address.isEmpty)
                    }
                    if busy {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    if !message.isEmpty {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                    if let available {
                        Link(available.version, destination: available.url)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.gold)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
            }
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.paper)
        .onAppear { address = source }
        .navigationTitle(tr("关于与更新"))
    }

    private func check() async {
        busy = true
        available = nil
        defer { busy = false }
        do {
            if let release = try await ReleaseInfo.check(source, installed: installed) {
                available = release
                message = tr("发现新版本")
            } else {
                message = tr("未发现新版本") + " · " + installed
            }
        } catch {
            message = tr("检查失败，请重试")
        }
    }
}
