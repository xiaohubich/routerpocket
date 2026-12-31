# RouterPocket（路由口袋）

在 iPhone 上管理家里 OpenWrt / iStoreOS 软路由的原生 App。SwiftUI 编写，通过 SSH 隧道或 VPN 连到家里内网后，用 `rpcd` 的 `/ubus` JSON-RPC 接口读取状态、管理设备与服务。**不需要 Mac 也能出包**：代码推到 GitHub 后由 Actions 的 macOS runner 编译未签名 IPA，再用你自己的证书或 TrollStore 自签安装。

> 当前适配目标：**iStoreOS 22.03.7（x86，baytrail 平台，内核 5.10.221）**，兼容 OpenWrt 21.02+。

## 功能

| 页面 | 能力 | 依赖 |
| --- | --- | --- |
| 概览 | CPU 使用率（/proc/stat 计数差分）、内存使用率、三分钟负载、CPU 温度、实时上下行流量 + 迷你曲线、运行时长、固件版本；含“释放缓存”“重启路由”快捷操作 | 路由助手 `stats` / `drop_caches`（回退 `file.read`）、`system info`、`luci-rpc getNetworkDevices` |
| 设备 | 读取 DHCP 租约 + 主机表，展示主机名 / IP / MAC / 在线状态；**点任意设备可自定义备注名**（如“客厅电视”，按 MAC 本地保存），支持按备注 / 主机名 / IP / MAC 搜索 | `luci-rpc getDHCPLeases` / `getHostHints`（回退 `/tmp/dhcp.leases`） |
| 服务 | 列出 `/etc/init.d` 服务及运行、自启状态，可启动 / 停止 / 重启 / 开关自启（带二次确认）；读取失败时在页面显示原因与重试 | 路由助手 `services`（回退 `rc.list`，25 秒超时）、`rc.init` |
| 终端 | 文件浏览器（默认 `/etc/config`），只读查看配置文件（权限不足时由路由助手 `read` 代读）；右上角打开内嵌 LuCI 网页（尝试自动登录，可进 ttyd 终端） | `file` ubus 对象、路由助手 `read`、`luci` 网页 |
| 设置 | 多路由器配置、HTTPS 与自签证书开关、路由助手状态与安装命令、面容 ID / 触控 ID 解锁、断开连接 | Keychain、LocalAuthentication |

## 为什么需要“路由助手”

OpenWrt 22.03（含 iStoreOS 22.03.7）的 `rpcd` 对 `file` 插件采用**路径级 ACL 白名单**：

- `file.read` 只允许读取 ACL 里列出的路径，`/proc/stat`、`/sys/class/thermal/*`、`/etc/config/*`、`/tmp/dhcp.leases` 默认都**不在**白名单 → 表现就是 **CPU 使用率一直是 0%**、温度读不到、配置文件打不开；
- `file.exec` 只允许 ACL 里写死的命令（如 `/sbin/reboot`、`/bin/umount`），`/bin/sh -c "echo 3 > /proc/sys/vm/drop_caches"` 不在其中 → 表现就是点 **释放缓存 / 部分操作提示「权限不足或认证失败」（ubus 错误 6）**。

`/ubus` 的 HTTP 入口会自动把会话 ID 注入参数，所以即使用 root 登录也绕不过这份白名单。解决办法是在路由器上安装一个几十行的 rpcd 小脚本（`/usr/libexec/rpcd/routerpocket`），它以 root 身份运行，只提供四个方法：

| 方法 | 作用 |
| --- | --- |
| `stats` | 返回 `/proc/stat` 第一行计数 + thermal_zone / hwmon 温度读数（App 每 3 秒差分算 CPU%） |
| `drop_caches` | `sync` 后写入 `3 > /proc/sys/vm/drop_caches` |
| `read` | 读取文本文件（≤128 KB，JSON 转义；供配置文件查看回退） |
| `services` | 一次扫描 `/etc/init.d`、`/etc/rc.d` 与 procd 服务表，返回全部服务的运行 / 自启状态（原生 `rc.list` 会逐个脚本 fork，iStoreOS 上常超过 8 秒导致超时） |

脚本由 rpcd 作为普通插件加载（脚本类方法不走 `file` 的路径白名单），同时附带一个 ACL 声明文件便于审计。**安装一次即可，重启/升级保留**（升级固件若清空 `/usr/libexec` 需重装）。App 在「设置 → 路由助手」里提供复制命令和“重新检测”。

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

### 2. 安装路由助手（一次性，必须）

在路由器的 SSH 或 LuCI「系统 → 终端」里完整粘贴执行下面这段命令（App 内「设置 → 路由助手 → 查看安装命令」也能一键复制）：

```sh
cat > /usr/libexec/rpcd/routerpocket <<'RPEOF'
#!/bin/sh
# RouterPocket helper for rpcd: stats / drop_caches / read / services

rp_read_stats() {
    cpu=""
    while IFS= read -r line; do
        case "$line" in
        "cpu "*)
            cpu=$(printf '%s\n' "$line" | awk '{n = (NF < 9 ? NF : 9); for (i = 2; i <= n; i++) printf "%s%s", $i, (i < n ? " " : "")}')
            break
            ;;
        esac
    done < /proc/stat
    temps=""
    for f in /sys/class/thermal/thermal_zone0/temp /sys/class/thermal/thermal_zone1/temp /sys/class/thermal/thermal_zone2/temp /sys/class/hwmon/hwmon0/temp1_input /sys/class/hwmon/hwmon1/temp1_input /sys/class/hwmon/hwmon2/temp1_input; do
        [ -r "$f" ] || continue
        v=$(tr -dc '0-9' < "$f" 2>/dev/null)
        [ -n "$v" ] || continue
        temps="${temps:+$temps,}$v"
    done
    printf '{"cpu":"%s","temps":[%s]}\n' "$cpu" "$temps"
}

rp_drop_caches() {
    sync
    if echo 3 > /proc/sys/vm/drop_caches 2>/dev/null; then
        echo '{"ok":true}'
    else
        echo '{"error":"写入 /proc/sys/vm/drop_caches 失败"}'
    fi
}

rp_read_file() {
    args=$(cat)
    path=$(printf '%s' "$args" | sed -n 's/.*"path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    case "$path" in
        /*) ;;
        *) echo '{"error":"invalid path"}'; return 0 ;;
    esac
    [ -f "$path" ] || { echo '{"error":"not a regular file"}'; return 0; }
    data=$(head -c 131072 "$path" 2>/dev/null | awk '
        BEGIN { ORS = ""; BS = sprintf("%c", 92) }
        {
            n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (c == BS) printf "%s%s", BS, BS
                else if (c == "\"") printf "%s\"", BS
                else if (c == "\t") printf "%st", BS
                else printf "%s", c
            }
            printf "%sn", BS
        }')
    printf '{"data":"%s"}\n' "$data"
}

rp_services() {
    initlist=""
    for f in /etc/init.d/*; do
        [ -f "$f" ] || continue
        initlist="$initlist ${f##*/}"
    done
    rcdlist=""
    for f in /etc/rc.d/S??*; do
        [ -x "$f" ] || continue
        rcdlist="$rcdlist ${f##*/}"
    done
    ubus call service list 2>/dev/null | awk -v initlist="$initlist" -v rcdlist="$rcdlist" '
    {
        text = text $0 "\n"
    }
    END {
        cnt = split(rcdlist, rcarr, " ")
        for (i = 1; i <= cnt; i++) {
            nm = rcarr[i]
            if (nm ~ /^S[0-9][0-9]/)
                enabled[substr(nm, 4)] = 1
        }
        n = length(text)
        depth = 0
        svc = ""
        pending = ""
        i = 1
        while (i <= n) {
            c = substr(text, i, 1)
            if (c == "\"") {
                j = i + 1
                s = ""
                while (j <= n) {
                    ch = substr(text, j, 1)
                    if (ch == "\\") {
                        s = s substr(text, j, 2)
                        j += 2
                        continue
                    }
                    if (ch == "\"")
                        break
                    s = s ch
                    j++
                }
                i = j + 1
                k = i
                while (k <= n && index(" \t\r\n", substr(text, k, 1)) > 0)
                    k++
                if (k <= n && substr(text, k, 1) == ":") {
                    k++
                    while (k <= n && index(" \t\r\n", substr(text, k, 1)) > 0)
                        k++
                    if (substr(text, k, 1) == "{") {
                        pending = s
                    } else if (s == "running" && depth == 4 && objkey[3] == "instances" && svc != "" && substr(text, k, 4) == "true") {
                        running[svc] = 1
                    }
                    i = k
                    continue
                }
                continue
            }
            if (c == "{") {
                depth++
                objkey[depth] = pending
                if (depth == 2)
                    svc = pending
                pending = ""
                i++
                continue
            }
            if (c == "}") {
                objkey[depth] = ""
                depth--
                if (depth <= 1)
                    svc = ""
                i++
                continue
            }
            i++
        }
        out = ""
        cnt = split(initlist, names, " ")
        for (i = 1; i <= cnt; i++) {
            nm = names[i]
            if (nm == "")
                continue
            r = (nm in running) ? "true" : "false"
            e = (nm in enabled) ? "true" : "false"
            out = out (out == "" ? "" : ",") "\"" nm "\":{\"running\":" r ",\"enabled\":" e "}"
        }
        printf "{\"services\":{%s}}\n", out
    }'
}

case "$1" in
list)
    echo '{"stats":{},"drop_caches":{},"read":{"path":"String"},"services":{}}'
    ;;
call)
    case "$2" in
    stats) rp_read_stats ;;
    drop_caches) rp_drop_caches ;;
    read) rp_read_file ;;
    services) rp_services ;;
    *) echo '{}' ;;
    esac
    ;;
*)
    echo '{}'
    ;;
esac
RPEOF
chmod 755 /usr/libexec/rpcd/routerpocket
cat > /usr/share/rpcd/acl.d/routerpocket.json <<'JSONEOF'
{
    "routerpocket": {
        "description": "RouterPocket helper (stats, drop_caches, read, services)",
        "read": { "ubus": { "routerpocket": [ "stats", "read", "services" ] } },
        "write": { "ubus": { "routerpocket": [ "drop_caches" ] } }
    }
}
JSONEOF
/etc/init.d/rpcd restart
echo "RouterPocket helper installed"
```

看到 `RouterPocket helper installed` 即完成；随后在 App「设置 → 路由助手」点「重新检测」，或在首页下拉刷新。验证命令：`ubus call routerpocket stats`、`ubus call routerpocket drop_caches`、`ubus call routerpocket services`。

卸载：删除 `/usr/libexec/rpcd/routerpocket` 与 `/usr/share/rpcd/acl.d/routerpocket.json` 后执行 `/etc/init.d/rpcd restart`。

> 说明：App 同时保留了旧通道（直接 `file.read /proc/stat`、`file.exec /bin/sh`），对 ACL 放宽过的固件/旧版 OpenWrt 不装助手也能用；安装助手后自动优先走 `routerpocket.*`。

### 3. 在 Windows 上编译出 IPA

> **本次已构建完成**：产物在工作区 `dist/RouterPocket-unsigned.ipa`（另存 `dist/RouterPocket-unsigned-0.3.0.ipa`；v0.3.0 build 3，arm64，iOS 16.0+，无签名）。对应 GitHub Actions run `52972983619`（私有仓库 `xiaohubich/routerpocket`，提交 `3dad6bf`）。如需重新构建，按下面步骤即可。

> **从 v0.2.0 升级**：服务列表改由路由助手 `services` 读取，旧版助手没有该方法，请重新执行第 2 节的安装命令（命令已更新，可直接复制覆盖）；设备备注名保存在本机，升级后保留。

1. 把整个仓库推到你自己的 GitHub 私有仓库（`git init && git add . && git commit -m "init" && git push`）。
2. 打开仓库的 **Actions → Build unsigned IPA → Run workflow**。
3. 等待约 3～5 分钟，在对应运行记录的 **Artifacts** 里下载 `RouterPocket-unsigned-ipa`，解压得到 `RouterPocket-unsigned.ipa`。

`.github/workflows/build-ipa.yml` 做的事情：安装 XcodeGen → 用 `RouterPocket/project.yml` 生成 `.xcodeproj` → `xcodebuild` 以 `CODE_SIGNING_ALLOWED=NO` 编出 arm64 `.app` → 打包成 `Payload/RouterPocket.app` 的 IPA。

### 4. 安装到 iPhone（三选一）

**A. TrollStore（你有持久化签名环境时最省事）**

把 `RouterPocket-unsigned.ipa` 传到手机（AirDrop / 文件 App / 局域网 HTTP 服务都可以），用 TrollStore 打开并安装即可，TrollStore 会在设备上完成签名。支持的系统版本以你机器上的实际环境为准。

**B. 已有 `.p12` 证书 + 描述文件**

- Windows 用 Sideloadly：选 IPA → Apple ID 栏留空，改用「Advanced → 导入证书 / provisioning profile」→ Start。
- macOS 用 Xcode：`xcodegen generate` 打开工程，在 Signing & Capabilities 里选你的 Team，连真机 Run，或用 `xcodebuild -exportArchive` 导出。
- 注意描述文件的 **Bundle ID 必须与 `com.routerpocket.app` 一致**，不一致时改 `RouterPocket/project.yml` 里的 `PRODUCT_BUNDLE_IDENTIFIER` 重新构建。

**C. 直接给 Sideloadly 填 Apple ID（免费账号）**

把 IPA 拖进 Sideloadly，输入 Apple ID 和密码让工具自动签名，免费账号 7 天后需要在同一台电脑上重签。

### 5. 首次配置

1. iPhone 连上家庭 Wi-Fi，或先打开 WireGuard / Tailscale 连回内网。
2. 打开「路由口袋」→ 右上角 `+`，地址填 `192.168.100.1`（iStoreOS 默认）或你改过的 LAN IP，用户名 `root`，密码为路由器登录密码。
3. 先点「测试连接」，提示 `连接成功，/ubus 登录正常` 再保存。
4. 回到首页即可看到 CPU、内存、温度、流量；「终端」页右上角地球图标可进 LuCI 网页。
5. 如果 CPU 卡片显示 `— / 需安装路由助手`，按第 2 步安装助手后在「设置 → 路由助手」点「重新检测」。

## 项目结构

```
RouterPocket/
├─ project.yml                     # XcodeGen 工程描述
├─ Info.plist                      # 入口、中文名、ATS 等
└─ Sources/
   ├─ App/                         # RouterPocketApp、AppStore
   ├─ Models/Models.swift          # 路由配置、快照、设备、服务、文件
   ├─ Networking/                  # UbusClient（JSON-RPC + 自签证书 + 自动重登）、KeychainStore、RouterHelper（助手安装命令）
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
| 登录时提示 `权限不足或认证失败` | 密码错误；或 root 未设密码（先在路由器上 `passwd`）；App 会在会话过期（后台超过 5 分钟、rpcd 重启）时自动重新登录 |
| CPU 使用率一直 `0%` / 显示 `— 需安装路由助手` | 22.03 的 ACL 禁止读 `/proc/stat`：按第 2 步安装路由助手后点「重新检测」；旧固件不装助手时会退回 `file.read` 采样 |
| 点「释放缓存」提示 `权限不足或认证失败` 或引导安装助手 | 22.03 的 `file.exec` 只允许白名单命令，`/bin/sh` 被拒（ubus 错误 6）：按第 2 步安装路由助手后即可直接释放 |
| 温度显示 `—` | 平台没有 thermal_zone / hwmon 传感器（虚拟化或部分软路由），或尚未安装路由助手 |
| 终端里打开配置文件提示需要安装助手 | `file.read` 被路径 ACL 限制，助手 `read` 方法会代读；安装后自动生效 |
| 服务列表为空 / 未能读取服务列表 | 原生 `rc.list` 在 iStoreOS 上会逐个脚本 fork 执行 `running`，常超过 8 秒而超时（v0.2.0 的 8 秒超时即此原因）。v0.3.0 起改由路由助手 `services` 读取（几十毫秒）；旧版助手没有该方法，重新执行第 2 节安装命令并重启 rpcd 即可，页面会显示具体失败原因并可点「重新读取」 |
| 流量不动 | `luci-rpc getNetworkDevices` 无统计字段且 `/proc/net/dev` 读取失败；安装路由助手后可改走助手读取 |
| 设备全显示“未知设备” | 路由器没给出主机名（常见于手机、智能家居）；在设备页点该设备设置备注名即可，备注按 MAC 保存在手机本地，可随时修改或清除 |
| 网页版 LuCI 没有自动登录 | LuCI 登录 Cookie 名随版本变化，退化为在网页里手输一次 |

## 后续可加

- 修改 UCI 配置与文件写入（带 diff 与备份）
- 通过 `file exec` 的 `iwinfo` / `nft list ruleset` 展示无线客户端与防火墙
- 快捷指令 / 小组件：到家自动刷新、异常告警
- 密码管理器自动填充（`textContentType(.password)` 已预留）
- 局域网 Bonjour 发现 `_ubus._tcp`（需 `uhttpd` 广播）

## 许可

个人自用项目，无担保。修改自签安装的 Bundle ID 与证书请遵循你自己的账号授权。
