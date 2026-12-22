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
    [ -n "${MOCK_WG_INTERFACES:-}" ] && echo "$MOCK_WG_INTERFACES"
    exit 0
fi
[ "${3:-}" = "fwmark" ] && echo "${MOCK_WG_FWMARK:-off}"
EOF

cat > "$tmp/bin/wg-quick" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
EOF

cat > "$tmp/bin/nft" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_NFT_LOG"
exit 0
EOF

cat > "$tmp/bin/notify-send" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_NOTIFY_LOG"
EOF

cat > "$tmp/bin/curl" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$MOCK_CURL_LOG"
[ "$#" -eq 4 ]
[ "$1" = "-fsS" ]
[ "$2" = "https://api.mullvad.net/www/relays/all/" ]
[ "$3" = "-o" ]
PATH=/usr/bin:/bin cp "$MOCK_CURL_PAYLOAD" "$4"
exit "${MOCK_CURL_STATUS:-0}"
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
    *) printf 'systemctl %s\n' "$*" >> "$MOCK_LOG"
        [ "${MOCK_SYSTEMCTL_FAIL:-0}" = "0" ] ;;
esac
EOF

chmod +x "$tmp/bin/ip" "$tmp/bin/wg" "$tmp/bin/wg-quick" \
    "$tmp/bin/nft" "$tmp/bin/notify-send" "$tmp/bin/curl" \
    "$tmp/bin/mktemp" "$tmp/bin/cp" "$tmp/bin/mv" "$tmp/bin/systemctl"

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
        WIREGUARD_PRIVILEGE_CMD="" \
        WIREGUARD_CONFIG_DIR="$tmp/config" \
        WIREGUARD_CGROUP_PATH="$tmp/cgroup" \
        WIREGUARD_DEVICE_JSON="$tmp/device.json" \
        WIREGUARD_RELAYS_JSON="$tmp/relays.json" \
        WIREGUARD_LAST_FILE="$tmp/last" \
        WIREGUARD_LAN_FILE="$tmp/lan" \
        WIREGUARD_DEFAULT_RELAY_FILE="$tmp/default-relay" \
        WIREGUARD_DNS_HELPER="/usr/local/bin/wireguard-dns.sh" \
        WIREGUARD_NETWORK_TIMEOUT="${WIREGUARD_NETWORK_TIMEOUT:-30}" \
        WIREGUARD_NETWORKD_DROPIN="$tmp/networkd.conf.d/wireguard.conf" \
        "$script" "$@"
}

dash -n "$script"
dash -n "$dns_helper"
dash -n "$repo_dir/init/openrc/wireguard-autoconnect"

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

echo "All tests passed"
