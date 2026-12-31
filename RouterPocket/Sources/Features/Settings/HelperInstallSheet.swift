import SwiftUI
import UIKit

/// 路由助手安装指引：复制命令 → 路由器终端里执行 → 重新检测。
struct HelperInstallSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var checking = false
    @State private var checkMessage: String?
    @State private var checkOK = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    introCard
                    stepsCard
                    commandCard
                    statusCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("路由助手")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(Theme.accent)
                }
            }
        }
    }

    // MARK: 说明

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("为什么需要路由助手")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            Text("OpenWrt 22.03 的 rpcd 对 file.exec / file.read 采用命令与路径白名单：任意命令（包括释放缓存）会被拒绝（错误 6），/proc/stat、/sys/class/thermal、/etc/config 也不允许读取。\n在路由器上安装一个 rpcd 小脚本后，CPU 使用率、温度、释放缓存、服务列表、文件浏览 / 上传 / 下载 / 编辑即可正常工作；脚本只做这些事：读统计信息、读文本、释放页缓存、汇总服务列表、列出与读写文件。")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }

    // MARK: 步骤

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("安装步骤（只需一次）")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            stepRow(1, "用 SSH 登录路由器，或打开 LuCI 的「系统 → 终端」（本 App 终端页右上角地球图标可进 LuCI）。")
            stepRow(2, "复制下面的命令，完整粘贴并回车执行，看到 RouterPocket helper installed 即成功。")
            stepRow(3, "回到这里点「重新检测」，CPU 使用率、温度、服务列表与文件管理会在几秒内出现。")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }

    private func stepRow(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.black)
                .frame(width: 18, height: 18)
                .background(Theme.accent, in: Circle())
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: 命令

    private var commandCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("安装命令")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    UIPasteboard.general.string = RouterHelper.installCommand
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制命令",
                          systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
            ScrollView(.horizontal, showsIndicators: true) {
                Text(RouterHelper.installCommand)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color(hex: 0xD6E2F0))
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text("命令会在 /usr/libexec/rpcd/ 写入 routerpocket 脚本与 ACL，然后重启 rpcd。卸载方法：删除这两个文件后执行 /etc/init.d/rpcd restart。")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }

    // MARK: 状态与检测

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: store.helperStatus == .installed ? "checkmark.seal.fill" : "xmark.seal")
                    .font(.system(size: 14))
                    .foregroundStyle(store.helperStatus == .installed ? Theme.accent : Theme.amber)
                Text(store.helperStatus == .installed ? "助手已就绪" : "尚未检测到助手")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            AccentButton(title: checking ? "正在检测…" : "已执行命令，重新检测", busy: checking) {
                Task {
                    checking = true
                    let ok = await store.detectHelper()
                    checking = false
                    checkOK = ok
                    if ok {
                        checkMessage = store.fileHelperReady
                            ? "检测成功：CPU、温度、释放缓存、服务列表、文件管理与流量明细已启用"
                            : "检测到旧版助手（CPU / 服务可用），文件管理需要新版：请重新复制上面的命令执行一次"
                    } else {
                        checkMessage = "还没检测到助手。确认命令完整执行、看到 installed 输出后再试"
                    }
                }
            }
            if let checkMessage {
                Text(checkMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(checkOK ? Theme.accent : Theme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }
}
