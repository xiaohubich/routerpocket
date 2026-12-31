# RouterPocket 设计文档

## 1. 背景与目标

- **目标设备**：iPhone（iOS 16+），通过自签或 TrollStore 安装。
- **被管设备**：iStoreOS 22.03.7（x86 / baytrail，内核 5.10.221），另兼容 OpenWrt 21.02+。
- **访问路径**：手机已连 WireGuard / Tailscale / 家庭 Wi-Fi，App 直接访问内网 IP，不做公网穿透、不经过任何云。
- **不做什么**：不做远程穿透服务、不做公开分享、不在手机上保存明文密码。

## 2. 架构

```mermaid
flowchart LR
    subgraph iPhone["iPhone · RouterPocket（SwiftUI）"]
        V[Views\n概览 / 设备 / 服务 / 终端 / 设置] --> S[AppStore @MainActor]
        S --> C[UbusClient actor\nJSON-RPC over /ubus]
        S --> K[KeychainStore]
        S --> L[LocalAuthentication]
        S --> W[WKWebView\nLuCI 网页]
    end
    subgraph Router["iStoreOS 22.03.7"]
        U[uhttpd + mod-ubus\n/ubus] --> R[rpcd\nsession / system / rc\nfile / luci-rpc]
        R --> H[路由助手\n/usr/libexec/rpcd/routerpocket\nstats / drop_caches / read / services]
        W --> C2[LuCI / ttyd]
    end
    C -->|"POST /ubus (HTTP/HTTPS)"| U
    C2 -->|"HTTP"| Router
```

- 单进程、无第三方依赖，只依赖系统框架（SwiftUI / WebKit / LocalAuthentication / Security）。
- `UbusClient` 是 actor：登录换取 `ubus_rpc_session` 后串行发送 JSON-RPC `call`，避免会话竞争。
- `AppStore` 是 `@MainActor ObservableObject`，所有 UI 状态与轮询都在主线程合并，业务解析逻辑集中在 `refresh*` 方法。
- 网络配置用 `URLSessionConfiguration.ephemeral`，不落盘 Cookie；HTTPS 自签证书仅在用户显式打开时由 `TLSDelegate` 放行。
- 每次调用默认 8 秒超时（`call(..., timeout:)` 用任务组与 `Task.sleep` 竞速实现，超时即取消请求并报错误 7）；`rc.list`、`rc.init` 这类会 fork 脚本的慢接口单独放宽到 25 / 30 秒，同时把 HTTP 会话层超时放宽到 30 秒，避免误杀。

## 3. 接口映射（重点：贴合 22.03，不依赖 23.05 才有的方法）

| 功能 | ubus / 路径 | 解析要点 | 失败回退 |
| --- | --- | --- | --- |
| 登录 | `session.login {username,password}` | 返回 `ubus_rpc_session` | — |
| 固件 / 型号 / 主机名 | `system.board` | `release.description` → `iStoreOS 22.03.7 2025051615`；`model` → `baytrail baytrail` | 主机名取 `system.info` |
| 运行时长 / 负载 / 内存 / Swap | `system.info` | `uptime`、`load[3]`、`memory.{total,free,buffered,cached,available}`、`swap` | — |
| CPU 使用率 | `routerpocket.stats`（助手读取 `/proc/stat` 首行） | 返回 user nice system idle iowait irq softirq steal，前 8 列求和得 total，`idle+iowait` 得 idle，两次采样差分 `(Δtotal-Δidle)/Δtotal` | `file.read /proc/stat`（旧固件）；两者都被拒时界面显示 `— / 需安装路由助手`，不再误报 0% |
| 实时流量 | `luci-rpc getNetworkDevices` 的 `stats` | 只取 `eth*/en*/wan*/pppoe*/wlan*`，排除 `lo/br-/veth/docker/tun/wg…`，两次采样差分 | `file.read /proc/net/dev`（按网卡前缀优先级解析） |
| CPU 温度 | `routerpocket.stats` 的 `temps[]` | 助手扫描 `thermal_zone{0..2}` 与 `hwmon{0..2}/temp1_input`；>200 视为毫度除以 1000 | `file.read` 同路径 sysfs → `luci-rpc getTempInfo`（若固件提供） |
| 在线设备 | `luci-rpc getDHCPLeases` + `getHostHints` | 租约取 `macaddr/ipaddr/hostname/expires`；主机表补名字与静态 IP；展示名优先级：自定义备注 → 主机名 → “未知设备” | `file.read /tmp/dhcp.leases`（`expiry mac ip hostname clientid`） |
| 服务列表 | `routerpocket.services`（助手一次扫描 `/etc/init.d`、`/etc/rc.d/S??*` 与 `ubus call service list`，awk 扫描 JSON 深度 4 的 `instances.*.running`） | 兼容两种结构：`{services:{...}}` 或直接 `{name:{running,enabled}}` | `rc.list`（25 秒超时）。原生 `rc.list` 会对每个脚本顺序 fork `running`（rpcd `rc.c`，每个 3 秒兜底），iStoreOS 上百个服务常超过 8 秒，v0.2.0 因而总是超时报空白；两者都失败时页面显示原因 + 「重新读取」 |
| 启停 / 自启 | `rc.init {name,action}` | `start/stop/restart/enable/disable` | 二次确认后执行 |
| 重启路由 | `system.reboot` | — | `file.exec /sbin/reboot`（在 22.03 ACL 白名单内，无需助手） |
| 释放缓存 | `routerpocket.drop_caches` | 助手执行 `sync; echo 3 > /proc/sys/vm/drop_caches`，成功后刷新 `system.info` | `file.exec /bin/sh -c …`（仅旧固件允许）；仍被拒时提示去「设置 → 路由助手」并返回明确文案 |
| 文件浏览 / 读取 | `file.list {path}`；`file.read {path}`（ACL 仅放行 `list`，读 `/etc/config/*` 被拒） | 只读；目录项 `type=directory` | 助手 `read {path}`（JSON 转义文本，≤128 KB） |
| LuCI 网页 + 终端 | `POST /cgi-bin/luci/`（表单登录拿 `sysauth*` Cookie）后注入 `WKWebView` | Cookie 名随版本不同，统一按响应头解析 | 自动登录失败则让用户在网页里手输一次 |

## 4. 关键流程

### 4.1 启动与轮询

1. `RouterPocketApp` 创建 `AppStore`，`RootView` 按 `locked` / `isLoggedIn` 切换锁屏、连接页、主界面。
2. 主界面 `.task` 调 `store.autoConnect()`：`UbusClient.login` → `refreshAll()`（系统、CPU 基线、流量基线、温度、设备、服务）。
3. 概览页 `.task` 进入 3 秒循环 `refreshQuick()`（`system.info` + CPU 差分 + 流量差分）。离开页面 Task 自动取消。
4. CPU 采样通道一次性探测：先试 `routerpocket.stats` → 成功则后续都走助手；失败（对象不存在）退回 `file.read /proc/stat`；再失败标记 `unavailable`，之后不再重复请求，界面显示 `— / 需安装路由助手`。手动刷新 / 下拉刷新 / 「重新检测」会重新探测。
5. 首次采样只记录基线不出值，第二次起显示 CPU 使用率与速率；`trafficHistory` 保留最近 40 个点画迷你曲线。
6. 会话失效恢复：需要 ACL 的调用若返回 ubus 错误 6，`UbusClient` 用内存里保留的凭据静默重登并重试一次（`performLogin`）；对已知会被 ACL 合法拒绝的 `file.*` / 助手探测调用传 `reloginOnDenied: false`，避免无谓重登。

### 4.2 状态模型

- `SystemSnapshot`：值类型，所有页面共享；`refreshSystem` 采用 “拷贝现有快照再覆盖” 的方式，避免把流量字段清零。
- `ClientDevice`：`isOnline` 由租约过期时间与当前时间比较得出；静态 IP 设备来自 `getHostHints`，无过期时间默认在线。
- 设备备注：`AppStore.deviceAliases: [mac: 名称]` 持久化到 UserDefaults（`rp.deviceAliases`，仅本机、上限 40 字），按小写 MAC 匹配，与路由器配置解耦；`DevicesView` 点击行或长按弹出 `DeviceAliasSheet` 编辑，搜索时同时匹配备注。
- `RouterService`：只保留 `running`、`enabled` 两个布尔值，足够驱动列表和菜单。

### 4.3 终端与配置文件

- **原生部分**：`file.list` 负责目录浏览（ACL 放行 `list`）；读取文件先试 `file.read`，被路径 ACL 拒绝时改走 `routerpocket.read`。适合把 `network`、`dhcp`、`firewall` 等配置贴出来看或改到别处编辑。
- **网页部分**：一键打开内嵌 LuCI；若设备装了 `luci-app-ttyd`，可在网页里进完整交互终端。这是在不引入 SSH 库、控制包体积前提下的折中；后续若必须原生 SSH，再单独引入 `swift-nio-ssh`。

### 4.4 路由助手（routerpocket）协议与安装

OpenWrt 22.03 的 rpcd 对 `file` 插件做了两层白名单：ubus 方法层（`file` 的 `list/read/write/exec` 按 `luci-base` 等 ACL 组分配）和路径/命令层（`"file": {"/sbin/reboot": ["exec"], "/etc/config": …}`）。`uhttpd-mod-ubus` 会把当前会话 ID 注入调用参数（`ubus_rpc_session`），因此 `file.exec` 的命令会按会话 ACL 逐字匹配，`/bin/sh -c "…drop_caches"` 与 `/proc/stat` 读取都会被拒（错误 6）。rpcd 的脚本插件（`/usr/libexec/rpcd/*`，`plugin.c`）则由脚本自身负责权限，不经过 `file` 白名单，因此助手是唯一稳定解。

| 项 | 说明 |
| --- | --- |
| 脚本位置 | `/usr/libexec/rpcd/routerpocket`（`chmod 755`） |
| ACL | `/usr/share/rpcd/acl.d/routerpocket.json`：`read: {ubus: {routerpocket: [stats, read, services]}}`、`write: {ubus: {routerpocket: [drop_caches]}}` |
| `list` | 输出 `{"stats":{},"drop_caches":{},"read":{"path":"String"},"services":{}}` |
| `stats` | `{"cpu":"u n s i w irq sirq steal","temps":[45000,…]}`，只输出数字，无转义问题 |
| `drop_caches` | `sync` + `echo 3 > /proc/sys/vm/drop_caches`，返回 `{"ok":true}` 或 `{"error":"…"}` |
| `read` | 入参 `{"path":"/etc/config/network"}`；仅普通文件，`head -c 131072` 截断，awk 逐字符做 JSON 转义（反斜杠 / 引号 / 制表符 / 换行），返回 `{"data":"…"}` |
| `services` | 不需入参；运行状态来自 `ubus call service list`（awk 字符扫描跟踪对象深度，只认 `instances.<inst>.running=true`，不会被 `data`/`env` 里的同名字段误判），自启状态来自 `/etc/rc.d/S??<name>` 可执行文件；返回 `{"services":{"<name>":{"running":bool,"enabled":bool}}}`，全程无逐服务 fork |
| 安装 | 一段 heredoc 命令：写脚本 + ACL → `/etc/init.d/rpcd restart`；App「设置 → 路由助手」可复制命令并「重新检测」 |
| 卸载 | 删除两个文件后重启 rpcd；App 会在下次刷新时探测到对象消失并回退旧通道 |

兼容性：脚本只用 POSIX sh、awk、sed、tr、head 等 busybox 自带工具（不依赖默认未启用的 base64），x86 与 ARM 的 OpenWrt 22.03 / 21.02 均可运行。

## 5. 安全模型

| 风险 | 对策 |
| --- | --- |
| 密码泄露 | 仅 Keychain 存储，`AfterFirstUnlockThisDeviceOnly`，不写 UserDefaults、不进日志 |
| 会话被复用 | Token 只存在 `UbusClient` 内存中，断开即 `session.destroy` |
| 明文窃听 | 依赖用户自有 VPN；如走域名则 HTTPS + 可选自签证书校验 |
| 误操作断网 | 重启 / 停止 / 重启服务全部二次确认并说明影响 |
| 旁人翻手机 | 可选面容 ID，后台即锁定；生物识别失败不回退到密码 |
| 网页会话残留 | WKWebView 使用 `nonPersistent()` 数据存储，关闭即清 Cookie |

## 6. 兼容性说明（iStoreOS 22.03.7）

- 22.03 的 `rpcd-mod-luci`（`luci-rpc` 对象）提供 `getNetworkDevices` / `getDHCPLeases` / `getHostHints` / `getBoardJSON`，无 `getTempInfo`；设备与流量优先走 `luci-rpc`（root 会话通过 `list read/write '*'` 继承全部 ACL 组），温度与 CPU 走路由助手，`getTempInfo` 仅作存在时的兜底（方法不存在返回错误 3，不是权限错误）。
- `rc` 插件的 `rc.list` / `rc.init` 在 rpcd 2022-12 中不做 ACL 校验，root 与非 root 都可调用；但 `rc.list` 逐个 fork `/etc/init.d/<name> running`，服务多时非常慢，这正是服务页改走助手 `services` 的原因（`rc.init` 仍直接使用）。
- `session.login` 默认 5 分钟空闲超时；App 在前台每 3 秒刷新会续期，退到后台或 rpcd 重启后旧会话失效，`UbusClient` 自动重登一次。
- x86 温度路径不统一：助手会扫描 `thermal_zone{0..2}` 与 `hwmon{0..2}/temp1_input`，读不到显示 `—` 且不影响其他指标；虚拟化环境可能确实没有传感器。
- 默认地址按 iStoreOS 习惯预设为 `192.168.100.1`，可在配置页改任意 LAN IP 或域名。

## 7. 已知限制 / 下一步

1. **写操作有限**：当前原生仅支持服务启停、释放缓存、重启；UCI 修改（改 Wi-Fi、改端口转发）规划为后续版本，需配 diff + 回滚。
2. **流量口径**：多拨 / 多 WAN 或 PPPoE 重连瞬间会出现一次归零跳变，属正常现象。
3. **无线客户端**：22.03 的 `getWirelessDevices` 字段不稳定，暂未做原生无线页，可在 LuCI 网页查看。
4. **自签续期**：TrollStore 之外的方式依赖证书有效期；免费 Apple ID 7 天需重签，建议在设置页显示证书到期提示（规划中）。
5. **CI**：未签名构建仅产出 arm64 包，不包含真机调试用 entitlement；若将来要上 TestFlight，需要在 `project.yml` 中配置 Team 与签名。
