#!/bin/sh

CONFIG_DIR="${WIREGUARD_CONFIG_DIR:-/etc/wireguard}"
CGROUP_NAME="wireguard-exclude"
CGROUP_PATH="${WIREGUARD_CGROUP_PATH:-/sys/fs/cgroup/${CGROUP_NAME}}"
NFT_TABLE="wg-exclude"
LAN_NFT_TABLE="wg-lan"
LAN_NFT_SET="blocked_subnets"
DNS_NFT_TABLE="wg-dns"
MULLVAD_DNS="${WIREGUARD_DNS:-100.64.0.23}"

get_default_iface() {
    # An unplugged cable's route stays listed, marked dead; the kernel no longer uses it.
    ip route show default 2>/dev/null |
        awk '{for(i=1;i<=NF;i++) if($i=="dead") next; for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' |
        head -1
}

PHYS_IFACE="$(get_default_iface)"
LAST_FILE="${WIREGUARD_LAST_FILE:-/var/cache/wireguard-last.conf}"
RELAYS_JSON="${WIREGUARD_RELAYS_JSON:-/var/cache/mullvad-relays.json}"
LAN_FILE="${WIREGUARD_LAN_FILE:-/var/cache/wireguard-lan}"
IPV6_ALLOWED_FILE="${WIREGUARD_IPV6_ALLOWED_FILE:-${CONFIG_DIR}/ipv6-allowed-ifaces}"
RULE_PRIORITY_FILE="${WIREGUARD_RULE_PRIORITY_FILE:-${CONFIG_DIR}/rule-priority}"
FAILOVER_FILE="${WIREGUARD_FAILOVER_FILE:-${CONFIG_DIR}/failover}"
FALLBACK_FILE="${WIREGUARD_FALLBACK_FILE:-${CONFIG_DIR}/fallback}"
GATEWAY_FILE="${WIREGUARD_GATEWAY_FILE:-${CONFIG_DIR}/gateway}"
ACCOUNT_FILE="${WIREGUARD_ACCOUNT_FILE:-${CONFIG_DIR}/account}"
EXPIRY_FILE="${WIREGUARD_EXPIRY_FILE:-/var/cache/mullvad-expiry}"
STATE_FILE="${WIREGUARD_STATE_FILE:-/run/wireguard-exit}"
CHECK_LOG="${WIREGUARD_CHECK_LOG:-/var/log/wireguard-check.log}"
LOCK_FILE="${WIREGUARD_LOCK_FILE:-/run/wireguard.lock}"
PROBE_IFACE="wgprobe"
PROBE_WAIT="${WIREGUARD_PROBE_WAIT:-2}"
CHECK_TARGETS="9.9.9.9 1.1.1.1"
PING_WAIT=3
GATEWAY_WAIT="${WIREGUARD_GATEWAY_WAIT:-10}"
# The mark and table wg-quick gives the tunnel; the tunnel's own packets carry the mark.
WG_FWMARK=51820
API_URL="${WIREGUARD_API_URL:-https://api.mullvad.net}"
SSH_COMMAND="${WIREGUARD_SSH:-ssh}"
DNS_HELPER="${WIREGUARD_DNS_HELPER:-/usr/local/bin/wireguard-dns.sh}"
FALLBACK_DNS="${WIREGUARD_FALLBACK_DNS:-9.9.9.9 149.112.112.112}"
# With a gateway: the mark of excluded programs, which the own server's tunnel has a routing rule
# for, and the cgroups of programs that may leave only through Mullvad or use the bare line.
EXCLUDE_FWMARK=51821
ONLY_CGROUP_NAME="mullvad-only"
ONLY_CGROUP_PATH="${WIREGUARD_ONLY_CGROUP_PATH:-/sys/fs/cgroup/${ONLY_CGROUP_NAME}}"
ONLY_NFT_TABLE="wg-mullvad-only"
DIRECT_CGROUP_NAME="wireguard-direct"
DIRECT_CGROUP_PATH="${WIREGUARD_DIRECT_CGROUP_PATH:-/sys/fs/cgroup/${DIRECT_CGROUP_NAME}}"
NETWORK_TIMEOUT="${WIREGUARD_NETWORK_TIMEOUT:-30}"
NETWORKD_DROPIN="${WIREGUARD_NETWORKD_DROPIN:-/etc/systemd/networkd.conf.d/wireguard.conf}"
NETWORKD_DROPIN_TEXT="[Network]
ManageForeignRoutingPolicyRules=no"
USER_WIREGUARD_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/wireguard"
REMOTE_FILE="${WIREGUARD_REMOTE_FILE:-${USER_WIREGUARD_DIR}/remote}"
REMOTE_COMMAND="${WIREGUARD_REMOTE_COMMAND:-doas /usr/local/bin/wireguard.sh}"

if [ -n "${WIREGUARD_DEVICE_JSON:-}" ]; then
    DEVICE_JSON="$WIREGUARD_DEVICE_JSON"
elif [ -r "${USER_WIREGUARD_DIR}/device.json" ]; then
    DEVICE_JSON="${USER_WIREGUARD_DIR}/device.json"
else
    DEVICE_JSON="${CONFIG_DIR}/device.json"
fi

if [ -n "${WIREGUARD_DEFAULT_RELAY_FILE:-}" ]; then
    DEFAULT_RELAY_FILE="$WIREGUARD_DEFAULT_RELAY_FILE"
elif [ -r "${USER_WIREGUARD_DIR}/default-relay" ]; then
    DEFAULT_RELAY_FILE="${USER_WIREGUARD_DIR}/default-relay"
else
    DEFAULT_RELAY_FILE="${CONFIG_DIR}/default-relay"
fi

if [ -n "${WIREGUARD_PRIVILEGE_CMD+x}" ]; then
    DOAS_CMD="$WIREGUARD_PRIVILEGE_CMD"
elif [ "$(id -u)" -eq 0 ]; then
    DOAS_CMD=""
elif command -v doas >/dev/null 2>&1; then
    DOAS_CMD="doas"
else
    DOAS_CMD="sudo"
fi

ns() {
    notify-send "WireGuard" "${1}" 2>/dev/null || true
}

menu() {
    tmp="/tmp/rofi_wg_$$"
    cat > "$tmp"

    x=$(awk -F'\0' '{print length($1)}' "$tmp" | sort -rn | head -1)
    [ -z "$x" ] && x=10

    chk=$(printf '%s' "${1}" | awk '{print length($0)}')
    [ "$x" -lt "$chk" ] && x="$chk"

    x=$((x + 15))

    [ "$x" -lt 30 ] && x=30
    [ "$x" -gt 100 ] && x=100

    cat "$tmp" | rofi -dmenu -i -show-icons -p "${1}" -theme-str "window { width: ${x}ch; }"
    rm -f "$tmp"
}

# The Mullvad tunnel. Other WireGuard interfaces, such as a pipe to an own server, are left
# alone; wg prints all interface names on one line.
active_iface() {
    for wg_iface in $($DOAS_CMD wg show interfaces 2>/dev/null); do
        case "$wg_iface" in
            *-wg-*) echo "$wg_iface"; return 0 ;;
        esac
    done
    echo ""
}

# Interfaces that keep IPv6 next to the tunnel, such as tailscale0 or a pipe to an own
# server, listed in IPV6_ALLOWED_FILE; the IPv6 kill rule drops every other interface.
wg_ipv6_allow_extra() {
    [ -r "$IPV6_ALLOWED_FILE" ] || return 0
    # Not "iface": callers such as wg_nft_up keep their interface in that variable.
    for allowed_iface in $(cat "$IPV6_ALLOWED_FILE"); do
        case "$allowed_iface" in
            *[!A-Za-z0-9_.-]*) echo "Skipping invalid interface name in $IPV6_ALLOWED_FILE: $allowed_iface" >&2; continue ;;
        esac
        $DOAS_CMD nft "add element ip6 ipv6-kill allowed_ifaces { \"$allowed_iface\" }" 2>/dev/null || true
    done
}

save_last() {
    echo "${1}" | $DOAS_CMD tee "$LAST_FILE" >/dev/null
}

read_last() {
    cat "$LAST_FILE" 2>/dev/null || echo ""
}

read_default() {
    cat "$DEFAULT_RELAY_FILE" 2>/dev/null || echo ""
}

gen_config() {
    hostname="$1"
    path="${CONFIG_DIR}/${hostname}.conf"

    privkey=$($DOAS_CMD jq -r '.logged_in.device.wg_data.private_key' "$DEVICE_JSON") || return 1
    addr4=$($DOAS_CMD jq -r '.logged_in.device.wg_data.addresses.ipv4_address' "$DEVICE_JSON")
    addr6=$($DOAS_CMD jq -r '.logged_in.device.wg_data.addresses.ipv6_address' "$DEVICE_JSON")
    pubkey=$($DOAS_CMD jq -r --arg h "$hostname" '.[] | select(.hostname == $h) | .pubkey' "$RELAYS_JSON")
    endpoint=$($DOAS_CMD jq -r --arg h "$hostname" '.[] | select(.hostname == $h) | .ipv4_addr_in' "$RELAYS_JSON")

    [ -z "$pubkey" ] || [ "$pubkey" = "null" ] && { echo "Relay not found: $hostname" >&2; return 1; }
    [ -z "$endpoint" ] || [ "$endpoint" = "null" ] && { echo "Relay endpoint not found: $hostname" >&2; return 1; }
    [ -z "$privkey" ] || [ "$privkey" = "null" ] && { echo "Device private key not found" >&2; return 1; }
    [ -z "$addr4" ] || [ "$addr4" = "null" ] && { echo "Device IPv4 address not found" >&2; return 1; }
    [ -z "$addr6" ] || [ "$addr6" = "null" ] && { echo "Device IPv6 address not found" >&2; return 1; }

    old_umask=$(umask)
    umask 077
    $DOAS_CMD tee "$path" >/dev/null << INNER_EOF
[Interface]
PrivateKey = ${privkey}
Address = ${addr4}
Address = ${addr6}
PostUp = ${DNS_HELPER} up %i
PostDown = ${DNS_HELPER} down %i

[Peer]
PublicKey = ${pubkey}
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = ${endpoint}:51820
PersistentKeepalive = 25
INNER_EOF
    ret=$?
    umask "$old_umask"
    [ "$ret" -eq 0 ] || return 1
    $DOAS_CMD chmod 600 "$path" || return 1
}

# wg-quick adds its two routing rules without a priority, so the kernel puts them above all
# other rules, also above Tailscale's (5210-5270) and above a pipe's own source rule. With a
# number in rule-priority they move to that priority and the next. The new rules are added
# before the old ones are deleted, so traffic never leaves outside the tunnel.
wg_rules_place() {
    [ -r "$RULE_PRIORITY_FILE" ] || return 0
    rule_pref=$(cat "$RULE_PRIORITY_FILE")
    case "$rule_pref" in
        ''|*[!0-9]*) echo "Invalid priority in $RULE_PRIORITY_FILE: $rule_pref" >&2; return 1 ;;
    esac
    rule_fwmark=$($DOAS_CMD wg show "$1" fwmark 2>/dev/null)
    case "$rule_fwmark" in
        ''|off) echo "$1 has no fwmark, so wg-quick added no rules to move" >&2; return 1 ;;
    esac
    rule_table=$((rule_fwmark))
    for rule_proto in -4 -6; do
        rule_list=$(ip $rule_proto rule show 2>/dev/null)
        rule_main_old=$(printf '%s\n' "$rule_list" | awk '$2 == "from" && $3 == "all" && $4 == "lookup" &&
            $5 == "main" && $6 == "suppress_prefixlength" && $7 == "0" { sub(":", "", $1); print $1 }')
        rule_tunnel_old=$(printf '%s\n' "$rule_list" | awk -v t="$rule_table" '$2 == "not" && $3 == "from" &&
            $4 == "all" && $5 == "fwmark" && $7 == "lookup" && $8 == t { sub(":", "", $1); print $1 }')
        # A profile without addresses of this family has no rules for it.
        [ -n "$rule_tunnel_old" ] || continue
        $DOAS_CMD ip $rule_proto rule add pref "$rule_pref" table main suppress_prefixlength 0 || return 1
        $DOAS_CMD ip $rule_proto rule add pref $((rule_pref + 1)) not fwmark "$rule_table" table "$rule_table" || return 1
        for rule_old in $rule_main_old; do
            [ "$rule_old" = "$rule_pref" ] ||
                $DOAS_CMD ip $rule_proto rule del pref "$rule_old" table main suppress_prefixlength 0 || return 1
        done
        for rule_old in $rule_tunnel_old; do
            [ "$rule_old" = $((rule_pref + 1)) ] ||
                $DOAS_CMD ip $rule_proto rule del pref "$rule_old" not fwmark "$rule_table" table "$rule_table" || return 1
        done
    done
}

wg_nft_up() {
    iface="$1"
    fwmark=$($DOAS_CMD wg show "$iface" fwmark 2>/dev/null)
    [ -z "$fwmark" ] || [ "$fwmark" = "off" ] && fwmark="51820"

    wg_cgroup_setup || return 1
    wg_dns_firewall_up || return 1
    $DOAS_CMD nft "add element ip6 ipv6-kill allowed_ifaces { \"$iface\" }" 2>/dev/null || true

    $DOAS_CMD nft -f - << INNER_EOF
table inet $NFT_TABLE {
    chain mark_exclude {
        type route hook output priority filter - 1; policy accept;
        socket cgroupv2 level 1 "${CGROUP_NAME}" ip daddr != ${MULLVAD_DNS} ct mark set 0x00000f41 meta mark set ${fwmark}
        socket cgroupv2 level 1 "${CGROUP_NAME}" meta nfproto ipv6 ct mark set 0x00000f41 meta mark set ${fwmark}
    }
    chain nat_postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ct mark 0x00000f41 oifname != "lo" masquerade
    }
}
INNER_EOF
}

wg_nft_down() {
    wg_dns_firewall_down
    $DOAS_CMD nft flush set ip6 ipv6-kill allowed_ifaces 2>/dev/null || true
    wg_ipv6_allow_extra
    $DOAS_CMD nft delete table inet $NFT_TABLE 2>/dev/null || true
}

# Lets DNS out only to the given servers, by default Mullvad's.
wg_dns_firewall_up() {
    dns_allowed=$(printf '%s, ' "${@:-$MULLVAD_DNS}")
    dns_allowed="{ ${dns_allowed%, } }"
    $DOAS_CMD nft -f - << INNER_EOF
table inet $DNS_NFT_TABLE
flush table inet $DNS_NFT_TABLE
table inet $DNS_NFT_TABLE {
    chain output {
        type filter hook output priority filter; policy accept;
        oifname "lo" accept comment "A DNS server on this machine; what it asks others passes the rules below"
        udp dport 53 ip daddr $dns_allowed accept
        tcp dport 53 ip daddr $dns_allowed accept
        udp dport 53 drop
        tcp dport 53 drop
        udp dport 853 drop
        tcp dport 853 drop
    }
}
INNER_EOF
}

wg_dns_firewall_down() {
    $DOAS_CMD nft delete table inet $DNS_NFT_TABLE 2>/dev/null || true
}

wg_quick_down() {
    iface="$1"
    tmp=$(mktemp) || return 1
    if ! $DOAS_CMD wg-quick down "$iface" >"$tmp" 2>&1; then
        cat "$tmp"
        rm -f "$tmp"
        return 1
    fi
    cat "$tmp"
    rm -f "$tmp"
}

# systemd-networkd deletes routing rules it did not create whenever it reconfigures a link, as
# after a short cable drop. wg-quick's rules carry all traffic into the tunnel; without them it
# leaves through the physical link, outside the VPN. networkd reads the setting only when it starts.
wg_networkd_keep_rules() {
    systemctl is-active --quiet systemd-networkd 2>/dev/null || return 0
    [ "$(cat "$NETWORKD_DROPIN" 2>/dev/null)" = "$NETWORKD_DROPIN_TEXT" ] && return 0
    if $DOAS_CMD mkdir -p "${NETWORKD_DROPIN%/*}" &&
        printf '%s\n' "$NETWORKD_DROPIN_TEXT" | $DOAS_CMD tee "$NETWORKD_DROPIN" >/dev/null &&
        $DOAS_CMD systemctl restart systemd-networkd; then
        wg_wait_network || true
        return 0
    fi
    echo "WARNING: Could not configure systemd-networkd; a link drop may bypass the VPN." >&2
    ns "Warning: a link drop may bypass the VPN (networkd setup failed)"
}

wg_connect() {
    profile="$1"
    [ -z "$profile" ] && return 1

    gen_config "$profile" || { ns "Config not found: ${profile}"; return 1; }

    current=$(active_iface)
    if [ -n "$current" ]; then
        if [ "$current" = "$profile" ]; then
            ns "Already connected to ${profile}"
            return 0
        fi
        if ! wg_quick_down "$current"; then
            ns "Disconnect failed: ${current}"
            return 1
        fi
        wg_nft_down
    fi

    wg_networkd_keep_rules
    wg_dns_firewall_up || return 1
    tmp=$(mktemp) || return 1
    if ! $DOAS_CMD wg-quick up "$profile" >"$tmp" 2>&1; then
        cat "$tmp"
        rm -f "$tmp"
        wg_dns_firewall_down
        ns "Connect failed: ${profile}"
        return 1
    fi
    cat "$tmp"
    rm -f "$tmp"
    if ! wg_rules_place "$profile"; then
        wg_quick_down "$profile" >/dev/null 2>&1 || true
        ns "Connect failed: routing rules"
        return 1
    fi
    if ! wg_nft_up "$profile"; then
        wg_quick_down "$profile" >/dev/null 2>&1 || true
        ns "Connect failed: nft setup"
        return 1
    fi

    save_last "$profile"
    ns "Connected to ${profile}"
}

# Locations as "Country - City (relays)", one per line.
wg_countries() {
    # Bridges have no WireGuard key, so they cannot be connected.
    $DOAS_CMD jq -r '
      [.[] | select(.active and (.type // "wireguard") == "wireguard") |
        (.country_name // .country_code) + " - " + (.city_name // .city_code)
      ] | group_by(.) | .[] | "\(.[0]) (\(length))"' "$RELAYS_JSON" 2>/dev/null | sort
}

# Active relays of one location, given as "Country - City".
wg_servers() {
    $DOAS_CMD jq -r --arg k "$1" '
      [.[] | select(.active and (.type // "wireguard") == "wireguard" and
        ((.country_name // .country_code) + " - " + (.city_name // .city_code)) == $k
      ) | .hostname] | .[]' "$RELAYS_JSON" 2>/dev/null | sort
}

wg_connect_menu() {
    countries=$(wg_countries)
    [ -z "$countries" ] && { ns "No relays available"; return 1; }

    sel=$(echo "$countries" | menu "Select country")
    [ -z "$sel" ] && return

    key=$(echo "$sel" | sed 's/ ([0-9]*)$//')

    current=$(active_iface)
    servers=$(wg_servers "$key")

    [ -z "$servers" ] && { ns "No servers for this location"; return 1; }

    if [ -n "$current" ]; then
        servers=$(echo "$servers" | sed "s/^${current}$/${current}  (connected)/")
    fi

    hostname=$(echo "$servers" | menu "Select server")
    [ -z "$hostname" ] && return

    hostname=$(echo "$hostname" | sed 's/  (connected)$//')

    wg_connect "$hostname"
}

wg_disconnect() {
    current=$(active_iface)
    [ -z "$current" ] && { ns "Already disconnected"; return; }

    if ! wg_quick_down "$current"; then
        ns "Disconnect failed: ${current}"
        return 1
    fi
    wg_nft_down
    ns "Disconnected ${current}"
}

wg_reconnect() {
    last=$(read_last)
    current=$(active_iface)

    if [ -z "$last" ] && [ -z "$current" ]; then
        echo "No previous connection to reconnect"
        return 0
    fi

    target="${last:-$current}"

    if [ -n "$current" ]; then
        if ! wg_quick_down "$current"; then
            ns "Disconnect failed: ${current}"
            return 1
        fi
        wg_nft_down
    fi

    gen_config "$target" || { ns "Reconnect failed: could not generate config"; return 1; }

    wg_networkd_keep_rules
    wg_dns_firewall_up || return 1
    tmp=$(mktemp) || return 1
    if ! $DOAS_CMD wg-quick up "$target" >"$tmp" 2>&1; then
        cat "$tmp"
        rm -f "$tmp"
        wg_dns_firewall_down
        ns "Reconnect failed: wg-quick"
        return 1
    fi
    cat "$tmp"
    rm -f "$tmp"
    if ! wg_rules_place "$target"; then
        wg_quick_down "$target" >/dev/null 2>&1 || true
        ns "Reconnect failed: routing rules"
        return 1
    fi
    if ! wg_nft_up "$target"; then
        wg_quick_down "$target" >/dev/null 2>&1 || true
        ns "Reconnect failed: nft setup"
        return 1
    fi

    ns "Reconnected to ${target}"
}

wg_wait_network() {
    elapsed=0
    while :; do
        PHYS_IFACE="$(get_default_iface)"
        [ -n "$PHYS_IFACE" ] && return 0
        if [ "$elapsed" -ge "$NETWORK_TIMEOUT" ]; then
            echo "No default network route after ${NETWORK_TIMEOUT}s" >&2
            return 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
}

wg_autoconnect() {
    wg_wait_network || { ns "Auto-connect failed: network unavailable"; return 1; }

    if [ -n "$(read_last)" ]; then
        wg_reconnect
        return $?
    fi

    target=$(read_default)
    if [ -n "$target" ]; then
        wg_connect "$target"
        return $?
    fi

    wg_reconnect
}

wg_status() {
    ifaces=$(active_iface)
    if [ -z "$ifaces" ]; then
        ns "WireGuard: Disconnected"
        echo "WireGuard: Disconnected"
        return
    fi
    for iface in $ifaces; do
        info=$($DOAS_CMD wg show "$iface" 2>&1)
        ns "${info}"
        echo "${info}"
    done
}

wg_lan_subnet() {
    ip -o -f inet addr show "$PHYS_IFACE" 2>/dev/null | awk '{print $4; exit}'
}

wg_lan_is_allowed() {
    [ ! -f "$LAN_FILE" ] || [ "$(cat "$LAN_FILE")" != "blocked" ]
}

wg_lan_nft_setup() {
    $DOAS_CMD nft list table inet $LAN_NFT_TABLE >/dev/null 2>&1 || \
        $DOAS_CMD nft add table inet $LAN_NFT_TABLE || return 1

    $DOAS_CMD nft list set inet $LAN_NFT_TABLE $LAN_NFT_SET >/dev/null 2>&1 || \
        $DOAS_CMD nft add set inet $LAN_NFT_TABLE $LAN_NFT_SET '{ type ipv4_addr; flags interval; }' || return 1

    $DOAS_CMD nft list chain inet $LAN_NFT_TABLE output >/dev/null 2>&1 || \
        $DOAS_CMD nft add chain inet $LAN_NFT_TABLE output '{ type filter hook output priority filter; policy accept; }' || return 1

    $DOAS_CMD nft -f - << INNER_EOF
flush chain inet $LAN_NFT_TABLE output
add rule inet $LAN_NFT_TABLE output ip daddr @$LAN_NFT_SET drop
INNER_EOF

    $DOAS_CMD nft flush set inet $LAN_NFT_TABLE $LAN_NFT_SET 2>/dev/null || true
    if [ -f "$LAN_FILE" ] && [ "$(cat "$LAN_FILE")" = "blocked" ]; then
        subnet=$(wg_lan_subnet)
        [ -n "$subnet" ] && $DOAS_CMD nft "add element inet $LAN_NFT_TABLE $LAN_NFT_SET { $subnet }" 2>/dev/null || true
    fi
}

wg_lan_allow() {
    wg_lan_nft_setup || { ns "LAN allow failed"; return 1; }
    $DOAS_CMD nft flush set inet $LAN_NFT_TABLE $LAN_NFT_SET 2>/dev/null || true
    echo "allowed" | $DOAS_CMD tee "$LAN_FILE" >/dev/null
    ns "LAN allowed"
}

wg_lan_block() {
    subnet=$(wg_lan_subnet)
    [ -z "$subnet" ] && { ns "Could not detect local subnet"; return 1; }
    wg_lan_nft_setup || { ns "LAN block failed"; return 1; }
    $DOAS_CMD nft flush set inet $LAN_NFT_TABLE $LAN_NFT_SET 2>/dev/null || true
    $DOAS_CMD nft "add element inet $LAN_NFT_TABLE $LAN_NFT_SET { $subnet }" || return 1
    echo "blocked" | $DOAS_CMD tee "$LAN_FILE" >/dev/null
    ns "LAN blocked: ${subnet}"
}

wg_lan_toggle() {
    if wg_lan_is_allowed; then
        wg_lan_block
    else
        wg_lan_allow
    fi
}

wg_update_warning() {
    echo "WARNING: Relay update failed: $1. Keeping the existing relay list." >&2
    ns "Relay update failed: $1. Using cached relays."
}

wg_update() {
    echo "Fetching relay list from Mullvad API..."
    tmp=$(mktemp) || { wg_update_warning "Could not create download file"; return 1; }
    if ! curl -fsS "https://api.mullvad.net/www/relays/all/" -o "$tmp"; then
        rm -f "$tmp"
        wg_update_warning "Download failed"
        return 1
    fi
    if ! count=$(jq -er '
        if type == "array" and length > 0 and
            all(.[]; type == "object" and
                (.hostname | type == "string" and length > 0) and
                (.active | type == "boolean"))
        then [.[] | select(.active)] | length
        else error("Invalid relay list")
        end' "$tmp" 2>/dev/null); then
        rm -f "$tmp"
        wg_update_warning "Invalid relay list received"
        return 1
    fi

    # Stage beside the cache so the final rename is atomic, even across filesystems.
    cache_tmp=$($DOAS_CMD mktemp "${RELAYS_JSON}.XXXXXX") || {
        rm -f "$tmp"
        wg_update_warning "Could not create relay cache file"
        return 1
    }
    if ! $DOAS_CMD cp "$tmp" "$cache_tmp" || ! $DOAS_CMD mv "$cache_tmp" "$RELAYS_JSON"; then
        $DOAS_CMD rm -f "$cache_tmp"
        rm -f "$tmp"
        wg_update_warning "Could not save relay list"
        return 1
    fi
    rm -f "$tmp"
    echo "Updated: ${count} active relays saved to $RELAYS_JSON"
    ns "Relay list updated: ${count} servers"
}

# Root runs that change the tunnel share one lock, so the minute check and a command from the
# menu never change it at the same time; a command waits for a running check, which is short.
# A run through doas or sudo locks in its root run.
wg_lock() {
    [ -z "$DOAS_CMD" ] || return 0
    command -v flock >/dev/null 2>&1 || return 0
    [ -w "$LOCK_FILE" ] || [ -w "${LOCK_FILE%/*}" ] || return 0
    exec 9>>"$LOCK_FILE"
    flock "$@" 9
}

wg_log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" | $DOAS_CMD tee -a "$CHECK_LOG" >/dev/null
}

# The check's state: mode (mullvad, line, vps, down or error), relay and since when. A change
# writes one log line.
wg_state_change() {
    state_old=$(cat "$STATE_FILE" 2>/dev/null)
    case "$state_old" in
        "$1 ${2:--} "*) return 0 ;;
    esac
    printf '%s %s %s\n' "$1" "${2:--}" "$(date +%s)" | $DOAS_CMD tee "$STATE_FILE" >/dev/null
    wg_log "$3"
}

# Up when any target answers through the interface within PING_WAIT seconds.
wg_ping() {
    ping_iface="$1"
    shift
    for ping_target in "$@"; do
        ping -n -q -c 1 -w "$PING_WAIT" -I "$ping_iface" "$ping_target" >/dev/null 2>&1 && return 0
    done
    return 1
}

# Asks a relay for a WireGuard handshake from a separate interface without addresses or routes,
# so no traffic passes through it. Relays answer only keys of paid Mullvad devices.
wg_probe() {
    probe_pubkey=$($DOAS_CMD jq -r --arg h "$1" '.[] | select(.hostname == $h) | .pubkey' "$RELAYS_JSON" 2>/dev/null)
    probe_endpoint=$($DOAS_CMD jq -r --arg h "$1" '.[] | select(.hostname == $h) | .ipv4_addr_in' "$RELAYS_JSON" 2>/dev/null)
    [ -n "$probe_pubkey" ] && [ "$probe_pubkey" != "null" ] || return 1
    [ -n "$probe_endpoint" ] && [ "$probe_endpoint" != "null" ] || return 1
    probe_handshake=0
    $DOAS_CMD ip link del "$PROBE_IFACE" 2>/dev/null
    $DOAS_CMD ip link add "$PROBE_IFACE" type wireguard 2>/dev/null || return 1
    # The key reaches wg on stdin, never on a command line.
    if $DOAS_CMD jq -r '.logged_in.device.wg_data.private_key' "$DEVICE_JSON" |
            $DOAS_CMD wg set "$PROBE_IFACE" private-key /dev/stdin fwmark "$WG_FWMARK" \
                peer "$probe_pubkey" endpoint "${probe_endpoint}:51820" persistent-keepalive 25 &&
        $DOAS_CMD ip link set "$PROBE_IFACE" up; then
        sleep "$PROBE_WAIT"
        probe_handshake=$($DOAS_CMD wg show "$PROBE_IFACE" latest-handshakes 2>/dev/null | awk '{ print $2; exit }')
    fi
    $DOAS_CMD ip link del "$PROBE_IFACE" 2>/dev/null
    [ "${probe_handshake:-0}" -gt 0 ] 2>/dev/null
}

# Relays to try after $1, best first. Each FAILOVER_FILE line names a place (a country code, or
# country and city codes such as de-fra) and how many of its relays to try; a line skips the
# places of the lines before it. Mullvad's own servers come before rented ones. Without the
# file, three others in the city of $1 are tried. No regular expressions: Gentoo builds jq
# without them by default.
wg_candidates() {
    if [ -r "$FAILOVER_FILE" ]; then
        candidate_lines=$(sed 's/#.*//; s/[[:space:]]/ /g' "$FAILOVER_FILE")
    else
        candidate_lines="$(printf '%s' "$1" | cut -d- -f1,2) 3"
    fi
    printf '%s\n' "$candidate_lines" | $DOAS_CMD jq -nRr --arg skip "$1" --slurpfile relays "$RELAYS_JSON" '
        def located($place): ($place | split("-")) as $p
            | .country_code == $p[0] and ($p[1] == null or .city_code == $p[1]);
        [inputs | [split(" ")[] | select(length > 0)] | select(length > 0)] as $lines
        | [$relays[0][] | select(.active == true and (.type // "wireguard") == "wireguard" and
            .hostname != $skip)] as $usable
        | reduce range(0; $lines | length) as $i ([];
            . as $chosen
            | ($lines[:$i] | map(.[0])) as $before
            | . + ([$usable[] | select(located($lines[$i][0]))
                    | select(. as $r | all($before[]; . as $b | $r | located($b) | not))
                    | select(.hostname | IN($chosen[]) | not)]
                | sort_by([(if .owned == true then 0 else 1 end), .hostname])
                | .[:($lines[$i][1] // "1" | tonumber)]
                | map(.hostname)))
        | .[]' 2>/dev/null
}

# A relay is used when it answers the handshake and then carries traffic.
wg_try() {
    wg_probe "$1" || return 1
    wg_connect "$1" >/dev/null 2>&1 || return 1
    wg_ping "$1" $CHECK_TARGETS
}

# The first line with content of a file in CONFIG_DIR, which only root can read.
wg_config_line() {
    $DOAS_CMD cat "$1" 2>/dev/null | sed 's/#.*//' | awk 'NF { print; exit }'
}

# The own server that carries traffic while Mullvad is down, from FALLBACK_FILE: its interface,
# an address that answers through it, the routing table that leads into it and a free rule
# priority before rule-priority; the next priority is used too. Returns 1 without the file and
# 2 when it is invalid.
wg_fallback_read() {
    fb_iface="" fb_addr="" fb_table="" fb_pref=""
    fb_line=$(wg_config_line "$FALLBACK_FILE")
    [ -n "$fb_line" ] || return 1
    read -r fb_iface fb_addr fb_table fb_pref fb_extra <<INNER_EOF
$fb_line
INNER_EOF
    case "$fb_iface" in
        ''|*[!A-Za-z0-9_.-]*) fb_iface="" ;;
    esac
    case "$fb_addr" in
        ''|*[!0-9A-Fa-f.:]*) fb_iface="" ;;
    esac
    case "$fb_table" in
        ''|*[!0-9]*) fb_iface="" ;;
    esac
    case "$fb_pref" in
        ''|*[!0-9]*) fb_iface="" ;;
    esac
    [ -z "$fb_extra" ] || fb_iface=""
    if [ -z "$fb_iface" ]; then
        echo "Expected 'interface address table priority' in $FALLBACK_FILE" >&2
        return 2
    fi
}

# A tunnel sends to the address and port its last packet came from. Some home routers hand on
# such a packet with another source port. The tunnel then sends to a port where nobody listens
# and never comes back on its own, so the check sets the address from the interface's
# configuration again. A name is left alone: looking it up could hold up the check.
wg_endpoint_keep() {
    [ -n "$1" ] || return 0
    keep_conf="${CONFIG_DIR}/${1}.conf"
    keep_peer=$($DOAS_CMD sed -n 's/^[[:space:]]*PublicKey[[:space:]]*=[[:space:]]*//p' "$keep_conf" 2>/dev/null | head -1)
    keep_addr=$($DOAS_CMD sed -n 's/^[[:space:]]*Endpoint[[:space:]]*=[[:space:]]*//p' "$keep_conf" 2>/dev/null | head -1)
    case "$keep_addr" in
        ''|*[!][0-9A-Fa-f.:]*) return 0 ;;
    esac
    keep_now=$($DOAS_CMD wg show "$1" endpoints 2>/dev/null | awk '{ print $2; exit }')
    [ -n "$keep_now" ] && [ "$keep_now" != "$keep_addr" ] || return 0
    $DOAS_CMD wg set "$1" peer "$keep_peer" endpoint "$keep_addr"
}

wg_fallback_active() {
    ip -4 rule show 2>/dev/null | awk -v p="$((fb_pref + 1)):" '$1 == p { found = 1 } END { exit !found }'
}

# The first rule keeps the main table's own routes, such as the LAN, ahead of the own server; it
# skips only main's default route, as wg-quick's rule does. It says suppress_prefixlength 1
# because "wg-quick down" deletes every rule with "table main suppress_prefixlength 0", and
# main holds no /1 routes. The second rule sends the rest into the own server's table.
wg_fallback_enter() {
    for fb_proto in -4 -6; do
        $DOAS_CMD ip $fb_proto rule add pref "$fb_pref" table main suppress_prefixlength 1 || return 1
        $DOAS_CMD ip $fb_proto rule add pref $((fb_pref + 1)) not fwmark "$WG_FWMARK" table "$fb_table" || return 1
    done
}

# Run after the tunnel is up: its rules carry the traffic once these are gone.
wg_fallback_leave() {
    [ -n "$fb_iface" ] || wg_fallback_read 2>/dev/null || return 0
    for fb_proto in -4 -6; do
        $DOAS_CMD ip $fb_proto rule del pref $((fb_pref + 1)) not fwmark "$WG_FWMARK" table "$fb_table" 2>/dev/null
        $DOAS_CMD ip $fb_proto rule del pref "$fb_pref" table main suppress_prefixlength 1 2>/dev/null
    done
    return 0
}

# While the own server carries the traffic, relays are tried from the last one on; the first
# that answers and carries traffic takes over. wg_connect and wg_disconnect set "current", so
# the check keeps its own names.
wg_check_return() {
    check_iface=$(active_iface)
    if [ -n "$check_iface" ] && wg_ping "$check_iface" $CHECK_TARGETS; then
        wg_fallback_leave
        wg_state_change mullvad "$check_iface" "Mullvad $check_iface answers again; $fb_iface rules removed"
        return 0
    fi
    check_from=$(read_last)
    [ -n "$check_from" ] || check_from=$(read_default)
    for check_relay in $(printf '%s\n' "$check_from"; wg_candidates "$check_from"); do
        if wg_try "$check_relay"; then
            wg_fallback_leave
            wg_state_change mullvad "$check_relay" "Mullvad answers again; connected to $check_relay, $fb_iface rules removed"
            return 0
        fi
        # A relay that answers the handshake but carries nothing goes down again.
        [ -z "$(active_iface)" ] || wg_disconnect >/dev/null 2>&1
    done
    wg_state_change vps - "No Mullvad relay answers; traffic leaves through $fb_iface"
}

wg_check() {
    wg_fallback_read 2>/dev/null
    if [ $? -eq 2 ]; then
        wg_state_change error - "Invalid $FALLBACK_FILE; nothing checked"
        return 1
    fi
    wg_endpoint_keep "$fb_iface"
    if [ -n "$fb_iface" ] && wg_fallback_active; then
        wg_check_return
        return
    fi

    check_iface=$(active_iface)
    wg_endpoint_keep "$check_iface"
    if [ -n "$check_iface" ] && wg_ping "$check_iface" $CHECK_TARGETS; then
        wg_state_change mullvad "$check_iface" "Mullvad $check_iface answers"
        return 0
    fi

    # When the own server does not answer either, the home line is down and no relay would help.
    if [ -n "$fb_iface" ] && ! wg_ping "$fb_iface" "$fb_addr"; then
        wg_state_change line "$check_iface" "Neither ${check_iface:-Mullvad} nor $fb_iface answers; home line down, nothing changed"
        return 0
    fi

    # Without a tunnel the last relay is tried first; a tunnel that stopped answering is not.
    if [ -n "$check_iface" ]; then
        check_list=$(wg_candidates "$check_iface")
    else
        check_from=$(read_last)
        [ -n "$check_from" ] || check_from=$(read_default)
        check_list=$(printf '%s\n' "$check_from"; wg_candidates "$check_from")
    fi
    for check_relay in $check_list; do
        wg_try "$check_relay" || continue
        if [ -n "$check_iface" ]; then
            wg_state_change mullvad "$check_relay" "Mullvad $check_iface stopped answering; switched to $check_relay"
        else
            wg_state_change mullvad "$check_relay" "No Mullvad tunnel was up; connected to $check_relay"
        fi
        return 0
    done

    if [ -z "$fb_iface" ]; then
        wg_state_change down "$check_iface" "No Mullvad relay answers; no fallback configured"
        return 1
    fi
    # The own server's rules come first, so traffic moves there before the dead tunnel goes down.
    if ! wg_fallback_enter; then
        wg_fallback_leave
        wg_state_change error - "Could not add the routing rules for $fb_iface"
        return 1
    fi
    [ -z "$(active_iface)" ] || wg_disconnect >/dev/null 2>&1
    wg_state_change vps - "No Mullvad relay answers; traffic leaves through $fb_iface"
}

# The machine that is this one's way out, such as a home server in a Tailscale network, from
# GATEWAY_FILE: the interface that leads to it and its address there. It answers DNS as well.
# With this file no Mullvad tunnel runs here, and the own server from FALLBACK_FILE carries the
# traffic while the gateway does not answer. Returns 1 without the file.
wg_gateway_mode() {
    gw_iface="" gw_addr=""
    gw_line=$(wg_config_line "$GATEWAY_FILE")
    [ -n "$gw_line" ] || return 1
    read -r gw_iface gw_addr gw_extra <<INNER_EOF
$gw_line
INNER_EOF
    case "$gw_iface" in
        *[!A-Za-z0-9_.-]*) gw_addr="" ;;
    esac
    case "$gw_addr" in
        *[!0-9.]*) gw_addr="" ;;
    esac
    if [ -z "$gw_addr" ] || [ -n "$gw_extra" ]; then
        echo "Expected 'interface address' in $GATEWAY_FILE" >&2
        exit 1
    fi
    if ! wg_fallback_read; then
        echo "A gateway needs the own server in $FALLBACK_FILE too" >&2
        exit 1
    fi
}

# Adds a routing rule of the family gw_proto unless its priority is taken.
wg_gateway_rule() {
    printf '%s\n' "$gw_rules" | grep -q "^$1:" && return 0
    $DOAS_CMD ip $gw_proto rule add pref "$@"
}

# The kill switch: three routing rules after Tailscale's (5210-5270), so they also hold while
# tailscaled is not running. First the main table's own routes, such as the LAN, but not its
# default route; then the own server's table; then "unreachable". Only packets with the tunnels'
# mark, which are encrypted already, get as far as the bare line.
wg_gateway_rules_up() {
    # Replies to tailscaled carry its mark again. The reverse path filter must look at the mark,
    # or it drops them while no tunnel is up yet, as wg-quick does for its own.
    [ "$(sysctl -n net.ipv4.conf.all.src_valid_mark 2>/dev/null)" = 1 ] ||
        $DOAS_CMD sysctl -q -w net.ipv4.conf.all.src_valid_mark=1
    for gw_proto in -4 -6; do
        gw_rules=$(ip $gw_proto rule show 2>/dev/null)
        wg_gateway_rule "$fb_pref" table main suppress_prefixlength 1 &&
            wg_gateway_rule $((fb_pref + 1)) not fwmark "$WG_FWMARK" table "$fb_table" &&
            wg_gateway_rule $((fb_pref + 2)) not fwmark "$WG_FWMARK" unreachable || return 1
    done
}

wg_gateway_rules_down() {
    for gw_proto in -4 -6; do
        for gw_pref in $((fb_pref + 2)) $((fb_pref + 1)) "$fb_pref"; do
            $DOAS_CMD ip $gw_proto rule del pref "$gw_pref" 2>/dev/null
        done
    done
    return 0
}

# Excluded programs get a mark that leads into the own server's tunnel, direct ones the mark that
# leads to the bare line; the LAN and the mesh stay reachable for both. Programs in the third
# cgroup may leave only through the gateway and carry DSCP 3 there, which tells it to send them
# through Mullvad or not at all.
wg_gateway_nft_up() {
    wg_cgroup_setup || return 1
    $DOAS_CMD nft -f - << INNER_EOF
table inet $NFT_TABLE
delete table inet $NFT_TABLE
table inet $NFT_TABLE {
    chain mark_exclude {
        type route hook output priority filter - 1; policy accept;
        meta mark ${WG_FWMARK} accept comment "A tunnel's own packets still belong to the program; marked anew they would circle"
        ip daddr { 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } accept
        ip6 daddr { ::1, fc00::/7, fe80::/10, ff00::/8 } accept
        socket cgroupv2 level 1 "${CGROUP_NAME}" meta mark set ${EXCLUDE_FWMARK}
        socket cgroupv2 level 1 "${DIRECT_CGROUP_NAME}" ct mark set 0x00000f43 meta mark set ${WG_FWMARK}
    }
    chain nat_postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "$fb_iface" masquerade
        ct mark 0x00000f43 masquerade
    }
}
table inet $ONLY_NFT_TABLE
delete table inet $ONLY_NFT_TABLE
table inet $ONLY_NFT_TABLE {
    chain output {
        type filter hook output priority filter; policy accept;
        socket cgroupv2 level 1 "${ONLY_CGROUP_NAME}" ct mark set 0x00000f42 goto only
        ct mark 0x00000f42 goto only
    }
    # The mark also finds packets the kernel sends for a connection without its socket.
    chain only {
        oifname "lo" accept
        oifname "$gw_iface" ip dscp set 3 accept
        oifname "$gw_iface" ip6 dscp set 3 accept
        drop
    }
}
INNER_EOF
}

# A program never starts in one of the cgroups without the rules that belong to it.
wg_gateway_nft_ready() {
    $DOAS_CMD nft list table inet $ONLY_NFT_TABLE >/dev/null 2>&1 || wg_gateway_nft_up
}

# Whether internet traffic goes to the gateway now.
wg_gateway_used() {
    ip -4 route get 9.9.9.9 2>/dev/null | grep -q " dev $gw_iface "
}

# Without an address Tailscale keeps only the routes to its own devices, and the routing rules
# above send everything else to the own server.
wg_gateway_select() {
    if [ -n "$1" ]; then
        $DOAS_CMD timeout 10 tailscale set --exit-node="$1" --exit-node-allow-lan-access=true
    else
        $DOAS_CMD timeout 10 tailscale set --exit-node=
    fi
}

wg_gateway_dns() {
    wg_dns_firewall_up "$@" && $DOAS_CMD "$DNS_HELPER" global "$@"
}

wg_gateway_state() {
    cut -d' ' -f1 "$STATE_FILE" 2>/dev/null
}

# Like wg_check, for a machine with a gateway. The gateway has its own check for Mullvad.
wg_gateway_check() {
    gw_state=$(wg_gateway_state)
    # Disconnected by hand: nothing comes back on its own before the next start.
    [ "$gw_state" != "off" ] || return 0
    wg_endpoint_keep "$fb_iface"
    if ! wg_gateway_rules_up; then
        wg_state_change error - "Could not add the routing rules"
        return 1
    fi
    if wg_ping "$gw_iface" "$gw_addr"; then
        if ! wg_gateway_used && ! wg_gateway_select "$gw_addr"; then
            wg_state_change error - "Could not select $gw_addr as the way out"
            return 1
        fi
        [ "$gw_state" = "gateway" ] || wg_gateway_dns "$gw_addr"
        wg_state_change gateway "$gw_addr" "Gateway $gw_addr answers; traffic leaves through it"
    elif PING_WAIT=3 && wg_ping "$fb_iface" "$fb_addr"; then
        if wg_gateway_used && ! wg_gateway_select ""; then
            wg_state_change error - "Gateway $gw_addr does not answer, but its route stays"
            return 1
        fi
        [ "$gw_state" = "vps" ] || wg_gateway_dns $FALLBACK_DNS
        wg_state_change vps - "Gateway $gw_addr does not answer; traffic leaves through $fb_iface"
    else
        wg_state_change line - "Neither $gw_addr nor $fb_iface answers; line down, nothing changed"
    fi
}

wg_gateway_connect() {
    wg_networkd_keep_rules
    # The rules come first: from here on nothing leaves over the bare line.
    if ! wg_gateway_rules_up || ! wg_gateway_nft_up; then
        wg_state_change error - "Connect failed: routing or nft rules"
        return 1
    fi
    $DOAS_CMD rm -f "$STATE_FILE"
    # Right after a start Tailscale needs a few seconds until it can reach the gateway.
    timeout 10 tailscale wait 2>/dev/null
    wg_gateway_check
}

# The last resort, for example for a hotel's login page: traffic leaves without any tunnel until
# the next connect or start.
wg_gateway_disconnect() {
    wg_gateway_select ""
    wg_gateway_rules_down
    wg_dns_firewall_down
    $DOAS_CMD "$DNS_HELPER" global $FALLBACK_DNS
    wg_state_change off - "Disconnected by hand; traffic leaves without a tunnel"
}

# Runs connect or disconnect as root, where it takes the lock, and reports to the user.
wg_gateway_run() {
    if [ -n "$DOAS_CMD" ]; then
        $DOAS_CMD "$0" "$1"
    else
        wg_lock || return 1
        "wg_gateway_$1"
    fi
    gw_status=$?
    ns "Way out: $(wg_gateway_text)"
    return "$gw_status"
}

wg_gateway_info() {
    echo "Host: $(uname -n)"
    echo "Exit: $(wg_gateway_text)"
    if [ -r "$STATE_FILE" ]; then
        read -r info_mode info_relay info_since < "$STATE_FILE"
        echo "Since: $(date -d "@$info_since" '+%Y-%m-%d %H:%M' 2>/dev/null)"
    fi
}

wg_gateway_text() {
    case "$(wg_gateway_state)" in
        gateway) echo "gateway $gw_addr" ;;
        vps) echo "$fb_iface (gateway down)" ;;
        line) echo "none (line down)" ;;
        off) echo "bare line (disconnected)" ;;
        *) echo "unknown, see $CHECK_LOG" ;;
    esac
}

# Days until the cached paid-until date; negative once it has passed.
wg_expiry_days() {
    expiry_date=$(cat "$EXPIRY_FILE" 2>/dev/null) || return 1
    expiry_epoch=$(date -d "$expiry_date" +%s 2>/dev/null) || return 1
    expiry_left=$((expiry_epoch - $(date +%s)))
    if [ "$expiry_left" -lt 0 ]; then
        echo $(((expiry_left - 86399) / 86400))
    else
        echo $((expiry_left / 86400))
    fi
}

wg_info() {
    echo "Host: $(uname -n)"
    wg_fallback_read 2>/dev/null
    current=$(active_iface)
    if [ -n "$fb_iface" ] && wg_fallback_active; then
        echo "Exit: $fb_iface (Mullvad down)"
    elif [ -n "$current" ]; then
        echo "Exit: Mullvad $current"
    else
        echo "Exit: none (disconnected)"
    fi
    if [ -r "$STATE_FILE" ]; then
        read -r info_mode info_relay info_since < "$STATE_FILE"
        case "$info_mode" in
            mullvad) info_text="Mullvad answers" ;;
            line) info_text="home line down" ;;
            vps) info_text="Mullvad down, traffic through ${fb_iface:-the own server}" ;;
            down) info_text="Mullvad down" ;;
            *) info_text="check failed, see $CHECK_LOG" ;;
        esac
        info_when=$(date -d "@$info_since" '+%Y-%m-%d %H:%M' 2>/dev/null)
        echo "Check: $info_text since $info_when"
    fi
    if [ -n "$current" ]; then
        info_handshake=$($DOAS_CMD wg show "$current" latest-handshakes 2>/dev/null | awk '{ print $2; exit }')
        if [ "${info_handshake:-0}" -gt 0 ] 2>/dev/null; then
            echo "Handshake: $(($(date +%s) - info_handshake)) s ago"
        fi
    fi
    if info_days=$(wg_expiry_days); then
        info_paid=$(date -d "$(cat "$EXPIRY_FILE")" '+%Y-%m-%d')
        if [ "$info_days" -lt 0 ]; then
            echo "Paid until: $info_paid (expired)"
        else
            echo "Paid until: $info_paid ($info_days days left)"
        fi
    fi
    [ -e "$RELAYS_JSON" ] && echo "Relay list: $(date -r "$RELAYS_JSON" '+%Y-%m-%d %H:%M')"
    return 0
}

# Reads the account number from the terminal without echo, or from stdin, and keeps it readable
# by root only. It never appears on a command line.
wg_account_set() {
    if [ -t 0 ]; then
        printf 'Mullvad account number: ' >&2
        stty -echo 2>/dev/null
        IFS= read -r account_input
        stty echo 2>/dev/null
        echo >&2
    else
        IFS= read -r account_input
    fi
    account_input=$(printf '%s' "$account_input" | sed 's/[ -]//g')
    case "$account_input" in
        ''|*[!0-9]*) echo "Not a Mullvad account number" >&2; return 1 ;;
    esac
    [ ${#account_input} -eq 16 ] || { echo "A Mullvad account number has 16 digits" >&2; return 1; }
    old_umask=$(umask)
    umask 077
    printf '%s\n' "$account_input" | $DOAS_CMD tee "$ACCOUNT_FILE" >/dev/null
    account_status=$?
    umask "$old_umask"
    account_input=""
    [ "$account_status" -eq 0 ] && $DOAS_CMD chmod 600 "$ACCOUNT_FILE" || return 1
    echo "Saved to $ACCOUNT_FILE"
    wg_account
}

# Signs in with the account number and saves the paid-until date, the way Mullvad's app does:
# POST auth/v1/token, then GET accounts/v1/accounts/me. Number and token reach curl on stdin.
wg_account() {
    account_number=$($DOAS_CMD cat "$ACCOUNT_FILE" 2>/dev/null)
    [ -n "$account_number" ] || { echo "No account number; run wireguard.sh account-set" >&2; return 1; }
    account_token=$(printf '{"account_number":"%s"}' "$account_number" |
        curl -fsS --max-time 20 -H 'Content-Type: application/json' --data @- "$API_URL/auth/v1/token" |
        jq -er '.access_token' 2>/dev/null)
    account_status=$?
    account_number=""
    [ "$account_status" -eq 0 ] || { echo "Mullvad sign-in failed" >&2; return 1; }
    account_expiry=$(printf 'header = "Authorization: Bearer %s"\n' "$account_token" |
        curl -fsS --max-time 20 -K - "$API_URL/accounts/v1/accounts/me" |
        jq -er '.expiry' 2>/dev/null)
    account_status=$?
    account_token=""
    if [ "$account_status" -ne 0 ] || ! date -d "$account_expiry" +%s >/dev/null 2>&1; then
        echo "Could not read the paid-until date" >&2
        return 1
    fi
    expiry_tmp=$($DOAS_CMD mktemp "${EXPIRY_FILE}.XXXXXX") || return 1
    if ! printf '%s\n' "$account_expiry" | $DOAS_CMD tee "$expiry_tmp" >/dev/null ||
        ! $DOAS_CMD chmod 644 "$expiry_tmp" || ! $DOAS_CMD mv -f "$expiry_tmp" "$EXPIRY_FILE"; then
        $DOAS_CMD rm -f "$expiry_tmp"
        echo "Could not save $EXPIRY_FILE" >&2
        return 1
    fi
    echo "Mullvad paid until $(date -d "$account_expiry" '+%Y-%m-%d') ($(wg_expiry_days) days left)"
}

# Runs wireguard.sh on the machine named in REMOTE_FILE; each argument stays one word there.
wg_remote() {
    remote_cmd="$REMOTE_COMMAND"
    for remote_arg in "$@"; do
        remote_cmd="$remote_cmd '$(printf '%s' "$remote_arg" | sed "s/'/'\\\\''/g")'"
    done
    $SSH_COMMAND -o BatchMode=yes -o ConnectTimeout=5 "$REMOTE_TARGET" "$remote_cmd"
}

wg_remote_run() {
    if wg_remote "$@" >/dev/null 2>&1; then
        case "$1" in
            connect) ns "${remote_host}: connected to $2" ;;
            reconnect) ns "${remote_host}: reconnected" ;;
            update) ns "${remote_host}: relay list updated" ;;
        esac
    else
        case "$1" in
            connect) ns "${remote_host}: connect to $2 failed" ;;
            reconnect) ns "${remote_host}: reconnect failed" ;;
            update) ns "${remote_host}: relay update failed" ;;
        esac
    fi
}

wg_remote_connect_menu() {
    countries=$(wg_remote countries 2>/dev/null)
    [ -z "$countries" ] && { ns "${remote_host}: no relays available"; return 1; }
    sel=$(printf '%s\n' "$countries" | menu "Select country")
    [ -z "$sel" ] && return
    key=$(printf '%s\n' "$sel" | sed 's/ ([0-9]*)$//')
    servers=$(wg_remote servers "$key" 2>/dev/null)
    [ -z "$servers" ] && { ns "${remote_host}: no servers for this location"; return 1; }
    current=${remote_exit#Mullvad }
    servers=$(printf '%s\n' "$servers" | awk -v c="$current" '$0 == c { $0 = $0 "  (connected)" } { print }')
    hostname=$(printf '%s\n' "$servers" | menu "Select server")
    [ -z "$hostname" ] && return
    wg_remote_run connect "${hostname%  (connected)}"
}

# Asks the machine in REMOTE_FILE for its state and builds the menu's prompt from it.
wg_remote_read() {
    REMOTE_TARGET=$(sed 's/#.*//' "$REMOTE_FILE" | awk 'NF { print $1; exit }')
    [ -z "$REMOTE_TARGET" ] && { ns "No SSH destination in $REMOTE_FILE"; return 1; }
    if ! remote_info=$(wg_remote info 2>/dev/null); then
        ns "Cannot reach ${REMOTE_TARGET}"
        return 1
    fi
    remote_host=$(printf '%s\n' "$remote_info" | sed -n 's/^Host: //p')
    remote_host=${remote_host:-$REMOTE_TARGET}
    remote_exit=$(printf '%s\n' "$remote_info" | sed -n 's/^Exit: //p')
    remote_days=$(printf '%s\n' "$remote_info" | sed -n 's/^Paid until: .*(\([0-9]*\) days left)$/\1/p')
    prompt="VPN ${remote_host}: ${remote_exit}"
    if printf '%s\n' "$remote_info" | grep -q '^Paid until: .*(expired)$'; then
        prompt="${prompt} - Mullvad expired"
    elif [ -n "$remote_days" ] && [ "$remote_days" -le 7 ]; then
        prompt="${prompt} - ${remote_days} days left"
    fi
}

wg_remote_choice() {
    case "$1" in
        "Connect") wg_remote_connect_menu ;;
        "Reconnect") wg_remote_run reconnect ;;
        "Update Relays") wg_remote_run update ;;
        "Status") ns "$remote_info"; wg_menu ;;
    esac
}

# The menu for a shared exit on another machine, such as a home server, through SSH. Disconnect
# and the LAN switch are left out: there they would cut or change every user's traffic.
wg_remote_menu() {
    wg_remote_read || return 1
    choice=$(printf '%s\n' "Connect" "Reconnect" "Update Relays" "Status" | menu "$prompt")
    wg_remote_choice "$choice"
}

# With a gateway its menu comes first, while it answers, and this machine's switches follow.
wg_gateway_menu() {
    gw_state=$(wg_gateway_state)
    items=""
    prompt="VPN: $(wg_gateway_text)"
    if [ "$gw_state" = "gateway" ] && [ -r "$REMOTE_FILE" ] && wg_remote_read; then
        items="Connect
Reconnect
Update Relays
Status
"
    fi
    if [ "$gw_state" = "off" ]; then
        items="${items}This machine: Connect"
    else
        items="${items}This machine: Disconnect"
    fi
    if wg_lan_is_allowed; then
        items="${items}
LAN: Block"
    else
        items="${items}
LAN: Allow"
    fi
    choice=$(printf '%s\n' "$items" | menu "$prompt")
    case "$choice" in
        "This machine: Connect") wg_gateway_run connect ;;
        "This machine: Disconnect") wg_gateway_run disconnect ;;
        "LAN: Allow"|"LAN: Block") wg_lan_toggle; wg_menu ;;
        *) wg_remote_choice "$choice" ;;
    esac
}

wg_menu() {
    if wg_gateway_mode; then
        wg_gateway_menu
        return
    fi
    if [ -r "$REMOTE_FILE" ]; then
        wg_remote_menu
        return
    fi
    current=$(active_iface)

    items="Connect
Reconnect"

    if [ -n "$current" ]; then
        items="${items}
Disconnect"
    fi

    if wg_lan_is_allowed; then
        items="${items}
LAN: Block"
    else
        items="${items}
LAN: Allow"
    fi

    items="${items}
Update Relays
Status"

    if [ -n "$current" ]; then
        prompt="VPN (${current})"
    else
        prompt="VPN"
    fi

    choice=$(echo "$items" | menu "$prompt")
    [ -z "$choice" ] && return

    case "$choice" in
        "Connect") wg_connect_menu ;;
        "Reconnect") wg_reconnect ;;
        "Disconnect") wg_disconnect ;;
        "LAN: Allow"|"LAN: Block") wg_lan_toggle; wg_menu ;;
        "Update Relays") wg_update ;;
        "Status") wg_status; wg_menu ;;
    esac
}

wg_ipv6_kill_setup() {
    $DOAS_CMD nft list table ip6 ipv6-kill >/dev/null 2>&1 || \
        $DOAS_CMD nft add table ip6 ipv6-kill || return 1

    $DOAS_CMD nft list set ip6 ipv6-kill allowed_ifaces >/dev/null 2>&1 || \
        $DOAS_CMD nft add set ip6 ipv6-kill allowed_ifaces '{ type ifname; }' || return 1

    $DOAS_CMD nft list chain ip6 ipv6-kill output >/dev/null 2>&1 || \
        $DOAS_CMD nft add chain ip6 ipv6-kill output '{ type filter hook output priority filter; policy drop; }' || return 1

    # With a gateway the tunnels' own packets, WireGuard's and tailscaled's, may use IPv6 too.
    kill_extra=""
    [ -z "$gw_iface" ] || kill_extra="add element ip6 ipv6-kill allowed_ifaces { \"$gw_iface\", \"$fb_iface\" }
add rule ip6 ipv6-kill output meta mark $WG_FWMARK accept
add rule ip6 ipv6-kill output meta mark & 0x00ff0000 == 0x00080000 accept
add rule ip6 ipv6-kill output icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } accept"
    $DOAS_CMD nft -f - << INNER_EOF || return 1
flush chain ip6 ipv6-kill output
add rule ip6 ipv6-kill output oifname @allowed_ifaces accept
add rule ip6 ipv6-kill output oifname "lo" accept
$kill_extra
INNER_EOF
    wg_ipv6_allow_extra
}

wg_cgroup_setup() {
    wg_ipv6_kill_setup || return 1
    wg_lan_nft_setup || return 1
    if [ ! -d "/sys/fs/cgroup" ]; then
        $DOAS_CMD mkdir -p /sys/fs/cgroup || return 1
    fi
    if ! grep -q "cgroup2" /proc/mounts; then
        $DOAS_CMD mount -t cgroup2 none /sys/fs/cgroup 2>/dev/null || true
    fi
    if [ ! -d "$CGROUP_PATH" ]; then
        $DOAS_CMD mkdir -p "$CGROUP_PATH" || return 1
    fi
    if [ -n "$gw_iface" ]; then
        $DOAS_CMD mkdir -p "$ONLY_CGROUP_PATH" "$DIRECT_CGROUP_PATH" || return 1
    fi
}

# Replaces this script with a command that runs in the cgroup $1.
wg_exec_in() {
    exec_cgroup=$1
    shift
    echo $$ | $DOAS_CMD tee "${exec_cgroup}/cgroup.procs" >/dev/null || return 1
    exec "$@"
}

wg_exclude() {
    [ $# -eq 0 ] && { echo "Usage: wireguard.sh exclude <command> [args...]"; return 1; }

    if wg_gateway_mode; then
        wg_gateway_nft_ready || return 1
    else
        wg_cgroup_setup || return 1
    fi

    wg_exec_in "$CGROUP_PATH" "$@"
}

# For programs that may use the bare line, outside every tunnel. Without a gateway excluded
# programs do that already.
wg_direct() {
    [ $# -eq 0 ] && { echo "Usage: wireguard.sh direct <command> [args...]"; return 1; }

    wg_gateway_mode || { wg_exclude "$@"; return; }
    wg_gateway_nft_ready || return 1
    wg_exec_in "$DIRECT_CGROUP_PATH" "$@"
}

# For programs that must never show another address than Mullvad's, such as a torrent client. A
# local tunnel already carries everything, so without a gateway the program just starts.
wg_mullvad_only() {
    [ $# -eq 0 ] && { echo "Usage: wireguard.sh mullvad-only <command> [args...]"; return 1; }

    wg_gateway_mode || exec "$@"
    wg_gateway_nft_ready || return 1
    wg_exec_in "$ONLY_CGROUP_PATH" "$@"
}

wg_setup() {
    wg_cgroup_setup || { echo "Setup failed"; return 1; }
    echo "Setup complete. Usage:"
    echo "  wireguard.sh                    - VPN menu"
    echo "  wireguard.sh connect <hostname> - Connect to Mullvad relay"
    echo "  wireguard.sh disconnect         - Disconnect"
    echo "  wireguard.sh reconnect          - Reconnect to last server"
    echo "  wireguard.sh autoconnect        - Wait for network and reconnect"
    echo "  wireguard.sh status             - Show connection info"
    echo "  wireguard.sh update             - Update relays list from API"
    echo "  wireguard.sh exclude <cmd>      - Run outside VPN via cgroups"
    echo "  wireguard.sh direct <cmd>       - Run over the bare line, also behind a gateway"
    echo "  wireguard.sh mullvad-only <cmd> - Run a program that may leave only through Mullvad"
    echo "  wireguard.sh lan-allow          - Allow local subnet access"
    echo "  wireguard.sh lan-block          - Block local subnet access"
    echo "  wireguard.sh lan-toggle         - Toggle local subnet access"
    echo "  wireguard.sh check              - Test the tunnel; switch relays or fall back"
    echo "  wireguard.sh info               - Show exit, check state and paid-until date"
}

# With a gateway the tunnel commands mean the way to it.
case "${1}" in
    status|-s|connect|disconnect|reconnect|autoconnect|check|info|gateway-rules)
        if wg_gateway_mode; then
            PING_WAIT=$GATEWAY_WAIT
            case "${1}" in
                status|-s) wg_gateway_info; ns "$(wg_gateway_info)" ;;
                connect)
                    [ -z "${2}" ] || { echo "Relays are chosen on the gateway, $gw_addr" >&2; exit 1; }
                    wg_gateway_run connect ;;
                reconnect) wg_gateway_run connect ;;
                # At boot the network and tailscaled may still need a moment.
                autoconnect) PING_WAIT=$NETWORK_TIMEOUT; wg_gateway_run connect ;;
                disconnect) wg_gateway_run disconnect ;;
                check) wg_lock -n || exit 0; wg_gateway_check ;;
                info) wg_gateway_info ;;
                gateway-rules) wg_gateway_rules_up ;;
            esac
            exit
        fi ;;
esac

case "${1}" in
    status|-s) wg_status ;;
    connect) wg_lock || exit 1; wg_connect "${2}" && wg_fallback_leave ;;
    disconnect) wg_lock || exit 1; wg_disconnect ;;
    reconnect) wg_lock || exit 1; wg_reconnect && wg_fallback_leave ;;
    autoconnect) wg_lock || exit 1; wg_autoconnect ;;
    check) wg_lock -n || exit 0; wg_check ;;
    info) wg_info ;;
    countries) wg_countries ;;
    servers) wg_servers "${2}" ;;
    account) wg_account ;;
    account-set) wg_account_set ;;
    menu) wg_menu ;;
    exclude) shift; wg_exclude "$@" ;;
    direct) shift; wg_direct "$@" ;;
    mullvad-only) shift; wg_mullvad_only "$@" ;;
    gateway-rules) ;;
    update) wg_update ;;
    lan-allow) wg_lan_allow ;;
    lan-block) wg_lan_block ;;
    lan-toggle) wg_lan_toggle ;;
    setup) wg_setup ;;
    -h|--help)
        echo "Usage:"
        echo "  wireguard.sh                    - VPN menu"
        echo "  wireguard.sh connect <hostname> - Connect to Mullvad relay"
        echo "  wireguard.sh disconnect         - Disconnect"
        echo "  wireguard.sh reconnect          - Reconnect to last server"
        echo "  wireguard.sh autoconnect        - Wait for network and reconnect"
        echo "  wireguard.sh status             - Show connection info"
        echo "  wireguard.sh update             - Update relays list from API"
        echo "  wireguard.sh exclude <cmd>      - Run outside VPN via cgroups"
        echo "  wireguard.sh direct <cmd>       - Run over the bare line, also behind a gateway"
        echo "  wireguard.sh mullvad-only <cmd> - Run a program that may leave only through Mullvad"
        echo "  wireguard.sh lan-allow          - Allow local subnet access"
        echo "  wireguard.sh lan-block          - Block local subnet access"
        echo "  wireguard.sh lan-toggle         - Toggle local subnet access"
        echo "  wireguard.sh setup              - Initialize cgroups for split tunneling"
        echo "  wireguard.sh check              - Test the tunnel; switch relays or fall back"
        echo "  wireguard.sh info               - Show exit, check state and paid-until date"
        echo "  wireguard.sh countries          - List relay locations"
        echo "  wireguard.sh servers <location> - List the relays of one location"
        echo "  wireguard.sh account            - Fetch the paid-until date from Mullvad"
        echo "  wireguard.sh account-set        - Save the account number, read from stdin"
        echo "  wireguard.sh gateway-rules      - Add a gateway's routing rules, before the network starts"
        ;;
    *) wg_menu ;;
esac
