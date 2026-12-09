#!/usr/bin/env bash
#
# setup-13.sh
# Sets up Debian 13 as a NordVPN (NordLynx) router, or as a basic router,
# optionally with AdGuard Home for network-wide ad and tracker blocking.
# Works in a Proxmox LXC container, in a VM, or on bare metal.
#
# Download and run it locally (it asks questions, so it can't be piped into bash):
#   wget https://raw.githubusercontent.com/Oinkweil/nordlynx-router/refs/heads/main/debian13/setup-13.sh
#   chmod +x setup-13.sh
#   ./setup-13.sh
#
# Optional environment overrides:
#   REPO_BASE=<raw github url>   where to fetch the monitor and webui files from
#   NETWORK_BACKEND=none         leave network configuration alone (set the LAN address yourself)
#                                (other values: ifupdown, netplan, lxc-host)

### COLORS
c_gry='\e[1;30m'
c_red='\e[1;31m'
c_grn='\e[1;32m'
c_yel='\e[1;33m'
c_blu='\e[1;34m'
c_mag='\e[1;35m'
c_cyn='\e[1;36m'
c_wht='\e[1;37m'
c_rst='\e[0m'

### VARIABLES
repo_base="${REPO_BASE:-https://raw.githubusercontent.com/Oinkweil/nordlynx-router/refs/heads/main}"
url_nord_installer="https://downloads.nordcdn.com/apps/linux/install.sh"
url_monitor_unit="${repo_base}/monitor-script/cli-script/nordvpn-net-monitor.service"
url_monitor_script="${repo_base}/monitor-script/cli-script/connect-nord.sh"
url_monitor_conf="${repo_base}/monitor-script/cli-script/connect-nord.conf"
url_webui="${repo_base}/webui/setup-webui.sh"
url_adguard_installer="https://raw.githubusercontent.com/AdguardTeam/AdGuardHome/master/scripts/install.sh"
# nftables: firewall/NAT; bind9-dnsutils: dig (DNS checks)
# netcat-openbsd + openssl: used by the optional monitor service
base_packages=(nftables bind9-dnsutils netcat-openbsd openssl wget ca-certificates iproute2)

VPN_IF="nordlynx"
TABLE="nord_router"
NFT_CONF="/etc/nftables.conf"
SYSCTL_FILE="/etc/sysctl.d/99-router.conf"
SYSCTL_UNIT="/etc/systemd/system/load-sysctl.service"
ROUTER_CONF="/etc/nord-router.conf"
IFUPDOWN_FILE="/etc/network/interfaces.d/nord-router"
NETPLAN_FILE="/etc/netplan/90-nord-router.yaml"
DNSMASQ_FILE="/etc/dnsmasq.d/nord-router.conf"

### PRINTF FORMATS
fmt_menu_header="${c_mag}===== %s =====${c_rst}\n"
fmt_info="\r\e[10C${c_wht}%s${c_rst}\n"
fmt_working="\e[10C${c_grn} %s${c_rst}\e[s"
fmt_warn="${c_yel}  %s${c_rst}\n"
fmt_error="${c_red}  %s${c_rst}\n"
menu_col_width=25

### USER PROVIDED
declare -a net_interfaces
declare -A net_interface_pool
lan_if=
wan_if=
lan_ip=
dhcp_start=
dhcp_end=
dhcp_lease=
nameserver=
not_nord=false
use_dhcp=true
ssh_on_wan=false
webui_installed=false
use_adguard=false
adguard_on_wan=false

### PLATFORM
is_lxc=false
platform=
net_backend=

### NORD SETTINGS
declare -A nord_settings_connector
declare -A nord_settings_template=(
    ["Firewall"]="firewall"
    ["Routing"]="routing"
    ["User Consent"]="analytics"
    ["Kill Switch"]="killswitch"
    ["Threat Protection Lite"]="tpl"
    ["Notify"]="notify"
    ["Tray"]="tray"
    ["Auto-connect"]="autoconnect"
    ["IPv6"]="ipv6"
    ["Meshnet"]="meshnet"
    ["DNS"]="dns"
    ["LAN Discovery"]="lan-discovery"
    ["Virtual Location"]="virtual-location"
    ["Post-quantum VPN"]="pq"
    ["ARP Ignore"]="arp-ignore"
)
declare -A nord_settings_actor=(
    ["firewall"]="on"
    ["routing"]="on"
    ["analytics"]="off"
    ["killswitch"]="off"
    ["tpl"]="off"
    ["notify"]="off"
    ["tray"]="off"
    ["autoconnect"]="off"
    ["ipv6"]="off"
    ["meshnet"]="off"
    ["dns"]="off"
    ["lan-discovery"]="on"
    ["virtual-location"]="on"
    ["pq"]="on"
    ["arp-ignore"]="on"
)

### FUNCTIONS
cleanup() {
    pkill -P $$
    printf '\e[0m\e[?25h'
    set +x
}

trap cleanup EXIT

working-dots() {
    printf '\e[s'
    while :; do
        printf "."
        sleep 0.2
    done
}

update-dots() {
    local mode="$1"
    case "$mode" in
        finish)
            printf "\e[u\e[J${c_grn}%s${c_rst}\n" " ✔ DONE"
            kill "$dots_pid" &> /dev/null
            return;;
        gonext)
            printf '\e[s'
            return;;
    esac
}

menuitem() {
    option_color='\e[1;36m'
    item_color='\e[1;34m'
    option=$1
    item=$2
    [[ $3 == "__NO__" ]] && nl="" || nl="\n"
    printf "${option_color} %3s) ${item_color}%-*s${nl}" "${option}" $menu_col_width "${item}"
}

menuitem-status() {
    option_color='\e[1;36m'
    item_color='\e[1;34m'
    option=$1
    status="${2:0:12}"
    item=$3
    printf "${option_color} %3s) %-12s ${item_color}%s\n" "${option}" "${status}" "${item}"
}

query() {
    message="$*"
    printf "\e[s${c_cyn} %s${c_blu}" "$message" >&2
    read -r answer < /dev/tty
    printf "%s" "$answer"
    printf "\n" >&2
}

query-reset() {
    printf "\e[u\e[J"
}

# yes/no question; prints "y" or "n". $1 = question, $2 = default (y|n)
query-yn() {
    local question="$1" default="${2:-n}" hint response
    [[ $default == y ]] && hint="[Y|n]" || hint="[y|N]"
    while response=$(query "$question $hint "); do
        response="${response:-$default}"
        case "${response,,}" in
            y|yes) echo y; return;;
            n|no) echo n; return;;
        esac
        query-reset
    done
}

debian-major() { cut -d. -f1 /etc/debian_version 2>/dev/null; }

validate-ip() {
    IFS="." read -ra o <<< "$1"
    [[ ${#o[@]} -eq 4 ]] || return 1
    local part
    for part in "${o[@]}"; do [[ $part =~ ^[0-9]{1,3}$ ]] || return 1; done
    (( o[0] <= 255 && o[1] <= 255 && o[2] <= 255 && o[3] <= 255 )) || return 1

    (( o[0] == 10 )) && return 0 # 10.0.0.0/8
    (( o[0] == 172 && o[1] >= 16 && o[1] <= 31 )) && return 0 # 172.16.0.0/12
    (( o[0] == 192 && o[1] == 168 )) && return 0 # 192.168.0.0/16
    return 1
}

get-subnet() {
    local ip="$1"
    echo "${ip%.*}"
}

get-octet() {
    local ip="$1"
    local index="${2:-4}"
    (( index < 1 || index > 4 )) && index=4
    IFS=. read -ra octets <<< "$ip"
    echo "${octets[((index-1))]}"
}

current-ipv4() {
    ip -4 -o addr show dev "$1" 2>/dev/null | awk '{ print $4 }' | cut -d/ -f1 | head -n1
}

detect-platform() {
    platform=$(systemd-detect-virt 2>/dev/null)
    platform="${platform:-none}"
    [[ $platform == lxc ]] && is_lxc=true
    if [[ -n ${NETWORK_BACKEND:-} ]]; then
        net_backend="$NETWORK_BACKEND"
    elif [[ $is_lxc == true ]]; then
        net_backend="lxc-host"     # Proxmox writes the container's network config itself
    elif command -v netplan &> /dev/null && compgen -G "/etc/netplan/*.yaml" > /dev/null; then
        net_backend="netplan"
    elif systemctl is-active --quiet NetworkManager 2> /dev/null; then
        net_backend="none"
        printf "$fmt_warn" "NetworkManager manages this system's network; the LAN address won't be configured for you."
    elif [[ -f /etc/network/interfaces ]] && command -v ifup &> /dev/null; then
        net_backend="ifupdown"
    else
        net_backend="none"
        printf "$fmt_warn" "No supported network configuration found; the LAN address won't be configured for you."
    fi
    case $net_backend in
        lxc-host|ifupdown|netplan|none) ;;
        *) printf "$fmt_error" "Unknown NETWORK_BACKEND '$net_backend' (use ifupdown, netplan, lxc-host or none)"; exit 1;;
    esac
}

network-backend-description() {
    case $net_backend in
        lxc-host) echo "set by the container host (Proxmox)";;
        ifupdown) echo "ifupdown ($IFUPDOWN_FILE)";;
        netplan)  echo "netplan ($NETPLAN_FILE)";;
        none)     echo "not changed (configure it yourself)";;
    esac
}

query-router-mode() {
    clear
    printf "\n\n$fmt_menu_header\n" "Select Router Mode" >&2
    menuitem "1" "NordVPN Router"
    menuitem "2" "Basic Router"
    menuitem "q" "Quit"
    while response=$(query "Select router mode : "); do
        if [[ $response =~ [qQ1-2] ]]; then
            case ${response,,} in
                1) not_nord=false
                    return;;
                2) not_nord=true
                    return;;
                q) exit 0;;
            esac
        fi
        query-reset
    done
}

query-wan-interface() {
    clear
    printf "\n\n$fmt_menu_header\n" "Select WAN Interface" >&2
    printf "$fmt_info\n" "WAN = the side with internet access (it gets its address by DHCP)." >&2
    for (( i=0; i<${#net_interfaces[@]}; i++ )); do
        menuitem "$i" "${net_interfaces[$i]}  $(current-ipv4 "${net_interfaces[$i]}")"
    done
    [[ -n $lan_if ]] && printf "\n$fmt_working %s\n\n" "LAN Interface : " "${lan_if}" >&2
    [[ -n $wan_if ]] && printf "\n$fmt_working %s\n\n" "WAN Interface : " "${wan_if}" >&2
    while response=$(query "Select WAN interface : "); do
        if [[ $response =~ ^[0-9]+$ && $response -lt ${#net_interfaces[@]} && $response -ge 0 ]]; then
            net_interface_pool["${net_interfaces[$response]}"]="WAN"
            wan_if="${net_interfaces[$response]}"
            return
        fi
        query-reset
    done
}

query-lan-interface() {
    clear
    printf "$fmt_menu_header\n" "Select LAN Interface" >&2
    printf "$fmt_info\n" "LAN = the side your devices (or your main router) send traffic into." >&2
    for (( i=0; i<${#net_interfaces[@]}; i++ )); do
        menuitem "$i" "${net_interfaces[$i]}  $(current-ipv4 "${net_interfaces[$i]}")"
    done
    [[ -n $lan_if ]] && printf "\n$fmt_working %s\n\n" "LAN Interface : " "${lan_if}" >&2
    [[ -n $wan_if ]] && printf "\n$fmt_working %s\n\n" "WAN Interface : " "${wan_if}" >&2
    while response=$(query "Select LAN interface : "); do
        if [[ $response =~ ^[0-9]+$ && $response -lt ${#net_interfaces[@]} && $response -ge 0 ]]; then
            net_interface_pool["${net_interfaces[$response]}"]="LAN"
            lan_if="${net_interfaces[$response]}"
            return
        fi
        query-reset
    done
}

query-lan-address() {
    local err=false current prompt host
    current=$(current-ipv4 "$lan_if")
    prompt="Enter a static ipv4 address for the LAN interface (no cidr)"
    [[ -n $current ]] && prompt+=" [${current}]"
    printf '\e[s'
    while lan_ip=$(query "$prompt : "); do
        lan_ip="${lan_ip:-$current}"
        host=$(get-octet "$lan_ip")
        if validate-ip "$lan_ip" && [[ $host =~ ^[0-9]+$ ]] && (( host >= 1 && host <= 254 )); then
            printf '\e[J'
            break
        fi
        [[ $err == true ]] || { printf "\e[u\e[K$fmt_warn" "Please enter a private ipv4 address ending in .1 to .254 (no cidr)" >&2; err=true; printf '\e[s'; }
        query-reset
    done
}

query-adguard() {
    printf '\n'
    printf "$fmt_info" "AdGuard Home blocks ads and trackers for every device that uses this box for DNS." >&2
    [[ $(query-yn "Install AdGuard Home?" n) == y ]] && use_adguard=true || use_adguard=false
}

query-adguard-wan() {
    [[ $use_adguard == true ]] || return 0
    local default=n
    [[ $ssh_on_wan == true ]] && default=y
    printf '\n'
    [[ $(query-yn "Allow AdGuard Home (DNS and web interface) from the WAN side (${wan_if}) too?" "$default") == y ]] \
        && adguard_on_wan=true || adguard_on_wan=false
}

query-dhcp-server() {
    printf '\n'
    printf "$fmt_info" "Skip DHCP if your main router (e.g. OPNsense) just uses this box as a gateway." >&2
    [[ $(query-yn "Run a DHCP server for devices on the LAN side?" y) == y ]] && use_dhcp=true || use_dhcp=false
}

query-dhcp-start() {
    local err=false
    printf '\n'
    local subnet
    subnet=$(get-subnet "$lan_ip")
    while dhcp_start=$(query "Enter a starting dhcp address : ${subnet}."); do
        if [[ $dhcp_start =~ ^[0-9]+$ ]] && (( dhcp_start >= 2 && dhcp_start <= 254 )); then
            dhcp_start="${subnet}.${dhcp_start}"
            if validate-ip "$dhcp_start"; then
                printf '\e[J'
                break
            fi
        fi
        [[ $err == true ]] || { printf "\e[u\e[K$fmt_warn" "Please enter a valid address between ${subnet}.2 and ${subnet}.254" >&2; err=true; printf '\e[s'; }
        query-reset
    done
}

query-dhcp-end() {
    local err=false
    printf '\n'
    local subnet start_octet
    subnet=$(get-subnet "$lan_ip")
    start_octet=$(get-octet "$dhcp_start")
    while dhcp_end=$(query "Enter an ending dhcp address : ${subnet}."); do
        if [[ $dhcp_end =~ ^[0-9]+$ ]] && (( dhcp_end > start_octet && dhcp_end <= 254 )); then
            dhcp_end="${subnet}.${dhcp_end}"
            if validate-ip "$dhcp_end"; then
                printf '\e[J'
                break
            fi
        fi
        [[ $err == true ]] || { printf "\e[u\e[K$fmt_warn" "Please enter a valid address between ${dhcp_start} and ${subnet}.254" >&2; err=true; printf '\e[s'; }
        query-reset
    done
}

query-dhcp-lease() {
    local err=false
    printf '\n'
    while dhcp_lease=$(query "Enter a dhcp lease time (1-999999)[h|m|s] :"); do
        if [[ $dhcp_lease =~ ^[1-9][0-9]{0,5}[hms]$ ]]; then
            printf '\e[J'
            break
        fi
        [[ $err == true ]] || { printf "\e[u\e[K$fmt_warn" "Please enter a valid lease time (1-999999)(h|m|s)..." >&2; err=true; printf '\e[s'; }
        query-reset
    done
}

query-dns-address() {
    printf '\n'
    if [[ $use_adguard == true ]]; then
        nameserver="$lan_ip"
        printf "$fmt_info" "DHCP clients will use AdGuard Home (${lan_ip}) for DNS." >&2
        return
    fi
    if [[ $(query-yn "Do you want to specify DNS server(s) for DHCP clients? (default: ${lan_ip})" n) == n ]]; then
        nameserver="$lan_ip"
        return
    fi
    printf '\e[s'
    while nameserver=$(query "Enter DNS server ipv4 address(es) (comma separated for multiple) : "); do
        local bad_ns=false
        local -A ns=()
        local -a ns1=()
        [[ $nameserver == "" ]] && { printf '\e[u'; continue; }
        IFS="," read -ra ns1 <<< "$nameserver"
        printf "${c_grn}%s" "Validating DNS server(s)"
        working-dots & dots_pid=$!
        for n in "${ns1[@]}"; do
            if dig @"$n" example.com +time=1 +tries=1 +short 2>/dev/null | grep -Eq '^[0-9.]+'; then
                ns["$n"]="valid"
            else
                ns["$n"]="invalid"
                bad_ns=true
            fi
        done
        update-dots finish
        printf '\e[A\e[J\e[s'
        if [[ $bad_ns == true ]]; then
            printf "$fmt_menu_header" "DNS Server(s)" >&2
            for n in "${!ns[@]}"; do
                [[ ${ns[$n]} == "invalid" ]] && c_stat=${c_red} || c_stat=${c_grn}
                printf "${c_blu}%-15s - ${c_stat}%s${c_rst}\n" "$n" "${ns[$n]}" >&2
            done
            printf "${c_cyn} %s${c_blu}" "Please enter valid DNS server(s). Press [enter] to continue..." >&2
            read -r answer < /dev/tty
            printf '\e[u\e[2A\e[J'
        else
            printf '\e[J\e[s'
            break
        fi
    done
}

query-ssh-wan() {
    local default=n via=""
    printf '\n'
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        via=$(ip route get "${SSH_CONNECTION%% *}" 2>/dev/null | grep -o 'dev [^ ]*' | head -n1 | cut -d' ' -f2)
        if [[ $via == "$wan_if" ]]; then
            default=y
            printf "$fmt_warn" "You're connected over SSH through ${wan_if}. Answer yes, or you'll be locked out after the reboot." >&2
        fi
    fi
    [[ $(query-yn "Allow SSH from the WAN side (${wan_if}) as well as the LAN?" "$default") == y ]] && ssh_on_wan=true || ssh_on_wan=false
}

confirm-settings() {
    clear
    printf "$fmt_menu_header\n" "Settings" >&2
    {
        echo "Platform         : ${platform}"
        echo "Router mode      : $([[ $not_nord == true ]] && echo "Basic" || echo "NordVPN")"
        echo "WAN Interface    : ${wan_if}"
        echo "LAN Interface    : ${lan_if}"
        echo "LAN ipv4 Address : ${lan_ip}/24"
        echo "LAN address set  : $(network-backend-description)"
        echo "SSH from WAN     : $([[ $ssh_on_wan == true ]] && echo yes || echo no)"
        if [[ $use_adguard == true ]]; then
            echo "AdGuard Home     : yes$([[ $adguard_on_wan == true ]] && echo ", from LAN and WAN" || echo ", from LAN")"
        else
            echo "AdGuard Home     : no"
        fi
        if [[ $use_dhcp == true ]]; then
            echo "DHCP server      : on"
            echo "DNS Server(s)    : ${nameserver}"
            echo "DHCP Pool Start  : ${dhcp_start}"
            echo "DHCP Pool End    : ${dhcp_end}"
            echo "DHCP Lease Time  : ${dhcp_lease}"
        else
            echo "DHCP server      : off"
        fi
        echo
    } >&2
    [[ $(query-yn "Are these settings correct?" y) == y ]]
}

### SYSTEM CONFIGURATION
write-sysctl() {
    printf "$fmt_working" "Enabling IPv4 forwarding"
    cat > "$SYSCTL_FILE" <<'EOF'
# Router settings (written by setup-13.sh)
net.ipv4.ip_forward = 1
# loose reverse-path filtering: NordVPN uses policy routing, which strict mode (1) can trip over
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.all.send_redirects = 0
net.ipv4.tcp_syncookies = 1

# Uncomment to disable IPv6
#net.ipv6.conf.all.disable_ipv6 = 1
#net.ipv6.conf.default.disable_ipv6 = 1
#net.ipv6.conf.lo.disable_ipv6 = 1
EOF
    # systemd skips its own sysctl loading in unprivileged containers (/proc/sys is
    # read-only there), so a oneshot unit loads the file too. Harmless on a VM.
    cat > "$SYSCTL_UNIT" <<EOF
[Unit]
Description=Load router sysctl settings ($SYSCTL_FILE)
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target nftables.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=-/sbin/sysctl -e -p $SYSCTL_FILE

[Install]
WantedBy=sysinit.target
EOF
    systemctl daemon-reload
    systemctl enable load-sysctl.service &> /dev/null
    /sbin/sysctl -e -p "$SYSCTL_FILE" &> /dev/null
    printf "\n"
}

write-router-conf() {
    cat > "$ROUTER_CONF" <<EOF
# Router settings (written by setup-13.sh; read by the webui)
LAN_IF="$lan_if"
LAN_IP="$lan_ip"
WAN_IF="$wan_if"
EOF
}

# Comments out every ifupdown stanza for one interface. $1 = interface, $2 = file
comment-out-iface() {
    local tmp
    tmp=$(mktemp)
    awk -v ifc="$1" '
        /^[[:space:]]*(auto|allow-[a-z]+|iface|mapping|source|source-directory|rename)([[:space:]]|$)/ { inblock = 0 }
        /^[[:space:]]*(auto|allow-[a-z]+)[[:space:]]/ {
            out = $1; found = 0
            for (i = 2; i <= NF; i++) { if ($i == ifc) found = 1; else out = out " " $i }
            if (found) { print "# nord-router: " $0; if (out != $1) print out; next }
        }
        /^[[:space:]]*iface[[:space:]]/ && $2 == ifc { inblock = 1 }
        inblock { print "# nord-router: " $0; next }
        { print }
    ' "$2" > "$tmp" && cat "$tmp" > "$2"
    rm -f "$tmp"
}

configure-ifupdown() {
    local ifaces=/etc/network/interfaces
    mkdir -p /etc/network/interfaces.d
    [[ -f ${ifaces}.bak-nord-router ]] || cp -a "$ifaces" "${ifaces}.bak-nord-router"
    if grep -qE "^[[:space:]]*iface[[:space:]]+${lan_if}[[:space:]]|^[[:space:]]*(auto|allow-[a-z]+)[[:space:]](.*[[:space:]])?${lan_if}([[:space:]]|$)" "$ifaces"; then
        comment-out-iface "$lan_if" "$ifaces"
        printf "$fmt_info" "Commented out the old ${lan_if} settings in ${ifaces} (backup: ${ifaces}.bak-nord-router)"
    fi
    grep -qE '^[[:space:]]*source(-directory)?[[:space:]]+/etc/network/interfaces\.d' "$ifaces" \
        || printf '\nsource /etc/network/interfaces.d/*\n' >> "$ifaces"
    local others=() f
    for f in /etc/network/interfaces.d/*; do
        [[ -f $f && $f != "$IFUPDOWN_FILE" ]] && others+=("$f")
    done
    {
        echo "# Router interfaces (written by setup-13.sh)"
        echo "auto ${lan_if}"
        echo "iface ${lan_if} inet static"
        echo "    address ${lan_ip}/24"
        # bring the WAN up by DHCP too, unless it's already configured elsewhere
        if ! grep -qsE "^[[:space:]]*iface[[:space:]]+${wan_if}[[:space:]]" "$ifaces" "${others[@]}"; then
            echo
            echo "allow-hotplug ${wan_if}"
            echo "iface ${wan_if} inet dhcp"
        fi
    } > "$IFUPDOWN_FILE"
}

configure-netplan() {
    local others=() f
    for f in /etc/netplan/*.yaml; do
        [[ -f $f && $f != "$NETPLAN_FILE" ]] && others+=("$f")
    done
    {
        echo "# Router interfaces (written by setup-13.sh)"
        echo "network:"
        echo "  version: 2"
        echo "  ethernets:"
        echo "    ${lan_if}:"
        echo "      dhcp4: false"
        echo "      addresses: [${lan_ip}/24]"
        if (( ${#others[@]} == 0 )) || ! grep -qsE "^[[:space:]]+${wan_if}:" "${others[@]}"; then
            echo "    ${wan_if}:"
            echo "      dhcp4: true"
        fi
    } > "$NETPLAN_FILE"
    chmod 600 "$NETPLAN_FILE"
    netplan generate || { printf "$fmt_error" "netplan rejected $NETPLAN_FILE"; exit 14; }
}

configure-network() {
    case $net_backend in
        lxc-host)
            local current
            current=$(current-ipv4 "$lan_if")
            if [[ $current != "$lan_ip" ]]; then
                printf "$fmt_warn" "This container's network settings are managed by Proxmox."
                printf "$fmt_warn" "Set ${lan_if} to static ${lan_ip}/24 in the container's Network tab (it currently has ${current:-no address})."
            fi
            ;;
        ifupdown) configure-ifupdown ;;
        netplan)  configure-netplan ;;
        none)     printf "$fmt_warn" "Not changing network configuration: give ${lan_if} the static address ${lan_ip}/24 yourself." ;;
    esac
}

configure-dnsmasq() {
    printf "$fmt_working" "Installing and configuring dnsmasq"
    working-dots & dots_pid=$!
    apt install dnsmasq -y &> /dev/null || { printf "$fmt_error" "Failed to install dnsmasq"; exit 4; }
    mkdir -p /etc/dnsmasq.d
    {
        echo "# DHCP$([[ $use_adguard == true ]] || echo " and DNS") for the router's LAN side (written by setup-13.sh)"
        if [[ $use_adguard == true ]]; then
            echo "# DNS is off here (port=0): AdGuard Home answers DNS on port 53"
            echo "port=0"
        fi
        echo "interface=${lan_if}"
        echo "bind-dynamic"
        echo "no-dhcp-interface=${wan_if}"
        echo "dhcp-range=${dhcp_start},${dhcp_end},255.255.255.0,${dhcp_lease}"
        echo "dhcp-option=option:router,${lan_ip}"
        echo "dhcp-option=option:dns-server,${nameserver}"
    } > "$DNSMASQ_FILE"
    # the package starts dnsmasq with its default config; apply ours now
    systemctl restart dnsmasq &> /dev/null
    update-dots finish
}

install-adguard() {
    printf "$fmt_working" "Installing AdGuard Home"
    working-dots & dots_pid=$!
    # if systemd-resolved is running, its stub listener holds port 53; turn just that off
    if systemctl is-active --quiet systemd-resolved 2> /dev/null; then
        mkdir -p /etc/systemd/resolved.conf.d
        printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/adguardhome.conf
        ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
        systemctl restart systemd-resolved &> /dev/null
    fi
    local tmp log=/var/log/adguardhome-install.log
    tmp=$(mktemp)
    # AdGuard's official installer: puts it in /opt/AdGuardHome and installs the service
    if wget -qO "$tmp" "$url_adguard_installer" && sh "$tmp" -v > "$log" 2>&1; then
        update-dots finish
    else
        kill "$dots_pid" &> /dev/null
        printf "\n"
        printf "$fmt_warn" "AdGuard Home didn't install (log: $log). Non-critical: you can install it later."
        use_adguard=false
        adguard_on_wan=false
    fi
    rm -f "$tmp"
}

### FIREWALL
join-ports() { local IFS=,; printf '%s' "$*" | sed 's/,/, /g'; }

generate-ruleset() {
    local -a lan_tcp=(22) lan_udp=() wan_tcp=() wan_udp=()
    if [[ $use_dhcp == true ]]; then
        lan_udp+=(67)
        # dnsmasq answers DNS too, unless AdGuard Home does
        [[ $use_adguard == true ]] || { lan_tcp+=(53); lan_udp+=(53); }
    fi
    if [[ $use_adguard == true ]]; then
        # DNS, web interface, first-run setup wizard
        lan_tcp+=(53 80 3000); lan_udp+=(53)
        [[ $adguard_on_wan == true ]] && { wan_tcp+=(53 80 3000); wan_udp+=(53); }
    fi
    [[ $ssh_on_wan == true ]] && wan_tcp=(22 "${wan_tcp[@]}")
    [[ $webui_installed == true ]] && lan_tcp+=(1776 8080)

    cat <<EOF
#!/usr/sbin/nft -f
# Router firewall, written by setup-13.sh on $(date -I)
#
# Everything is in its own table, so reloading this file
# (systemctl restart nftables) never touches the rules NordVPN adds itself.
# To allow another service on this box, add its port to the
# tcp/udp dport lines in "input", then run: systemctl restart nftables

define LAN_IF = "$lan_if"
define WAN_IF = "$wan_if"
define VPN_IF = "$VPN_IF"

# make reloads idempotent: create the table if it's missing, then delete it
table inet $TABLE
delete table inet $TABLE

table inet $TABLE {
    chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
EOF
    [[ $not_nord == false ]] && echo '        iifname $LAN_IF ct mark set 0xe1f1 comment "nord-router"'
    cat <<'EOF'
    }

    chain input {
        type filter hook input priority filter; policy drop;
        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop
EOF
    if [[ $not_nord == false ]]; then
        echo
        echo '        # nothing is offered on the VPN tunnel itself'
        echo '        iifname $VPN_IF drop'
    fi
    echo
    echo '        # ping (e.g. gateway monitoring)'
    echo '        iifname { $LAN_IF, $WAN_IF } icmp type echo-request accept'
    echo
    echo '        # services on this box'
    echo "        iifname \$LAN_IF tcp dport { $(join-ports "${lan_tcp[@]}") } accept"
    (( ${#lan_udp[@]} )) && echo "        iifname \$LAN_IF udp dport { $(join-ports "${lan_udp[@]}") } accept"
    (( ${#wan_tcp[@]} )) && echo "        iifname \$WAN_IF tcp dport { $(join-ports "${wan_tcp[@]}") } accept"
    (( ${#wan_udp[@]} )) && echo "        iifname \$WAN_IF udp dport { $(join-ports "${wan_udp[@]}") } accept"
    if [[ $not_nord == false ]]; then
        echo
        echo '        # NordLynx (WireGuard) packets from Nord servers'
        echo '        iifname $WAN_IF udp sport 51820 accept'
    fi
    echo '    }'
    echo
    if [[ $not_nord == false ]]; then
        cat <<'EOF'
    chain forward {
        type filter hook forward priority filter; policy drop;
        # Clients may arrive on either interface (e.g. a main router that uses the
        # WAN-side address as its gateway), but they only ever leave through the
        # tunnel: nothing leaks if the VPN drops
        iifname { $LAN_IF, $WAN_IF } oifname $VPN_IF accept
        iifname $VPN_IF oifname { $LAN_IF, $WAN_IF } ct state established,related accept
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname $VPN_IF masquerade
    }
}
EOF
    else
        cat <<'EOF'
    chain forward {
        type filter hook forward priority filter; policy drop;
        iifname $LAN_IF oifname $WAN_IF accept
        iifname $WAN_IF oifname $LAN_IF ct state established,related accept
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname $WAN_IF masquerade
    }
}
EOF
    fi
}

install-firewall() {
    printf "$fmt_working" "Writing firewall rules"
    local new
    new=$(mktemp)
    generate-ruleset > "$new"
    if ! nft -c -f "$new"; then
        printf "$fmt_error" "The generated firewall failed nft's check (kept at $new)"
        exit 13
    fi
    [[ -f $NFT_CONF && ! -f ${NFT_CONF}.orig ]] && cp -a "$NFT_CONF" "${NFT_CONF}.orig"
    install -m 0755 "$new" "$NFT_CONF"
    rm -f "$new"
    printf "\n"
}

### NORDVPN
populate-settings-query() {
    command -v nordvpn &>/dev/null || { printf "$fmt_error" "NordVPN app is not found on this system"; exit 9; }
    local key value
    while IFS=":" read -r key value; do
        if [[ $value  =~ (enabled) ]]; then
            value="on"
        elif [[ $value =~ (disabled) ]]; then
            value="off"
        else
            value="off"
        fi
        if [[ -n "${nord_settings_template[$key]}" ]]; then
            nord_settings_connector["$key"]="$value"
            nord_settings_actor["${nord_settings_template[$key]}"]="$value"
        fi
    done < <(nordvpn settings)
}

get-nord-settings() {
    while :; do
        clear
        printf "\n$fmt_menu_header\n" "Choose NordVPN Settings" >&2
        local -a index=()
        local j=0
        for item in "${!nord_settings_template[@]}"; do
            index+=("$item")
            menuitem-status "$j" "${nord_settings_actor[${nord_settings_template[$item]}]}" "$item"
            ((j++))
        done
        while response=$(query "Choose a setting to change, or [q] to finish :"); do
            [[ $response =~ [Qq] ]] && return
            if [[ $response =~ ^[0-9]+$ ]] && [[ $response -lt ${#index[@]} ]]; then
                local setting_key="${nord_settings_template[${index[$response]}]}"
                if [[ ${nord_settings_actor[$setting_key]} =~ "on" ]]; then
                    nord_settings_actor[$setting_key]="off"
                elif [[ ${nord_settings_actor[$setting_key]} =~ "off" ]]; then
                    nord_settings_actor[$setting_key]="on"
                fi
                break
            fi
        done
    done
}

apply-nord-settings() {
    printf "$fmt_info" "Applying NordVPN settings"
    working-dots & dots_pid=$!
    for setting in "${!nord_settings_actor[@]}"; do
        nordvpn set "$setting" "${nord_settings_actor[$setting]}" &> /dev/null
    done
    update-dots finish
}

perform-nord-installation() {
    printf "$fmt_working" "Installing NordVPN"
    working-dots & dots_pid=$!
    bash < <(wget -qO - "$url_nord_installer") -s -- -n &>/dev/null || { printf "$fmt_error" "Failed to install NordVPN application!"; exit 8; }
    update-dots finish
}

login-nord() {
    while :; do
        while :; do
            read -ra nord_redirect_url < <(nordvpn login)
            if [[ ${nord_redirect_url[*]} =~ (You are already logged in) ]]; then
                printf "$fmt_info" "You are logged in"
                return 0
            fi
            if [[ ${nord_redirect_url[*]} =~ (login-redirect) ]]; then
                nord_login_url="${nord_redirect_url[-1]}"
                break
            fi
            sleep 2
        done
        clear
        /usr/bin/cat <<EOF

    $(printf "${c_grn}")===== NordVPN Login =====$(printf "${c_rst}")

    $(printf '\e[4m')Instructions:$(printf "${c_rst}")

        1) Open this link in your browser:

            $(printf "${c_cyn}")${nord_login_url}$(printf "${c_rst}")

        2) Login.
        3) Cancel any request to open a new window.
        4) Right-click on the 'Continue' button and copy the link.
        5) Paste the link here$(printf '\e[s')
EOF
        printf '\e[u'
        nord_callback_url=$(query ">> ")

        nordvpn login --callback "$nord_callback_url" && { printf "$fmt_info" "Login successful!"; return 0; }

        printf "$fmt_warn" "Try again..."
        sleep 1.5
    done
}

configure-monitor-service() {
    country=
    group=
    clear
    if [[ $(query-yn "Do you want to configure connection options like country or group (p2p, tor, etc.)?" n) == y ]]; then
        ### COUNTRY
        local max_len=0
        local -a countries
        mapfile -t countries < <(nordvpn countries | xargs -n1)
        for country in "${countries[@]}"; do
            [[ ${#country} -gt $max_len ]] && max_len=${#country}
        done
        export menu_col_width=$((max_len+3))
        for (( i=0; i<${#countries[@]}; i++ )); do
            (( (i+1) % 3 == 0 )) && flag="" || flag="__NO__"
            menuitem "$i" "${countries[$i]}" "$flag"
        done
        menuitem "q" "NONE"
        while response=$(query "Select a country, or Q for none : "); do
            [[ ${response,,} == "q" ]] && { country=""; break; }
            if [[ $response =~ ^[0-9]+$  && $response -lt ${#countries[@]} ]]; then
                country="${countries[$response]}"
                break
            fi
            query-reset
        done
        ### GROUP
        max_len=0
        local -a groups
        mapfile -t groups < <(nordvpn groups | xargs -n1)
        for group in "${groups[@]}"; do
            [[ ${#group} -gt $max_len ]] && max_len=${#group}
        done
        export menu_col_width=$((max_len+3))
        for (( i=0; i<${#groups[@]}; i++ )); do
            (( (i+1) % 3 ==0 )) && flag="" || flag="__NO__"
            menuitem "$i" "${groups[$i]}" "$flag"
        done
        menuitem "q" "NONE"
        while response=$(query "Select a group, or Q for none : "); do
            [[ ${response,,} == "q" ]] && { group=""; break; }
            if [[ $response =~ ^[0-9]+$  && $response -lt ${#groups[@]} ]]; then
                group="${groups[$response]}"
                break
            fi
            query-reset
        done
    else
        country=""
        group=""
    fi
    install-monitor-service
}

install-monitor-service() {
    printf "$fmt_working" "Fetching service files"
    working-dots & dots_pid=$!
    wget -qO /etc/systemd/system/nordvpn-net-monitor.service "$url_monitor_unit" || { printf "$fmt_error" "Failed to fetch nordvpn-net-monitor.service"; exit 10; }
    wget -qO /root/connect-nord.sh "$url_monitor_script" || { printf "$fmt_error" "Failed to fetch connect-nord.sh"; exit 11; }
    wget -qO /root/connect-nord.conf "$url_monitor_conf" || { printf "$fmt_error" "Failed to fetch connect-nord.conf"; exit 12; }
    # fix a typo in older copies of connect-nord.sh (harmless if already fixed)
    sed -i 's/sysetmctl/systemctl/g' /root/connect-nord.sh
    update-dots finish
    printf "$fmt_working" "Configuring files"
    working-dots & dots_pid=$!
    chmod +x /root/connect-nord.sh &> /dev/null
    sed -i "s/wan_interface/$wan_if/g" /root/connect-nord.conf &> /dev/null
    sed -i "s/lan_interface/$lan_if/g" /root/connect-nord.conf &> /dev/null
    if [[ -n $group || -n $country ]]; then
        if [[ -n $group && -n $country ]]; then
            connect_options="-g ${group} ${country}"
        else
            connect_options="${group}${country}"
        fi
        sed -i "s/c_options/$connect_options/g" /root/connect-nord.conf
    else
        sed -i "s/c_options//g" /root/connect-nord.conf
    fi
    # convenience alias; added once, and only alongside the monitor's conf
    if ! grep -q 'nord-router alias' /root/.bashrc 2>/dev/null; then
        cat <<\EOF >> /root/.bashrc
# nord-router alias
[[ -f /root/connect-nord.conf ]] && source /root/connect-nord.conf && alias nord-connect='nordvpn c $connect_options'
EOF
    fi
    update-dots finish
    printf "$fmt_working" "Enabling service"
    working-dots & dots_pid=$!
    systemctl daemon-reload &> /dev/null
    systemctl enable nordvpn-net-monitor.service &> /dev/null
    update-dots finish
}

restart-services() {
    printf "$fmt_info" "Applying settings"
    systemctl enable nftables &> /dev/null
    systemctl restart nftables &> /dev/null || printf "$fmt_warn" "nftables didn't load; check: nft -c -f $NFT_CONF"
    if [[ $use_dhcp == true ]]; then
        systemctl enable dnsmasq &> /dev/null
        systemctl restart dnsmasq &> /dev/null || printf "$fmt_warn" "dnsmasq didn't start yet; it should after the reboot."
    fi
}

### RUN IT
main() {
    if [[ $EUID -ne 0 ]]; then
        printf "$fmt_error" "This script must be run as root or sudo"
        exit 1
    fi
    [[ -f /etc/debian_version ]] || { printf "$fmt_error" "This script is for Debian."; exit 1; }

    detect-platform

    clear
    /usr/bin/cat <<EOF

$(printf "${c_grn}")This sets up this system as a router, either a simple one or one that sends
everything through NordVPN. It works in a Proxmox LXC container, a VM, or on bare metal.
$(printf "${c_blu}")
    Detected platform : ${platform}
    Network settings  : $(network-backend-description)
    Packages          : ${base_packages[*]}
                        (+ dnsmasq if you want DHCP, AdGuard Home if you want it)
$(printf "${c_rst}")
EOF

    if [[ $(debian-major) != 13 ]]; then
        printf "$fmt_warn" "This is written for Debian 13; this system reports $(cat /etc/debian_version)."
    fi
    [[ $(query-yn "Do you wish to continue?" y) == y ]] || exit 1

    ### UPDATE SYSTEM AND INSTALL PACKAGES
    apt update || { printf "$fmt_error" "Failed to update apt"; exit 2; }
    apt upgrade -y || { printf "$fmt_error" "Failed to update system"; exit 3; }
    apt install "${base_packages[@]}" -y || { printf "$fmt_error" "Failed to install required packages"; exit 4; }

    ### available network interfaces
    for iface in /sys/class/net/*; do
        iface=$(basename "$iface")
        if [[ $iface =~ ^(eno|eth|enp|ens|enx) ]]; then
            net_interfaces+=("$iface")
            net_interface_pool["$iface"]=""
        fi
    done
    [[ ${#net_interfaces[@]} -lt 2 ]] && { printf "$fmt_error" "Not enough network interfaces (2 needed)."; exit 4; }

    query-router-mode
    [[ $not_nord == true ]] && printf "$fmt_info\n" "Setting up as a simple router." || printf "$fmt_info\n" "Setting up as a NordVPN router"

    while :; do
        clear
        lan_if=; wan_if=
        while :; do
            query-wan-interface
            [[ -n $lan_if && -n $wan_if && $wan_if != "$lan_if" ]] && break
            query-lan-interface
            [[ -n $lan_if && -n $wan_if && $wan_if != "$lan_if" ]] && break
        done

        clear
        query-lan-address
        query-adguard
        query-dhcp-server
        if [[ $use_dhcp == true ]]; then
            query-dhcp-start
            query-dhcp-end
            query-dhcp-lease
            query-dns-address
        fi
        query-ssh-wan
        query-adguard-wan
        confirm-settings && break
    done

    write-sysctl
    write-router-conf
    configure-network
    [[ $use_adguard == true ]] && install-adguard
    [[ $use_dhcp == true ]] && configure-dnsmasq

    if [[ $not_nord == false ]]; then
        perform-nord-installation || { printf "$fmt_error" "Error installing NordVPN application."; exit 5; }
        populate-settings-query
        get-nord-settings
        apply-nord-settings
        login-nord || { printf "$fmt_error" "Error logging into NordVPN"; exit 6; }
        printf "\n"
        printf "$fmt_info" "Optional: the monitor service reconnects NordVPN and takes the LAN link down while" >&2
        printf "$fmt_info" "the VPN is down. Skip it if your main router already monitors this gateway." >&2
        [[ $(query-yn "Do you want to install the monitor service?" n) == y ]] && configure-monitor-service
        if [[ $(query-yn "Do you want to install the webui?" n) == y ]]; then
            if REPO_BASE="$repo_base" bash < <(wget -qO - "$url_webui"); then
                webui_installed=true
                printf "$fmt_info" "You can access the webui at: https://${lan_ip}:1776"
            else
                printf "$fmt_warn" "Error installing webui. Non-critical error"
            fi
        fi
    fi

    install-firewall
    restart-services

    printf "\n"
    printf "$fmt_info" "Router setup complete!"
    [[ -f /root/connect-nord.conf ]] && printf "$fmt_info" "You can connect/reconnect using 'nord-connect' (options in /root/connect-nord.conf)."
    printf "$fmt_info" "To allow another service on this box later, add its port in $NFT_CONF."
    if [[ $use_adguard == true ]]; then
        printf "$fmt_info" "After the reboot, finish AdGuard Home's setup at http://${lan_ip}:3000"
        printf "$fmt_info" "(keep its defaults: web interface on port 80, DNS on port 53, all interfaces)."
    fi
    if [[ $not_nord == false ]]; then
        printf "$fmt_info" "Add your LAN-side subnets to NordVPN's allowlist: nordvpn allowlist add subnet <x.x.x.x/24>"
    fi
    [[ $is_lxc == true && $(current-ipv4 "$lan_if") != "$lan_ip" ]] && \
        printf "$fmt_warn" "Remember: set ${lan_if} to ${lan_ip}/24 in the container's Network settings in Proxmox."

    query "Press [enter] to reboot..." > /dev/null

    printf "\e[?25l${c_grn} Rebooting in\e[s %d seconds...${c_rst}" 5
    for i in {5..1}; do
        printf "${c_wht}\e[u %d ${c_rst}" "$i"
        sleep 1
    done
    printf "\r\e[J%s\e[?25h" "REBOOTING NOW!"

    sleep 1

    shutdown -r now
}

[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"
