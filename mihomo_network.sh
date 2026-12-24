#!/bin/bash
# ==============================================================================
# Caesar 蜜汁 Mihomo 网络与 DNS 设置工具 (mihomo_network.sh)
# 功能：开关 Mihomo IPv6（同步 dns.ipv6）与配置服务端 DNS 解析（预设/自定义/还原）
# 适配环境：Debian/Ubuntu (systemd) / Alpine (OpenRC)
# ==============================================================================

set -uo pipefail
RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
CYAN='\033[96m'
PLAIN='\033[0m'

CONFIG_DIR="${MIHOMO_CONFIG_DIR:-/usr/local/etc/mihomo}"
CONFIG_FILE="${MIHOMO_CONFIG_FILE:-${CONFIG_DIR}/config.yaml}"
MIHOMO_BIN="${MIHOMO_BIN:-/usr/local/bin/mihomo}"
SCRIPT_PATH="/usr/bin/mihomo-network"
BASE_URL="${MIHOMO_BASE_URL:-https://raw.githubusercontent.com/jasonlee155/Install-Mihomo-Inbounds/main}"

die()     { echo -e "${RED}[ERROR] $*${PLAIN}" >&2; exit 1; }
info()    { echo -e "${GREEN}[INFO] $*${PLAIN}"; }
warn()    { echo -e "${YELLOW}[WARN] $*${PLAIN}"; }
success() { echo -e "${GREEN}[SUCCESS] $*${PLAIN}"; }

pause() {
    echo
    read -n 1 -s -r -p "按任意键返回主菜单..." || true
    echo
}

usage() {
    cat <<EOF
Mihomo 网络与 DNS 设置工具 (IPv6 开关 / DNS 解析配置)

用法:
  $(basename "$0")                                            进入交互式菜单
  $(basename "$0") status                                     查看当前 IPv6 与 DNS 配置
  $(basename "$0") ipv6 <on|off>                              开启或关闭 Mihomo IPv6（同步 dns.ipv6）
  $(basename "$0") dns preset <cf-google-doh|cf-google|quad9-doh|cn-doh>
                                                              应用常用 DNS 解析预设
  $(basename "$0") dns set <server1,server2,...> [--bootstrap <ip1,ip2>]
                                                              设置自定义 DNS 服务器（支持 IP/DoH/DoT/DoQ）
  $(basename "$0") dns off                                    关闭自定义 DNS（恢复系统默认解析）
  $(basename "$0") update                                     更新此脚本
  $(basename "$0") -h | --help                                显示帮助

示例:
  sudo $(basename "$0") ipv6 off
  sudo $(basename "$0") dns preset cf-google-doh
  sudo $(basename "$0") dns set "https://cloudflare-dns.com/dns-query,https://dns.google/dns-query" --bootstrap "1.1.1.1,8.8.8.8"
  sudo $(basename "$0") dns off
EOF
}

pre_check() {
    [[ ${EUID:-$(id -u)} -ne 0 ]] && die "请以 root 身份运行此脚本。"
    local dep
    for dep in python3 curl realpath mktemp; do
        command -v "$dep" >/dev/null 2>&1 || die "缺少必要命令: $dep"
    done
}

install_self() {
    local current_path
    current_path="$(realpath "$0")"
    if [[ "$current_path" != "$SCRIPT_PATH" ]]; then
        info "正在安装脚本到 $SCRIPT_PATH ..."
        cp "$current_path" "$SCRIPT_PATH"
        chmod +x "$SCRIPT_PATH"
        info "安装完成！以后可在终端直接输入 ${CYAN}mihomo-network${PLAIN} 使用。"
        sleep 1
        exec "$SCRIPT_PATH" "$@"
    fi
}

validate_config() {
    if [[ -x "$MIHOMO_BIN" ]]; then
        "$MIHOMO_BIN" -t -d "$CONFIG_DIR" >/dev/null 2>&1
    else
        warn "未找到 Mihomo 核心 ($MIHOMO_BIN)，跳过语义校验。"
        return 0
    fi
}

restart_mihomo() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        if systemctl is-active --quiet mihomo || systemctl is-enabled --quiet mihomo 2>/dev/null; then
            info "正在重启 Mihomo 服务..."
            systemctl restart mihomo && systemctl is-active --quiet mihomo || return 1
        else
            info "Mihomo 服务未运行，配置已保存，启动后生效。"
        fi
    elif command -v rc-service >/dev/null 2>&1; then
        if [[ -f /etc/init.d/mihomo ]] && rc-service mihomo status 2>/dev/null | grep -qi started; then
            info "正在重启 Mihomo 服务..."
            rc-service mihomo restart && rc-service mihomo status 2>/dev/null | grep -qi started || return 1
        else
            info "Mihomo 服务未运行，配置已保存，启动后生效。"
        fi
    else
        warn "未检测到 systemd/OpenRC，请手动重启 Mihomo 使配置生效。"
    fi
    return 0
}

# --- Python 配置读写引擎（支持单测直接调用）---
network_engine() {
    python3 - "$@" <<'PY'
import ipaddress, json, os, re, stat, sys, tempfile, urllib.parse

PRESETS = {
    "cf-google-doh": {
        "label": "Cloudflare + Google DoH (海外 VPS 推荐)",
        "default_nameserver": ["1.1.1.1", "8.8.8.8"],
        "nameserver": [
            "https://cloudflare-dns.com/dns-query",
            "https://dns.google/dns-query",
        ],
    },
    "cf-google": {
        "label": "Cloudflare + Google UDP (低延迟)",
        "default_nameserver": [],
        "nameserver": ["1.1.1.1", "8.8.8.8"],
    },
    "quad9-doh": {
        "label": "Quad9 + Cloudflare DoH (隐私安全)",
        "default_nameserver": ["9.9.9.9", "1.1.1.1"],
        "nameserver": [
            "https://dns.quad9.net/dns-query",
            "https://cloudflare-dns.com/dns-query",
        ],
    },
    "cn-doh": {
        "label": "阿里 + 腾讯 DoH (国内中转机适用)",
        "default_nameserver": ["223.5.5.5", "119.29.29.29"],
        "nameserver": [
            "https://dns.alidns.com/dns-query",
            "https://doh.pub/dns-query",
        ],
    },
}

TOP_KEY_RE = re.compile(r"^([A-Za-z0-9_-]+)\s*:(.*)$")


def is_ip(val):
    v = val.strip()
    if v.startswith("[") and v.endswith("]"):
        v = v[1:-1]
    try:
        ipaddress.ip_address(v)
        return True
    except ValueError:
        return False


def validate_dns_server(entry):
    s = entry.strip()
    if not s or any(ch in s for ch in "\r\n\t "):
        raise ValueError(f"DNS 地址包含非法空白字符: {entry!r}")
    if "://" in s:
        p = urllib.parse.urlparse(s)
        if p.scheme not in ("https", "tls", "quic", "udp", "tcp", "dhcp", "system", "rcode"):
            raise ValueError(f"不支持的 DNS 协议: {s}")
        if p.scheme in ("https", "tls", "quic", "udp", "tcp") and not p.hostname:
            raise ValueError(f"DNS 地址缺少主机名: {s}")
        return s, (p.hostname is not None and not is_ip(p.hostname))
    # Plain IP or IP:port
    host = s
    if s.startswith("["):
        m = re.fullmatch(r"\[([^\]]+)\](?::(\d+))?", s)
        if not m or not is_ip(m.group(1)):
            raise ValueError(f"无效的 IPv6 DNS 地址: {s}")
        if m.group(2) and not (1 <= int(m.group(2)) <= 65535):
            raise ValueError(f"无效的 DNS 端口: {s}")
        return s, False
    if ":" in s and not is_ip(s):
        host, port = s.rsplit(":", 1)
        if not is_ip(host) or not port.isdigit() or not (1 <= int(port) <= 65535):
            raise ValueError(f"无效的 DNS 地址或端口: {s}")
        return s, False
    if is_ip(host):
        return s, False
    raise ValueError(f"无效的 DNS 地址（纯主机请写 IP，加密 DNS 请带 https:// 或 tls://）: {s}")


def validate_bootstrap_ip(entry):
    s = entry.strip()
    if not s:
        raise ValueError("default-nameserver 不能为空")
    host = s
    if s.startswith("["):
        m = re.fullmatch(r"\[([^\]]+)\](?::(\d+))?", s)
        if not m or not is_ip(m.group(1)):
            raise ValueError(f"default-nameserver 必须是纯 IP: {s}")
        return s
    if ":" in s and not is_ip(s):
        host, port = s.rsplit(":", 1)
        if not is_ip(host) or not port.isdigit() or not (1 <= int(port) <= 65535):
            raise ValueError(f"default-nameserver 必须是纯 IP: {s}")
        return s
    if not is_ip(host):
        raise ValueError(f"default-nameserver 必须是纯 IP（用于引导 DoH/DoT 域名解析）: {s}")
    return s


def find_top_block(lines, key):
    start = None
    for i, line in enumerate(lines):
        m = TOP_KEY_RE.match(line)
        if m:
            if start is not None:
                return start, i
            if m.group(1) == key:
                start = i
    if start is not None:
        return start, len(lines)
    return None, None


def get_top_ipv6(lines):
    for line in lines:
        m = TOP_KEY_RE.match(line)
        if m and m.group(1) == "ipv6":
            raw = m.group(2).split("#", 1)[0].strip().lower()
            if raw == "false":
                return False
            if raw == "true":
                return True
    return None


def parse_dns_block(lines):
    s, e = find_top_block(lines, "dns")
    if s is None:
        return None
    info = {"enable": None, "ipv6": None, "default_nameserver": [], "nameserver": []}
    current_list = None
    for line in lines[s + 1 : e]:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 2 and ":" in stripped and not stripped.startswith("- "):
            k, v = stripped.split(":", 1)
            k = k.strip()
            v = v.split("#", 1)[0].strip()
            current_list = None
            if k == "enable":
                info["enable"] = v.lower() == "true"
            elif k == "ipv6":
                info["ipv6"] = v.lower() == "true"
            elif k == "default-nameserver":
                current_list = "default_nameserver"
            elif k == "nameserver":
                current_list = "nameserver"
        elif current_list and stripped.startswith("- "):
            item = stripped[2:].strip()
            try:
                item = str(json.loads(item))
            except Exception:
                item = item.strip("\"'")
            info[current_list].append(item)
    return info


def atomic_write(path, content):
    directory = os.path.dirname(path) or "."
    mode = stat.S_IMODE(os.stat(path).st_mode) if os.path.exists(path) else 0o600
    fd, tmp = tempfile.mkstemp(prefix=".config.net.", dir=directory, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def set_ipv6_in_lines(lines, enabled):
    val = "true" if enabled else "false"
    # Update or insert top-level ipv6
    found = False
    for i, line in enumerate(lines):
        m = TOP_KEY_RE.match(line)
        if m and m.group(1) == "ipv6":
            lines[i] = f"ipv6: {val}\n"
            found = True
            break
    if not found:
        insert_at = 0
        for i, line in enumerate(lines):
            m = TOP_KEY_RE.match(line)
            if m and m.group(1) in ("mode", "log-level", "allow-lan", "bind-address"):
                insert_at = i + 1
        lines.insert(insert_at, f"ipv6: {val}\n")

    # Sync dns.ipv6 if dns block exists
    s, e = find_top_block(lines, "dns")
    if s is not None:
        dns_ipv6_idx = None
        dns_enable_idx = None
        for i in range(s + 1, e):
            stripped = lines[i].strip()
            indent = len(lines[i]) - len(lines[i].lstrip(" "))
            if indent == 2 and stripped.startswith("ipv6:"):
                dns_ipv6_idx = i
            elif indent == 2 and stripped.startswith("enable:"):
                dns_enable_idx = i
        if dns_ipv6_idx is not None:
            lines[dns_ipv6_idx] = f"  ipv6: {val}\n"
        else:
            ins = (dns_enable_idx + 1) if dns_enable_idx is not None else (s + 1)
            lines.insert(ins, f"  ipv6: {val}\n")
    return lines


def render_dns_block(ipv6_enabled, default_ns, nameservers):
    q = lambda v: json.dumps(v, ensure_ascii=False)
    out = [
        "dns:\n",
        "  enable: true\n",
        f"  ipv6: {'true' if ipv6_enabled else 'false'}\n",
    ]
    if default_ns:
        out.append("  default-nameserver:\n")
        for ns in default_ns:
            out.append(f"    - {q(ns)}\n")
    out.append("  nameserver:\n")
    for ns in nameservers:
        out.append(f"    - {q(ns)}\n")
    return out


def set_dns_in_lines(lines, default_ns, nameservers):
    top_ipv6 = get_top_ipv6(lines)
    ipv6_enabled = True if top_ipv6 is None else top_ipv6
    block = render_dns_block(ipv6_enabled, default_ns, nameservers)
    s, e = find_top_block(lines, "dns")
    if s is not None:
        # Preserve trailing blank line separation cleanly
        had_trailing_blank = e > s + 1 and lines[e - 1].strip() == ""
        new_block = block + (["\n"] if had_trailing_blank else [])
        lines[s:e] = new_block
        return lines

    # Insert before listeners: or proxies: or rules:, or append at end
    insert_at = len(lines)
    for i, line in enumerate(lines):
        m = TOP_KEY_RE.match(line)
        if m and m.group(1) in ("listeners", "proxies", "rules"):
            insert_at = i
            break
    prefix = ["\n"] if insert_at > 0 and lines[insert_at - 1].strip() != "" else []
    suffix = ["\n"] if insert_at < len(lines) and lines[insert_at].strip() != "" else []
    lines[insert_at:insert_at] = prefix + block + suffix
    return lines


def remove_dns_in_lines(lines):
    s, e = find_top_block(lines, "dns")
    if s is None:
        return lines
    # Remove extra blank line left behind
    if s > 0 and lines[s - 1].strip() == "" and e < len(lines) and lines[e].strip() == "":
        e += 1
    del lines[s:e]
    return lines


def main():
    if len(sys.argv) < 3:
        raise SystemExit("usage: network_engine <cmd> <config_path> [args...]")
    cmd, cfg_path = sys.argv[1], sys.argv[2]
    if not os.path.isfile(cfg_path):
        print(f"配置文件不存在: {cfg_path}", file=sys.stderr)
        raise SystemExit(1)

    with open(cfg_path, "r", encoding="utf-8") as f:
        lines = f.readlines()

    if cmd == "status":
        ipv6 = get_top_ipv6(lines)
        dns = parse_dns_block(lines)
        print(json.dumps({"ipv6": ipv6, "dns": dns}, ensure_ascii=False))
        return

    if cmd == "ipv6":
        mode = sys.argv[3].lower()
        if mode not in ("on", "off", "true", "false"):
            print("参数无效，请使用 on 或 off", file=sys.stderr)
            raise SystemExit(1)
        enabled = mode in ("on", "true")
        lines = set_ipv6_in_lines(lines, enabled)
        atomic_write(cfg_path, "".join(lines))
        return

    if cmd == "dns-preset":
        preset_key = sys.argv[3].lower()
        if preset_key not in PRESETS:
            print(f"未知预设: {preset_key}（可选: {', '.join(PRESETS)}）", file=sys.stderr)
            raise SystemExit(1)
        p = PRESETS[preset_key]
        lines = set_dns_in_lines(lines, p["default_nameserver"], p["nameserver"])
        atomic_write(cfg_path, "".join(lines))
        return

    if cmd == "dns-set":
        raw_ns = [x.strip() for x in sys.argv[3].split(",") if x.strip()]
        raw_boot = [x.strip() for x in (sys.argv[4] if len(sys.argv) > 4 else "").split(",") if x.strip()]
        if not raw_ns:
            print("至少需要指定一个 DNS 服务器地址", file=sys.stderr)
            raise SystemExit(1)
        validated_ns = []
        needs_bootstrap = False
        try:
            for item in raw_ns:
                clean, need_b = validate_dns_server(item)
                validated_ns.append(clean)
                needs_bootstrap = needs_bootstrap or need_b
            validated_boot = [validate_bootstrap_ip(x) for x in raw_boot]
        except ValueError as exc:
            print(str(exc), file=sys.stderr)
            raise SystemExit(1)
        if needs_bootstrap and not validated_boot:
            validated_boot = ["1.1.1.1", "8.8.8.8"]
        lines = set_dns_in_lines(lines, validated_boot, validated_ns)
        atomic_write(cfg_path, "".join(lines))
        return

    if cmd == "dns-off":
        lines = remove_dns_in_lines(lines)
        atomic_write(cfg_path, "".join(lines))
        return

    print(f"未知命令: {cmd}", file=sys.stderr)
    raise SystemExit(1)


main()
PY
}

apply_with_rollback() {
    [[ -f "$CONFIG_FILE" ]] || { warn "配置文件不存在: $CONFIG_FILE（请先安装 Mihomo）"; return 1; }
    local bak
    bak="$(mktemp "${CONFIG_FILE}.bak.net.$(date +%Y%m%d%H%M%S).XXXXXX")" || return 1
    cp "$CONFIG_FILE" "$bak" || { rm -f "$bak"; return 1; }
    chmod 600 "$bak"

    if ! network_engine "$@"; then
        cp "$bak" "$CONFIG_FILE"
        rm -f "$bak"
        return 1
    fi

    if ! validate_config; then
        warn "Mihomo 配置校验失败，已自动回滚原配置。"
        cp "$bak" "$CONFIG_FILE"
        chmod 600 "$CONFIG_FILE"
        rm -f "$bak"
        return 1
    fi

    if ! restart_mihomo; then
        warn "Mihomo 重启失败，已自动回滚原配置。"
        cp "$bak" "$CONFIG_FILE"
        chmod 600 "$CONFIG_FILE"
        restart_mihomo >/dev/null 2>&1 || true
        rm -f "$bak"
        return 1
    fi

    rm -f "$bak"
    return 0
}

show_status() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "  配置文件: ${RED}不存在 ($CONFIG_FILE)${PLAIN}"
        return 0
    fi
    local raw
    raw="$(network_engine status "$CONFIG_FILE" 2>/dev/null || true)"
    [[ -n "$raw" ]] || { warn "无法读取当前配置状态"; return 1; }
    python3 - "$raw" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
ipv6 = data.get("ipv6")
dns = data.get("dns")
if ipv6 is False:
    ipv6_str = "\033[33m已关闭 (ipv6: false)\033[0m"
elif ipv6 is True:
    ipv6_str = "\033[32m已开启 (ipv6: true)\033[0m"
else:
    ipv6_str = "\033[96m默认 (未显式设置，Mihomo 默认开启)\033[0m"
print(f"  IPv6 状态: {ipv6_str}")
if not dns or dns.get("enable") is False:
    print("  DNS 解析:  \033[96m系统默认（未启用自定义 dns 块）\033[0m")
else:
    ns = ", ".join(dns.get("nameserver") or []) or "(空)"
    boot = ", ".join(dns.get("default_nameserver") or [])
    dns_v6 = dns.get("ipv6")
    v6_tag = "关闭" if dns_v6 is False else "开启"
    print(f"  DNS 解析:  \033[32m已启用\033[0m (dns.ipv6: {v6_tag})")
    print(f"  上游 DNS:  {ns}")
    if boot:
        print(f"  引导 DNS:  {boot}")
PY
}

interactive_dns_menu() {
    echo "================ 配置 Mihomo DNS 解析 ================"
    echo "  1. Cloudflare + Google DoH  (海外 VPS 推荐)"
    echo "  2. Cloudflare + Google UDP  (1.1.1.1, 8.8.8.8)"
    echo "  3. Quad9 + Cloudflare DoH   (隐私安全)"
    echo "  4. 阿里 + 腾讯 DoH          (国内中转机适用)"
    echo "  5. 自定义 DNS 服务器        (支持 IP / DoH / DoT / DoQ)"
    echo "  6. 关闭自定义 DNS           (恢复系统默认解析)"
    echo "  0. 返回"
    echo "------------------------------------------------------"
    local c
    read -rp "请选择 [0-6]: " c
    case "$c" in
        1) apply_with_rollback dns-preset "$CONFIG_FILE" cf-google-doh && success "已应用 Cloudflare + Google DoH 预设。" ;;
        2) apply_with_rollback dns-preset "$CONFIG_FILE" cf-google && success "已应用 Cloudflare + Google UDP 预设。" ;;
        3) apply_with_rollback dns-preset "$CONFIG_FILE" quad9-doh && success "已应用 Quad9 + Cloudflare DoH 预设。" ;;
        4) apply_with_rollback dns-preset "$CONFIG_FILE" cn-doh && success "已应用 阿里 + 腾讯 DoH 预设。" ;;
        5)
            local ns boot
            echo "多个地址请用英文逗号分隔，例如:"
            echo "  1.1.1.1,8.8.8.8"
            echo "  https://cloudflare-dns.com/dns-query,tls://dns.google"
            read -rp "请输入上游 DNS (nameserver): " ns
            read -rp "请输入引导 DNS (default-nameserver，纯 IP，DoH/DoT 留空则默认 1.1.1.1,8.8.8.8): " boot
            apply_with_rollback dns-set "$CONFIG_FILE" "$ns" "$boot" && success "自定义 DNS 已生效。"
            ;;
        6) apply_with_rollback dns-off "$CONFIG_FILE" && success "已关闭自定义 DNS，恢复系统默认解析。" ;;
        0) return 0 ;;
        *) warn "无效选项。" ;;
    esac
}

update_script() {
    info "正在拉取最新版本脚本..."
    local update_url="${BASE_URL}/mihomo_network.sh"
    local tmp_file
    tmp_file="$(mktemp "${SCRIPT_PATH}.tmp.XXXXXX")" || die "无法创建临时文件"
    if curl --connect-timeout 10 --max-time 60 -fsSL "$update_url" -o "$tmp_file" \
        && bash -n "$tmp_file" && chmod 0755 "$tmp_file" && mv -f "$tmp_file" "$SCRIPT_PATH"; then
        info "脚本更新成功，正在重新加载..."
        sleep 1
        exec "$SCRIPT_PATH"
    else
        rm -f "$tmp_file"
        warn "脚本更新失败。"
    fi
}

show_menu() {
    clear || true
    echo -e "${CYAN}======================================================${PLAIN}"
    echo -e "${CYAN}        Mihomo 网络与 DNS 设置 (IPv6 / DNS)           ${PLAIN}"
    echo -e "${CYAN}======================================================${PLAIN}"
    show_status
    echo "------------------------------------------------------"
    echo -e "  ${YELLOW}1.${PLAIN} 关闭 Mihomo IPv6 (ipv6: false + 同步 dns.ipv6)"
    echo -e "  ${GREEN}2.${PLAIN} 开启 Mihomo IPv6 (ipv6: true  + 同步 dns.ipv6)"
    echo -e "  ${CYAN}3.${PLAIN} 配置 Mihomo DNS 解析 (DoH / UDP / 自定义 / 关闭)"
    echo -e "  ${CYAN}4.${PLAIN} 更新此脚本"
    echo -e "  ${CYAN}0.${PLAIN} 退出脚本"
    echo -e "${CYAN}======================================================${PLAIN}"
    local num
    read -rp "请输入选项 [0-4]: " num
    case "$num" in
        1) apply_with_rollback ipv6 "$CONFIG_FILE" off && success "已关闭 Mihomo IPv6。" ;;
        2) apply_with_rollback ipv6 "$CONFIG_FILE" on && success "已开启 Mihomo IPv6。" ;;
        3) interactive_dns_menu ;;
        4) update_script ;;
        0) info "再见！"; exit 0 ;;
        *) warn "无效选项。" ;;
    esac
    pause
}

main() {
    if [[ $# -eq 0 ]]; then
        pre_check
        install_self "$@"
        while true; do
            show_menu
        done
    fi

    local sub="$1"; shift
    case "$sub" in
        -h|--help|help)
            usage
            exit 0
            ;;
        status)
            show_status
            exit $?
            ;;
        ipv6)
            pre_check
            [[ $# -ge 1 ]] || die "用法: $(basename "$0") ipv6 <on|off>"
            apply_with_rollback ipv6 "$CONFIG_FILE" "$1" && success "Mihomo IPv6 已设置为: $1"
            exit $?
            ;;
        dns)
            pre_check
            [[ $# -ge 1 ]] || die "用法: $(basename "$0") dns <preset|set|off> ..."
            local action="$1"; shift
            case "$action" in
                preset)
                    [[ $# -ge 1 ]] || die "用法: $(basename "$0") dns preset <cf-google-doh|cf-google|quad9-doh|cn-doh>"
                    apply_with_rollback dns-preset "$CONFIG_FILE" "$1" && success "已应用 DNS 预设: $1"
                    ;;
                set)
                    [[ $# -ge 1 ]] || die "用法: $(basename "$0") dns set <server1,server2,...> [--bootstrap <ip1,ip2>]"
                    local servers="$1" boot=""
                    shift
                    while [[ $# -gt 0 ]]; do
                        case "$1" in
                            --bootstrap)
                                [[ $# -ge 2 ]] || die "--bootstrap 需要提供 IP 列表"
                                boot="$2"; shift 2
                                ;;
                            *)
                                die "未知参数: $1"
                                ;;
                        esac
                    done
                    apply_with_rollback dns-set "$CONFIG_FILE" "$servers" "$boot" && success "自定义 DNS 已生效。"
                    ;;
                off|disable|reset)
                    apply_with_rollback dns-off "$CONFIG_FILE" && success "已关闭自定义 DNS，恢复系统默认解析。"
                    ;;
                *)
                    die "未知 dns 子命令: $action（可选: preset / set / off）"
                    ;;
            esac
            exit $?
            ;;
        update)
            pre_check
            update_script
            exit $?
            ;;
        *)
            warn "未知子命令: $sub"
            usage >&2
            exit 1
            ;;
    esac
}

main "$@"
