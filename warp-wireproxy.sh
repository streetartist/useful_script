#!/bin/bash
set -e

# =============================================
# WARP wireproxy 一键安装脚本
# 适用于无 TUN 设备的 VPS（NAT IPv4 / Podman 等）
# =============================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m'

INSTALL_DIR="/usr/local/bin"
CONFIG_DIR="/etc/wireproxy"
WGCF_PROFILE="${CONFIG_DIR}/wgcf-account.toml"
WIREPROXY_CONF="${CONFIG_DIR}/wireproxy.conf"
SOCKS_PORT=1080
HTTP_PORT=1081

info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# 检测架构
detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        armv7l)        ARCH="armv7" ;;
        *)             error "不支持的架构: $(uname -m)" ;;
    esac
    info "检测到架构: ${ARCH}"
}

# 下载 wgcf
install_wgcf() {
    if command -v wgcf &>/dev/null; then
        info "wgcf 已安装，跳过"
        return
    fi
    info "获取 wgcf 最新版本..."
    local ver=$(curl -fsSL "https://api.github.com/repos/ViRb3/wgcf/releases/latest" | grep '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/')
    [ -z "$ver" ] && error "获取 wgcf 版本失败"
    info "wgcf 最新版本: ${ver}"
    local url="https://github.com/ViRb3/wgcf/releases/download/v${ver}/wgcf_${ver}_linux_${ARCH}"
    info "下载 wgcf..."
    curl -fSL "$url" -o "${INSTALL_DIR}/wgcf" || error "下载 wgcf 失败"
    chmod +x "${INSTALL_DIR}/wgcf"
    info "wgcf 安装完成"
}

# 下载 wireproxy
install_wireproxy() {
    if command -v wireproxy &>/dev/null; then
        info "wireproxy 已安装，跳过"
        return
    fi
    info "获取 wireproxy 最新版本..."
    local ver=$(curl -fsSL "https://api.github.com/repos/pufferffish/wireproxy/releases/latest" | grep '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/')
    [ -z "$ver" ] && error "获取 wireproxy 版本失败"
    info "wireproxy 最新版本: ${ver}"
    local url="https://github.com/pufferffish/wireproxy/releases/download/v${ver}/wireproxy_linux_${ARCH}.tar.gz"
    info "下载 wireproxy..."
    local tmp=$(mktemp -d)
    curl -fSL "$url" -o "${tmp}/wireproxy.tar.gz" || error "下载 wireproxy 失败"
    tar xzf "${tmp}/wireproxy.tar.gz" -C "${tmp}"
    find "${tmp}" -name "wireproxy" -type f -exec mv {} "${INSTALL_DIR}/wireproxy" \;
    chmod +x "${INSTALL_DIR}/wireproxy"
    rm -rf "${tmp}"
    info "wireproxy 安装完成"
}

# 注册 WARP 账号并生成配置
generate_warp_config() {
    mkdir -p "${CONFIG_DIR}"
    cd "${CONFIG_DIR}"

    if [ -f "wgcf-account.toml" ] && [ -f "wgcf-profile.conf" ]; then
        info "WARP 配置已存在，跳过注册"
        return
    fi

    info "注册 WARP 账号..."
    wgcf register --accept-tos || error "注册失败"
    info "生成 WireGuard 配置..."
    wgcf generate || error "生成配置失败"
    info "WARP 配置生成完成"
}

# 解析 wgcf 配置，生成 wireproxy 配置
generate_wireproxy_config() {
    local wg_conf="${CONFIG_DIR}/wgcf-profile.conf"
    [ -f "$wg_conf" ] || error "找不到 ${wg_conf}"

    local private_key=$(grep -oP 'PrivateKey\s*=\s*\K.+' "$wg_conf")
    local address4=$(grep -oP 'Address\s*=\s*\K[0-9./]+' "$wg_conf" | head -1)
    local address6=$(grep -oP 'Address\s*=\s*\K[0-9a-f:./]+' "$wg_conf" | tail -1)
    local public_key=$(grep -oP 'PublicKey\s*=\s*\K.+' "$wg_conf")
    local endpoint=$(grep -oP 'Endpoint\s*=\s*\K.+' "$wg_conf")

    info "生成 wireproxy 配置..."
    cat > "${WIREPROXY_CONF}" <<EOF
[Interface]
PrivateKey = ${private_key}
Address = ${address4}
Address = ${address6}
DNS = 1.1.1.1
MTU = 1280

[Peer]
PublicKey = ${public_key}
Endpoint = ${endpoint}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25

[Socks5]
BindAddress = 127.0.0.1:${SOCKS_PORT}

[http]
BindAddress = 127.0.0.1:${HTTP_PORT}
EOF
    info "wireproxy 配置写入 ${WIREPROXY_CONF}"
}

# 创建 systemd 服务（如果有 systemd）
setup_systemd() {
    if ! command -v systemctl &>/dev/null; then
        warn "未检测到 systemd，跳过服务配置"
        return
    fi

    info "创建 systemd 服务..."
    cat > /etc/systemd/system/wireproxy.service <<EOF
[Unit]
Description=wireproxy - WireGuard userspace SOCKS5/HTTP proxy
After=network.target

[Service]
Type=simple
ExecStart=${INSTALL_DIR}/wireproxy -c ${WIREPROXY_CONF}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable wireproxy
    systemctl restart wireproxy
    info "wireproxy 服务已启动并设为开机自启"
}

# 没有 systemd 时后台启动
start_background() {
    if command -v systemctl &>/dev/null; then
        return
    fi
    info "后台启动 wireproxy..."
    nohup wireproxy -c "${WIREPROXY_CONF}" > /var/log/wireproxy.log 2>&1 &
    echo $! > /var/run/wireproxy.pid
    info "wireproxy 已后台运行，PID: $(cat /var/run/wireproxy.pid)"
    info "日志: /var/log/wireproxy.log"
}

# 验证
verify() {
    info "等待服务启动..."
    sleep 3

    info "测试 SOCKS5 代理 (127.0.0.1:${SOCKS_PORT})..."
    local result=$(curl -s --max-time 10 --socks5 "127.0.0.1:${SOCKS_PORT}" https://cloudflare.com/cdn-cgi/trace 2>/dev/null)

    if echo "$result" | grep -q "warp=on"; then
        echo ""
        echo -e "${GREEN}========================================${NC}"
        echo -e "${GREEN}  WARP wireproxy 安装成功!${NC}"
        echo -e "${GREEN}========================================${NC}"
        echo ""
        echo -e "  SOCKS5 代理: ${GREEN}127.0.0.1:${SOCKS_PORT}${NC}"
        echo -e "  HTTP  代理: ${GREEN}127.0.0.1:${HTTP_PORT}${NC}"
        echo ""
        echo "  使用示例:"
        echo "    curl --socks5 127.0.0.1:${SOCKS_PORT} https://ip.gs"
        echo "    curl -x http://127.0.0.1:${HTTP_PORT} https://ip.gs"
        echo "    export https_proxy=http://127.0.0.1:${HTTP_PORT}"
        echo ""
    else
        warn "代理已启动但 WARP 验证未通过，请检查日志"
        echo "手动测试: curl --socks5 127.0.0.1:${SOCKS_PORT} https://cloudflare.com/cdn-cgi/trace"
    fi
}

# 卸载
uninstall() {
    info "卸载 wireproxy..."
    if command -v systemctl &>/dev/null; then
        systemctl stop wireproxy 2>/dev/null || true
        systemctl disable wireproxy 2>/dev/null || true
        rm -f /etc/systemd/system/wireproxy.service
        systemctl daemon-reload
    else
        [ -f /var/run/wireproxy.pid ] && kill "$(cat /var/run/wireproxy.pid)" 2>/dev/null || true
        rm -f /var/run/wireproxy.pid
    fi
    rm -f "${INSTALL_DIR}/wgcf" "${INSTALL_DIR}/wireproxy"
    rm -rf "${CONFIG_DIR}"
    info "卸载完成"
}

# 主流程
main() {
    case "${1:-install}" in
        uninstall|remove)
            uninstall
            exit 0
            ;;
        install|"")
            ;;
        *)
            echo "用法: $0 [install|uninstall]"
            exit 1
            ;;
    esac

    detect_arch
    install_wgcf
    install_wireproxy
    generate_warp_config
    generate_wireproxy_config
    setup_systemd
    start_background
    verify
}

main "$@"
