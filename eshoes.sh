#!/bin/bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# ======================================================================
# E-Shoes 代理节点一键管理脚本 (v4.6.2 — 深度适配 Shoes v0.3.8+)
# 新增：主菜单独立 SOCKS5 出口管理模块 (默认安装不开启，完全不影响原有节点)
# 修复：GitHub 最新版本号探测移除致命 -I (HEAD) 请求，改用零限流 302 Location 提取 + 双栈/镜像多级兜底
# 修复：SS-2022 128-GCM (16B) 与 256-GCM (32B) 密钥长度自适应校验
# 强化：无损原子更新核心 (沙盒预检 --version 与 --dry-run 通过才替换，清理 licenses/ 残留)
# 修复：订阅链接节点名称标准 URL 编码 + 国旗 Emoji 4字节终端列宽精准对齐
# 修复：独立 98-shoes 系统调优配置，卸载时绝不误伤全局 BBR 配置 + 锁定 bindv6only=0
# 适配：Shoes v0.3.8 TLS SNI 规范化 (剥离末尾点号与非法纯十六进制后缀)
# ======================================================================

# ================== 颜色代码与风格统一 ==================
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
MAGENTA='\033[1;35m'
CYAN='\033[1;36m'
WHITE='\033[1;37m'
GRAY='\033[0;90m'
RESET='\033[0m'

LINE_HEAVY="${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
LINE_LIGHT="${GRAY}───────────────────────────────────────────────────────────────────${RESET}"

# ================== 常量定义 ==================
SHOES_BIN="/usr/local/bin/shoes"
SHOES_CONF_DIR="/etc/shoes"
SHOES_CONF_FILE="${SHOES_CONF_DIR}/config.yaml"
SHOES_LINK_FILE="${SHOES_CONF_DIR}/config.txt"
SHOES_ENV_FILE="${SHOES_CONF_DIR}/.env"
SYSTEMD_FILE="/etc/systemd/system/shoes.service"
IP_SYNC_BIN="/usr/local/bin/shoes-ip-sync"
IP_SYNC_SERVICE="/etc/systemd/system/shoes-ip-sync.service"
IP_SYNC_TIMER="/etc/systemd/system/shoes-ip-sync.timer"
LIMITS_CONF="/etc/security/limits.d/98-shoes-limits.conf"
SYSCTL_CONF="/etc/sysctl.d/98-shoes-tuning.conf"
SCRIPT_SOURCE="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
TMP_DIR="/tmp/shoesdl"
GH_DL_PREFIX="https://github.com"

# 默认 SS-2022 算法 (兼容外部 sed 替换为 2022-blake3-aes-128-gcm)
DEFAULT_SS_METHOD="2022-blake3-aes-256-gcm"

# 动态 IP 面板状态缓存变量
SYNC_V4_CHANGED=0
SYNC_V4_OLD=""
SYNC_V6_CHANGED=0
SYNC_V6_OLD=""
CACHED_LIVE_V4=""
CACHED_LIVE_V6=""

# 端口范围常量：严格限制在 20300 之后 (20301 - 60000)
PORT_MIN=20301
PORT_MAX=60000

# ================== Root 与基础依赖检查 ==================
require_root() {
    [[ $EUID -ne 0 ]] && { echo -e "${RED}错误：请使用 root 用户运行此脚本${RESET}"; exit 1; }
}

ensure_base_deps() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    command -v wget >/dev/null 2>&1 || missing+=("wget")
    command -v openssl >/dev/null 2>&1 || missing+=("openssl")
    command -v tar >/dev/null 2>&1 || missing+=("tar")
    if (( ${#missing[@]} > 0 )); then
        if command -v apt-get >/dev/null 2>&1; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y >/dev/null 2>&1 && apt-get install -y "${missing[@]}" ca-certificates >/dev/null 2>&1
        elif command -v yum >/dev/null 2>&1; then
            yum install -y "${missing[@]}" ca-certificates >/dev/null 2>&1
        elif command -v apk >/dev/null 2>&1; then
            apk add --no-cache "${missing[@]}" ca-certificates >/dev/null 2>&1
        fi
    fi
}

# ================== 辅助与编码排版函数 ==================
check_installed() { [[ -f "$SHOES_BIN" ]] && [[ -f "$SYSTEMD_FILE" ]]; }
check_running() { systemctl is-active --quiet shoes; }

get_local_version() {
    if [[ -x "$SHOES_BIN" ]]; then
        local ver
        ver=$("$SHOES_BIN" --version 2>/dev/null | awk 'NR==1 {sub(/^v/, "", $2); print $2}')
        [[ -n "$ver" ]] && echo "v${ver}" || echo "未知"
    else
        echo "未安装"
    fi
}

# 纯 Bash URI 编码 (保留安全 ASCII 字符，将中文/Emoji/空格转为 %XX，确保全客户端订阅兼容)
urlencode() {
    local LC_ALL=C
    local str="$1"
    local i c hex
    local out=""
    for (( i=0; i<${#str}; i++ )); do
        c="${str:i:1}"
        case "$c" in
            [a-zA-Z0-9._~-]) out+="$c" ;;
            *)
                printf -v hex '%%%02X' "'$c"
                out+="$hex"
                ;;
        esac
    done
    printf "%s" "$out"
}

# 生成 SOCKS5 随机用户名与高强度密码
generate_socks_user() {
    echo "ai$(openssl rand -hex 3)"
}

generate_socks_pass() {
    openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 16
}

# 根据 SS-2022 算法精准生成并校验对应字节长度的 Base64 密钥 (兼容 128-gcm=16B 与 256-gcm=32B)
generate_ss2022_key() {
    local cipher="$1"
    local key_bytes=32
    local expected_len=44
    if [[ "$cipher" == *"128"* ]]; then
        key_bytes=16
        expected_len=24
    fi

    local pw=""
    if [[ -x "${SHOES_BIN}" ]]; then
        pw=$("${SHOES_BIN}" generate-shadowsocks-2022-password --cipher "${cipher}" 2>/dev/null | tail -n 1 | awk '{print $NF}' | tr -d '\r\n[:space:]')
    fi
    if [[ ${#pw} -ne $expected_len ]]; then
        pw=$(openssl rand -base64 "$key_bytes" | tr -d '\r\n[:space:]')
    fi
    echo "$pw"
}

# 校验现有密钥长度是否匹配当前 SS-2022 算法
is_valid_ss2022_key() {
    local cipher="$1"
    local pw="$2"
    if [[ "$cipher" == *"128"* ]]; then
        [[ ${#pw} -eq 24 ]]
    else
        [[ ${#pw} -eq 44 ]]
    fi
}

# 计算包含 ANSI 颜色、CJK 汉字及 4 字节国旗/Emoji 的真实终端显示列宽
str_display_width() {
    local s clean_sym ascii_str non_ascii rem_chars rem_bytes
    s=$(printf "%b" "$1" | sed -E 's/\x1B\[[0-9;]*[a-zA-Z]//g')
    # 将单宽度的制表/状态符号归一为单字节 X
    clean_sym=$(printf "%s" "$s" | sed 's/[●○✔→—─━│╭╮╰╯├┤┬┴┼]/X/g')

    # 若系统存在 wc -L 且当前 locale 支持 UTF-8，优先用结合补偿算法精确计算
    ascii_str=$(LC_ALL=C printf "%s" "$clean_sym" | tr -cd '\000-\177')
    local ascii_len=${#ascii_str}
    non_ascii=$(LC_ALL=C printf "%s" "$clean_sym" | tr -d '\000-\177')
    if [[ -z "$non_ascii" ]]; then
        echo "$ascii_len"
        return
    fi

    # 区分 3 字节 CJK (每字符占 2 列) 与 4 字节 Emoji/区域指示符
    rem_chars=${#non_ascii}
    rem_bytes=$(LC_ALL=C printf "%s" "$non_ascii" | wc -c)
    local emoji4=$(( rem_bytes - 3 * rem_chars ))
    (( emoji4 < 0 )) && emoji4=0
    local cjk=$(( rem_chars - emoji4 ))
    (( cjk < 0 )) && cjk=0

    local wide_cols=$(( cjk * 2 + emoji4 * 2 ))
    if command -v python3 >/dev/null 2>&1 && (( emoji4 > 0 )); then
        local py_w
        py_w=$(python3 - "$clean_sym" <<'PY' 2>/dev/null
import sys, unicodedata
s = sys.argv[1]
w, i, n = 0, 0, len(s)
while i < n:
    cp = ord(s[i])
    if 0x1F1E6 <= cp <= 0x1F1FF and i + 1 < n and 0x1F1E6 <= ord(s[i+1]) <= 0x1F1FF:
        w += 2; i += 2; continue
    if cp in (0x200D, 0xFE0F):
        i += 1; continue
    eaw = unicodedata.east_asian_width(s[i])
    w += 2 if eaw in ('W', 'F') or cp >= 0x1F300 else 1
    i += 1
print(w)
PY
)
        if [[ "$py_w" =~ ^[0-9]+$ ]]; then
            echo "$py_w"
            return
        fi
    fi
    echo $(( ascii_len + wide_cols ))
}

# 按指定终端列宽填充单元格
pad_cell() {
    local text="$1"
    local target_w="$2"
    local w pad
    w=$(str_display_width "$text")
    pad=$(( target_w - w ))
    (( pad < 0 )) && pad=0
    printf "%b%*s" "$text" "$pad" ""
}

# 双栏状态行输出
print_kv_2col() {
    local left
    left=$(pad_cell "$1" 29)
    echo -e "  ${left}  ${GRAY}│${RESET}  $2"
}

# 3列表格行输出 (总宽 67 列)
print_ip_table_row() {
    local c1 c2 c3
    c1=$(pad_cell "$1" 8)
    c2=$(pad_cell "$2" 23)
    c3=$(pad_cell "$3" 24)
    echo -e "  ${GRAY}│${RESET} ${c1} ${GRAY}│${RESET} ${c2} ${GRAY}│${RESET} ${c3} ${GRAY}│${RESET}"
}

# 优雅缩写超长文本 / DDNS 域名 / IPv6 地址以适配表格列宽
shorten_middle() {
    local str="$1"
    local max_len="${2:-22}"
    [[ -z "$str" ]] && { echo ""; return; }
    if (( $(str_display_width "$str") <= max_len )); then
        echo "$str"
    else
        local half=$(( (max_len - 2) / 2 ))
        (( half < 2 )) && half=2
        echo "${str:0:$half}..${str: -$half}"
    fi
}

format_ipv6_short() {
    local ip="$1"
    local max_len="${2:-22}"
    [[ -z "$ip" ]] && { echo ""; return; }
    if (( ${#ip} <= max_len )); then
        echo "$ip"
    else
        local h t
        h=$(echo "$ip" | awk -F: '{print $1":"$2}')
        t=$(echo "$ip" | awk -F: '{print $(NF-1)":"$NF}')
        h="${h%:}"
        t="${t#:}"
        local res="${h}:..:${t}"
        if (( ${#res} > max_len )); then
            shorten_middle "$ip" "$max_len"
        else
            echo "$res"
        fi
    fi
}

compact_old_ipv4() {
    local old="$1"
    local new="$2"
    [[ -z "$old" ]] && { echo "首次记录"; return; }
    local o1 o2 o3 o4 n1 n2 n3 n4
    IFS='.' read -r o1 o2 o3 o4 <<< "$old"
    IFS='.' read -r n1 n2 n3 n4 <<< "$new"
    if [[ "$o1.$o2" == "$n1.$n2" ]]; then
        echo "原 .${o3}.${o4}"
    elif (( ${#old} <= 11 )); then
        echo "原 ${old}"
    else
        echo "原 ..${o3}.${o4}"
    fi
}

compact_old_ipv6() {
    local old="$1"
    [[ -z "$old" ]] && { echo "新分配"; return; }
    local t
    t=$(echo "$old" | awk -F: '{print $NF}')
    [[ -z "$t" ]] && t="0"
    echo "原 ..:${t:0:6}"
}

# 规范化并校验 TLS SNI 域名 (适配 Shoes v0.3.8: 去末尾点号，拒绝纯十六进制数字顶级域)
normalize_and_validate_sni() {
    local raw="$1"
    local cleaned
    cleaned=$(echo "$raw" | tr -d '[:space:]' | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##; s#\.*$##')
    [[ -z "$cleaned" ]] && return 1
    [[ "$cleaned" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z0-9-]+$ ]] || return 1
    local final_label="${cleaned##*.}"
    if [[ "$final_label" =~ ^(0[xX][0-9a-fA-F]+|[0-9]+)$ ]]; then
        return 1
    fi
    echo "$cleaned"
    return 0
}

# 检测端口是否被系统占用
is_port_used() {
    local port="$1"
    ss -tuln 2>/dev/null | awk '{print $5}' | grep -qE ":${port}$"
}

# 在 20301-60000 范围内获取未占用的随机端口
pick_random_port() {
    local rand_p
    while true; do
        rand_p=$(shuf -i ${PORT_MIN}-${PORT_MAX} -n 1)
        if ! is_port_used "$rand_p"; then
            echo "$rand_p"
            return
        fi
    done
}

# 为 VLESS 优先挑选 20300 之后的类 HTTPS 尾号端口，若均被占用则回退随机端口
pick_vless_port() {
    local alt_ports=(20443 21443 22443 23443 24443 25443 28443 30443 38443 44443 58443)
    local shuffled=($(shuf -e "${alt_ports[@]}"))
    for p in "${shuffled[@]}"; do
        if ! is_port_used "$p"; then
            echo "$p"
            return
        fi
    done
    pick_random_port
}

# ================== 增强型智能防火墙探测与自动放行模块 ==================
detect_firewall() {
    if command -v ufw >/dev/null 2>&1; then
        if LANG=C ufw status 2>/dev/null | grep -qiE "Status:\s*active" || \
           ufw status 2>/dev/null | grep -qE "激活|active" || \
           grep -qi "^ENABLED=yes" /etc/ufw/ufw.conf 2>/dev/null; then
            echo "ufw"
            return
        fi
    fi

    if command -v firewall-cmd >/dev/null 2>&1; then
        if systemctl is-active --quiet firewalld 2>/dev/null || firewall-cmd --state >/dev/null 2>&1; then
            echo "firewalld"
            return
        fi
    fi

    if command -v nft >/dev/null 2>&1; then
        local nft_rules
        nft_rules=$(nft list ruleset 2>/dev/null)
        if [[ -n "$nft_rules" ]] && echo "$nft_rules" | grep -q "hook input"; then
            if systemctl is-active --quiet nftables 2>/dev/null || \
               echo "$nft_rules" | grep -qiE "policy drop|policy reject|drop|reject"; then
                if ! command -v iptables >/dev/null 2>&1 || systemctl is-active --quiet nftables 2>/dev/null; then
                    echo "nftables"
                    return
                fi
            fi
        fi
    fi

    if command -v iptables >/dev/null 2>&1; then
        if iptables -S 2>/dev/null | grep -qE "^-P INPUT (DROP|REJECT)|-j (DROP|REJECT)|-j InstanceServices" || \
           systemctl is-active --quiet netfilter-persistent 2>/dev/null || \
           systemctl is-active --quiet iptables 2>/dev/null || \
           [[ -s /etc/iptables/rules.v4 ]] || [[ -s /etc/sysconfig/iptables ]]; then
            echo "iptables"
            return
        fi
    fi

    if command -v nft >/dev/null 2>&1; then
        if nft list ruleset 2>/dev/null | grep -q "hook input"; then
            echo "nftables"
            return
        fi
    fi

    echo "none"
}

fw_open_port() {
    local port="$1"
    local fw_type="$2"
    [[ -z "$port" ]] && return

    case "$fw_type" in
        ufw)
            ufw allow "${port}/tcp" comment 'Shoes-Proxy' >/dev/null 2>&1
            ufw allow "${port}/udp" comment 'Shoes-Proxy' >/dev/null 2>&1
            ;;
        firewalld)
            firewall-cmd --zone=public --add-port="${port}/tcp" --permanent >/dev/null 2>&1
            firewall-cmd --zone=public --add-port="${port}/udp" --permanent >/dev/null 2>&1
            ;;
        nftables)
            local nft_info
            nft_info=$(nft list ruleset 2>/dev/null | awk '/^table /{f=$2; t=$3} /hook input/{print f, t; exit}')
            if [[ -n "$nft_info" ]]; then
                local fam=$(echo "$nft_info" | awk '{print $1}')
                local tab=$(echo "$nft_info" | awk '{print $2}')
                local chn=$(nft list table "$fam" "$tab" 2>/dev/null | awk '/chain /{c=$2} /hook input/{print c; exit}')
                [[ -z "$chn" ]] && chn="input"
                nft insert rule "$fam" "$tab" "$chn" tcp dport "$port" counter accept comment \"Shoes-Proxy\" >/dev/null 2>&1
                nft insert rule "$fam" "$tab" "$chn" udp dport "$port" counter accept comment \"Shoes-Proxy\" >/dev/null 2>&1
            fi
            ;;
        iptables)
            for cmd in iptables ip6tables; do
                if command -v "$cmd" >/dev/null 2>&1; then
                    "$cmd" -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || "$cmd" -I INPUT 1 -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1
                    "$cmd" -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || "$cmd" -I INPUT 1 -p udp --dport "$port" -j ACCEPT >/dev/null 2>&1
                fi
            done
            ;;
    esac
}

fw_close_port() {
    local port="$1"
    local fw_type="$2"
    [[ -z "$port" ]] && return

    case "$fw_type" in
        ufw)
            ufw delete allow "${port}/tcp" >/dev/null 2>&1
            ufw delete allow "${port}/udp" >/dev/null 2>&1
            ;;
        firewalld)
            firewall-cmd --zone=public --remove-port="${port}/tcp" --permanent >/dev/null 2>&1
            firewall-cmd --zone=public --remove-port="${port}/udp" --permanent >/dev/null 2>&1
            ;;
        nftables)
            local nft_info
            nft_info=$(nft list ruleset 2>/dev/null | awk '/^table /{f=$2; t=$3} /hook input/{print f, t; exit}')
            if [[ -n "$nft_info" ]]; then
                local fam=$(echo "$nft_info" | awk '{print $1}')
                local tab=$(echo "$nft_info" | awk '{print $2}')
                local chn=$(nft list table "$fam" "$tab" 2>/dev/null | awk '/chain /{c=$2} /hook input/{print c; exit}')
                [[ -z "$chn" ]] && chn="input"
                local handles
                handles=$(nft -a list chain "$fam" "$tab" "$chn" 2>/dev/null | grep -E "dport ${port} .*Shoes-Proxy" | awk '{print $NF}')
                for h in $handles; do
                    nft delete rule "$fam" "$tab" "$chn" handle "$h" >/dev/null 2>&1
                done
            fi
            ;;
        iptables)
            for cmd in iptables ip6tables; do
                if command -v "$cmd" >/dev/null 2>&1; then
                    while "$cmd" -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; do
                        "$cmd" -D INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1
                    done
                    while "$cmd" -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null; do
                        "$cmd" -D INPUT -p udp --dport "$port" -j ACCEPT >/dev/null 2>&1
                    done
                fi
            done
            ;;
    esac
}

fw_reload_save() {
    local fw_type="$1"
    case "$fw_type" in
        ufw)
            ufw reload >/dev/null 2>&1
            ;;
        firewalld)
            firewall-cmd --reload >/dev/null 2>&1
            ;;
        nftables)
            if [[ -w /etc/nftables.conf ]] && systemctl is-active --quiet nftables 2>/dev/null; then
                nft list ruleset > /etc/nftables.conf 2>/dev/null
            fi
            ;;
        iptables)
            command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save >/dev/null 2>&1
            command -v service >/dev/null 2>&1 && service iptables save >/dev/null 2>&1
            if [[ -d /etc/iptables ]]; then
                iptables-save > /etc/iptables/rules.v4 2>/dev/null
                command -v ip6tables-save >/dev/null 2>&1 && ip6tables-save > /etc/iptables/rules.v6 2>/dev/null
            fi
            ;;
    esac
}

sync_firewall_ports() {
    local old_ss="$1"
    local old_vless="$2"
    local old_anytls="$3"
    local old_socks="$4"

    local active_ports=("$SS_PORT" "$VLESS_PORT" "$ANYTLS_PORT")
    if [[ "${SOCKS_ENABLED}" == "1" ]] && [[ -n "${SOCKS_PORT}" ]]; then
        active_ports+=("$SOCKS_PORT")
    fi

    local active_str="${active_ports[*]}"
    active_str="${active_str// /, }"

    echo -e "${YELLOW}--> 正在探测本机防火墙状态...${RESET}"
    local fw_type
    fw_type=$(detect_firewall)

    if [[ "$fw_type" == "none" ]]; then
        echo -e "${GREEN}未检测到启用中的拦截型防火墙 (默认策略为全放行)。${RESET}"
        if command -v iptables >/dev/null 2>&1; then
            for new_p in "${active_ports[@]}"; do
                fw_open_port "$new_p" "iptables"
            done
            echo -e "${CYAN}--> 已通过 iptables 写入底层端口放行规则 (${active_str})${RESET}"
        fi
        return
    fi

    echo -e "${CYAN}--> 检测到活动防火墙: [${fw_type}]，正在同步节点端口放行规则...${RESET}"

    for old_p in "$old_ss" "$old_vless" "$old_anytls" "$old_socks"; do
        [[ -z "$old_p" ]] && continue
        local still_active=0
        for act_p in "${active_ports[@]}"; do
            if [[ "$old_p" == "$act_p" ]]; then
                still_active=1
                break
            fi
        done
        if [[ "$still_active" -eq 0 ]]; then
            fw_close_port "$old_p" "$fw_type"
            echo -e "  - 已移除旧端口防火墙放行规则: ${YELLOW}${old_p}${RESET} (TCP/UDP)"
        fi
    done

    for new_p in "${active_ports[@]}"; do
        fw_open_port "$new_p" "$fw_type"
    done

    fw_reload_save "$fw_type"
    echo -e "${GREEN}防火墙 (${fw_type}) 已成功放行端口: ${active_str} (TCP/UDP)${RESET}"
}

# === 强制系统时间同步 ===
sync_system_time() {
    echo -e "${YELLOW}--> 正在强制同步服务器时间 (SS-2022 要求时间误差 <30 秒)...${RESET}"
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-ntp true >/dev/null 2>&1
    fi
    if command -v apt-get >/dev/null 2>&1 && ! command -v chronyc >/dev/null 2>&1; then
        apt-get update -y >/dev/null 2>&1
        apt-get install -y chrony >/dev/null 2>&1
    fi
    systemctl restart chronyd >/dev/null 2>&1 || systemctl restart chrony >/dev/null 2>&1 || true
    command -v chronyc >/dev/null 2>&1 && chronyc makestep >/dev/null 2>&1 || true
    echo -e "${GREEN}时间同步完成，当前服务器时间: $(date)${RESET}"
}

# === 加固版智能动态公网 IP 获取 ===
get_public_ipv4() {
    local ip=""
    local urls=(
        "https://api-ipv4.ip.sb/ip"
        "http://ip.sb"
        "https://4.ipw.cn"
        "https://api.ipify.org"
        "https://ipv4.icanhazip.com"
        "http://checkip.amazonaws.com"
        "http://ifconfig.me/ip"
    )
    for url in "${urls[@]}"; do
        ip=$(curl -fsSL -4 -A "Mozilla/5.0" --connect-timeout 3 --max-time 5 -H "Cache-Control: no-cache" "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    echo ""
}

get_public_ipv6() {
    ip -6 addr show scope global 2>/dev/null | grep -q "inet6" || { echo ""; return 0; }
    local ip=""
    local urls=(
        "https://api-ipv6.ip.sb/ip"
        "https://6.ipw.cn"
        "https://v6.ident.me"
        "https://ipv6.icanhazip.com"
        "https://api6.ipify.org"
    )
    for url in "${urls[@]}"; do
        ip=$(curl -fsSL -6 -A "Mozilla/5.0" --connect-timeout 3 --max-time 4 -H "Cache-Control: no-cache" "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if [[ "$ip" == *":"* ]] && [[ "$ip" =~ ^[0-9a-
