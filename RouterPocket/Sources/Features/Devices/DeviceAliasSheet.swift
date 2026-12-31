import SwiftUI

/// 设备备注名编辑弹层：按 MAC 记录自定义名称，保存后所有页面显示该名称。
struct DeviceAliasSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let device: ClientDevice
    @State private var alias: String = ""
    @FocusState private var focused: Bool

    private let suggestions = ["我的手机", "电脑", "客厅电视", "平板", "打印机", "摄像头", "智能音箱", "NAS", "访客设备"]

    init(device: ClientDevice) {
        self.device = device
    }

    private var currentAlias: String? {
        store.alias(for: device)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    deviceCard

                    DarkField(title: "备注名称") {
                        TextField(placeholder, text: $alias)
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit { save() }
                    }

                    suggestionsCard

                    AccentButton(title: "保存备注") {
                        save()
                    }

                    if currentAlias != nil {
                        Button {
                            store.setAlias("", for: device)
                            dismiss()
                        } label: {
                            Text("清除备注")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.red)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Theme.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    Text("备注只保存在这台 iPhone 上（按 MAC 地址匹配），不会改动路由器配置；设备换了网卡或 MAC 变化后需要重新备注。")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(currentAlias == nil ? "设置备注名" : "修改备注名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .onAppear {
                alias = currentAlias ?? ""
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var placeholder: String {
        if device.hostname.isEmpty { return "例如：客厅电视 / 我的手机" }
        return device.hostname
    }

    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("设备信息")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
            infoLine("主机名", device.hostname.isEmpty ? "未知设备" : device.hostname)
            infoLine("IP 地址", device.ip)
            infoLine("MAC", device.mac)
            if let currentAlias {
                infoLine("当前备注", currentAlias)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }

    private func infoLine(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 10)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var suggestionsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("常用名称（点一下填入）")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(suggestions, id: \.self) { name in
                    Button {
                        alias = name
                    } label: {
                        Text(name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(alias == name ? Theme.accent : Theme.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity)
                            .background(
                                (alias == name ? Theme.accent.opacity(0.14) : Color.white.opacity(0.05)),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }

    private func save() {
        store.setAlias(alias, for: device)
        dismiss()
    }
}
