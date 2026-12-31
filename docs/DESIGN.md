# RouterPocket 设计文档

## 1. 背景与目标

- **目标设备**：iPhone（iOS 17+，小组件配置使用 AppIntents），通过自签或 TrollStore 安装。
- **被管设备**：iStoreOS 22.03.7（x86 / baytrail，内核 5.10.221），另兼容 OpenWrt 21.02+。
- **访问路径**：手机已连 WireGuard / Tailscale / 家庭 Wi-Fi，App 直接访问内网 IP，不做公网穿透、不经过任何云。
- **不做什么**：不做远程穿透服务、不做公开分享、不在手机上保存明文密码。

## 2. 架构

```mermaid
flowchart LR
    subgraph iPhone["iPhone · RouterPocket（SwiftUI）"]
        V[Views\n概览 / 设备 / 服务 / 文件 / 设置\n流量明细] --> S[AppStore @MainActor]
        F[FileBrowserModel\n浏览 / 上传 / 重命名 / 删除] --> S
        T[TrafficDetailModel\n每 2 秒采样 / 增量算速率] --> S
        V --> F
        V --> T
        S -->|"App Group 快照\n仅速率 / 主机名 / 曲线"| WG[WidgetKit 扩展\n实时网速小组件]
        S --> C[UbusClient actor\nJSON-RPC over /ubus]
        S --> K[KeychainStore]
        S --> L[LocalAuthentication]
        S --> W[WKWebView\nLuCI 网页]
    end
    subgraph Router["iStoreOS 22.03.7"]
        U[uhttpd + mod-ubus\n/ubus] --> R[rpcd\nsession / system / rc\nfile / luci-rpc]
        R --> H[路由助手\n/usr/libexec/rpcd/routerpocket\nstats / drop_caches / read / services / traffic_detail\nfs_mounts / fs_list / fs_read / fs_write / fs_mkdir / fs_rename / fs_delete]
        W --> C2[LuCI / ttyd]
    end
    C -->|"POST /ubus (HTTP/HTTPS)"| U
    C2 -->|"HTTP"| Router
```

- 主 App 无第三方依赖，只依赖系统框架（SwiftUI / WebKit / LocalAuthentication / Security / WidgetKit）。
- `UbusClient` 是 actor：登录换取 `ubus_rpc_session`，JSON-RPC `call` 通过任务组发送；大文件读取按最多 4 路并发（rpcd 脚本调用是异步回调，不阻塞事件循环）。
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
| 流量明细 | `routerpocket.traffic_detail` | 助手一次返回 `interfaces[]`（/proc/net/dev，含 operstate / speed / 是否无线）、`conntrack{available,acct,count,max,entries[]}`（/proc/net/nf_conntrack，每项含协议、双向五元组、TCP 状态、双向 packets/bytes，最多 300 条且优先有流量的）与 `arp[]`。App 端 `TrafficDetailModel` 每 2 秒采样：接口按计数差算速率；连接按 `proto|src:sport|dst:dport` 匹配上次字节数，正向增量归到客户端得到每设备上下行速率，连接关闭不会产生负速率；累计字节为该设备全部活跃连接之和 | 旧助手没有该方法（错误 3 / 4）时页面显示“需要新版路由助手”与重新检测；无 `/proc/net/nf_conntrack` 时仅显示接口流量 |
| CPU 温度 | `routerpocket.stats` 的 `temps[]` | 助手扫描 `thermal_zone{0..2}` 与 `hwmon{0..2}/temp1_input`；>200 视为毫度除以 1000 | `file.read` 同路径 sysfs → `luci-rpc getTempInfo`（若固件提供） |
| 在线设备 | `luci-rpc getDHCPLeases` + `getHostHints` | 租约取 `macaddr/ipaddr/hostname/expires`；主机表补名字与静态 IP；展示名优先级：自定义备注 → 主机名 → “未知设备” | `file.read /tmp/dhcp.leases`（`expiry mac ip hostname clientid`） |
| 服务列表 | `routerpocket.services`（助手一次扫描 `/etc/init.d`、`/etc/rc.d/S??*` 与 `ubus call service list`，awk 扫描 JSON 深度 4 的 `instances.*.running`） | 兼容两种结构：`{services:{...}}` 或直接 `{name:{running,enabled}}` | `rc.list`（25 秒超时）。原生 `rc.list` 会对每个脚本顺序 fork `running`（rpcd `rc.c`，每个 3 秒兜底），iStoreOS 上百个服务常超过 8 秒，v0.2.0 因而总是超时报空白；两者都失败时页面显示原因 + 「重新读取」 |
| 启停 / 自启 | `rc.init {name,action}` | `start/stop/restart/enable/disable` | 二次确认后执行 |
| 重启路由 | `system.reboot` | — | `file.exec /sbin/reboot`（在 22.03 ACL 白名单内，无需助手） |
| 释放缓存 | `routerpocket.drop_caches` | 助手执行 `sync; echo 3 > /proc/sys/vm/drop_caches`，成功后刷新 `system.info` | `file.exec /bin/sh -c …`（仅旧固件允许）；仍被拒时提示去「设置 → 路由助手」并返回明确文案 |
| 存储挂载点 | `routerpocket.fs_mounts` | 助手执行 `df -kP`，过滤 tmpfs / proc / sys / dev / 只读 `/rom` 等伪文件系统，返回 `fs, mount, total, used, avail`（字节） | 顶部“存储位置”只显示根目录，不影响文件浏览 |
| 目录列表 | `routerpocket.fs_list {path_hex}` | 一次 `ls -lanA`（C locale）由 awk 解析：权限首字符判类型（d / - / l），第 5 列大小，第 6-8 列日期时间转 epoch，剩余整段为名称（保留空格，解析 `link -> target`）；兼容单数字日、旧年份、设备节点 `maj, min` | 失败时页面显示原因与「重新检测」；旧版助手没有 `fs_*` 时进入“需要新版路由助手”引导 |
| 文件读取 | `routerpocket.fs_read {path_hex, offset, length}` | 读取请求体很小，不受 64 KB 请求限制；响应受 ubus 1 MB 消息上限约束，单块上限 384 KB（十六进制 768 KB），App 用 256 KB（十六进制 512 KB）、最多 4 路并行。`hexdump -v -s OFF -N LEN -e '1/1 "%02x"'` 转十六进制；App 端 `Data(hex:)` 还原，二进制安全 | 文本预览失败按二进制处理；图片 / 文件超过上限提示用 SMB / 网页；`fs_list` 返回 `max_read`，App 据此兼容旧助手的 64 KB 上限 |
| 文件写入 | `routerpocket.fs_write {path_hex, mode, data}` | `mode=start/append/finish/abort`；数据为十六进制，助手用 C locale 下的 awk `printf "%c"` 逐字节解码写入 `<path>.rp-upload`，`finish` 时 `mv -f` 原子替换目标；路径以 UTF-8 十六进制传输，避免引号 / 中文 / 空格转义问题 | 失败或取消时发送 `abort` 清理临时文件；单文件上限 64 MB |
| 新建 / 重命名 / 删除 | `routerpocket.fs_mkdir / fs_rename {from_hex, to_hex} / fs_delete {path_hex}` | `mkdir`、`mv`、`rm -rf`；`rp_valid_path` 拒绝非绝对路径、`..`、`.` 段落；删除与重命名拒绝根级目录（少于两级路径）与 `/proc/mounts` 中的挂载点 | 错误码映射为中文提示（同名已存在 / 挂载点 / 受保护 / 权限不足 / 磁盘只读等） |
| LuCI 网页 + 终端 | `POST /cgi-bin/luci/`（表单登录拿 `sysauth*` Cookie）后注入 `WKWebView` | Cookie 名随版本不同，统一按响应头解析 | 自动登录失败则让用户在网页里手输一次 |

## 4. 关键流程

### 4.1 启动与轮询

1. `RouterPocketApp` 创建 `AppStore`，`RootView` 按 `locked` / `isLoggedIn` 切换锁屏、连接页、主界面。
2. 主界面 `.task` 调 `store.autoConnect()`：`UbusClient.login` → `refreshAll()`（系统、CPU 基线、流量基线、温度、设备、服务）。
3. 概览页 `.task` 进入 3 秒循环 `refreshQuick()`（`system.info` + CPU 差分 + 流量差分）。离开页面 Task 自动取消。
4. CPU 采样通道一次性探测：先试 `routerpocket.stats` → 成功则后续都走助手；失败（对象不存在）退回 `file.read /proc/stat`；再失败标记 `unavailable`，之后不再重复请求，界面显示 `— / 需安装路由助手`。手动刷新 / 下拉刷新 / 「重新检测」会重新探测。
5. 首次采样只记录基线不出值，第二次起显示 CPU 使用率与速率；`trafficHistory` 保留最近 40 个点画迷你曲线。
6. 会话失效恢复：会话 5 分钟空闲后过期，rpcd 层返回 ubus 错误 6，uhttpd 则在调用对象之前先校验会话并直接返回 JSON-RPC 错误 -32002 “Access denied”。`UbusClient.call` 对这两种错误都先静默重登再重试一次（`reloginOnDenied: true`，用于助手与 `luci-rpc` 调用）；只有已知会被 ACL 合法拒绝的 `file.*` 调用传 `false`，避免无谓重登。

### 4.2 状态模型

- `SystemSnapshot`：值类型，所有页面共享；`refreshSystem` 采用 “拷贝现有快照再覆盖” 的方式，避免把流量字段清零。
- `ClientDevice`：`isOnline` 由租约过期时间与当前时间比较得出；静态 IP 设备来自 `getHostHints`，无过期时间默认在线。
- 设备备注：`AppStore.deviceAliases: [mac: 名称]` 持久化到 UserDefaults（`rp.deviceAliases`，仅本机、上限 40 字），按小写 MAC 匹配，与路由器配置解耦；`DevicesView` 点击行或长按弹出 `DeviceAliasSheet` 编辑，搜索时同时匹配备注。
- `RouterService`：只保留 `running`、`enabled` 两个布尔值，足够驱动列表和菜单。

### 4.3 文件管理（类 NAS 浏览器）

- **入口**：底部「文件」标签（替换原只读「终端」页），右上角保留地球图标打开内嵌 LuCI（自动登录，可进 ttyd 终端）。`FileBrowserModel` 管目录状态、排序 / 过滤 / 隐藏文件开关与上传任务，`FileManagerView` 负责呈现；实际 ubus 调用集中在 `AppStore` 的 `fs_*` API。
- **存储位置**：顶部横向标签显示「根目录」与各挂载盘（`fs_mounts`，如 `sata1_4`、`overlay`），副标题为可用空间；点击即切换目录；面包屑显示当前路径并可点任意上级跳转，左上角返回上一级。
- **浏览**：`fs_list` 返回名称 / 类型 / 大小 / 修改时间；文件夹优先，再按名称（本地化自然排序）/ 大小 / 修改时间升或降序；默认隐藏 `.` 开头文件，菜单可切换；搜索框在当前目录内即时筛选。文件图标与颜色按扩展名区分（图片 / 视频 / 音频 / 压缩包 / PDF / 文本 / 其它）。
- **预览与编辑**（`FilePreviewView`）：文本与未知扩展名读取前 400 KB 嗅探（合法 UTF-8 且无 NUL 视为文本），可全屏编辑并用 `fs_write` 保存（超过 400 KB 只读并提示）；图片（≤16 MB）分块下载后 `UIImage` 预览；视频 / 音频 / PDF / 压缩包等显示类型、大小、时间、完整路径，可“下载并分享”到系统分享面板（存储到“文件”、相册等）；分享前写入临时目录，再由 `SharePresenter` 从当前最上层 UIViewController 直接弹出 `UIActivityViewController`（不经 SwiftUI `.sheet` 嵌套，避免 iOS 16+ 上显示空白页）。预览内也可重命名 / 删除。
- **上传**：`fileImporter` 多选外部文件 → `Data(contentsOf:)`（先开安全作用域）→ `writeRemoteFile` 每 24 KB 一块顺序 `fs_write`（受 64 KB 请求体限制），底部进度卡片显示文件名、序号、百分比并可取消；取消 / 失败时 `abort` 清理 `.rp-upload`。
- **读取性能**：下载不再逐块 24 KB 串行。`readChunkSize = 256 KB`、`maxReadConcurrency = 4`，已知文件大小时由 `readKnownRange` 用任务组并发取块、按偏移拼回；旧助手（无 `max_read`）自动按 64 KB 分块兼容。一张 183 KB 图片从 8 次往返降为 1 次，64 MB 文件从约 2700 次降为 256 次（4 路并行约 64 轮）。
- **限制**：单文件 64 MB（ubus 分块往返耗时与内存折中）；单次上传串行处理多文件；不提供移动 / 复制粘贴 / 批量选择；含换行符的文件名不支持。
- **权限与安全**：写操作位于主列表长按菜单（重命名 / 复制路径 / 删除）与预览菜单，删除有破坏性确认并说明文件夹将递归删除；助手侧拒绝操作根级目录与挂载点，`..` 路径直接判非法；App 不缓存目录与文件内容，预览关闭即释放。

### 4.4 流量明细与桌面网速小组件

- **入口**：概览页「实时流量」卡片整体为 `NavigationLink`，底部有「流量明细 ›」提示，进入 `TrafficDetailView`。
- **流量明细**（`Features/Traffic/TrafficDetailModel.swift` + `TrafficDetailView.swift`）：
  - 顶部「实时网速」：与概览页同一口径（`store.system.rxRate / txRate`），双线迷你曲线（下载青绿、上传蓝色，共用纵轴峰值），每 2 秒采样。
  - 「接口流量」：过滤 veth / docker / ifb 等虚拟口，按 WAN → 物理口 → 网桥 → 无线 → VPN 排序；显示速率、累计收发、operstate、链路速率（Mbps）。
  - 「设备流量」：优先用设备列表（备注 → 主机名 → 未知设备）与 ARP 补全；按当前上下行速率降序，显示活跃连接数、连接累计字节。路由器自身发起的连接单独归为“路由器自身”。
  - 「活跃连接」：显示前 80 条（页面渲染前 50），按连接总字节降序；协议徽标、本机 → 远端、状态、客户端视角的 ↓ / ↑ 字节。
  - 助手侧：`traffic_detail` 读取 `/proc/net/dev`、`/proc/net/nf_conntrack`、`/proc/net/arp`；若 `/proc/sys/net/netfilter/nf_conntrack_acct` 为 0 会写入 1（只对之后的新连接生效；内核不支持则忽略），返回 `acct` 标志，未开启时页面提示只能看连接列表。
  - 已知限制：开启软件 / 硬件流量卸载后已卸载连接不再更新 conntrack 字节，设备排行会偏低；连接关闭后其累计字节从排行中消失（速率按增量计算不受影响）。
- **桌面小组件**（`WidgetSources/RouterPocketWidget.swift`，独立扩展 target `RouterPocketWidget`）：
  - 支持 `.systemSmall`、`.systemMedium` 与锁屏 `.accessoryRectangular`；标题显示路由器配置名（或主机名），下载 / 上传速率、下载迷你曲线、更新时间；未配置 / 未连接 / 连接失败分别显示对应提示。
  - 小组件使用 `AppIntentConfiguration`（`SpeedWidgetConfig`，单个可选 `String` 参数「配置码」），用户长按小组件 → 编辑小组件即可粘贴配置码。
  - **取数路径 A（App Group 可用）**：App 的 `refreshTraffic()` 每次采样后把 `WidgetShared.Snapshot`（连接状态、主机名、配置名、上下行速率、最近 24 点曲线、时间）写入 App Group `group.com.routerpocket.app` 的共享 UserDefaults（`Shared/WidgetShared.swift`，App 与扩展共同编译），并以 8 秒节流调用 `WidgetCenter.reloadTimelines`；连接成功时立即写一次并强制 reload；断开连接时写入 `connected=false` 快照。`WidgetShared.isAvailable` 用 `containerURL(forSecurityApplicationGroupIdentifier:)` 判断权限是否真的生效。
  - **取数路径 B（直连路由器，默认兜底）**：免费 Apple ID 自签（Sideloadly / AltStore / SideStore / ESign 免费证书等）会被 Apple 剥离 `com.apple.security.application-groups`，容器 URL 返回 nil，App 与小组件无法共享数据。此时主 App「设置 → 桌面小组件」生成配置码 `RP1.` + base64url(JSON `{v,name,host,port,tls,selfSigned,user,pass}`)，小组件 `WidgetSpeedFetcher` 解析后用共享的 `UbusClient` 直接登录路由器 `/ubus`，调用 `luci-rpc.getNetworkDevices`，按与 App 相同的物理网卡过滤规则累加 `rx_bytes/tx_bytes`，与上一次计数差分出速率（无近期缓存时隔 1.2 秒连采两次，首次即得真实速率）；采样缓存（计数、速率、24 点曲线）存于扩展自己的 `UserDefaults`。配置码由 WidgetKit 保存在扩展容器，不写日志、不外传；仅为 base64 编码而非加密，需在文档中提示不要外传。
  - 时间线策略：`timeline(for:in:)` 在配置码存在时走路径 B，否则走路径 A，请求 60 秒后刷新，实际刷新频率由系统预算决定；App 在前台时约每 8 秒 `reloadTimelines` 一次（两种路径都会重新取数）。
  - 兼容性：扩展 `Info.plist` 增加 `NSAppTransportSecurity.NSAllowsArbitraryLoads`（访问局域网 HTTP `/ubus`）与 `NSLocalNetworkUsageDescription`；扩展 target 额外编译 `Sources/Networking/UbusClient.swift`；部署目标升至 iOS 17.0（`AppIntentConfiguration` 要求）。

### 4.5 路由助手（routerpocket）协议与安装

OpenWrt 22.03 的 rpcd 对 `file` 插件做了两层白名单：ubus 方法层（`file` 的 `list/read/write/exec` 按 `luci-base` 等 ACL 组分配）和路径/命令层（`"file": {"/sbin/reboot": ["exec"], "/etc/config": …}`）。`uhttpd-mod-ubus` 会把当前会话 ID 注入调用参数（`ubus_rpc_session`），因此 `file.exec` 的命令会按会话 ACL 逐字匹配，`/bin/sh -c "…drop_caches"` 与 `/proc/stat` 读取都会被拒（错误 6）。rpcd 的脚本插件（`/usr/libexec/rpcd/*`，`plugin.c`）则由脚本自身负责权限，不经过 `file` 白名单，因此助手是唯一稳定解。

| 项 | 说明 |
| --- | --- |
| 脚本位置 | `/usr/libexec/rpcd/routerpocket`（`chmod 755`） |
| ACL | `/usr/share/rpcd/acl.d/routerpocket.json`：`read: {ubus: {routerpocket: [stats, read, services, fs_mounts, fs_list, fs_read]}}`、`write: {ubus: {routerpocket: [drop_caches, fs_write, fs_mkdir, fs_rename, fs_delete]}}` |
| `list` | 输出 `{"stats":{},"drop_caches":{},"read":{"path":"String"},"services":{},"fs_mounts":{},"fs_list":{"path_hex":"String"},"fs_read":{"path_hex":"String","offset":0,"length":0},"fs_write":{"path_hex":"String","mode":"String","data":"String"},"fs_mkdir":{"path_hex":"String"},"fs_rename":{"from_hex":"String","to_hex":"String"},"fs_delete":{"path_hex":"String"}}` |
| `stats` | `{"cpu":"u n s i w irq sirq steal","temps":[45000,…]}`，只输出数字，无转义问题 |
| `drop_caches` | `sync` + `echo 3 > /proc/sys/vm/drop_caches`，返回 `{"ok":true}` 或 `{"error":"…"}` |
| `read` | 入参 `{"path":"/etc/config/network"}`；仅普通文件，`head -c 131072` 截断，awk 逐字符做 JSON 转义（反斜杠 / 引号 / 制表符 / 换行），返回 `{"data":"…"}` |
| `traffic_detail` | 不需入参；`/proc/net/dev`（awk 取 非 lo 接口 rx/tx 字节与包数，sh 逐口读 sysfs operstate/speed/wireless）；`/proc/net/nf_conntrack`（awk 逐行解析两方向五元组与 packets/bytes，先输出有字节的连接、再补空闲连接，共最多 300 条）；`/proc/net/arp` 过滤 `0x0` 与全零 MAC；返回 `{"time":…,"interfaces":[…],"conntrack":{"available":…,"acct":…,"count":…,"max":…,"entries":[…]},"arp":[…]}` |
| `services` | 不需入参；运行状态来自 `ubus call service list`（awk 字符扫描跟踪对象深度，只认 `instances.<inst>.running=true`，不会被 `data`/`env` 里的同名字段误判），自启状态来自 `/etc/rc.d/S??<name>` 可执行文件；返回 `{"services":{"<name>":{"running":bool,"enabled":bool}}}`，全程无逐服务 fork |
| `fs_mounts` | `df -kP`（失败回退 `df -k`）→ awk 过滤伪文件系统与 `/proc,/sys,/dev,/tmp,/rom` 下的挂载，返回 `{"mounts":[{fs,mount,total,used,avail}]}`（KB × 1024，避免单位歧义） |
| `fs_list` | 入参 `{"path_hex":"<UTF-8 十六进制路径>"}`；`[ -d ]` 预检后 `ls -lanA` 交给 awk 生成 `{"max_read":393216,"entries":[{name,type,size,mtime,target?}]}`（`max_read` 为 fs_read 单次上限）；`type` 取 `dir/file/link/other`；`mtime` 由 `Mon DD HH:MM`（当年，月份大于当前月视为去年）或 `Mon DD YYYY` 结合 `date +%z` 换算为 epoch；名称做 JSON 转义 |
| `fs_read` | 入参 `{"path_hex":…,"offset":N,"length":N}`，`length` 上限 393216（384 KB，默认 262144）；`hexdump -v -s OFF -N LEN -e '1/1 "%02x"'` + `tr -d` 去空白；返回 `{"hex":"…","length":字节数}`；`hexdump` 不存在返回 `{"error":"hexdump missing"}` |
| `fs_write` | 入参 `{"path_hex":…,"mode":"start/append/finish/abort","data":"<十六进制>"}`；先校验目标不是目录、父目录存在且路径合法；awk 逐对十六进制字符转 `printf "%c"` 写入 `.rp-upload`；`finish` 时 `mv -f` 覆盖目标（Linux 同目录内原子替换）；失败返回 `{"error":"write failed"}` |
| `fs_mkdir` / `fs_rename` / `fs_delete` | `mkdir "$path"`；`mv "$from" "$to"`（目标已存在即拒绝，不静默覆盖）；`rm -rf "$path"`；删除与重命名前检查：路径至少两级、不是 `/proc/mounts` 里的挂载点，否则返回 `protected` / `mount point` |
| 安装 | 一段 heredoc 命令：写脚本 + ACL → `/etc/init.d/rpcd restart`；App「设置 → 路由助手」可复制命令并「重新检测」 |
| 卸载 | 删除两个文件后重启 rpcd；App 会在下次刷新时探测到对象消失并回退旧通道 |

兼容性：脚本只用 POSIX sh、awk、sed、tr、head、ls、df、mv、mkdir、rm、cat 与 busybox 默认启用的 `hexdump`（**不使用**默认关闭的 base64 / xxd / od / stat），开头 `export LC_ALL=C` 固定日期格式与 awk 字节语义（`printf "%c"` 输出原始字节，含 NUL 与 ≥0x80）；x86 与 ARM 的 OpenWrt 22.03 / 21.02 均可运行。

传输分块：ubus blobmsg 单条消息在 22.03 的构建上限为 1 MB，`uhttpd-mod-ubus` 对**请求体**有 64 KB 级别限制（新版本显式 `UH_UBUS_MAX_POST_SIZE = 65536`），响应则无此限制。因此写方向仍固定 24 KB 原始字节 → 十六进制 48 KB + JSON 外壳（1 MB 上传约 43 次往返）；读方向把上限放宽到 256 KB 原始字节 → 十六进制 512 KB，落在 1 MB 消息上限内（余量约一半），并按 4 路并发（rpcd 脚本调用是异步回调，不阻塞事件循环），1 MB 下载约 4 次请求。旧版助手只支持 64 KB 单块，App 通过 `fs_list` 的 `max_read` 自动降级，结果仍正确。

## 5. 安全模型

| 风险 | 对策 |
| --- | --- |
| 密码泄露 | 仅 Keychain 存储，`AfterFirstUnlockThisDeviceOnly`，不写 UserDefaults、不进日志 |
| 会话被复用 | Token 只存在 `UbusClient` 内存中，断开即 `session.destroy` |
| 明文窃听 | 依赖用户自有 VPN；如走域名则 HTTPS + 可选自签证书校验 |
| 误操作断网 | 重启 / 停止 / 重启服务全部二次确认并说明影响 |
| 文件误删 / 误改 | 删除前二次确认并说明目录将递归删除；助手拒绝操作根级目录与挂载点；重命名不覆盖同名文件；写入先落到 `.rp-upload` 再原子替换，避免半截文件 |
| 路径注入 | 路径以 UTF-8 十六进制传入（`path_hex` 等），助手在 shell 中始终加引号使用；拒绝 `..` / `.` 路径段与相对路径；不支持含换行的文件名 |
| 小组件泄露信息 | 路径 A 共享存储只写速率、主机名、配置名与曲线，不写密码 / 会话 / 设备列表；断开连接即写入未连接快照。路径 B 的配置码含路由器地址与账号密码（base64 仅编码，非加密），只存在小组件本机容器里，App 界面提示勿外传 |
| 大文件拖垮会话 | 单文件上限 64 MB；上传 24 KB/块（15 秒超时，可取消并清理临时文件）；下载 256 KB/块、4 路并发、每块 30 秒超时，响应大小受 ubus 1 MB 消息上限约束 |
| 旁人翻手机 | 可选面容 ID，后台即锁定；生物识别失败不回退到密码 |
| 网页会话残留 | WKWebView 使用 `nonPersistent()` 数据存储，关闭即清 Cookie |

## 6. 兼容性说明（iStoreOS 22.03.7）

- 22.03 的 `rpcd-mod-luci`（`luci-rpc` 对象）提供 `getNetworkDevices` / `getDHCPLeases` / `getHostHints` / `getBoardJSON`，无 `getTempInfo`；设备与流量优先走 `luci-rpc`（root 会话通过 `list read/write '*'` 继承全部 ACL 组），温度与 CPU 走路由助手，`getTempInfo` 仅作存在时的兜底（方法不存在返回错误 3，不是权限错误）。
- `rc` 插件的 `rc.list` / `rc.init` 在 rpcd 2022-12 中不做 ACL 校验，root 与非 root 都可调用；但 `rc.list` 逐个 fork `/etc/init.d/<name> running`，服务多时非常慢，这正是服务页改走助手 `services` 的原因（`rc.init` 仍直接使用）。
- `session.login` 默认 5 分钟空闲超时；App 在前台每 3 秒刷新会续期，退到后台或 rpcd 重启后旧会话失效，`UbusClient` 自动重登一次。
- x86 温度路径不统一：助手会扫描 `thermal_zone{0..2}` 与 `hwmon{0..2}/temp1_input`，读不到显示 `—` 且不影响其他指标；虚拟化环境可能确实没有传感器。
- 默认地址按 iStoreOS 习惯预设为 `192.168.100.1`，可在配置页改任意 LAN IP 或域名。
- iStoreOS 的 `ls -lanA`、`df -kP`、`hexdump -e` 均为 busybox 1.35 默认启用项；若极简固件裁掉 `hexdump`，文件读写会返回明确错误提示。目录时间依赖 C locale 下的 `Mon DD HH:MM / YYYY` 格式，脚本已固定 `LC_ALL=C`。
- root 分区是 overlayfs（可写层在 `/overlay`），修改 `/etc/config` 等文件会写入 overlay 并持久化；`/rom` 为只读，助手拒绝删除根级目录可避免误伤系统。

## 7. 已知限制 / 下一步

1. **文件管理范围**：当前支持浏览、新建文件夹、重命名、删除、上传、下载分享与文本在线编辑；移动 / 复制粘贴、批量选择、回收站、保存前自动备份与 diff 预览留待后续。单文件传输上限 64 MB（下载按 256 KB 并发读取，上传受 64 KB 请求体限制按 24 KB 顺序写入）。暂不支持断点续传。
2. **流量口径**：多拨 / 多 WAN 或 PPPoE 重连瞬间会出现一次归零跳变，属正常现象。
3. **无线客户端**：22.03 的 `getWirelessDevices` 字段不稳定，暂未做原生无线页，可在 LuCI 网页查看。
4. **自签续期**：TrollStore 之外的方式依赖证书有效期；免费 Apple ID 7 天需重签，建议在设置页显示证书到期提示（规划中）。
5. **CI**：未签名构建仅产出 arm64 包，不包含真机调试用 entitlement；若将来要上 TestFlight，需要在 `project.yml` 中配置 Team 与签名。
