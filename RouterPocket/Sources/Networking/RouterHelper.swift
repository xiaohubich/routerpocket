import Foundation

/// 路由器侧 rpcd 助手（安装为 `/usr/libexec/rpcd/routerpocket`）。
///
/// 背景：OpenWrt 22.03 的 rpcd 对 `file read` / `file write` / `file exec` 采用
/// **路径级 ACL 白名单**（`/etc/config/*`、`/proc/stat` 均不可读，任意命令不可执行），
/// 因此仅靠 ubus 无法采样 CPU、读取配置文件或释放缓存。
/// 助手脚本以 root 身份运行，只做三件事：
/// - `stats`      返回 /proc/stat 首行计数与 thermal/hwmon 温度读数
/// - `drop_caches` 执行 sync + 写入 /proc/sys/vm/drop_caches
/// - `read`       读取文本文件（最多 128 KB，JSON 转义后返回）
enum RouterHelper {
    static let object = "routerpocket"

    /// 在路由器的 SSH 或 LuCI 终端里执行一次即可，安装结果重启后仍然有效。
    static let installCommand: String = #"""
    cat > /usr/libexec/rpcd/routerpocket <<'RPEOF'
    #!/bin/sh
    # RouterPocket helper for rpcd: stats / drop_caches / read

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

    case "$1" in
    list)
        echo '{"stats":{},"drop_caches":{},"read":{"path":"String"}}'
        ;;
    call)
        case "$2" in
        stats) rp_read_stats ;;
        drop_caches) rp_drop_caches ;;
        read) rp_read_file ;;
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
            "description": "RouterPocket helper (stats, drop_caches, read)",
            "read": { "ubus": { "routerpocket": [ "stats", "read" ] } },
            "write": { "ubus": { "routerpocket": [ "drop_caches" ] } }
        }
    }
    JSONEOF
    /etc/init.d/rpcd restart
    echo "RouterPocket helper installed"
    """#
}
