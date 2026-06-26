#!/bin/bash
set -o pipefail

# ==============================================================================
# Project: Pipe Tunnel (Phantom Edition v12.0)
# Description: Encrypted Tunneling with Native MWS Anti-DPI
# ==============================================================================

# --- Auto-Install Shortcut ---
install_shortcut() {
    local BIN_PATH="/usr/local/bin/wormhole"
    local REPO_URL="https://raw.githubusercontent.com/isajad7/Gost-Wormhole/main/install.sh"

    if [[ ! -f "$BIN_PATH" ]]; then
        if command -v curl &>/dev/null; then
            curl -fsSL "$REPO_URL" -o "$BIN_PATH" && chmod +x "$BIN_PATH"
        elif command -v wget &>/dev/null; then
            wget -q "$REPO_URL" -O "$BIN_PATH" && chmod +x "$BIN_PATH"
        fi
    fi
}
install_shortcut

# ==============================================================================
# 1. CONFIGURATION
# ==============================================================================

readonly INSTALL_PATH="/usr/local/bin/gost"
readonly WATCHDOG_PATH="/usr/local/bin/gost_watchdog"
readonly SYSTEMD_DIR="/etc/systemd/system"
readonly LOG_DIR="/var/log/gost"
readonly TLS_DIR="/etc/gost/tls"
readonly GITHUB_URL="https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz"
readonly MIRROR_URL="http://178.239.144.62:8080/gost.gz"

# --- Colors ---
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly MAGENTA='\033[0;35m'
readonly CYAN='\033[0;36m'
readonly WHITE='\033[1;37m'
readonly DIM='\033[2m'
readonly BOLD='\033[1m'
readonly NC='\033[0m'

# --- Icons ---
readonly ICON_OK="${GREEN}✔${NC}"
readonly ICON_FAIL="${RED}✘${NC}"
readonly ICON_WARN="${YELLOW}⚠${NC}"
readonly ICON_INFO="${BLUE}ℹ${NC}"
readonly ICON_ARROW="${CYAN}▸${NC}"
readonly ICON_LINE="${DIM}──────────────────────────────────────────────${NC}"

# ==============================================================================
# 2. UTILITY FUNCTIONS
# ==============================================================================

log_info()   { echo -e " ${ICON_INFO}  ${BLUE}${1}${NC}"; }
log_success(){ echo -e " ${ICON_OK}   ${GREEN}${1}${NC}"; }
log_warn()   { echo -e " ${ICON_WARN}  ${YELLOW}${1}${NC}"; }
log_error()  { echo -e " ${ICON_FAIL}  ${RED}${1}${NC}"; }

header() {
    local title="${1:-}"
    echo
    echo -e " ${ICON_LINE}"
    echo -e " ${BOLD}${CYAN}${title}${NC}"
    echo -e " ${ICON_LINE}"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root!"
        echo -e " ${YELLOW}▸${NC} Try: ${WHITE}sudo -i${NC} or ${WHITE}su -${NC}"
        exit 1
    fi
}

validate_ip() {
    local ip="${1}"
    if [[ -z "${ip}" ]]; then return 1; fi
    local segments
    IFS='.' read -ra segments <<< "${ip}"
    if [[ ${#segments[@]} -ne 4 ]]; then return 1; fi
    for seg in "${segments[@]}"; do
        if [[ ! "${seg}" =~ ^[0-9]+$ ]] || [[ "${seg}" -lt 0 ]] || [[ "${seg}" -gt 255 ]]; then
            return 1
        fi
    done
    return 0
}

validate_port() {
    local port="${1}"
    [[ "${port}" =~ ^[0-9]+$ ]] && [[ "${port}" -ge 1 ]] && [[ "${port}" -le 65535 ]]
}

validate_port_list() {
    local ports="${1}"
    local p
    IFS=',' read -ra plist <<< "${ports}"
    for p in "${plist[@]}"; do
        p="$(echo "${p}" | xargs)"
        if ! validate_port "${p}"; then
            return 1
        fi
    done
    return 0
}

confirm_action() {
    local prompt="${1:-Continue?}"
    local resp
    read -p " ${ICON_ARROW} ${prompt} [y/N]: " resp </dev/tty
    [[ "${resp}" =~ ^[Yy]$ ]]
}

open_firewall_ports() {
    local port="${1}"
    validate_port "${port}" || return

    if command -v ufw &>/dev/null; then
        ufw allow "${port}"/tcp &>/dev/null
        ufw allow "${port}"/udp &>/dev/null
    fi

    if command -v iptables &>/dev/null; then
        iptables -C INPUT -p tcp --dport "${port}" -j ACCEPT &>/dev/null || \
            iptables -I INPUT -p tcp --dport "${port}" -j ACCEPT
        iptables -C INPUT -p udp --dport "${port}" -j ACCEPT &>/dev/null || \
            iptables -I INPUT -p udp --dport "${port}" -j ACCEPT

        if command -v netfilter-persistent &>/dev/null; then
            netfilter-persistent save &>/dev/null
        elif command -v service iptables &>/dev/null; then
            service iptables save &>/dev/null
        fi
    fi

    log_success "Firewall port ${YELLOW}${port}${GREEN} opened (TCP+UDP)"
}

install_dependencies() {
    local deps=("wget" "curl" "cron" "openssl")
    local missing=()
    local d

    for d in "${deps[@]}"; do
        if ! command -v "${d}" &>/dev/null; then
            missing+=("${d}")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_info "Installing missing dependencies: ${YELLOW}${missing[*]}${NC}"
        apt-get update -q &>/dev/null
        apt-get install -y "${missing[@]}" -q &>/dev/null
    fi

    mkdir -p "${LOG_DIR}" "${TLS_DIR}"
}

# --- Smart GOST Downloader ---
install_gost() {
    if [[ -f "${INSTALL_PATH}" ]]; then
        log_info "GOST already installed at ${INSTALL_PATH}"
        return
    fi

    header "GOST CORE INSTALLATION"
    local attempts=5
    local attempt=1
    local sources=("${GITHUB_URL}" "${MIRROR_URL}")
    local downloaded=false

    while [[ ${attempt} -le ${attempts} ]]; do
        local timeout=$((attempt * 5))
        log_info "Downloading GOST (attempt ${attempt}/${attempts})..."

        for src in "${sources[@]}"; do
            if wget -q --timeout="${timeout}" --tries=1 "${src}" -O /tmp/gost.gz 2>/dev/null; then
                if [[ -s "/tmp/gost.gz" ]]; then
                    downloaded=true
                    break 2
                fi
            fi
        done

        log_warn "Download failed. Retrying in ${attempt}s..."
        rm -f /tmp/gost.gz
        ((attempt++))
        sleep "${attempt}"
    done

    if [[ "${downloaded}" == false ]]; then
        log_error "Failed to download GOST from any source after ${attempts} attempts."
        exit 1
    fi

    gzip -d -f /tmp/gost.gz || {
        log_error "Failed to extract GOST archive."
        exit 1
    }

    mv /tmp/gost "${INSTALL_PATH}" || {
        log_error "Failed to move GOST binary."
        exit 1
    }
    chmod +x "${INSTALL_PATH}"

    log_success "GOST ${BOLD}v2.11.5${NC} ${GREEN}installed successfully.${NC}"
}

# ==============================================================================
# 3. WATCHDOG SYSTEM
# ==============================================================================

setup_watchdog_script() {
    if [[ -f "${WATCHDOG_PATH}" ]]; then return; fi

    cat > "${WATCHDOG_PATH}" << 'WDEOL'
#!/bin/bash
SERVICE="${1}"
TARGET_IP="${2}"
LOG_FILE="/var/log/gost_watchdog.log"

log_action() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "${LOG_FILE}"
}

if systemctl is-active --quiet "${SERVICE}"; then
    if ! ping -c 2 -W 3 "${TARGET_IP}" &>/dev/null; then
        log_action "Connection lost. Restarting ${SERVICE}..."
        systemctl restart "${SERVICE}"
        log_action "Service ${SERVICE} restarted."
    fi
else
    log_action "Service ${SERVICE} is dead. Restarting..."
    systemctl restart "${SERVICE}"
    log_action "Service ${SERVICE} restarted."
fi
WDEOL

    chmod +x "${WATCHDOG_PATH}"
    log_success "Watchdog script installed at ${WATCHDOG_PATH}"
}

register_watchdog_cron() {
    local svc="${1}"
    local ip="${2}"

    if crontab -l 2>/dev/null | grep -qF "${svc}"; then
        return
    fi

    (crontab -l 2>/dev/null; echo "*/3 * * * * ${WATCHDOG_PATH} ${svc} ${ip}") | crontab -
    log_info "Watchdog cron registered (every 3 min) for ${CYAN}${svc}${NC}"
}

# ==============================================================================
# 4. ENCRYPTION & PROTOCOL LOGIC
# ==============================================================================

generate_secret() {
    openssl rand -hex 8
}

generate_tls_cert() {
    if [[ -f "${TLS_DIR}/server.crt" ]]; then return; fi

    log_info "Generating stealth TLS certificate..."
    openssl req -new -newkey rsa:2048 -days 3650 -nodes -x509 \
        -subj "/C=US/ST=CA/L=Los Angeles/O=Speedtest Inc/CN=www.speedtest.net" \
        -keyout "${TLS_DIR}/server.key" \
        -out "${TLS_DIR}/server.crt" 2>/dev/null

    if [[ $? -eq 0 ]]; then
        log_success "TLS certificate generated"
    else
        log_error "Failed to generate TLS certificate"
        return 1
    fi
}

select_protocol_menu() {
    header "PROTOCOL SELECTION"
    echo -e " ${GREEN}${BOLD} 1)${NC}  KCP-Phantom     ${DIM}(UDP - Obfuscated & Encrypted)${NC}"
    echo -e " ${GREEN}${BOLD} 2)${NC}  gRPC-Gun        ${DIM}(TCP - Best for most networks)${NC}"
    echo -e " ${GREEN}${BOLD} 3)${NC}  WS-Secure       ${DIM}(TCP - WebSocket Multiplexed)${NC}"
    echo -e " ${GREEN}${BOLD} 4)${NC}  ${BOLD}MWS-Stealth${NC}    ${DIM}(TCP - Native WSS - Recommended)${NC}"
    echo

    local choice
    read -p " ${ICON_ARROW} Select protocol [1-4]: " choice </dev/tty

    case "${choice}" in
        1) echo "relay+kcp|mode=fast2&crypt=chacha20-ietf-poly1305&mtu=1400&sndwnd=2048&rcvwnd=2048&dshard=10&pshard=3&nodelay=1&resend=2&interval=10&keepalive=true&nc=1" ;;
        2) echo "relay+grpc|keepalive=true&ping=30" ;;
        3) echo "relay+mw|keepalive=true&ping=30&mbind=true" ;;
        4) echo "relay+mws|keepalive=true&ping=30&mbind=true" ;;
        *) echo "relay+kcp|mode=fast2&crypt=chacha20-ietf-poly1305&mtu=1400&sndwnd=2048&rcvwnd=2048&dshard=10&pshard=3&nodelay=1&resend=2&interval=10&keepalive=true&nc=1" ;;
    esac
}

# ==============================================================================
# 5. TUNNEL SETUP
# ==============================================================================

configure_iran() {
    header "IRAN CLIENT SETUP"

    # --- Remote IP ---
    local REMOTE_IP=""
    while [[ -z "${REMOTE_IP}" ]]; do
        read -p " ${ICON_ARROW} Remote Server IP (Kharej): " REMOTE_IP </dev/tty
        if ! validate_ip "${REMOTE_IP}"; then
            log_error "Invalid IP address format."
            REMOTE_IP=""
        fi
    done

    # --- Tunnel Port ---
    local TUNNEL_PORT=""
    while [[ -z "${TUNNEL_PORT}" ]]; do
        read -p " ${ICON_ARROW} Tunnel Port (e.g., 8443): " TUNNEL_PORT </dev/tty
        TUNNEL_PORT="${TUNNEL_PORT:-8443}"
        if ! validate_port "${TUNNEL_PORT}"; then
            log_error "Invalid port number (1-65535)."
            TUNNEL_PORT=""
        fi
    done

    # --- Password ---
    local SEC_KEY=""
    while [[ -z "${SEC_KEY}" ]]; do
        echo -e " ${YELLOW}⚠${NC} Enter the ${BOLD}SAME${NC} password used on Kharej server."
        read -p " ${ICON_ARROW} Tunnel Password: " SEC_KEY </dev/tty
        if [[ -z "${SEC_KEY}" ]]; then
            log_error "Password cannot be empty."
        fi
    done

    # --- Forward Ports ---
    local FWD_PORTS=""
    while [[ -z "${FWD_PORTS}" ]]; do
        read -p " ${ICON_ARROW} Ports to forward (e.g., 443,13867): " FWD_PORTS </dev/tty
        if ! validate_port_list "${FWD_PORTS}"; then
            log_error "Invalid port list. Use comma-separated numbers (1-65535)."
            FWD_PORTS=""
        fi
    done

    # --- Protocol ---
    local PROTO_DATA
    PROTO_DATA=$(select_protocol_menu)
    local SCHEME="${PROTO_DATA%%|*}"
    local ARGS="${PROTO_DATA#*|}"
    local PROTO_NAME="${SCHEME#*+}"
    local SERVICE_NAME="gost-client-${PROTO_NAME}-${TUNNEL_PORT}"

    # --- Build listen args ---
    local LISTEN_ARGS=""
    local FPORT
    IFS=',' read -ra PORTS <<< "${FWD_PORTS}"
    for FPORT in "${PORTS[@]}"; do
        FPORT="$(echo "${FPORT}" | xargs)"
        if [[ -n "${FPORT}" ]]; then
            open_firewall_ports "${FPORT}"
            LISTEN_ARGS+=" -L tcp://:${FPORT}/127.0.0.1:${FPORT} -L udp://:${FPORT}/127.0.0.1:${FPORT}"
        fi
    done

    # --- Build GOST command ---
    local GOST_ARGS
    if [[ "${PROTO_NAME}" == "mws" ]]; then
        GOST_ARGS="-D -F ${SCHEME}://admin:${SEC_KEY}@${REMOTE_IP}:${TUNNEL_PORT}?${ARGS}&secure=false"
    else
        GOST_ARGS="-D -F ${SCHEME}://${REMOTE_IP}:${TUNNEL_PORT}?${ARGS}&key=${SEC_KEY}"
    fi

    # --- Create systemd service ---
    cat > "${SYSTEMD_DIR}/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=GOST Client (${PROTO_NAME} → ${REMOTE_IP}:${TUNNEL_PORT})
After=network.target
Wants=network.target

[Service]
Type=simple
ExecStart=${INSTALL_PATH}${LISTEN_ARGS} ${GOST_ARGS}
Restart=always
RestartSec=3
LimitNOFILE=65536
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}" --now &>/dev/null

    log_success "Tunnel started: ${BOLD}${SERVICE_NAME}${NC}"
    register_watchdog_cron "${SERVICE_NAME}" "${REMOTE_IP}"
}

configure_kharej() {
    header "KHAREJ SERVER SETUP"

    # --- Tunnel Port ---
    local TUNNEL_PORT=""
    while [[ -z "${TUNNEL_PORT}" ]]; do
        read -p " ${ICON_ARROW} Tunnel Port to listen on (e.g., 8443): " TUNNEL_PORT </dev/tty
        TUNNEL_PORT="${TUNNEL_PORT:-8443}"
        if ! validate_port "${TUNNEL_PORT}"; then
            log_error "Invalid port number (1-65535)."
            TUNNEL_PORT=""
        fi
    done

    # --- Generate password ---
    local GEN_PASS
    GEN_PASS="$(generate_secret)"
    echo
    echo -e " ${YELLOW}╔══════════════════════════════════════╗${NC}"
    echo -e " ${YELLOW}║${NC}  ${BOLD}SECRET PASSWORD GENERATED${NC}           ${YELLOW}║${NC}"
    echo -e " ${YELLOW}║${NC}                                      ${YELLOW}║${NC}"
    echo -e " ${YELLOW}║${NC}    ${GREEN}${BOLD}${GEN_PASS}${NC}                      ${YELLOW}║${NC}"
    echo -e " ${YELLOW}║${NC}                                      ${YELLOW}║${NC}"
    echo -e " ${YELLOW}╚══════════════════════════════════════╝${NC}"
    echo

    local CUSTOM_PASS
    read -p " ${ICON_ARROW} Press Enter to use this, or type your own: " CUSTOM_PASS </dev/tty
    if [[ -n "${CUSTOM_PASS}" ]]; then
        GEN_PASS="${CUSTOM_PASS}"
    fi

    # --- Protocol ---
    local PROTO_DATA
    PROTO_DATA=$(select_protocol_menu)
    local SCHEME="${PROTO_DATA%%|*}"
    local ARGS="${PROTO_DATA#*|}"
    local PROTO_NAME="${SCHEME#*+}"
    local SERVICE_NAME="gost-server-${PROTO_NAME}-${TUNNEL_PORT}"

    open_firewall_ports "${TUNNEL_PORT}"

    # --- Build GOST command ---
    local GOST_ARGS
    if [[ "${PROTO_NAME}" == "mws" ]]; then
        generate_tls_cert || return
        GOST_ARGS="-D -L ${SCHEME}://admin:${GEN_PASS}@:${TUNNEL_PORT}?${ARGS}&cert=${TLS_DIR}/server.crt&key=${TLS_DIR}/server.key"
    else
        GOST_ARGS="-D -L ${SCHEME}://:${TUNNEL_PORT}?${ARGS}&key=${GEN_PASS}"
    fi

    # --- Create systemd service ---
    cat > "${SYSTEMD_DIR}/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=GOST Server (${PROTO_NAME} : ${TUNNEL_PORT})
After=network.target
Wants=network.target

[Service]
Type=simple
ExecStart=${INSTALL_PATH} ${GOST_ARGS}
Restart=always
RestartSec=3
LimitNOFILE=65536
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}" --now &>/dev/null

    echo
    log_success "Server started on port ${BOLD}${TUNNEL_PORT}${NC}"
    echo -e " ${ICON_INFO}  Password: ${CYAN}${BOLD}${GEN_PASS}${NC}"
    echo -e " ${ICON_INFO}  Use ${BOLD}SAME${NC} password and protocol on Iran client."
}

# ==============================================================================
# 6. MANAGEMENT FUNCTIONS
# ==============================================================================

get_services() {
    systemctl list-units --type=service --state=running --no-pager --plain 2>/dev/null \
        | grep "gost-" \
        | awk '{print $1}'
}

remove_service() {
    header "DELETE SERVICE"

    local services
    services=($(get_services))

    if [[ ${#services[@]} -eq 0 ]]; then
        log_warn "No active tunnels found."
        read -p " Press Enter to return..." </dev/tty
        return
    fi

    echo -e " ${DIM}Select a service to delete:${NC}"
    echo
    local i=1
    local svc
    for svc in "${services[@]}"; do
        echo -e " ${GREEN}${BOLD}[${i}]${NC}  ${svc}"
        ((i++))
    done
    echo -e " ${YELLOW}[0]${NC}  Cancel"
    echo

    local sel
    read -p " ${ICON_ARROW} Select: " sel </dev/tty

    if [[ ! "${sel}" =~ ^[0-9]+$ ]] || [[ "${sel}" -eq 0 ]]; then
        return
    fi

    local idx=$((sel - 1))
    if [[ "${idx}" -ge 0 && "${idx}" -lt ${#services[@]} ]]; then
        local selected="${services[${idx}]}"
        local unit_file="${SYSTEMD_DIR}/${selected}"

        log_warn "Stopping and removing ${BOLD}${selected}${NC}..."
        systemctl stop "${selected}" &>/dev/null
        systemctl disable "${selected}" &>/dev/null
        rm -f "${unit_file}"
        systemctl daemon-reload

        crontab -l 2>/dev/null | grep -vF "${selected}" | crontab -

        log_success "Service ${BOLD}${selected}${NC} deleted."
        read -p " Press Enter to continue..." </dev/tty
    fi
}

view_live_logs() {
    header "LIVE LOGS"

    local services
    services=($(get_services))

    if [[ ${#services[@]} -eq 0 ]]; then
        log_warn "No active tunnels found."
        read -p " Press Enter to return..." </dev/tty
        return
    fi

    echo -e " ${DIM}Select a service to view logs:${NC}"
    echo
    local i=1
    local svc
    for svc in "${services[@]}"; do
        echo -e " ${GREEN}${BOLD}[${i}]${NC}  ${svc}"
        ((i++))
    done
    echo -e " ${YELLOW}[0]${NC}  Back"
    echo

    local sel
    read -p " ${ICON_ARROW} Select: " sel </dev/tty

    if [[ ! "${sel}" =~ ^[0-9]+$ ]] || [[ "${sel}" -eq 0 ]]; then
        return
    fi

    local idx=$((sel - 1))
    if [[ "${idx}" -ge 0 && "${idx}" -lt ${#services[@]} ]]; then
        local selected="${services[${idx}]}"
        echo
        log_info "Streaming logs for ${CYAN}${selected}${NC} (Ctrl+C to exit)"
        echo -e " ${ICON_LINE}"
        journalctl -u "${selected}" -f -n 20
    fi
}

# ==============================================================================
# 7. MAIN MENU
# ==============================================================================

show_menu() {
    clear
    echo
    echo -e " ${BOLD}${CYAN}╔══════════════════════════════════════════════╗${NC}"
    echo -e " ${BOLD}${CYAN}║${NC}        ${WHITE}Pipe Tunnel ${DIM}v12.0${NC}                ${CYAN}║${NC}"
    echo -e " ${BOLD}${CYAN}║${NC}        ${DIM}Encrypted Tunnel Manager${NC}           ${CYAN}║${NC}"
    echo -e " ${BOLD}${CYAN}╚══════════════════════════════════════════════╝${NC}"
    echo
    echo -e " ${GREEN}${BOLD} 1${NC}   Setup ${WHITE}IRAN${NC} (Client)"
    echo -e " ${GREEN}${BOLD} 2${NC}   Setup ${WHITE}KHAREJ${NC} (Server)"
    echo -e " ${GREEN}${BOLD} 3${NC}   List Active Services"
    echo -e " ${GREEN}${BOLD} 4${NC}   View Live Logs"
    echo -e " ${GREEN}${BOLD} 5${NC}   Delete Service"
    echo -e " ${RED}${BOLD} 0${NC}   Exit"
    echo
    echo -ne " ${ICON_ARROW} Select option "
}

# --- Bootstrap ---
check_root
install_dependencies
install_gost
setup_watchdog_script

# --- Main Loop ---
while true; do
    show_menu
    local opt
    read -r opt </dev/tty

    case "${opt}" in
        1) configure_iran ;;
        2) configure_kharej ;;
        3)
            header "ACTIVE SERVICES"
            local svcs
            svcs=($(get_services))
            if [[ ${#svcs[@]} -eq 0 ]]; then
                log_warn "No active tunnels."
            else
                local s
                for s in "${svcs[@]}"; do
                    echo -e " ${GREEN}▸${NC}  ${s}"
                done
            fi
            read -p " Press Enter to return..." </dev/tty
            ;;
        4) view_live_logs ;;
        5) remove_service ;;
        0)
            echo -e "\n ${GREEN}Goodbye!${NC}"
            exit 0
            ;;
        *)
            log_warn "Invalid option: ${opt}"
            sleep 1
            ;;
    esac
done
