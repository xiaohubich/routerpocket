import SwiftUI

struct ConnectView: View {
    @EnvironmentObject var store: AppStore
    @State private var password = ""
    @State private var showEditor = false
    @State private var editingProfile: RouterProfile?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header

                    if store.profiles.isEmpty {
                        emptyCard
                    } else {
                        profilePicker
                        passwordField
                        if let err = store.lastError {
                            ErrorBanner(text: err)
                        }
                        AccentButton(title: store.isConnecting ? "连接中…" : "连接", busy: store.isConnecting) {
                            Task { await store.connectActive() }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.bg.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showEditor = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
            .sheet(isPresented: $showEditor) {
                ProfileEditorView(profile: nil)
            }
            .sheet(item: $editingProfile) { p in
                ProfileEditorView(profile: p)
            }
            .onAppear { loadPassword() }
            .onChange(of: store.activeProfileID) { _ in loadPassword() }
            .onChange(of: store.profiles) { _ in loadPassword() }
        }
    }

    private func loadPassword() {
        guard let p = store.activeProfile else { return }
        password = store.password(for: p)
    }

    // MARK: 子视图

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text("RouterPocket")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            Text("连接你的 OpenWrt / iStoreOS 软路由")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.top, 30)
    }

    private var emptyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("还没有路由器配置")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            Text("添加一台 OpenWrt / iStoreOS 软路由的地址与登录密码。手机通过 WireGuard、Tailscale 或家庭 Wi-Fi 连上内网后即可随时管理。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                showEditor = true
            } label: {
                Text("添加路由器")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .card()
    }

    private var profilePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("选择路由器")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            Menu {
                ForEach(store.profiles) { p in
                    Button {
                        store.activeProfileID = p.id
                        loadPassword()
                    } label: {
                        if p.id == store.activeProfileID {
                            Label(p.name, systemImage: "checkmark")
                        } else {
                            Text(p.name)
                        }
                    }
                }
                Divider()
                Button("编辑当前配置") {
                    editingProfile = store.activeProfile
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.activeProfile?.name ?? "未选择")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(store.activeProfile.map { "\($0.username)@\($0.host)" } ?? "")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(12)
                .card()
            }
            .buttonStyle(.plain)
        }
    }

    private var passwordField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("登录密码")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            SecureField("路由器 root 密码", text: $password)
                .textContentType(.password)
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.cardStroke, lineWidth: 1)
                )
            Text("凭据只保存在系统钥匙串（Keychain）中，不会离开这台手机")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
        }
    }
}
