import Foundation

/// 路由器侧 rpcd 助手（安装为 `/usr/libexec/rpcd/routerpocket`）。
///
/// 背景：OpenWrt 22.03 的 rpcd 对 `file read` / `file write` / `file exec` 采用
/// **路径级 ACL 白名单**（`/etc/config/*`、`/proc/stat` 均不可读，任意命令不可执行），
/// 因此仅靠 ubus 无法采样 CPU、读取配置文件或释放缓存。
/// 助手脚本以 root 身份运行，提供这些方法：
/// - `stats`        返回 /proc/stat 首行计数与 thermal/hwmon 温度读数
/// - `drop_caches`  执行 sync + 写入 /proc/sys/vm/drop_caches
/// - `read`         读取文本文件（最多 128 KB，JSON 转义后返回；旧通道保留）
/// - `services`     一次扫描 /etc/init.d、/etc/rc.d 与 procd 服务表，返回全部服务的运行/自启状态
///   （原生 `rc.list` 会为每个脚本 fork 一次 `running`，iStoreOS 上常超过 8 秒导致超时）
/// - `traffic_detail` 读取 `/proc/net/dev`、`/proc/net/nf_conntrack`、`/proc/net/arp`，返回各接口计数、活跃连接与 ARP 表（供“流量明细”页）
/// - `fs_mounts`    解析 `df -kP`，返回可用存储挂载点与容量
/// - `fs_list`      列出目录（`ls -lanA` 一次解析名称 / 类型 / 大小 / 修改时间），并附带 `max_read` 声明单次读取上限
/// - `fs_read`      按偏移分块读取文件，返回十六进制（单块最大 384 KB；响应 1 MB 上限内，App 用 256 KB 并行读）
/// - `fs_write`     分块写入：start / append / finish / abort，先写 `<path>.rp-upload` 再原子替换
/// - `fs_mkdir` / `fs_rename` / `fs_delete`  新建文件夹、重命名、递归删除（保护根级目录与挂载点）
///
/// 文件路径参数一律以 UTF-8 的十六进制传递（`path_hex` / `from_hex` / `to_hex`），
/// 避免 JSON 与 Shell 引号转义问题；脚本开头 `export LC_ALL=C` 固定日期与字节语义。
enum RouterHelper {
    static let object = "routerpocket"

    /// 在路由器的 SSH 或 LuCI 终端里执行一次即可，安装结果重启后仍然有效。
    static let installCommand: String = #"""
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
    """#
}
