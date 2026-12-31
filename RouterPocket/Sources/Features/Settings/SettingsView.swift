import SwiftUI
import UIKit
import WidgetKit

struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @State private var editingProfile: RouterProfile?
    @State private var showNew = false
    @State private var showDisconnectConfirm = false
    @State private var showHelperSheet = false
    @State private var widgetCodeCopied = false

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

                    section("路由助手") {
                        helperCard
                    }

                    section("桌面小组件") {
                        widgetCard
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
                            Text("RouterPocket 0.7.1")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("OpenWrt / iStoreOS 局域网控制台 · iOS 17+ · 通过 /ubus 与 rpcd 通信，不依赖云端")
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
            .sheet(isPresented: $showHelperSheet) {
                HelperInstallSheet()
            }
            .confirmationDialog("断开与路由器的连接？", isPresented: $showDisconnectConfirm, titleVisibility: .visible) {
                Button("断开", role: .destructive) {
                    store.disconnect()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var helperCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: helperInstalled ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(helperInstalled ? Theme.accent : Theme.amber)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(helperTitle)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                    Text("CPU 使用率、CPU 温度、释放缓存、服务列表和文件管理都依赖它。OpenWrt 22.03 的 rpcd 默认禁止通过 ubus 读取 /proc/stat、/etc/config 或执行命令，只需在路由器上一次性安装这个小脚本（stats / read / drop_caches / services / fs_*），重启后仍然有效。文件管理、流量明细与桌面网速小组件需要新版助手（fs_* 与 traffic_detail 方法）；v0.6.0 起助手新增 traffic_detail（接口计数、conntrack 连接），建议重新复制安装命令覆盖一次。")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                miniButton("查看安装命令") { showHelperSheet = true }
                miniButton("重新检测") {
                    Task { await store.detectHelper() }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .card()
    }

    private var widgetCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: WidgetShared.isAvailable ? "checkmark.seal.fill" : "info.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(WidgetShared.isAvailable ? Theme.accent : Theme.blue)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(WidgetShared.isAvailable ? "App Group 可用" : "直连路由器模式（无需 App Group）")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                    Text(widgetInfoText)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                miniButton("复制小组件配置码") {
                    if let code = store.widgetConfigCode() {
                        UIPasteboard.general.string = code
                        widgetCodeCopied = true
                        WidgetCenter.shared.reloadAllTimelines()
                    }
                }
                Spacer(minLength: 0)
            }
            if widgetCodeCopied {
                Text("已复制「\(store.activeProfile?.name ?? "")」的配置码：长按桌面小组件 → 编辑小组件 → 粘贴到「配置码」并完成，等 2～5 秒即可刷新。若组件一直停在灰色骨架屏，请删掉旧组件后重新添加再粘贴。")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .card()
    }

    private var widgetInfoText: String {
        if WidgetShared.isAvailable {
            return "桌面「实时网速」小组件会直接读取 App 写入的实时快照：打开 App 连接路由器后，桌面与锁屏小组件会自动显示上下行速率；App 不在前台时显示最近一次快照与时间。"
        }
        return "当前安装方式（如免费 Apple ID 自签）会剥离 App Group 权限，小组件读不到 App 的数据。点下方按钮复制配置码，然后长按桌面小组件 → 编辑小组件 → 粘贴到「配置码」，小组件会自己登录路由器读取网速（配置码含路由器账号密码，只保存在小组件的本机存储里，请勿外传）。"
    }

    private var helperInstalled: Bool {
        store.helperStatus == .installed
    }

    private var helperTitle: String {
        switch store.helperStatus {
        case .installed: return "路由助手已安装"
        case .missing: return "路由助手未安装"
        case .unknown: return "路由助手状态：尚未检测"
        }
    }

    private func miniButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Theme.accent.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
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
