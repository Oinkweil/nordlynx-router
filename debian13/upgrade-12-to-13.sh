#!/usr/bin/env bash
#
# upgrade-12-to-13.sh
# In-place upgrade of a nordlynx-router system (Proxmox LXC container, VM or bare metal)
# from Debian 12 (iptables-persistent) to Debian 13 (native nftables). Other services on
# it (e.g. AdGuard Home) are left alone, and the new firewall allows every service that
# is listening when the script runs.
#
# Take a snapshot or backup first. Run it from a console (pct enter <id> for a container,
# the VM console otherwise) or inside tmux/screen, so a dropped SSH session can't
# interrupt the upgrade.
#
# Usage: ./upgrade-12-to-13.sh [check|firewall|upgrade|verify|all]
#   check     show what was detected and the ruleset that would be used (no changes)
#   firewall  switch from iptables-persistent to nftables, with automatic rollback
#   upgrade   upgrade Debian 12 -> 13 (needs the firewall step done first)
#   verify    after the reboot: check forwarding, firewall, VPN, DNS
#   all       firewall, then upgrade (default)
#
# Optional environment overrides:
#   LAN_IF=eth1 WAN_IF=eth0 VPN_IF=nordlynx
#   EXTRA_TCP="8443 9000" EXTRA_UDP="853"   extra ports to allow on LAN/WAN
#   ROLLBACK_SECS=120                       firewall auto-rollback window

set -uo pipefail

### SETTINGS
VPN_IF="${VPN_IF:-nordlynx}"
ROLLBACK_SECS="${ROLLBACK_SECS:-120}"
EXTRA_TCP="${EXTRA_TCP:-}"
EXTRA_UDP="${EXTRA_UDP:-}"
TABLE="nord_router"
BACKUP_DIR="/root/nord-upgrade-backup"
RULES_V4="/etc/iptables/rules.v4"
NFT_CONF="/etc/nftables.conf"
SYSCTL_FILE="/etc/sysctl.d/99-router.conf"
SYSCTL_UNIT="/etc/systemd/system/load-sysctl.service"
ROLLBACK_SCRIPT="/root/nord-firewall-rollback.sh"
ROLLBACK_UNIT="nord-fw-rollback"

### OUTPUT
c_red='\e[1;31m'; c_grn='\e[1;32m'; c_yel='\e[1;33m'; c_cyn='\e[1;36m'; c_rst='\e[0m'
info()  { printf "${c_cyn}==>${c_rst} %s\n" "$*"; }
ok()    { printf "${c_grn} ok ${c_rst} %s\n" "$*"; }
warn()  { printf "${c_yel}warn${c_rst} %s\n" "$*" >&2; }
fail()  { printf "${c_red}FAIL${c_rst} %s\n" "$*" >&2; }
die()   { printf "${c_red}error:${c_rst} %s\n" "$*" >&2; exit 1; }

confirm() {
    local answer
    printf "${c_yel}%s${c_rst} [y/N] " "$1"
    read -r answer < /dev/tty || return 1
    [[ ${answer,,} == y || ${answer,,} == yes ]]
}

debian_major() { cut -d. -f1 /etc/debian_version 2>/dev/null; }

### DETECTION
detect_interfaces() {
    if [[ -z ${LAN_IF:-} && -f $RULES_V4 ]]; then
        LAN_IF=$(awk '/^-A PREROUTING/ && /CONNMARK/ {
            for (i = 1; i < NF; i++) if ($i == "-i") { print $(i+1); exit } }' "$RULES_V4")
    fi
    if [[ -z ${LAN_IF:-} && -f /etc/dnsmasq.conf ]]; then
        LAN_IF=$(awk -F= '/^[[:space:]]*interface=/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' /etc/dnsmasq.conf)
    fi
    if [[ -z ${WAN_IF:-} ]]; then
        WAN_IF=$(ip -4 route show default 2>/dev/null | awk -v vpn="$VPN_IF" '{
            for (i = 1; i < NF; i++) if ($i == "dev" && $(i+1) != vpn) { print $(i+1); exit } }')
    fi
    [[ -n ${LAN_IF:-} ]] || die "Couldn't detect the LAN interface. Run again with LAN_IF=<name>."
    [[ -n ${WAN_IF:-} ]] || die "Couldn't detect the WAN interface. Run again with WAN_IF=<name>."
    [[ $LAN_IF != "$WAN_IF" ]] || die "LAN and WAN interfaces are both '$LAN_IF'. Set LAN_IF/WAN_IF."
    ip link show "$LAN_IF" &>/dev/null || die "LAN interface '$LAN_IF' doesn't exist."
    ip link show "$WAN_IF" &>/dev/null || die "WAN interface '$WAN_IF' doesn't exist."
}

# Fills TCP_PORTS / UDP_PORTS with every service listening on a non-loopback address.
# Ports from 32768 up are ephemeral (client sockets), so they're skipped.
detect_services() {
    local proto addr port name line
    local -A tcp=() udp=()
    SERVICE_REPORT=()
    SKIPPED_PORTS=()
    while read -r proto addr line; do
        port=${addr##*:}
        addr=${addr%:*}
        [[ $port =~ ^[0-9]+$ ]] || continue
        case $addr in
            127.*|'[::1]'|*%lo|'[::ffff:127.'*) continue ;;
        esac
        [[ $proto == udp && $port == 68 ]] && continue   # DHCP client
        if (( port >= 32768 )); then
            SKIPPED_PORTS+=("$proto/$port")
            continue
        fi
        name=$(grep -o 'users:(("[^"]*"' <<< "$line" | cut -d'"' -f2)
        if [[ $proto == tcp && -z ${tcp[$port]:-} ]]; then
            tcp[$port]=1; SERVICE_REPORT+=("tcp/$port ${name:-?}")
        elif [[ $proto == udp && -z ${udp[$port]:-} ]]; then
            udp[$port]=1; SERVICE_REPORT+=("udp/$port ${name:-?}")
        fi
    done < <(list_listening)
    for port in $EXTRA_TCP; do [[ $port =~ ^[0-9]+$ ]] && { tcp[$port]=1; SERVICE_REPORT+=("tcp/$port (EXTRA_TCP)"); }; done
    for port in $EXTRA_UDP; do [[ $port =~ ^[0-9]+$ ]] && { udp[$port]=1; SERVICE_REPORT+=("udp/$port (EXTRA_UDP)"); }; done
    mapfile -t TCP_PORTS < <(printf '%s\n' "${!tcp[@]}" | sort -n)
    mapfile -t UDP_PORTS < <(printf '%s\n' "${!udp[@]}" | sort -n)
    [[ -z ${TCP_PORTS[0]:-} ]] && TCP_PORTS=()
    [[ -z ${UDP_PORTS[0]:-} ]] && UDP_PORTS=()
}

# netid, local address:port, process  (separate function so it can be tested)
list_listening() {
    ss -H -lntup 2>/dev/null | awk '{ print $1, $5, $7 }'
}

join_ports() { local IFS=,; printf '%s' "$*" | sed 's/,/, /g'; }

### RULESET
generate_ruleset() {
    local tcp_line="" udp_line=""
    (( ${#TCP_PORTS[@]} )) && tcp_line="        iifname { \$LAN_IF, \$WAN_IF } tcp dport { $(join_ports "${TCP_PORTS[@]}") } accept"
    (( ${#UDP_PORTS[@]} )) && udp_line="        iifname { \$LAN_IF, \$WAN_IF } udp dport { $(join_ports "${UDP_PORTS[@]}") } accept"
    cat <<EOF
#!/usr/sbin/nft -f
# nordlynx-router ruleset, generated by upgrade-12-to-13.sh on $(date -I)
#
# Everything is in its own table, so reloading this file
# (systemctl restart nftables) never touches the rules NordVPN adds itself.
# To allow another service later, add its port to the tcp/udp lines in "input".

define LAN_IF = "$LAN_IF"
define WAN_IF = "$WAN_IF"
define VPN_IF = "$VPN_IF"

# make reloads idempotent: create the table if it's missing, then delete it
table inet $TABLE
delete table inet $TABLE

table inet $TABLE {
    chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        iifname \$LAN_IF ct mark set 0xe1f1 comment "nord-router"
    }

    chain input {
        type filter hook input priority filter; policy drop;
        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop

        # nothing is offered on the VPN tunnel itself
        iifname \$VPN_IF drop

        # ping (OPNsense gateway monitoring)
        icmp type echo-request accept

        # services that were listening when this file was generated
${tcp_line:-        # (no TCP services found)}
${udp_line:-        # (no UDP services found)}

        # NordLynx (WireGuard) packets from Nord servers
        iifname \$WAN_IF udp sport 51820 accept
    }

    chain forward {
        type filter hook forward priority filter; policy drop;
        # Clients may arrive on either interface (e.g. OPNsense routing to the WAN-side
        # address), but they only ever leave through the tunnel: nothing leaks if the VPN drops
        iifname { \$LAN_IF, \$WAN_IF } oifname \$VPN_IF accept
        iifname \$VPN_IF oifname { \$LAN_IF, \$WAN_IF } ct state established,related accept
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname \$VPN_IF masquerade
    }
}
EOF
}

### FIREWALL STEP
firewall_done() {
    systemctl is-enabled --quiet nftables 2>/dev/null && nft list table inet "$TABLE" &>/dev/null
}

# Deletes exactly the rules listed in rules.v4 (NordVPN's own rules are untouched).
remove_iptables_router_rules() {
    local table="" line
    while IFS= read -r line; do
        case $line in
            \*[a-z]*) table=${line#\*} ;;
            -A\ *) [[ -n $table ]] && xargs -r iptables -t "$table" -D <<< "${line#-A }" &>/dev/null ;;
        esac
    done < "$RULES_V4"
}

write_rollback_script() {
    cat > "$ROLLBACK_SCRIPT" <<EOF
#!/bin/sh
# Restores the iptables-persistent setup saved by upgrade-12-to-13.sh
nft delete table inet $TABLE 2>/dev/null
iptables-restore -n < "$BACKUP_DIR/rules.v4"
if [ -f "$BACKUP_DIR/nftables.conf.orig" ]; then cp "$BACKUP_DIR/nftables.conf.orig" "$NFT_CONF"; else rm -f "$NFT_CONF"; fi
systemctl disable nftables 2>/dev/null
systemctl enable netfilter-persistent 2>/dev/null
date > "$BACKUP_DIR/ROLLED_BACK"
EOF
    chmod 0755 "$ROLLBACK_SCRIPT"
}

cancel_rollback_timer() {
    systemctl stop "$ROLLBACK_UNIT.timer" &>/dev/null
    systemctl reset-failed "$ROLLBACK_UNIT.service" &>/dev/null
}

show_rules_v4() {
    info "Router rules in $RULES_V4 (these are replaced):"
    grep -E '^(\*|-A)' "$RULES_V4" | sed 's/^/      /'
    if grep -qE '^:[^ ]+ - ' "$RULES_V4"; then
        warn "$RULES_V4 contains custom chains (possibly NordVPN rules saved while connected)."
        warn "They are not carried over; NordVPN re-creates its own rules when it connects."
        warn "If any are yours, port them from $BACKUP_DIR/rules.v4.translated.nft"
    fi
}

apply_firewall() {
    [[ -f $RULES_V4 ]] || die "$RULES_V4 not found; nothing to convert."
    command -v iptables >/dev/null || die "iptables isn't installed; can't remove the old rules safely."

    info "Installing nftables"
    DEBIAN_FRONTEND=noninteractive apt-get install -y nftables >/dev/null || die "Couldn't install nftables."

    mkdir -p "$BACKUP_DIR"
    cp -a "$RULES_V4" "$BACKUP_DIR/rules.v4"
    [[ -f $NFT_CONF && ! -f $BACKUP_DIR/nftables.conf.orig ]] && cp -a "$NFT_CONF" "$BACKUP_DIR/nftables.conf.orig"
    nft list ruleset > "$BACKUP_DIR/ruleset-before.nft" 2>/dev/null
    iptables-restore-translate -f "$RULES_V4" > "$BACKUP_DIR/rules.v4.translated.nft" 2>/dev/null

    local new="$BACKUP_DIR/nftables.conf.new"
    generate_ruleset > "$new"
    nft -c -f "$new" || die "The generated ruleset failed nft's check: $new"

    show_rules_v4
    echo
    info "New ruleset: $new"
    echo "      LAN=$LAN_IF  WAN=$WAN_IF  VPN=$VPN_IF"
    echo "      Allowed in on LAN and WAN (nothing on $VPN_IF):"
    printf '        %s\n' "${SERVICE_REPORT[@]}"
    (( ${#SKIPPED_PORTS[@]} )) && echo "      Skipped (ephemeral): ${SKIPPED_PORTS[*]}"
    echo "      Forwarding: $LAN_IF/$WAN_IF -> $VPN_IF only (traffic stops if the VPN is down)"
    echo
    warn "If a service is missing (e.g. AdGuard Home was stopped), answer no and re-run with it running, or use EXTRA_TCP/EXTRA_UDP."
    confirm "Switch to this ruleset now? It rolls back automatically after ${ROLLBACK_SECS}s unless you confirm." || die "Cancelled; nothing changed."

    write_rollback_script
    cancel_rollback_timer
    systemd-run --quiet --unit="$ROLLBACK_UNIT" --on-active="${ROLLBACK_SECS}s" /bin/sh "$ROLLBACK_SCRIPT" \
        || die "Couldn't schedule the rollback timer; nothing changed."

    remove_iptables_router_rules
    if ! nft -f "$new"; then
        /bin/sh "$ROLLBACK_SCRIPT"; cancel_rollback_timer
        die "Loading the ruleset failed; rolled back."
    fi
    install -m 0755 "$new" "$NFT_CONF"
    systemctl enable nftables &>/dev/null
    systemctl disable netfilter-persistent &>/dev/null

    echo
    info "New firewall is live. Check now that:"
    echo "      - a client behind OPNsense can still browse (through the VPN)"
    echo "      - OPNsense shows the Nord gateway as online"
    echo "      - DNS via AdGuard Home and its web UI still work"
    echo "      - this shell still responds"
    local answer
    printf "${c_yel}Type 'yes' within %ss to keep it:${c_rst} " "$((ROLLBACK_SECS - 10))"
    if read -r -t "$((ROLLBACK_SECS - 10))" answer < /dev/tty && [[ ${answer,,} == yes ]]; then
        cancel_rollback_timer
        ok "Firewall switched to nftables (old rules saved in $BACKUP_DIR)."
    else
        echo
        /bin/sh "$ROLLBACK_SCRIPT"; cancel_rollback_timer
        die "Not confirmed; rolled back to the iptables rules."
    fi
}

### SYSCTL
fix_sysctl() {
    if [[ ! -f $SYSCTL_FILE ]]; then
        {
            echo "# Router settings, moved from /etc/sysctl.conf by upgrade-12-to-13.sh"
            echo "# (Debian 13 no longer reads /etc/sysctl.conf)"
            grep -E '^[[:space:]]*[A-Za-z0-9_./-]+[[:space:]]*=' /etc/sysctl.conf 2>/dev/null
        } > "$SYSCTL_FILE"
    fi
    grep -qE '^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1' "$SYSCTL_FILE" \
        || echo 'net.ipv4.ip_forward = 1' >> "$SYSCTL_FILE"

    # systemd skips its own sysctl loading in unprivileged containers (/proc/sys is
    # read-only there), so load the router settings with a oneshot unit instead.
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
    systemctl enable load-sysctl.service &>/dev/null
    /sbin/sysctl -e -p "$SYSCTL_FILE" >/dev/null 2>&1
    ok "Forwarding settings now in $SYSCTL_FILE, loaded by load-sysctl.service"
}

### UPGRADE STEP
upgrade_os() {
    # Safe to re-run: if an earlier run stopped partway (e.g. a download failed while
    # the VPN reconnected), running it again finishes the remaining steps.
    local major resuming=false
    major=$(debian_major)
    case $major in
        12) ;;
        13) resuming=true ;;
        *)  die "This isn't Debian 12 or 13 (/etc/debian_version: $(cat /etc/debian_version 2>/dev/null))." ;;
    esac
    firewall_done || die "Do the firewall step first: $0 firewall"
    if [[ $resuming == true ]]; then
        info "Already on Debian 13; finishing any remaining upgrade steps."
    fi

    if [[ $resuming == false && -n ${SSH_CONNECTION:-} && -z ${TMUX:-} && -z ${STY:-} ]]; then
        warn "You're on SSH without tmux/screen. If the session drops mid-upgrade, dpkg is left half-done."
        warn "Safer: run it from a console ('pct enter <id>' for a container), or inside tmux."
        confirm "Continue anyway?" || die "Cancelled."
    fi
    local free_mb
    free_mb=$(df -Pm / | awk 'NR == 2 { print $4 }')
    (( free_mb < 1024 )) && warn "Only ${free_mb} MB free on /. The upgrade may need about 1 GB."
    [[ -n $(apt-mark showhold) ]] && warn "Held packages: $(apt-mark showhold | xargs). They may block the upgrade."
    if [[ $resuming == false ]]; then
        echo
        if [[ ${IS_LXC:-false} == true ]]; then
            warn "Before continuing: take a Proxmox snapshot, and make sure the Proxmox host is fully updated"
            warn "(older Proxmox versions refuse to start containers that report Debian 13)."
        else
            warn "Before continuing: take a snapshot or backup of this system."
        fi
        confirm "Snapshot or backup taken, and ready to upgrade to Debian 13?" || die "Cancelled."
    fi
    nordvpn status 2>/dev/null | grep -q "Status: Connected" \
        || warn "NordVPN isn't connected; with the kill switch on, downloads may fail. Connect first if they do."
    local retry="If a download failed, check 'nordvpn status', then re-run: $0 upgrade"

    if [[ ! -d $BACKUP_DIR/apt ]]; then   # keep the original bookworm sources on re-runs
        mkdir -p "$BACKUP_DIR/apt"
        cp -a /etc/apt/sources.list /etc/apt/sources.list.d "$BACKUP_DIR/apt/" 2>/dev/null
    fi
    local f
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [[ -f $f ]] && grep -q 'bookworm' "$f" && sed -i -E 's/\bbookworm\b/trixie/g' "$f" && echo "      updated $f"
    done

    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    local apt=(apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
    info "Updating package lists"
    apt-get update || die "apt-get update failed (sources backed up in $BACKUP_DIR/apt). $retry"
    dpkg --force-confdef --force-confold --configure -a || die "dpkg couldn't finish configuring packages. Fix the error above, then re-run: $0 upgrade"
    info "Minimal upgrade"
    "${apt[@]}" upgrade --without-new-pkgs || die "Minimal upgrade failed. $retry"
    info "Full upgrade"
    "${apt[@]}" full-upgrade || die "Full upgrade failed. $retry"

    info "Installing tools used by the router scripts"
    "${apt[@]}" install nftables bind9-dnsutils netcat-openbsd openssl ca-certificates >/dev/null \
        || warn "Couldn't install some tools; install them by hand later."
    info "Removing iptables-persistent (iptables itself stays; NordVPN may use it)"
    "${apt[@]}" remove iptables-persistent netfilter-persistent >/dev/null \
        || warn "Couldn't remove iptables-persistent; disable it: systemctl disable netfilter-persistent"

    fix_sysctl
    systemctl enable nftables &>/dev/null
    [[ -f /root/connect-nord.sh ]] && sed -i 's/sysetmctl/systemctl/g' /root/connect-nord.sh

    echo
    ok "Upgrade to Debian $(cat /etc/debian_version) finished."
    info "Next: reboot, then run: $0 verify"
    confirm "Reboot now?" && systemctl reboot
}

### VERIFY STEP
verify() {
    local failures=0 v
    check() { if eval "$2" &>/dev/null; then ok "$1"; else fail "$1"; failures=$((failures + 1)); fi; }

    v=$(cat /etc/debian_version 2>/dev/null)
    check "Debian 13 (found $v)" '[[ $(debian_major) == 13 ]]'
    check "IPv4 forwarding is on" '[[ $(sysctl -n net.ipv4.ip_forward) == 1 ]]'
    check "load-sysctl.service enabled" 'systemctl is-enabled --quiet load-sysctl.service'
    check "nftables enabled at boot" 'systemctl is-enabled --quiet nftables'
    check "router table loaded (inet $TABLE)" 'nft list table inet $TABLE'
    check "iptables-persistent not loading rules" '! systemctl is-enabled --quiet netfilter-persistent'
    check "NordVPN connected" 'nordvpn status | grep -q "Status: Connected"'
    check "$VPN_IF interface up" 'ip link show $VPN_IF | grep -q "UP"'
    check "internet reachable (ping 1.1.1.1)" 'ping -c1 -W5 1.1.1.1'
    # only check optional services that are switched on
    if systemctl is-enabled --quiet dnsmasq 2>/dev/null; then
        check "dnsmasq running" 'systemctl is-active --quiet dnsmasq'
    fi
    if systemctl cat AdGuardHome &>/dev/null; then
        check "AdGuard Home running" 'systemctl is-active --quiet AdGuardHome'
    fi
    if command -v dig &>/dev/null && ss -H -lnu 'sport = :53' | grep -q .; then
        check "DNS answers on this container" 'dig @127.0.0.1 example.com +time=3 +tries=1 +short | grep -q .'
    fi
    if systemctl is-enabled --quiet nordvpn-net-monitor 2>/dev/null; then
        check "monitor service running" 'systemctl is-active --quiet nordvpn-net-monitor'
    fi
    echo
    if (( failures )); then
        fail "$failures check(s) failed. Backups are in $BACKUP_DIR; your snapshot is the full fallback."
        return 1
    fi
    ok "All checks passed. Also confirm OPNsense shows the Nord gateway online."
}

### PREFLIGHT
preflight() {
    [[ $EUID -eq 0 ]] || die "Run as root."
    [[ -f /etc/debian_version ]] || die "This isn't Debian."
    local virt
    virt=$(systemd-detect-virt 2>/dev/null)
    [[ $virt == lxc ]] && IS_LXC=true || IS_LXC=false
    command -v nordvpn >/dev/null || warn "nordvpn command not found."
    info "Debian $(cat /etc/debian_version), virtualisation: ${virt:-none}"
}

show_check() {
    echo "      LAN=$LAN_IF  WAN=$WAN_IF  VPN=$VPN_IF"
    echo "      Services that would be allowed:"
    printf '        %s\n' "${SERVICE_REPORT[@]}"
    (( ${#SKIPPED_PORTS[@]} )) && echo "      Skipped (ephemeral): ${SKIPPED_PORTS[*]}"
    if firewall_done; then
        ok "Firewall step already done."
    elif [[ -f $RULES_V4 ]]; then
        show_rules_v4
    else
        warn "$RULES_V4 not found."
    fi
    echo
    info "Ruleset that would be installed:"
    generate_ruleset
}

### MAIN
main() {
    local step="${1:-all}"
    case $step in
        check)
            preflight; detect_interfaces; detect_services; show_check ;;
        firewall)
            preflight; detect_interfaces; detect_services
            if firewall_done; then ok "Firewall step already done."; else apply_firewall; fi ;;
        upgrade)
            preflight; upgrade_os ;;
        verify)
            verify ;;
        all)
            preflight; detect_interfaces; detect_services
            if firewall_done; then ok "Firewall step already done."; else apply_firewall; fi
            upgrade_os ;;
        -h|--help|help)
            sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//' ;;
        *)
            die "Unknown step '$step'. Use check, firewall, upgrade, verify or all." ;;
    esac
}

[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"
