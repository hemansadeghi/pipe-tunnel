#!/bin/bash
set -o pipefail

# ==============================================================================
# Project: Pipe Tunnel (Offline Edition v10.0)
# Description: Encrypted Tunneling for restricted servers (Iran <-> Kharej)
# ==============================================================================

# --- Auto-Install Shortcut ---
install_shortcut() {
    local BIN_PATH="/usr/local/bin/wormhole"
    local REPO_URL="http://178.239.144.62:8080/install-wormhole.sh"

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
readonly MIRROR_URL="http://178.239.144.62:8080/gost.gz"
readonly GITHUB_URL="https://github.com/ginuerzh/gost/releases/download/v2.11.5/gost-linux-amd64-2.11.5.gz"

# --- Protocol Definitions ---
declare -Ar PROTO_SCHEMES=(
    ["kcp-fec"]="relay+kcp|mode=manual&resend=0&nc=1&dshard=10&pshard=3&mtu=1400&sndwnd=2048&rcvwnd=2048&nodelay=1&interval=10&keepalive=true"
    ["kcp-classic"]="relay+kcp|mode=fast2&resend=2&interval=10&mtu=1400&sndwnd=2048&rcvwnd=2048&nodelay=1&nc=1&keepalive=true"
    ["quic"]="relay+quic|keepalive=true&timeout=30s&sndwnd=8192&rcvwnd=8192&mtu=1400&congestion_control=true&maxStreams=100"
    ["mw"]="relay+mw|keepalive=true&ping=30&mbind=true"
    ["grpc"]="relay+grpc|keepalive=true&ping=30"
)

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
    local deps=("wget" "curl" "cron")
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

    mkdir -p "${LOG_DIR}"
}

# --- GOST Downloader (Multi-source) ---
install_gost() {
    if [[ -f "${INSTALL_PATH}" ]]; then
        log_info "GOST already installed at ${INSTALL_PATH}"
        return
    fi

    header "GOST CORE INSTALLATION"
    local attempts=3
    local attempt=1
    local sources=("${MIRROR_URL}" "${GITHUB_URL}")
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

        log_warn "Download failed. Retrying..."
        rm -f /tmp/gost.gz
        ((attempt++))
        sleep 2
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
# 4. PROTOCOL SELECTION
# ==============================================================================

select_protocol_menu() {
    header "PROTOCOL SELECTION"
    echo -e " ${GREEN}${BOLD} 1)${NC}  KCP-FEC        ${DIM}(UDP - Best Reliability)${NC}"
    echo -e " ${GREEN}${BOLD} 2)${NC}  KCP-Classic    ${DIM}(UDP - Max Speed)${NC}"
    echo -e " ${GREEN}${BOLD} 3)${NC}  QUIC           ${DIM}(UDP - Video/Stream)${NC}"
    echo -e " ${GREEN}${BOLD} 4)${NC}  WS-MW          ${DIM}(TCP - Stealth)${NC}"
    echo -e " ${GREEN}${BOLD} 5)${NC}  gRPC           ${DIM}(TCP - Anti-Filter)${NC}"
    echo

    local choice
    read -p " ${ICON_ARROW} Select protocol [1-5]: " choice </dev/tty

    case "${choice}" in
        1) echo "kcp-fec" ;;
        2) echo "kcp-classic" ;;
        3) echo "quic" ;;
        4) echo "mw" ;;
        5) echo "grpc" ;;
        *) echo "kcp-fec" ;;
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
        read -p " ${ICON_ARROW} Tunnel Port (e.g., 9000): " TUNNEL_PORT </dev/tty
        TUNNEL_PORT="${TUNNEL_PORT:-9000}"
        if ! validate_port "${TUNNEL_PORT}"; then
            log_error "Invalid port number (1-65535)."
            TUNNEL_PORT=""
        fi
    done

    # --- Forward Ports ---
    local FWD_PORTS=""
    while [[ -z "${FWD_PORTS}" ]]; do
        read -p " ${ICON_ARROW} Ports to forward (e.g., 80,443,2082): " FWD_PORTS </dev/tty
        if ! validate_port_list "${FWD_PORTS}"; then
            log_error "Invalid port list. Use comma-separated numbers (1-65535)."
            FWD_PORTS=""
        fi
    done

    # --- Protocol ---
    local PROTO
    PROTO=$(select_protocol_menu)
    local PROTO_DATA="${PROTO_SCHEMES[${PROTO}]}"
    local SCHEME="${PROTO_DATA%%|*}"
    local ARGS="${PROTO_DATA#*|}"
    local SERVICE_NAME="gost-client-${PROTO}-${TUNNEL_PORT}"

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
    local GOST_ARGS="-D -L ${SCHEME}://${REMOTE_IP}:${TUNNEL_PORT}?${ARGS}"

    # --- Create systemd service ---
    cat > "${SYSTEMD_DIR}/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=GOST Client (${PROTO} → ${REMOTE_IP}:${TUNNEL_PORT})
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
        read -p " ${ICON_ARROW} Tunnel Port to listen on (e.g., 9000): " TUNNEL_PORT </dev/tty
        TUNNEL_PORT="${TUNNEL_PORT:-9000}"
        if ! validate_port "${TUNNEL_PORT}"; then
            log_error "Invalid port number (1-65535)."
            TUNNEL_PORT=""
        fi
    done

    # --- Protocol ---
    local PROTO
    PROTO=$(select_protocol_menu)
    local PROTO_DATA="${PROTO_SCHEMES[${PROTO}]}"
    local SCHEME="${PROTO_DATA%%|*}"
    local ARGS="${PROTO_DATA#*|}"
    local SERVICE_NAME="gost-server-${PROTO}-${TUNNEL_PORT}"

    open_firewall_ports "${TUNNEL_PORT}"

    # --- Build GOST command ---
    local GOST_ARGS="-D -L ${SCHEME}://:${TUNNEL_PORT}?${ARGS}"

    # --- Create systemd service ---
    cat > "${SYSTEMD_DIR}/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=GOST Server (${PROTO} : ${TUNNEL_PORT})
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

    log_success "Server started on port ${BOLD}${TUNNEL_PORT}${NC}"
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
    echo -e " ${BOLD}${CYAN}║${NC}        ${WHITE}Pipe Tunnel ${DIM}(Offline)${NC}              ${CYAN}║${NC}"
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
