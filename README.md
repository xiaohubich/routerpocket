# RouterPocket（路由口袋）

在 iPhone 上管理家里 OpenWrt / iStoreOS 软路由的原生 App。SwiftUI 编写，通过 SSH 隧道或 VPN 连到家里内网后，用 `rpcd` 的 `/ubus` JSON-RPC 接口读取状态、管理设备与服务。**不需要 Mac 也能出包**：代码推到 GitHub 后由 Actions 的 macOS runner 编译未签名 IPA，再用你自己的证书或 TrollStore 自签安装。

> 当前适配目标：**iStoreOS 22.03.7（x86，baytrail 平台，内核 5.10.221）**，兼容 OpenWrt 21.02+。

## 功能

| 页面 | 能力 | 依赖 |
| --- | --- | --- |
| 概览 | CPU 使用率（/proc/stat 采样）、内存使用率、三分钟负载、CPU 温度、实时上下行流量 + 迷你曲线、运行时长、固件版本 | `rpcd-mod-file`、`luci-rpc`（温度回退链） |
| 设备 | 读取 DHCP 租约 + 主机表，展示主机名 / IP / MAC / 在线状态，支持搜索 | `/tmp/dhcp.leases`、`luci-rpc getHostHints` |
| 服务 | 列出 `/etc/init.d` 服务及运行、自启状态，可启动 / 停止 / 重启 / 开关自启（带二次确认） | `rc` ubus 对象 |
| 终端 | 文件浏览器（默认 `/etc/config`），只读查看配置文件；右上角打开内嵌 LuCI 网页（尝试自动登录，可进 ttyd 终端） | `file` ubus 对象、`luci` 网页 |
| 设置 | 多路由器配置、HTTPS 与自签证书开关、面容 ID / 触控 ID 解锁、断开连接 | Keychain、LocalAuthentication |

## 安全设计

- 密码只存 iOS Keychain（`AfterFirstUnlockThisDeviceOnly`），界面只回显 `•••`。
- 所有流量只走你已有的 VPN（WireGuard / Tailscale）或局域网，App 不访问任何云端。
- 可选开启面容 ID：退到后台即锁定，回到前台需生物识别（失败不降级为密码）。
- 明文 HTTP 仅用于 VPN 内网；如通过域名暴露请改用 HTTPS，并建议为 uhttpd 配好证书。
- 重启路由、停止 / 重启服务均有二次确认，防止误触断网。

## 快速开始

### 1. 路由器侧确认（iStoreOS 默认已满足）

SSH 上路由执行：

```sh
opkg list-installed | grep -E 'uhttpd-mod-ubus|rpcd-mod-file|rpcd-mod-rpcsys|luci-rpc'
ubus call system board | head -20
```

缺包时 `opkg update && opkg install rpcd-mod-file rpcd-mod-rpcsys luci-rpc`。解决“Security”相关无权限时，确认用 `root` 登录且 `uci show rpcd` 中包含 `login` 段。

### 2. 在 Windows 上编译出 IPA

> **本次已构建完成**：产物在工作区 `dist/RouterPocket-unsigned.ipa`（v0.1.0，arm64，iOS 16.0+，无签名）。对应 GitHub Actions run 见私有仓库 `xiaohubich/routerpocket`（提交 `2765351`）。如需重新构建，按下面步骤即可。

1. 把整个仓库推到你自己的 GitHub 私有仓库（`git init && git add . && git commit -m "init" && git push`）。
2. 打开仓库的 **Actions → Build unsigned IPA → Run workflow**。
3. 等待约 3～5 分钟，在对应运行记录的 **Artifacts** 里下载 `RouterPocket-unsigned-ipa`，解压得到 `RouterPocket-unsigned.ipa`。

`.github/workflows/build-ipa.yml` 做的事情：安装 XcodeGen → 用 `RouterPocket/project.yml` 生成 `.xcodeproj` → `xcodebuild` 以 `CODE_SIGNING_ALLOWED=NO` 编出 arm64 `.app` → 打包成 `Payload/RouterPocket.app` 的 IPA。

### 3. 安装到 iPhone（三选一）

**A. TrollStore（你有持久化签名环境时最省事）**

把 `RouterPocket-unsigned.ipa` 传到手机（AirDrop / 文件 App / 局域网 HTTP 服务都可以），用 TrollStore 打开并安装即可，TrollStore 会在设备上完成签名。支持的系统版本以你机器上的实际环境为准。

**B. 已有 `.p12` 证书 + 描述文件**

- Windows 用 Sideloadly：选 IPA → Apple ID 栏留空，改用「Advanced → 导入证书 / provisioning profile」→ Start。
- macOS 用 Xcode：`xcodegen generate` 打开工程，在 Signing & Capabilities 里选你的 Team，连真机 Run，或用 `xcodebuild -exportArchive` 导出。
- 注意描述文件的 **Bundle ID 必须与 `com.routerpocket.app` 一致**，不一致时改 `RouterPocket/project.yml` 里的 `PRODUCT_BUNDLE_IDENTIFIER` 重新构建。

**C. 直接给 Sideloadly 填 Apple ID（免费账号）**

把 IPA 拖进 Sideloadly，输入 Apple ID 和密码让工具自动签名，免费账号 7 天后需要在同一台电脑上重签。

### 4. 首次配置

1. iPhone 连上家庭 Wi-Fi，或先打开 WireGuard / Tailscale 连回内网。
2. 打开「路由口袋」→ 右上角 `+`，地址填 `192.168.100.1`（iStoreOS 默认）或你改过的 LAN IP，用户名 `root`，密码为路由器登录密码。
3. 先点「测试连接」，提示 `连接成功，/ubus 登录正常` 再保存。
4. 回到首页即可看到 CPU、内存、温度、流量；「终端」页右上角地球图标可进 LuCI 网页。

## 项目结构

```
RouterPocket/
├─ project.yml                     # XcodeGen 工程描述
├─ Info.plist                      # 入口、中文名、ATS 等
└─ Sources/
   ├─ App/                         # RouterPocketApp、AppStore
   ├─ Models/Models.swift          # 路由配置、快照、设备、服务、文件
   ├─ Networking/                  # UbusClient（JSON-RPC + 自签证书）、KeychainStore
   ├─ Design/                      # 主题色、卡片 / 进度条 / 迷你曲线组件
   └─ Features/                    # Root、Connect、Dashboard、Devices、Services、Console、Web、Settings
.github/workflows/build-ipa.yml    # 免费 macOS runner 编译未签名 IPA
docs/DESIGN.md                     # 架构、接口映射、数据流、限制
preview/ui-preview.html            # 五个界面的高保真样机（浏览器打开即可看）
```

## 常见问题

| 现象 | 处理 |
| --- | --- |
| 连接超时 / 找不到主机 | VPN 没连上，或地址 / 端口不对；iStoreOS 默认 `192.168.100.1:80` |
| `HTTP 404` 或提示不是合法 JSON | `/ubus` 未启用：检查 `uhttpd-mod-ubus`、`/etc/config/rpcd` |
| `权限不足或认证失败` | 密码错误；或 root 未设密码（先在路由器上 `passwd`） |
| 服务列表为空 | 固件限制 `rc` 对象：先用终端页看 `/etc/init.d`，后续可增加 `file exec` 读取 |
| 温度显示 `—` | 该平台无 thermal_zone / hwmon，或 `file read` 权限受限 |
| 流量不动 | `/proc/net/dev` 读取失败且 `luci-rpc` 无统计字段；换用 `file exec cat /proc/net/dev` 即可扩展 |
| 网页版 LuCI 没有自动登录 | LuCI 登录 Cookie 名随版本变化，退化为在网页里手输一次 |

## 后续可加

- 修改 UCI 配置与文件写入（带 diff 与备份）
- 通过 `file exec` 的 `iwinfo` / `nft list ruleset` 展示无线客户端与防火墙
- 快捷指令 / 小组件：到家自动刷新、异常告警
- 密码管理器自动填充（`textContentType(.password)` 已预留）
- 局域网 Bonjour 发现 `_ubus._tcp`（需 `uhttpd` 广播）

## 许可

个人自用项目，无担保。修改自签安装的 Bundle ID 与证书请遵循你自己的账号授权。
