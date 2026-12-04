#!/usr/bin/env bash
# FRPS 原生服务安装与管理。保留原脚本文件名以兼容现有下载地址。
set -eu
umask 077

UNIT_FILE=/etc/systemd/system/frps.service
INSTALL_DIR="${FRPS_DIR:-}"
DEFAULT_BIND_PORT="${FRPS_BIND_PORT:-7000}"              # 客户端连接通信端口
DEFAULT_DASHBOARD_PORT="${FRPS_DASHBOARD_PORT:-7500}"    # Web 管理后台端口
DEFAULT_VHOST_HTTP_PORT="${FRPS_HTTP_PORT:-8080}"        # HTTP 穿透端口（填 0 关闭）
DEFAULT_VHOST_HTTPS_PORT="${FRPS_HTTPS_PORT:-8443}"      # HTTPS 穿透端口（填 0 关闭）
DEFAULT_ALLOW_PORTS="${FRPS_ALLOW_PORTS:-10000-60000}"   # 允许客户端映射的端口段（留空不限制）

DEFAULT_DASHBOARD_USER="${FRPS_USER:-admin}"             # 面板登录账号
DEFAULT_DASHBOARD_PWD="${FRPS_PWD:-}"                    # 面板登录密码（留空则自动生成随机强密码）
DEFAULT_AUTH_TOKEN="${FRPS_TOKEN:-}"                     # 通信凭证 Token（留空则自动生成随机 32 位凭证）

SHORTCUT_PATH="/usr/local/bin/frps-ctl"

AUTO_YES=0

# ========================== 终端颜色 ==========================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# ========================== 基础工具函数 ==========================
check_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        error "请使用 root 用户或 sudo 运行此脚本！"
        echo "示例: sudo bash $0"
        exit 1
    fi
}

gen_random() {
    local len="${1:-24}"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 "$((len * 2))" | tr -dc 'A-Za-z0-9' | head -c "$len"
    else
        LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$len"
    fi
}

toml_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

is_valid_port() {
    local p="$1"
    local allow_zero="${2:-0}"
    [[ "$p" =~ ^[0-9]+$ ]] || return 1
    if [[ "$allow_zero" == "1" && "$p" -eq 0 ]]; then
        return 0
    fi
    (( p >= 1 && p <= 65535 ))
}

is_valid_port_range() {
    local r="$1"
    [[ -z "$r" ]] && return 0
    if [[ "$r" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        local s="${BASH_REMATCH[1]}"
        local e="${BASH_REMATCH[2]}"
        (( s >= 1 && e <= 65535 && s <= e ))
        return $?
    elif [[ "$r" =~ ^[0-9]+$ ]]; then
        (( r >= 1 && r <= 65535 ))
        return $?
    fi
    return 1
}

get_public_ip() {
    local ip=""
    for url in "https://api.ipify.org" "https://ifconfig.me" "https://ip.sb"; do
        ip=$(curl -fsSL --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ -n "$ip" && "$ip" =~ ^[0-9a-fA-F.:]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    hostname -I 2>/dev/null | awk '{print $1}' || echo "你的服务器公网IP"
}

# 从官方发布包提取并校验当前架构的 frps。
download_binary() {
    local dest="$1" version="${FRPS_VERSION:-}" arch base archive sum url
    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        armv7l) arch=arm_hf ;;
        i?86) arch=386 ;;
        *) error "暂不支持架构 $(uname -m)"; return 1 ;;
    esac
    url=https://github.com/fatedier/frp/releases
    if [[ -z "$version" ]]; then
        version=$(curl -fsSLI --retry 2 -o /dev/null -w '%{url_effective}' "$url/latest")
        version=${version##*/}
    fi
    version=${version#v}
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { error "无效的 FRP 版本号"; return 1; }
    base="frp_${version}_linux_${arch}"
    archive="${base}.tar.gz"
    url="$url/download/v$version"
    curl -fsSL --retry 2 "$url/$archive" -o "$dest/$archive"
    curl -fsSL --retry 2 "$url/frp_sha256_checksums.txt" -o "$dest/checksums"
    sum=$(awk -v f="$archive" '$2 == f {print $1}' "$dest/checksums")
    [[ "$sum" =~ ^[a-fA-F0-9]{64}$ ]] || { error "发布清单中缺少 $archive 的校验值"; return 1; }
    (cd "$dest" && printf '%s  %s\n' "$sum" "$archive" | sha256sum -c -)
    tar -xOf "$dest/$archive" "$base/frps" > "$dest/frps"
    chmod 755 "$dest/frps"
}

load_env() {
    if [[ -f "$ENV_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$ENV_FILE"
        return 0
    fi
    return 1
}

# ========================== 配置文件生成 ==========================
write_configs() {
    local stage="$1"
    # 1. 写入持久化 .env（供脚本后续查看与修改）
    cat >"$stage/.env" <<EOF
# FRPS 部署参数（由 frps-ctl 自动维护）
BIND_PORT=$(printf '%q' "$CUR_BIND_PORT")
DASHBOARD_PORT=$(printf '%q' "$CUR_DASHBOARD_PORT")
VHOST_HTTP_PORT=$(printf '%q' "$CUR_VHOST_HTTP_PORT")
VHOST_HTTPS_PORT=$(printf '%q' "$CUR_VHOST_HTTPS_PORT")
ALLOW_PORTS=$(printf '%q' "$CUR_ALLOW_PORTS")
DASHBOARD_USER=$(printf '%q' "$CUR_DASHBOARD_USER")
DASHBOARD_PWD=$(printf '%q' "$CUR_DASHBOARD_PWD")
AUTH_TOKEN=$(printf '%q' "$CUR_AUTH_TOKEN")
EOF

    # 2. 写入新版 frps.toml（兼容 FRP v0.52+ / v0.6x）
    local esc_user esc_pwd esc_token
    esc_user="$(toml_escape "$CUR_DASHBOARD_USER")"
    esc_pwd="$(toml_escape "$CUR_DASHBOARD_PWD")"
    esc_token="$(toml_escape "$CUR_AUTH_TOKEN")"

    {
        echo "# =========================================="
        echo "# FRPS 服务端配置文件 (仿宝塔固定端口与凭证)"
        echo "# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
        echo "# =========================================="
        echo ""
        echo "bindAddr = \"0.0.0.0\""
        echo "bindPort = ${CUR_BIND_PORT}"
        echo "kcpBindPort = ${CUR_BIND_PORT}"
        echo ""
        if [[ "$CUR_VHOST_HTTP_PORT" != "0" ]]; then
            echo "vhostHTTPPort = ${CUR_VHOST_HTTP_PORT}"
        fi
        if [[ "$CUR_VHOST_HTTPS_PORT" != "0" ]]; then
            echo "vhostHTTPSPort = ${CUR_VHOST_HTTPS_PORT}"
        fi
        echo ""
        echo "# 身份验证凭证 (Token)"
        echo "auth.method = \"token\""
        echo "auth.token = \"${esc_token}\""
        echo ""
        echo "# Web 管理后台 (Dashboard)"
        echo "webServer.addr = \"0.0.0.0\""
        echo "webServer.port = ${CUR_DASHBOARD_PORT}"
        echo "webServer.user = \"${esc_user}\""
        echo "webServer.password = \"${esc_pwd}\""
        echo ""
        if [[ -n "$CUR_ALLOW_PORTS" ]]; then
            echo "# 允许客户端映射的端口限制"
            if [[ "$CUR_ALLOW_PORTS" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                echo "allowPorts = ["
                echo "  { start = ${BASH_REMATCH[1]}, end = ${BASH_REMATCH[2]} }"
                echo "]"
            else
                echo "allowPorts = ["
                echo "  { single = ${CUR_ALLOW_PORTS} }"
                echo "]"
            fi
            echo ""
        fi
        echo "# 日志输出到控制台，由 journald 管理"
        echo "log.to = \"console\""
        echo "log.level = \"info\""
    } >"$stage/frps.toml"

    # 3. 写入凭证和客户端示例
    local pub_ip
    pub_ip="$(get_public_ip)"
    cat >"$stage/credentials.txt" <<EOF
============================================================
                 FRPS 服务端凭证与连接信息
============================================================
管理后台地址 : http://${pub_ip}:${CUR_DASHBOARD_PORT}
面板登录账号 : ${CUR_DASHBOARD_USER}
面板登录密码 : ${CUR_DASHBOARD_PWD}
------------------------------------------------------------
服务通信端口 : ${CUR_BIND_PORT} (TCP / UDP KCP)
通信认证Token: ${CUR_AUTH_TOKEN}
HTTP 穿透端口: $( [[ "$CUR_VHOST_HTTP_PORT" == "0" ]] && echo "未启用" || echo "$CUR_VHOST_HTTP_PORT" )
HTTPS穿透端口: $( [[ "$CUR_VHOST_HTTPS_PORT" == "0" ]] && echo "未启用" || echo "$CUR_VHOST_HTTPS_PORT" )
允许映射端口 : ${CUR_ALLOW_PORTS:-不限制}
服务管理方式 : systemd
配置目录路径 : ${INSTALL_DIR}
============================================================

[客户端 frpc.toml 快速对接示例]
------------------------------------------------------------
serverAddr = "${pub_ip}"
serverPort = ${CUR_BIND_PORT}

auth.method = "token"
auth.token = "${esc_token}"

[[proxies]]
name = "demo-ssh"
type = "tcp"
localIP = "127.0.0.1"
localPort = 22
remotePort = $( [[ "$CUR_ALLOW_PORTS" =~ ^([0-9]+) ]] && echo "${BASH_REMATCH[1]}" || echo "10022" )
------------------------------------------------------------
EOF
}

open_firewall() {
    local ports_tcp=("$CUR_BIND_PORT" "$CUR_DASHBOARD_PORT")
    [[ "$CUR_VHOST_HTTP_PORT" != "0" ]] && ports_tcp+=("$CUR_VHOST_HTTP_PORT")
    [[ "$CUR_VHOST_HTTPS_PORT" != "0" ]] && ports_tcp+=("$CUR_VHOST_HTTPS_PORT")

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        info "检测到 UFW 防火墙已开启，正在自动放行端口..."
        for p in "${ports_tcp[@]}"; do
            ufw allow "${p}/tcp" >/dev/null 2>&1 || true
        done
        ufw allow "${CUR_BIND_PORT}/udp" >/dev/null 2>&1 || true
        if [[ -n "$CUR_ALLOW_PORTS" ]]; then
            if [[ "$CUR_ALLOW_PORTS" == *-* ]]; then
                ufw allow "${CUR_ALLOW_PORTS//-/:}/tcp" >/dev/null 2>&1 || true
            else
                ufw allow "${CUR_ALLOW_PORTS}/tcp" >/dev/null 2>&1 || true
            fi
        fi
        success "UFW 端口放行完成。"
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        info "检测到 firewalld 防火墙已开启，正在自动放行端口..."
        for p in "${ports_tcp[@]}"; do
            firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 || true
        done
        firewall-cmd --permanent --add-port="${CUR_BIND_PORT}/udp" >/dev/null 2>&1 || true
        if [[ -n "$CUR_ALLOW_PORTS" ]]; then
            firewall-cmd --permanent --add-port="${CUR_ALLOW_PORTS}/tcp" >/dev/null 2>&1 || true
        fi
        firewall-cmd --reload >/dev/null 2>&1 || true
        success "firewalld 端口放行完成。"
    else
        info "未检测到启用的系统防火墙 (UFW/firewalld)，跳过本地放行。"
    fi
}

show_credentials() {
    if [[ ! -f "$CRED_FILE" ]]; then
        warn "尚未部署 FRPS 或凭证文件不存在。"
        return 1
    fi
    echo ""
    printf '%b' "${CYAN}"
    cat "$CRED_FILE"
    printf '%b\n' "${NC}"
    echo -e "${YELLOW}提醒：若使用阿里云/腾讯云/AWS 等云服务器，请务必在云控制台【安全组】放行上述端口！${NC}"
    echo -e "${GREEN}快捷管理命令：随时输入 ${BOLD}frps-ctl${NC}${GREEN} 可呼出管理菜单。${NC}"
    echo ""
}

# ========================== 交互收集参数 ==========================
prompt_params() {
    # 优先沿用已有配置作为默认值，否则用脚本顶部默认值
    local d_bind="${BIND_PORT:-$DEFAULT_BIND_PORT}"
    local d_dash="${DASHBOARD_PORT:-$DEFAULT_DASHBOARD_PORT}"
    local d_http="${VHOST_HTTP_PORT:-$DEFAULT_VHOST_HTTP_PORT}"
    local d_https="${VHOST_HTTPS_PORT:-$DEFAULT_VHOST_HTTPS_PORT}"
    local d_allow="${ALLOW_PORTS-$DEFAULT_ALLOW_PORTS}"
    local d_user="${DASHBOARD_USER:-$DEFAULT_DASHBOARD_USER}"
    local d_pwd="${DASHBOARD_PWD:-$DEFAULT_DASHBOARD_PWD}"
    local d_token="${AUTH_TOKEN:-$DEFAULT_AUTH_TOKEN}"

    [[ "$d_allow" == none ]] && d_allow=""
    [[ -z "$d_pwd" ]] && d_pwd="$(gen_random 16)"
    [[ -z "$d_token" ]] && d_token="$(gen_random 32)"

    if [[ "$AUTO_YES" -eq 1 ]]; then
        CUR_BIND_PORT="$d_bind"
        CUR_DASHBOARD_PORT="$d_dash"
        CUR_VHOST_HTTP_PORT="$d_http"
        CUR_VHOST_HTTPS_PORT="$d_https"
        CUR_ALLOW_PORTS="$d_allow"
        CUR_DASHBOARD_USER="$d_user"
        CUR_DASHBOARD_PWD="$d_pwd"
        CUR_AUTH_TOKEN="$d_token"
        return 0
    fi

    echo ""
    echo -e "${BOLD}=== 配置 FRPS 固定端口与凭证（直接回车使用括号内默认值）===${NC}"

    while true; do
        read -rp "1. 客户端通信端口 bindPort [${d_bind}]: " input
        CUR_BIND_PORT="${input:-$d_bind}"
        is_valid_port "$CUR_BIND_PORT" 0 && break
        warn "端口无效，请输入 1-65535 之间的数字。"
    done

    while true; do
        read -rp "2. Web 管理后台端口 dashboardPort [${d_dash}]: " input
        CUR_DASHBOARD_PORT="${input:-$d_dash}"
        is_valid_port "$CUR_DASHBOARD_PORT" 0 && break
        warn "端口无效，请输入 1-65535 之间的数字。"
    done

    while true; do
        read -rp "3. HTTP 穿透端口 vhostHTTPPort (填 0 关闭) [${d_http}]: " input
        CUR_VHOST_HTTP_PORT="${input:-$d_http}"
        is_valid_port "$CUR_VHOST_HTTP_PORT" 1 && break
        warn "端口无效，请输入 0 或 1-65535 之间的数字。"
    done

    while true; do
        read -rp "4. HTTPS 穿透端口 vhostHTTPSPort (填 0 关闭) [${d_https}]: " input
        CUR_VHOST_HTTPS_PORT="${input:-$d_https}"
        is_valid_port "$CUR_VHOST_HTTPS_PORT" 1 && break
        warn "端口无效，请输入 0 或 1-65535 之间的数字。"
    done

    while true; do
        read -rp "5. 允许映射端口范围 allowPorts (如 10000-60000，填 none 不限制) [${d_allow:-none}]: " input
        input="${input:-$d_allow}"
        if [[ "$input" == "none" || "$input" == "NONE" ]]; then
            CUR_ALLOW_PORTS=""
            break
        fi
        CUR_ALLOW_PORTS="$input"
        is_valid_port_range "$CUR_ALLOW_PORTS" && break
        warn "格式无效，请输入如 10000-60000 或单个端口，或填 none。"
    done

    read -rp "6. 面板登录账号 [${d_user}]: " input
    CUR_DASHBOARD_USER="${input:-$d_user}"

    read -rp "7. 面板登录密码 [${d_pwd}]: " input
    CUR_DASHBOARD_PWD="${input:-$d_pwd}"

    read -rp "8. 通信认证凭证 Token [${d_token}]: " input
    CUR_AUTH_TOKEN="${input:-$d_token}"

}

# ========================== 业务功能 ==========================
lock_changes() {
    exec 9>/run/lock/frps-ctl.lock
    flock -x 9
}

check_unit() {
    local fragment
    fragment=$(systemctl show frps.service -p FragmentPath --value)
    if [[ -n "$fragment" || -e "$UNIT_FILE" ]]; then
        [[ -f "$UNIT_FILE" && ( -z "$fragment" || "$fragment" == "$UNIT_FILE" ) ]] &&
            grep -Fxq '# Managed by frps-ctl' "$UNIT_FILE" &&
            grep -Fxq "WorkingDirectory=$INSTALL_DIR" "$UNIT_FILE" || {
            error "发现其他 frps.service 或配置目录不匹配"; return 1;
        }
    fi
}

# 同一文件系统内原子替换，避免覆盖正在运行的可执行文件。
publish_file() {
    local src="$1" dest="$2" mode="$3" tmp
    tmp=$(mktemp "${dest}.XXXXXX")
    install -m "$mode" "$src" "$tmp" && mv -fT "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
}

deploy() (
    local op="$1" stage binary file i rc was_active=0 was_enabled=0 changed=0
    local -a targets=() sources=() modes=()
    lock_changes
    check_unit
    if [[ -d "$INSTALL_DIR" ]] &&
        [[ "$(stat -c %u "$INSTALL_DIR")" != 0 || -n "$(find "$INSTALL_DIR" -maxdepth 0 -perm /022 -print)" ]]; then
        error "配置目录须由 root 拥有，且组和其他用户无写入权限"; exit 1
    fi
    if [[ -e "$ENV_FILE" ]] &&
        [[ ! -f "$ENV_FILE" || -L "$ENV_FILE" || "$(stat -c %u "$ENV_FILE")" != 0 || -n "$(find "$ENV_FILE" -maxdepth 0 -perm /022 -print)" ]]; then
        error ".env 须为 root 管理的普通文件"; exit 1
    fi
    if [[ -e "$CONF_FILE" && ! -f "$ENV_FILE" && "$op" != update ]]; then
        error "已有 frps.toml 缺少配套 .env，无法自动导入凭证"; exit 1
    fi
    if [[ "$op" != install && ! -f "$UNIT_FILE" ]]; then
        error "请先安装 frps.service"; exit 1
    fi
    stage=$(mktemp -d)
    # 若新服务启动失败，恢复本次替换的文件和原服务状态。
    finish() {
        rc=$?
        trap - EXIT
        if (( rc != 0 && changed )); then
            set +e
            systemctl stop frps.service >/dev/null 2>&1
            if (( ! was_enabled )); then systemctl disable frps.service >/dev/null 2>&1; fi
            for i in "${!targets[@]}"; do
                file="${targets[i]}"
                if [[ -f "$stage/old.$i" ]]; then
                    publish_file "$stage/old.$i" "$file" "$(stat -c %a "$stage/old.$i")"
                else
                    rm -f -- "$file"
                fi
            done
            systemctl daemon-reload
            if (( was_active )); then systemctl start frps.service; fi
            error "部署失败，已尝试恢复原状态"
        fi
        rm -rf -- "$stage"
        exit "$rc"
    }
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    binary="$INSTALL_DIR/frps"
    if [[ ! -f "$UNIT_FILE" || ! -x "$binary" || "$op" == update || ( "$op" == install && -n "${FRPS_VERSION:-}" ) ]]; then
        download_binary "$stage"
        binary="$stage/frps"
        targets+=("$INSTALL_DIR/frps"); sources+=("$binary"); modes+=(755)
    fi
    if [[ "$op" != update ]]; then
        if [[ -f "$ENV_FILE" ]]; then load_env; fi
        if [[ "$op" == reset ]]; then AUTO_YES=1; fi
        prompt_params
        if [[ "$op" == reset ]]; then
            CUR_DASHBOARD_PWD=$(gen_random 16)
            CUR_AUTH_TOKEN=$(gen_random 32)
        fi
        is_valid_port "$CUR_BIND_PORT" && is_valid_port "$CUR_DASHBOARD_PORT" &&
            is_valid_port "$CUR_VHOST_HTTP_PORT" 1 && is_valid_port "$CUR_VHOST_HTTPS_PORT" 1 &&
            is_valid_port_range "$CUR_ALLOW_PORTS" || { error "端口参数无效"; exit 1; }
        [[ -n "$CUR_DASHBOARD_PWD" && -n "$CUR_AUTH_TOKEN" ]] || { error "凭证不能为空"; exit 1; }
        write_configs "$stage"
        if [[ "$op" == install && "$AUTO_YES" == 1 && -f "$CONF_FILE" ]]; then
            cp -- "$CONF_FILE" "$stage/frps.toml"
        fi
        targets+=("$ENV_FILE" "$CONF_FILE" "$CRED_FILE")
        sources+=("$stage/.env" "$stage/frps.toml" "$stage/credentials.txt")
        modes+=(600 600 600)
    fi
    local config="$CONF_FILE"
    [[ ! -f "$stage/frps.toml" ]] || config="$stage/frps.toml"
    "$binary" verify -c "$config"

    if [[ "$op" == install ]]; then
        cat > "$stage/frps.service" <<EOF
# Managed by frps-ctl
[Unit]
Description=FRP Server
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
WorkingDirectory=$INSTALL_DIR
ExecStart="$INSTALL_DIR/frps" -c "$CONF_FILE"
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
        targets+=("$UNIT_FILE" "$SHORTCUT_PATH")
        sources+=("$stage/frps.service" "$(realpath "$0")")
        modes+=(644 755)
    fi
    if [[ ! -d "$INSTALL_DIR" ]]; then install -d -m 700 "$INSTALL_DIR"; fi
    for i in "${!targets[@]}"; do
        file="${targets[i]}"
        if [[ -e "$file" ]]; then cp -p -- "$file" "$stage/old.$i"; fi
    done
    systemctl is-active --quiet frps.service && was_active=1
    systemctl is-enabled --quiet frps.service 2>/dev/null && was_enabled=1
    changed=1
    for i in "${!targets[@]}"; do
        publish_file "${sources[i]}" "${targets[i]}" "${modes[i]}"
    done
    systemctl daemon-reload
    systemctl restart frps.service
    sleep 1
    systemctl is-active --quiet frps.service
    if [[ "$op" == install ]]; then systemctl enable frps.service; fi
    changed=0
    if [[ "$op" != update ]]; then
        open_firewall
        show_credentials
    else
        success "FRPS 已更新到 $("$INSTALL_DIR/frps" --version)"
    fi
)

action_service() (
    case "$1" in
        update) deploy update ;;
        logs) journalctl -u frps.service -f -n 100 ;;
        status) systemctl --no-pager status frps.service ;;
        start|stop|restart) lock_changes; check_unit; systemctl "$1" frps.service ;;
    esac
)

action_uninstall() (
    lock_changes
    check_unit
    [[ -f "$UNIT_FILE" ]] || { error "尚未安装"; exit 1; }
    read -rp "停止并卸载 frps.service？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    systemctl disable --now frps.service
    rm -f -- "$UNIT_FILE" "$INSTALL_DIR/frps" "$SHORTCUT_PATH"
    systemctl daemon-reload
    read -rp "同时删除配置和凭证？[y/N]: " confirm
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        rm -f -- "$ENV_FILE" "$CONF_FILE" "$CRED_FILE"
        rmdir -- "$INSTALL_DIR" 2>/dev/null || true
    fi
    success "FRPS 已卸载"
)

get_status_badge() {
    systemctl is-active frps.service 2>/dev/null || true
}

show_menu() {
    while true; do
        echo ""
        echo -e "${CYAN}==================================================${NC}"
        echo -e "${BOLD}   systemd FRPS 一键管理脚本 (frps-ctl)${NC}"
        echo -e "   当前状态: $(get_status_badge)   目录: ${INSTALL_DIR}"
        echo -e "${CYAN}==================================================${NC}"
        echo "  1. 一键安装 / 重新部署 FRPS"
        echo "  2. 查看凭证与客户端 frpc.toml 配置"
        echo "  3. 修改端口 / 自定义固定凭证"
        echo "  4. 随机重置面板密码与 Token 凭证"
        echo "  5. 重启 FRPS"
        echo "  6. 启动 FRPS"
        echo "  7. 停止 FRPS"
        echo "  8. 查看实时日志 (Ctrl+C 退出)"
        echo "  9. 更新 FRPS 官方二进制"
        echo " 10. 卸载 FRPS"
        echo "  0. 退出"
        echo -e "${CYAN}==================================================${NC}"
        read -rp "请输入选项 [0-10]: " choice
        case "$choice" in
            1)  deploy install ;;
            2)  show_credentials ;;
            3)  deploy modify ;;
            4)  deploy reset ;;
            5)  action_service restart ;;
            6)  action_service start ;;
            7)  action_service stop ;;
            8)  action_service logs ;;
            9)  action_service update ;;
            10) action_uninstall ;;
            0)  exit 0 ;;
            *)  warn "无效选项，请重新输入。" ;;
        esac
    done
}

# ========================== 入口 ==========================
main() {
    check_root
    local current_dir
    current_dir=$(systemctl show frps.service -p WorkingDirectory --value 2>/dev/null || true)
    INSTALL_DIR=${INSTALL_DIR:-${current_dir:-/opt/frps}}
    [[ "$INSTALL_DIR" =~ ^/[a-zA-Z0-9_./[:space:]-]+$ && "$INSTALL_DIR" != *$'\n'* && "$(realpath -m "$INSTALL_DIR")" == "$INSTALL_DIR" && "$INSTALL_DIR" != "/" ]] || {
        error "请使用专用配置目录的绝对路径"; exit 1;
    }
    ENV_FILE="$INSTALL_DIR/.env"
    CONF_FILE="$INSTALL_DIR/frps.toml"
    CRED_FILE="$INSTALL_DIR/credentials.txt"
    case "${1:-}" in
        -y|--yes|install)
            AUTO_YES=1
            deploy install
            ;;
        info|cred|credentials)
            show_credentials
            ;;
        restart|start|stop|update|logs|status)
            action_service "$1"
            ;;
        "")
            show_menu
            ;;
        *) error "未知命令 $1"; exit 2 ;;
    esac
}

main "$@"
