#!/bin/bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# ======================================================================
# E-Shoes 代理节点一键管理脚本 (v4.6.10 — 全局居中排版与菜单归组优化版)
# 优化：原生 ESC 颜色 + 单次 LC_ALL=C 零 locale 抖动宽度引擎，毫秒级响应
# 优化：/run/shoes-core-ver.cache 30分钟持久化 + 已部署节点启动 ~30ms 瞬开
# 优化：PC/手机双端自适应卡片 + 全局标题居中对齐 (ui_title_center)
# 新增：服务菜单 [6] 展示 AnyTLS 证书有效期，[7] 一键查看证书详情归组
# ======================================================================

# ================== 颜色代码与风格统一 ==================
RED=$'\033[1;31m'
GREEN=$'\033[1;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[1;34m'
MAGENTA=$'\033[1;35m'
CYAN=$'\033[1;36m'
WHITE=$'\033[1;37m'
GRAY=$'\033[0;90m'
RESET=$'\033[0m'

LINE_HEAVY_67="${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
LINE_LIGHT_67="${GRAY}───────────────────────────────────────────────────────────────────${RESET}"
LINE_HEAVY="$LINE_HEAVY_67"
LINE_LIGHT="$LINE_LIGHT_67"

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
LOCK_FILE="/run/shoes-manage.lock"
CORE_VER_CACHE="/run/shoes-core-ver.cache"
IP_SYNC_VER="4.6.10"
SHOES_USER="shoes"
GH_DL_PREFIX="https://github.com"

# 默认 SS-2022 算法 (兼容外部 sed 替换为 2022-blake3-aes-128-gcm)
DEFAULT_SS_METHOD="2022-blake3-aes-256-gcm"

# 动态 IP 与内核版本状态缓存变量
SYNC_V4_CHANGED=0
SYNC_V4_OLD=""
SYNC_V6_CHANGED=0
SYNC_V6_OLD=""
CACHED_LIVE_V4=""
CACHED_LIVE_V6=""
CACHED_LATEST_VER=""
CORE_UPDATE_STATE=""
CORE_CHECK_TS=0
CACHED_FW_STATUS=""
CACHED_LOCAL_VER=""
CACHED_TIMER_ACTIVE=""
CACHED_CERT_LOADED=0
CACHED_CERT_PC=""
CACHED_CERT_MOBILE=""
TERM_COLS=80
UI_NARROW=0
UI_W=67
UI_BUF=""
UI_BUFFERED=0
LOCK_DEPTH=0
ACTIVE_TMP_PATHS=()

now_epoch_to_reply() {
    if ! printf -v REPLY '%(%s)T' -1 2>/dev/null; then
        REPLY=$(date +%s 2>/dev/null || echo 0)
    fi
}

invalidate_ui_caches() {
    CACHED_FW_STATUS=""
    CACHED_LOCAL_VER=""
    CACHED_TIMER_ACTIVE=""
    CACHED_CERT_LOADED=0
    CACHED_CERT_PC=""
    CACHED_CERT_MOBILE=""
}

detect_term_width() {
    local sz="" cols=""
    if [[ -r /dev/tty ]] && sz=$(stty size </dev/tty 2>/dev/null); then
        cols="${sz#* }"
    fi
    if [[ ! "$cols" =~ ^[0-9]+$ || "$cols" -le 0 ]]; then
        cols="${COLUMNS:-80}"
    fi
    [[ ! "$cols" =~ ^[0-9]+$ || "$cols" -le 0 ]] && cols=80
    TERM_COLS=$cols
}

ui_prepare_layout() {
    detect_term_width
    if (( TERM_COLS < 68 )); then
        UI_NARROW=1
        UI_W=$(( TERM_COLS - 1 ))
        (( UI_W < 34 )) && UI_W=34
        (( UI_W > 66 )) && UI_W=66
        local h="" l=""
        printf -v h '%*s' "$UI_W" ''
        l="${h// /─}"
        h="${h// /━}"
        LINE_HEAVY="${CYAN}${h}${RESET}"
        LINE_LIGHT="${GRAY}${l}${RESET}"
    else
        UI_NARROW=0
        UI_W=67
        LINE_HEAVY="$LINE_HEAVY_67"
        LINE_LIGHT="$LINE_LIGHT_67"
    fi
}

ui_reset() {
    ui_prepare_layout
    UI_BUF=""
    UI_BUFFERED=1
}

ui_line() {
    if (( UI_BUFFERED == 1 )); then
        UI_BUF+="$1"$'\n'
    else
        printf '%s\n' "$1"
    fi
}

ui_flush() {
    UI_BUFFERED=0
    if [[ -t 1 ]]; then
        printf '\033[2J\033[H%s' "$UI_BUF"
    else
        printf '%s' "$UI_BUF"
    fi
    UI_BUF=""
}

ui_title_center() {
    local title="$1"
    local pad=0 spaces=""
    str_display_width_to_reply "$title"
    if (( UI_W > REPLY )); then
        pad=$(( (UI_W - REPLY) / 2 ))
        printf -v spaces '%*s' "$pad" ''
    fi
    ui_line "${spaces}${title}"
}

register_tmp_path() {
    ACTIVE_TMP_PATHS+=("$1")
}

cleanup_tmp_path() {
    local target="$1"
    [[ -z "$target" ]] && return 0
    rm -rf "$target" 2>/dev/null || true
    local kept=() p
    for p in "${ACTIVE_TMP_PATHS[@]}"; do
        [[ "$p" != "$target" && -n "$p" ]] && kept+=("$p")
    done
    ACTIVE_TMP_PATHS=("${kept[@]}")
}

cleanup_on_exit() {
    local p
    for p in "${ACTIVE_TMP_PATHS[@]}"; do
        [[ -n "$p" && -e "$p" ]] && rm -rf "$p" 2>/dev/null || true
    done
}
trap cleanup_on_exit EXIT

wait_service_active() {
    local tries=0
    while (( tries < 10 )); do
        if check_running; then
            sleep 0.3
            check_running && return 0
        fi
        sleep 0.2
        tries=$((tries + 1))
    done
    check_running
}

# 端口范围常量：严格限制在 20300 之后 (20301 - 60000)
PORT_MIN=20301
PORT_MAX=60000

# ================== Root 与基础依赖检查 ==================
require_root() {
    [[ $EUID -ne 0 ]] && { echo -e "${RED}错误：请使用 root 用户运行此脚本${RESET}"; exit 1; }
}

require_systemd() {
    if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
        echo -e "${RED}错误：当前系统未运行 systemd，本脚本暂不支持非 systemd 环境！${RESET}"
        exit 1
    fi
}

ensure_base_deps() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    command -v openssl >/dev/null 2>&1 || missing+=("openssl")
    command -v tar >/dev/null 2>&1 || missing+=("tar")
    command -v flock >/dev/null 2>&1 || missing+=("util-linux")

    if command -v apt-get >/dev/null 2>&1; then
        command -v ss >/dev/null 2>&1 || missing+=("iproute2")
        if (( ${#missing[@]} > 0 )); then
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y >/dev/null 2>&1 && apt-get install -y "${missing[@]}" ca-certificates >/dev/null 2>&1
        fi
    elif command -v dnf >/dev/null 2>&1; then
        command -v ss >/dev/null 2>&1 || missing+=("iproute")
        if (( ${#missing[@]} > 0 )); then
            dnf install -y "${missing[@]}" ca-certificates >/dev/null 2>&1
        fi
    elif command -v yum >/dev/null 2>&1; then
        command -v ss >/dev/null 2>&1 || missing+=("iproute")
        if (( ${#missing[@]} > 0 )); then
            yum install -y "${missing[@]}" ca-certificates >/dev/null 2>&1
        fi
    fi
}

# ================== 文件锁与安全序列化工具 ==================
acquire_lock() {
    if (( LOCK_DEPTH > 0 )); then
        LOCK_DEPTH=$((LOCK_DEPTH + 1))
        return 0
    fi
    if command -v flock >/dev/null 2>&1; then
        mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
        exec 200>"$LOCK_FILE"
        if ! flock -w 30 -x 200; then
            exec 200>&- 2>/dev/null || true
            echo -e "${RED}错误：获取配置锁超时，可能有另一进程正在操作！${RESET}" >&2
            return 1
        fi
    fi
    LOCK_DEPTH=1
}

release_lock() {
    if (( LOCK_DEPTH <= 0 )); then
        return 0
    fi
    LOCK_DEPTH=$((LOCK_DEPTH - 1))
    if (( LOCK_DEPTH == 0 )) && command -v flock >/dev/null 2>&1; then
        flock -u 200 2>/dev/null || true
        exec 200>&- 2>/dev/null || true
    fi
}

# 安全单引号转义，写入 .env（彻底防止命令注入与变量展开）
env_quote() {
    local v="$1"
    v=$(printf "%s" "$v" | tr -d '\r\n')
    local esc
    esc=$(printf "%s\n" "$v" | sed "s/'/'\\\\''/g")
    printf "'%s'" "$esc"
}

# 安全 YAML 单引号转义，写入 config.yaml
yaml_quote() {
    local v="$1"
    v=$(printf "%s" "$v" | tr -d '\r\n')
    local esc
    esc=$(printf "%s\n" "$v" | sed "s/'/''/g")
    printf "'%s'" "$esc"
}

load_env_file() {
    [[ ! -f "${SHOES_ENV_FILE}" ]] && return 1
    UUID="" PRIVATE_KEY="" PUBLIC_KEY="" SHID=""
    SS_METHOD="" SS_PASSWORD="" VLESS_PORT="" ANYTLS_PORT="" SS_PORT=""
    HOST_NAME="" SNI="" ANYTLS_SNI="" ANYTLS_PASS="" CONNECT_HOST=""
    LAST_IPV4="" LAST_IPV6=""
    SOCKS_ENABLED="" SOCKS_PORT="" SOCKS_USER="" SOCKS_PASS=""
    # shellcheck disable=SC1090
    source "${SHOES_ENV_FILE}"
    [[ -z "$ANYTLS_SNI" ]] && ANYTLS_SNI="cdn.cloudflare.net"
    [[ -z "$ANYTLS_PASS" ]] && ANYTLS_PASS="${PUBLIC_KEY}"
    [[ -z "$SOCKS_ENABLED" ]] && SOCKS_ENABLED="0"
    [[ -z "$SS_METHOD" ]] && SS_METHOD="${DEFAULT_SS_METHOD}"
    return 0
}

get_env_val() {
    local key="$1"
    [[ "$key" =~ ^[A-Z0-9_]+$ ]] || return 1
    [[ ! -f "${SHOES_ENV_FILE}" ]] && return 0
    (
        unset "$key"
        # shellcheck disable=SC1090
        source "${SHOES_ENV_FILE}" 2>/dev/null || exit 0
        printf '%s' "${!key:-}"
    )
}

# ================== 用户与权限管理 ==================
has_shoes_user_and_group() {
    id -u "${SHOES_USER}" >/dev/null 2>&1 && getent group "${SHOES_USER}" >/dev/null 2>&1
}

ensure_shoes_user() {
    if has_shoes_user_and_group; then
        return 0
    fi
    if ! getent group "${SHOES_USER}" >/dev/null 2>&1; then
        if command -v groupadd >/dev/null 2>&1; then
            groupadd --system "${SHOES_USER}" >/dev/null 2>&1 || true
        elif command -v addgroup >/dev/null 2>&1; then
            addgroup --system "${SHOES_USER}" >/dev/null 2>&1 || true
        fi
    fi
    local nologin_shell="/usr/sbin/nologin"
    [[ ! -x "$nologin_shell" ]] && nologin_shell="/sbin/nologin"
    [[ ! -x "$nologin_shell" ]] && nologin_shell="/bin/false"
    if ! id -u "${SHOES_USER}" >/dev/null 2>&1; then
        if command -v useradd >/dev/null 2>&1; then
            if getent group "${SHOES_USER}" >/dev/null 2>&1; then
                useradd --system -g "${SHOES_USER}" --no-create-home --shell "$nologin_shell" "${SHOES_USER}" >/dev/null 2>&1 || true
            else
                useradd --system --no-create-home --shell "$nologin_shell" "${SHOES_USER}" >/dev/null 2>&1 || true
            fi
        elif command -v adduser >/dev/null 2>&1; then
            adduser --system --group --no-create-home --shell "$nologin_shell" "${SHOES_USER}" >/dev/null 2>&1 || true
        fi
    fi
    has_shoes_user_and_group
}

get_service_user() {
    if has_shoes_user_and_group; then
        echo "${SHOES_USER}"
    else
        echo "root"
    fi
}

apply_conf_permissions() {
    mkdir -p "${SHOES_CONF_DIR}"
    if has_shoes_user_and_group; then
        chown root:"${SHOES_USER}" "${SHOES_CONF_DIR}" 2>/dev/null || true
        chmod 750 "${SHOES_CONF_DIR}" 2>/dev/null || true
        for f in "${SHOES_CONF_FILE}" "${SHOES_CONF_DIR}/cert.pem" "${SHOES_CONF_DIR}/key.pem"; do
            if [[ -f "$f" ]]; then
                chown root:"${SHOES_USER}" "$f" 2>/dev/null || true
                chmod 640 "$f" 2>/dev/null || true
            fi
        done
    else
        chown root:root "${SHOES_CONF_DIR}" 2>/dev/null || true
        chmod 700 "${SHOES_CONF_DIR}" 2>/dev/null || true
        for f in "${SHOES_CONF_FILE}" "${SHOES_CONF_DIR}/cert.pem" "${SHOES_CONF_DIR}/key.pem"; do
            if [[ -f "$f" ]]; then
                chown root:root "$f" 2>/dev/null || true
                chmod 600 "$f" 2>/dev/null || true
            fi
        done
    fi
    for f in "${SHOES_ENV_FILE}" "${SHOES_LINK_FILE}"; do
        if [[ -f "$f" ]]; then
            chown root:root "$f" 2>/dev/null || true
            chmod 600 "$f" 2>/dev/null || true
        fi
    done
}

write_systemd_service() {
    local svc_user
    svc_user=$(get_service_user)
    local is_container=0
    systemd-detect-virt --container >/dev/null 2>&1 && is_container=1
    local tmp_svc="${SYSTEMD_FILE}.tmp.$$"

    if [[ "$svc_user" == "${SHOES_USER}" ]]; then
        if [[ "$is_container" -eq 0 ]]; then
            cat > "$tmp_svc" <<EOF
[Unit]
Description=Shoes Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SHOES_USER}
Group=${SHOES_USER}
WorkingDirectory=${SHOES_CONF_DIR}
Environment="RUST_LOG=error,shoes::tcp::tcp_server=off"
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadOnlyPaths=${SHOES_CONF_DIR}
ExecStartPre=${SHOES_BIN} --dry-run ${SHOES_CONF_FILE}
ExecStart=${SHOES_BIN} ${SHOES_CONF_FILE}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
        else
            cat > "$tmp_svc" <<EOF
[Unit]
Description=Shoes Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SHOES_USER}
Group=${SHOES_USER}
WorkingDirectory=${SHOES_CONF_DIR}
Environment="RUST_LOG=error,shoes::tcp::tcp_server=off"
NoNewPrivileges=true
ExecStartPre=${SHOES_BIN} --dry-run ${SHOES_CONF_FILE}
ExecStart=${SHOES_BIN} ${SHOES_CONF_FILE}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
        fi
    else
        cat > "$tmp_svc" <<EOF
[Unit]
Description=Shoes Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${SHOES_CONF_DIR}
Environment="RUST_LOG=error,shoes::tcp::tcp_server=off"
ExecStartPre=${SHOES_BIN} --dry-run ${SHOES_CONF_FILE}
ExecStart=${SHOES_BIN} ${SHOES_CONF_FILE}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    fi
    chmod 644 "$tmp_svc"
    mv -f "$tmp_svc" "${SYSTEMD_FILE}"
}

# ================== 辅助、内核版本检测与编码排版函数 ==================
check_installed() { [[ -f "$SHOES_BIN" ]] && [[ -f "$SYSTEMD_FILE" ]]; }
check_running() { systemctl is-active --quiet shoes; }

get_local_version() {
    if [[ -x "$SHOES_BIN" ]]; then
        local ver
        ver=$("$SHOES_BIN" --version 2>/dev/null | head -n 1 | grep -oE '[0-9]+\.[0-9]+([.0-9A-Za-z_-]*)' | head -n 1)
        [[ -n "$ver" ]] && echo "v${ver}" || echo "未知"
    else
        echo "未安装"
    fi
}

get_local_version_cached() {
    if [[ -z "$CACHED_LOCAL_VER" ]]; then
        CACHED_LOCAL_VER=$(get_local_version)
    fi
}

get_cert_expiry_cached() {
    if (( CACHED_CERT_LOADED == 1 )); then
        return 0
    fi
    local cert_file="${SHOES_CONF_DIR}/cert.pem"
    if [[ ! -f "$cert_file" ]]; then
        CACHED_CERT_PC="${GRAY}(未生成)${RESET}"
        CACHED_CERT_MOBILE="${GRAY}(未生成)${RESET}"
        CACHED_CERT_LOADED=1
        return 0
    fi

    local end_raw end_ts="" end_date="" rem_days
    end_raw=$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')
    if [[ -n "$end_raw" ]]; then
        end_ts=$(date -d "$end_raw" +%s 2>/dev/null || true)
    fi
    if [[ "$end_ts" =~ ^[0-9]+$ ]]; then
        if ! printf -v end_date '%(%Y-%m-%d)T' "$end_ts" 2>/dev/null; then
            end_date=$(date -d "@$end_ts" '+%Y-%m-%d' 2>/dev/null || echo "$end_raw")
        fi
        now_epoch_to_reply
        rem_days=$(( (end_ts - REPLY) / 86400 ))
        if (( rem_days < 0 )); then
            CACHED_CERT_PC="${RED}(已过期, ${end_date})${RESET}"
            CACHED_CERT_MOBILE="${RED}(已过期)${RESET}"
        elif (( rem_days <= 30 )); then
            CACHED_CERT_PC="${YELLOW}(剩${rem_days}天, ${end_date})${RESET}"
            CACHED_CERT_MOBILE="${YELLOW}(剩${rem_days}天)${RESET}"
        else
            CACHED_CERT_PC="${GREEN}(剩${rem_days}天, ${end_date})${RESET}"
            CACHED_CERT_MOBILE="${GREEN}(剩${rem_days}天)${RESET}"
        fi
    elif [[ -n "$end_raw" ]]; then
        CACHED_CERT_PC="${CYAN}(至 ${end_raw})${RESET}"
        CACHED_CERT_MOBILE="${CYAN}(有效)${RESET}"
    else
        CACHED_CERT_PC="${YELLOW}(读取失败)${RESET}"
        CACHED_CERT_MOBILE="${YELLOW}(异常)${RESET}"
    fi
    CACHED_CERT_LOADED=1
}

is_valid_semver_tag() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+([.0-9A-Za-z_-]*)$ ]]
}

# 语义化版本比较: 若 $1 > $2 返回 0，否则返回 1
version_gt() {
    local v1="${1#v}" v2="${2#v}"
    v1="${v1#V}"
    v2="${v2#V}"
    v1="${v1%%+*}"
    v2="${v2%%+*}"
    [[ -z "$v1" || -z "$v2" ]] && return 1
    [[ "$v1" == "$v2" ]] && return 1

    local v1_main="${v1%%-*}" v2_main="${v2%%-*}"
    local v1_pre="" v2_pre=""
    [[ "$v1" == *-* ]] && v1_pre="${v1#*-}"
    [[ "$v2" == *-* ]] && v2_pre="${v2#*-}"

    local IFS='.'
    local p1 p2
    read -ra p1 <<< "$v1_main"
    read -ra p2 <<< "$v2_main"

    local max_len=${#p1[@]}
    (( ${#p2[@]} > max_len )) && max_len=${#p2[@]}

    local i a b
    for (( i=0; i<max_len; i++ )); do
        a="${p1[$i]:-0}"
        b="${p2[$i]:-0}"
        if [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ ]]; then
            (( 10#$a > 10#$b )) && return 0
            (( 10#$a < 10#$b )) && return 1
        else
            [[ "$a" > "$b" ]] && return 0
            [[ "$a" < "$b" ]] && return 1
        fi
    done

    if [[ -z "$v1_pre" && -n "$v2_pre" ]]; then
        return 0
    elif [[ -n "$v1_pre" && -z "$v2_pre" ]]; then
        return 1
    elif [[ -n "$v1_pre" && -n "$v2_pre" ]]; then
        [[ "$v1_pre" > "$v2_pre" ]] && return 0
    fi
    return 1
}

fetch_latest_version_quiet() {
    local loc_ver="" hdr_out="" rc=0
    hdr_out=$(curl -sSI --connect-timeout 2 --max-time 3 \
        "https://github.com/cfal/shoes/releases/latest" 2>/dev/null) || rc=$?
    if (( rc == 6 || rc == 7 || rc == 28 )); then
        return 1
    fi
    loc_ver=$(printf '%s\n' "$hdr_out" \
        | grep -i '^location:' | tail -n 1 | tr -d '\r\n[:space:]' \
        | awk -F'/releases/tag/' '{print $2}' | sed 's/^v//; s/[/?#].*//')
    if is_valid_semver_tag "$loc_ver"; then
        echo "$loc_ver"
        return 0
    fi

    loc_ver=$(curl -fsSL -H "Accept: application/vnd.github+json" -A "eshoes-updater/4.6.10" \
        --connect-timeout 2 --max-time 3 \
        "https://api.github.com/repos/cfal/shoes/releases/latest" 2>/dev/null \
        | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v?[^"]+"' | head -n 1 \
        | sed -E 's/.*"v?([^"]+)"/\1/' | tr -d '\r\n[:space:]')
    if is_valid_semver_tag "$loc_ver"; then
        echo "$loc_ver"
        return 0
    fi
    return 1
}

load_core_ver_cache() {
    [[ -r "$CORE_VER_CACHE" ]] || return 1
    local c_ts="" c_ver=""
    IFS=' ' read -r c_ts c_ver < "$CORE_VER_CACHE" 2>/dev/null || return 1
    [[ "$c_ts" =~ ^[0-9]+$ ]] || return 1
    CORE_CHECK_TS="$c_ts"
    if [[ -n "$c_ver" ]] && is_valid_semver_tag "$c_ver"; then
        CACHED_LATEST_VER="$c_ver"
    fi
    return 0
}

save_core_ver_cache() {
    local ts="${1:-0}" ver="${2:-}"
    [[ "$ts" =~ ^[0-9]+$ ]] || return 1
    if [[ -n "$ver" ]] && ! is_valid_semver_tag "$ver"; then
        ver=""
    fi
    local tmp_c="${CORE_VER_CACHE}.tmp.$$"
    mkdir -p "$(dirname "$CORE_VER_CACHE")" 2>/dev/null || true
    if printf '%s %s\n' "$ts" "$ver" > "$tmp_c" 2>/dev/null; then
        chmod 600 "$tmp_c" 2>/dev/null || true
        mv -f "$tmp_c" "$CORE_VER_CACHE" 2>/dev/null || rm -f "$tmp_c"
    else
        rm -f "$tmp_c"
    fi
}

refresh_core_update_state() {
    get_local_version_cached
    local ver_str="$CACHED_LOCAL_VER" local_ver
    if [[ "$ver_str" == "未安装" ]]; then
        CORE_UPDATE_STATE="not_installed"
        return 0
    fi
    local_ver="${ver_str#v}"
    if [[ -z "$CACHED_LATEST_VER" || "$ver_str" == "未知" ]]; then
        CORE_UPDATE_STATE="unknown"
        return 0
    fi
    if version_gt "$CACHED_LATEST_VER" "$local_ver"; then
        CORE_UPDATE_STATE="outdated"
    elif version_gt "$local_ver" "$CACHED_LATEST_VER"; then
        CORE_UPDATE_STATE="ahead"
    else
        CORE_UPDATE_STATE="latest"
    fi
}

check_core_update() {
    local force="${1:-0}"
    now_epoch_to_reply
    local now="$REPLY"
    if [[ "$force" != "1" && "$CORE_CHECK_TS" -eq 0 ]]; then
        load_core_ver_cache || true
    fi
    if [[ "$force" != "1" && "$CORE_CHECK_TS" -gt 0 && $(( now - CORE_CHECK_TS )) -lt 1800 ]]; then
        refresh_core_update_state
        return 0
    fi
    local fetched
    fetched=$(fetch_latest_version_quiet) || true
    CORE_CHECK_TS="$now"
    if [[ -n "$fetched" ]]; then
        CACHED_LATEST_VER="$fetched"
    fi
    save_core_ver_cache "$CORE_CHECK_TS" "$CACHED_LATEST_VER"
    refresh_core_update_state
}

format_core_ver_disp_to_reply() {
    local ver_str="$1"
    local candidate
    case "$CORE_UPDATE_STATE" in
        not_installed)
            if [[ -n "$CACHED_LATEST_VER" ]]; then
                candidate="${YELLOW}未安装${RESET} ${GRAY}(v${CACHED_LATEST_VER})${RESET}"
                str_display_width_to_reply "$candidate"
                if (( REPLY <= 18 )); then
                    REPLY="$candidate"
                    return
                fi
            fi
            REPLY="${YELLOW}未安装${RESET}"
            ;;
        outdated)
            candidate="${YELLOW}${ver_str}${RESET} ${GREEN}→ v${CACHED_LATEST_VER}${RESET}"
            str_display_width_to_reply "$candidate"
            if (( REPLY <= 18 )); then
                REPLY="$candidate"
            else
                REPLY="${YELLOW}${ver_str}${RESET} ${GREEN}(可更新)${RESET}"
            fi
            ;;
        latest)
            REPLY="${CYAN}${ver_str}${RESET} ${GREEN}(最新)${RESET}"
            ;;
        ahead)
            REPLY="${CYAN}${ver_str}${RESET} ${CYAN}(超前)${RESET}"
            ;;
        *)
            if [[ "$ver_str" == "未安装" ]]; then
                REPLY="${YELLOW}${ver_str}${RESET}"
            else
                REPLY="${CYAN}${ver_str}${RESET}"
            fi
            ;;
    esac
}

render_core_update_banner() {
    local in_service_menu="${1:-0}"
    [[ "$CORE_UPDATE_STATE" == "outdated" && -n "$CACHED_LATEST_VER" ]] || return 0
    get_local_version_cached
    local ver_str="$CACHED_LOCAL_VER"
    if (( UI_NARROW == 1 )); then
        if [[ "$in_service_menu" == "1" ]]; then
            ui_line "  ${YELLOW}↑ 新内核 ${WHITE}${ver_str}${YELLOW} → ${GREEN}v${CACHED_LATEST_VER}${YELLOW} ([1]升级)${RESET}"
        else
            ui_line "  ${YELLOW}↑ 新内核 ${WHITE}${ver_str}${YELLOW} → ${GREEN}v${CACHED_LATEST_VER}${YELLOW} ([3]→[1])${RESET}"
        fi
    else
        if [[ "$in_service_menu" == "1" ]]; then
            ui_line "  ${YELLOW}↑ 发现 Shoes 新内核: ${WHITE}${ver_str}${YELLOW} → ${GREEN}v${CACHED_LATEST_VER}${YELLOW}，请选择 [1] 立即无损升级！${RESET}"
        else
            ui_line "  ${YELLOW}↑ 发现 Shoes 新内核: ${WHITE}${ver_str}${YELLOW} → ${GREEN}v${CACHED_LATEST_VER}${YELLOW}，请进 [3]→[1] 无损升级！${RESET}"
        fi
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

# 生成随机凭据与 UUID
generate_uuid() {
    local u=""
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        u=$(cat /proc/sys/kernel/random/uuid 2>/dev/null | tr -d '\r\n[:space:]')
    fi
    if [[ -z "$u" ]] && command -v uuidgen >/dev/null 2>&1; then
        u=$(uuidgen 2>/dev/null | tr 'A-Z' 'a-z' | tr -d '\r\n[:space:]')
    fi
    if [[ -z "$u" ]]; then
        local h
        h=$(openssl rand -hex 16 2>/dev/null)
        if [[ ${#h} -eq 32 ]]; then
            u="${h:0:8}-${h:8:4}-4${h:13:3}-8${h:17:3}-${h:20:12}"
        fi
    fi
    echo "$u"
}

generate_socks_user() {
    echo "ai$(openssl rand -hex 3)"
}

generate_socks_pass() {
    openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 16
}

generate_anytls_pass() {
    openssl rand -base64 36 | tr -dc 'A-Za-z0-9' | head -c 24
}

# 根据 SS-2022 算法精准生成并校验对应字节长度的 Base64 密钥 (兼容 128-gcm=16B 与 256-gcm=32B)
generate_ss2022_key() {
    local cipher="$1"
    local key_bytes=32
    if [[ "$cipher" == *"128"* ]]; then
        key_bytes=16
    fi

    local pw=""
    if [[ -x "${SHOES_BIN}" ]]; then
        pw=$("${SHOES_BIN}" generate-shadowsocks-2022-password --cipher "${cipher}" 2>/dev/null | tail -n 1 | awk '{print $NF}' | tr -d '\r\n[:space:]')
    fi
    if ! is_valid_ss2022_key "$cipher" "$pw"; then
        pw=$(openssl rand -base64 "$key_bytes" | tr -d '\r\n[:space:]')
    fi
    echo "$pw"
}

# 校验现有密钥长度与 Base64 格式是否匹配当前 SS-2022 算法
is_valid_ss2022_key() {
    local cipher="$1"
    local pw="$2"
    if [[ "$cipher" == *"128"* ]]; then
        [[ ${#pw} -eq 24 ]] && [[ "$pw" =~ ^[A-Za-z0-9+/]{22}==$ ]]
    else
        [[ ${#pw} -eq 44 ]] && [[ "$pw" =~ ^[A-Za-z0-9+/]{43}=$ ]]
    fi
}

# 纯 Bash 零子进程：剥离 ANSI 转义序列并写入 REPLY
strip_ansi_to_reply() {
    local esc=$'\033' s="$1"
    while [[ "$s" =~ (${esc}\[[0-9\;]*[a-zA-Z]) ]]; do
        s="${s//"${BASH_REMATCH[1]}"/}"
    done
    REPLY="$s"
}

# 纯 Bash 单次 LC_ALL=C 零子进程：计算终端真实显示列宽并写入 REPLY
str_display_width_to_reply() {
    local LC_ALL=C
    strip_ansi_to_reply "$1"
    local s="$REPLY"
    if [[ -z "$s" ]]; then
        REPLY=0
        return 0
    fi
    local ascii_only="${s//[^ -~]/}"
    local w=${#ascii_only}
    local non_ascii="${s//[ -~]/}"
    if [[ -z "$non_ascii" ]]; then
        REPLY=$w
        return 0
    fi

    local i=0 byte_len=${#non_ascii} b hex c3
    while (( i < byte_len )); do
        printf -v hex '%02x' "'${non_ascii:i:1}"
        b=$(( 16#$hex ))
        if (( b < 0x80 )); then
            w=$(( w + 1 )); i=$(( i + 1 ))
        elif (( (b & 0xE0) == 0xC0 )); then
            w=$(( w + 1 )); i=$(( i + 2 ))
        elif (( (b & 0xF0) == 0xE0 )); then
            c3="${non_ascii:i:3}"
            if [[ "$c3" == $'\xe2\x80\x8d' || "$c3" == $'\xef\xb8\x8f' ]]; then
                :
            elif [[ "$c3" == $'\xe2\x97\x8f' || "$c3" == $'\xe2\x97\x8b' || "$c3" == $'\xe2\x9c\x94' || "$c3" == $'\xe2\x86\x92' || "$c3" == $'\xe2\x86\x91' || "$c3" == $'\xe2\x80\x94' || "$c3" == $'\xe2\x94\x80' || "$c3" == $'\xe2\x94\x81' || "$c3" == $'\xe2\x94\x82' || "$c3" == $'\xe2\x95\xad' || "$c3" == $'\xe2\x95\xae' || "$c3" == $'\xe2\x95\xb0' || "$c3" == $'\xe2\x95\xaf' || "$c3" == $'\xe2\x94\x9c' || "$c3" == $'\xe2\x94\xa4' || "$c3" == $'\xe2\x94\xac' || "$c3" == $'\xe2\x94\xb4' || "$c3" == $'\xe2\x94\xbc' ]]; then
                w=$(( w + 1 ))
            else
                w=$(( w + 2 ))
            fi
            i=$(( i + 3 ))
        elif (( (b & 0xF8) == 0xF0 )); then
            if [[ "${non_ascii:i:3}" == $'\xf0\x9f\x87' ]]; then
                w=$(( w + 1 ))
            else
                w=$(( w + 2 ))
            fi
            i=$(( i + 4 ))
        else
            w=$(( w + 1 )); i=$(( i + 1 ))
        fi
    done
    REPLY=$w
}

str_display_width() {
    str_display_width_to_reply "$1"
    printf '%s\n' "$REPLY"
}

# 按指定终端列宽填充单元格（零子进程版本写入 REPLY）
pad_cell_to_reply() {
    local text="$1"
    local target_w="$2"
    local pad spaces=""
    str_display_width_to_reply "$text"
    pad=$(( target_w - REPLY ))
    if (( pad > 0 )); then
        printf -v spaces "%*s" "$pad" ""
    fi
    REPLY="${text}${spaces}"
}

pad_cell() {
    pad_cell_to_reply "$1" "$2"
    printf '%s' "$REPLY"
}

# 双栏状态行输出 (PC 宽屏双栏 / 手机窄屏单列两行自适应)
print_kv_2col() {
    if (( UI_NARROW == 1 )); then
        ui_line "  $1"
        ui_line "  $2"
    else
        pad_cell_to_reply "$1" 29
        ui_line "  ${REPLY}  ${GRAY}│${RESET}  $2"
    fi
}

# 3列表格行输出 (总宽 67 列)
print_ip_table_row() {
    local c1 c2 c3
    pad_cell_to_reply "$1" 8; c1="$REPLY"
    pad_cell_to_reply "$2" 23; c2="$REPLY"
    pad_cell_to_reply "$3" 24; c3="$REPLY"
    ui_line "  ${GRAY}│${RESET} ${c1} ${GRAY}│${RESET} ${c2} ${GRAY}│${RESET} ${c3} ${GRAY}│${RESET}"
}

# 纯 Bash 单次 LC_ALL=C 零子进程：按终端显示列宽优雅缩写超长文本 (写入 REPLY)
shorten_middle_to_reply() {
    local LC_ALL=C
    local str="$1"
    local max_w="${2:-22}"
    if [[ -z "$str" ]]; then
        REPLY=""
        return 0
    fi

    local non_ascii="${str//[ -~]/}"
    if [[ -z "$non_ascii" ]]; then
        if (( ${#str} <= max_w )); then
            REPLY="$str"
        else
            local side_w=$(( (max_w - 2) / 2 ))
            (( side_w < 2 )) && side_w=2
            REPLY="${str:0:$side_w}..${str: -$side_w}"
        fi
        return 0
    fi

    str_display_width_to_reply "$str"
    if (( REPLY <= max_w )); then
        REPLY="$str"
        return 0
    fi

    local side_w=$(( (max_w - 2) / 2 ))
    (( side_w < 2 )) && side_w=2

    local toks=() tok_w=()
    local i=0 byte_len=${#str} b hex clen tok c3
    while (( i < byte_len )); do
        printf -v hex '%02x' "'${str:i:1}"
        b=$(( 16#$hex ))
        if (( b < 0x80 )); then
            tok="${str:i:1}"; clen=1; w=1
        elif (( (b & 0xE0) == 0xC0 )); then
            tok="${str:i:2}"; clen=2; w=1
        elif (( (b & 0xF0) == 0xE0 )); then
            c3="${str:i:3}"; tok="$c3"; clen=3
            if [[ "$c3" == $'\xe2\x80\x8d' || "$c3" == $'\xef\xb8\x8f' ]]; then
                w=0
            elif [[ "$c3" == $'\xe2\x97\x8f' || "$c3" == $'\xe2\x97\x8b' || "$c3" == $'\xe2\x9c\x94' || "$c3" == $'\xe2\x86\x92' || "$c3" == $'\xe2\x86\x91' || "$c3" == $'\xe2\x80\x94' || "$c3" == $'\xe2\x94\x80' || "$c3" == $'\xe2\x94\x81' || "$c3" == $'\xe2\x94\x82' || "$c3" == $'\xe2\x95\xad' || "$c3" == $'\xe2\x95\xae' || "$c3" == $'\xe2\x95\xb0' || "$c3" == $'\xe2\x95\xaf' || "$c3" == $'\xe2\x94\x9c' || "$c3" == $'\xe2\x94\xa4' || "$c3" == $'\xe2\x94\xac' || "$c3" == $'\xe2\x94\xb4' || "$c3" == $'\xe2\x94\xbc' ]]; then
                w=1
            else
                w=2
            fi
        elif (( (b & 0xF8) == 0xF0 )); then
            if [[ "${str:i:3}" == $'\xf0\x9f\x87' && $(( i + 7 )) -lt $byte_len && "${str:i+4:3}" == $'\xf0\x9f\x87' ]]; then
                tok="${str:i:8}"; clen=8; w=2
            elif [[ "${str:i:3}" == $'\xf0\x9f\x87' ]]; then
                tok="${str:i:4}"; clen=4; w=1
            else
                tok="${str:i:4}"; clen=4; w=2
            fi
        else
            tok="${str:i:1}"; clen=1; w=1
        fi
        toks+=("$tok")
        tok_w+=("$w")
        i=$(( i + clen ))
    done

    local left="" right="" lw=0 rw=0 n=${#toks[@]}
    for (( i=0; i<n; i++ )); do
        if (( lw + tok_w[i] <= side_w )); then
            left+="${toks[$i]}"
            lw=$(( lw + tok_w[i] ))
        else
            break
        fi
    done
    for (( i=n-1; i>=0; i-- )); do
        if (( rw + tok_w[i] <= side_w )); then
            right="${toks[$i]}${right}"
            rw=$(( rw + tok_w[i] ))
        else
            break
        fi
    done
    [[ -z "$left" && $n -gt 0 ]] && left="${toks[0]}"
    [[ -z "$right" && $n -gt 0 ]] && right="${toks[$((n-1))]}"
    REPLY="${left}..${right}"
}

shorten_middle() {
    shorten_middle_to_reply "$1" "${2:-22}"
    printf '%s\n' "$REPLY"
}

format_ipv6_short_to_reply() {
    local ip="$1"
    local max_len="${2:-22}"
    if [[ -z "$ip" ]]; then
        REPLY=""
        return 0
    fi
    if (( ${#ip} <= max_len )); then
        REPLY="$ip"
        return 0
    fi
    local IFS=':' segs=() n res
    read -ra segs <<< "$ip"
    n=${#segs[@]}
    if (( n >= 4 )); then
        res="${segs[0]}:${segs[1]}:..:${segs[$((n-2))]}:${segs[$((n-1))]}"
    else
        res="$ip"
    fi
    if (( ${#res} > max_len )); then
        shorten_middle_to_reply "$ip" "$max_len"
    else
        REPLY="$res"
    fi
}

format_ipv6_short() {
    format_ipv6_short_to_reply "$1" "${2:-22}"
    printf '%s\n' "$REPLY"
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
    elif (( ${#old} <= 10 )); then
        echo "原 ${old}"
    else
        echo "原 ..${o3}.${o4}"
    fi
}

compact_old_ipv6() {
    local old="$1"
    [[ -z "$old" ]] && { echo "新分配"; return; }
    local t="${old##*:}"
    [[ -z "$t" ]] && t="0"
    echo "原 ..:${t:0:6}"
}

# 规范化并校验 TLS SNI 域名 (适配 Shoes v0.3.8: 去末尾点号，逐标签校验，拒绝纯十六进制数字顶级域)
normalize_and_validate_sni() {
    local raw="$1"
    local cleaned
    cleaned=$(printf "%s" "$raw" | tr -d '[:space:]' | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##; s#\.*$##')
    [[ -z "$cleaned" ]] && return 1
    [[ "$cleaned" == *..* ]] && return 1
    [[ "$cleaned" == *.* ]] || return 1

    local IFS='.' label
    local labels=()
    read -ra labels <<< "$cleaned"
    (( ${#labels[@]} < 2 )) && return 1
    for label in "${labels[@]}"; do
        [[ -n "$label" ]] || return 1
        [[ "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || return 1
    done

    local final_label="${labels[${#labels[@]}-1]}"
    if [[ "$final_label" =~ ^(0[xX][0-9a-fA-F]+|[0-9]+)$ ]]; then
        return 1
    fi
    echo "$cleaned"
    return 0
}

is_valid_port() {
    local p="$1"
    [[ "$p" =~ ^[1-9][0-9]*$ ]] && (( 10#$p >= PORT_MIN && 10#$p <= PORT_MAX ))
}

# 检测端口是否被系统占用
is_port_used() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tuln 2>/dev/null | awk '{print $5}' | grep -qE ":${port}$"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tuln 2>/dev/null | awk '{print $4}' | grep -qE ":${port}$"
    else
        return 1
    fi
}

# 在 20301-60000 范围内获取未占用的随机端口 (支持无 shuf 回退 + 有限重试防死循环)
pick_random_port() {
    local rand_p
    local tries=0
    local span=$((PORT_MAX - PORT_MIN + 1))
    while (( tries < 200 )); do
        if command -v shuf >/dev/null 2>&1; then
            rand_p=$(shuf -i "${PORT_MIN}-${PORT_MAX}" -n 1 2>/dev/null)
        else
            rand_p=$(( PORT_MIN + (RANDOM * 32768 + RANDOM) % span ))
        fi
        if is_valid_port "$rand_p" && ! is_port_used "$rand_p"; then
            echo "$rand_p"
            return 0
        fi
        tries=$((tries + 1))
    done
    echo "$(( PORT_MIN + (RANDOM % 1000) ))"
}

# 为 VLESS 优先挑选 20300 之后的类 HTTPS 尾号端口，支持排除指定端口，若均被占用则回退随机端口
pick_vless_port() {
    local exclude_ports=("$@")
    local alt_ports=(20443 21443 22443 23443 24443 25443 28443 30443 38443 44443 58443)
    local p ex skip shuffled=()
    if command -v shuf >/dev/null 2>&1; then
        mapfile -t shuffled < <(shuf -e "${alt_ports[@]}")
    else
        shuffled=("${alt_ports[@]}")
    fi
    for p in "${shuffled[@]}"; do
        skip=0
        for ex in "${exclude_ports[@]}"; do
            if [[ -n "$ex" && "$p" == "$ex" ]]; then
                skip=1
                break
            fi
        done
        [[ "$skip" -eq 1 ]] && continue
        if ! is_port_used "$p"; then
            echo "$p"
            return 0
        fi
    done
    pick_random_port
}

# ================== 增强型智能防火墙探测与自动放行模块 ==================
detect_firewall() {
    if command -v ufw >/dev/null 2>&1; then
        if grep -qi "^ENABLED=yes" /etc/ufw/ufw.conf 2>/dev/null; then
            echo "ufw"
            return
        fi
        local ufw_out
        ufw_out=$(LANG=C ufw status 2>/dev/null || true)
        if [[ "$ufw_out" =~ Status:[[:space:]]*active ]] || [[ "$ufw_out" == *"激活"* ]]; then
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

    local has_nft_input=0
    if command -v nft >/dev/null 2>&1; then
        local nft_rules
        nft_rules=$(nft list ruleset 2>/dev/null)
        if [[ -n "$nft_rules" ]] && echo "$nft_rules" | grep -q "hook input"; then
            has_nft_input=1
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
           { command -v ip6tables >/dev/null 2>&1 && ip6tables -S 2>/dev/null | grep -qE "^-P INPUT (DROP|REJECT)|-j (DROP|REJECT)|-j InstanceServices"; } || \
           systemctl is-active --quiet netfilter-persistent 2>/dev/null || \
           systemctl is-active --quiet iptables 2>/dev/null || \
           [[ -s /etc/iptables/rules.v4 ]] || [[ -s /etc/sysconfig/iptables ]]; then
            echo "iptables"
            return
        fi
    fi

    if (( has_nft_input == 1 )); then
        echo "nftables"
        return
    fi

    echo "none"
}

detect_firewall_cached() {
    if [[ -z "$CACHED_FW_STATUS" ]]; then
        CACHED_FW_STATUS=$(detect_firewall)
    fi
}

# 列出所有包含 hook input 的 (family, table, chain)，过滤仅保留 ip/ip6/inet 表
nft_list_input_chains() {
    nft list ruleset 2>/dev/null | awk '
        /^table / { fam=$2; tab=$3; in_tab=1; next }
        in_tab && /^[[:space:]]*chain / { chn=$2; in_chn=1; next }
        in_tab && in_chn && /hook input/ { if (fam ~ /^(ip|ip6|inet)$/) print fam, tab, chn; in_chn=0; next }
        in_tab && /^\}/ { in_tab=0; in_chn=0 }
    '
}

fw_open_port() {
    local port="$1"
    local fw_type="$2"
    local proto_mode="${3:-both}" # both | tcp
    [[ -z "$port" ]] && return

    local protos=("tcp")
    [[ "$proto_mode" == "both" ]] && protos+=("udp")

    case "$fw_type" in
        ufw)
            for pr in "${protos[@]}"; do
                ufw allow "${port}/${pr}" comment 'Shoes-Proxy' >/dev/null 2>&1
            done
            ;;
        firewalld)
            for pr in "${protos[@]}"; do
                firewall-cmd --zone=public --add-port="${port}/${pr}" >/dev/null 2>&1
                firewall-cmd --zone=public --add-port="${port}/${pr}" --permanent >/dev/null 2>&1
            done
            ;;
        nftables)
            local fam tab chn pr
            while read -r fam tab chn; do
                [[ -z "$fam" ]] && continue
                for pr in "${protos[@]}"; do
                    if ! nft -a list chain "$fam" "$tab" "$chn" 2>/dev/null | grep -qE "${pr} dport ${port} .*Shoes-Proxy"; then
                        nft insert rule "$fam" "$tab" "$chn" "$pr" dport "$port" counter accept comment \"Shoes-Proxy\" >/dev/null 2>&1
                    fi
                done
            done < <(nft_list_input_chains)
            ;;
        iptables)
            local cmd pr
            for cmd in iptables ip6tables; do
                if command -v "$cmd" >/dev/null 2>&1; then
                    for pr in "${protos[@]}"; do
                        "$cmd" -C INPUT -p "$pr" --dport "$port" -j ACCEPT 2>/dev/null || \
                            "$cmd" -I INPUT 1 -p "$pr" --dport "$port" -j ACCEPT >/dev/null 2>&1
                    done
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
            firewall-cmd --zone=public --remove-port="${port}/tcp" >/dev/null 2>&1
            firewall-cmd --zone=public --remove-port="${port}/udp" >/dev/null 2>&1
            firewall-cmd --zone=public --remove-port="${port}/tcp" --permanent >/dev/null 2>&1
            firewall-cmd --zone=public --remove-port="${port}/udp" --permanent >/dev/null 2>&1
            ;;
        nftables)
            local fam tab chn handles h
            while read -r fam tab chn; do
                [[ -z "$fam" ]] && continue
                handles=$(nft -a list chain "$fam" "$tab" "$chn" 2>/dev/null | grep -E "dport ${port} .*Shoes-Proxy" | awk '{print $NF}')
                for h in $handles; do
                    nft delete rule "$fam" "$tab" "$chn" handle "$h" >/dev/null 2>&1
                done
            done < <(nft_list_input_chains)
            ;;
        iptables)
            local cmd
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
                if grep -qiE '^[[:space:]]*include[[:space:]]+' /etc/nftables.conf 2>/dev/null; then
                    echo -e "${YELLOW}--> 检测到 /etc/nftables.conf 使用了 include 模块化配置，已跳过自动覆写以防破坏原有结构。${RESET}"
                else
                    local tmp_nft="/etc/nftables.conf.shoes.tmp.$$"
                    {
                        echo "#!/usr/sbin/nft -f"
                        echo "flush ruleset"
                        nft list ruleset 2>/dev/null
                    } > "$tmp_nft"
                    if nft -c -f "$tmp_nft" >/dev/null 2>&1; then
                        chmod --reference=/etc/nftables.conf "$tmp_nft" 2>/dev/null || chmod 755 "$tmp_nft"
                        mv -f "$tmp_nft" /etc/nftables.conf
                    else
                        rm -f "$tmp_nft"
                    fi
                fi
            fi
            ;;
        iptables)
            command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save >/dev/null 2>&1
            command -v service >/dev/null 2>&1 && service iptables save >/dev/null 2>&1
            if [[ -d /etc/iptables ]]; then
                local tmp_v4="/etc/iptables/rules.v4.tmp.$$" tmp_v6="/etc/iptables/rules.v6.tmp.$$"
                if iptables-save > "$tmp_v4" 2>/dev/null && [[ -s "$tmp_v4" ]]; then
                    mv -f "$tmp_v4" /etc/iptables/rules.v4
                else
                    rm -f "$tmp_v4"
                fi
                if command -v ip6tables-save >/dev/null 2>&1; then
                    if ip6tables-save > "$tmp_v6" 2>/dev/null && [[ -s "$tmp_v6" ]]; then
                        mv -f "$tmp_v6" /etc/iptables/rules.v6
                    else
                        rm -f "$tmp_v6"
                    fi
                fi
            fi
            ;;
    esac
}

# 放行当前启用端口（不关闭旧端口，用于先放行后重启阶段）
fw_open_active_ports() {
    local fw_type="$1"
    [[ "$fw_type" == "none" ]] && return 0
    fw_open_port "$SS_PORT" "$fw_type" "both"
    fw_open_port "$VLESS_PORT" "$fw_type" "both"
    fw_open_port "$ANYTLS_PORT" "$fw_type" "both"
    if [[ "${SOCKS_ENABLED}" == "1" ]] && [[ -n "${SOCKS_PORT}" ]]; then
        fw_open_port "$SOCKS_PORT" "$fw_type" "tcp"
    fi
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
    CACHED_FW_STATUS="$fw_type"

    if [[ "$fw_type" == "none" ]]; then
        echo -e "${GREEN}未检测到启用中的拦截型防火墙 (默认策略为全放行，无需修改规则；如使用云厂商安全组请确保放行 ${active_str})。${RESET}"
        return
    fi

    echo -e "${CYAN}--> 检测到活动防火墙: [${fw_type}]，正在同步节点端口放行规则...${RESET}"

    fw_open_active_ports "$fw_type"

    local old_p act_p still_active
    for old_p in "$old_ss" "$old_vless" "$old_anytls" "$old_socks"; do
        [[ -z "$old_p" ]] && continue
        still_active=0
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

    fw_reload_save "$fw_type"
    echo -e "${GREEN}防火墙 (${fw_type}) 已成功放行端口: ${active_str}${RESET}"
}

# === 强制系统时间同步 ===
sync_system_time() {
    echo -e "${YELLOW}--> 正在核验并同步服务器时间 (SS-2022 要求时间误差 <30 秒)...${RESET}"
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-ntp true >/dev/null 2>&1 || true
        if timedatectl status 2>/dev/null | grep -qiE "System clock synchronized:\s*yes|NTP synchronized:\s*yes"; then
            echo -e "${GREEN}系统时间已同步: $(date)${RESET}"
            return 0
        fi
    fi
    if ! command -v chronyc >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -y >/dev/null 2>&1 && apt-get install -y chrony >/dev/null 2>&1 || true
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y chrony >/dev/null 2>&1 || true
        elif command -v yum >/dev/null 2>&1; then
            yum install -y chrony >/dev/null 2>&1 || true
        fi
    fi
    systemctl restart chronyd >/dev/null 2>&1 || systemctl restart chrony >/dev/null 2>&1 || true
    command -v chronyc >/dev/null 2>&1 && chronyc makestep >/dev/null 2>&1 || true
    echo -e "${GREEN}时间同步完成，当前服务器时间: $(date)${RESET}"
}

# === 加固版智能动态公网 IP 获取 (仅使用 HTTPS + 严格校验) ===
is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.' octets
    read -ra octets <<< "$ip"
    local o
    for o in "${octets[@]}"; do
        (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
}

has_ipv4_route() {
    ip -4 route show default 2>/dev/null | grep -q .
}

has_global_ipv6() {
    ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2}' | grep -vqE '^(fc|fd|fe80|::1)'
}

get_public_ipv4() {
    has_ipv4_route || { echo ""; return 0; }
    local ip="" url
    local urls=(
        "https://api-ipv4.ip.sb/ip"
        "https://4.ipw.cn"
        "https://api.ipify.org"
        "https://ipv4.icanhazip.com"
        "https://checkip.amazonaws.com"
        "https://ifconfig.me/ip"
    )
    for url in "${urls[@]}"; do
        ip=$(curl -fsSL -4 -A "Mozilla/5.0" --connect-timeout 3 --max-time 5 -H "Cache-Control: no-cache" "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if is_valid_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    echo ""
}

get_public_ipv6() {
    has_global_ipv6 || { echo ""; return 0; }
    local ip="" url
    local urls=(
        "https://api-ipv6.ip.sb/ip"
        "https://6.ipw.cn"
        "https://v6.ident.me"
        "https://ipv6.icanhazip.com"
        "https://api6.ipify.org"
    )
    for url in "${urls[@]}"; do
        ip=$(curl -fsSL -6 -A "Mozilla/5.0" --connect-timeout 3 --max-time 4 -H "Cache-Control: no-cache" "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if [[ "$ip" == *":"* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    echo ""
}

probe_dual_stack_ips() {
    local probe_dir
    probe_dir=$(mktemp -d /tmp/shoes_probe.XXXXXX) || {
        CACHED_LIVE_V4=$(get_public_ipv4)
        CACHED_LIVE_V6=$(get_public_ipv6)
        return 0
    }
    register_tmp_path "$probe_dir"
    get_public_ipv4 > "$probe_dir/v4" &
    local pid4=$!
    get_public_ipv6 > "$probe_dir/v6" &
    local pid6=$!
    wait "$pid4" "$pid6" 2>/dev/null || true
    CACHED_LIVE_V4=$(cat "$probe_dir/v4" 2>/dev/null || true)
    CACHED_LIVE_V6=$(cat "$probe_dir/v6" 2>/dev/null || true)
    cleanup_tmp_path "$probe_dir"
}

startup_parallel_probe() {
    [[ -t 1 ]] && printf '%s\n' "${GRAY}正在初始化面板（并行检测公网 IP 与内核版本）...${RESET}"
    local probe_dir
    probe_dir=$(mktemp -d /tmp/shoes_probe.XXXXXX) || {
        sync_dynamic_ip "startup"
        check_core_update
        return 0
    }
    register_tmp_path "$probe_dir"

    get_public_ipv4 > "$probe_dir/v4" &
    local pid4=$!
    get_public_ipv6 > "$probe_dir/v6" &
    local pid6=$!
    fetch_latest_version_quiet > "$probe_dir/ver" 2>/dev/null &
    local pidv=$!

    wait "$pid4" "$pid6" "$pidv" 2>/dev/null || true

    local p_v4 p_v6 p_ver
    p_v4=$(cat "$probe_dir/v4" 2>/dev/null || true)
    p_v6=$(cat "$probe_dir/v6" 2>/dev/null || true)
    p_ver=$(cat "$probe_dir/ver" 2>/dev/null || true)
    cleanup_tmp_path "$probe_dir"

    CACHED_LIVE_V4="$p_v4"
    CACHED_LIVE_V6="$p_v6"
    now_epoch_to_reply
    CORE_CHECK_TS="$REPLY"
    if [[ -n "$p_ver" ]]; then
        CACHED_LATEST_VER="$p_ver"
    fi
    save_core_ver_cache "$CORE_CHECK_TS" "$CACHED_LATEST_VER"

    sync_dynamic_ip "startup" "$p_v4" "$p_v6" "1"
    refresh_core_update_state
}

startup_init() {
    load_core_ver_cache || true
    now_epoch_to_reply
    local now="$REPLY"
    local ver_fresh=0
    if [[ "$CORE_CHECK_TS" -gt 0 && $(( now - CORE_CHECK_TS )) -lt 1800 ]]; then
        ver_fresh=1
    fi

    if [[ -f "${SHOES_ENV_FILE}" ]] && load_env_file; then
        if systemctl is-active --quiet shoes-ip-sync.timer 2>/dev/null; then
            CACHED_TIMER_ACTIVE="1"
        else
            CACHED_TIMER_ACTIVE="0"
        fi
        if [[ "$CACHED_TIMER_ACTIVE" == "1" ]] && [[ -n "${CONNECT_HOST:-}" || -n "${LAST_IPV4:-}" ]]; then
            CACHED_LIVE_V4="${LAST_IPV4:-}"
            CACHED_LIVE_V6="${LAST_IPV6:-}"
            if (( ver_fresh == 0 )); then
                local fetched
                fetched=$(fetch_latest_version_quiet) || true
                CORE_CHECK_TS="$now"
                [[ -n "$fetched" ]] && CACHED_LATEST_VER="$fetched"
                save_core_ver_cache "$CORE_CHECK_TS" "$CACHED_LATEST_VER"
            fi
            refresh_core_update_state
            return 0
        fi
    fi

    startup_parallel_probe
}

extract_link_ipv4() {
    [[ -f "${SHOES_LINK_FILE}" ]] && grep -oE '@([0-9]{1,3}\.){3}[0-9]{1,3}:' "${SHOES_LINK_FILE}" 2>/dev/null | head -n 1 | tr -d '@:' || echo ""
}

extract_link_ipv6() {
    [[ -f "${SHOES_LINK_FILE}" ]] && grep -oE '@\[[0-9a-fA-F:]+\]:' "${SHOES_LINK_FILE}" 2>/dev/null | head -n 1 | tr -d '@[]:' || echo ""
}

save_env_file() {
    acquire_lock || return 1
    mkdir -p "${SHOES_CONF_DIR}"
    local tmp_env="${SHOES_ENV_FILE}.tmp.$$"
    if ! cat > "$tmp_env" <<EOF
UUID=$(env_quote "$UUID")
PRIVATE_KEY=$(env_quote "$PRIVATE_KEY")
PUBLIC_KEY=$(env_quote "$PUBLIC_KEY")
SHID=$(env_quote "$SHID")
SS_METHOD=$(env_quote "$SS_METHOD")
SS_PASSWORD=$(env_quote "$SS_PASSWORD")
VLESS_PORT=$(env_quote "$VLESS_PORT")
ANYTLS_PORT=$(env_quote "$ANYTLS_PORT")
SS_PORT=$(env_quote "$SS_PORT")
HOST_NAME=$(env_quote "$HOST_NAME")
SNI=$(env_quote "$SNI")
ANYTLS_SNI=$(env_quote "$ANYTLS_SNI")
ANYTLS_PASS=$(env_quote "${ANYTLS_PASS:-$PUBLIC_KEY}")
CONNECT_HOST=$(env_quote "$CONNECT_HOST")
LAST_IPV4=$(env_quote "$LAST_IPV4")
LAST_IPV6=$(env_quote "$LAST_IPV6")
SOCKS_ENABLED=$(env_quote "${SOCKS_ENABLED:-0}")
SOCKS_PORT=$(env_quote "$SOCKS_PORT")
SOCKS_USER=$(env_quote "$SOCKS_USER")
SOCKS_PASS=$(env_quote "$SOCKS_PASS")
EOF
    then
        rm -f "$tmp_env"
        release_lock
        return 1
    fi
    chmod 600 "$tmp_env"
    chown root:root "$tmp_env" 2>/dev/null || true
    if ! mv -f "$tmp_env" "${SHOES_ENV_FILE}"; then
        rm -f "$tmp_env"
        release_lock
        return 1
    fi
    release_lock
}

# ================== 证书生成函数 (支持老版 OpenSSL 回退 + 返回码校验) ==================
generate_self_signed_cert() {
    local domain="$1"
    local key_out="${SHOES_CONF_DIR}/key.pem"
    local cert_out="${SHOES_CONF_DIR}/cert.pem"
    local tmp_key="${key_out}.tmp.$$"
    local tmp_cert="${cert_out}.tmp.$$"
    local tmp_cnf=""

    if ! openssl ecparam -genkey -name prime256v1 -out "$tmp_key" >/dev/null 2>&1; then
        rm -f "$tmp_key" "$tmp_cert"
        return 1
    fi

    if openssl req -new -x509 -days 365 -key "$tmp_key" -out "$tmp_cert" \
        -subj "/CN=${domain}" -addext "subjectAltName=DNS:${domain}" >/dev/null 2>&1; then
        :
    else
        tmp_cnf=$(mktemp /tmp/shoes_openssl.XXXXXX) || { rm -f "$tmp_key" "$tmp_cert"; return 1; }
        register_tmp_path "$tmp_cnf"
        cat > "$tmp_cnf" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = ${domain}

[v3_req]
subjectAltName = @alt_names

[alt_names]
DNS.1 = ${domain}
EOF
        if ! openssl req -new -x509 -days 365 -key "$tmp_key" -out "$tmp_cert" -config "$tmp_cnf" >/dev/null 2>&1; then
            rm -f "$tmp_key" "$tmp_cert"
            cleanup_tmp_path "$tmp_cnf"
            return 1
        fi
        cleanup_tmp_path "$tmp_cnf"
    fi

    mv -f "$tmp_key" "$key_out"
    mv -f "$tmp_cert" "$cert_out"
    apply_conf_permissions
    CACHED_CERT_LOADED=0
    return 0
}

# ================== 配置文件写入函数 (原子写入 + YAML 安全转义) ==================
write_shoes_configs() {
    acquire_lock || return 1
    save_env_file || { release_lock; return 1; }

    if [[ -f /proc/net/if_inet6 ]] && [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" != "1" ]]; then
        sysctl -w net.ipv6.bindv6only=0 >/dev/null 2>&1 || true
        if [[ -w /proc/sys/net/ipv6/bindv6only ]] && [[ "$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null)" == "1" ]]; then
            echo 0 > /proc/sys/net/ipv6/bindv6only 2>/dev/null || true
        fi
        if [[ "$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null)" == "1" ]]; then
            BIND_ADDR="0.0.0.0"
        else
            BIND_ADDR="[::]"
        fi
    else
        BIND_ADDR="0.0.0.0"
    fi

    local anytls_pwd="${ANYTLS_PASS:-$PUBLIC_KEY}"
    local tmp_conf="${SHOES_CONF_FILE}.tmp.$$"

    if ! cat > "$tmp_conf" <<EOF
- address: $(yaml_quote "${BIND_ADDR}:${SS_PORT}")
  protocol:
    type: shadowsocks
    cipher: $(yaml_quote "${SS_METHOD}")
    password: $(yaml_quote "${SS_PASSWORD}")
    udp_enabled: true

- address: $(yaml_quote "${BIND_ADDR}:${VLESS_PORT}")
  protocol:
    type: tls
    reality_targets:
      $(yaml_quote "${SNI}"):
        private_key: $(yaml_quote "${PRIVATE_KEY}")
        short_ids: [$(yaml_quote "${SHID}")]
        dest: $(yaml_quote "${SNI}:443")
        vision: true
        protocol:
          type: vless
          user_id: $(yaml_quote "${UUID}")
          udp_enabled: true

- address: $(yaml_quote "${BIND_ADDR}:${ANYTLS_PORT}")
  protocol:
    type: tls
    tls_targets:
      $(yaml_quote "${ANYTLS_SNI}"):
        cert: $(yaml_quote "${SHOES_CONF_DIR}/cert.pem")
        key: $(yaml_quote "${SHOES_CONF_DIR}/key.pem")
        protocol:
          type: anytls
          users:
            - name: anytls
              password: $(yaml_quote "${anytls_pwd}")
          udp_enabled: true
EOF
    then
        rm -f "$tmp_conf"
        release_lock
        return 1
    fi

    if [[ "${SOCKS_ENABLED}" == "1" ]] && [[ -n "${SOCKS_PORT}" ]]; then
        if ! cat >> "$tmp_conf" <<EOF

- address: $(yaml_quote "${BIND_ADDR}:${SOCKS_PORT}")
  protocol:
    type: socks
    username: $(yaml_quote "${SOCKS_USER}")
    password: $(yaml_quote "${SOCKS_PASS}")
EOF
        then
            rm -f "$tmp_conf"
            release_lock
            return 1
        fi
    fi

    if ! mv -f "$tmp_conf" "${SHOES_CONF_FILE}"; then
        rm -f "$tmp_conf"
        release_lock
        return 1
    fi
    apply_conf_permissions
    release_lock
}

# ================== 节点链接生成函数 (支持 URL 编码、动态 IP 与 DDNS) ==================
generate_links() {
    local quiet_mode="$1"
    local live_v4="$2"
    local live_v6="$3"
    local no_probe="${4:-0}"
    local target_host

    if [[ "$no_probe" != "1" ]]; then
        [[ -z "$live_v4" ]] && live_v4=$(get_public_ipv4)
        [[ -z "$live_v6" ]] && live_v6=$(get_public_ipv6)
    fi
    CACHED_LIVE_V4="$live_v4"
    CACHED_LIVE_V6="$live_v6"

    if [[ -n "$live_v4" ]]; then
        LAST_IPV4="$live_v4"
        [[ "$quiet_mode" != "quiet" ]] && echo -e "${GREEN}成功获取最新公网 IPv4: ${LAST_IPV4}${RESET}"
    else
        [[ "$quiet_mode" != "quiet" ]] && echo -e "${RED}警告：无法探测公网 IPv4，将使用缓存或占位符。${RESET}"
    fi

    if [[ -n "$live_v6" ]]; then
        LAST_IPV6="$live_v6"
        [[ "$quiet_mode" != "quiet" ]] && echo -e "${GREEN}成功获取最新公网 IPv6: ${LAST_IPV6}${RESET} (仅用于 SS2022 置顶节点)"
    elif ! has_global_ipv6; then
        LAST_IPV6=""
    fi

    if [[ -n "$CONNECT_HOST" ]]; then
        target_host="$CONNECT_HOST"
        [[ "$quiet_mode" != "quiet" ]] && echo -e "${CYAN}当前节点连接地址使用自定义域名/IP: ${target_host}${RESET}"
    else
        target_host="${LAST_IPV4:-YOUR_IPV4_HERE}"
    fi

    acquire_lock || return 1
    if [[ -f "${SHOES_ENV_FILE}" ]] && ! save_env_file; then
        release_lock
        return 1
    fi

    SS_LINK_BASE=$(printf "%s" "${SS_METHOD}:${SS_PASSWORD}" | base64 | tr -d '\r\n')

    local tag_ss tag_ss_v6 tag_reality tag_anytls enc_anytls_pass
    tag_ss=$(urlencode "${HOST_NAME}-SS")
    tag_ss_v6=$(urlencode "${HOST_NAME}-SS-V6")
    tag_reality=$(urlencode "${HOST_NAME}-Reality")
    tag_anytls=$(urlencode "${HOST_NAME}-AnyTLS")
    enc_anytls_pass=$(urlencode "${ANYTLS_PASS:-$PUBLIC_KEY}")

    local tmp_link="${SHOES_LINK_FILE}.tmp.$$"

    # 1. 置顶输出 Shadowsocks-2022 (支持 IPv4/DDNS & IPv6)
    if ! cat > "$tmp_link" <<EOF
# ==================== [置顶] Shadowsocks-2022 (${SS_METHOD}) ====================
# SS2022 (IPv4) — ${HOST_NAME}-SS
ss://${SS_LINK_BASE}@${target_host}:${SS_PORT}#${tag_ss}
EOF
    then
        rm -f "$tmp_link"
        release_lock
        return 1
    fi

    if [[ -n "$LAST_IPV6" ]]; then
        if ! cat >> "$tmp_link" <<EOF
# SS2022 (IPv6) — ${HOST_NAME}-SS-V6
ss://${SS_LINK_BASE}@[${LAST_IPV6}]:${SS_PORT}#${tag_ss_v6}
EOF
        then
            rm -f "$tmp_link"
            release_lock
            return 1
        fi
    fi

    # 2. 其他协议分组：VLESS-Reality (仅保留 IPv4/DDNS)
    if ! cat >> "$tmp_link" <<EOF

# ==================== [分组 1] VLESS-Reality ====================
# Reality (IPv4) — ${HOST_NAME}-Reality
vless://${UUID}@${target_host}:${VLESS_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHID}&spx=%2F&type=tcp#${tag_reality}
EOF
    then
        rm -f "$tmp_link"
        release_lock
        return 1
    fi

    # 3. 其他协议分组：AnyTLS (仅保留 IPv4/DDNS)
    if ! cat >> "$tmp_link" <<EOF

# ==================== [分组 2] AnyTLS ====================
# AnyTLS (IPv4) — ${HOST_NAME}-AnyTLS
anytls://${enc_anytls_pass}@${target_host}:${ANYTLS_PORT}?security=tls&sni=${ANYTLS_SNI}&allowInsecure=1&insecure=1&type=tcp#${tag_anytls}
EOF
    then
        rm -f "$tmp_link"
        release_lock
        return 1
    fi

    # 4. 可选独立扩展：SOCKS5 (仅在开启时追加)
    if [[ "${SOCKS_ENABLED}" == "1" ]] && [[ -n "${SOCKS_PORT}" ]]; then
        local tag_socks enc_socks_user enc_socks_pass
        tag_socks=$(urlencode "${HOST_NAME}-SOCKS5")
        enc_socks_user=$(urlencode "${SOCKS_USER}")
        enc_socks_pass=$(urlencode "${SOCKS_PASS}")
        if ! cat >> "$tmp_link" <<EOF

# ==================== [独立开启] SOCKS5 (AI 出口) ====================
# SOCKS5 (IPv4) — ${HOST_NAME}-SOCKS5
socks5://${enc_socks_user}:${enc_socks_pass}@${target_host}:${SOCKS_PORT}#${tag_socks}
# 连接参数: server=${target_host} | port=${SOCKS_PORT} | user=${SOCKS_USER} | pass=${SOCKS_PASS}
EOF
        then
            rm -f "$tmp_link"
            release_lock
            return 1
        fi
    fi

    chmod 600 "$tmp_link"
    chown root:root "$tmp_link" 2>/dev/null || true
    if ! mv -f "$tmp_link" "${SHOES_LINK_FILE}"; then
        rm -f "$tmp_link"
        release_lock
        return 1
    fi
    release_lock
}

# ================== 统一配置预检、平滑应用与自动回滚 ==================
apply_config_and_restart() {
    local old_ss="$1"
    local old_vless="$2"
    local old_anytls="$3"
    local old_socks="$4"
    local include_certs="${5:-0}"

    acquire_lock || return 1
    local conf_bak="${SHOES_CONF_FILE}.bak.$$"
    local env_bak="${SHOES_ENV_FILE}.bak.$$"
    local cert_bak="${SHOES_CONF_DIR}/cert.pem.bak.$$"
    local key_bak="${SHOES_CONF_DIR}/key.pem.bak.$$"

    [[ -f "${SHOES_CONF_FILE}" ]] && cp -a "${SHOES_CONF_FILE}" "$conf_bak"
    [[ -f "${SHOES_ENV_FILE}" ]] && cp -a "${SHOES_ENV_FILE}" "$env_bak"
    if [[ "$include_certs" == "1" ]]; then
        [[ -f "${SHOES_CONF_DIR}/cert.pem" ]] && cp -a "${SHOES_CONF_DIR}/cert.pem" "$cert_bak"
        [[ -f "${SHOES_CONF_DIR}/key.pem" ]] && cp -a "${SHOES_CONF_DIR}/key.pem" "$key_bak"

        echo -e "${YELLOW}--> 正在为 AnyTLS (${ANYTLS_SNI}) 重新生成自签 TLS 证书...${RESET}"
        if ! generate_self_signed_cert "${ANYTLS_SNI}"; then
            echo -e "${RED}错误：自签 TLS 证书生成失败，已自动回滚原证书与配置！${RESET}"
            [[ -f "$cert_bak" ]] && mv -f "$cert_bak" "${SHOES_CONF_DIR}/cert.pem"
            [[ -f "$key_bak" ]] && mv -f "$key_bak" "${SHOES_CONF_DIR}/key.pem"
            rm -f "$conf_bak" "$env_bak" "$cert_bak" "$key_bak"
            apply_conf_permissions
            load_env_file || true
            release_lock
            return 1
        fi
    fi

    if ! write_shoes_configs; then
        echo -e "\n${RED}错误：写入配置文件失败，已自动回滚以保护现网节点！${RESET}"
        [[ -f "$conf_bak" ]] && mv -f "$conf_bak" "${SHOES_CONF_FILE}"
        [[ -f "$env_bak" ]] && mv -f "$env_bak" "${SHOES_ENV_FILE}"
        [[ "$include_certs" == "1" && -f "$cert_bak" ]] && mv -f "$cert_bak" "${SHOES_CONF_DIR}/cert.pem"
        [[ "$include_certs" == "1" && -f "$key_bak" ]] && mv -f "$key_bak" "${SHOES_CONF_DIR}/key.pem"
        apply_conf_permissions
        load_env_file || true
        release_lock
        return 1
    fi

    if ! "${SHOES_BIN}" --dry-run "${SHOES_CONF_FILE}" >/dev/null 2>&1; then
        echo -e "\n${RED}错误：Shoes 配置预检 (--dry-run) 未通过，已自动回滚以保护现网节点！${RESET}"
        "${SHOES_BIN}" --dry-run "${SHOES_CONF_FILE}" || true
        [[ -f "$conf_bak" ]] && mv -f "$conf_bak" "${SHOES_CONF_FILE}"
        [[ -f "$env_bak" ]] && mv -f "$env_bak" "${SHOES_ENV_FILE}"
        [[ "$include_certs" == "1" && -f "$cert_bak" ]] && mv -f "$cert_bak" "${SHOES_CONF_DIR}/cert.pem"
        [[ "$include_certs" == "1" && -f "$key_bak" ]] && mv -f "$key_bak" "${SHOES_CONF_DIR}/key.pem"
        apply_conf_permissions
        load_env_file || true
        release_lock
        return 1
    fi

    # 先放行新端口再重启，确保服务启动瞬间新端口已通，且不提前关闭旧端口
    local fw_type
    fw_type=$(detect_firewall)
    CACHED_FW_STATUS="$fw_type"
    fw_open_active_ports "$fw_type"

    systemctl restart shoes
    if wait_service_active; then
        sync_firewall_ports "$old_ss" "$old_vless" "$old_anytls" "$old_socks"
        rm -f "$conf_bak" "$env_bak" "$cert_bak" "$key_bak"
        local snap_v4="${LAST_IPV4:-}" snap_v6="${LAST_IPV6:-}"
        release_lock
        if [[ -n "$CONNECT_HOST" || -n "$snap_v4" || -n "$snap_v6" ]]; then
            generate_links "quiet" "$snap_v4" "$snap_v6" "1"
        else
            generate_links "quiet"
        fi
        return 0
    else
        echo -e "\n${RED}错误：Shoes 服务重启失败，正在自动回滚至原配置并恢复服务...${RESET}"
        [[ -f "$conf_bak" ]] && mv -f "$conf_bak" "${SHOES_CONF_FILE}"
        [[ -f "$env_bak" ]] && mv -f "$env_bak" "${SHOES_ENV_FILE}"
        [[ "$include_certs" == "1" && -f "$cert_bak" ]] && mv -f "$cert_bak" "${SHOES_CONF_DIR}/cert.pem"
        [[ "$include_certs" == "1" && -f "$key_bak" ]] && mv -f "$key_bak" "${SHOES_CONF_DIR}/key.pem"
        apply_conf_permissions

        # 撤销可能新增的临时端口，恢复旧配置下的端口
        local new_ss="$SS_PORT" new_vless="$VLESS_PORT" new_anytls="$ANYTLS_PORT" new_socks="$SOCKS_PORT"
        load_env_file || true
        if [[ "$fw_type" != "none" ]]; then
            local np
            for np in "$new_ss" "$new_vless" "$new_anytls" "$new_socks"; do
                [[ -z "$np" ]] && continue
                if [[ "$np" != "$SS_PORT" && "$np" != "$VLESS_PORT" && "$np" != "$ANYTLS_PORT" && "$np" != "$SOCKS_PORT" ]]; then
                    fw_close_port "$np" "$fw_type"
                fi
            done
            fw_open_active_ports "$fw_type"
            fw_reload_save "$fw_type"
        fi

        systemctl restart shoes >/dev/null 2>&1 || true
        rm -f "$conf_bak" "$env_bak" "$cert_bak" "$key_bak"
        release_lock
        return 1
    fi
}

# ================== 动态公网 IP 自动巡检与实时同步引擎 ==================
setup_ip_sync_timer() {
    local quiet_mode="$1"

    cat > "${IP_SYNC_BIN}.tmp.$$" <<'SYNC_EOF'
#!/bin/bash
# SHOES_IP_SYNC_VER=4.6.10
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

SHOES_CONF_DIR="/etc/shoes"
SHOES_LINK_FILE="${SHOES_CONF_DIR}/config.txt"
SHOES_ENV_FILE="${SHOES_CONF_DIR}/.env"
LOCK_FILE="/run/shoes-manage.lock"
DEFAULT_SS_METHOD="2022-blake3-aes-256-gcm"

env_quote() {
    local v="$1"
    v=$(printf "%s" "$v" | tr -d '\r\n')
    local esc
    esc=$(printf "%s\n" "$v" | sed "s/'/'\\\\''/g")
    printf "'%s'" "$esc"
}

urlencode() {
    local LC_ALL=C
    local str="$1" i c hex out=""
    for (( i=0; i<${#str}; i++ )); do
        c="${str:i:1}"
        case "$c" in
            [a-zA-Z0-9._~-]) out+="$c" ;;
            *) printf -v hex '%%%02X' "'$c"; out+="$hex" ;;
        esac
    done
    printf "%s" "$out"
}

is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.' octets o
    read -ra octets <<< "$ip"
    for o in "${octets[@]}"; do
        (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
}

has_ipv4_route() {
    ip -4 route show default 2>/dev/null | grep -q .
}

has_global_ipv6() {
    ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2}' | grep -vqE '^(fc|fd|fe80|::1)'
}

get_public_ipv4() {
    has_ipv4_route || { echo ""; return 0; }
    local ip="" url
    for url in "https://api-ipv4.ip.sb/ip" "https://4.ipw.cn" "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://checkip.amazonaws.com" "https://ifconfig.me/ip"; do
        ip=$(curl -fsSL -4 -A "Mozilla/5.0" --connect-timeout 3 --max-time 5 -H "Cache-Control: no-cache" "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if is_valid_ipv4 "$ip"; then echo "$ip"; return 0; fi
    done
    echo ""
}

get_public_ipv6() {
    has_global_ipv6 || { echo ""; return 0; }
    local ip="" url
    for url in "https://api-ipv6.ip.sb/ip" "https://6.ipw.cn" "https://v6.ident.me" "https://ipv6.icanhazip.com" "https://api6.ipify.org"; do
        ip=$(curl -fsSL -6 -A "Mozilla/5.0" --connect-timeout 3 --max-time 4 -H "Cache-Control: no-cache" "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if [[ "$ip" == *":"* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then echo "$ip"; return 0; fi
    done
    echo ""
}

[[ ! -f "${SHOES_ENV_FILE}" ]] && exit 0

live_v4=$(get_public_ipv4)
live_v6=$(get_public_ipv6)
has_v6_net=0
has_global_ipv6 && has_v6_net=1

if command -v flock >/dev/null 2>&1; then
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
    exec 200>"$LOCK_FILE"
    flock -w 30 -x 200 || { exec 200>&- 2>/dev/null || true; exit 0; }
fi

# shellcheck disable=SC1090
source "${SHOES_ENV_FILE}"
[[ -z "$ANYTLS_SNI" ]] && ANYTLS_SNI="cdn.cloudflare.net"
[[ -z "$ANYTLS_PASS" ]] && ANYTLS_PASS="${PUBLIC_KEY}"
[[ -z "$SOCKS_ENABLED" ]] && SOCKS_ENABLED="0"
[[ -z "$SS_METHOD" ]] && SS_METHOD="${DEFAULT_SS_METHOD}"

effective_v6="$live_v6"
if [[ -z "$live_v6" && "$has_v6_net" -eq 1 && -n "$LAST_IPV6" ]]; then
    effective_v6="$LAST_IPV6"
fi

need_regen=0
if [[ -n "$CONNECT_HOST" ]]; then
    if [[ ! -f "${SHOES_LINK_FILE}" ]] || [[ "$effective_v6" != "$LAST_IPV6" ]] || [[ -n "$live_v4" && "$live_v4" != "$LAST_IPV4" ]]; then
        need_regen=1
    fi
elif [[ -z "$live_v4" ]]; then
    if [[ ! -f "${SHOES_LINK_FILE}" ]] || [[ "$effective_v6" != "$LAST_IPV6" ]]; then
        need_regen=1
    else
        exit 0
    fi
else
    if [[ ! -f "${SHOES_LINK_FILE}" ]] || grep -q "YOUR_IPV4_HERE" "${SHOES_LINK_FILE}" 2>/dev/null || [[ "$live_v4" != "$LAST_IPV4" ]] || [[ "$effective_v6" != "$LAST_IPV6" ]]; then
        need_regen=1
    fi
fi

if [[ "$need_regen" -eq 1 ]]; then
    old_v4="$LAST_IPV4"
    old_v6="$LAST_IPV6"
    [[ -n "$live_v4" ]] && LAST_IPV4="$live_v4"
    LAST_IPV6="$effective_v6"

    tmp_env="${SHOES_ENV_FILE}.tmp.$$"
    cat > "$tmp_env" <<EOF
UUID=$(env_quote "$UUID")
PRIVATE_KEY=$(env_quote "$PRIVATE_KEY")
PUBLIC_KEY=$(env_quote "$PUBLIC_KEY")
SHID=$(env_quote "$SHID")
SS_METHOD=$(env_quote "$SS_METHOD")
SS_PASSWORD=$(env_quote "$SS_PASSWORD")
VLESS_PORT=$(env_quote "$VLESS_PORT")
ANYTLS_PORT=$(env_quote "$ANYTLS_PORT")
SS_PORT=$(env_quote "$SS_PORT")
HOST_NAME=$(env_quote "$HOST_NAME")
SNI=$(env_quote "$SNI")
ANYTLS_SNI=$(env_quote "$ANYTLS_SNI")
ANYTLS_PASS=$(env_quote "$ANYTLS_PASS")
CONNECT_HOST=$(env_quote "$CONNECT_HOST")
LAST_IPV4=$(env_quote "$LAST_IPV4")
LAST_IPV6=$(env_quote "$LAST_IPV6")
SOCKS_ENABLED=$(env_quote "$SOCKS_ENABLED")
SOCKS_PORT=$(env_quote "$SOCKS_PORT")
SOCKS_USER=$(env_quote "$SOCKS_USER")
SOCKS_PASS=$(env_quote "$SOCKS_PASS")
EOF
    chmod 600 "$tmp_env"
    mv -f "$tmp_env" "${SHOES_ENV_FILE}"

    target_host="${CONNECT_HOST:-${LAST_IPV4:-YOUR_IPV4_HERE}}"
    SS_LINK_BASE=$(printf "%s" "${SS_METHOD}:${SS_PASSWORD}" | base64 | tr -d '\r\n')
    tag_ss=$(urlencode "${HOST_NAME}-SS")
    tag_ss_v6=$(urlencode "${HOST_NAME}-SS-V6")
    tag_reality=$(urlencode "${HOST_NAME}-Reality")
    tag_anytls=$(urlencode "${HOST_NAME}-AnyTLS")
    enc_anytls_pass=$(urlencode "${ANYTLS_PASS}")

    tmp_link="${SHOES_LINK_FILE}.tmp.$$"
    cat > "$tmp_link" <<EOF
# ==================== [置顶] Shadowsocks-2022 (${SS_METHOD}) ====================
# SS2022 (IPv4) — ${HOST_NAME}-SS
ss://${SS_LINK_BASE}@${target_host}:${SS_PORT}#${tag_ss}
EOF
    if [[ -n "$LAST_IPV6" ]]; then
        cat >> "$tmp_link" <<EOF
# SS2022 (IPv6) — ${HOST_NAME}-SS-V6
ss://${SS_LINK_BASE}@[${LAST_IPV6}]:${SS_PORT}#${tag_ss_v6}
EOF
    fi
    cat >> "$tmp_link" <<EOF

# ==================== [分组 1] VLESS-Reality ====================
# Reality (IPv4) — ${HOST_NAME}-Reality
vless://${UUID}@${target_host}:${VLESS_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHID}&spx=%2F&type=tcp#${tag_reality}

# ==================== [分组 2] AnyTLS ====================
# AnyTLS (IPv4) — ${HOST_NAME}-AnyTLS
anytls://${enc_anytls_pass}@${target_host}:${ANYTLS_PORT}?security=tls&sni=${ANYTLS_SNI}&allowInsecure=1&insecure=1&type=tcp#${tag_anytls}
EOF
    if [[ "${SOCKS_ENABLED}" == "1" ]] && [[ -n "${SOCKS_PORT}" ]]; then
        tag_socks=$(urlencode "${HOST_NAME}-SOCKS5")
        enc_socks_user=$(urlencode "${SOCKS_USER}")
        enc_socks_pass=$(urlencode "${SOCKS_PASS}")
        cat >> "$tmp_link" <<EOF

# ==================== [独立开启] SOCKS5 (AI 出口) ====================
# SOCKS5 (IPv4) — ${HOST_NAME}-SOCKS5
socks5://${enc_socks_user}:${enc_socks_pass}@${target_host}:${SOCKS_PORT}#${tag_socks}
# 连接参数: server=${target_host} | port=${SOCKS_PORT} | user=${SOCKS_USER} | pass=${SOCKS_PASS}
EOF
    fi
    chmod 600 "$tmp_link"
    mv -f "$tmp_link" "${SHOES_LINK_FILE}"
    logger -t shoes-ip-sync "Dynamic IP updated: IPv4 ${old_v4:-none}->${LAST_IPV4:-none}, IPv6 ${old_v6:-none}->${LAST_IPV6:-none}" 2>/dev/null || true
fi
SYNC_EOF

    chmod 755 "${IP_SYNC_BIN}.tmp.$$"
    mv -f "${IP_SYNC_BIN}.tmp.$$" "${IP_SYNC_BIN}"

    cat > "${IP_SYNC_SERVICE}" <<EOF
[Unit]
Description=Shoes Dynamic Public IP Link Sync
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${IP_SYNC_BIN}
EOF

    cat > "${IP_SYNC_TIMER}" <<EOF
[Unit]
Description=Periodic Dynamic IP Check for Shoes Links

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable --now shoes-ip-sync.timer >/dev/null 2>&1
    CACHED_TIMER_ACTIVE="1"
    [[ "$quiet_mode" != "quiet" ]] && echo -e "${GREEN}--> 已启用动态公网 IP 后台自动同步定时任务 (每 5 分钟巡检更新)${RESET}"
}

sync_dynamic_ip() {
    local mode="$1" # cron | startup | verbose
    local pre_v4="${2:-}"
    local pre_v6="${3:-}"
    local has_pre="${4:-0}"

    if [[ ! -f "${SHOES_ENV_FILE}" ]]; then
        if [[ "$mode" == "startup" ]]; then
            if [[ "$has_pre" == "1" ]]; then
                CACHED_LIVE_V4="$pre_v4"
                CACHED_LIVE_V6="$pre_v6"
            else
                probe_dual_stack_ips
            fi
            return 0
        fi
        [[ "$mode" == "verbose" ]] && echo -e "\n${YELLOW}配置文件不存在，请先执行安装步骤。${RESET}"
        return 1
    fi

    if [[ "$mode" != "cron" ]] && check_installed && { [[ ! -f "${IP_SYNC_TIMER}" ]] || [[ ! -x "${IP_SYNC_BIN}" ]] || ! grep -q "^# SHOES_IP_SYNC_VER=${IP_SYNC_VER}$" "${IP_SYNC_BIN}" 2>/dev/null; }; then
        setup_ip_sync_timer "quiet"
    fi

    [[ "$mode" == "verbose" ]] && echo -e "\n${YELLOW}--> 正在实时核验当前公网 IPv4 / IPv6 与节点订阅状态...${RESET}"

    # 先无锁进行网络探测，避免持锁阻塞后台进程
    local live_v4 live_v6 has_v6_net=0
    if [[ "$has_pre" == "1" ]]; then
        live_v4="$pre_v4"
        live_v6="$pre_v6"
        CACHED_LIVE_V4="$live_v4"
        CACHED_LIVE_V6="$live_v6"
    else
        probe_dual_stack_ips
        live_v4="$CACHED_LIVE_V4"
        live_v6="$CACHED_LIVE_V6"
    fi
    has_global_ipv6 && has_v6_net=1

    acquire_lock || return 1
    load_env_file || { release_lock; return 1; }

    local old_v4 old_v6 effective_v6 need_regen=0 v4_diff=0 v6_diff=0
    old_v4="${LAST_IPV4:-$(extract_link_ipv4)}"
    old_v6="${LAST_IPV6:-$(extract_link_ipv6)}"

    effective_v6="$live_v6"
    if [[ -z "$live_v6" && "$has_v6_net" -eq 1 && -n "$old_v6" ]]; then
        effective_v6="$old_v6"
    fi

    if [[ -n "$CONNECT_HOST" ]]; then
        if [[ ! -f "${SHOES_LINK_FILE}" ]] || [[ "$effective_v6" != "$old_v6" ]] || [[ -n "$live_v4" && "$live_v4" != "$LAST_IPV4" ]]; then
            [[ "$effective_v6" != "$old_v6" ]] && v6_diff=1
            generate_links "quiet" "${live_v4:-$old_v4}" "$effective_v6" "1"
            if [[ "$v6_diff" -eq 1 ]]; then
                SYNC_V6_CHANGED=1
                SYNC_V6_OLD="$old_v6"
                logger -t shoes-ip-sync "Dynamic IPv6 updated (DDNS mode): ${old_v6:-none}->${effective_v6:-none}" 2>/dev/null || true
            fi
        fi
        release_lock
        if [[ "$mode" == "verbose" ]]; then
            echo -e "${GREEN}--> 当前 IPv4 节点绑定 DDNS/固定地址: ${CYAN}${CONNECT_HOST}${RESET} ${GRAY}(实时 IPv4: ${live_v4:-未知})${RESET}"
            [[ -n "$effective_v6" ]] && echo -e "${GREEN}--> 当前 IPv6 节点地址 (SS2022): ${CYAN}${effective_v6}${RESET}"
        fi
        return 0
    fi

    if [[ -z "$live_v4" ]]; then
        [[ "$effective_v6" != "$old_v6" ]] && v6_diff=1
        if [[ ! -f "${SHOES_LINK_FILE}" ]] || [[ "$v6_diff" -eq 1 ]]; then
            generate_links "quiet" "$old_v4" "$effective_v6" "1"
            if [[ "$v6_diff" -eq 1 ]]; then
                SYNC_V6_CHANGED=1
                SYNC_V6_OLD="$old_v6"
                logger -t shoes-ip-sync "Dynamic IPv6 updated (IPv4 unavailable): ${old_v6:-none}->${effective_v6:-none}" 2>/dev/null || true
            fi
        fi
        release_lock
        if [[ "$mode" == "verbose" ]]; then
            [[ "$v6_diff" -eq 1 ]] && echo -e "${GREEN}--> 检测到动态 IPv6 已变更: ${YELLOW}${old_v6:-无}${RESET} -> ${CYAN}${effective_v6:-无}${RESET}"
            echo -e "${YELLOW}--> 暂时无法探测外部公网 IPv4，已保留上次缓存节点信息。${RESET}"
        fi
        return 0
    fi

    [[ "$live_v4" != "$old_v4" ]] && v4_diff=1
    [[ "$effective_v6" != "$old_v6" ]] && v6_diff=1

    if [[ ! -f "${SHOES_LINK_FILE}" ]] || grep -q "YOUR_IPV4_HERE" "${SHOES_LINK_FILE}" 2>/dev/null || [[ "$v4_diff" -eq 1 ]] || [[ "$v6_diff" -eq 1 ]]; then
        need_regen=1
    fi

    if [[ "$need_regen" -eq 1 ]]; then
        generate_links "quiet" "$live_v4" "$effective_v6" "1"
        logger -t shoes-ip-sync "Dynamic IP updated: IPv4 ${old_v4:-none}->${live_v4}, IPv6 ${old_v6:-none}->${effective_v6:-none}" 2>/dev/null || true
        if [[ "$v4_diff" -eq 1 ]]; then
            SYNC_V4_CHANGED=1
            SYNC_V4_OLD="$old_v4"
        fi
        if [[ "$v6_diff" -eq 1 ]]; then
            SYNC_V6_CHANGED=1
            SYNC_V6_OLD="$old_v6"
        fi
        if [[ "$mode" == "verbose" ]]; then
            [[ "$v4_diff" -eq 1 ]] && echo -e "${GREEN}--> 检测到动态 IPv4 已变更: ${YELLOW}${old_v4:-未知}${RESET} -> ${CYAN}${live_v4}${RESET}"
            [[ "$v6_diff" -eq 1 ]] && echo -e "${GREEN}--> 检测到动态 IPv6 已变更: ${YELLOW}${old_v6:-无}${RESET} -> ${CYAN}${effective_v6:-无}${RESET}"
            echo -e "${GREEN}--> 节点订阅链接已自动更新为最新公网 IP！${RESET}"
        fi
    else
        if [[ -z "$LAST_IPV4" ]] || [[ "$LAST_IPV6" != "$effective_v6" ]]; then
            LAST_IPV4="$live_v4"
            LAST_IPV6="$effective_v6"
            save_env_file
        fi
        if [[ "$mode" == "verbose" ]]; then
            echo -e "${GREEN}--> 当前公网 IP 未变动 (IPv4: ${CYAN}${live_v4}${GREEN}${effective_v6:+ | IPv6: ${CYAN}${effective_v6}${GREEN}})，节点已是最新状态。${RESET}"
        fi
    fi
    release_lock
    return 0
}

# ================== 架构检测与无损沙盒原子下载 ==================
check_arch() {
    case "$(uname -m)" in
        x86_64)
            GNU_FILE="shoes-x86_64-unknown-linux-gnu.tar.gz"
            MUSL_FILE="shoes-x86_64-unknown-linux-musl.tar.gz"
            ;;
        aarch64|arm64)
            GNU_FILE="shoes-aarch64-unknown-linux-gnu.tar.gz"
            MUSL_FILE="shoes-aarch64-unknown-linux-musl.tar.gz"
            ;;
        *)
            echo -e "${RED}不支持的 CPU 架构: $(uname -m)！${RESET}"
            return 1
            ;;
    esac
    return 0
}

get_latest_version() {
    LATEST_VER=""
    GH_DL_PREFIX="https://github.com"

    local loc_ver="" effective_url="" mode
    local curl_opts=()
    for mode in "v4" "auto"; do
        [[ "$mode" == "v4" ]] && curl_opts=("-4") || curl_opts=()

        loc_ver=$(curl "${curl_opts[@]}" -sS --connect-timeout 6 --max-time 10 -D - -o /dev/null \
            "https://github.com/cfal/shoes/releases/latest" 2>/dev/null \
            | grep -i '^location:' | tail -n 1 | tr -d '\r\n[:space:]' \
            | awk -F'/releases/tag/' '{print $2}' | sed 's/^v//; s/[/?#].*//')
        if is_valid_semver_tag "$loc_ver"; then
            LATEST_VER="$loc_ver"
            return 0
        fi

        effective_url=$(curl "${curl_opts[@]}" -fsSL --connect-timeout 6 --max-time 10 -o /dev/null -w '%{url_effective}' \
            "https://github.com/cfal/shoes/releases/latest" 2>/dev/null || true)
        if [[ "$effective_url" == *"/releases/tag/"* ]]; then
            loc_ver=$(echo "$effective_url" | awk -F'/releases/tag/' '{print $2}' | sed 's/^v//; s/[/?#].*//' | tr -d '\r\n[:space:]')
            if is_valid_semver_tag "$loc_ver"; then
                LATEST_VER="$loc_ver"
                return 0
            fi
        fi
    done

    for mode in "v4" "auto"; do
        [[ "$mode" == "v4" ]] && curl_opts=("-4") || curl_opts=()
        loc_ver=$(curl "${curl_opts[@]}" -fsSL -H "Accept: application/vnd.github+json" -A "eshoes-updater/4.6.10" \
            --connect-timeout 6 --max-time 10 "https://api.github.com/repos/cfal/shoes/releases/latest" 2>/dev/null \
            | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v?[^"]+"' | head -n 1 \
            | sed -E 's/.*"v?([^"]+)"/\1/' | tr -d '\r\n[:space:]')
        if is_valid_semver_tag "$loc_ver"; then
            LATEST_VER="$loc_ver"
            return 0
        fi
    done

    # 若 GitHub 直连受限，询问用户是否允许使用第三方镜像探测版本与下载
    if [[ -t 0 ]]; then
        echo -e "${YELLOW}警告：直连 GitHub 获取最新版本失败。${RESET}"
        read -r -p "  是否尝试通过第三方代理镜像 (ghfast.top / gh-proxy.com) 获取？[y/N]: " use_mirror || return 1
        if [[ "$use_mirror" =~ ^[yY]$ ]]; then
            local mirrors=(
                "https://ghfast.top/https://github.com"
                "https://gh-proxy.com/https://github.com"
            )
            local m
            for m in "${mirrors[@]}"; do
                effective_url=$(curl -fsSL --connect-timeout 6 --max-time 10 -o /dev/null -w '%{url_effective}' \
                    "${m}/cfal/shoes/releases/latest" 2>/dev/null || true)
                if [[ "$effective_url" == *"/releases/tag/"* ]]; then
                    loc_ver=$(echo "$effective_url" | awk -F'/releases/tag/' '{print $2}' | sed 's/^v//; s/[/?#].*//' | tr -d '\r\n[:space:]')
                    if is_valid_semver_tag "$loc_ver"; then
                        LATEST_VER="$loc_ver"
                        GH_DL_PREFIX="$m"
                        echo -e "${YELLOW}--> 已切换至镜像源: ${m%/https://*}${RESET}"
                        return 0
                    fi
                fi
            done
        fi
    fi

    echo -e "${RED}无法获取 Shoes 最新版本号，请检查服务器到 GitHub 的网络连接！${RESET}"
    return 1
}

# 返回码: 0=已成功安装/更新, 2=已是最新版本无需更新, 1=失败
download_shoes_smart() {
    local force_update="$1"

    echo -e "${YELLOW}--> 正在准备 Shoes 核心文件...${RESET}"

    if [[ "$force_update" != "force" ]] && [[ -x "${SHOES_BIN}" ]]; then
        if "${SHOES_BIN}" --version >/dev/null 2>&1; then
            echo -e "${GREEN}检测到当前核心可用 ($(get_local_version))，跳过下载。${RESET}"
            return 0
        fi
    fi

    get_latest_version || return 1
    CACHED_LATEST_VER="$LATEST_VER"
    now_epoch_to_reply
    CORE_CHECK_TS="$REPLY"
    save_core_ver_cache "$CORE_CHECK_TS" "$CACHED_LATEST_VER"
    check_arch || return 1

    local cur_ver
    cur_ver=$(get_local_version | sed 's/^v//')
    if [[ "$force_update" == "force" ]]; then
        if [[ "$cur_ver" == "$LATEST_VER" ]]; then
            echo -e "${GREEN}当前核心已是最新版本 (v${LATEST_VER})，无需重复下载或重启！${RESET}"
            refresh_core_update_state
            return 2
        elif [[ "$cur_ver" != "未安装" && "$cur_ver" != "未知" ]] && version_gt "$cur_ver" "$LATEST_VER"; then
            echo -e "${CYAN}当前本地核心 (v${cur_ver}) 已高于远程稳定版 (v${LATEST_VER})，无需降级覆盖！${RESET}"
            refresh_core_update_state
            return 2
        fi
    fi

    local work_tmp
    work_tmp=$(mktemp -d /tmp/shoesdl.XXXXXX) || return 1
    register_tmp_path "$work_tmp"

    # 尝试从 GitHub 直连获取官方校验文件 (若存在则严格校验 SHA256；已切镜像时跳过直连等待)
    local sums_file="${work_tmp}/sha256sums.txt"
    local has_sums=0
    local sum_name
    if [[ "$GH_DL_PREFIX" == "https://github.com" ]]; then
        for sum_name in "SHA256SUMS" "sha256sums.txt"; do
            if curl -fsSL --connect-timeout 5 --max-time 10 -o "$sums_file" \
                "https://github.com/cfal/shoes/releases/download/v${LATEST_VER}/${sum_name}" 2>/dev/null && [[ -s "$sums_file" ]]; then
                has_sums=1
                break
            fi
        done
    fi

    local candidate_bin=""
    local variant_label=""
    local dl_prefixes=("${GH_DL_PREFIX}")

    local mirror_asked=0
    local item pkg_name prefix dl_url pkg_sha256_url expected_sha actual_sha found_bin dl_ok
    for item in "GNU:${GNU_FILE}" "MUSL:${MUSL_FILE}"; do
        variant_label="${item%%:*}"
        pkg_name="${item#*:}"
        echo -e "${YELLOW}--> 尝试下载 ${variant_label} 版本 (v${LATEST_VER})...${RESET}"

        local idx=0
        while (( idx < ${#dl_prefixes[@]} )); do
            prefix="${dl_prefixes[$idx]}"
            idx=$((idx + 1))
            dl_ok=0

            rm -f "${work_tmp}/shoes.tar.gz"
            rm -rf "${work_tmp}/extract"
            mkdir -p "${work_tmp}/extract"
            dl_url="${prefix}/cfal/shoes/releases/download/v${LATEST_VER}/${pkg_name}"

            if curl -4 -fsSL --connect-timeout 10 --max-time 60 --retry 1 -o "${work_tmp}/shoes.tar.gz" "$dl_url" 2>/dev/null || \
               curl -fsSL --connect-timeout 10 --max-time 60 --retry 1 -o "${work_tmp}/shoes.tar.gz" "$dl_url" 2>/dev/null || \
               { command -v wget >/dev/null 2>&1 && (wget -4 --timeout=15 --tries=2 -qO "${work_tmp}/shoes.tar.gz" "$dl_url" 2>/dev/null || \
                 wget --timeout=15 --tries=2 -qO "${work_tmp}/shoes.tar.gz" "$dl_url" 2>/dev/null); }; then

                if [[ ! -s "${work_tmp}/shoes.tar.gz" ]]; then
                    continue
                fi

                # 校验 SHA256 (若存在官方汇总文件或单文件 .sha256)
                if [[ "$has_sums" -eq 1 ]] && command -v sha256sum >/dev/null 2>&1; then
                    expected_sha=$(awk -v f="$pkg_name" '{ name=$2; sub(/^\*/, "", name); if (name == f) { print $1; exit } }' "$sums_file")
                    if [[ -n "$expected_sha" ]]; then
                        actual_sha=$(sha256sum "${work_tmp}/shoes.tar.gz" | awk '{print $1}')
                        if [[ "$actual_sha" != "$expected_sha" ]]; then
                            echo -e "${RED}警告：${pkg_name} SHA256 校验失败，已丢弃损坏或被篡改的包！${RESET}"
                            continue
                        fi
                    fi
                elif command -v sha256sum >/dev/null 2>&1; then
                    pkg_sha256_url="${dl_url}.sha256"
                    if curl -fsSL --connect-timeout 5 --max-time 8 -o "${work_tmp}/pkg.sha256" "$pkg_sha256_url" 2>/dev/null && [[ -s "${work_tmp}/pkg.sha256" ]]; then
                        expected_sha=$(awk '{print $1}' "${work_tmp}/pkg.sha256" | head -n 1)
                        actual_sha=$(sha256sum "${work_tmp}/shoes.tar.gz" | awk '{print $1}')
                        if [[ -n "$expected_sha" && "$actual_sha" != "$expected_sha" ]]; then
                            echo -e "${RED}警告：${pkg_name} SHA256 校验失败，已丢弃！${RESET}"
                            continue
                        fi
                    fi
                fi

                if tar -xzf "${work_tmp}/shoes.tar.gz" -C "${work_tmp}/extract" 2>/dev/null; then
                    dl_ok=1
                    found_bin=$(find "${work_tmp}/extract" -maxdepth 2 -type f -name "shoes" | head -n 1)
                    if [[ -n "$found_bin" ]]; then
                        chmod +x "$found_bin"
                        if "$found_bin" --version >/dev/null 2>&1; then
                            candidate_bin="$found_bin"
                            break 2
                        fi
                    fi
                fi
            fi

            # 下载成功但二进制与当前 glibc 不兼容时，直接跳到备选包 (MUSL)，不误报网络失败
            if [[ "$dl_ok" -eq 1 ]]; then
                break
            fi

            # 仅当 GitHub 直连下载真正失败时，征求用户确认是否追加第三方镜像
            if [[ "$prefix" == "https://github.com" && "$mirror_asked" -eq 0 && -t 0 ]]; then
                mirror_asked=1
                echo -e "${YELLOW}GitHub 直连下载 ${pkg_name} 失败。${RESET}"
                read -r -p "  是否使用第三方镜像源 (ghfast.top / gh-proxy.com) 下载？(无官方校验文件时请谨慎确认) [y/N]: " allow_m || allow_m="n"
                if [[ "$allow_m" =~ ^[yY]$ ]]; then
                    dl_prefixes+=("https://ghfast.top/https://github.com" "https://gh-proxy.com/https://github.com")
                fi
            fi
        done
        echo -e "${YELLOW}${variant_label} 版本不可用或运行环境不匹配，正在尝试备选包...${RESET}"
    done

    if [[ -z "$candidate_bin" ]]; then
        cleanup_tmp_path "$work_tmp"
        echo -e "${RED}严重错误：新版本下载或运行校验失败！已保留原有核心不受影响。${RESET}"
        return 1
    fi

    if [[ -f "${SHOES_CONF_FILE}" ]]; then
        if ! "$candidate_bin" --dry-run "${SHOES_CONF_FILE}" >/dev/null 2>&1; then
            echo -e "${RED}警告：新核心 (v${LATEST_VER}) 对现有 config.yaml 预检 (--dry-run) 未通过！已中止替换以保护现网节点：${RESET}"
            "$candidate_bin" --dry-run "${SHOES_CONF_FILE}" || true
            cleanup_tmp_path "$work_tmp"
            return 1
        fi
    fi

    mkdir -p "$(dirname "${SHOES_BIN}")"
    [[ -f "${SHOES_BIN}" ]] && cp -a "${SHOES_BIN}" "${SHOES_BIN}.bak" 2>/dev/null || true
    if ! install -m 755 "$candidate_bin" "${SHOES_BIN}.new" || ! mv -f "${SHOES_BIN}.new" "${SHOES_BIN}"; then
        rm -f "${SHOES_BIN}.new"
        cleanup_tmp_path "$work_tmp"
        echo -e "${RED}错误：写入 ${SHOES_BIN} 失败，请检查磁盘空间或挂载权限！${RESET}"
        return 1
    fi
    cleanup_tmp_path "$work_tmp"
    CACHED_LOCAL_VER=""
    refresh_core_update_state
    get_local_version_cached
    echo -e "${GREEN}${variant_label} 版本部署并通过校验！当前核心版本: ${CACHED_LOCAL_VER}${RESET}"
    return 0
}

cleanup_keep_backups() {
    rm -f "$1" "$2" "$3" "$4" "$5" 2>/dev/null || true
}

rollback_keep_backups() {
    local c_bak="$1" e_bak="$2" cert_bak="$3" key_bak="$4" s_bak="$5"
    [[ -f "$c_bak" ]] && mv -f "$c_bak" "${SHOES_CONF_FILE}"
    [[ -f "$e_bak" ]] && mv -f "$e_bak" "${SHOES_ENV_FILE}"
    [[ -f "$cert_bak" ]] && mv -f "$cert_bak" "${SHOES_CONF_DIR}/cert.pem"
    [[ -f "$key_bak" ]] && mv -f "$key_bak" "${SHOES_CONF_DIR}/key.pem"
    [[ -f "$s_bak" ]] && mv -f "$s_bak" "${SYSTEMD_FILE}"
    apply_conf_permissions
    cleanup_keep_backups "$c_bak" "$e_bak" "$cert_bak" "$key_bak" "$s_bak"
}

# ================== 核心安装逻辑 ==================
install_shoes() {
    local install_mode="$1"

    if [[ "$install_mode" == "new" ]] && check_installed; then
        echo -e "\n${YELLOW}警告：检测到本机已安装 Shoes，全新安装将覆盖所有现有端口、密钥与订阅链接！${RESET}"
        read -r -p "  确认继续全新安装？[y/N]: " confirm_reinstall || return 0
        if [[ ! "$confirm_reinstall" =~ ^[yY]$ ]]; then
            echo -e "${GREEN}已取消全新安装。${RESET}"
            return 0
        fi
    fi

    clear
    ui_prepare_layout
    echo -e "${LINE_HEAVY}"
    ui_title_center "${CYAN}开始部署 E-Shoes 代理节点${RESET}"
    echo -e "${LINE_HEAVY}"

    sync_system_time
    if ! download_shoes_smart "normal"; then
        echo -e "${RED}核心准备失败，已中止安装流程。${RESET}"
        return 1
    fi
    rm -f "${SHOES_BIN}.bak"

    ensure_shoes_user || true
    mkdir -p "${SHOES_CONF_DIR}"

    local OLD_SS_PORT="" OLD_VLESS_PORT="" OLD_ANYTLS_PORT="" OLD_SOCKS_PORT=""
    local k_conf_bak="${SHOES_CONF_FILE}.keepbak.$$"
    local k_env_bak="${SHOES_ENV_FILE}.keepbak.$$"
    local k_cert_bak="${SHOES_CONF_DIR}/cert.pem.keepbak.$$"
    local k_key_bak="${SHOES_CONF_DIR}/key.pem.keepbak.$$"
    local k_svc_bak="${SYSTEMD_FILE}.keepbak.$$"
    if [[ -f "${SHOES_ENV_FILE}" ]]; then
        OLD_SS_PORT=$(get_env_val "SS_PORT")
        OLD_VLESS_PORT=$(get_env_val "VLESS_PORT")
        OLD_ANYTLS_PORT=$(get_env_val "ANYTLS_PORT")
        OLD_SOCKS_PORT=$(get_env_val "SOCKS_PORT")
    fi

    if [[ "$install_mode" == "keep" ]] && [[ -f "${SHOES_ENV_FILE}" ]] && [[ -f "${SHOES_CONF_FILE}" ]]; then
        [[ -f "${SHOES_CONF_FILE}" ]] && cp -a "${SHOES_CONF_FILE}" "$k_conf_bak"
        [[ -f "${SHOES_ENV_FILE}" ]] && cp -a "${SHOES_ENV_FILE}" "$k_env_bak"
        [[ -f "${SHOES_CONF_DIR}/cert.pem" ]] && cp -a "${SHOES_CONF_DIR}/cert.pem" "$k_cert_bak"
        [[ -f "${SHOES_CONF_DIR}/key.pem" ]] && cp -a "${SHOES_CONF_DIR}/key.pem" "$k_key_bak"
        [[ -f "${SYSTEMD_FILE}" ]] && cp -a "${SYSTEMD_FILE}" "$k_svc_bak"

        echo -e "${GREEN}--> 正在读取现有配置文件，检查端口、算法与节点信息...${RESET}"
        load_env_file

        if [[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]]; then
            [[ -z "$PRIVATE_KEY" ]] && PRIVATE_KEY=$(grep 'private_key:' "${SHOES_CONF_FILE}" | head -n 1 | awk -F"['\"]" '{print $2}')
            if [[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]]; then
                echo -e "${YELLOW}--> 检测到 Reality 密钥残缺，已自动重新生成密钥对！${RESET}"
                local kp
                kp=$("${SHOES_BIN}" generate-reality-keypair 2>/dev/null)
                PRIVATE_KEY=$(echo "$kp" | grep -i "private key" | awk '{print $NF}')
                PUBLIC_KEY=$(echo "$kp" | grep -i "public key" | awk '{print $NF}')
                if [[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]]; then
                    echo -e "${RED}严重错误：generate-reality-keypair 重新生成密钥失败！${RESET}"
                    rollback_keep_backups "$k_conf_bak" "$k_env_bak" "$k_cert_bak" "$k_key_bak" "$k_svc_bak"
                    return 1
                fi
            fi
        fi
        if [[ -z "$UUID" ]]; then
            UUID=$(generate_uuid)
            if [[ -z "$UUID" ]]; then
                echo -e "${RED}严重错误：无法生成 UUID！${RESET}"
                rollback_keep_backups "$k_conf_bak" "$k_env_bak" "$k_cert_bak" "$k_key_bak" "$k_svc_bak"
                return 1
            fi
            echo -e "${YELLOW}--> 检测到 UUID 缺失，已自动重新生成！${RESET}"
        fi
        if [[ -z "$SHID" ]]; then
            SHID=$(openssl rand -hex 8)
            echo -e "${YELLOW}--> 检测到 Short ID 缺失，已自动重新生成！${RESET}"
        fi
        [[ -z "$HOST_NAME" ]] && HOST_NAME=$(hostname)
        [[ -z "$HOST_NAME" ]] && HOST_NAME="ShoeServer"

        if [[ -z "$ANYTLS_PASS" ]]; then
            ANYTLS_PASS="${PUBLIC_KEY}"
        fi

        if ! is_valid_ss2022_key "$SS_METHOD" "$SS_PASSWORD"; then
            SS_PASSWORD=$(generate_ss2022_key "$SS_METHOD")
            echo -e "${YELLOW}--> 检测到原 SS-2022 密钥长度或格式与 ${SS_METHOD} 不匹配，已自动重新生成合规密钥！${RESET}"
        fi

        local tries
        if ! is_valid_port "$VLESS_PORT"; then
            VLESS_PORT=$(pick_vless_port)
            echo -e "${YELLOW}--> 检测到原 VLESS 端口无效或超出范围，已自动迁移至: ${VLESS_PORT}${RESET}"
        fi
        if ! is_valid_port "$SS_PORT" || [[ "$SS_PORT" == "$VLESS_PORT" ]]; then
            tries=0
            while (( tries < 100 )); do
                SS_PORT=$(pick_random_port)
                [[ "$SS_PORT" != "$VLESS_PORT" ]] && break
                tries=$((tries + 1))
            done
            echo -e "${YELLOW}--> 检测到原 SS2022 端口无效或冲突，已自动迁移至: ${SS_PORT}${RESET}"
        fi
        if ! is_valid_port "$ANYTLS_PORT" || [[ "$ANYTLS_PORT" == "$VLESS_PORT" ]] || [[ "$ANYTLS_PORT" == "$SS_PORT" ]]; then
            tries=0
            while (( tries < 100 )); do
                ANYTLS_PORT=$(pick_random_port)
                [[ "$ANYTLS_PORT" != "$VLESS_PORT" ]] && [[ "$ANYTLS_PORT" != "$SS_PORT" ]] && break
                tries=$((tries + 1))
            done
            echo -e "${YELLOW}--> 检测到原 AnyTLS 端口无效或冲突，已自动迁移至: ${ANYTLS_PORT}${RESET}"
        fi

        if [[ "$SOCKS_ENABLED" == "1" ]]; then
            if ! is_valid_port "$SOCKS_PORT" || [[ "$SOCKS_PORT" == "$VLESS_PORT" ]] || [[ "$SOCKS_PORT" == "$SS_PORT" ]] || [[ "$SOCKS_PORT" == "$ANYTLS_PORT" ]]; then
                tries=0
                while (( tries < 100 )); do
                    SOCKS_PORT=$(pick_random_port)
                    [[ "$SOCKS_PORT" != "$VLESS_PORT" ]] && [[ "$SOCKS_PORT" != "$SS_PORT" ]] && [[ "$SOCKS_PORT" != "$ANYTLS_PORT" ]] && break
                    tries=$((tries + 1))
                done
                echo -e "${YELLOW}--> 检测到已开启的 SOCKS5 端口冲突或无效，已自动迁移至: ${SOCKS_PORT}${RESET}"
            fi
            [[ -z "$SOCKS_USER" ]] && SOCKS_USER=$(generate_socks_user)
            [[ -z "$SOCKS_PASS" ]] && SOCKS_PASS=$(generate_socks_pass)
        fi

        SNI=$(normalize_and_validate_sni "$SNI" || echo "www.apple.com")
        if [[ "$SNI" == "icloud.com" ]]; then
            SNI="www.apple.com"
            echo -e "${YELLOW}--> 已自动将旧的 Reality SNI (icloud.com) 升级为 ${SNI}${RESET}"
        fi

        SKIP_CERT=0
        ANYTLS_SNI=$(normalize_and_validate_sni "$ANYTLS_SNI" || echo "")
        if [[ -z "$ANYTLS_SNI" ]] || [[ "$ANYTLS_SNI" == "icloud.com" ]] || [[ "$ANYTLS_SNI" == "$SNI" ]]; then
            ANYTLS_SNI="cdn.cloudflare.net"
            [[ "$ANYTLS_SNI" == "$SNI" ]] && ANYTLS_SNI="ajax.cloudflare.com"
            echo -e "${YELLOW}--> 已分离 AnyTLS 自签证书域名为 ${ANYTLS_SNI}，即将重新生成证书...${RESET}"
            SKIP_CERT=0
        elif [[ -f "${SHOES_CONF_DIR}/cert.pem" ]] && [[ -f "${SHOES_CONF_DIR}/key.pem" ]]; then
            echo -e "${GREEN}--> 检测到现有合规 TLS 证书，跳过生成...${RESET}"
            SKIP_CERT=1
        fi
    else
        if [[ "$install_mode" == "keep" ]]; then
            echo -e "${RED}警告：未检测到完整的旧配置环境，将自动执行全新安装！${RESET}"
        fi

        echo -e "${YELLOW}--> 正在生成全新的安全密钥与端口 (全部锁定在 ${PORT_MIN}-${PORT_MAX})...${RESET}"
        HOST_NAME=$(hostname)
        [[ -z "$HOST_NAME" ]] && HOST_NAME="ShoeServer"

        SNI="www.apple.com"
        ANYTLS_SNI="cdn.cloudflare.net"
        CONNECT_HOST=""
        LAST_IPV4=""
        LAST_IPV6=""
        SOCKS_ENABLED="0"
        SOCKS_PORT=""
        SOCKS_USER=""
        SOCKS_PASS=""

        systemctl stop shoes >/dev/null 2>&1 || true

        VLESS_PORT=$(pick_vless_port)
        local tries=0
        while (( tries < 100 )); do
            SS_PORT=$(pick_random_port)
            [[ "$SS_PORT" != "$VLESS_PORT" ]] && break
            tries=$((tries + 1))
        done
        tries=0
        while (( tries < 100 )); do
            ANYTLS_PORT=$(pick_random_port)
            [[ "$ANYTLS_PORT" != "$SS_PORT" ]] && [[ "$ANYTLS_PORT" != "$VLESS_PORT" ]] && break
            tries=$((tries + 1))
        done

        UUID=$(generate_uuid)
        if [[ -z "$UUID" ]]; then
            echo -e "${RED}严重错误：无法生成 UUID！${RESET}"
            return 1
        fi
        KEYPAIR=$("${SHOES_BIN}" generate-reality-keypair 2>/dev/null)
        PRIVATE_KEY=$(echo "$KEYPAIR" | grep -i "private key" | awk '{print $NF}')
        PUBLIC_KEY=$(echo "$KEYPAIR" | grep -i "public key" | awk '{print $NF}')
        if [[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]]; then
            echo -e "${RED}严重错误：generate-reality-keypair 生成密钥失败！${RESET}"
            return 1
        fi
        SHID=$(openssl rand -hex 8)
        ANYTLS_PASS=$(generate_anytls_pass)

        SS_METHOD="${DEFAULT_SS_METHOD}"
        SS_PASSWORD=$(generate_ss2022_key "$SS_METHOD")
        SKIP_CERT=0
    fi

    if [[ "$SKIP_CERT" -eq 0 ]]; then
        echo -e "${YELLOW}--> 正在生成包含 SAN 扩展的自签 TLS 证书 (365天标准周期)...${RESET}"
        if ! generate_self_signed_cert "${ANYTLS_SNI}"; then
            echo -e "${RED}错误：自签 TLS 证书生成失败！${RESET}"
            [[ "$install_mode" == "keep" ]] && rollback_keep_backups "$k_conf_bak" "$k_env_bak" "$k_cert_bak" "$k_key_bak" "$k_svc_bak"
            return 1
        fi
    fi

    echo -e "${YELLOW}--> 正在检测服务器网络栈环境并写入配置...${RESET}"
    if ! write_shoes_configs; then
        echo -e "${RED}错误：写入 Shoes 配置文件失败，请检查磁盘空间或权限！${RESET}"
        [[ "$install_mode" == "keep" ]] && rollback_keep_backups "$k_conf_bak" "$k_env_bak" "$k_cert_bak" "$k_key_bak" "$k_svc_bak"
        return 1
    fi
    if [[ "$BIND_ADDR" == "[::]" ]]; then
        echo -e "${GREEN}检测到本地已开启 IPv6 协议栈，核心服务已启用双栈监听 [::] (IPv4+IPv6)${RESET}"
    else
        echo -e "${YELLOW}系统底层已禁用 IPv6 或 bindv6only 受限，将仅监听 0.0.0.0 (IPv4) 防止异常${RESET}"
    fi

    local pre_fw_type
    pre_fw_type=$(detect_firewall)
    fw_open_active_ports "$pre_fw_type"
    write_systemd_service

    echo -e "${YELLOW}--> 正在优化系统级文件描述符与网络参数 (独立配置文件，不冲突全局 BBR)...${RESET}"
    mkdir -p /etc/security/limits.d /etc/sysctl.d
    cat > "${LIMITS_CONF}" <<EOF
* soft nofile 65535
* hard nofile 1048576
root soft nofile 65535
root hard nofile 1048576
EOF

    modprobe tcp_bbr >/dev/null 2>&1 || true
    cat > "${SYSCTL_CONF}" <<'EOF'
fs.file-max = 1048576
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_probes = 3
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_max_tw_buckets = 32768
net.ipv4.tcp_tw_reuse = 1
EOF
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        {
            echo "net.core.default_qdisc = fq"
            echo "net.ipv4.tcp_congestion_control = bbr"
        } >> "${SYSCTL_CONF}"
    fi
    if [[ "$BIND_ADDR" == "[::]" ]]; then
        echo "net.ipv6.bindv6only = 0" >> "${SYSCTL_CONF}"
    fi
    sysctl -p "${SYSCTL_CONF}" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
    if [[ "$BIND_ADDR" == "[::]" ]] && [[ "$(sysctl -n net.ipv6.bindv6only 2>/dev/null)" == "1" ]]; then
        sysctl -w net.ipv6.bindv6only=0 >/dev/null 2>&1 || true
        echo -e "${YELLOW}注意：检测到更高优先级的 sysctl 配置覆盖了 net.ipv6.bindv6only=1，已临时重置为 0 (请检查 /etc/sysctl.d/99-*.conf)。${RESET}"
    fi

    echo -e "${YELLOW}--> 正在注册并启动系统服务 (运行身份: $(get_service_user))...${RESET}"
    systemctl daemon-reload
    systemctl enable shoes >/dev/null 2>&1
    systemctl restart shoes
    if wait_service_active; then
        cleanup_keep_backups "$k_conf_bak" "$k_env_bak" "$k_cert_bak" "$k_key_bak" "$k_svc_bak"
        sync_firewall_ports "$OLD_SS_PORT" "$OLD_VLESS_PORT" "$OLD_ANYTLS_PORT" "$OLD_SOCKS_PORT"
        echo -e "${YELLOW}--> 正在生成节点订阅链接 (VLESS/AnyTLS 仅保留 IPv4)...${RESET}"
        generate_links
        setup_ip_sync_timer
        invalidate_ui_caches
        refresh_core_update_state

        echo -e "\n${GREEN}Shoes 部署完成！当前分配端口均在 20300 之后：${RESET}"
        echo -e "  - ${CYAN}SS-2022 端口:${RESET} ${SS_PORT} (${SS_METHOD} | IPv4 & IPv6)"
        echo -e "  - ${CYAN}VLESS 端口:${RESET}   ${VLESS_PORT} (仅 IPv4)"
        echo -e "  - ${CYAN}AnyTLS 端口:${RESET}  ${ANYTLS_PORT} (仅 IPv4)"
        if [[ "$SOCKS_ENABLED" == "1" ]] && [[ -n "$SOCKS_PORT" ]]; then
            echo -e "  - ${CYAN}SOCKS5 端口:${RESET}  ${SOCKS_PORT} (已保留独立开启状态)"
        fi

        echo -e "${LINE_LIGHT}"
        cat "${SHOES_LINK_FILE}"
        echo -e "${LINE_LIGHT}"
    else
        echo -e "${RED}服务启动失败！以下为调试信息：${RESET}"
        "${SHOES_BIN}" --dry-run "${SHOES_CONF_FILE}" || true
        if [[ "$install_mode" == "keep" ]]; then
            echo -e "${YELLOW}--> 正在自动回滚至修复前配置并恢复服务...${RESET}"
            rollback_keep_backups "$k_conf_bak" "$k_env_bak" "$k_cert_bak" "$k_key_bak" "$k_svc_bak"
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl restart shoes >/dev/null 2>&1 || true
        else
            cleanup_keep_backups "$k_conf_bak" "$k_env_bak" "$k_cert_bak" "$k_key_bak" "$k_svc_bak"
        fi
        invalidate_ui_caches
        refresh_core_update_state
        return 1
    fi
}

# ================== 修改协议端口功能 ==================
prompt_single_port() {
    local proto_name="$1"
    local current_port="$2"
    local other_p1="$3"
    local other_p2="$4"
    local is_vless="$5"
    local other_p3="$6"
    local input_port=""

    while true; do
        read -r -p "  请输入新的 ${proto_name} 端口 [范围 ${PORT_MIN}-${PORT_MAX}，直接回车则随机分配]: " input_port || return 1
        if [[ -z "$input_port" ]]; then
            local tries=0
            while (( tries < 100 )); do
                if [[ "$is_vless" == "1" ]]; then
                    input_port=$(pick_vless_port "$current_port" "$other_p1" "$other_p2" "$other_p3")
                else
                    input_port=$(pick_random_port)
                fi
                [[ "$input_port" != "$current_port" ]] \
                    && [[ "$input_port" != "$other_p1" ]] \
                    && [[ "$input_port" != "$other_p2" ]] \
                    && { [[ -z "$other_p3" ]] || [[ "$input_port" != "$other_p3" ]]; } \
                    && break
                tries=$((tries + 1))
            done
            echo -e "  ${GREEN}--> 已随机分配新端口: ${input_port}${RESET}"
            NEW_PORT_RESULT="$input_port"
            return 0
        elif is_valid_port "$input_port"; then
            if [[ "$input_port" == "$other_p1" ]] || [[ "$input_port" == "$other_p2" ]] || { [[ -n "$other_p3" ]] && [[ "$input_port" == "$other_p3" ]]; }; then
                echo -e "  ${RED}错误：该端口已与其他协议端口冲突，请换一个！${RESET}"
            elif [[ "$input_port" != "$current_port" ]] && is_port_used "$input_port"; then
                echo -e "  ${RED}错误：端口 ${input_port} 已被系统其他程序占用，请换一个！${RESET}"
            else
                echo -e "  ${GREEN}--> 端口设置为: ${input_port}${RESET}"
                NEW_PORT_RESULT="$input_port"
                return 0
            fi
        else
            echo -e "  ${RED}错误：端口必须是 ${PORT_MIN} 到 ${PORT_MAX} 之间的数字（20300 之后）！${RESET}"
        fi
    done
}

change_ports_menu() {
    if [[ ! -f "${SHOES_ENV_FILE}" ]] || [[ ! -f "${SHOES_CONF_FILE}" ]]; then
        echo -e "\n${RED}错误：未检测到已安装的配置文件，请先执行安装！${RESET}"
        return
    fi

    while true; do
        load_env_file
        local fw_status active_socks_p="" fw_line
        detect_firewall_cached
        fw_status="$CACHED_FW_STATUS"
        [[ "$SOCKS_ENABLED" == "1" ]] && active_socks_p="$SOCKS_PORT"
        if [[ "$fw_status" == "none" ]]; then
            fw_line="${GREEN}● 未启用 (全放行)${RESET}"
        else
            fw_line="${YELLOW}● ${fw_status}${RESET} ${GRAY}(自动放行)${RESET}"
        fi

        ui_reset
        ui_line "${LINE_HEAVY}"
        if (( UI_NARROW == 1 )); then
            ui_title_center "${CYAN}修改协议端口${RESET} ${GRAY}(${PORT_MIN}-${PORT_MAX})${RESET}"
        else
            ui_title_center "${CYAN}修改协议端口${RESET}  ${GRAY}(安全范围 ${PORT_MIN}-${PORT_MAX})${RESET}"
        fi
        ui_line "${LINE_HEAVY}"
        ui_line "  ${GRAY}防护状态 :${RESET} ${fw_line}"
        ui_line "  ${GRAY}当前端口 :${RESET} ${WHITE}SS${RESET} ${CYAN}${SS_PORT}${RESET} | ${WHITE}VLESS${RESET} ${CYAN}${VLESS_PORT}${RESET} | ${WHITE}AnyTLS${RESET} ${CYAN}${ANYTLS_PORT}${RESET}"
        ui_line "${LINE_LIGHT}"
        if (( UI_NARROW == 1 )); then
            ui_line "  ${CYAN}1.${RESET} ${WHITE}改 SS-2022 端口${RESET} (${SS_PORT})"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}改 VLESS 端口${RESET} (${VLESS_PORT})"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}改 AnyTLS 端口${RESET} (${ANYTLS_PORT})"
            ui_line "  ${CYAN}4.${RESET} ${WHITE}随机重置全部端口${RESET}"
        else
            ui_line "  ${CYAN}1.${RESET} ${WHITE}修改 SS-2022 端口${RESET}        ${GRAY}(当前: ${SS_PORT})${RESET}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}修改 VLESS-Reality 端口${RESET}  ${GRAY}(当前: ${VLESS_PORT})${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}修改 AnyTLS 端口${RESET}         ${GRAY}(当前: ${ANYTLS_PORT})${RESET}"
            ui_line "  ${CYAN}4.${RESET} ${WHITE}随机重置全部协议端口${RESET}     ${GRAY}(自动避开占用端口)${RESET}"
        fi
        ui_line "${LINE_LIGHT}"
        ui_line "  ${CYAN}0.${RESET} ${WHITE}返回上级菜单${RESET}"
        ui_line "${LINE_HEAVY}"
        ui_flush
        echo -ne "  ${WHITE}请选择操作 [0-4]: ${RESET}"
        read -r p_choice || return 0

        local old_ss="$SS_PORT"
        local old_vless="$VLESS_PORT"
        local old_anytls="$ANYTLS_PORT"

        case "$p_choice" in
            1)
                prompt_single_port "Shadowsocks-2022" "$SS_PORT" "$VLESS_PORT" "$ANYTLS_PORT" "0" "$active_socks_p" || continue
                SS_PORT="$NEW_PORT_RESULT"
                ;;
            2)
                prompt_single_port "VLESS-Reality" "$VLESS_PORT" "$SS_PORT" "$ANYTLS_PORT" "1" "$active_socks_p" || continue
                VLESS_PORT="$NEW_PORT_RESULT"
                ;;
            3)
                prompt_single_port "AnyTLS" "$ANYTLS_PORT" "$SS_PORT" "$VLESS_PORT" "0" "$active_socks_p" || continue
                ANYTLS_PORT="$NEW_PORT_RESULT"
                ;;
            4)
                echo -e "\n${YELLOW}--> 正在随机重新分配所有协议端口 (20301-60000)...${RESET}"
                local tries=0
                VLESS_PORT=$(pick_vless_port "$active_socks_p")
                tries=0
                while (( tries < 100 )); do
                    SS_PORT=$(pick_random_port)
                    [[ "$SS_PORT" != "$VLESS_PORT" ]] && { [[ -z "$active_socks_p" ]] || [[ "$SS_PORT" != "$active_socks_p" ]]; } && break
                    tries=$((tries + 1))
                done
                tries=0
                while (( tries < 100 )); do
                    ANYTLS_PORT=$(pick_random_port)
                    [[ "$ANYTLS_PORT" != "$SS_PORT" ]] && [[ "$ANYTLS_PORT" != "$VLESS_PORT" ]] && { [[ -z "$active_socks_p" ]] || [[ "$ANYTLS_PORT" != "$active_socks_p" ]]; } && break
                    tries=$((tries + 1))
                done
                ;;
            0)
                return
                ;;
            *)
                echo -e "${RED}无效选项，请重新输入！${RESET}"
                sleep 1
                continue
                ;;
        esac

        echo -e "\n${YELLOW}--> 正在验证新端口配置并平滑重启 Shoes 服务...${RESET}"
        if apply_config_and_restart "$old_ss" "$old_vless" "$old_anytls" "$active_socks_p"; then
            echo -e "${GREEN}端口修改成功并已生效！最新端口信息：${RESET}"
            echo -e "  - ${CYAN}SS-2022 端口:${RESET} ${SS_PORT}"
            echo -e "  - ${CYAN}VLESS 端口:${RESET}   ${VLESS_PORT}"
            echo -e "  - ${CYAN}AnyTLS 端口:${RESET}  ${ANYTLS_PORT}"
            echo -e "${LINE_LIGHT}"
            cat "${SHOES_LINK_FILE}"
            echo -e "${LINE_LIGHT}"
        fi
        echo "" && read -n 1 -s -r -p "按任意键继续..."
    done
}

# ================== 独立 SOCKS5 (AI 出口) 管理模块 ==================
print_socks5_info() {
    local target_host="${CONNECT_HOST:-${LAST_IPV4:-$(get_public_ipv4)}}"
    [[ -z "$target_host" ]] && target_host="YOUR_IPV4_HERE"

    local enc_user enc_pass tag_socks
    enc_user=$(urlencode "${SOCKS_USER}")
    enc_pass=$(urlencode "${SOCKS_PASS}")
    tag_socks=$(urlencode "${HOST_NAME}-SOCKS5")

    echo -e "${LINE_LIGHT}"
    echo -e "  ${CYAN}SOCKS5 节点连接信息 (AI 出口)${RESET}"
    echo -e "  ${GRAY}服务器地址 :${RESET} ${WHITE}${target_host}${RESET}"
    echo -e "  ${GRAY}端口 (TCP) :${RESET} ${CYAN}${SOCKS_PORT}${RESET}"
    echo -e "  ${GRAY}用户名     :${RESET} ${GREEN}${SOCKS_USER}${RESET}"
    echo -e "  ${GRAY}密码       :${RESET} ${GREEN}${SOCKS_PASS}${RESET}"
    echo -e "  ${GRAY}通用链接   :${RESET} ${YELLOW}socks5://${enc_user}:${enc_pass}@${target_host}:${SOCKS_PORT}#${tag_socks}${RESET}"
    echo -e "${LINE_LIGHT}"
    local q_proxy
    q_proxy=$(env_quote "${SOCKS_USER}:${SOCKS_PASS}@${target_host}:${SOCKS_PORT}")
    echo -e "  ${GRAY}快速测试命令 (在其他机器/本地执行):${RESET}"
    echo -e "  ${WHITE}curl --socks5-hostname ${q_proxy} https://api.ipify.org${RESET}"
    echo -e "${LINE_LIGHT}"
}

prompt_socks_credentials() {
    local cur_u="$1"
    local def_user def_pass in_user in_pass
    def_user=$(generate_socks_user)
    def_pass=$(generate_socks_pass)

    while true; do
        if [[ -n "$cur_u" ]]; then
            read -r -p "  请输入新的 SOCKS5 用户名 [当前: ${cur_u}，直接回车随机生成 ${def_user}]: " in_user || return 1
        else
            read -r -p "  请输入 SOCKS5 用户名 [直接回车使用随机 ${def_user}]: " in_user || return 1
        fi
        [[ -z "$in_user" ]] && { in_user="$def_user"; break; }
        if [[ "$in_user" =~ [[:space:]] ]]; then
            echo -e "  ${RED}错误：用户名不能包含空格或换行符，请重新输入！${RESET}"
            continue
        fi
        break
    done

    while true; do
        read -r -p "  请输入 SOCKS5 密码 [直接回车使用随机高强度密码]: " in_pass || return 1
        [[ -z "$in_pass" ]] && { in_pass="$def_pass"; break; }
        if [[ "$in_pass" =~ [[:space:]] ]]; then
            echo -e "  ${RED}错误：密码不能包含空格或换行符，请重新输入！${RESET}"
            continue
        fi
        break
    done

    SOCKS_USER="$in_user"
    SOCKS_PASS="$in_pass"
}

apply_socks5_changes() {
    local old_socks_port="$1"
    apply_config_and_restart "$SS_PORT" "$VLESS_PORT" "$ANYTLS_PORT" "$old_socks_port"
}

socks5_menu() {
    if [[ ! -f "${SHOES_ENV_FILE}" ]] || [[ ! -f "${SHOES_CONF_FILE}" ]] || ! check_installed; then
        echo -e "\n${RED}错误：未检测到已安装的 Shoes 环境，请先执行主菜单 [1] 全新安装部署！${RESET}"
        echo "" && read -n 1 -s -r -p "按任意键返回..."
        return
    fi

    while true; do
        load_env_file

        local s5_stat_disp s5_port_disp s5_auth_disp
        if [[ "$SOCKS_ENABLED" == "1" ]] && [[ -n "$SOCKS_PORT" ]]; then
            s5_stat_disp="${GREEN}● 已开启${RESET}"
            s5_port_disp="${CYAN}${SOCKS_PORT}${RESET}"
            s5_auth_disp="${WHITE}${SOCKS_USER}${RESET} ${GRAY}/${RESET} ${WHITE}${SOCKS_PASS}${RESET}"
        else
            s5_stat_disp="${YELLOW}○ 未开启${RESET}"
            s5_port_disp="${GRAY}—${RESET}"
            s5_auth_disp="${GRAY}—${RESET}"
        fi

        ui_reset
        ui_line "${LINE_HEAVY}"
        if (( UI_NARROW == 1 )); then
            ui_title_center "${CYAN}SOCKS5 独立出口管理${RESET}"
        else
            ui_title_center "${CYAN}SOCKS5 独立出口管理${RESET}  ${GRAY}(仅单独开关，不改动原有默认节点)${RESET}"
        fi
        ui_line "${LINE_HEAVY}"
        print_kv_2col "${GRAY}当前状态 :${RESET} ${s5_stat_disp}" "${GRAY}监听端口 :${RESET} ${s5_port_disp}"
        ui_line "  ${GRAY}鉴权凭据 :${RESET} ${s5_auth_disp}"
        ui_line "${LINE_LIGHT}"
        if (( UI_NARROW == 1 )); then
            ui_line "  ${CYAN}1.${RESET} ${WHITE}开启 SOCKS5 节点${RESET}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}关闭 SOCKS5 节点${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}修改 SOCKS5 端口${RESET}"
            ui_line "  ${CYAN}4.${RESET} ${WHITE}修改 / 重置账号密码${RESET}"
            ui_line "  ${CYAN}5.${RESET} ${WHITE}查看连接信息与测试命令${RESET}"
        else
            ui_line "  ${CYAN}1.${RESET} ${WHITE}开启 SOCKS5 节点${RESET}      ${GRAY}— 一键启用并自动放行 TCP 端口${RESET}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}关闭 SOCKS5 节点${RESET}      ${GRAY}— 停用 SOCKS5 并收回端口防火墙规则${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}修改 SOCKS5 端口${RESET}      ${GRAY}— 单独更换监听端口并同步防火墙${RESET}"
            ui_line "  ${CYAN}4.${RESET} ${WHITE}修改 / 重置账号密码${RESET}   ${GRAY}— 自定义或一键随机生成新鉴权凭据${RESET}"
            ui_line "  ${CYAN}5.${RESET} ${WHITE}查看连接信息与测试命令${RESET} ${GRAY}— 输出 socks5:// 链接及 curl 验证命令${RESET}"
        fi
        ui_line "${LINE_LIGHT}"
        ui_line "  ${CYAN}0.${RESET} ${WHITE}返回主菜单${RESET}"
        ui_line "${LINE_HEAVY}"
        ui_flush
        echo -ne "  ${WHITE}请选择操作 [0-5]: ${RESET}"
        read -r s5_choice || return 0

        case "$s5_choice" in
            1)
                if [[ "$SOCKS_ENABLED" == "1" ]] && [[ -n "$SOCKS_PORT" ]]; then
                    echo -e "\n${YELLOW}SOCKS5 节点当前已处于开启状态 (端口: ${SOCKS_PORT})。如需更改请选择 3 或 4。${RESET}"
                    print_socks5_info
                    echo "" && read -n 1 -s -r -p "按任意键继续..."
                    continue
                fi

                echo -e "\n${YELLOW}安全提示：原生 SOCKS5 为明文鉴权与传输协议，不建议直接暴露在不受信任的公网环境长期转发敏感流量。${RESET}"
                prompt_single_port "SOCKS5" "" "$SS_PORT" "$VLESS_PORT" "0" "$ANYTLS_PORT" || continue
                local new_s5_port="$NEW_PORT_RESULT"

                prompt_socks_credentials "" || continue

                SOCKS_ENABLED="1"
                SOCKS_PORT="$new_s5_port"

                echo -e "\n${YELLOW}--> 正在追加 SOCKS5 配置、放行 TCP 端口并重启 Shoes...${RESET}"
                if apply_socks5_changes ""; then
                    echo -e "${GREEN}SOCKS5 节点已成功开启！(原有 SS / VLESS / AnyTLS 节点保持不变)${RESET}"
                    print_socks5_info
                fi
                echo "" && read -n 1 -s -r -p "按任意键继续..."
                ;;
            2)
                if [[ "$SOCKS_ENABLED" != "1" ]]; then
                    echo -e "\n${YELLOW}SOCKS5 节点当前未开启，无需关闭。${RESET}"
                    sleep 1.2
                    continue
                fi

                local old_s5_port="$SOCKS_PORT"
                SOCKS_ENABLED="0"
                SOCKS_PORT=""
                SOCKS_USER=""
                SOCKS_PASS=""

                echo -e "\n${YELLOW}--> 正在关闭 SOCKS5 节点并清理端口 ${old_s5_port} 防火墙放行规则...${RESET}"
                if apply_socks5_changes "$old_s5_port"; then
                    echo -e "${GREEN}SOCKS5 节点已关闭并恢复为仅运行默认三协议节点！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键继续..."
                ;;
            3)
                if [[ "$SOCKS_ENABLED" != "1" ]] || [[ -z "$SOCKS_PORT" ]]; then
                    echo -e "\n${YELLOW}SOCKS5 节点尚未开启，请先选择 [1] 开启！${RESET}"
                    sleep 1.5
                    continue
                fi

                local old_s5_port="$SOCKS_PORT"
                echo ""
                prompt_single_port "SOCKS5" "$SOCKS_PORT" "$SS_PORT" "$VLESS_PORT" "0" "$ANYTLS_PORT" || continue
                SOCKS_PORT="$NEW_PORT_RESULT"

                echo -e "\n${YELLOW}--> 正在更新 SOCKS5 端口并同步防火墙...${RESET}"
                if apply_socks5_changes "$old_s5_port"; then
                    echo -e "${GREEN}SOCKS5 端口已修改为 ${SOCKS_PORT}！${RESET}"
                    print_socks5_info
                fi
                echo "" && read -n 1 -s -r -p "按任意键继续..."
                ;;
            4)
                if [[ "$SOCKS_ENABLED" != "1" ]] || [[ -z "$SOCKS_PORT" ]]; then
                    echo -e "\n${YELLOW}SOCKS5 节点尚未开启，请先选择 [1] 开启！${RESET}"
                    sleep 1.5
                    continue
                fi

                echo ""
                prompt_socks_credentials "$SOCKS_USER" || continue

                echo -e "\n${YELLOW}--> 正在更新 SOCKS5 账号密码并重启 Shoes...${RESET}"
                if apply_socks5_changes "$SOCKS_PORT"; then
                    echo -e "${GREEN}SOCKS5 账号密码已更新并生效！${RESET}"
                    print_socks5_info
                fi
                echo "" && read -n 1 -s -r -p "按任意键继续..."
                ;;
            5)
                if [[ "$SOCKS_ENABLED" != "1" ]] || [[ -z "$SOCKS_PORT" ]]; then
                    echo -e "\n${YELLOW}SOCKS5 节点当前未开启，请先选择 [1] 开启！${RESET}"
                    sleep 1.5
                    continue
                fi
                print_socks5_info
                echo "" && read -n 1 -s -r -p "按任意键继续..."
                ;;
            0)
                return
                ;;
            *)
                echo -e "${RED}无效选项，请重新输入！${RESET}"
                sleep 1
                ;;
        esac
    done
}

# ================== 修改伪装域名 (SNI) 功能 ==================
change_sni_menu() {
    if [[ ! -f "${SHOES_ENV_FILE}" ]] || [[ ! -f "${SHOES_CONF_FILE}" ]]; then
        echo -e "\n${RED}错误：未检测到已安装的配置文件，请先执行安装！${RESET}"
        return
    fi

    while true; do
        load_env_file
        ui_reset
        ui_line "${LINE_HEAVY}"
        ui_title_center "${CYAN}修改 Reality / AnyTLS 伪装域名${RESET}"
        ui_line "${LINE_HEAVY}"
        ui_line "  ${GRAY}伪装域名 :${RESET} ${GREEN}${SNI}${RESET} ${GRAY}(VLESS)${RESET}"
        ui_line "  ${GRAY}证书域名 :${RESET} ${CYAN}${ANYTLS_SNI}${RESET} ${GRAY}(AnyTLS)${RESET}"
        ui_line "${LINE_LIGHT}"
        if (( UI_NARROW == 1 )); then
            ui_line "  ${YELLOW}推荐预设域名:${RESET}"
            ui_line "  ${CYAN}1.${RESET} ${WHITE}www.apple.com${RESET}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}dl.google.com${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}www.microsoft.com${RESET}"
            ui_line "  ${CYAN}4.${RESET} ${WHITE}www.amd.com${RESET}"
            ui_line "  ${CYAN}5.${RESET} ${WHITE}aws.amazon.com${RESET}"
            ui_line "  ${CYAN}6.${RESET} ${WHITE}www.lovelive-anime.jp${RESET}"
            ui_line "${LINE_LIGHT}"
            ui_line "  ${CYAN}7.${RESET} ${WHITE}自定义 Reality 伪装域名${RESET}"
            ui_line "  ${CYAN}8.${RESET} ${WHITE}修改 AnyTLS 证书域名${RESET}"
        else
            ui_line "  ${YELLOW}推荐预设域名 (TLS 1.3 + H2 + 兼容 v0.3.8 根证书束):${RESET}"
            ui_line "  ${CYAN}1.${RESET} ${WHITE}www.apple.com         ${RESET}  ${GRAY}— Apple 全球节点 (通用稳定)${RESET}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}dl.google.com         ${RESET}  ${GRAY}— Google 下载源 (欧美/亚太)${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}www.microsoft.com     ${RESET}  ${GRAY}— Microsoft 官网 (全球双栈)${RESET}"
            ui_line "  ${CYAN}4.${RESET} ${WHITE}www.amd.com           ${RESET}  ${GRAY}— AMD 官网 (高频 CDN 节点)${RESET}"
            ui_line "  ${CYAN}5.${RESET} ${WHITE}aws.amazon.com        ${RESET}  ${GRAY}— AWS 官网 (AWS/欧美优选)${RESET}"
            ui_line "  ${CYAN}6.${RESET} ${WHITE}www.lovelive-anime.jp ${RESET}  ${GRAY}— 日本二次元站 (日本机房优选)${RESET}"
            ui_line "${LINE_LIGHT}"
            ui_line "  ${CYAN}7.${RESET} ${WHITE}自定义 Reality 伪装域名${RESET}  ${GRAY}— 手动输入目标 SNI 并检测证书链${RESET}"
            ui_line "  ${CYAN}8.${RESET} ${WHITE}修改 AnyTLS 证书域名   ${RESET}  ${GRAY}— 更换域名并自动重签 TLS 证书${RESET}"
        fi
        ui_line "  ${CYAN}0.${RESET} ${WHITE}返回上级菜单${RESET}"
        ui_line "${LINE_HEAVY}"
        ui_flush
        echo -ne "  ${WHITE}请选择操作 [0-8]: ${RESET}"
        read -r sni_choice || return 0

        local new_sni=""
        local need_re_cert=0
        local custom_sni="" custom_anytls="" parsed_anytls=""

        case "$sni_choice" in
            1) new_sni="www.apple.com" ;;
            2) new_sni="dl.google.com" ;;
            3) new_sni="www.microsoft.com" ;;
            4) new_sni="www.amd.com" ;;
            5) new_sni="aws.amazon.com" ;;
            6) new_sni="www.lovelive-anime.jp" ;;
            7)
                read -r -p "  请输入自定义 Reality SNI 域名 (如 www.sony.jp): " custom_sni || return 0
                if ! new_sni=$(normalize_and_validate_sni "$custom_sni"); then
                    echo -e "  ${RED}错误：域名格式无效或含非法数字/十六进制顶级标签 (v0.3.8 限制)！${RESET}"
                    sleep 1.8
                    continue
                fi
                ;;
            8)
                read -r -p "  请输入新的 AnyTLS 自签证书域名 [当前: ${ANYTLS_SNI}]: " custom_anytls || return 0
                if ! parsed_anytls=$(normalize_and_validate_sni "$custom_anytls"); then
                    echo -e "  ${RED}错误：域名格式无效或含非法数字/十六进制顶级标签！${RESET}"
                    sleep 1.8
                    continue
                fi
                if [[ "$parsed_anytls" == "$SNI" ]]; then
                    echo -e "  ${RED}错误：AnyTLS 证书域名不能与 Reality SNI (${SNI}) 相同，以免暴露自签特征！${RESET}"
                    sleep 2
                    continue
                fi
                ANYTLS_SNI="$parsed_anytls"
                need_re_cert=1
                ;;
            0)
                return
                ;;
            *)
                echo -e "${RED}无效选项，请重新输入！${RESET}"
                sleep 1
                continue
                ;;
        esac

        if [[ -n "$new_sni" ]]; then
            echo -e "\n${YELLOW}--> 正在测试本机到 ${new_sni}:443 的 TLS 1.3 握手与根证书链兼容性...${RESET}"
            local tls_out force_ca force_sni
            tls_out=$(timeout 5 openssl s_client -tls1_3 -connect "${new_sni}:443" -servername "${new_sni}" </dev/null 2>&1)
            if echo "$tls_out" | grep -q "Verify return code: 0"; then
                if echo "$tls_out" | grep -qiE "DigiCert Trusted Root G4|QuoVadis Root CA|Buypass Class|Certigna Root CA"; then
                    echo -e "${YELLOW}注意：该站点证书链包含 Shoes v0.3.8 已移除的根证书 (如 DigiCert G4 / QuoVadis / Buypass)。${RESET}"
                    read -r -p "  是否仍然继续使用该域名？[y/N]: " force_ca || continue
                    [[ ! "$force_ca" =~ ^[yY]$ ]] && continue
                else
                    echo -e "${GREEN}--> 域名 ${new_sni}:443 TLS 1.3 握手与证书链校验完美通过！${RESET}"
                fi
            else
                echo -e "${YELLOW}警告：本机连接 ${new_sni}:443 超时、不支持 TLS 1.3 或证书校验异常。${RESET}"
                read -r -p "  是否仍然强制使用该域名？[y/N]: " force_sni || continue
                [[ ! "$force_sni" =~ ^[yY]$ ]] && continue
            fi
            SNI="$new_sni"
            if [[ "$ANYTLS_SNI" == "$SNI" ]]; then
                if [[ "$SNI" == "cdn.cloudflare.net" ]]; then
                    ANYTLS_SNI="ajax.cloudflare.com"
                else
                    ANYTLS_SNI="cdn.cloudflare.net"
                fi
                need_re_cert=1
            fi
        fi

        echo -e "${YELLOW}--> 正在更新配置文件并平滑重启 Shoes 服务...${RESET}"
        if apply_config_and_restart "$SS_PORT" "$VLESS_PORT" "$ANYTLS_PORT" "${SOCKS_PORT:-}" "$need_re_cert"; then
            echo -e "${GREEN}伪装域名修改成功并已生效！${RESET}"
            echo -e "  - ${CYAN}当前 Reality SNI:${RESET} ${SNI}"
            echo -e "  - ${CYAN}当前 AnyTLS SNI:${RESET}  ${ANYTLS_SNI}"
            echo -e "${LINE_LIGHT}"
            cat "${SHOES_LINK_FILE}"
            echo -e "${LINE_LIGHT}"
        fi
        echo "" && read -n 1 -s -r -p "按任意键继续..."
    done
}

# ================== 切换 SS-2022 加密算法 (128-GCM / 256-GCM) ==================
change_ss_cipher_menu() {
    if [[ ! -f "${SHOES_ENV_FILE}" ]] || [[ ! -f "${SHOES_CONF_FILE}" ]]; then
        echo -e "\n${RED}错误：未检测到已安装的配置文件，请先执行安装！${RESET}"
        return
    fi

    load_env_file

    ui_reset
    ui_line "${LINE_HEAVY}"
    ui_title_center "${CYAN}切换 Shadowsocks-2022 加密套件${RESET}"
    ui_line "${LINE_HEAVY}"
    ui_line "  ${GRAY}当前算法 :${RESET} ${GREEN}${SS_METHOD}${RESET}"
    ui_line "${LINE_LIGHT}"
    if (( UI_NARROW == 1 )); then
        ui_line "  ${CYAN}1.${RESET} ${WHITE}2022-blake3-aes-128-gcm${RESET}"
        ui_line "  ${CYAN}2.${RESET} ${WHITE}2022-blake3-aes-256-gcm${RESET}"
        ui_line "  ${CYAN}3.${RESET} ${WHITE}2022-blake3-chacha20-poly1305${RESET}"
    else
        ui_line "  ${CYAN}1.${RESET} ${WHITE}2022-blake3-aes-128-gcm${RESET}       ${GRAY}— 极速低延迟 (16字节密钥，推荐移动/家宽)${RESET}"
        ui_line "  ${CYAN}2.${RESET} ${WHITE}2022-blake3-aes-256-gcm${RESET}       ${GRAY}— 高强加密   (32字节密钥，通用标准)${RESET}"
        ui_line "  ${CYAN}3.${RESET} ${WHITE}2022-blake3-chacha20-poly1305${RESET} ${GRAY}— 纯软算优化 (32字节密钥，无AES指令集适用)${RESET}"
    fi
    ui_line "${LINE_LIGHT}"
    ui_line "  ${CYAN}0.${RESET} ${WHITE}返回上级菜单${RESET}"
    ui_line "${LINE_HEAVY}"
    ui_flush
    echo -ne "  ${WHITE}请选择加密算法 [0-3]: ${RESET}"
    read -r c_choice || return 0

    local target_method=""
    case "$c_choice" in
        1) target_method="2022-blake3-aes-128-gcm" ;;
        2) target_method="2022-blake3-aes-256-gcm" ;;
        3) target_method="2022-blake3-chacha20-poly1305" ;;
        0) return ;;
        *) echo -e "${RED}无效选项！${RESET}"; sleep 1; return ;;
    esac

    if [[ "$target_method" == "$SS_METHOD" ]] && is_valid_ss2022_key "$SS_METHOD" "$SS_PASSWORD"; then
        echo -e "\n${YELLOW}当前已是 ${target_method} 且密钥正常，无需变更。${RESET}"
        return
    fi

    SS_METHOD="$target_method"
    SS_PASSWORD=$(generate_ss2022_key "$SS_METHOD")
    echo -e "\n${YELLOW}--> 已切换算法为 ${SS_METHOD} 并同步生成对应长度密钥，正在验证并重启服务...${RESET}"

    if apply_config_and_restart "$SS_PORT" "$VLESS_PORT" "$ANYTLS_PORT" "${SOCKS_PORT:-}"; then
        echo -e "${GREEN}SS-2022 加密算法更新成功！最新节点链接：${RESET}"
        echo -e "${LINE_LIGHT}"
        cat "${SHOES_LINK_FILE}"
        echo -e "${LINE_LIGHT}"
    fi
}

# ================== 修改节点名称前缀 (HOST_NAME) 功能 ==================
change_hostname_menu() {
    if [[ ! -f "${SHOES_ENV_FILE}" ]] || [[ ! -f "${SHOES_CONF_FILE}" ]]; then
        echo -e "\n${RED}错误：未检测到已安装的配置文件，请先执行安装！${RESET}"
        return
    fi

    load_env_file

    ui_reset
    ui_line "${LINE_HEAVY}"
    ui_title_center "${CYAN}修改节点名称前缀 (HOST_NAME)${RESET}"
    ui_line "${LINE_HEAVY}"
    ui_line "  ${GRAY}当前前缀 :${RESET} ${GREEN}${HOST_NAME}${RESET}"
    if (( UI_NARROW == 0 )); then
        ui_line "  ${GRAY}预览效果 :${RESET} ${WHITE}${HOST_NAME}-SS${RESET} ${GRAY}/${RESET} ${WHITE}${HOST_NAME}-Reality${RESET} ${GRAY}/${RESET} ${WHITE}${HOST_NAME}-AnyTLS${RESET}"
    fi
    ui_line "${LINE_LIGHT}"
    ui_line "  ${GRAY}提示：输入 ${CYAN}0${GRAY} 恢复主机名，回车取消 (支持中文与国旗)。${RESET}"
    ui_line ""
    ui_flush
    echo -ne "  ${WHITE}请输入新节点前缀 (如 HK-BGP): ${RESET}"
    read -r new_name || return 0

    new_name=$(printf "%s" "$new_name" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | tr -d '\r\n#?&"')

    if [[ -z "$new_name" ]]; then
        echo -e "\n${YELLOW}未输入内容，已取消修改。${RESET}"
        return
    elif [[ "$new_name" == "0" ]]; then
        HOST_NAME=$(hostname)
        [[ -z "$HOST_NAME" ]] && HOST_NAME="ShoeServer"
        echo -e "\n${GREEN}--> 已恢复为系统默认主机名: ${HOST_NAME}${RESET}"
    else
        HOST_NAME="$new_name"
        echo -e "\n${GREEN}--> 节点名称前缀已更新为: ${HOST_NAME}${RESET}"
    fi

    save_env_file
    if [[ -n "$CONNECT_HOST" || -n "$LAST_IPV4" || -n "$LAST_IPV6" ]]; then
        generate_links "quiet" "$LAST_IPV4" "$LAST_IPV6" "1"
    else
        generate_links
    fi

    echo -e "${GREEN}节点订阅链接已无缝刷新（自动完成标准 URI 编码，无需重启服务）：${RESET}"
    echo -e "${LINE_LIGHT}"
    cat "${SHOES_LINK_FILE}"
    echo -e "${LINE_LIGHT}"
}

# ================== 动态 IP 刷新与连接地址 (DDNS) 管理 ==================
change_connect_host_menu() {
    if [[ ! -f "${SHOES_ENV_FILE}" ]] || [[ ! -f "${SHOES_CONF_FILE}" ]]; then
        echo -e "\n${RED}错误：未检测到已安装的配置文件，请先执行安装！${RESET}"
        return
    fi

    local need_probe=1
    while true; do
        load_env_file
        local live_v4 live_v6 rec_v4 rec_v6 v4_cell v6_cell v4_stat v6_stat
        if (( need_probe == 1 )); then
            probe_dual_stack_ips
            need_probe=0
        fi
        live_v4="$CACHED_LIVE_V4"
        live_v6="$CACHED_LIVE_V6"
        rec_v4="${LAST_IPV4:-$(extract_link_ipv4)}"
        rec_v6="${LAST_IPV6:-$(extract_link_ipv6)}"

        if [[ -n "$CONNECT_HOST" ]]; then
            shorten_middle_to_reply "$CONNECT_HOST" 22
            v4_cell="${CYAN}${REPLY}${RESET}"
            v4_stat="${CYAN}● 固定地址${RESET}"
            [[ -n "$live_v4" ]] && v4_stat="${CYAN}● 固定${RESET} ${GRAY}(公网 ${live_v4})${RESET}"
            str_display_width_to_reply "$v4_stat"
            if (( REPLY > 24 )); then
                v4_stat="${CYAN}● DDNS / 固定地址模式${RESET}"
            fi
        else
            v4_cell="${WHITE}${live_v4:-${rec_v4:-未获取}}${RESET}"
            if [[ -n "$live_v4" ]] && [[ "$live_v4" == "$rec_v4" ]]; then
                v4_stat="${GREEN}● 动态追踪 (已同步)${RESET}"
            elif [[ -n "$live_v4" ]]; then
                if [[ -n "$rec_v4" ]]; then
                    v4_stat="${YELLOW}● 待刷新 ($(compact_old_ipv4 "$rec_v4" "$live_v4"))${RESET}"
                else
                    v4_stat="${YELLOW}● 待刷新 (无记录)${RESET}"
                fi
            else
                v4_stat="${RED}○ 公网探测超时${RESET}"
            fi
        fi

        if [[ -n "$live_v6" ]]; then
            format_ipv6_short_to_reply "$live_v6" 22
            v6_cell="${WHITE}${REPLY}${RESET}"
            if [[ "$live_v6" == "$rec_v6" ]]; then
                v6_stat="${GREEN}● 动态追踪 (仅SS节点)${RESET}"
            else
                v6_stat="${YELLOW}● 检测到新 IPv6 待刷新${RESET}"
            fi
        else
            v6_cell="${GRAY}未分配 / 纯 IPv4 环境${RESET}"
            v6_stat="${GRAY}— 未启用 IPv6 节点${RESET}"
        fi

        ui_reset
        ui_line "${LINE_HEAVY}"
        ui_title_center "${CYAN}动态 IP 同步与节点连接地址设置${RESET}"
        ui_line "${LINE_HEAVY}"
        if (( UI_NARROW == 1 )); then
            ui_line "  ${CYAN}IPv4 :${RESET} ${v4_cell}"
            ui_line "         ${v4_stat}"
            ui_line "  ${CYAN}IPv6 :${RESET} ${v6_cell}"
            ui_line "         ${v6_stat}"
        else
            ui_line "  ${GRAY}╭──────────┬─────────────────────────┬──────────────────────────╮${RESET}"
            print_ip_table_row "${GRAY}地址类型${RESET}" "${GRAY}当前节点地址 / 实时公网${RESET}" "${GRAY}追踪模式与同步状态${RESET}"
            ui_line "  ${GRAY}├──────────┼─────────────────────────┼──────────────────────────┤${RESET}"
            print_ip_table_row "${CYAN}IPv4${RESET}" "$v4_cell" "$v4_stat"
            print_ip_table_row "${CYAN}IPv6${RESET}" "$v6_cell" "$v6_stat"
            ui_line "  ${GRAY}╰──────────┴─────────────────────────┴──────────────────────────╯${RESET}"
        fi
        [[ -n "$live_v6" ]] && (( ${#live_v6} > 22 )) && ui_line "  ${GRAY}完整 IPv6 : ${live_v6}${RESET}"
        ui_line "${LINE_LIGHT}"
        if (( UI_NARROW == 1 )); then
            ui_line "  ${CYAN}1.${RESET} ${WHITE}强制刷新动态公网 IP${RESET}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}绑定 DDNS 域名/指定地址${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}恢复自动追踪动态 IP${RESET}"
        else
            ui_line "  ${CYAN}1.${RESET} ${WHITE}立即强制刷新动态公网 IP${RESET}  ${GRAY}— 重新探测 IPv4/IPv6 并重写订阅链接${RESET}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}绑定 DDNS 域名/指定地址${RESET}  ${GRAY}— 填入 DDNS 域名，换 IP 免重导订阅${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}恢复自动追踪动态 IP 模式${RESET} ${GRAY}— 清除自定义域名，跟随实时公网 IP${RESET}"
        fi
        ui_line "${LINE_LIGHT}"
        ui_line "  ${CYAN}0.${RESET} ${WHITE}返回上级菜单${RESET}"
        ui_line "${LINE_HEAVY}"
        ui_flush
        echo -ne "  ${WHITE}请选择操作 [0-3]: ${RESET}"
        read -r addr_choice || return 0

        case "$addr_choice" in
            1)
                echo -e "\n${YELLOW}--> 正在强制重新探测公网 IP 并刷新节点链接...${RESET}"
                probe_dual_stack_ips
                generate_links "" "$CACHED_LIVE_V4" "$CACHED_LIVE_V6" "1"
                setup_ip_sync_timer "quiet"
                echo -e "${GREEN}节点链接已强制更新！${RESET}"
                echo -e "${LINE_LIGHT}"
                cat "${SHOES_LINK_FILE}"
                echo -e "${LINE_LIGHT}"
                echo "" && read -n 1 -s -r -p "按任意键继续..."
                ;;
            2)
                echo ""
                echo -ne "  ${WHITE}请输入 DDNS 域名或指定连接 IP (直接回车取消): ${RESET}"
                read -r custom_host || return 0
                custom_host=$(printf "%s" "$custom_host" | tr -d '[:space:]' | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##; s#\.*$##')
                if [[ -z "$custom_host" ]]; then
                    echo -e "  ${YELLOW}未输入内容，已取消修改。${RESET}"
                    sleep 1
                    continue
                fi
                if ! is_valid_ipv4 "$custom_host" && ! normalize_and_validate_sni "$custom_host" >/dev/null; then
                    echo -e "  ${RED}错误：输入的域名或 IP 格式无效！${RESET}"
                    sleep 1.5
                    continue
                fi
                CONNECT_HOST="$custom_host"
                save_env_file
                generate_links "quiet" "$CACHED_LIVE_V4" "$CACHED_LIVE_V6" "1"
                echo -e "\n${GREEN}--> 已绑定连接地址为: ${CONNECT_HOST} (无需重启服务)${RESET}"
                echo -e "${LINE_LIGHT}"
                cat "${SHOES_LINK_FILE}"
                echo -e "${LINE_LIGHT}"
                echo "" && read -n 1 -s -r -p "按任意键继续..."
                ;;
            3)
                CONNECT_HOST=""
                save_env_file
                echo -e "\n${YELLOW}--> 已切换回自动追踪动态公网 IP 模式，正在同步当前 IP...${RESET}"
                probe_dual_stack_ips
                generate_links "" "$CACHED_LIVE_V4" "$CACHED_LIVE_V6" "1"
                setup_ip_sync_timer "quiet"
                echo -e "${LINE_LIGHT}"
                cat "${SHOES_LINK_FILE}"
                echo -e "${LINE_LIGHT}"
                echo "" && read -n 1 -s -r -p "按任意键继续..."
                ;;
            0)
                return
                ;;
            *)
                echo -e "${RED}无效选项，请重新输入！${RESET}"
                sleep 1
                ;;
        esac
    done
}

# ================== 证书管理 ==================
show_certificate_info() {
    local cert_file="${SHOES_CONF_DIR}/cert.pem"
    ui_prepare_layout
    echo ""
    if [[ ! -f "$cert_file" ]]; then
        echo -e "${YELLOW}尚未找到 AnyTLS 自签证书 (${cert_file})，请先安装部署或选择 [6] 重签证书。${RESET}"
        return 1
    fi

    local subj san_info nb_raw na_raw nb_fmt na_fmt sha256_fp status_txt=""
    subj=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed 's/^subject=[[:space:]]*//')
    san_info=$(openssl x509 -in "$cert_file" -noout -ext subjectAltName 2>/dev/null | grep -v 'X509v3 Subject Alternative Name' | tr -d '\r' | sed 's/^[[:space:]]*//')
    if [[ -z "$san_info" ]]; then
        san_info=$(openssl x509 -in "$cert_file" -noout -text 2>/dev/null | awk '/Subject Alternative Name/{getline; gsub(/^[ \t]+/, ""); print; exit}')
    fi
    nb_raw=$(openssl x509 -in "$cert_file" -noout -startdate 2>/dev/null | sed 's/^notBefore=//')
    na_raw=$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')
    sha256_fp=$(openssl x509 -in "$cert_file" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//')

    local nb_ts="" na_ts="" rem_days
    [[ -n "$nb_raw" ]] && nb_ts=$(date -d "$nb_raw" +%s 2>/dev/null || true)
    [[ -n "$na_raw" ]] && na_ts=$(date -d "$na_raw" +%s 2>/dev/null || true)
    if [[ "$nb_ts" =~ ^[0-9]+$ ]]; then
        if ! printf -v nb_fmt '%(%Y-%m-%d %H:%M:%S)T' "$nb_ts" 2>/dev/null; then
            nb_fmt=$(date -d "@$nb_ts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$nb_raw")
        fi
    else
        nb_fmt="${nb_raw:-未知}"
    fi
    if [[ "$na_ts" =~ ^[0-9]+$ ]]; then
        if ! printf -v na_fmt '%(%Y-%m-%d %H:%M:%S)T' "$na_ts" 2>/dev/null; then
            na_fmt=$(date -d "@$na_ts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$na_raw")
        fi
        now_epoch_to_reply
        rem_days=$(( (na_ts - REPLY) / 86400 ))
        if (( rem_days < 0 )); then
            status_txt="${RED}已过期 ($((-rem_days)) 天前)${RESET}"
        elif (( rem_days <= 30 )); then
            status_txt="${YELLOW}即将过期 (剩余 ${rem_days} 天)${RESET}"
        else
            status_txt="${GREEN}有效 (剩余 ${rem_days} 天)${RESET}"
        fi
    else
        na_fmt="${na_raw:-未知}"
        status_txt="${CYAN}未知${RESET}"
    fi

    echo -e "${LINE_HEAVY}"
    ui_title_center "${CYAN}AnyTLS 自签 TLS 证书详情${RESET}"
    echo -e "${LINE_HEAVY}"
    echo -e "  ${GRAY}证书路径 :${RESET} ${WHITE}${cert_file}${RESET}"
    echo -e "  ${GRAY}证书主题 :${RESET} ${WHITE}${subj:-未知}${RESET}"
    [[ -n "$san_info" ]] && echo -e "  ${GRAY}SAN 域名 :${RESET} ${CYAN}${san_info}${RESET}"
    echo -e "  ${GRAY}生效时间 :${RESET} ${WHITE}${nb_fmt}${RESET}"
    echo -e "  ${GRAY}到期时间 :${RESET} ${WHITE}${na_fmt}${RESET}"
    echo -e "  ${GRAY}有效状态 :${RESET} ${status_txt}"
    echo -e "  ${GRAY}SHA-256  :${RESET} ${GRAY}${sha256_fp:-未知}${RESET}"
    echo -e "${LINE_LIGHT}"
    echo -e "  ${CYAN}公开证书内容 (PEM):${RESET}"
    cat "$cert_file"
    echo -e "${LINE_HEAVY}"
}

update_certificate() {
    echo -e "\n${YELLOW}--> 正在重新生成 TLS 证书...${RESET}"
    if [[ ! -d "${SHOES_CONF_DIR}" ]] || [[ ! -f "${SHOES_ENV_FILE}" ]]; then
        echo -e "${RED}错误：配置目录不存在或缺失环境文件，请先进行安装部署！${RESET}"
        return 1
    fi

    acquire_lock || return 1
    load_env_file || { release_lock; return 1; }

    local key_bak="${SHOES_CONF_DIR}/key.pem.bak.$$"
    local cert_bak="${SHOES_CONF_DIR}/cert.pem.bak.$$"
    [[ -f "${SHOES_CONF_DIR}/key.pem" ]] && cp -a "${SHOES_CONF_DIR}/key.pem" "$key_bak"
    [[ -f "${SHOES_CONF_DIR}/cert.pem" ]] && cp -a "${SHOES_CONF_DIR}/cert.pem" "$cert_bak"

    if ! generate_self_signed_cert "${ANYTLS_SNI}"; then
        echo -e "${RED}错误：TLS 证书生成失败，已保留原证书！${RESET}"
        rm -f "$key_bak" "$cert_bak"
        release_lock
        return 1
    fi

    if [[ -x "${SHOES_BIN}" ]] && [[ -f "${SHOES_CONF_FILE}" ]]; then
        if ! "${SHOES_BIN}" --dry-run "${SHOES_CONF_FILE}" >/dev/null 2>&1; then
            echo -e "${RED}错误：新证书未通过 Shoes 配置预检 (--dry-run)，已自动回滚原证书！${RESET}"
            [[ -f "$key_bak" ]] && mv -f "$key_bak" "${SHOES_CONF_DIR}/key.pem"
            [[ -f "$cert_bak" ]] && mv -f "$cert_bak" "${SHOES_CONF_DIR}/cert.pem"
            apply_conf_permissions
            rm -f "$key_bak" "$cert_bak"
            release_lock
            return 1
        fi
    fi

    echo -e "${YELLOW}--> 正在重启服务以应用新证书...${RESET}"
    systemctl restart shoes
    if wait_service_active; then
        rm -f "$key_bak" "$cert_bak"
        local snap_v4="${LAST_IPV4:-}" snap_v6="${LAST_IPV6:-}" snap_conn="${CONNECT_HOST:-}"
        release_lock
        echo -e "${GREEN}服务已重启，新自签证书已生效。正在更新节点链接...${RESET}"
        if [[ -n "$snap_conn" || -n "$snap_v4" || -n "$snap_v6" ]]; then
            generate_links "" "$snap_v4" "$snap_v6" "1"
        else
            generate_links
        fi
        echo -e "${GREEN}节点链接已同步更新！您可以返回主菜单查看。${RESET}"
    else
        echo -e "${RED}服务重启失败，正在自动回滚旧证书...${RESET}"
        [[ -f "$key_bak" ]] && mv -f "$key_bak" "${SHOES_CONF_DIR}/key.pem"
        [[ -f "$cert_bak" ]] && mv -f "$cert_bak" "${SHOES_CONF_DIR}/cert.pem"
        apply_conf_permissions
        systemctl restart shoes >/dev/null 2>&1 || true
        rm -f "$key_bak" "$cert_bak"
        release_lock
    fi
}

# ================== 服务管理子菜单 (无损更新与纯净卸载) ==================
update_core() {
    echo -e "\n${YELLOW}--> 正在执行无损预检与更新 Shoes 核心...${RESET}"
    download_shoes_smart "force"
    local rc=$?
    if [[ "$rc" -eq 2 ]]; then
        refresh_core_update_state
        return 0
    elif [[ "$rc" -eq 0 ]]; then
        if check_installed; then
            acquire_lock || return 1
            systemctl restart shoes
            if wait_service_active; then
                rm -f "${SHOES_BIN}.bak"
                CACHED_LOCAL_VER=""
                get_local_version_cached
                echo -e "${GREEN}核心平滑更新并重启成功！当前运行版本: ${CACHED_LOCAL_VER}${RESET}"
            else
                echo -e "${RED}新核心启动异常，正在自动回滚至旧版本核心...${RESET}"
                if [[ -f "${SHOES_BIN}.bak" ]]; then
                    mv -f "${SHOES_BIN}.bak" "${SHOES_BIN}"
                    chmod 755 "${SHOES_BIN}"
                    systemctl restart shoes >/dev/null 2>&1 || true
                    CACHED_LOCAL_VER=""
                    if wait_service_active; then
                        get_local_version_cached
                        echo -e "${YELLOW}已成功回滚并恢复旧版本核心运行: ${CACHED_LOCAL_VER}${RESET}"
                    else
                        echo -e "${RED}回滚后服务仍未能启动，请检查 journalctl -u shoes -n 30！${RESET}"
                    fi
                fi
            fi
            release_lock
        else
            rm -f "${SHOES_BIN}.bak"
        fi
        CACHED_LOCAL_VER=""
        refresh_core_update_state
    else
        refresh_core_update_state
        echo -e "${YELLOW}更新未执行或未通过预检，原有运行中的节点服务未受任何中断。${RESET}"
    fi
}

uninstall_shoes() {
    echo ""
    read -r -p "  确认彻底卸载 Shoes 服务并删除全部配置与节点密钥？[y/N]: " confirm_uninst || return 0
    if [[ ! "$confirm_uninst" =~ ^[yY]$ ]]; then
        echo -e "${GREEN}已取消卸载操作。${RESET}"
        return
    fi

    echo -e "\n${YELLOW}--> 正在停止并卸载 Shoes 服务...${RESET}"
    systemctl stop shoes-ip-sync.timer shoes-ip-sync.service >/dev/null 2>&1 || true
    systemctl disable shoes-ip-sync.timer shoes-ip-sync.service >/dev/null 2>&1 || true
    systemctl stop shoes >/dev/null 2>&1 || true
    systemctl disable shoes >/dev/null 2>&1 || true
    if [[ -f "${SHOES_ENV_FILE}" ]]; then
        load_env_file || true
        local fw_type
        fw_type=$(detect_firewall)
        if [[ "$fw_type" != "none" ]]; then
            echo -e "${YELLOW}--> 正在清理防火墙 (${fw_type}) 节点端口放行规则...${RESET}"
            fw_close_port "$SS_PORT" "$fw_type"
            fw_close_port "$VLESS_PORT" "$fw_type"
            fw_close_port "$ANYTLS_PORT" "$fw_type"
            [[ -n "$SOCKS_PORT" ]] && fw_close_port "$SOCKS_PORT" "$fw_type"
            fw_reload_save "$fw_type"
        fi
    fi
    rm -f "${IP_SYNC_TIMER}" "${IP_SYNC_SERVICE}" "${IP_SYNC_BIN}"
    rm -f "${SYSTEMD_FILE}"
    rm -rf "${SHOES_CONF_DIR}"
    rm -f "${SHOES_BIN}" "${SHOES_BIN}.new" "${SHOES_BIN}.bak"
    rm -f "${LIMITS_CONF}" "${SYSCTL_CONF}" "${LOCK_FILE}" "${CORE_VER_CACHE}"
    if id -u "${SHOES_USER}" >/dev/null 2>&1 && command -v userdel >/dev/null 2>&1; then
        userdel "${SHOES_USER}" >/dev/null 2>&1 || true
    fi
    if getent group "${SHOES_USER}" >/dev/null 2>&1 && command -v groupdel >/dev/null 2>&1; then
        groupdel "${SHOES_USER}" >/dev/null 2>&1 || true
    fi
    systemctl daemon-reload
    invalidate_ui_caches
    refresh_core_update_state
    echo -e "${GREEN}Shoes 及其相关配置与防火墙规则已完全卸载 (系统原有 BBR 配置已完整保留)。${RESET}"
}

# 渲染双栈动态地址状态表格 (优先使用已加载的环境变量与缓存，零子进程，PC/手机自适应)
render_address_table() {
    local env_loaded="${1:-0}"
    local v4_addr="未配置" v4_stat="${GRAY}— 等待安装部署${RESET}"
    local v6_addr="未配置" v6_stat="${GRAY}— 等待安装部署${RESET}"

    if [[ -f "${SHOES_ENV_FILE}" ]]; then
        [[ "$env_loaded" != "1" ]] && load_env_file
        local env_conn="${CONNECT_HOST:-}" env_v4="${LAST_IPV4:-}" env_v6="${LAST_IPV6:-}"
        [[ -z "$env_v4" ]] && env_v4=$(extract_link_ipv4)
        [[ -z "$env_v6" ]] && env_v6=$(extract_link_ipv6)
        [[ -z "$env_v4" && -n "$CACHED_LIVE_V4" ]] && env_v4="$CACHED_LIVE_V4"
        [[ -z "$env_v6" && -n "$CACHED_LIVE_V6" ]] && env_v6="$CACHED_LIVE_V6"

        if [[ -z "$CACHED_TIMER_ACTIVE" ]]; then
            if systemctl is-active --quiet shoes-ip-sync.timer 2>/dev/null; then
                CACHED_TIMER_ACTIVE="1"
            else
                CACHED_TIMER_ACTIVE="0"
            fi
        fi

        if [[ -n "$env_conn" ]]; then
            shorten_middle_to_reply "$env_conn" 22
            v4_addr="${CYAN}${REPLY}${RESET}"
            v4_stat="${CYAN}● DDNS / 固定地址${RESET}"
        elif [[ -n "$env_v4" ]]; then
            v4_addr="${WHITE}${env_v4}${RESET}"
            if [[ "$SYNC_V4_CHANGED" -eq 1 ]]; then
                local old_s4
                old_s4=$(compact_old_ipv4 "$SYNC_V4_OLD" "$env_v4")
                v4_stat="${GREEN}✔ 已更新${RESET} ${GRAY}(${old_s4})${RESET}"
            elif [[ "$CACHED_TIMER_ACTIVE" == "1" ]]; then
                v4_stat="${GREEN}● 动态追踪 (每5分巡检)${RESET}"
            else
                v4_stat="${YELLOW}○ 静态缓存 (定时未启)${RESET}"
            fi
        else
            v4_addr="${YELLOW}未获取${RESET}"
            v4_stat="${YELLOW}○ 等待公网探测${RESET}"
        fi

        if [[ -n "$env_v6" ]]; then
            format_ipv6_short_to_reply "$env_v6" 22
            v6_addr="${WHITE}${REPLY}${RESET}"
            if [[ "$SYNC_V6_CHANGED" -eq 1 ]]; then
                local old_s6
                old_s6=$(compact_old_ipv6 "$SYNC_V6_OLD")
                v6_stat="${GREEN}✔ 已更新${RESET} ${GRAY}(${old_s6})${RESET}"
            else
                v6_stat="${GREEN}● 动态追踪 (仅SS节点)${RESET}"
            fi
        else
            if [[ "$SYNC_V6_CHANGED" -eq 1 ]] && [[ -n "$SYNC_V6_OLD" ]]; then
                v6_addr="${YELLOW}已失效 / 无 IPv6${RESET}"
                v6_stat="${YELLOW}✔ 已移除旧 IPv6 节点${RESET}"
            else
                v6_addr="${GRAY}未分配 / 纯 IPv4 环境${RESET}"
                v6_stat="${GRAY}— 未启用 IPv6 节点${RESET}"
            fi
        fi
    else
        if [[ -n "$CACHED_LIVE_V4" ]]; then
            v4_addr="${WHITE}${CACHED_LIVE_V4}${RESET}"
            v4_stat="${CYAN}○ 实时公网 (待部署)${RESET}"
        else
            v4_addr="${YELLOW}无法获取${RESET}"
            v4_stat="${RED}○ 公网探测超时${RESET}"
        fi

        if [[ -n "$CACHED_LIVE_V6" ]]; then
            format_ipv6_short_to_reply "$CACHED_LIVE_V6" 22
            v6_addr="${WHITE}${REPLY}${RESET}"
            v6_stat="${CYAN}○ 实时公网 (待部署)${RESET}"
        else
            v6_addr="${GRAY}未分配 / 纯 IPv4 环境${RESET}"
            v6_stat="${GRAY}— 无全局 IPv6${RESET}"
        fi
    fi

    if (( UI_NARROW == 1 )); then
        ui_line "${LINE_LIGHT}"
        ui_line "  ${CYAN}IPv4 :${RESET} ${v4_addr}"
        ui_line "         ${v4_stat}"
        ui_line "  ${CYAN}IPv6 :${RESET} ${v6_addr}"
        ui_line "         ${v6_stat}"
        ui_line "${LINE_LIGHT}"
    else
        ui_line "  ${GRAY}╭──────────┬─────────────────────────┬──────────────────────────╮${RESET}"
        print_ip_table_row "${GRAY}地址类型${RESET}" "${GRAY}当前生效地址${RESET}" "${GRAY}动态同步与状态${RESET}"
        ui_line "  ${GRAY}├──────────┼─────────────────────────┼──────────────────────────┤${RESET}"
        print_ip_table_row "${CYAN}IPv4${RESET}" "$v4_addr" "$v4_stat"
        print_ip_table_row "${CYAN}IPv6${RESET}" "$v6_addr" "$v6_stat"
        ui_line "  ${GRAY}╰──────────┴─────────────────────────┴──────────────────────────╯${RESET}"
    fi

    SYNC_V4_CHANGED=0
    SYNC_V6_CHANGED=0
}

service_menu() {
    while true; do
        check_core_update
        get_cert_expiry_cached
        local cur_sni="未配置" cur_host="未配置" cur_cipher="未配置" env_loaded=0
        if [[ -f "${SHOES_ENV_FILE}" ]] && load_env_file; then
            env_loaded=1
            cur_sni="${SNI:-未配置}"
            cur_host="${HOST_NAME:-未配置}"
            cur_cipher="${SS_METHOD:-未配置}"
        fi
        local ver_str ver_disp run_disp opt1_desc sni_short host_short
        get_local_version_cached
        ver_str="$CACHED_LOCAL_VER"
        format_core_ver_disp_to_reply "$ver_str"
        ver_disp="$REPLY"
        if check_running; then
            run_disp="${GREEN}● 运行中${RESET}"
        else
            run_disp="${RED}○ 未运行${RESET}"
        fi
        if [[ "$CORE_UPDATE_STATE" == "outdated" && -n "$CACHED_LATEST_VER" ]]; then
            opt1_desc="${GREEN}— 发现新版本 v${CACHED_LATEST_VER}，沙盒无损预检并平滑升级${RESET}"
        else
            opt1_desc="${GRAY}— 沙盒无损预检并平滑升级 Shoes (v0.3.8+)${RESET}"
        fi
        shorten_middle_to_reply "$cur_sni" 18; sni_short="$REPLY"
        shorten_middle_to_reply "$cur_host" 18; host_short="$REPLY"

        ui_reset
        ui_line "${LINE_HEAVY}"
        ui_title_center "${CYAN}E-Shoes 节点与服务管理${RESET}"
        ui_line "${LINE_HEAVY}"
        print_kv_2col "${GRAY}核心版本 :${RESET} ${ver_disp}" "${GRAY}运行状态 :${RESET} ${run_disp}"
        print_kv_2col "${GRAY}伪装域名 :${RESET} ${WHITE}${sni_short}${RESET}" "${GRAY}节点前缀 :${RESET} ${WHITE}${host_short}${RESET}"
        render_address_table "$env_loaded"
        render_core_update_banner 1
        if (( UI_NARROW == 1 )); then
            local upd_tag=""
            [[ "$CORE_UPDATE_STATE" == "outdated" && -n "$CACHED_LATEST_VER" ]] && upd_tag=" ${GREEN}(→v${CACHED_LATEST_VER})${RESET}"
            ui_line "  ${CYAN}1.${RESET} ${WHITE}更新核心版本${RESET}${upd_tag}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}卸载节点服务${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}启动节点服务${RESET}"
            ui_line "  ${CYAN}4.${RESET} ${WHITE}停止节点服务${RESET}"
            ui_line "  ${CYAN}5.${RESET} ${WHITE}重启节点服务${RESET}"
            ui_line "  ${CYAN}6.${RESET} ${WHITE}重签自签证书${RESET} ${CACHED_CERT_MOBILE}"
            ui_line "  ${CYAN}7.${RESET} ${WHITE}查看证书详情${RESET}"
            ui_line "${LINE_LIGHT}"
            ui_line "  ${CYAN}8.${RESET} ${WHITE}修改协议端口${RESET}"
            ui_line "  ${CYAN}9.${RESET} ${WHITE}修改伪装域名${RESET}"
            ui_line " ${CYAN}10.${RESET} ${WHITE}修改节点前缀${RESET}"
            ui_line " ${CYAN}11.${RESET} ${WHITE}设置节点地址${RESET}"
            ui_line " ${CYAN}12.${RESET} ${WHITE}切换SS加密法${RESET} ${GRAY}(${cur_cipher#2022-blake3-})${RESET}"
        else
            ui_line "  ${CYAN}1.${RESET} ${WHITE}更新核心版本${RESET}  ${opt1_desc}"
            ui_line "  ${CYAN}2.${RESET} ${WHITE}卸载节点服务${RESET}  ${GRAY}— 彻底清理程序、配置及放行规则 (保留BBR)${RESET}"
            ui_line "  ${CYAN}3.${RESET} ${WHITE}启动节点服务${RESET}  ${GRAY}— 启动 Shoes 系统守护进程${RESET}"
            ui_line "  ${CYAN}4.${RESET} ${WHITE}停止节点服务${RESET}  ${GRAY}— 停止 Shoes 系统守护进程${RESET}"
            ui_line "  ${CYAN}5.${RESET} ${WHITE}重启节点服务${RESET}  ${GRAY}— 重新加载配置并重启进程${RESET}"
            ui_line "  ${CYAN}6.${RESET} ${WHITE}重签自签证书${RESET}  ${GRAY}— 重签 AnyTLS 证书${RESET} ${CACHED_CERT_PC}"
            ui_line "  ${CYAN}7.${RESET} ${WHITE}查看证书详情${RESET}  ${GRAY}— 一键显示 AnyTLS 证书有效期、指纹与 PEM 内容${RESET}"
            ui_line "${LINE_LIGHT}"
            ui_line "  ${CYAN}8.${RESET} ${WHITE}修改协议端口${RESET}  ${GRAY}— 单独或随机换端口，自动同步防火墙${RESET}"
            ui_line "  ${CYAN}9.${RESET} ${WHITE}修改伪装域名${RESET}  ${GRAY}— 切换预设/自定义 Reality 与 AnyTLS${RESET}"
            ui_line " ${CYAN}10.${RESET} ${WHITE}修改节点前缀${RESET}  ${GRAY}— 自定义节点别名 (自动URI编码，免重启)${RESET}"
            ui_line " ${CYAN}11.${RESET} ${WHITE}设置节点地址${RESET}  ${GRAY}— 强制刷新动态 IP 或绑定 DDNS 域名${RESET}"
            ui_line " ${CYAN}12.${RESET} ${WHITE}切换SS加密法${RESET}  ${GRAY}— 切换 128-GCM / 256-GCM (${cur_cipher#2022-blake3-})${RESET}"
        fi
        ui_line "${LINE_LIGHT}"
        ui_line "  ${CYAN}0.${RESET} ${WHITE}返回上级菜单${RESET}"
        ui_line "${LINE_HEAVY}"
        ui_flush
        echo -ne "  ${WHITE}请选择操作 [0-12]: ${RESET}"
        read -r sub_choice || return 0

        case "$sub_choice" in
            1) update_core; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2) uninstall_shoes; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            3)
                systemctl start shoes >/dev/null 2>&1
                if wait_service_active; then
                    echo -e "\n${GREEN}服务已启动并正常运行${RESET}"
                else
                    echo -e "\n${RED}服务启动失败，请通过日志排查 (journalctl -u shoes -n 30)${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                ;;
            4)
                systemctl stop shoes >/dev/null 2>&1
                sleep 0.5
                if ! check_running; then
                    echo -e "\n${YELLOW}服务已停止${RESET}"
                else
                    echo -e "\n${RED}服务停止失败，请检查系统状态！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                ;;
            5)
                systemctl restart shoes >/dev/null 2>&1
                if wait_service_active; then
                    echo -e "\n${GREEN}服务已重启并正常运行${RESET}"
                else
                    echo -e "\n${RED}服务重启失败，请通过日志排查 (journalctl -u shoes -n 30)${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                ;;
            6) update_certificate; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            7) show_certificate_info; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            8) change_ports_menu ;;
            9) change_sni_menu ;;
            10) change_hostname_menu; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            11) change_connect_host_menu ;;
            12) change_ss_cipher_menu; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
            *) echo -e "${RED}无效选项，请重新输入！${RESET}"; sleep 1 ;;
        esac
    done
}

# ================== 主菜单 ==================
show_main_menu() {
    check_core_update
    local fw_status ver_str inst_disp run_disp ver_disp fw_disp socks_stat opt3_tag="" env_loaded=0
    if [[ -f "${SHOES_ENV_FILE}" ]] && load_env_file; then
        env_loaded=1
    fi
    detect_firewall_cached
    fw_status="$CACHED_FW_STATUS"
    get_local_version_cached
    ver_str="$CACHED_LOCAL_VER"
    if check_installed; then
        inst_disp="${GREEN}● 已安装${RESET}"
    else
        inst_disp="${YELLOW}○ 未安装${RESET}"
    fi
    if check_running; then
        run_disp="${GREEN}● 运行中${RESET}"
    else
        run_disp="${RED}○ 未运行${RESET}"
    fi
    format_core_ver_disp_to_reply "$ver_str"
    ver_disp="$REPLY"
    if [[ "$fw_status" == "none" ]]; then
        fw_disp="${GREEN}● 未启用 (全放行)${RESET}"
    else
        fw_disp="${YELLOW}● ${fw_status} (运行中)${RESET}"
    fi
    [[ "$CORE_UPDATE_STATE" == "outdated" ]] && opt3_tag=" ${GREEN}(有新版)${RESET}"

    if [[ "$env_loaded" == "1" && "${SOCKS_ENABLED:-0}" == "1" && -n "${SOCKS_PORT:-}" ]]; then
        socks_stat="${GREEN}已开启:${SOCKS_PORT}${RESET}"
    else
        socks_stat="${GRAY}未开启${RESET}"
    fi

    ui_reset
    ui_line "${LINE_HEAVY}"
    if (( UI_NARROW == 1 )); then
        ui_title_center "${CYAN}E-Shoes 管理脚本${RESET} ${GRAY}v4.6.10${RESET}"
    else
        ui_title_center "${CYAN}E-Shoes 代理节点一键管理脚本${RESET} ${GRAY}v4.6.10${RESET}"
    fi
    ui_line "${LINE_HEAVY}"
    print_kv_2col "${GRAY}服务状态 :${RESET} ${inst_disp}" "${GRAY}运行状态 :${RESET} ${run_disp}"
    print_kv_2col "${GRAY}核心版本 :${RESET} ${ver_disp}" "${GRAY}防护状态 :${RESET} ${fw_disp}"
    render_address_table "$env_loaded"
    render_core_update_banner 0
    if (( UI_NARROW == 1 )); then
        ui_line "  ${CYAN}1.${RESET} ${WHITE}全新安装部署${RESET}"
        ui_line "  ${CYAN}2.${RESET} ${WHITE}修复系统环境${RESET}"
        ui_line "  ${CYAN}3.${RESET} ${WHITE}节点服务管理${RESET}${opt3_tag}"
        ui_line "  ${CYAN}4.${RESET} ${WHITE}查看节点链接${RESET}"
        ui_line "  ${CYAN}5.${RESET} ${WHITE}查看实时日志${RESET}"
        ui_line "  ${CYAN}6.${RESET} ${WHITE}SS5 出口管理${RESET} (${socks_stat})"
    else
        ui_line "  ${CYAN}1.${RESET} ${WHITE}全新安装部署${RESET}  ${GRAY}— 随机分配 >20300 端口并自动放行${RESET}"
        ui_line "  ${CYAN}2.${RESET} ${WHITE}修复系统环境${RESET}  ${GRAY}— 保留原有节点配置、校准密钥与防火墙${RESET}"
        ui_line "  ${CYAN}3.${RESET} ${WHITE}节点服务管理${RESET}  ${GRAY}— 无损更新 / 改端口 / 改SNI / 切换加密${RESET}${opt3_tag}"
        ui_line "  ${CYAN}4.${RESET} ${WHITE}查看节点链接${RESET}  ${GRAY}— 实时校准双栈动态 IP 并输出订阅${RESET}"
        ui_line "  ${CYAN}5.${RESET} ${WHITE}查看实时日志${RESET}  ${GRAY}— 追踪 Shoes 核心运行状态与排错${RESET}"
        ui_line "  ${CYAN}6.${RESET} ${WHITE}SS5 出口管理${RESET}  ${GRAY}— 单独开关 AI 专用 SOCKS5 节点 (${socks_stat}${GRAY})${RESET}"
    fi
    ui_line "${LINE_LIGHT}"
    ui_line "  ${CYAN}0.${RESET} ${WHITE}退出管理脚本${RESET}"
    ui_line "${LINE_HEAVY}"
    ui_flush
    echo -ne "  ${WHITE}请选择操作 [0-6]: ${RESET}"
    read -r choice || exit 0
}

require_root
require_systemd
ensure_base_deps

# 支持 systemd 定时器后台静默调用: shoes-ip-sync --sync-ip
if [[ "$1" == "--sync-ip" ]]; then
    sync_dynamic_ip "cron"
    exit 0
fi

# 启动面板时优先使用缓存瞬间拉起，必要时并行探测
startup_init

while true; do
    show_main_menu
    case "$choice" in
        1)
            install_shoes "new"
            echo "" && read -n 1 -s -r -p "按任意键继续..."
            ;;
        2)
            install_shoes "keep"
            echo "" && read -n 1 -s -r -p "按任意键继续..."
            ;;
        3)
            service_menu
            ;;
        4)
            if sync_dynamic_ip "verbose" && [[ -f "${SHOES_LINK_FILE}" ]]; then
                ui_prepare_layout
                echo -e "\n${LINE_HEAVY}"
                ui_title_center "${CYAN}当前节点配置链接${RESET} ${GRAY}(文件: ${SHOES_LINK_FILE})${RESET}"
                echo -e "${LINE_HEAVY}"
                cat "${SHOES_LINK_FILE}"
                echo -e "${LINE_LIGHT}"
            fi
            echo "" && read -n 1 -s -r -p "按任意键继续..."
            ;;
        5)
            echo -e "\n${YELLOW}--> 按 Ctrl+C 退出日志查看并返回主菜单${RESET}"
            trap ':' INT
            journalctl -u shoes -f --no-pager || true
            trap - INT
            ;;
        6)
            socks5_menu
            ;;
        0)
            echo -e "已退出脚本。"
            exit 0
            ;;
        *)
            echo -e "${RED}无效选项，请重新输入！${RESET}"
            sleep 1
            ;;
    esac
done
