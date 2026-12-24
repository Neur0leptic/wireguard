#!/bin/sh
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
script="$repo_dir/bin/wireguard.sh"
dns_helper="$repo_dir/libexec/wireguard-dns.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

mkdir -p "$tmp/bin" "$tmp/config" "$tmp/cgroup" "$tmp/home"

cat > "$tmp/bin/ip" <<'EOF'
#!/bin/sh
[ "${NO_DEFAULT_ROUTE:-0}" = "1" ] && exit 0
# With MOCK_WORLD, routing rules are kept in files there, as the kernel keeps them.
if [ -n "${MOCK_WORLD:-}" ]; then
    case "$*" in
        "-4 rule show") cat "$MOCK_WORLD/rules4" 2>/dev/null; exit 0 ;;
        "-6 rule show") cat "$MOCK_WORLD/rules6" 2>/dev/null; exit 0 ;;
        "-4 rule add pref "*|"-6 rule add pref "*)
            printf 'ip %s\n' "$*" >> "$MOCK_LOG"
            rules="$MOCK_WORLD/rules${1#-}"
            pref=$5
            shift 5
            printf '%s:\t%s\n' "$pref" "$*" >> "$rules"
            exit 0 ;;
        "-4 rule del pref "*|"-6 rule del pref "*)
            printf 'ip %s\n' "$*" >> "$MOCK_LOG"
            rules="$MOCK_WORLD/rules${1#-}"
            grep -q "^$5:" "$rules" 2>/dev/null || exit 2
            grep -v "^$5:" "$rules" > "$rules.new"
            mv "$rules.new" "$rules"
            exit 0 ;;
        "link "*) printf 'ip %s\n' "$*" >> "$MOCK_LOG"; exit 0 ;;
        # Tailscale's table carries internet traffic only while an exit node is selected.
        "-4 route get 9.9.9.9")
            if [ -s "$MOCK_WORLD/exit" ]; then
                echo "9.9.9.9 dev tailscale0 table 52 src 100.80.0.1 uid 0"
            else
                echo "9.9.9.9 dev vps table 200 src 10.199.0.3 uid 0"
            fi
            exit 0 ;;
    esac
fi
case "$*" in
    "route show default")
        # An unplugged cable's route stays listed, marked dead, ahead of the live one.
        case "${MOCK_ROUTES:-live}" in
            unplugged) echo "default via 198.51.100.1 dev eth1 metric 100 dead linkdown"
                echo "default via 192.0.2.1 dev eth0 proto dhcp metric 2053" ;;
            dead) echo "default via 198.51.100.1 dev eth1 metric 100 dead linkdown" ;;
            *) echo "default via 192.0.2.1 dev eth0" ;;
        esac ;;
    "-o -f inet addr show eth0") echo "2: eth0 inet 192.0.2.2/24" ;;
    "-o -f inet addr show eth1") echo "3: eth1 inet 198.51.100.2/24" ;;
    "-4 rule show") [ -n "${MOCK_RULES4:-}" ] && printf '%b\n' "$MOCK_RULES4" ;;
    "-6 rule show") [ -n "${MOCK_RULES6:-}" ] && printf '%b\n' "$MOCK_RULES6" ;;
    *" rule add "*|*" rule del "*) printf 'ip %s\n' "$*" >> "$MOCK_LOG" ;;
esac
EOF

cat > "$tmp/bin/wg" <<'EOF'
#!/bin/sh
if [ "$*" = "show interfaces" ]; then
    if [ -n "${MOCK_WORLD:-}" ]; then
        echo "vps $(cat "$MOCK_WORLD/up" 2>/dev/null)"
    elif [ -n "${MOCK_WG_INTERFACES:-}" ]; then
        echo "$MOCK_WG_INTERFACES"
    fi
    exit 0
fi
# The probe: the key must come on stdin; relays listed in MOCK_WORLD/handshake answer.
if [ "${1:-}" = "set" ] && [ "${2:-}" = "wgprobe" ]; then
    [ "$(cat)" = "test-private-key" ] || exit 1
    case "$*" in *test-private-key*) exit 1 ;; esac
    while [ $# -gt 1 ]; do
        [ "$1" = "peer" ] && printf '%s\n' "$2" > "$MOCK_WORLD/probe"
        shift
    done
    printf 'probe %s\n' "$(cat "$MOCK_WORLD/probe")" >> "$MOCK_LOG"
    exit 0
fi
if [ "${1:-}" = "show" ] && [ "${3:-}" = "latest-handshakes" ]; then
    if [ "$2" = "wgprobe" ]; then
        peer=$(cat "$MOCK_WORLD/probe")
        if grep -Fxq "$peer" "$MOCK_WORLD/handshake" 2>/dev/null; then
            printf '%s\t1797900000\n' "$peer"
        else
            printf '%s\t0\n' "$peer"
        fi
    else
        printf 'relay-key\t1797900000\n'
    fi
    exit 0
fi
# Where a tunnel sends to, in MOCK_WORLD/endpoint-INTERFACE.
if [ -n "${MOCK_WORLD:-}" ] && [ "${3:-}" = "endpoints" ]; then
    [ -e "$MOCK_WORLD/endpoint-$2" ] && printf 'server-key\t%s\n' "$(cat "$MOCK_WORLD/endpoint-$2")"
    exit 0
fi
if [ -n "${MOCK_WORLD:-}" ] && [ "${1:-}" = "set" ] && [ "${5:-}" = "endpoint" ]; then
    printf 'wg %s\n' "$*" >> "$MOCK_LOG"
    printf '%s\n' "$6" > "$MOCK_WORLD/endpoint-$2"
    exit 0
fi
[ "${3:-}" = "fwmark" ] && echo "${MOCK_WG_FWMARK:-off}"
EOF

cat > "$tmp/bin/wg-quick" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
# wg-quick adds two rules on up; on down it deletes every rule that matches them, by the same
# words, also rules it did not add.
if [ -n "${MOCK_WORLD:-}" ]; then
    case "$1" in
        up)
            printf '%s\n' "$2" > "$MOCK_WORLD/up"
            for family in 4 6; do
                printf '998:\ttable main suppress_prefixlength 0\n999:\tnot fwmark 51820 table 51820\n' \
                    >> "$MOCK_WORLD/rules$family"
            done ;;
        down)
            rm -f "$MOCK_WORLD/up"
            for family in 4 6; do
                [ -e "$MOCK_WORLD/rules$family" ] || continue
                grep -v -e 'table main suppress_prefixlength 0$' -e 'table 51820$' \
                    "$MOCK_WORLD/rules$family" > "$MOCK_WORLD/rules$family.new"
                mv "$MOCK_WORLD/rules$family.new" "$MOCK_WORLD/rules$family"
            done ;;
    esac
fi
EOF

# Through the own server (vps) answers while MOCK_WORLD/line exists; through tailscale0 while
# MOCK_WORLD/gateway exists; through the tunnel, when its relay is listed in MOCK_WORLD/data.
cat > "$tmp/bin/ping" <<'EOF'
#!/bin/sh
iface=""
while [ $# -gt 1 ]; do
    [ "$1" = "-I" ] && iface=$2
    shift
done
printf '%s %s\n' "$iface" "$1" >> "$MOCK_WORLD/pings"
if [ "$iface" = "vps" ]; then
    [ -e "$MOCK_WORLD/line" ]
elif [ "$iface" = "tailscale0" ]; then
    [ "$1" = "100.80.0.2" ] && [ -e "$MOCK_WORLD/gateway" ]
else
    [ "$iface" = "$(cat "$MOCK_WORLD/up" 2>/dev/null)" ] && grep -Fxq "$iface" "$MOCK_WORLD/data" 2>/dev/null
fi
EOF

# The remote machine: ssh runs the command string through a shell, as sshd does.
cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_SSH_LOG"
for last; do :; done
exec sh -c "$last"
EOF

cat > "$tmp/bin/remote-wg" <<'EOF'
#!/bin/sh
{ printf 'call'; for arg; do printf ' [%s]' "$arg"; done; echo; } >> "$MOCK_REMOTE_LOG"
case "$1" in
    info) printf '%s\n' "Host: nas" "Exit: Mullvad de-fra-wg-001" \
        "Paid until: 2027-01-01 (${MOCK_REMOTE_DAYS:-20} days left)" ;;
    countries) printf '%s\n' "Germany - Frankfurt (2)" "O'Land - Quote City (1)" ;;
    servers)
        case "$2" in
            "Germany - Frankfurt") printf '%s\n' de-fra-wg-001 de-fra-wg-002 ;;
            "O'Land - Quote City") echo ol-quo-wg-001 ;;
        esac ;;
esac
EOF

# rofi answers from MOCK_ROFI_ANSWERS, one line per call; prompts and items are logged.
cat > "$tmp/bin/rofi" <<'EOF'
#!/bin/sh
prompt=""
while [ $# -gt 0 ]; do
    [ "$1" = "-p" ] && prompt=$2
    shift
done
printf '%s\n' "$prompt" >> "$MOCK_ROFI_PROMPTS"
{ echo "== $prompt"; cat; } >> "$MOCK_ROFI_ITEMS"
head -n 1 "$MOCK_ROFI_ANSWERS"
sed -i 1d "$MOCK_ROFI_ANSWERS"
EOF

cat > "$tmp/bin/nft" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_NFT_LOG"
[ "$*" = "-f -" ] && cat >> "$MOCK_NFT_LOG"
[ "$*" = "list table inet wg-mullvad-only" ] && [ -n "${MOCK_NFT_MISSING:-}" ] && exit 1
exit 0
EOF

# tailscale set --exit-node=ADDRESS selects the exit node, an empty address none.
cat > "$tmp/bin/tailscale" <<'EOF'
#!/bin/sh
printf 'tailscale %s\n' "$*" >> "$MOCK_LOG"
[ -e "$MOCK_WORLD/tailscaled-down" ] && exit 1
case "$2" in
    --exit-node=*) printf '%s' "${2#--exit-node=}" > "$MOCK_WORLD/exit" ;;
    *) exit 1 ;;
esac
EOF

# The only kernel setting that is read and set: the reverse path filter looks at the mark.
cat > "$tmp/bin/sysctl" <<'EOF'
#!/bin/sh
case "$*" in
    "-n net.ipv4.conf.all.src_valid_mark") cat "$MOCK_WORLD/valid_mark" 2>/dev/null || echo 0 ;;
    "-q -w net.ipv4.conf.all.src_valid_mark=1")
        printf 'sysctl %s\n' "$*" >> "$MOCK_LOG"
        echo 1 > "$MOCK_WORLD/valid_mark" ;;
    *) echo "unexpected sysctl call: $*" >&2; exit 1 ;;
esac
EOF

cat > "$tmp/bin/dns-helper" <<'EOF'
#!/bin/sh
printf 'dns %s\n' "$*" >> "$MOCK_LOG"
EOF

cat > "$tmp/bin/notify-send" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_NOTIFY_LOG"
EOF

cat > "$tmp/bin/curl" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$MOCK_CURL_LOG"
# Mullvad's account API: the number and the token must come on stdin.
case "$*" in
    *" https://api.mullvad.net/auth/v1/token")
        [ "${MOCK_API_FAIL:-}" = "auth" ] && exit 22
        [ "$(cat)" = '{"account_number":"12345678''90123456"}' ] || exit 22
        echo '{"access_token":"token-abc","expiry":"2026-12-23T00:00:00+00:00"}'
        exit 0 ;;
    *" https://api.mullvad.net/accounts/v1/accounts/me")
        [ "${MOCK_API_FAIL:-}" = "me" ] && exit 22
        [ "$(cat)" = 'header = "Authorization: Bearer token-abc"' ] || exit 22
        printf '{"id":"account-id","expiry":"%s"}\n' "$MOCK_EXPIRY"
        exit 0 ;;
esac
[ "$#" -eq 4 ]
[ "$1" = "-fsS" ]
[ "$2" = "https://api.mullvad.net/www/relays/all/" ]
[ "$3" = "-o" ]
PATH=/usr/bin:/bin cp "$MOCK_CURL_PAYLOAD" "$4"
exit "${MOCK_CURL_STATUS:-0}"
EOF

# Gentoo builds jq without regular expressions by default (USE=oniguruma off).
cat > "$tmp/bin/jq" <<'EOF'
#!/bin/sh
case "$*" in
    *'test('*|*'match('*|*'capture('*|*'scan('*|*'splits('*|*'sub('*)
        echo "jq: regular expressions are not available in every jq build" >&2
        exit 5 ;;
esac
PATH=/usr/bin:/bin exec jq "$@"
EOF

cat > "$tmp/bin/mktemp" <<'EOF'
#!/bin/sh
case "${MOCK_MKTEMP_FAIL:-}" in
    download) [ "$#" -eq 0 ] && exit 1 ;;
    cache) [ "$#" -gt 0 ] && exit 1 ;;
esac
PATH=/usr/bin:/bin exec mktemp "$@"
EOF

cat > "$tmp/bin/cp" <<'EOF'
#!/bin/sh
if [ "${MOCK_CP_FAIL:-0}" = "1" ]; then
    printf '%s\n' 'partial-copy' > "$2"
    exit 1
fi
PATH=/usr/bin:/bin exec cp "$@"
EOF

cat > "$tmp/bin/mv" <<'EOF'
#!/bin/sh
[ "${MOCK_MV_FAIL:-0}" = "1" ] && exit 1
PATH=/usr/bin:/bin exec mv "$@"
EOF

cat > "$tmp/bin/systemctl" <<'EOF'
#!/bin/sh
case "$*" in
    "is-active --quiet systemd-networkd") [ "${MOCK_NETWORKD:-inactive}" = "active" ] ;;
    "is-active --quiet "*) [ "${3}" = "${MOCK_ACTIVE_UNITS:-}" ] ;;
    *) printf 'systemctl %s\n' "$*" >> "$MOCK_LOG"
        [ "${MOCK_SYSTEMCTL_FAIL:-0}" = "0" ] ;;
esac
EOF

chmod +x "$tmp/bin/ip" "$tmp/bin/wg" "$tmp/bin/wg-quick" \
    "$tmp/bin/nft" "$tmp/bin/notify-send" "$tmp/bin/curl" \
    "$tmp/bin/mktemp" "$tmp/bin/cp" "$tmp/bin/mv" "$tmp/bin/systemctl" \
    "$tmp/bin/ping" "$tmp/bin/ssh" "$tmp/bin/remote-wg" "$tmp/bin/rofi" "$tmp/bin/jq" \
    "$tmp/bin/tailscale" "$tmp/bin/sysctl" "$tmp/bin/dns-helper"

cat > "$tmp/device.json" <<'EOF'
{
  "logged_in": {
    "device": {
      "wg_data": {
        "private_key": "test-private-key",
        "addresses": {
          "ipv4_address": "10.64.0.2/32",
          "ipv6_address": "fc00::2/128"
        }
      }
    }
  }
}
EOF

cat > "$tmp/relays.json" <<'EOF'
[
  {
    "hostname": "test-relay",
    "pubkey": "test-public-key",
    "ipv4_addr_in": "192.0.2.10",
    "active": true
  }
]
EOF

cp "$tmp/relays.json" "$tmp/old-relays.json"
cat > "$tmp/new-relays.json" <<'EOF'
[
  {
    "hostname": "new-relay",
    "pubkey": "new-public-key",
    "ipv4_addr_in": "192.0.2.20",
    "active": true
  },
  {
    "hostname": "inactive-relay",
    "pubkey": "inactive-public-key",
    "ipv4_addr_in": "192.0.2.30",
    "active": false
  }
]
EOF

printf '%s\n' "test-relay" > "$tmp/default-relay"
: > "$tmp/mock.log"

run_wireguard() {
    env \
        PATH="$tmp/bin:/usr/bin:/bin" \
        HOME="$tmp/home" \
        TMPDIR="$tmp" \
        MOCK_LOG="$tmp/mock.log" \
        MOCK_NOTIFY_LOG="$tmp/notify.log" \
        MOCK_NFT_LOG="$tmp/nft.log" \
        MOCK_WG_INTERFACES="${MOCK_WG_INTERFACES:-}" \
        MOCK_WG_FWMARK="${MOCK_WG_FWMARK:-off}" \
        MOCK_RULES4="${MOCK_RULES4:-}" \
        MOCK_RULES6="${MOCK_RULES6:-}" \
        MOCK_CURL_LOG="$tmp/curl.log" \
        MOCK_CURL_PAYLOAD="${MOCK_CURL_PAYLOAD:-$tmp/new-relays.json}" \
        MOCK_CURL_STATUS="${MOCK_CURL_STATUS:-0}" \
        MOCK_MKTEMP_FAIL="${MOCK_MKTEMP_FAIL:-}" \
        MOCK_CP_FAIL="${MOCK_CP_FAIL:-0}" \
        MOCK_MV_FAIL="${MOCK_MV_FAIL:-0}" \
        NO_DEFAULT_ROUTE="${NO_DEFAULT_ROUTE:-0}" \
        MOCK_ROUTES="${MOCK_ROUTES:-live}" \
        MOCK_NETWORKD="${MOCK_NETWORKD:-inactive}" \
        MOCK_SYSTEMCTL_FAIL="${MOCK_SYSTEMCTL_FAIL:-0}" \
        MOCK_WORLD="${MOCK_WORLD:-}" \
        MOCK_API_FAIL="${MOCK_API_FAIL:-}" \
        MOCK_EXPIRY="${MOCK_EXPIRY:-}" \
        MOCK_SSH_LOG="$tmp/ssh.log" \
        MOCK_REMOTE_LOG="$tmp/remote.log" \
        MOCK_REMOTE_DAYS="${MOCK_REMOTE_DAYS:-20}" \
        MOCK_ROFI_ANSWERS="$tmp/rofi.answers" \
        MOCK_ROFI_PROMPTS="$tmp/rofi.prompts" \
        MOCK_ROFI_ITEMS="$tmp/rofi.items" \
        XDG_CONFIG_HOME="$tmp/home/.config" \
        WIREGUARD_PRIVILEGE_CMD="" \
        WIREGUARD_FAILOVER_FILE="$tmp/config/failover" \
        WIREGUARD_FALLBACK_FILE="$tmp/config/fallback" \
        WIREGUARD_ACCOUNT_FILE="$tmp/config/account" \
        WIREGUARD_EXPIRY_FILE="$tmp/expiry" \
        WIREGUARD_STATE_FILE="$tmp/state" \
        WIREGUARD_CHECK_LOG="$tmp/check.log" \
        WIREGUARD_LOCK_FILE="$tmp/lock" \
        WIREGUARD_PROBE_WAIT=0 \
        WIREGUARD_API_URL="https://api.mullvad.net" \
        WIREGUARD_SSH="$tmp/bin/ssh" \
        WIREGUARD_REMOTE_COMMAND="$tmp/bin/remote-wg" \
        WIREGUARD_CONFIG_DIR="$tmp/config" \
        WIREGUARD_CGROUP_PATH="$tmp/cgroup" \
        WIREGUARD_ONLY_CGROUP_PATH="$tmp/cgroup-only" \
        WIREGUARD_DIRECT_CGROUP_PATH="$tmp/cgroup-direct" \
        MOCK_NFT_MISSING="${MOCK_NFT_MISSING:-}" \
        WIREGUARD_DEVICE_JSON="$tmp/device.json" \
        WIREGUARD_RELAYS_JSON="$tmp/relays.json" \
        WIREGUARD_LAST_FILE="$tmp/last" \
        WIREGUARD_LAN_FILE="$tmp/lan" \
        WIREGUARD_DEFAULT_RELAY_FILE="$tmp/default-relay" \
        WIREGUARD_DNS_HELPER="${MOCK_DNS_HELPER:-/usr/local/bin/wireguard-dns.sh}" \
        WIREGUARD_NETWORK_TIMEOUT="${WIREGUARD_NETWORK_TIMEOUT:-30}" \
        WIREGUARD_NETWORKD_DROPIN="$tmp/networkd.conf.d/wireguard.conf" \
        "$script" "$@"
}

dash -n "$script"
dash -n "$dns_helper"
for service in "$repo_dir"/init/openrc/*; do
    dash -n "$service"
done
# Stopping it must not run "disconnect", which opens the bare line.
! grep -q 'disconnect\|^stop' "$repo_dir/init/openrc/wireguard-gateway"

run_wireguard autoconnect

test "$(cat "$tmp/last")" = "test-relay"
test "$(stat -c '%a' "$tmp/config/test-relay.conf")" = "600"
grep -Fq "PrivateKey = test-private-key" "$tmp/config/test-relay.conf"
grep -Fq "PostUp = /usr/local/bin/wireguard-dns.sh up %i" "$tmp/config/test-relay.conf"
grep -Fq "Endpoint = 192.0.2.10:51820" "$tmp/config/test-relay.conf"
grep -Fq "up test-relay" "$tmp/mock.log"
test ! -e "$tmp/networkd.conf.d/wireguard.conf"

# systemd-networkd deletes routing rules it did not create when a link changes, so connecting
# turns that off and restarts networkd once, before wg-quick adds its rules.
: > "$tmp/mock.log"
MOCK_NETWORKD=active run_wireguard reconnect
test "$(cat "$tmp/networkd.conf.d/wireguard.conf")" = "[Network]
ManageForeignRoutingPolicyRules=no"
test "$(sed -n 1p "$tmp/mock.log")" = "systemctl restart systemd-networkd"
grep -Fxq "up test-relay" "$tmp/mock.log"

: > "$tmp/mock.log"
MOCK_NETWORKD=active run_wireguard reconnect
if grep -q '^systemctl' "$tmp/mock.log"; then
    echo "networkd was restarted although its setting was already in place" >&2
    exit 1
fi

# A failed setup must not keep the tunnel down.
rm "$tmp/networkd.conf.d/wireguard.conf"
: > "$tmp/mock.log"
: > "$tmp/notify.log"
MOCK_NETWORKD=active MOCK_SYSTEMCTL_FAIL=1 run_wireguard reconnect 2>/dev/null
grep -Fxq "up test-relay" "$tmp/mock.log"
grep -Fq "a link drop may bypass the VPN" "$tmp/notify.log"

output=$(env \
    PATH="$tmp/bin:/usr/bin:/bin" \
    HOME="$tmp/home" \
    MOCK_NFT_LOG="$tmp/nft.log" \
    WIREGUARD_PRIVILEGE_CMD="" \
    WIREGUARD_LAST_FILE="$tmp/missing-last" \
    "$script" reconnect)
test "$output" = "No previous connection to reconnect"

run_wireguard --help | grep -Fq "wireguard.sh autoconnect"

# Another WireGuard interface, such as a pipe to an own server, is not the Mullvad tunnel.
: > "$tmp/mock.log"
MOCK_WG_INTERFACES="vps se-got-wg-001" run_wireguard disconnect
grep -Fxq "down se-got-wg-001" "$tmp/mock.log"
if grep -Fq "down vps" "$tmp/mock.log"; then
    echo "disconnect took down a WireGuard interface that is not a Mullvad relay" >&2
    exit 1
fi
: > "$tmp/mock.log"
: > "$tmp/notify.log"
MOCK_WG_INTERFACES="vps" run_wireguard disconnect
test ! -s "$tmp/mock.log"
grep -Fxq "WireGuard Already disconnected" "$tmp/notify.log"

# Interfaces listed in ipv6-allowed-ifaces keep IPv6 while connected and disconnected,
# next to the tunnel's own interface; a name nft could misread is skipped.
printf '%s\n' 'vps tailscale0' 'bad"name' > "$tmp/config/ipv6-allowed-ifaces"
: > "$tmp/nft.log"
run_wireguard reconnect 2>"$tmp/stderr.log"
grep -Fxq 'add element ip6 ipv6-kill allowed_ifaces { "vps" }' "$tmp/nft.log"
grep -Fxq 'add element ip6 ipv6-kill allowed_ifaces { "tailscale0" }' "$tmp/nft.log"
grep -Fxq 'add element ip6 ipv6-kill allowed_ifaces { "test-relay" }' "$tmp/nft.log"
if grep -Fq 'bad' "$tmp/nft.log"; then
    echo "an invalid interface name reached nft" >&2
    exit 1
fi
grep -Fq 'Skipping invalid interface name' "$tmp/stderr.log"
: > "$tmp/nft.log"
MOCK_WG_INTERFACES="test-wg-relay" run_wireguard disconnect 2>/dev/null
test "$(grep -n 'flush set ip6 ipv6-kill allowed_ifaces' "$tmp/nft.log" | cut -d: -f1)" -lt \
    "$(grep -n 'allowed_ifaces { "vps" }' "$tmp/nft.log" | cut -d: -f1)"
rm "$tmp/config/ipv6-allowed-ifaces"

# Without rule-priority, wg-quick's rules stay where the kernel put them.
: > "$tmp/mock.log"
MOCK_WG_FWMARK=0xca6c run_wireguard reconnect
if grep -Fq "ip -" "$tmp/mock.log"; then
    echo "routing rules changed without rule-priority" >&2
    exit 1
fi

# With rule-priority, they move below other rules; the new ones come before the old ones go.
echo 32000 > "$tmp/config/rule-priority"
rules4='0:\tfrom all lookup local
998:\tfrom all lookup main suppress_prefixlength 0
999:\tnot from all fwmark 0xca6c lookup 51820
1000:\tfrom 10.199.0.2 lookup 200
5270:\tfrom all lookup 52
32766:\tfrom all lookup main'
rules6='0:\tfrom all lookup local
5208:\tfrom all lookup main suppress_prefixlength 0
5209:\tnot from all fwmark 0xca6c lookup 51820
32766:\tfrom all lookup main'
: > "$tmp/mock.log"
MOCK_WG_FWMARK=0xca6c MOCK_RULES4="$rules4" MOCK_RULES6="$rules6" run_wireguard reconnect
grep '^ip ' "$tmp/mock.log" > "$tmp/rules.log"
cat > "$tmp/rules.expected" <<'EXPECTED'
ip -4 rule add pref 32000 table main suppress_prefixlength 0
ip -4 rule add pref 32001 not fwmark 51820 table 51820
ip -4 rule del pref 998 table main suppress_prefixlength 0
ip -4 rule del pref 999 not fwmark 51820 table 51820
ip -6 rule add pref 32000 table main suppress_prefixlength 0
ip -6 rule add pref 32001 not fwmark 51820 table 51820
ip -6 rule del pref 5208 table main suppress_prefixlength 0
ip -6 rule del pref 5209 not fwmark 51820 table 51820
EXPECTED
cmp "$tmp/rules.expected" "$tmp/rules.log"

# A profile with IPv4 rules only leaves IPv6 alone.
: > "$tmp/mock.log"
MOCK_WG_FWMARK=0xca6c MOCK_RULES4="$rules4" run_wireguard reconnect
if grep -Fq "ip -6" "$tmp/mock.log"; then
    echo "IPv6 rules added for a tunnel without IPv6 rules" >&2
    exit 1
fi

# An invalid priority stops the connection instead of leaving the rules on top.
echo "high" > "$tmp/config/rule-priority"
: > "$tmp/mock.log"
: > "$tmp/notify.log"
if MOCK_WG_FWMARK=0xca6c MOCK_RULES4="$rules4" run_wireguard reconnect 2>/dev/null; then
    echo "reconnect succeeded with an invalid rule priority" >&2
    exit 1
fi
grep -Fxq "down test-relay" "$tmp/mock.log"
grep -Fxq "WireGuard Reconnect failed: routing rules" "$tmp/notify.log"
rm "$tmp/config/rule-priority"

: > "$tmp/notify.log"
MOCK_ROUTES=unplugged run_wireguard lan-block
grep -Fxq "WireGuard LAN blocked: 192.0.2.2/24" "$tmp/notify.log"
run_wireguard lan-allow

if MOCK_ROUTES=dead WIREGUARD_NETWORK_TIMEOUT=0 run_wireguard autoconnect; then
    echo "autoconnect unexpectedly succeeded with only a dead default route" >&2
    exit 1
fi

if NO_DEFAULT_ROUTE=1 WIREGUARD_NETWORK_TIMEOUT=0 run_wireguard autoconnect; then
    echo "autoconnect unexpectedly succeeded without a default route" >&2
    exit 1
fi

expect_update_failure() {
    : > "$tmp/curl.log"
    : > "$tmp/notify.log"
    if output=$(run_wireguard update 2>&1); then
        echo "relay update unexpectedly succeeded" >&2
        exit 1
    fi
    printf '%s\n' "$output" | grep -Fq "WARNING: Relay update failed:"
    printf '%s\n' "$output" | grep -Fq "Keeping the existing relay list."
    cmp -s "$tmp/old-relays.json" "$tmp/relays.json"
    test "$(wc -l < "$tmp/curl.log")" -eq "${1:-1}"
    test -z "$(find "$tmp" -name 'relays.json.*' -print)"
    if printf '%s\n' "$output" | grep -Fq "Updated:" ||
        grep -Fq "Relay list updated:" "$tmp/notify.log"; then
        echo "failed relay update reported success" >&2
        exit 1
    fi
}

MOCK_CURL_STATUS=7 expect_update_failure
MOCK_CURL_STATUS=22 expect_update_failure

printf '%s\n' 'not-json' > "$tmp/invalid.json"
MOCK_CURL_PAYLOAD="$tmp/invalid.json" expect_update_failure
printf '%s\n' '{"error":"unavailable"}' > "$tmp/invalid.json"
MOCK_CURL_PAYLOAD="$tmp/invalid.json" expect_update_failure
printf '%s\n' '[]' > "$tmp/invalid.json"
MOCK_CURL_PAYLOAD="$tmp/invalid.json" expect_update_failure
printf '%s\n' '[{"hostname":"bad-relay","active":"true"}]' > "$tmp/invalid.json"
MOCK_CURL_PAYLOAD="$tmp/invalid.json" expect_update_failure

MOCK_MKTEMP_FAIL=download expect_update_failure 0
MOCK_MKTEMP_FAIL=cache expect_update_failure
MOCK_CP_FAIL=1 expect_update_failure
MOCK_MV_FAIL=1 expect_update_failure

: > "$tmp/curl.log"
: > "$tmp/notify.log"
output=$(run_wireguard update)
printf '%s\n' "$output" | grep -Fq "Updated: 1 active relays saved to"
grep -Fq "Relay list updated: 1 servers" "$tmp/notify.log"
cmp -s "$tmp/new-relays.json" "$tmp/relays.json"
test "$(stat -c '%a' "$tmp/relays.json")" = "600"
test "$(wc -l < "$tmp/curl.log")" -eq 1
test -z "$(find "$tmp" -name 'relays.json.*' -print)"

grep -Fxq 'ExecStartPre=-/usr/local/bin/wireguard.sh update' \
    "$repo_dir/init/systemd/wireguard-autoconnect.service"

# The minute check. Relays in a small world: Frankfurt has own and rented servers, an
# inactive one and a bridge; Berlin and Duesseldorf are other German cities.
cat > "$tmp/relays.json" <<'EOF'
[
  {"hostname": "de-fra-wg-101", "country_code": "de", "city_code": "fra", "country_name": "Germany", "city_name": "Frankfurt", "pubkey": "key-de-fra-wg-101", "ipv4_addr_in": "192.0.2.111", "active": true, "owned": false, "type": "wireguard"},
  {"hostname": "de-fra-wg-004", "country_code": "de", "city_code": "fra", "country_name": "Germany", "city_name": "Frankfurt", "pubkey": "key-de-fra-wg-004", "ipv4_addr_in": "192.0.2.104", "active": true, "owned": true, "type": "wireguard"},
  {"hostname": "de-fra-wg-001", "country_code": "de", "city_code": "fra", "country_name": "Germany", "city_name": "Frankfurt", "pubkey": "key-de-fra-wg-001", "ipv4_addr_in": "192.0.2.101", "active": true, "owned": true, "type": "wireguard"},
  {"hostname": "de-fra-wg-003", "country_code": "de", "city_code": "fra", "country_name": "Germany", "city_name": "Frankfurt", "pubkey": "key-de-fra-wg-003", "ipv4_addr_in": "192.0.2.103", "active": true, "owned": true, "type": "wireguard"},
  {"hostname": "de-fra-wg-002", "country_code": "de", "city_code": "fra", "country_name": "Germany", "city_name": "Frankfurt", "pubkey": "key-de-fra-wg-002", "ipv4_addr_in": "192.0.2.102", "active": true, "owned": true, "type": "wireguard"},
  {"hostname": "de-fra-wg-000", "country_code": "de", "city_code": "fra", "country_name": "Germany", "city_name": "Frankfurt", "pubkey": "key-de-fra-wg-000", "ipv4_addr_in": "192.0.2.100", "active": false, "owned": true, "type": "wireguard"},
  {"hostname": "de-fra-br-001", "country_code": "de", "city_code": "fra", "country_name": "Germany", "city_name": "Frankfurt", "pubkey": "key-de-fra-br-001", "ipv4_addr_in": "192.0.2.120", "active": true, "owned": true, "type": "bridge"},
  {"hostname": "de-dus-wg-101", "country_code": "de", "city_code": "dus", "country_name": "Germany", "city_name": "Dusseldorf", "pubkey": "key-de-dus-wg-101", "ipv4_addr_in": "192.0.2.131", "active": true, "owned": true, "type": "wireguard"},
  {"hostname": "de-ber-wg-101", "country_code": "de", "city_code": "ber", "country_name": "Germany", "city_name": "Berlin", "pubkey": "key-de-ber-wg-101", "ipv4_addr_in": "192.0.2.142", "active": true, "owned": false, "type": "wireguard"},
  {"hostname": "de-ber-wg-001", "country_code": "de", "city_code": "ber", "country_name": "Germany", "city_name": "Berlin", "pubkey": "key-de-ber-wg-001", "ipv4_addr_in": "192.0.2.141", "active": true, "owned": true, "type": "wireguard"},
  {"hostname": "bg-sof-wg-002", "country_code": "bg", "city_code": "sof", "country_name": "Bulgaria", "city_name": "Sofia", "pubkey": "key-bg-sof-wg-002", "ipv4_addr_in": "192.0.2.152", "active": true, "owned": false, "type": "wireguard"},
  {"hostname": "bg-sof-wg-001", "country_code": "bg", "city_code": "sof", "country_name": "Bulgaria", "city_name": "Sofia", "pubkey": "key-bg-sof-wg-001", "ipv4_addr_in": "192.0.2.151", "active": true, "owned": false, "type": "wireguard"}
]
EOF

# The menus offer only WireGuard relays: no bridge, no inactive server.
run_wireguard countries > "$tmp/countries.got"
grep -Fxq 'Germany - Frankfurt (5)' "$tmp/countries.got"
run_wireguard servers 'Germany - Frankfurt' > "$tmp/servers.got"
printf '%s\n' de-fra-wg-001 de-fra-wg-002 de-fra-wg-003 de-fra-wg-004 de-fra-wg-101 > "$tmp/servers.want"
cmp -s "$tmp/servers.want" "$tmp/servers.got"

world="$tmp/world"
mkdir -p "$world"
printf 'de-fra 3\nde\t1  # another German city\nbg-sof 1\n' > "$tmp/config/failover"
printf '%s\n' '# The own server' 'vps 10.199.0.1 200 31000' > "$tmp/config/fallback"
echo de-fra-wg-001 > "$world/up"
echo de-fra-wg-001 > "$world/data"
: > "$world/handshake"
touch "$world/line"
echo de-fra-wg-001 > "$tmp/last"
rm -f "$tmp/state" "$tmp/check.log"

check_world() {
    : > "$tmp/mock.log"
    MOCK_WORLD="$world" run_wireguard check
}

probes() {
    sed -n 's/^probe //p' "$tmp/mock.log" | tr '\n' ' '
}

line_of() {
    grep -n -F -m 1 -- "$1" "$tmp/mock.log" | cut -d: -f1
}

# A working tunnel changes nothing and logs one line, not one per minute.
check_world
test ! -s "$tmp/mock.log"
grep -q '^mullvad de-fra-wg-001 [0-9][0-9]*$' "$tmp/state"
grep -Fq ' Mullvad de-fra-wg-001 answers' "$tmp/check.log"
check_world
test "$(wc -l < "$tmp/check.log")" -eq 1

# A home router handed on packets with another source port, so both tunnels send to a port where
# nobody listens: the check sets the configured address again, and only then.
for tunnel in vps:203.0.113.5:51820 de-fra-wg-001:198.51.100.7:51820; do
    printf '[Interface]\nPrivateKey = x\n\n[Peer]\nPublicKey = key-of-%s=\nEndpoint = %s\n' \
        "${tunnel%%:*}" "${tunnel#*:}" > "$tmp/config/${tunnel%%:*}.conf"
done
echo 203.0.113.5:29241 > "$world/endpoint-vps"
echo 198.51.100.7:3232 > "$world/endpoint-de-fra-wg-001"
check_world
cat > "$tmp/endpoint.expected" <<'EXPECTED'
wg set vps peer key-of-vps= endpoint 203.0.113.5:51820
wg set de-fra-wg-001 peer key-of-de-fra-wg-001= endpoint 198.51.100.7:51820
EXPECTED
cmp "$tmp/endpoint.expected" "$tmp/mock.log"
check_world
test ! -s "$tmp/mock.log"

# A name is not looked up every minute.
sed -i 's/^Endpoint = .*/Endpoint = vps.example.org:51820/' "$tmp/config/vps.conf"
echo 203.0.113.5:29241 > "$world/endpoint-vps"
check_world
test ! -s "$tmp/mock.log"
rm "$tmp/config/vps.conf" "$tmp/config/de-fra-wg-001.conf" "$world"/endpoint-*

# A dead relay: other Frankfurt servers in order, own ones first; the first that answers the
# handshake and carries traffic is kept, also for the next boot.
: > "$world/data"
echo key-de-fra-wg-003 > "$world/handshake"
echo de-fra-wg-003 > "$world/data"
check_world
test "$(probes)" = "key-de-fra-wg-002 key-de-fra-wg-003 "
test "$(cat "$world/up")" = "de-fra-wg-003"
test "$(cat "$tmp/last")" = "de-fra-wg-003"
grep -q '^mullvad de-fra-wg-003 ' "$tmp/state"
grep -Fq 'Mullvad de-fra-wg-001 stopped answering; switched to de-fra-wg-003' "$tmp/check.log"

# When the own server does not answer either, the home line is down: nothing changes.
rm "$world/line"
: > "$world/data"
check_world
test ! -s "$tmp/mock.log"
test "$(cat "$world/up")" = "de-fra-wg-003"
grep -q '^line de-fra-wg-003 ' "$tmp/state"
grep -Fq 'Neither de-fra-wg-003 nor vps answers; home line down, nothing changed' "$tmp/check.log"

# No relay answers: three in Frankfurt, one in another German city, one in Sofia. Then traffic
# moves to the own server before the dead tunnel goes down.
touch "$world/line"
: > "$world/handshake"
check_world
test "$(probes)" = "key-de-fra-wg-001 key-de-fra-wg-002 key-de-fra-wg-004 key-de-ber-wg-001 key-bg-sof-wg-001 "
cat > "$tmp/rules.expected" <<'EXPECTED'
ip -4 rule add pref 31000 table main suppress_prefixlength 1
ip -4 rule add pref 31001 not fwmark 51820 table 200
ip -6 rule add pref 31000 table main suppress_prefixlength 1
ip -6 rule add pref 31001 not fwmark 51820 table 200
EXPECTED
grep '^ip -[46] rule' "$tmp/mock.log" > "$tmp/rules.log"
cmp "$tmp/rules.expected" "$tmp/rules.log"
test "$(line_of 'rule add pref 31001')" -lt "$(line_of 'down de-fra-wg-003')"
test ! -e "$world/up"
# Both rules outlive the tunnel's own rules, which went with it.
for family in 4 6; do
    printf '31000:\ttable main suppress_prefixlength 1\n31001:\tnot fwmark 51820 table 200\n' > "$tmp/rules.expected"
    cmp "$tmp/rules.expected" "$world/rules$family"
done
grep -q '^vps - ' "$tmp/state"
grep -Fq 'No Mullvad relay answers; traffic leaves through vps' "$tmp/check.log"
MOCK_WORLD="$world" run_wireguard info | grep -Fxq 'Exit: vps (Mullvad down)'

# While Mullvad stays down, the relays are tried from the last one on and nothing else changes.
lines=$(wc -l < "$tmp/check.log")
check_world
test "$(probes)" = "key-de-fra-wg-003 key-de-fra-wg-001 key-de-fra-wg-002 key-de-fra-wg-004 key-de-ber-wg-001 key-bg-sof-wg-001 "
if grep -q -e '^ip -[46] rule' -e '^up ' "$tmp/mock.log"; then
    echo "the check changed routes while Mullvad stayed down" >&2
    exit 1
fi
test "$(wc -l < "$tmp/check.log")" -eq "$lines"

# A relay that answers the handshake but carries nothing goes down again.
echo key-de-fra-wg-003 > "$world/handshake"
check_world
grep -Fxq 'up de-fra-wg-003' "$tmp/mock.log"
grep -Fxq 'down de-fra-wg-003' "$tmp/mock.log"
test ! -e "$world/up"
grep -q '^vps - ' "$tmp/state"

# Mullvad is back: the tunnel comes up first, then the own server's rules go.
echo de-fra-wg-003 > "$world/data"
check_world
test "$(cat "$world/up")" = "de-fra-wg-003"
test "$(line_of 'up de-fra-wg-003')" -lt "$(line_of 'rule del pref 31001')"
if grep -q '^3100' "$world/rules4" "$world/rules6"; then
    echo "the own server's rules stayed after Mullvad came back" >&2
    exit 1
fi
grep -Fxq '999:	not fwmark 51820 table 51820' "$world/rules4"
grep -q '^mullvad de-fra-wg-003 ' "$tmp/state"
grep -Fq 'Mullvad answers again; connected to de-fra-wg-003, vps rules removed' "$tmp/check.log"

# Connecting by hand also ends the fallback.
printf '31000:\ttable main suppress_prefixlength 1\n31001:\tnot fwmark 51820 table 200\n' > "$world/rules4"
cp "$world/rules4" "$world/rules6"
MOCK_WORLD="$world" run_wireguard connect de-fra-wg-002
test "$(cat "$world/up")" = "de-fra-wg-002"
if grep -q '^3100' "$world/rules4" "$world/rules6"; then
    echo "a manual connect kept the own server's rules" >&2
    exit 1
fi

# Without a tunnel, the last relay comes first.
rm "$world/up"
echo key-de-fra-wg-002 > "$world/handshake"
echo de-fra-wg-002 > "$world/data"
check_world
test "$(probes)" = "key-de-fra-wg-002 "
grep -Fq 'No Mullvad tunnel was up; connected to de-fra-wg-002' "$tmp/check.log"

# Without the fallback file, a dead Mullvad keeps the tunnel and adds no rules.
mv "$tmp/config/fallback" "$tmp/fallback.off"
: > "$world/data"
: > "$world/handshake"
check_world || true
if grep -q 'rule add' "$tmp/mock.log"; then
    echo "routing rules added without a fallback file" >&2
    exit 1
fi
test "$(cat "$world/up")" = "de-fra-wg-002"
grep -q '^down de-fra-wg-002 ' "$tmp/state"

# An invalid fallback file stops the check instead of guessing.
echo 'vps 10.199.0.1' > "$tmp/config/fallback"
check_world 2>/dev/null || true
test ! -s "$tmp/mock.log"
grep -q '^error - ' "$tmp/state"
mv "$tmp/fallback.off" "$tmp/config/fallback"

# A check that finds the lock taken skips its minute.
rm "$world/up"
exec 8>>"$tmp/lock"
flock 8
check_world
test ! -s "$tmp/mock.log"
flock -u 8
exec 8>&-

# Without the failover file, three others in the same city are tried.
rm "$tmp/config/failover"
echo de-fra-wg-001 > "$tmp/last"
: > "$world/handshake"
check_world
test "$(probes)" = "key-de-fra-wg-001 key-de-fra-wg-002 key-de-fra-wg-003 key-de-fra-wg-004 "
rm -f "$world/rules4" "$world/rules6"

# A later line skips the places of the lines before it, so "de" means other German cities.
printf '%s\n' 'de-fra 1' 'de 4' > "$tmp/config/failover"
mv "$tmp/config/fallback" "$tmp/fallback.off"
echo de-fra-wg-001 > "$world/up"
check_world || true
test "$(probes)" = "key-de-fra-wg-002 key-de-ber-wg-001 key-de-dus-wg-101 key-de-ber-wg-101 "
mv "$tmp/fallback.off" "$tmp/config/fallback"
rm -f "$tmp/config/failover" "$world/up"

# The account number: digits only, readable by root alone, never on a command line.
# Split in two so the public-repository scan does not take it for a real number.
fake_account="12345678""90123456"
expiry=$(date -u -d '+10 days' '+%Y-%m-%dT%H:%M:%S+00:00')
: > "$tmp/curl.log"
output=$(printf '1234 5678 9012 3456\n' | MOCK_EXPIRY="$expiry" run_wireguard account-set)
test "$(cat "$tmp/config/account")" = "$fake_account"
test "$(stat -c '%a' "$tmp/config/account")" = "600"
test "$(cat "$tmp/expiry")" = "$expiry"
printf '%s\n' "$output" | grep -Eq '^Mullvad paid until [0-9-]+ \((9|10) days left\)$'
if grep -Fq -e "$fake_account" -e token-abc "$tmp/curl.log"; then
    echo "the account number or token reached a command line" >&2
    exit 1
fi
run_wireguard info | grep -Eq '^Paid until: [0-9-]+ \((9|10) days left\)$'

if printf 'abc\n' | run_wireguard account-set 2>/dev/null; then
    echo "account-set accepted letters" >&2
    exit 1
fi
if printf '1234\n' | run_wireguard account-set 2>/dev/null; then
    echo "account-set accepted a short number" >&2
    exit 1
fi
test "$(cat "$tmp/config/account")" = "$fake_account"

# A failed request keeps the saved date and leaves no temporary file.
for failure in auth me; do
    if MOCK_API_FAIL="$failure" MOCK_EXPIRY="2030-01-01T00:00:00+00:00" run_wireguard account 2>/dev/null; then
        echo "account succeeded although the API failed" >&2
        exit 1
    fi
done
test "$(cat "$tmp/expiry")" = "$expiry"
if MOCK_EXPIRY="soon" run_wireguard account 2>/dev/null; then
    echo "account accepted a date it cannot read" >&2
    exit 1
fi
test "$(cat "$tmp/expiry")" = "$expiry"
test -z "$(find "$tmp" -name 'expiry.*' -print)"

# The remote menu: a location with a quote reaches the other machine as one argument, the
# prompt warns a week before the end and Disconnect and LAN are not offered.
mkdir -p "$tmp/home/.config/wireguard"
echo 'neuroleptic@100.80.0.2  # the home server' > "$tmp/home/.config/wireguard/remote"
printf '%s\n' "Connect" "O'Land - Quote City (1)" "ol-quo-wg-001" > "$tmp/rofi.answers"
: > "$tmp/remote.log"
: > "$tmp/ssh.log"
: > "$tmp/rofi.prompts"
: > "$tmp/rofi.items"
: > "$tmp/notify.log"
MOCK_REMOTE_DAYS=5 run_wireguard menu
test "$(sed -n 1p "$tmp/rofi.prompts")" = "VPN nas: Mullvad de-fra-wg-001 - 5 days left"
sed -n '/^== VPN nas/,/^== Select country/p' "$tmp/rofi.items" | grep -v '^==' > "$tmp/items.got"
printf '%s\n' "Connect" "Reconnect" "Update Relays" "Status" > "$tmp/items.expected"
cmp "$tmp/items.expected" "$tmp/items.got"
grep -Fxq "call [servers] [O'Land - Quote City]" "$tmp/remote.log"
grep -Fxq "call [connect] [ol-quo-wg-001]" "$tmp/remote.log"
grep -Fxq "WireGuard nas: connected to ol-quo-wg-001" "$tmp/notify.log"
grep -q -- '^-o BatchMode=yes -o ConnectTimeout=5 neuroleptic@100.80.0.2 ' "$tmp/ssh.log"

# The connected server is marked, and no warning shows with three weeks left.
printf '%s\n' "Connect" "Germany - Frankfurt (2)" "" > "$tmp/rofi.answers"
: > "$tmp/rofi.prompts"
: > "$tmp/rofi.items"
run_wireguard menu
test "$(sed -n 1p "$tmp/rofi.prompts")" = "VPN nas: Mullvad de-fra-wg-001"
grep -Fxq "de-fra-wg-001  (connected)" "$tmp/rofi.items"
rm "$tmp/home/.config/wireguard/remote"

# A gateway on another machine: no Mullvad tunnel here, Tailscale leads to the gateway and the
# own server takes over while the gateway does not answer.
rm -rf "$world" "$tmp/state" "$tmp/check.log"
mkdir -p "$world"
touch "$world/line" "$world/gateway"
echo '# the home server
tailscale0 100.80.0.2' > "$tmp/config/gateway"

gateway() {
    : > "$tmp/mock.log"
    : > "$tmp/nft.log"
    : > "$tmp/notify.log"
    MOCK_WORLD="$world" MOCK_DNS_HELPER="$tmp/bin/dns-helper" run_wireguard "$@"
}

cat > "$tmp/rules.gateway" <<'EXPECTED'
31000:	table main suppress_prefixlength 1
31001:	not fwmark 51820 table 200
31002:	not fwmark 51820 unreachable
EXPECTED

# Before the network starts: the three routing rules, with a kernel setting they need.
gateway gateway-rules
grep -Fxq 'sysctl -q -w net.ipv4.conf.all.src_valid_mark=1' "$tmp/mock.log"
cmp "$tmp/rules.gateway" "$world/rules4"
cmp "$tmp/rules.gateway" "$world/rules6"
test "$(grep -c '^ip -[46] rule add ' "$tmp/mock.log")" -eq 6
test "$(grep -c . "$tmp/mock.log")" -eq 7
test ! -s "$tmp/nft.log"

# At boot: Tailscale gets time to connect, the rules stay single, the gateway becomes the way
# out and answers DNS.
gateway autoconnect
cmp "$tmp/rules.gateway" "$world/rules4"
test "$(cat "$world/exit")" = "100.80.0.2"
cat > "$tmp/gateway.expected" <<'EXPECTED'
tailscale wait
tailscale set --exit-node=100.80.0.2 --exit-node-allow-lan-access=true
dns global 100.80.0.2
EXPECTED
cmp "$tmp/gateway.expected" "$tmp/mock.log"
grep -Fq 'udp dport 53 ip daddr { 100.80.0.2 } accept' "$tmp/nft.log"
grep -Fq 'oifname "lo" accept' "$tmp/nft.log"
grep -Fxq 'add element ip6 ipv6-kill allowed_ifaces { "tailscale0", "vps" }' "$tmp/nft.log"
grep -q '^gateway 100.80.0.2 ' "$tmp/state"
grep -Fxq 'WireGuard Way out: gateway 100.80.0.2' "$tmp/notify.log"
gateway info | grep -Fxq 'Exit: gateway 100.80.0.2'

# While the gateway answers, a check changes and logs nothing.
lines=$(wc -l < "$tmp/check.log")
gateway check
test ! -s "$tmp/mock.log"
test "$(wc -l < "$tmp/check.log")" -eq "$lines"

# The own server's tunnel stays ready behind the gateway: a source port that the router changed
# is put right while the gateway still answers.
printf '[Peer]\nPublicKey = key-of-vps=\nEndpoint = [2001:db8::5]:51820\n' > "$tmp/config/vps.conf"
echo '[2001:db8::5]:29241' > "$world/endpoint-vps"
gateway check
echo 'wg set vps peer key-of-vps= endpoint [2001:db8::5]:51820' | cmp - "$tmp/mock.log"
gateway check
test ! -s "$tmp/mock.log"
test "$(wc -l < "$tmp/check.log")" -eq "$lines"
rm "$tmp/config/vps.conf" "$world/endpoint-vps"

# The gateway stops answering: without an exit node the rules lead to the own server.
rm "$world/gateway"
gateway check
cat > "$tmp/gateway.expected" <<'EXPECTED'
tailscale set --exit-node=
dns global 9.9.9.9 149.112.112.112
EXPECTED
cmp "$tmp/gateway.expected" "$tmp/mock.log"
grep -Fq 'udp dport 53 ip daddr { 9.9.9.9, 149.112.112.112 } accept' "$tmp/nft.log"
cmp "$tmp/rules.gateway" "$world/rules4"
grep -q '^vps - ' "$tmp/state"
gateway info | grep -Fxq 'Exit: vps (gateway down)'
gateway check
test ! -s "$tmp/mock.log"

# Neither answers: the line is down and nothing changes. The gateway comes back afterwards.
rm "$world/line"
gateway check
test ! -s "$tmp/mock.log"
grep -q '^line - ' "$tmp/state"
touch "$world/line" "$world/gateway"
gateway check
test "$(cat "$world/exit")" = "100.80.0.2"
grep -Fxq 'dns global 100.80.0.2' "$tmp/mock.log"
grep -q '^gateway ' "$tmp/state"

# tailscaled has died: its routes are gone with it, so the own server carries the traffic already.
rm "$world/gateway" "$world/exit"
touch "$world/tailscaled-down"
gateway check
test "$(cat "$tmp/mock.log")" = "dns global 9.9.9.9 149.112.112.112"
grep -q '^vps - ' "$tmp/state"

# tailscaled hangs with its route in place: that is an error, not a silent "vps".
echo 100.80.0.2 > "$world/exit"
if gateway check; then
    echo "the check succeeded although the dead gateway's route stayed" >&2
    exit 1
fi
grep -q '^error - ' "$tmp/state"
rm "$world/tailscaled-down"
touch "$world/gateway"
gateway check
grep -q '^gateway ' "$tmp/state"

# Routing rules that something else removed come back within a minute.
grep -v '^31002:' "$world/rules6" > "$world/rules6.new"
mv "$world/rules6.new" "$world/rules6"
gateway check
test "$(cat "$tmp/mock.log")" = "ip -6 rule add pref 31002 not fwmark 51820 unreachable"

# Disconnected by hand: the bare line, until the next connect; the check leaves it alone.
gateway disconnect
test ! -s "$world/exit"
test ! -s "$world/rules4"
test ! -s "$world/rules6"
grep -Fxq 'dns global 9.9.9.9 149.112.112.112' "$tmp/mock.log"
grep -Fq 'delete table inet wg-dns' "$tmp/nft.log"
grep -Fxq 'WireGuard Way out: bare line (disconnected)' "$tmp/notify.log"
gateway check
test ! -s "$tmp/mock.log"
grep -q '^off - ' "$tmp/state"
gateway reconnect
cmp "$tmp/rules.gateway" "$world/rules4"
grep -q '^gateway ' "$tmp/state"
# The rules come before the traffic moves.
test "$(line_of 'rule add pref 31002')" -lt "$(line_of 'tailscale set')"

# Relays are chosen on the gateway, so a relay name is refused here.
if gateway connect de-fra-wg-001 2>/dev/null; then
    echo "connect took a relay on a machine with a gateway" >&2
    exit 1
fi
test ! -s "$tmp/mock.log"

# Programs join their cgroup before they start, and never without the rules that belong to it.
MOCK_NFT_MISSING=1 gateway mullvad-only sh -c 'echo "$$" > "$1"' sh "$tmp/pid"
test "$(cat "$tmp/cgroup-only/cgroup.procs")" = "$(cat "$tmp/pid")"
grep -Fq 'socket cgroupv2 level 1 "mullvad-only" ct mark set 0x00000f42' "$tmp/nft.log"
grep -Fq 'oifname "tailscale0" ip dscp set 3 accept' "$tmp/nft.log"
# A tunnel's own packets are left alone before the cgroup is looked at, or they circle in it.
awk '/meta mark 51820 accept/ { own = NR } /cgroupv2 level 1 "wireguard-exclude"/ { cgroup = NR }
    END { exit !(own && cgroup && own < cgroup) }' "$tmp/nft.log"
gateway exclude sh -c 'echo "$$" > "$1"' sh "$tmp/pid"
test "$(cat "$tmp/cgroup/cgroup.procs")" = "$(cat "$tmp/pid")"
if grep -Fxq -- '-f -' "$tmp/nft.log"; then
    echo "exclude loaded rules that were there already" >&2
    exit 1
fi
MOCK_NFT_MISSING=1 gateway direct sh -c 'echo "$$" > "$1"' sh "$tmp/pid"
test "$(cat "$tmp/cgroup-direct/cgroup.procs")" = "$(cat "$tmp/pid")"
grep -Fq 'socket cgroupv2 level 1 "wireguard-direct" ct mark set 0x00000f43 meta mark set 51820' "$tmp/nft.log"

# The menu: the gateway's entries first, then this machine's; without the gateway only its own.
echo 'neuroleptic@100.80.0.2' > "$tmp/home/.config/wireguard/remote"
gateway_menu() {
    printf '%s\n' "$1" > "$tmp/rofi.answers"
    : > "$tmp/rofi.prompts"
    : > "$tmp/rofi.items"
    : > "$tmp/ssh.log"
    gateway menu
}
gateway_menu ""
test "$(cat "$tmp/rofi.prompts")" = "VPN nas: Mullvad de-fra-wg-001"
printf '%s\n' "== VPN nas: Mullvad de-fra-wg-001" "Connect" "Reconnect" "Update Relays" "Status" \
    "This machine: Disconnect" "LAN: Block" > "$tmp/items.expected"
cmp "$tmp/items.expected" "$tmp/rofi.items"
gateway_menu "This machine: Disconnect"
grep -q '^off - ' "$tmp/state"
gateway_menu "This machine: Connect"
printf '%s\n' "== VPN: bare line (disconnected)" "This machine: Connect" "LAN: Block" > "$tmp/items.expected"
cmp "$tmp/items.expected" "$tmp/rofi.items"
test ! -s "$tmp/ssh.log"
grep -q '^gateway ' "$tmp/state"
rm "$tmp/home/.config/wireguard/remote"

# An invalid file, or no own server beside it, stops the command and starts no Mullvad tunnel.
for line in 'tailscale0' 'tailscale0 100.80.0.2 9.9.9.9' 'tail"scale0 100.80.0.2' 'tailscale0 nas'; do
    echo "$line" > "$tmp/config/gateway"
    if gateway autoconnect 2>/dev/null; then
        echo "an invalid gateway file was accepted: $line" >&2
        exit 1
    fi
    test ! -s "$tmp/mock.log"
done
echo 'tailscale0 100.80.0.2' > "$tmp/config/gateway"
mv "$tmp/config/fallback" "$tmp/fallback.off"
if gateway autoconnect 2>/dev/null; then
    echo "a gateway was accepted without the own server" >&2
    exit 1
fi
test ! -s "$tmp/mock.log"
mv "$tmp/fallback.off" "$tmp/config/fallback"
rm "$tmp/config/gateway"

# Without a gateway everything leaves through the tunnel, so the program just starts, and a direct
# program is an excluded one.
rm -rf "$tmp/cgroup-only" "$tmp/cgroup-direct"
test "$(gateway mullvad-only echo started)" = "started"
gateway direct sh -c 'echo "$$" > "$1"' sh "$tmp/pid"
test "$(cat "$tmp/cgroup/cgroup.procs")" = "$(cat "$tmp/pid")"
test ! -e "$tmp/cgroup-only"
test ! -e "$tmp/cgroup-direct"

# DNS for the whole system: systemd-resolved gets the servers with the domain "~.", so it asks no
# server that a network announces; a tunnel's own DNS ends that.
dns() {
    : > "$tmp/mock.log"
    env PATH="$tmp/bin:/usr/bin:/bin" MOCK_LOG="$tmp/mock.log" MOCK_ACTIVE_UNITS="${MOCK_ACTIVE_UNITS:-}" \
        WIREGUARD_RESOLV_CONF="$tmp/resolv.conf" WIREGUARD_RESOLVED_DROPIN="$tmp/resolved/wireguard.conf" \
        "$dns_helper" "$@" >/dev/null
}
MOCK_ACTIVE_UNITS=systemd-resolved dns global 100.80.0.2
printf '%s\n' '[Resolve]' 'DNS=100.80.0.2' 'Domains=~.' > "$tmp/resolved.expected"
cmp "$tmp/resolved.expected" "$tmp/resolved/wireguard.conf"
grep -Fxq 'systemctl reload systemd-resolved' "$tmp/mock.log"
printf '%s\n' 'nameserver 100.80.0.2' 'options edns0 trust-ad' > "$tmp/resolv.expected"
cmp "$tmp/resolv.expected" "$tmp/resolv.conf"
rm -r "$tmp/resolved"
dns global 9.9.9.9 149.112.112.112
printf '%s\n' 'nameserver 9.9.9.9' 'nameserver 149.112.112.112' 'options edns0 trust-ad' > "$tmp/resolv.expected"
cmp "$tmp/resolv.expected" "$tmp/resolv.conf"
test ! -e "$tmp/resolved"
if dns global 2>/dev/null; then
    echo "the DNS helper accepted an empty server list" >&2
    exit 1
fi

echo "All tests passed"
