import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @State private var editingProfile: RouterProfile?
    @State private var showNew = false
    @State private var showDisconnectConfirm = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section("路由器") {
                        VStack(spacing: 0) {
                            ForEach(store.profiles) { p in
                                profileRow(p)
                                if p.id != store.profiles.last?.id {
                                    Divider().overlay(Color.white.opacity(0.08))
                                }
                            }
                            if !store.profiles.isEmpty {
                                Divider().overlay(Color.white.opacity(0.08))
                            }
                            Button {
                                showNew = true
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundStyle(Theme.accent)
                                    Text("添加路由器")
                                        .foregroundStyle(Theme.accent)
                                    Spacer()
                                }
                                .font(.system(size: 14, weight: .medium))
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)
                        .card()
                    }

                    section("安全") {
                        VStack(spacing: 12) {
                            Toggle(isOn: $store.useBiometricLock) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("面容 ID / 触控 ID 解锁")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.white)
                                    Text("从后台返回时需要解锁，密码保存在系统钥匙串")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                            }
                            .tint(Theme.accent)
                        }
                        .padding(14)
                        .card()
                    }

                    section("连接") {
                        VStack(spacing: 12) {
                            Button {
                                showDisconnectConfirm = true
                            } label: {
                                HStack {
                                    Image(systemName: "wifi.slash")
                                    Text("断开当前连接")
                                    Spacer()
                                }
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Theme.red)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(14)
                        .card()
                    }

                    section("关于") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("RouterPocket 0.1.0")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("OpenWrt / iStoreOS 局域网控制台 · iOS 16+ · 通过 /ubus 与 rpcd 通信，不依赖云端")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .card()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $editingProfile) { p in
                ProfileEditorView(profile: p)
            }
            .sheet(isPresented: $showNew) {
                ProfileEditorView(profile: nil)
            }
            .confirmationDialog("断开与路由器的连接？", isPresented: $showDisconnectConfirm, titleVisibility: .visible) {
                Button("断开", role: .destructive) {
                    store.disconnect()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private func profileRow(_ p: RouterProfile) -> some View {
        HStack(spacing: 10) {
            Button {
                store.switchProfile(p)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: p.id == store.activeProfileID ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(p.id == store.activeProfileID ? Theme.accent : Theme.textTertiary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white)
                        Text("\(p.username)@\(p.host)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                editingProfile = p
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 12)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
                .padding(.leading, 4)
            content()
        }
    }
}
