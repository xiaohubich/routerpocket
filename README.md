# RouterPocket（路由口袋）

在 iPhone 上管理家里 OpenWrt / iStoreOS 软路由的原生 App。SwiftUI 编写，通过 SSH 隧道或 VPN 连到家里内网后，用 `rpcd` 的 `/ubus` JSON-RPC 接口读取状态、管理设备与服务。**不需要 Mac 也能出包**：代码推到 GitHub 后由 Actions 的 macOS runner 编译未签名 IPA，再用你自己的证书或 TrollStore 自签安装。

> 当前适配目标：**iStoreOS 22.03.7（x86，baytrail 平台，内核 5.10.221）**，兼容 OpenWrt 21.02+。

## 功能

| 页面 | 能力 | 依赖 |
| --- | --- | --- |
| 概览 | CPU 使用率（/proc/stat 计数差分）、内存使用率、三分钟负载、CPU 温度、实时上下行流量 + 迷你曲线、运行时长、固件版本；含“释放缓存”“重启路由”快捷操作 | 路由助手 `stats` / `drop_caches`（回退 `file.read`）、`system info`、`luci-rpc getNetworkDevices` |
| 设备 | 读取 DHCP 租约 + 主机表，展示主机名 / IP / MAC / 在线状态；**点任意设备可自定义备注名**（如“客厅电视”，按 MAC 本地保存），支持按备注 / 主机名 / IP / MAC 搜索 | `luci-rpc getDHCPLeases` / `getHostHints`（回退 `/tmp/dhcp.leases`） |
| 服务 | 列出 `/etc/init.d` 服务及运行、自启状态，可启动 / 停止 / 重启 / 开关自启（带二次确认）；读取失败时在页面显示原因与重试 | 路由助手 `services`（回退 `rc.list`，25 秒超时）、`rc.init` |
| 流量明细 | 从概览页「实时流量」卡片进入：顶部显示上下行实时速率 + 双线迷你曲线（每 2 秒采样）；**接口流量**（各网口 / 网桥 / 无线 / VPN 的实时速率、累计收发、速率与连接状态）；**设备流量排行**（按当前速率排序，显示每个设备的上下行速率、活跃连接数、累计流量）；**活跃连接**（协议、本机 → 远端、状态、连接字节数，可看总共多少条连接 / conntrack 上限） | 路由助手 `traffic_detail`（`/proc/net/dev`、`/proc/net/nf_conntrack`、`/proc/net/arp`，并自动打开 `nf_conntrack_acct`） |
| 桌面小组件 | **实时网速**：桌面小 / 中号小组件与锁屏矩形小组件，显示下载 / 上传速率、下载迷你曲线、路由器名称与更新时间。两种取数方式：① App Group 可用（付费证书 / TrollStore）时直接读 App 在前台每 3 秒写入的快照，约 8 秒刷新一次；② App Group 不可用（免费 Apple ID 自签会被剥离权限）时，在「设置 → 桌面小组件」复制配置码，长按小组件 → 编辑小组件粘贴后，小组件**自己登录路由器**读网卡计数并差分出速率（首次采样隔 1.2 秒连读两次，之后按更新间隔取数；App 在前台时也会触发刷新） | WidgetKit（`RouterPocketWidget` 扩展，`AppIntentConfiguration` 配置码参数）、App Group `group.com.routerpocket.app`（可选）、`luci-rpc getNetworkDevices` |
| 文件 | **类 NAS 文件管理**：存储位置标签（根目录 + 各挂载盘及剩余空间）、面包屑路径、按名称 / 大小 / 时间排序、隐藏文件开关、当前目录筛选；新建文件夹、重命名、删除（带确认）、**从“文件”App 上传**（多选、进度、可取消）、**下载 / 分享到本机**；文本文件可预览并**在线编辑保存**，图片可预览，视频 / 音频 / 压缩包 / 二进制显示信息并可下载分享；右上角地球图标打开内嵌 LuCI 网页（尝试自动登录，可进 ttyd 终端） | 路由助手 `fs_mounts` / `fs_list` / `fs_read` / `fs_write` / `fs_mkdir` / `fs_rename` / `fs_delete`、`luci` 网页 |
| 设置 | 多路由器配置、HTTPS 与自签证书开关、路由助手状态与安装命令（含文件管理是否就绪）、面容 ID / 触控 ID 解锁、断开连接 | Keychain、LocalAuthentication |

## 为什么需要“路由助手”

OpenWrt 22.03（含 iStoreOS 22.03.7）的 `rpcd` 对 `file` 插件采用**路径级 ACL 白名单**：

- `file.read` 只允许读取 ACL 里列出的路径，`/proc/stat`、`/sys/class/thermal/*`、`/etc/config/*`、`/tmp/dhcp.leases` 默认都**不在**白名单 → 表现就是 **CPU 使用率一直是 0%**、温度读不到、配置文件打不开；
- `file.exec` 只允许 ACL 里写死的命令（如 `/sbin/reboot`、`/bin/umount`），`/bin/sh -c "echo 3 > /proc/sys/vm/drop_caches"` 不在其中 → 表现就是点 **释放缓存 / 部分操作提示「权限不足或认证失败」（ubus 错误 6）**。

`/ubus` 的 HTTP 入口会自动把会话 ID 注入参数，所以即使用 root 登录也绕不过这份白名单。解决办法是在路由器上安装一个 rpcd 脚本（`/usr/libexec/rpcd/routerpocket`），它以 root 身份运行，提供下列方法：

| 方法 | 作用 |
| --- | --- |
| `stats` | 返回 `/proc/stat` 第一行计数 + thermal_zone / hwmon 温度读数（App 每 3 秒差分算 CPU%） |
| `drop_caches` | `sync` 后写入 `3 > /proc/sys/vm/drop_caches` |
| `read` | 读取文本文件（≤128 KB，JSON 转义；供配置文件查看回退） |
| `services` | 一次扫描 `/etc/init.d`、`/etc/rc.d` 与 procd 服务表，返回全部服务的运行 / 自启状态（原生 `rc.list` 会逐个脚本 fork，iStoreOS 上常超过 8 秒导致超时） |
| `traffic_detail` | 一次读取 `/proc/net/dev`、`/proc/net/nf_conntrack`（最多返回 300 条，优先有流量的）、`/proc/net/arp`，返回各接口累计计数、活跃连接（含双向字节）与 IP→MAC；若 `nf_conntrack_acct` 关闭会打开它（只对新连接生效） |
| `fs_mounts` | 解析 `df -kP`，返回根目录与各挂载盘（如 `sata1_4`）的容量 / 已用 / 可用 |
| `fs_list` | 一次 `ls -lanA` 解析目录项：名称、类型（文件夹 / 文件 / 链接）、大小、修改时间；附带 `max_read` 告知 App 单次读取上限 |
| `fs_read` | 按偏移分块读取（单次上限 384 KB，返回十六进制；App 每块 256 KB、最多 4 路并行），二进制安全，用于预览 / 下载 / 分享 |
| `fs_write` | 分块写入到 `<path>.rp-upload`，全部成功后原子替换目标文件；`abort` 可清理残留 |
| `fs_mkdir` / `fs_rename` / `fs_delete` | 新建文件夹、重命名、递归删除；拒绝操作根级系统目录、挂载点与含 `..` 的路径 |

脚本由 rpcd 作为普通插件加载（脚本类方法不走 `file` 的路径白名单），同时附带一个 ACL 声明文件便于审计。**安装一次即可，重启/升级保留**（升级固件若清空 `/usr/libexec` 需重装）。App 在「设置 → 路由助手」里提供复制命令和“重新检测”。**文件管理需要 v0.4.0 起的新版助手**（带 `fs_*` 方法）；从旧版升级时重新复制执行一次安装命令即可，脚本会整体覆盖旧文件并重启 rpcd。**v0.5.0 起 `fs_read` 单次上限由 64 KB 提升到 384 KB**以加快浏览、打开图片和下载：App 会按助手声明的 `max_read` 自动兼容旧版 0.4.0 助手（仍可用，只是按 64 KB 读取、慢一些），重新执行一次安装命令即可提速。分享面板由 UIKit 直接弹出（不再嵌套 SwiftUI sheet），修复了 v0.4.0 点击“分享 / 保存到本机”出现空白页的问题。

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
# RouterPocket helper for rpcd:
#   stats / drop_caches / read / services / traffic_detail
#   fs_mounts / fs_list / fs_read / fs_write / fs_mkdir / fs_rename / fs_delete
export LC_ALL=C

rp_param() {
    printf '%s' "$args" | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}

rp_num() {
    printf '%s' "$args" | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1
}

rp_hex_data() {
    printf '%s' "$args" | sed -n 's/.*"data"[[:space:]]*:[[:space:]]*"\([0-9a-fA-F]*\)".*/\1/p' | head -n 1
}

# 路径一律以十六进制 UTF-8 传输（参数名 <name>_hex），避免 JSON 转义与 Shell 引号问题
rp_path_param() {
    h=$(printf '%s' "$args" | sed -n 's/.*"'"$1"'_hex"[[:space:]]*:[[:space:]]*"\([0-9a-fA-F]*\)".*/\1/p' | head -n 1)
    [ -n "$h" ] || return 0
    printf '%s' "$h" | rp_hex_decode
}

rp_hex_decode() {
    LC_ALL=C awk 'BEGIN { h = "0123456789ABCDEF" }
    {
        s = toupper($0)
        n = length(s)
        for (i = 1; i + 1 <= n; i += 2) {
            a = index(h, substr(s, i, 1)) - 1
            b = index(h, substr(s, i + 1, 1)) - 1
            if (a < 0 || b < 0) continue
            printf "%c", a * 16 + b
        }
    }'
}

rp_valid_path() {
    case "$1" in
    /*) ;;
    *) return 1 ;;
    esac
    case "$1" in
    *"/../"*|*"/.."|*"/./"*|*"/.") return 1 ;;
    esac
    [ "$1" != "/" ] || return 1
    return 0
}

rp_is_mountpoint() {
    LC_ALL=C awk -v p="$1" '$2 == p { f = 1 } END { exit(f ? 0 : 1) }' /proc/mounts 2>/dev/null
}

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
    path=$(rp_param path)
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

rp_fs_mounts() {
    out=$(LC_ALL=C df -kP 2>/dev/null)
    if [ -z "$out" ]; then
        out=$(LC_ALL=C df -k 2>/dev/null)
    fi
    printf '%s\n' "$out" | LC_ALL=C awk '
    BEGIN { first = 1; n = 0; printf "{\"mounts\":[" }
    {
        if (first) { first = 0; next }
        if (NF < 6) next
        fs = $1
        total = $2 + 0
        used = $3 + 0
        avail = $4 + 0
        mnt = $6
        if (fs ~ /^(tmpfs|devtmpfs|proc|sysfs|cgroup|cgroup2|none|mqueue|debugfs|tracefs|securityfs|pstore|bpf|hugetlbfs|configfs|fusectl|devpts|ramfs|rootfs)$/) next
        if (mnt ~ /^\/(proc|sys|dev|tmp|rom)(\/|$)/) next
        if (total <= 0) next
        if (seen[mnt]++) next
        gsub(/\\/, "\\\\", fs); gsub(/"/, "\\\"", fs)
        gsub(/\\/, "\\\\", mnt); gsub(/"/, "\\\"", mnt)
        printf "%s{\"fs\":\"%s\",\"mount\":\"%s\",\"total\":%.0f,\"used\":%.0f,\"avail\":%.0f}", (n++ ? "," : ""), fs, mnt, total * 1024, used * 1024, avail * 1024
    }
    END { printf "]}\n" }'
}

rp_fs_list() {
    args=$(cat)
    path=$(rp_path_param path)
    case "$path" in
        /*) ;;
        *) echo '{"error":"invalid path"}'; return 0 ;;
    esac
    if [ ! -d "$path" ]; then
        if [ -e "$path" ]; then echo '{"error":"not a directory"}'; else echo '{"error":"not found"}'; fi
        return 0
    fi
    tz=$(date +%z)
    cury=$(date +%Y)
    curm=$(date +%m)
    LC_ALL=C ls -lanA "$path" 2>/dev/null | LC_ALL=C awk -v tz="$tz" -v cury="$cury" -v curm="$curm" '
    BEGIN {
        mons = "JanFebMarAprMayJunJulAugSepOctNovDec"
        sign = (substr(tz, 1, 1) == "-") ? -1 : 1
        tzoff = sign * ((substr(tz, 2, 2) + 0) * 3600 + (substr(tz, 4, 2) + 0) * 60)
        first = 1
        # max_read: fs_read 单次最多返回的原始字节数（App 据此决定分块大小，兼容旧版助手）
        printf "{\"max_read\":393216,\"entries\":["
    }
    {
        line = $0
        if (match(line, /^[^ ]+ +[0-9]+ +[0-9]+ +[0-9]+ +[0-9]+ +[A-Za-z]+ +[0-9]+ +[0-9][0-9:]* +/)) {
            pre = substr(line, 1, RLENGTH)
            name = substr(line, RLENGTH + 1)
            gsub(/  +/, " ", pre); sub(/^ +/, "", pre); sub(/ +$/, "", pre)
            nf = split(pre, a, " ")
            size = a[5] + 0
            mon = a[6]; day = a[7] + 0; tim = a[8]
        } else if (match(line, /^[^ ]+ +[0-9]+ +[0-9]+ +[0-9]+ +[0-9]+, +[0-9]+ +[A-Za-z]+ +[0-9]+ +[0-9][0-9:]* +/)) {
            pre = substr(line, 1, RLENGTH)
            name = substr(line, RLENGTH + 1)
            gsub(/  +/, " ", pre); sub(/^ +/, "", pre); sub(/ +$/, "", pre)
            nf = split(pre, a, " ")
            size = 0
            mon = a[7]; day = a[8] + 0; tim = a[9]
        } else {
            next
        }
        perm = substr(a[1], 1, 1)
        type = "other"
        if (perm == "d") type = "dir"
        else if (perm == "-") type = "file"
        else if (perm == "l") type = "link"
        target = ""
        if (type == "link") {
            ti = index(name, " -> ")
            if (ti > 0) { target = substr(name, ti + 4); name = substr(name, 1, ti - 1) }
        }
        if (name == "" || name == "." || name == "..") next
        mi = (index(mons, mon) + 2) / 3
        mtime = 0
        if (mi >= 1 && mi <= 12 && mi == int(mi)) {
            if (index(tim, ":") > 0) {
                yr = cury + 0
                if (mi > curm + 0) yr--
                split(tim, hm, ":")
                hh = hm[1] + 0; mm = hm[2] + 0
            } else {
                yr = tim + 0
                hh = 0; mm = 0
            }
            if (yr > 1970) mtime = days_from_civil(yr, mi, day) * 86400 + hh * 3600 + mm * 60 - tzoff
        }
        name = esc(name)
        printf "%s{\"name\":\"%s\",\"type\":\"%s\",\"size\":%.0f,\"mtime\":%.0f", (first ? "" : ","), name, type, size, mtime
        if (target != "") printf ",\"target\":\"%s\"", esc(target)
        printf "}"
        first = 0
    }
    END { printf "]}\n" }
    function esc(s,   out, i, n, c, BS) {
        BS = sprintf("%c", 92)
        out = ""
        n = length(s)
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == BS) out = out BS BS
            else if (c == "\"") out = out BS "\""
            else if (c == "\t") out = out BS "t"
            else out = out c
        }
        return out
    }
    function days_from_civil(y, m, d,   era, yoe, doy, doe) {
        if (m <= 2) { y -= 1; m += 12 }
        era = int(y / 400)
        yoe = y - era * 400
        doy = int((153 * (m - 3) + 2) / 5) + d - 1
        doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
        return era * 146097 + doe - 719468
    }'
}

rp_fs_read() {
    args=$(cat)
    path=$(rp_path_param path)
    off=$(rp_num offset)
    len=$(rp_num length)
    case "$path" in
        /*) ;;
        *) echo '{"error":"invalid path"}'; return 0 ;;
    esac
    [ -n "$off" ] || off=0
    [ -n "$len" ] || len=262144
    # 响应是 JSON + 十六进制（2 倍体积），受 ubus 1 MB 消息上限约束：384 KB → 768 KB 十六进制
    [ "$len" -gt 393216 ] && len=393216
    [ "$len" -lt 1 ] && len=1
    if [ -d "$path" ]; then echo '{"error":"is a directory"}'; return 0; fi
    [ -f "$path" ] || { echo '{"error":"not found"}'; return 0; }
    if ! command -v hexdump >/dev/null 2>&1; then echo '{"error":"hexdump missing"}'; return 0; fi
    hex=$(hexdump -v -s "$off" -n "$len" -e '1/1 "%02x"' "$path" 2>/dev/null | tr -d ' \t\r\n')
    printf '{"hex":"%s","length":%s}\n' "$hex" "$(( ${#hex} / 2 ))"
}

rp_fs_write() {
    args=$(cat)
    path=$(rp_path_param path)
    mode=$(rp_param mode)
    rp_valid_path "$path" || { echo '{"error":"invalid path"}'; return 0; }
    if [ -d "$path" ]; then echo '{"error":"is a directory"}'; return 0; fi
    tmp="$path.rp-upload"
    case "$mode" in
    start)
        hex=$(rp_hex_data)
        dir=${path%/*}
        [ -n "$dir" ] || dir=/
        if [ ! -d "$dir" ]; then echo '{"error":"parent not found"}'; return 0; fi
        if printf '%s' "$hex" | rp_hex_decode > "$tmp" 2>/dev/null; then
            echo '{"ok":true}'
        else
            rm -f "$tmp"
            echo '{"error":"write failed"}'
        fi
        ;;
    append)
        hex=$(rp_hex_data)
        if [ ! -f "$tmp" ]; then echo '{"error":"upload not started"}'; return 0; fi
        if printf '%s' "$hex" | rp_hex_decode >> "$tmp" 2>/dev/null; then
            echo '{"ok":true}'
        else
            echo '{"error":"write failed"}'
        fi
        ;;
    finish)
        if [ ! -f "$tmp" ]; then echo '{"error":"upload not started"}'; return 0; fi
        if mv -f "$tmp" "$path" 2>/dev/null; then
            echo '{"ok":true}'
        else
            rm -f "$tmp"
            echo '{"error":"write failed"}'
        fi
        ;;
    abort)
        rm -f "$tmp"
        echo '{"ok":true}'
        ;;
    *)
        echo '{"error":"invalid mode"}'
        ;;
    esac
}

rp_fs_mkdir() {
    args=$(cat)
    path=$(rp_path_param path)
    rp_valid_path "$path" || { echo '{"error":"invalid path"}'; return 0; }
    if [ -e "$path" ]; then echo '{"error":"already exists"}'; return 0; fi
    if mkdir "$path" 2>/dev/null; then echo '{"ok":true}'; else echo '{"error":"mkdir failed"}'; fi
}

rp_fs_rename() {
    args=$(cat)
    from=$(rp_path_param from)
    to=$(rp_path_param to)
    rp_valid_path "$from" || { echo '{"error":"invalid path"}'; return 0; }
    rp_valid_path "$to" || { echo '{"error":"invalid path"}'; return 0; }
    [ -e "$from" ] || [ -L "$from" ] || { echo '{"error":"not found"}'; return 0; }
    case "$from" in
        /*/*) ;;
        *) echo '{"error":"protected"}'; return 0 ;;
    esac
    if rp_is_mountpoint "$from"; then echo '{"error":"mount point"}'; return 0; fi
    if [ -e "$to" ] || [ -L "$to" ]; then echo '{"error":"already exists"}'; return 0; fi
    if mv "$from" "$to" 2>/dev/null; then echo '{"ok":true}'; else echo '{"error":"rename failed"}'; fi
}

rp_fs_delete() {
    args=$(cat)
    path=$(rp_path_param path)
    rp_valid_path "$path" || { echo '{"error":"invalid path"}'; return 0; }
    case "$path" in
        /*/*) ;;
        *) echo '{"error":"protected"}'; return 0 ;;
    esac
    if rp_is_mountpoint "$path"; then echo '{"error":"mount point"}'; return 0; fi
    [ -e "$path" ] || [ -L "$path" ] || { echo '{"error":"not found"}'; return 0; }
    if rm -rf "$path" 2>/dev/null; then echo '{"ok":true}'; else echo '{"error":"delete failed"}'; fi
}

rp_traffic_detail() {
    # 流量明细：/proc/net/dev 各接口累计计数 + /proc/net/nf_conntrack 活跃连接（最多返回 300 条，优先有流量的）
    ifjson=""
    ifsep=""
    while read -r ifname rx rxp tx txp; do
        [ -n "$ifname" ] || continue
        case "$ifname" in *[!A-Za-z0-9_.-]*) continue ;; esac
        up=$(cat "/sys/class/net/$ifname/operstate" 2>/dev/null)
        [ -n "$up" ] || up="unknown"
        speed=$(cat "/sys/class/net/$ifname/speed" 2>/dev/null)
        case "$speed" in ''|*[!0-9]*) speed=0 ;; esac
        wireless=false
        if [ -d "/sys/class/net/$ifname/wireless" ] || [ -d "/sys/class/net/$ifname/phy80211" ]; then wireless=true; fi
        ifjson="$ifjson$ifsep{\"name\":\"$ifname\",\"rx\":$rx,\"tx\":$tx,\"rx_packets\":$rxp,\"tx_packets\":$txp,\"up\":\"$up\",\"speed\":$speed,\"wireless\":$wireless}"
        ifsep=","
    done <<EOF
$(LC_ALL=C awk 'NR > 2 { n=$1; sub(/:$/, "", n); if (n == "lo") next; printf "%s %s %s %s %s\n", n, $2, $3, $10, $11 }' /proc/net/dev 2>/dev/null)
EOF
    # 连接字节计数开关（只对之后新建的连接生效；内核不支持时忽略）
    acct=false
    acctfile=/proc/sys/net/netfilter/nf_conntrack_acct
    if [ -r "$acctfile" ]; then
        v=$(cat "$acctfile" 2>/dev/null)
        if [ "$v" = "0" ]; then echo 1 > "$acctfile" 2>/dev/null; v=$(cat "$acctfile" 2>/dev/null); fi
        [ "$v" = "1" ] && acct=true
    fi
    ccount=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
    case "$ccount" in ''|*[!0-9]*) ccount=0 ;; esac
    cmax=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
    case "$cmax" in ''|*[!0-9]*) cmax=0 ;; esac
    ct="[]"
    ctavail=false
    if [ -r /proc/net/nf_conntrack ]; then
        ctavail=true
        ct=$(LC_ALL=C awk '
        BEGIN { n = 0; na = 0; nz = 0; outn = 0; printf "[" }
        {
            proto = $3
            state = ""
            if ($6 !~ /=/) state = $6
            ns = 0; nsp = 0; ndp = 0; npo = 0; nby = 0
            s1 = ""; d1 = ""; sp1 = 0; dp1 = 0; p1 = 0; b1 = 0
            p2 = 0; b2 = 0
            for (i = 1; i <= NF; i++) {
                t = $i
                eq = index(t, "=")
                if (eq == 0) continue
                k = substr(t, 1, eq - 1)
                v = substr(t, eq + 1)
                if (k == "src") { ns++; if (ns == 1) s1 = v }
                else if (k == "dst") { if (ns == 1) d1 = v; else if (ns == 2) { } }
                else if (k == "sport") { nsp++; if (nsp == 1) sp1 = v + 0 }
                else if (k == "dport") { ndp++; if (ndp == 1) dp1 = v + 0 }
                else if (k == "packets") { npo++; if (npo == 1) p1 = v + 0; else if (npo == 2) p2 = v + 0 }
                else if (k == "bytes") { nby++; if (nby == 1) b1 = v + 0; else if (nby == 2) b2 = v + 0 }
            }
            if (s1 == "" || d1 == "") next
            if (proto !~ /^[A-Za-z0-9_]+$/) proto = "other"
            if (state !~ /^[A-Za-z0-9_]+$/) state = ""
            n++
            out[n] = sprintf("{\"proto\":\"%s\",\"src\":\"%s\",\"dst\":\"%s\",\"sport\":%.0f,\"dport\":%.0f,\"state\":\"%s\",\"packets\":%.0f,\"bytes\":%.0f,\"rpackets\":%.0f,\"rbytes\":%.0f}", proto, s1, d1, sp1, dp1, state, p1, b1, p2, b2)
            if (b1 + b2 > 0) active[++na] = n; else idle[++nz] = n
        }
        END {
            for (i = 1; i <= na && outn < 300; i++) { printf "%s%s", (outn++ ? "," : ""), out[active[i]] }
            for (i = 1; i <= nz && outn < 300; i++) { printf "%s%s", (outn++ ? "," : ""), out[idle[i]] }
            printf "]"
        }' /proc/net/nf_conntrack 2>/dev/null)
    fi
    [ -n "$ct" ] || ct="[]"
    arp=$(LC_ALL=C awk 'NR > 1 && $3 != "0x0" && $4 != "00:00:00:00:00:00" { printf "%s{\"ip\":\"%s\",\"mac\":\"%s\",\"dev\":\"%s\"}", (n++ ? "," : ""), $1, $4, $6 }' /proc/net/arp 2>/dev/null)
    printf '{"time":%s,"interfaces":[%s],"conntrack":{"available":%s,"acct":%s,"count":%s,"max":%s,"entries":%s},"arp":[%s]}\n' "$(date +%s)" "$ifjson" "$ctavail" "$acct" "$ccount" "$cmax" "$ct" "$arp"
}

case "$1" in
list)
    echo '{"stats":{},"drop_caches":{},"read":{"path":"String"},"services":{},"traffic_detail":{},"fs_mounts":{},"fs_list":{"path_hex":"String"},"fs_read":{"path_hex":"String","offset":0,"length":0},"fs_write":{"path_hex":"String","mode":"String","data":"String"},"fs_mkdir":{"path_hex":"String"},"fs_rename":{"from_hex":"String","to_hex":"String"},"fs_delete":{"path_hex":"String"}}'
    ;;
call)
    case "$2" in
    stats) rp_read_stats ;;
    drop_caches) rp_drop_caches ;;
    read) rp_read_file ;;
    services) rp_services ;;
    traffic_detail) rp_traffic_detail ;;
    fs_mounts) rp_fs_mounts ;;
    fs_list) rp_fs_list ;;
    fs_read) rp_fs_read ;;
    fs_write) rp_fs_write ;;
    fs_mkdir) rp_fs_mkdir ;;
    fs_rename) rp_fs_rename ;;
    fs_delete) rp_fs_delete ;;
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
        "description": "RouterPocket helper (stats, drop_caches, read, services, traffic detail, file manager)",
        "read": { "ubus": { "routerpocket": [ "stats", "read", "services", "traffic_detail", "fs_mounts", "fs_list", "fs_read" ] } },
        "write": { "ubus": { "routerpocket": [ "drop_caches", "fs_write", "fs_mkdir", "fs_rename", "fs_delete" ] } }
    }
}
JSONEOF
/etc/init.d/rpcd restart
echo "RouterPocket helper installed"
```

看到 `RouterPocket helper installed` 即完成；随后在 App「设置 → 路由助手」点「重新检测」，或在首页下拉刷新。验证命令：`ubus call routerpocket stats`、`ubus call routerpocket drop_caches`、`ubus call routerpocket services`、`ubus call routerpocket fs_mounts`、`ubus call routerpocket fs_list '{"path_hex":"2f"}'`（`2f` 即 `/`）。

卸载：删除 `/usr/libexec/rpcd/routerpocket` 与 `/usr/share/rpcd/acl.d/routerpocket.json` 后执行 `/etc/init.d/rpcd restart`。

> 说明：App 同时保留了旧通道（直接 `file.read /proc/stat`、`file.exec /bin/sh`），对 ACL 放宽过的固件/旧版 OpenWrt 不装助手也能用；安装助手后自动优先走 `routerpocket.*`。

### 3. 在 Windows 上编译出 IPA

> **本次已构建完成**：产物在工作区 `dist/RouterPocket-unsigned.ipa`（另存 `dist/RouterPocket-unsigned-0.7.0.ipa`；v0.7.0 build 7，arm64，iOS 17.0+，无签名，内含 `PlugIns/RouterPocketWidget.appex` 及 AppIntents 元数据）。对应 GitHub Actions run `52991644349`（仓库 `xiaohubich/routerpocket`，提交 `8406630`，第 2 次尝试成功）。如需重新构建，按下面步骤即可。

> **从 v0.6.0 升级（修复小组件不显示网速）**：
> 1. **原因**：免费 Apple ID 自签（Sideloadly / AltStore / SideStore 等）会被 Apple 剥离 App Group 权限（付费开发者账号才有），主 App 写入的共享快照小组件读不到，所以一直显示“打开 App 连接 / 未连接路由器”。
> 2. **修复**：小组件改为双通道——App Group 可用时仍直接读 App 快照；不可用时改用「直连路由器」模式。升级后打开「设置 → 桌面小组件」，点「**复制小组件配置码**」，然后长按桌面小组件 → **编辑小组件** → 把配置码粘贴到「配置码」并完成，几秒后即显示实时速率（首次会隔 1.2 秒连采两次算出速率）。锁屏矩形组件同样编辑粘贴即可；若旧组件仍不出现编辑项，删除后重新添加一次。
> 3. **说明**：配置码包含路由器地址与账号密码（仅 base64 编码，不是加密），只保存在小组件的本机存储里，请勿发给他人；小组件会自己登录 `/ubus` 读取 `luci-rpc getNetworkDevices`，不依赖路由助手。部署目标随 AppIntents 升至 **iOS 17.0**。

> **从 v0.5.0 升级（流量明细 + 桌面网速小组件）**：
> 1. **务必重新执行第 2 节安装命令覆盖助手**：流量明细依赖新增的 `traffic_detail` 方法；旧助手（0.5.0 及更早）打开流量明细会提示“需要新版路由助手”。
> 2. **修复会话过期报 `Access denied`**：之前会话空闲 5 分钟过期后，uhttpd 返回 -32002（Access denied）而 App 没有重登；v0.6.0 对错误 6 与 -32002 都会静默重登重试一次（`luci-rpc`、路由助手调用均生效），PPTX / Office 文件也直接按二进制处理不再误读。
> 3. **添加桌面小组件**：长按桌面空白处 → 添加小组件 → 搜索「实时网速」（或锁屏编辑 → 添加「实时网速」矩形组件）。先打开 RouterPocket 连接路由器，组件才会显示实时速率；App 在前台时约 8 秒刷新一次时间线，不在前台时显示最近一次快照与时间，系统约每分钟兜底刷新。
> 4. **小组件显示“打开 App 连接”**：说明 App Group（`group.com.routerpocket.app`）没有生效。本 IPA 未签名，App 与扩展都写了 App Groups entitlement，需要用保留该权限的签名方式（TrollStore 或支持 App Groups 的证书）安装；免费个人证书 / 剥离 entitlements 的重签工具无法共享数据，但 App 内流量明细不受影响。

> **从 v0.4.0 升级（速度与分享修复）**：v0.5.0 把文件读取从“每块 24 KB 串行”改为“256 KB、最多 4 路并行”，并把助手 `fs_read` 单块上限从 64 KB 提到 384 KB；同时修复了点击“分享 / 保存到本机”出现空白页的问题。**请重新执行第 2 节的安装命令覆盖一次助手**（App 会通过 `fs_list` 的 `max_read` 自动兼容旧 0.4.0 助手，但不重装只能按 64 KB 慢速读取）；设备备注名等本机数据升级后保留。
>
> **从 v0.3.0 升级**：文件管理依赖路由助手新增的 `fs_mounts / fs_list / fs_read / fs_write / fs_mkdir / fs_rename / fs_delete`，旧版助手没有这些方法，请重新执行第 2 节的安装命令覆盖一次（`/etc/init.d/rpcd restart` 会自动重启）；设备备注名等本机数据升级后保留。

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
4. 回到首页即可看到 CPU、内存、温度、流量；「文件」页可浏览路由器存储、上传 / 下载和编辑文本；该页右上角地球图标可进 LuCI 网页。
5. 如果 CPU 卡片显示 `— / 需安装路由助手`，按第 2 步安装助手后在「设置 → 路由助手」点「重新检测」。

## 项目结构

```
RouterPocket/
├─ project.yml                     # XcodeGen 工程描述（App + Widget 扩展两个 target）
├─ Info.plist                      # 入口、中文名、ATS 等
├─ RouterPocket.entitlements       # App Group（group.com.routerpocket.app）
├─ Shared/WidgetShared.swift       # App 与小组件共享的快照结构与读写、App Group 可用性检测
├─ WidgetSources/                  # WidgetKit 扩展「实时网速」（桌面小 / 中号 + 锁屏矩形）：配置码直连取数（WidgetFetcher）、App Group 快照读取、Info.plist / entitlements
└─ Sources/
   ├─ App/                         # RouterPocketApp、AppStore
   ├─ Models/Models.swift          # 路由配置、快照、设备、服务、挂载点、远程文件条目、流量明细采样
   ├─ Networking/                  # UbusClient（JSON-RPC + 自签证书 + 自动重登）、KeychainStore、RouterHelper（助手安装命令）
   ├─ Design/                      # 主题色、卡片 / 进度条 / 迷你曲线组件
   └─ Features/                    # Root、Connect、Dashboard、Devices、Services、Traffic（流量明细）、Files（文件管理 + 预览 / 编辑）、Web、Settings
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
| 文件页提示「文件管理需要新版路由助手」 | 旧版助手没有 `fs_*` 方法：到「设置 → 路由助手 → 查看安装命令」复制最新命令，在路由器上覆盖执行一次后点「重新检测」 |
| 上传 / 下载提示超过 64 MB | 为避免 ubus 分块传输耗时过长，App 内单个文件上限 64 MB（文本预览上限 400 KB、图片预览上限 16 MB）；更大的视频 / 镜像请用 SMB、DLNA 或 iStoreOS 网页文件管理 |
| 删除 / 重命名提示“不能操作系统根目录或挂载点” | 助手的安全保护：不允许删除 / 移动 `/bin`、`/etc` 这类根级目录，也不允许删除挂载点本身（如 `/mnt/sata1_4`）；可在其内部继续操作文件与子文件夹 |
| 文件页显示「路由器缺少 hexdump 工具」 | 文件内容以十六进制分块传输，依赖 busybox 默认自带的 `hexdump`；极简固件若裁掉了它，可在路由器上 `opkg install busybox` 或改用 SSH / SMB |
| 打开 PPTX / Office 等文件提示 `Access denied` 或“读取文件失败” | v0.5.0 及更早版本在会话空闲 5 分钟过期后没有重登（uhttpd 返回 -32002 Access denied）；v0.6.0 已修复。同时 PPTX / DOCX / XLSX 等现在按二进制处理，不再尝试当文本读取 |
| 流量明细提示「需要新版路由助手」 | 旧助手没有 `traffic_detail` 方法：到「设置 → 路由助手」重新复制安装命令覆盖执行一次，再回页面点「重新检测」 |
| 流量明细里设备/连接流量为 0 或偏低 | 助手会自动打开 `nf_conntrack_acct`，但只对之后新建的连接生效；开启软件 / 硬件流量卸载时已卸载连接不再更新字节数，属内核限制。可看「接口流量」的实时速率做参考 |
| 桌面小组件一直显示“打开 App 连接” / “未配置路由器” | 免费 Apple ID 自签会剥离 App Group 权限（Apple 限制，付费账号才有），小组件读不到 App 的快照。v0.7.0 起改用「直连路由器」模式：到「设置 → 桌面小组件」点「复制小组件配置码」，长按桌面小组件 → 编辑小组件 → 把配置码粘贴到「配置码」并完成，等几秒即可显示；若显示“连接失败”，检查手机是否连在该路由器网络 / VPN，以及配置码是否对应可用的路由器。配置码含路由器账号密码（仅 base64 编码，不是加密），只保存在小组件本机存储中，请勿发给他人 |
| 服务列表为空 / 未能读取服务列表 | 原生 `rc.list` 在 iStoreOS 上会逐个脚本 fork 执行 `running`，常超过 8 秒而超时（v0.2.0 的 8 秒超时即此原因）。v0.3.0 起改由路由助手 `services` 读取（几十毫秒）；旧版助手没有该方法，重新执行第 2 节安装命令并重启 rpcd 即可，页面会显示具体失败原因并可点「重新读取」 |
| 流量不动 | `luci-rpc getNetworkDevices` 无统计字段且 `/proc/net/dev` 读取失败；安装路由助手后可改走助手读取 |
| 设备全显示“未知设备” | 路由器没给出主机名（常见于手机、智能家居）；在设备页点该设备设置备注名即可，备注按 MAC 保存在手机本地，可随时修改或清除 |
| 网页版 LuCI 没有自动登录 | LuCI 登录 Cookie 名随版本变化，退化为在网页里手输一次 |
| 某些文件名（含换行或 `"` 等特殊字符）操作失败 | 路径以 UTF-8 十六进制传给助手，常见中文、空格、单引号、`$`、`&` 均可正常处理；含换行符的文件名暂不支持 |

## 后续可加

- 文件管理的移动 / 复制粘贴、批量选择与回收站
- 文本编辑保存前自动备份（`*.bak`）与 diff 预览
- 通过 `file exec` 的 `iwinfo` / `nft list ruleset` 展示无线客户端与防火墙
- 快捷指令 / 小组件：到家自动刷新、异常告警
- 密码管理器自动填充（`textContentType(.password)` 已预留）
- 局域网 Bonjour 发现 `_ubus._tcp`（需 `uhttpd` 广播）

## 许可

个人自用项目，无担保。修改自签安装的 Bundle ID 与证书请遵循你自己的账号授权。
