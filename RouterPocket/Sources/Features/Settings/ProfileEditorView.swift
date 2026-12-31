import SwiftUI

struct ProfileEditorView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var profile: RouterProfile
    @State private var password: String
    @State private var portText: String
    @State private var isNew: Bool
    @State private var isTesting = false
    @State private var testResult: String?
    @State private var testOK = false

    init(profile: RouterProfile?) {
        if let profile {
            _profile = State(initialValue: profile)
            _isNew = State(initialValue: false)
            _portText = State(initialValue: profile.port.map(String.init) ?? "")
        } else {
            let fresh = RouterProfile(name: "家里软路由", host: "192.168.100.1", username: "root")
            _profile = State(initialValue: fresh)
            _isNew = State(initialValue: true)
            _portText = State(initialValue: "")
        }
        _password = State(initialValue: "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    DarkField(title: "名称") {
                        TextField("例如：家里软路由", text: $profile.name)
                    }
                    DarkField(title: "地址") {
                        TextField("192.168.100.1 或 router.lan", text: $profile.host)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    DarkField(title: "端口（可选）") {
                        TextField("默认 80 / 443", text: $portText)
                            .keyboardType(.numberPad)
                    }
                    DarkField(title: "用户名") {
                        TextField("root", text: $profile.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    DarkField(title: "密码") {
                        SecureField("路由器登录密码", text: $password)
                    }

                    VStack(spacing: 0) {
                        Toggle(isOn: $profile.useTLS) {
                            Text("使用 HTTPS")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white)
                        }
                        .tint(Theme.accent)
                        .padding(.vertical, 10)
                        if profile.useTLS {
                            Divider().overlay(Color.white.opacity(0.08))
                            Toggle(isOn: $profile.allowSelfSigned) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("允许自签名证书")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.white)
                                    Text("仅建议在 VPN / 可信局域网内开启")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                            }
                            .tint(Theme.accent)
                            .padding(.vertical, 10)
                        }
                    }
                    .padding(.horizontal, 14)
                    .card()

                    if let testResult {
                        HStack(spacing: 6) {
                            Image(systemName: testOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            Text(testResult)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(testOK ? Theme.accent : Theme.amber)
                        .padding(.horizontal, 4)
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { await testConnection() }
                        } label: {
                            HStack(spacing: 6) {
                                if isTesting {
                                    ProgressView().tint(Theme.accent)
                                }
                                Text(isTesting ? "测试中…" : "测试连接")
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(isTesting || password.isEmpty || profile.host.isEmpty)

                        Button {
                            save()
                        } label: {
                            Text("保存")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.black)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Theme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(profile.host.trimmingCharacters(in: .whitespaces).isEmpty
                                  || profile.name.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(.top, 2)

                    if !isNew {
                        Button {
                            store.deleteProfile(profile)
                            dismiss()
                        } label: {
                            HStack {
                                Image(systemName: "trash")
                                Text("删除此配置")
                            }
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Theme.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(isNew ? "添加路由器" : "编辑路由器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .task {
                if !isNew { password = store.password(for: profile) }
            }
        }
    }

    private func save() {
        var p = profile
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        p.host = p.host.trimmingCharacters(in: .whitespacesAndNewlines)
        p.username = p.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.username.isEmpty { p.username = "root" }
        p.port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines))
        store.upsert(p, password: password)
        dismiss()
    }

    private func testConnection() async {
        guard let base = profile.baseURL else {
            testResult = "地址格式不正确"
            testOK = false
            return
        }
        isTesting = true
        defer { isTesting = false }
        do {
            let client = UbusClient(baseURL: base, allowSelfSigned: profile.allowSelfSigned)
            try await client.login(username: profile.username.isEmpty ? "root" : profile.username,
                                   password: password)
            testResult = "连接成功，/ubus 登录正常"
            testOK = true
        } catch {
            testResult = store.friendly(error)
            testOK = false
        }
    }
}

struct DarkField<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            content()
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.cardStroke, lineWidth: 1)
                )
        }
    }
}
