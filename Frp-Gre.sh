ح}
#!/bin/bash

# ==========================================
#      FRP/GRE TUNNEL MANAGER (Multi-Peer)
#      Personalized Build
# ==========================================

# --- GRETAP Configuration ---
BR_IF="br-l2"
MTU_VAL="1400"
MSS_VAL="1360"
HUB_CONFIG="/etc/l2tunnel/hub.conf"
PEER_DIR="/etc/l2tunnel/peers"
FOREIGN_CONFIG="/etc/l2tunnel/foreign.conf"
GRE_SERVICE="/etc/systemd/system/l2tunnel.service"

require_root() {
    [[ $EUID -ne 0 ]] && { echo "❌ Error: Run as root"; exit 1; }
}

# --- Shared Optimization ---
smart_optimize() {
    echo "🔍 Analyzing and Optimizing System..."
    modprobe nf_conntrack 2>/dev/null || true
    modprobe ip_gre 2>/dev/null || true
    modprobe gretap 2>/dev/null || true

    if [ -f /proc/sys/net/netfilter/nf_conntrack_max ]; then
        local MEM_TOTAL=$(free -m | awk '/^Mem:/{print $2}')
        if [ "$MEM_TOTAL" -gt 512 ]; then
            sysctl -w net.netfilter.nf_conntrack_max=131072 >/dev/null
            sysctl -w net.netfilter.nf_conntrack_buckets=32768 >/dev/null
            sysctl -w net.netfilter.nf_conntrack_tcp_timeout_established=300 >/dev/null
            sysctl -w net.netfilter.nf_conntrack_tcp_timeout_time_wait=30 >/dev/null
            sysctl -w net.netfilter.nf_conntrack_tcp_timeout_close_wait=30 >/dev/null
        fi
    fi
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
    sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
}

pub_if() { ip route get 1.1.1.1 | awk '{print $5; exit}'; }

ensure_mss_rule() {
    iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss $MSS_VAL 2>/dev/null \
      || iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss $MSS_VAL
}

# ==========================================
# PART 1: GRETAP L2 LOGIC (MULTI-PEER)
# ==========================================

cleanup_gretap_all() {
    echo "🧹 Removing ALL GRETAP tunnels and peers..."
    systemctl disable l2tunnel --now 2>/dev/null
    iptables -t nat -F 2>/dev/null; iptables -t mangle -F 2>/dev/null
    for ifc in $(ip -o link show type gretap 2>/dev/null | awk -F': ' '{print $2}'); do
        ip link del "$ifc" 2>/dev/null
    done
    ip link del $BR_IF 2>/dev/null
    rm -rf $PEER_DIR $HUB_CONFIG $FOREIGN_CONFIG $GRE_SERVICE
    echo "✅ Done."
}

# --- IRAN HUB: create the shared bridge once ---
setup_iran_hub() {
    read -p "Bridge IP for hub [default 10.10.10.1]: " BRIDGE_IP
    BRIDGE_IP=${BRIDGE_IP:-10.10.10.1}
    mkdir -p $PEER_DIR
    ip link show $BR_IF &>/dev/null || ip link add $BR_IF type bridge
    ip addr add $BRIDGE_IP/24 dev $BR_IF 2>/dev/null || true
    ip link set $BR_IF mtu $MTU_VAL up
    echo "BRIDGE_IP=$BRIDGE_IP" > $HUB_CONFIG
    smart_optimize
    echo "✅ Hub bridge $BR_IF ready with IP $BRIDGE_IP"
}

# --- IRAN: add one foreign peer to the hub ---
add_iran_peer() {
    [[ ! -f $HUB_CONFIG ]] && { echo "⚠️  Setup the IRAN hub first (option 1)."; return; }
    source $HUB_CONFIG
    read -p "Peer short name (e.g. de1, fr2 - letters/numbers only): " PNAME
    PNAME=$(echo "$PNAME" | tr -cd 'a-zA-Z0-9')
    [[ -z "$PNAME" ]] && { echo "Invalid name."; return; }
    local IFNAME="gt-${PNAME}"
    read -p "Foreign server public IP: " FOREIGN_IP
    read -p "Tunnel IP for this peer (e.g. 10.10.10.2, must be unique): " PEER_TUN_IP
    read -p "Ports to forward to this peer (e.g. 443,9010): " PORTS

    local PUB_IF=$(pub_if)
    ip link del "$IFNAME" 2>/dev/null
    if ! ip link add $IFNAME type gretap remote $FOREIGN_IP dev $PUB_IF; then
        echo "❌ Failed to create tunnel interface $IFNAME. Aborting."
        return 1
    fi
    ip link set $IFNAME master $BR_IF
    ip link set $IFNAME mtu $MTU_VAL up

    ensure_mss_rule
    for p in $(echo "$PORTS" | tr ',' ' '); do
        p=$(echo $p | xargs); [[ -z "$p" ]] && continue
        iptables -t nat -A PREROUTING -p tcp --dport $p -j DNAT --to-destination $PEER_TUN_IP
        iptables -t nat -A PREROUTING -p udp --dport $p -j DNAT --to-destination $PEER_TUN_IP
    done
    iptables -t nat -C POSTROUTING -o $BR_IF -j MASQUERADE 2>/dev/null \
      || iptables -t nat -A POSTROUTING -o $BR_IF -j MASQUERADE

    mkdir -p $PEER_DIR
    cat > $PEER_DIR/$PNAME.conf <<EOF
IFNAME=$IFNAME
FOREIGN_IP=$FOREIGN_IP
PEER_TUN_IP=$PEER_TUN_IP
PORTS='$PORTS'
EOF
    echo "✅ Peer '$PNAME' added: $FOREIGN_IP <-> $PEER_TUN_IP, ports: $PORTS"
}

list_iran_peers() {
    [[ ! -d $PEER_DIR ]] && { echo "No peers configured."; return; }
    echo "-- Configured peers --"
    for f in $PEER_DIR/*.conf; do
        [[ -e "$f" ]] || continue
        source "$f"
        echo "  $(basename "$f" .conf): $FOREIGN_IP -> $PEER_TUN_IP (ports: $PORTS)"
    done
}

remove_iran_peer() {
    list_iran_peers
    read -p "Peer name to remove: " PNAME
    local f="$PEER_DIR/$PNAME.conf"
    [[ ! -f "$f" ]] && { echo "Not found."; return; }
    source "$f"
    ip link del "$IFNAME" 2>/dev/null
    for p in $(echo "$PORTS" | tr ',' ' '); do
        p=$(echo $p | xargs); [[ -z "$p" ]] && continue
        iptables -t nat -D PREROUTING -p tcp --dport $p -j DNAT --to-destination $PEER_TUN_IP 2>/dev/null
        iptables -t nat -D PREROUTING -p udp --dport $p -j DNAT --to-destination $PEER_TUN_IP 2>/dev/null
    done
    rm -f "$f"
    echo "✅ Peer '$PNAME' removed."
}

enable_iran_autostart() {
    cat <<EOF > $GRE_SERVICE
[Unit]
Description=L2Tunnel Multi-Peer Hub Service
After=network.target
[Service]
Type=oneshot
ExecStart=$(readlink -f "$0") --start-iran-hub
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable l2tunnel
    echo "✅ Autostart enabled."
}

start_iran_hub_on_boot() {
    [[ ! -f $HUB_CONFIG ]] && exit 0
    source $HUB_CONFIG
    smart_optimize
    ip link show $BR_IF &>/dev/null || ip link add $BR_IF type bridge
    ip addr add $BRIDGE_IP/24 dev $BR_IF 2>/dev/null || true
    ip link set $BR_IF mtu $MTU_VAL up
    ensure_mss_rule
    iptables -t nat -C POSTROUTING -o $BR_IF -j MASQUERADE 2>/dev/null \
      || iptables -t nat -A POSTROUTING -o $BR_IF -j MASQUERADE
    local PUB_IF=$(pub_if)
    for f in $PEER_DIR/*.conf; do
        [[ -e "$f" ]] || continue
        source "$f"
        ip link del "$IFNAME" 2>/dev/null
        ip link add $IFNAME type gretap remote $FOREIGN_IP dev $PUB_IF
        ip link set $IFNAME master $BR_IF
        ip link set $IFNAME mtu $MTU_VAL up
        for p in $(echo "$PORTS" | tr ',' ' '); do
            p=$(echo $p | xargs); [[ -z "$p" ]] && continue
            iptables -t nat -A PREROUTING -p tcp --dport $p -j DNAT --to-destination $PEER_TUN_IP
            iptables -t nat -A PREROUTING -p udp --dport $p -j DNAT --to-destination $PEER_TUN_IP
        done
    done
}

# --- FOREIGN: connect this server to the Iran hub ---
setup_foreign_peer() {
    read -p "Iran server public IP: " IRAN_IP
    read -p "This tunnel IP (must be unique, e.g. 10.10.10.2): " MY_TUN_IP
    local PUB_IF=$(pub_if)
    ip link del gt-l2 2>/dev/null
    ip link show $BR_IF &>/dev/null && { ip link del $BR_IF 2>/dev/null; }
    if ! ip link add gt-l2 type gretap remote $IRAN_IP dev $PUB_IF; then
        echo "❌ Failed to create tunnel interface. Aborting."
        return 1
    fi
    ip link add $BR_IF type bridge
    ip link set gt-l2 master $BR_IF
    ip addr add $MY_TUN_IP/24 dev $BR_IF
    ip link set gt-l2 mtu $MTU_VAL up
    ip link set $BR_IF mtu $MTU_VAL up
    ensure_mss_rule
    iptables -t nat -C POSTROUTING -o $PUB_IF -j MASQUERADE 2>/dev/null \
      || iptables -t nat -A POSTROUTING -o $PUB_IF -j MASQUERADE
    mkdir -p /etc/l2tunnel
    cat > $FOREIGN_CONFIG <<EOF
IRAN_IP=$IRAN_IP
MY_TUN_IP=$MY_TUN_IP
EOF
    cat <<EOF > $GRE_SERVICE
[Unit]
Description=L2Tunnel Foreign Peer Service
After=network.target
[Service]
Type=oneshot
ExecStart=$(readlink -f "$0") --start-foreign
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable l2tunnel
    echo "✅ Connected to Iran hub at $IRAN_IP as $MY_TUN_IP"
}

start_foreign_on_boot() {
    [[ ! -f $FOREIGN_CONFIG ]] && exit 0
    source $FOREIGN_CONFIG
    smart_optimize
    local PUB_IF=$(pub_if)
    ip link del gt-l2 2>/dev/null
    ip link add gt-l2 type gretap remote $IRAN_IP dev $PUB_IF
    ip link add $BR_IF type bridge 2>/dev/null
    ip link set gt-l2 master $BR_IF
    ip addr add $MY_TUN_IP/24 dev $BR_IF 2>/dev/null
    ip link set gt-l2 mtu $MTU_VAL up
    ip link set $BR_IF mtu $MTU_VAL up
    ensure_mss_rule
    iptables -t nat -C POSTROUTING -o $PUB_IF -j MASQUERADE 2>/dev/null \
      || iptables -t nat -A POSTROUTING -o $PUB_IF -j MASQUERADE
}

run_gretap_menu() {
    while true; do
        clear
        echo "🔵 GRETAP L2 TUNNEL SECTION (Multi-Peer)"
        echo "-----------------------------------------"
        echo "1) [IRAN] Setup Hub Bridge (do this once)"
        echo "2) [IRAN] Add a Foreign Peer"
        echo "3) [IRAN] List Peers"
        echo "4) [IRAN] Remove a Peer"
        echo "5) [IRAN] Enable Autostart on Boot"
        echo "6) [FOREIGN] Connect this server to Iran hub"
        echo "7) Remove EVERYTHING (this server)"
        echo "8) Back to Main Menu"
        read -p "Selection: " gchoice
        case $gchoice in
            1) setup_iran_hub; read -p "Press Enter..." ;;
            2) add_iran_peer; read -p "Press Enter..." ;;
            3) list_iran_peers; read -p "Press Enter..." ;;
            4) remove_iran_peer; read -p "Press Enter..." ;;
            5) enable_iran_autostart; read -p "Press Enter..." ;;
            6) smart_optimize; setup_foreign_peer; read -p "Press Enter..." ;;
            7) cleanup_gretap_all; read -p "Press Enter..." ;;
            8) break ;;
        esac
    done
}

# ==========================================
# PART 2: FRP REVERSE LOGIC (multi-client safe)
# ==========================================

cleanup_frp() {
    echo "🧹 Removing FRP..."
    systemctl stop frps@server-3090.service 2>/dev/null || true
    for svc in $(systemctl list-units --all --plain --no-legend 'frpc@*' 2>/dev/null | awk '{print $1}'); do
        systemctl stop "$svc" 2>/dev/null
        systemctl disable "$svc" 2>/dev/null
    done
    systemctl disable frps@server-3090.service 2>/dev/null || true
    rm -f /etc/systemd/system/frps@.service /etc/systemd/system/frpc@.service
    rm -rf /root/frp; rm -f /usr/local/bin/frps /usr/local/bin/frpc
    (crontab -l 2>/dev/null | grep -v 'pkill -10') | crontab -
    echo "✅ FRP Cleaned."
}

install_frp_server() {
    echo "=== Installing FRP Server (Iran) — accepts many clients ==="
    curl -L -o /usr/local/bin/frps http://81.12.32.210/downloads/frps
    chmod +x /usr/local/bin/frps
    mkdir -p /root/frp/server
    cat > /root/frp/server/server-3090.toml <<'EOF'
bindAddr = "::"
bindPort = 3090
transport.heartbeatTimeout = 90
transport.maxPoolCount = 65535
transport.tcpMux = false
auth.method = "token"
auth.token = "tun100"
EOF
    cat <<EOF > /etc/systemd/system/frps@.service
[Unit]
Description=FRP Server Service (%i)
After=network.target
[Service]
ExecStart=/usr/local/bin/frps -c /root/frp/server/%i.toml
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable frps@server-3090.service --now
    (crontab -l 2>/dev/null | grep -v 'pkill -10' ; echo '0 */3 * * * pkill -10 -x frpc; pkill -10 -x frps') | crontab -
    echo "✅ One frps instance can accept unlimited frpc clients — just run 'Install FRP Client' on each foreign server with a unique name."
}

install_frp_client() {
    echo "=== Installing FRP Client (Foreign) ==="
    curl -L -o /usr/local/bin/frpc https://raw.githubusercontent.com/lostsoul6/frp-file/refs/heads/main/frpc
    chmod +x /usr/local/bin/frpc
    mkdir -p /root/frp/client
    read -p "Unique name for THIS client (e.g. de1, fr2): " CNAME
    CNAME=$(echo "$CNAME" | tr -cd 'a-zA-Z0-9')
    [[ -z "$CNAME" ]] && CNAME="client$RANDOM"
    read -p "Enter Iran server address: " server_addr
    read -p "Enter ports (e.g. 8080,9000-9010): " ports
    ports=${ports:-8080}
    cat > /root/frp/client/${CNAME}.toml <<EOF
serverAddr = "$server_addr"
serverPort = 3090
loginFailExit = false
auth.method = "token"
auth.token = "tun100"
transport.protocol = "tcp"
transport.tcpMux = false
transport.poolCount = 20
{{- range \$_, \$v := parseNumberRangePair "$ports" "$ports" }}
[[proxies]]
name = "${CNAME}-tcp-{{ \$v.First }}"
type = "tcp"
localIP = "127.0.0.1"
localPort = {{ \$v.First }}
remotePort = {{ \$v.Second }}
{{- end }}
EOF
    cat <<EOF > /etc/systemd/system/frpc@.service
[Unit]
Description=FRP Client Service (%i)
After=network.target
[Service]
ExecStart=/usr/local/bin/frpc -c /root/frp/client/%i.toml
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable frpc@${CNAME}.service --now
    (crontab -l 2>/dev/null | grep -v 'pkill -10' ; echo '0 */3 * * * pkill -10 -x frpc; pkill -10 -x frps') | crontab -
    echo "✅ Client '$CNAME' connected. Remember: each foreign server needs a DIFFERENT remotePort or a unique name to avoid clashes."
}

run_frp_menu() {
    while true; do
        clear
        echo "🟠 FRP REVERSE TUNNEL SECTION (Multi-Client)"
        echo "-----------------------------------------"
        echo "1) Install FRP Server (Iran, once)"
        echo "2) Install FRP Client (run on EACH foreign server)"
        echo "3) Remove FRP ONLY"
        echo "4) Back to Main Menu"
        read -p "Selection: " fchoice
        case $fchoice in
            1) smart_optimize; install_frp_server; read -p "Press Enter..." ;;
            2) smart_optimize; install_frp_client; read -p "Press Enter..." ;;
            3) cleanup_frp; read -p "Press Enter..." ;;
            4) break ;;
        esac
    done
}

# --- Service Autostart hooks ---
if [[ "$1" == "--start-iran-hub" ]]; then
    start_iran_hub_on_boot
    exit 0
fi
if [[ "$1" == "--start-foreign" ]]; then
    start_foreign_on_boot
    exit 0
fi

# ==========================================
# MAIN ROUTER
# ==========================================

require_root
while true; do
    clear
    echo "=================================="
    echo "   FRP / GRE TUNNEL MANAGER (Multi)"
    echo "=================================="
    echo "1) GRETAP L2 (Bridge Mode, Multi-Peer)"
    echo "2) FRP (Reverse TCP Mode, Multi-Client)"
    echo "3) Exit"
    echo "=================================="
    read -p "Select Tunnel Type: " main_choice
    case $main_choice in
        1) run_gretap_menu ;;
        2) run_frp_menu ;;
        3) exit 0 ;;
        *) echo "Invalid choice." ; sleep 1 ;;
    esac
done
