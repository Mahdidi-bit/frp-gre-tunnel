
#!/bin/bash

# Simple GRETAP L2 Tunnel Manager
# Iran / Foreign

GREEN='\033[0;32m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

TUN="gt-l2"
BR="br-l2"
CONF="/etc/gretap-tunnel.conf"

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Run as root!${NC}"
    exit 1
fi

install_deps() {
    apt-get update -qq
    apt-get install -y iproute2
}

setup() {
    local ROLE="$1"

    echo
    echo -e "${CYAN}=== GRETAP L2 TUNNEL ===${NC}"
    echo

    read -rp "Local Public IP: " LOCAL
    read -rp "Remote Public IP: " REMOTE

    if [[ "$ROLE" == "iran" ]]; then
        DEFAULT_IP="10.10.10.2/30"
    else
        DEFAULT_IP="10.10.10.1/30"
    fi

    read -rp "Bridge IP [$DEFAULT_IP]: " BRIP
    BRIP=${BRIP:-$DEFAULT_IP}

    PHY=$(ip route get "$REMOTE" 2>/dev/null |
          awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')

    if [[ -z "$PHY" ]]; then
        echo -e "${RED}Network interface not found!${NC}"
        exit 1
    fi

    install_deps

    cat > "$CONF" <<EOF
LOCAL="$LOCAL"
REMOTE="$REMOTE"
BRIP="$BRIP"
PHY="$PHY"
EOF

    cat > /usr/local/sbin/gretap-up.sh <<'EOF'
#!/bin/bash
source /etc/gretap-tunnel.conf

ip link del gt-l2 2>/dev/null
ip link add gt-l2 type gretap \
    local "$LOCAL" remote "$REMOTE" dev "$PHY" ttl 255

ip link set gt-l2 mtu 1400

ip link add br-l2 type bridge 2>/dev/null
ip link set br-l2 mtu 1400
ip addr replace "$BRIP" dev br-l2

ip link set gt-l2 master br-l2
ip link set br-l2 up
ip link set gt-l2 up
EOF

    cat > /usr/local/sbin/gretap-down.sh <<'EOF'
#!/bin/bash
ip link del gt-l2 2>/dev/null
ip link del br-l2 2>/dev/null
EOF

    chmod +x /usr/local/sbin/gretap-up.sh
    chmod +x /usr/local/sbin/gretap-down.sh

    cat > /etc/systemd/system/gretap-tunnel.service <<'EOF'
[Unit]
Description=Simple GRETAP L2 Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/gretap-up.sh
ExecStop=/usr/local/sbin/gretap-down.sh

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable gretap-tunnel
    systemctl restart gretap-tunnel

    echo
    echo -e "${GREEN}GRETAP Tunnel configured successfully!${NC}"
    ip -br addr show br-l2
    ip -d link show gt-l2
}

remove_tunnel() {
    systemctl disable --now gretap-tunnel 2>/dev/null
    rm -f /etc/systemd/system/gretap-tunnel.service
    rm -f /usr/local/sbin/gretap-up.sh
    rm -f /usr/local/sbin/gretap-down.sh
    rm -f "$CONF"
    systemctl daemon-reload

    echo -e "${GREEN}Tunnel removed.${NC}"
}

while true; do
    clear
    echo "================================"
    echo "       GRETAP L2 TUNNEL"
    echo "================================"
    echo "1) Setup IRAN Server"
    echo "2) Setup FOREIGN Server"
    echo "3) Remove Tunnel"
    echo "4) Exit"
    echo "================================"

    read -rp "Select Option: " choice

    case "$choice" in
        1) setup iran ;;
        2) setup foreign ;;
        3) remove_tunnel ;;
        4) exit 0 ;;
        *) echo "Invalid option!" ;;
    esac

    read -rp "Press Enter to continue..."
done
