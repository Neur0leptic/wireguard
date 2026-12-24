#!/bin/sh
# Dynamic DNS switching for WireGuard.

# A DNS server on this machine, such as Pi-hole, asked before the servers below: "127.0.0.1".
OWN_DNS=$(cat "${WIREGUARD_OWN_DNS_FILE:-/etc/wireguard/dns}" 2>/dev/null)
QUAD9_V4="${OWN_DNS:+$OWN_DNS }${WIREGUARD_FALLBACK_DNS:-9.9.9.9 149.112.112.112}"
MULLVAD_DNS="${OWN_DNS:+$OWN_DNS }${WIREGUARD_DNS:-100.64.0.23}"
RESOLV_CONF="${WIREGUARD_RESOLV_CONF:-/etc/resolv.conf}"
RESOLVED_DROPIN="${WIREGUARD_RESOLVED_DROPIN:-/etc/systemd/resolved.conf.d/wireguard.conf}"

get_phys_iface() {
    ip route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | head -1
}

set_dns_resolvectl() {
    local iface="$1"; shift
    resolvectl dns "$iface" "$@" 2>/dev/null
}

set_dns_resolvconf() {
    local iface="$1"; shift
    local servers="$*"
    for s in $servers; do
        echo "nameserver $s"
    done | resolvconf -a "tun.${iface}" -m 0 -x 2>/dev/null
}

set_dns_direct() {
    local servers="$*"
    > "$RESOLV_CONF"
    for s in $servers; do
        echo "nameserver $s"
    done >> "$RESOLV_CONF"
    echo "options edns0 trust-ad" >> "$RESOLV_CONF"
}

set_dns_direct_if_regular() {
    [ -L "$RESOLV_CONF" ] && return 0
    set_dns_direct "$@"
}

set_dns() {
    local iface="$1"; shift
    if command -v resolvectl >/dev/null 2>&1 && set_dns_resolvectl "$iface" "$@"; then
        return 0
    fi
    if command -v resolvconf >/dev/null 2>&1 && set_dns_resolvconf "$iface" "$@"; then
        return 0
    fi
    set_dns_direct "$@"
}

# One set of servers for the whole system, reached over whatever route is in force.
# systemd-resolved would also ask the servers that a network announces; the domain "~." makes it
# send every name to these.
set_dns_global() {
    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        mkdir -p "${RESOLVED_DROPIN%/*}" &&
            printf '[Resolve]\nDNS=%s\nDomains=~.\n' "$*" > "$RESOLVED_DROPIN" &&
            systemctl reload systemd-resolved || return 1
        set_dns_direct_if_regular "$@"
    else
        set_dns_direct "$@"
    fi
}

# Servers set for one interface count again.
drop_dns_global() {
    [ -e "$RESOLVED_DROPIN" ] || return 0
    rm -f "$RESOLVED_DROPIN"
    systemctl reload systemd-resolved 2>/dev/null
}

case "${1}" in
    global)
        shift
        [ $# -gt 0 ] || { echo "Usage: $0 global <server>..."; exit 1; }
        set_dns_global "$@" || { echo "Error: could not set DNS" >&2; exit 1; }
        echo "DNS: every interface -> $*"
        ;;
    up)
        IFACE="${2}"
        [ -z "$IFACE" ] && { echo "Usage: $0 up <interface>"; exit 1; }
        drop_dns_global
        set_dns "$IFACE" $MULLVAD_DNS
        set_dns_direct_if_regular $MULLVAD_DNS
        command -v resolvectl >/dev/null 2>&1 && \
            resolvectl default-route "$IFACE" yes 2>/dev/null && \
            resolvectl domain "$IFACE" "~." 2>/dev/null
        echo "DNS: $IFACE -> Mullvad ($MULLVAD_DNS)"
        ;;
    down)
        IFACE="${2}"
        PHYS=$(get_phys_iface)
        [ -z "$PHYS" ] && { echo "Error: no default route interface found"; exit 1; }

        if command -v resolvectl >/dev/null 2>&1; then
            resolvectl revert "$IFACE" 2>/dev/null
            set_dns "$PHYS" $QUAD9_V4
            set_dns_direct_if_regular $QUAD9_V4
        elif command -v resolvconf >/dev/null 2>&1; then
            resolvconf -d "tun.${IFACE}" 2>/dev/null
            set_dns_direct $QUAD9_V4
        else
            set_dns_direct $QUAD9_V4
        fi
        echo "DNS: $PHYS -> Quad9 ($QUAD9_V4)"
        ;;
    *)
        echo "Usage: $0 {up|down} <interface> | global <server>..."
        echo "  up   <iface>   - Set Mullvad DNS on WireGuard interface"
        echo "  down <iface>   - Revert, set Quad9 on physical interface"
        echo "  global <dns>   - Use these servers for every interface"
        exit 1
        ;;
esac
