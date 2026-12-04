#!/usr/bin/env bash
# ==============================================================================
# 仿宝塔 Docker 版 FRPS 一键部署与管理脚本
# 特点：
#   1. 无需安装宝塔面板，纯 Docker Compose 部署，轻量干净
#   2. 复刻宝塔固定端口方案（默认 7000 通信 / 7500 面板 / 8080 HTTP / 8443 HTTPS）
#   3. 复刻宝塔 FRPS 凭证管理（自动生成或固定自定义 Token 与面板账密，随时查看/修改）
#   4. 一键输出客户端 frpc.toml 对接模板，支持快捷命令 frps-ctl 管理
# ==============================================================================

set -u

# ========================== 可按需固定的默认配置 ==========================
# 若希望换服务器也能用同一套固定端口与凭证，可直接改这里，或通过环境变量传入
INSTALL_DIR="${FRPS_DIR:-/opt/frps}"
CONTAINER_NAME="${FRPS_CONTAINER_NAME:-frps}"
DOCKER_IMAGE="${FRPS_IMAGE:-snowdreamtech/frps:latest}"

DEFAULT_BIND_PORT="${FRPS_BIND_PORT:-7000}"              # 客户端连接通信端口
DEFAULT_DASHBOARD_PORT="${FRPS_DASHBOARD_PORT:-7500}"    # Web 管理后台端口
DEFAULT_VHOST_HTTP_PORT="${FRPS_HTTP_PORT:-8080}"        # HTTP 穿透端口（填 0 关闭）
DEFAULT_VHOST_HTTPS_PORT="${FRPS_HTTPS_PORT:-8443}"      # HTTPS 穿透端口（填 0 关闭）
DEFAULT_ALLOW_PORTS="${FRPS_ALLOW_PORTS:-10000-60000}"   # 允许客户端映射的端口段（留空不限制）
DEFAULT_NET_MODE="${FRPS_NET_MODE:-host}"                # host（推荐）或 bridge（固定端口映射）

DEFAULT_DASHBOARD_USER="${FRPS_USER:-admin}"             # 面板登录账号
DEFAULT_DASHBOARD_PWD="${FRPS_PWD:-}"                    # 面板登录密码（留空则自动生成随机强密码）
DEFAULT_AUTH_TOKEN="${FRPS_TOKEN:-}"                     # 通信凭证 Token（留空则自动生成随机 32 位凭证）

SHORTCUT_PATH="/usr/local/bin/frps-ctl"
ENV_FILE="${INSTALL_DIR}/.env"
CONF_FILE="${INSTALL_DIR}/frps.toml"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
CRED_FILE="${INSTALL_DIR}/credentials.txt"

AUTO_YES=0
COMPOSE_CMD=""
COMPOSE_IS_V2=1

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

detect_compose() {
    if docker compose version >/dev/null 2>&1; then
        COMPOSE_CMD="docker compose"
        COMPOSE_IS_V2=1
        return 0
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE_CMD="docker-compose"
        COMPOSE_IS_V2=0
        return 0
    fi
    return 1
}

ensure_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        warn "未检测到 Docker。"
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "是否自动安装 Docker？[Y/n]: " install_dk
            install_dk="${install_dk:-Y}"
            if [[ ! "$install_dk" =~ ^[Yy]$ ]]; then
                error "已取消安装，请先手动安装 Docker 后重试。"
                exit 1
            fi
        fi
        info "正在安装 Docker..."
        if curl -fsSL https://get.docker.com | sh; then
            success "Docker 安装完成。"
        else
            warn "官方源安装失败，尝试使用阿里云镜像源安装..."
            curl -fsSL https://get.docker.com | sh -s -- --mirror Aliyun || {
                error "Docker 安装失败，请检查网络连接后手动安装。"
                exit 1
            }
        fi
        systemctl enable --now docker >/dev/null 2>&1 || true
    fi

    if ! systemctl is-active --quiet docker 2>/dev/null; then
        info "正在启动 Docker 服务..."
        systemctl start docker >/dev/null 2>&1 || service docker start >/dev/null 2>&1 || true
    fi

    if ! detect_compose; then
        error "未检测到 docker compose 插件或 docker-compose，请升级 Docker 或安装 docker-compose-plugin。"
        exit 1
    fi
}

install_shortcut() {
    local self_path
    self_path="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"
    if [[ -f "$self_path" && "$self_path" != "$SHORTCUT_PATH" ]]; then
        cp -f "$self_path" "$SHORTCUT_PATH"
        chmod +x "$SHORTCUT_PATH"
    fi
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
    mkdir -p "$INSTALL_DIR"
    chmod 700 "$INSTALL_DIR"

    # 1. 写入持久化 .env（供脚本后续查看与修改）
    cat >"$ENV_FILE" <<EOF
# FRPS 部署参数（由 frps-ctl 自动维护）
DOCKER_IMAGE=$(printf '%q' "$CUR_IMAGE")
CONTAINER_NAME=$(printf '%q' "$CONTAINER_NAME")
NET_MODE=$(printf '%q' "$CUR_NET_MODE")
BIND_PORT=$(printf '%q' "$CUR_BIND_PORT")
DASHBOARD_PORT=$(printf '%q' "$CUR_DASHBOARD_PORT")
VHOST_HTTP_PORT=$(printf '%q' "$CUR_VHOST_HTTP_PORT")
VHOST_HTTPS_PORT=$(printf '%q' "$CUR_VHOST_HTTPS_PORT")
ALLOW_PORTS=$(printf '%q' "$CUR_ALLOW_PORTS")
DASHBOARD_USER=$(printf '%q' "$CUR_DASHBOARD_USER")
DASHBOARD_PWD=$(printf '%q' "$CUR_DASHBOARD_PWD")
AUTH_TOKEN=$(printf '%q' "$CUR_AUTH_TOKEN")
EOF
    chmod 600 "$ENV_FILE"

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
        echo "# 日志输出到控制台，由 Docker 统一轮转管理"
        echo "log.to = \"console\""
        echo "log.level = \"info\""
    } >"$CONF_FILE"
    chmod 600 "$CONF_FILE"

    # 3. 写入 docker-compose.yml
    {
        if [[ "$COMPOSE_IS_V2" -eq 0 ]]; then
            echo "version: '3.8'"
            echo ""
        fi
        echo "services:"
        echo "  frps:"
        echo "    image: ${CUR_IMAGE}"
        echo "    container_name: ${CONTAINER_NAME}"
        echo "    restart: unless-stopped"
        echo "    environment:"
        echo "      - TZ=Asia/Shanghai"
        if [[ "$CUR_NET_MODE" == "host" ]]; then
            echo "    network_mode: host"
        else
            echo "    ports:"
            echo "      - \"${CUR_BIND_PORT}:${CUR_BIND_PORT}/tcp\""
            echo "      - \"${CUR_BIND_PORT}:${CUR_BIND_PORT}/udp\""
            echo "      - \"${CUR_DASHBOARD_PORT}:${CUR_DASHBOARD_PORT}/tcp\""
            if [[ "$CUR_VHOST_HTTP_PORT" != "0" ]]; then
                echo "      - \"${CUR_VHOST_HTTP_PORT}:${CUR_VHOST_HTTP_PORT}/tcp\""
            fi
            if [[ "$CUR_VHOST_HTTPS_PORT" != "0" ]]; then
                echo "      - \"${CUR_VHOST_HTTPS_PORT}:${CUR_VHOST_HTTPS_PORT}/tcp\""
            fi
            if [[ -n "$CUR_ALLOW_PORTS" ]]; then
                echo "      - \"${CUR_ALLOW_PORTS}:${CUR_ALLOW_PORTS}/tcp\""
            fi
        fi
        echo "    volumes:"
        echo "      - ./frps.toml:/etc/frp/frps.toml:ro"
        echo "    logging:"
        echo "      driver: json-file"
        echo "      options:"
        echo "        max-size: \"10m\""
        echo "        max-file: \"3\""
    } >"$COMPOSE_FILE"

    # 4. 写入凭证卡片文件
    local pub_ip
    pub_ip="$(get_public_ip)"
    cat >"$CRED_FILE" <<EOF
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
容器网络模式 : ${CUR_NET_MODE}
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
    chmod 600 "$CRED_FILE"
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

deploy_container() {
    info "正在拉取镜像并启动 ${CONTAINER_NAME} 容器..."
    (
        cd "$INSTALL_DIR"
        $COMPOSE_CMD pull
        $COMPOSE_CMD up -d --force-recreate
    )
    sleep 2
    if docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
        success "FRPS 容器启动成功！"
    else
        error "FRPS 容器启动异常，最近日志如下："
        docker logs --tail 30 "$CONTAINER_NAME" 2>&1 || true
        exit 1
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
    local d_img="${DOCKER_IMAGE:-$DOCKER_IMAGE}"
    local d_net="${NET_MODE:-$DEFAULT_NET_MODE}"
    local d_bind="${BIND_PORT:-$DEFAULT_BIND_PORT}"
    local d_dash="${DASHBOARD_PORT:-$DEFAULT_DASHBOARD_PORT}"
    local d_http="${VHOST_HTTP_PORT:-$DEFAULT_VHOST_HTTP_PORT}"
    local d_https="${VHOST_HTTPS_PORT:-$DEFAULT_VHOST_HTTPS_PORT}"
    local d_allow="${ALLOW_PORTS-$DEFAULT_ALLOW_PORTS}"
    local d_user="${DASHBOARD_USER:-$DEFAULT_DASHBOARD_USER}"
    local d_pwd="${DASHBOARD_PWD:-$DEFAULT_DASHBOARD_PWD}"
    local d_token="${AUTH_TOKEN:-$DEFAULT_AUTH_TOKEN}"

    [[ -z "$d_pwd" ]] && d_pwd="$(gen_random 16)"
    [[ -z "$d_token" ]] && d_token="$(gen_random 32)"

    if [[ "$AUTO_YES" -eq 1 ]]; then
        CUR_IMAGE="$d_img"
        CUR_NET_MODE="$d_net"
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

    while true; do
        read -rp "6. 容器网络模式 [host(推荐)/bridge] [${d_net}]: " input
        CUR_NET_MODE="${input:-$d_net}"
        if [[ "$CUR_NET_MODE" == "host" || "$CUR_NET_MODE" == "bridge" ]]; then
            if [[ "$CUR_NET_MODE" == "bridge" && "$CUR_ALLOW_PORTS" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                local span=$(( BASH_REMATCH[2] - BASH_REMATCH[1] ))
                if (( span > 100 )); then
                    warn "bridge 模式下映射超过 100 个端口 (${CUR_ALLOW_PORTS}) 会占用大量系统资源！"
                    warn "建议改用 host 模式，或将端口范围缩小（如 20000-20020）。"
                    read -rp "仍要继续使用 bridge 模式？[y/N]: " force_b
                    [[ "$force_b" =~ ^[Yy]$ ]] && break
                    continue
                fi
            fi
            break
        fi
        warn "请输入 host 或 bridge。"
    done

    read -rp "7. 面板登录账号 [${d_user}]: " input
    CUR_DASHBOARD_USER="${input:-$d_user}"

    read -rp "8. 面板登录密码 [${d_pwd}]: " input
    CUR_DASHBOARD_PWD="${input:-$d_pwd}"

    read -rp "9. 通信认证凭证 Token [${d_token}]: " input
    CUR_AUTH_TOKEN="${input:-$d_token}"

    read -rp "10. Docker 镜像地址 [${d_img}]: " input
    CUR_IMAGE="${input:-$d_img}"
}

# ========================== 业务功能 ==========================
action_install() {
    ensure_docker
    load_env || true
    prompt_params
    write_configs
    open_firewall
    deploy_container
    install_shortcut
    show_credentials
}

action_modify() {
    if ! load_env; then
        warn "尚未安装 FRPS，转为全新安装..."
        action_install
        return
    fi
    ensure_docker
    prompt_params
    write_configs
    open_firewall
    deploy_container
    show_credentials
}

action_reset_credentials() {
    if ! load_env; then
        error "尚未安装 FRPS，请先安装。"
        return 1
    fi
    ensure_docker
    CUR_IMAGE="$DOCKER_IMAGE"
    CUR_NET_MODE="$NET_MODE"
    CUR_BIND_PORT="$BIND_PORT"
    CUR_DASHBOARD_PORT="$DASHBOARD_PORT"
    CUR_VHOST_HTTP_PORT="$VHOST_HTTP_PORT"
    CUR_VHOST_HTTPS_PORT="$VHOST_HTTPS_PORT"
    CUR_ALLOW_PORTS="$ALLOW_PORTS"
    CUR_DASHBOARD_USER="$DASHBOARD_USER"
    CUR_DASHBOARD_PWD="$(gen_random 16)"
    CUR_AUTH_TOKEN="$(gen_random 32)"

    write_configs
    deploy_container
    success "已重置面板密码与通信 Token！"
    show_credentials
}

action_service() {
    local op="$1"
    if [[ ! -f "$COMPOSE_FILE" ]]; then
        error "未找到 ${COMPOSE_FILE}，请先安装。"
        return 1
    fi
    ensure_docker
    (
        cd "$INSTALL_DIR"
        case "$op" in
            start)   $COMPOSE_CMD up -d && success "FRPS 已启动。" ;;
            stop)    $COMPOSE_CMD stop && success "FRPS 已停止。" ;;
            restart) $COMPOSE_CMD restart && success "FRPS 已重启。" ;;
            update)  $COMPOSE_CMD pull && $COMPOSE_CMD up -d && success "FRPS 已更新到最新镜像。" ;;
            logs)    docker logs -f --tail 100 "$CONTAINER_NAME" ;;
        esac
    )
}

action_uninstall() {
    warn "即将停止并移除 FRPS Docker 容器。"
    read -rp "确认卸载？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { info "已取消。"; return 0; }

    if [[ -f "$COMPOSE_FILE" ]] && detect_compose; then
        (cd "$INSTALL_DIR" && $COMPOSE_CMD down) || true
    else
        docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    fi

    read -rp "是否同时删除配置目录 ${INSTALL_DIR}（含凭证文件）？[y/N]: " del_dir
    if [[ "$del_dir" =~ ^[Yy]$ ]]; then
        rm -rf "$INSTALL_DIR"
        success "已删除配置目录 ${INSTALL_DIR}。"
    else
        info "已保留配置目录 ${INSTALL_DIR}。"
    fi

    rm -f "$SHORTCUT_PATH"
    success "FRPS 卸载完成。"
}

get_status_badge() {
    if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER_NAME"; then
        echo -e "${GREEN}运行中${NC}"
    elif command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER_NAME"; then
        echo -e "${YELLOW}已停止${NC}"
    else
        echo -e "${RED}未安装${NC}"
    fi
}

show_menu() {
    while true; do
        echo ""
        echo -e "${CYAN}==================================================${NC}"
        echo -e "${BOLD}   仿宝塔 Docker FRPS 一键管理脚本 (frps-ctl)${NC}"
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
        echo "  9. 更新 Docker 镜像到最新版"
        echo " 10. 卸载 FRPS"
        echo "  0. 退出"
        echo -e "${CYAN}==================================================${NC}"
        read -rp "请输入选项 [0-10]: " choice
        case "$choice" in
            1)  action_install ;;
            2)  show_credentials ;;
            3)  action_modify ;;
            4)  action_reset_credentials ;;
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
    case "${1:-}" in
        -y|--yes|install)
            AUTO_YES=1
            action_install
            ;;
        info|cred|credentials)
            show_credentials
            ;;
        restart|start|stop|update|logs)
            action_service "$1"
            ;;
        *)
            show_menu
            ;;
    esac
}

main "$@"
