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
        W --> C2[LuCI / ttyd]
    end
    C -->|"POST /ubus (HTTP/HTTPS)"| U
    C2 -->|"HTTP"| Router
```

- 单进程、无第三方依赖，只依赖系统框架（SwiftUI / WebKit / LocalAuthentication / Security）。
- `UbusClient` 是 actor：登录换取 `ubus_rpc_session` 后串行发送 JSON-RPC `call`，避免会话竞争。
- `AppStore` 是 `@MainActor ObservableObject`，所有 UI 状态与轮询都在主线程合并，业务解析逻辑集中在 `refresh*` 方法。
- 网络配置用 `URLSessionConfiguration.ephemeral`，不落盘 Cookie；HTTPS 自签证书仅在用户显式打开时由 `TLSDelegate` 放行。

## 3. 接口映射（重点：贴合 22.03，不依赖 23.05 才有的方法）

| 功能 | ubus / 路径 | 解析要点 | 失败回退 |
| --- | --- | --- | --- |
| 登录 | `session.login {username,password}` | 返回 `ubus_rpc_session` | — |
| 固件 / 型号 / 主机名 | `system.board` | `release.description` → `iStoreOS 22.03.7 2025051615`；`model` → `baytrail baytrail` | 主机名取 `system.info` |
| 运行时长 / 负载 / 内存 / Swap | `system.info` | `uptime`、`load[3]`、`memory.{total,free,buffered,cached,available}`、`swap` | — |
| CPU 使用率 | `file.read /proc/stat` | 对 `cpu ` 行前 8 列求和得 total，`idle+iowait` 得 idle，两次采样差分 `(Δtotal-Δidle)/Δtotal` | `file.exec cat /proc/stat`（可扩展） |
| 实时流量 | `file.read /proc/net/dev` | 优先 `pppoe-wan`/`wan`/`eth0`/`eth1`，否则累加物理口并排除 `lo/br-/veth/docker/tun/wg…`，两次采样差分 | `luci-rpc getNetworkDevices` 的 `stats` |
| CPU 温度 | `file.read /sys/class/thermal/thermal_zone{0,1}/temp`、`/sys/class/hwmon/hwmon{0,1,2}/temp1_input` | 数值 >200 视为毫度，除以 1000 | `luci-rpc getTempInfo` |
| 在线设备 | `file.read /tmp/dhcp.leases` | `expiry mac ip hostname clientid` | 合并 `luci-rpc getDHCPLeases`（若存在）与 `luci-rpc getHostHints` 补名字 / 静态 IP |
| 服务列表 | `rc.list` | 兼容两种结构：`{services:{...}}` 或直接 `{name:{running,enabled}}` | 空态提示，引导去终端页 |
| 启停 / 自启 | `rc.init {name,action}` | `start/stop/restart/enable/disable` | 二次确认后执行 |
| 重启路由 | `system.reboot` | — | `file.exec /sbin/reboot` |
| 释放缓存 | `file.exec /bin/sh -c "sync; echo 3 > /proc/sys/vm/drop_caches"` | 依赖 `rpcd-mod-rpcsys` | 报错并提示缺包 |
| 文件浏览 / 读取 | `file.list {path}`、`file.read {path}` | 只读；目录项 `type=directory` | — |
| LuCI 网页 + 终端 | `POST /cgi-bin/luci/`（表单登录拿 `sysauth*` Cookie）后注入 `WKWebView` | Cookie 名随版本不同，统一按响应头解析 | 自动登录失败则让用户在网页里手输一次 |

## 4. 关键流程

### 4.1 启动与轮询

1. `RouterPocketApp` 创建 `AppStore`，`RootView` 按 `locked` / `isLoggedIn` 切换锁屏、连接页、主界面。
2. 主界面 `.task` 调 `store.autoConnect()`：`UbusClient.login` → `refreshAll()`（系统、CPU 基线、流量基线、温度、设备、服务）。
3. 概览页 `.task` 进入 3 秒循环 `refreshQuick()`（`system.info` + `/proc/stat` 差分 + `/proc/net/dev` 差分）。离开页面 Task 自动取消。
4. 首次采样只记录基线不出值，第二次起显示 CPU 使用率与速率；`trafficHistory` 保留最近 40 个点画迷你曲线。

### 4.2 状态模型

- `SystemSnapshot`：值类型，所有页面共享；`refreshSystem` 采用 “拷贝现有快照再覆盖” 的方式，避免把流量字段清零。
- `ClientDevice`：`isOnline` 由租约过期时间与当前时间比较得出；静态 IP 设备来自 `getHostHints`，无过期时间默认在线。
- `RouterService`：只保留 `running`、`enabled` 两个布尔值，足够驱动列表和菜单。

### 4.3 终端与配置文件

- **原生部分**：`file.list` / `file.read` 实现只读文件浏览器，适合把 `network`、`dhcp`、`firewall` 等配置贴出来看或改到别处编辑。
- **网页部分**：一键打开内嵌 LuCI；若设备装了 `luci-app-ttyd`，可在网页里进完整交互终端。这是在不引入 SSH 库、控制包体积前提下的折中；后续若必须原生 SSH，再单独引入 `swift-nio-ssh`。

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

- 22.03 的 `luci-rpc` 没有 `getDHCPLeases`，因此设备列表以 `/tmp/dhcp.leases` 为主，`getHostHints` 补全；代码已同时兼容 23.05 的返回结构。
- `rc.list` 输出结构在不同 LuCI 版本略有差异，解析做了两种形态兼容；若为空会在服务页给出提示。
- x86 温度路径不统一：`thermal_zone` 与 `hwmon`（coretemp）都尝试，读不到显示 `—` 且不影响其他指标。
- 默认地址按 iStoreOS 习惯预设为 `192.168.100.1`，可在配置页改任意 LAN IP 或域名。

## 7. 已知限制 / 下一步

1. **写操作有限**：当前原生仅支持服务启停、释放缓存、重启；UCI 修改（改 Wi-Fi、改端口转发）规划为后续版本，需配 diff + 回滚。
2. **流量口径**：多拨 / 多 WAN 或 PPPoE 重连瞬间会出现一次归零跳变，属正常现象。
3. **无线客户端**：22.03 的 `getWirelessDevices` 字段不稳定，暂未做原生无线页，可在 LuCI 网页查看。
4. **自签续期**：TrollStore 之外的方式依赖证书有效期；免费 Apple ID 7 天需重签，建议在设置页显示证书到期提示（规划中）。
5. **CI**：未签名构建仅产出 arm64 包，不包含真机调试用 entitlement；若将来要上 TestFlight，需要在 `project.yml` 中配置 Team 与签名。
