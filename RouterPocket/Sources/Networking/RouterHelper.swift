import Foundation

/// 路由器侧 rpcd 助手（安装为 `/usr/libexec/rpcd/routerpocket`）。
///
/// 背景：OpenWrt 22.03 的 rpcd 对 `file read` / `file write` / `file exec` 采用
/// **路径级 ACL 白名单**（`/etc/config/*`、`/proc/stat` 均不可读，任意命令不可执行），
/// 因此仅靠 ubus 无法采样 CPU、读取配置文件或释放缓存。
/// 助手脚本以 root 身份运行，只做四件事：
/// - `stats`      返回 /proc/stat 首行计数与 thermal/hwmon 温度读数
/// - `drop_caches` 执行 sync + 写入 /proc/sys/vm/drop_caches
/// - `read`       读取文本文件（最多 128 KB，JSON 转义后返回）
/// - `services`   一次扫描 /etc/init.d、/etc/rc.d 与 procd 服务表，返回全部服务的运行/自启状态
///   （原生 `rc.list` 会为每个脚本 fork 一次 `running`，iStoreOS 上常超过 8 秒导致超时）
enum RouterHelper {
    static let object = "routerpocket"

    /// 在路由器的 SSH 或 LuCI 终端里执行一次即可，安装结果重启后仍然有效。
    static let installCommand: String = #"""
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
    """#
}
