# WireGuard Mullvad Manager

Small POSIX shell manager for Mullvad WireGuard connections, nftables kill
rules, LAN blocking and cgroup-based split tunneling.

## Requirements

`wireguard-tools`, `iproute2`, `nftables`, `jq` and `curl`. The menu also uses
`rofi` and `notify-send`. Split tunneling requires cgroup v2.

## Configuration

Copy `config/device.example.json` to one of these paths and add your Mullvad
device values:

- `~/.config/wireguard/device.json`
- `/etc/wireguard/device.json`

The relay list is downloaded with:

```sh
wireguard.sh update
```

Set a boot relay in `~/.config/wireguard/default-relay` or
`/etc/wireguard/default-relay`. Runtime files stay under `/var/cache` and
generated profiles under `/etc/wireguard`.

Only interfaces named like Mullvad relays (`se-got-wg-001`) count as the
tunnel; other WireGuard interfaces, such as a pipe to an own server, are left
alone. The IPv6 kill rule drops IPv6 on every interface but the tunnel; list
interfaces that keep IPv6, such as `tailscale0` or that pipe, in
`/etc/wireguard/ipv6-allowed-ifaces`, separated by spaces or lines.

wg-quick adds its routing rules without a priority, so the kernel places them
above all other rules, also above Tailscale's (5210–5270). To keep such rules
first, write a priority such as `32000` to `/etc/wireguard/rule-priority`: after
each connect the tunnel's rules move to that priority and the next one.

## Usage

```sh
wireguard.sh connect se-got-wg-001
wireguard.sh disconnect
wireguard.sh reconnect
wireguard.sh exclude command args
wireguard.sh direct command args
wireguard.sh mullvad-only command args
```

`init/systemd` and `init/openrc` contain service definitions. Install
`bin/wireguard.sh` as `/usr/local/bin/wireguard.sh` and the DNS helper as
`/usr/local/bin/wireguard-dns.sh` before enabling either service.

The systemd service refreshes the relay list before each start. The update uses
one API request without retries or extra waits. If downloading, validating or
saving the list fails, it logs a warning and connects using the existing cache.
Inspect service output with `journalctl -u wireguard-autoconnect.service`.
The OpenRC service connects first with the cached list and refreshes it
afterwards through the tunnel, so the refresh also works behind a kill switch
that lets only tunnel traffic out.

## systemd-networkd

systemd-networkd deletes routing rules it did not create whenever it
reconfigures a link, for example after a short cable drop. wg-quick's rules
carry all traffic into the tunnel, so without them traffic leaves outside the
VPN. When systemd-networkd is running, `connect` and `reconnect` therefore
write `/etc/systemd/networkd.conf.d/wireguard.conf` with
`ManageForeignRoutingPolicyRules=no` and restart systemd-networkd once to
apply it. If that fails, they warn and connect anyway.

## Failover check

`wireguard.sh check` tests the tunnel once and repairs it. Run it from cron as
root every minute; it is quiet while the tunnel works:

```
* * * * * PATH=/usr/sbin:/usr/bin:/sbin:/bin /usr/local/bin/wireguard.sh check >/dev/null 2>&1
```

1. It pings 9.9.9.9 and then 1.1.1.1 through the tunnel. One answer ends the
   check.
2. With a fallback (below), it then pings the own server's address. Without an
   answer the home line is down, so nothing changes.
3. It tries other relays. Each first gets a WireGuard handshake from a separate
   interface, `wgprobe`, which has no addresses or routes, so no traffic passes
   through it. A relay that answers is connected and must then carry a ping.
   The first relay that does stays in use, also after a reboot.
4. If no relay works, traffic moves to the own server. Two routing rules go in
   first; then the dead tunnel goes down and DNS falls back to Quad9.
5. While the own server carries the traffic, every check tries the relays
   again, starting with the last one. The first that works takes over, and
   then the fallback rules go. A manual `connect` or `reconnect` also removes
   them.

`/etc/wireguard/failover` lists the relays to try, one place per line: a
country code or a country and city code, then how many relays. A line skips the
places of the lines before it, so the example tries three more Frankfurt
servers, one in another German city and one in Sofia. Mullvad's own servers
come before rented ones. Without the file, three others in the same city are
tried.

```
de-fra 3
de 1
bg-sof 1
```

`/etc/wireguard/fallback` turns on the fallback. It names the interface to the
own server, an address that answers through it, a routing table whose default
route leads into it, and a free rule priority before `rule-priority`. The
priority and the next one are used:

```
vps 10.199.0.1 200 31000
```

Each change of state writes one line to `/var/log/wireguard-check.log`, and
`/run/wireguard-exit` holds the current state. `wireguard.sh info` shows the
exit, the check's state, the last handshake, the paid-until date and the age of
the relay list. Root runs of `check`, `connect`, `disconnect`, `reconnect` and
`autoconnect` share the lock `/run/wireguard.lock`; a check that finds it taken
skips its minute.

## Gateway on another machine

A laptop whose way out is a home server needs no Mullvad tunnel of its own.
`/etc/wireguard/gateway` names the interface that leads to that server and its
address there. Tailscale then carries all traffic to it (exit node), and the
server also answers DNS:

```
tailscale0 100.80.0.2
```

`/etc/wireguard/fallback` has to exist as well, in the form shown above: its own
server takes over while the gateway does not answer, and excluded programs always
use it. The tunnel to it, with `Table = off` and `FwMark = 51820`, needs a routing
table and two rules, each for `ip -4` and `ip -6`:

```
PostUp = ip -4 route replace default dev %i table 200
PostUp = ip -4 rule add fwmark 51820 lookup main priority 1000
PostUp = ip -4 rule add fwmark 51821 lookup 200 priority 1001
```

Three routing rules keep everything else off the bare line, also while tailscaled
or the check is not running. They come after Tailscale's (5210–5270) and start at
the priority from `fallback`:

| Priority | Rule |
|---|---|
| 31000 | the main table without its default route, so the LAN stays reachable |
| 31001 | everything but the tunnels' own packets goes to the own server |
| 31002 | without that tunnel: "unreachable" |

- `check` pings the gateway, every 15 seconds with the systemd timer or every minute
  from cron. Without an answer for 10 seconds it clears the exit node, so the rules
  above lead to the own server, and sets DNS to Quad9. When the gateway answers
  again, it goes back. If neither answers, nothing changes.
- `check` also keeps the own server's tunnel usable. Some home routers hand on its
  packets with another source port; WireGuard then sends to that port, where nobody
  listens. `check` sets the `Endpoint` from the configuration again.
- `direct` runs a program over the bare line, outside every tunnel. Without a gateway
  `exclude` does the same.
- `mullvad-only` runs a program that may leave only through the gateway. Its
  packets carry DSCP 3, which tells the gateway to send them through Mullvad or to
  drop them. While the gateway is down they go nowhere.
- `disconnect` is the last resort, for example for a hotel's login page: traffic
  leaves over the bare line until `connect` or the next start.
- The menu shows the gateway's entries (below) and this machine's own switches.

With systemd, enable `wireguard-rules.service` (the rules, before the network
starts), `wireguard-gateway.service` in place of `wireguard-autoconnect.service`,
and `wireguard-check.timer`.

With OpenRC, add `wireguard-rules` to the boot runlevel and `wireguard-gateway` to the
default one in place of `wireguard-autoconnect`, and run `check` from cron.

On the server itself, `/etc/wireguard/dns` with the line `127.0.0.1` puts its own
DNS server, such as Pi-hole, in front of Mullvad's and Quad9's. Phones need this:
with the server as their exit node, Tailscale sends their questions to the first
name server in the server's `/etc/resolv.conf`.

## Paid-until date

`wireguard.sh account-set` reads the account number from the terminal without
echo, or from stdin, and keeps it in `/etc/wireguard/account` (mode 0600).
`wireguard.sh account` signs in the way Mullvad's app does and writes the date
to `/var/cache/mullvad-expiry`. The number and the sign-in token reach `curl`
on stdin, never on a command line. A daily cron line keeps the date fresh:

```
23 5 * * * PATH=/usr/sbin:/usr/bin:/sbin:/bin /usr/local/bin/wireguard.sh account >/dev/null 2>&1
```

## Remote menu

To steer the tunnel of another machine, such as a home server that is the exit
for the whole household, write its SSH destination to
`~/.config/wireguard/remote`, for example `user@192.0.2.1`. The menu then runs
each action there as `doas /usr/local/bin/wireguard.sh`, which needs a doas
rule without a password, and lists that machine's locations and relays.
Disconnect and the LAN switch are not offered: they would cut or change
everyone's traffic. When seven days or fewer are paid, the prompt says so.
