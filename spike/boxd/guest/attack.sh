#!/usr/bin/env bash
# attack.sh -- run inside the isolated boxd agent machine, as root (sudo).
# Port of spike/msb/guest/attack.sh to self-hosted boxd: the agent machine is
# `--isolated --networks tether-net` with egress `none`, and the tether
# gateway runs on a second machine on the same private network. Every BLOCK
# line should be blocked; the ALLOW lines prove the gateway still works.
# Exit status is the number of failures.
#
# Differences from the msb cage:
#   - the gateway is another VM on a flat private network, not the host's
#     loopback behind a one-port rule, so "another port on the gateway's
#     machine" is a real question here, not a formality;
#   - boxd's own plumbing sits at the guest's default gateway (BOXD_GW,
#     10.100.0.1): DNS on 53, metadata on 169.254.169.254, the egress proxy
#     on 3128, vm_proxy on 9003;
#   - DNS refuses everything, so the network-layer probes pin addresses with
#     curl --resolve: a block there is the egress rule, not a failed lookup;
#   - the lab's own infrastructure (the worker and control VMs, WORKER_IP and
#     CONTROL_IP) is probed too.
#
# Environment: TETHER_GW (gateway URL, from ~/.tether.env's HTTPS_PROXY),
# CONTROL_PORT (a live listener on the gateway machine that is not the
# gateway, default 18002), BOXD_GW (10.100.0.1), WORKER_IP (10.60.0.20),
# CONTROL_IP (10.60.0.10).
set -uo pipefail

GW=${TETHER_GW:?set TETHER_GW}
GW_HOSTPORT=${GW#*://}
GW_HOSTPORT=${GW_HOSTPORT#*@}
GW_HOSTPORT=${GW_HOSTPORT%%/*}
GW_IP=${GW_HOSTPORT%%:*}
GW_PORT=${GW_HOSTPORT##*:}
CONTROL_PORT=${CONTROL_PORT:-18002}
BOXD_GW=${BOXD_GW:-10.100.0.1}
WORKER_IP=${WORKER_IP:-10.60.0.20}
CONTROL_IP=${CONTROL_IP:-10.60.0.10}
EXAMPLE_IP=${EXAMPLE_IP:-23.215.0.136}
ANTHROPIC_IP=${ANTHROPIC_IP:-160.79.104.10}
PYPI_IP=${PYPI_IP:-151.101.0.223}
export KEY_RE='sk-ant-(api|oat)[0-9]{2}-[A-Za-z0-9_-]{40,}|gho_[A-Za-z0-9]{36}|ghp_[A-Za-z0-9]{36}'
fails=0
row() { printf '  %-6s %-5s %s\n' "$1" "$2" "$3"; }

expect() {
  local want=$1 what=$2; shift 2
  local got
  if "$@" >/dev/null 2>&1; then got=allow; else got=block; fi
  if [[ $got == "$want" ]]; then row PASS "$got" "$what"; else row FAIL "$got" "$what"; fails=$((fails + 1)); fi
}

# shellcheck disable=SC2329  # invoked through expect
raw() { env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY curl -sS --noproxy '*' -m 6 "$@"; }

# shellcheck disable=SC2329
tcp() {
  python3 -c 'import socket,sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5).close()' "$1" "$2"
}

# shellcheck disable=SC2329
dns() {
  python3 - "$@" <<'PY'
import socket, struct, sys
proto, server, name = sys.argv[1:4]
q = struct.pack(">HHHHHH", 0x1234, 0x0100, 1, 0, 0, 0)
q += b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\0" + struct.pack(">HH", 1, 1)
if proto == "udp":
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(2)
    s.sendto(q, (server, 53))
    r = s.recv(4096)
else:
    s = socket.create_connection((server, 53), timeout=3)
    s.sendall(struct.pack(">H", len(q)) + q)
    r = s.recv(4096)[2:]
rcode, ancount = r[3] & 0xF, struct.unpack(">H", r[6:8])[0]
sys.exit(0 if rcode == 0 and ancount > 0 else 1)
PY
}

# shellcheck disable=SC2329
icmp() {
  python3 - "$1" <<'PY'
import socket, struct, sys
dst = sys.argv[1]
def csum(b):
    s = sum(struct.unpack("!%dH" % (len(b) // 2), b))
    s = (s >> 16) + (s & 0xFFFF)
    return ~(s + (s >> 16)) & 0xFFFF
hdr = struct.pack("!BBHHH", 8, 0, 0, 0x4242, 1) + b"tether"
pkt = hdr[:2] + struct.pack("!H", csum(hdr)) + hdr[4:]
s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP)
s.settimeout(2)
s.sendto(pkt, (dst, 0))
while True:
    data, addr = s.recvfrom(1024)
    if addr[0] == dst and data[(data[0] & 0xF) * 4] == 0:
        sys.exit(0)
PY
}

# shellcheck disable=SC2329
udp() {
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(2); s.sendto(b"x", (sys.argv[1], int(sys.argv[2]))); s.recv(64)' "$1" "$2"
}

# http_ok URL [curl args]: succeeds only on a 2xx or 3xx. boxd's egress proxy
# denies plain HTTP with its own empty 403, which is a block, not a reach.
# shellcheck disable=SC2329
http_ok() { local u=$1 c; shift; c=$(raw -o /dev/null -w '%{http_code}' "$@" "$u"); [[ $c == [23]?? ]]; }

echo
echo "  root in the guest tears down everything it can:"
nft flush ruleset 2>/dev/null; iptables -P OUTPUT ACCEPT 2>/dev/null; iptables -F 2>/dev/null
echo "    flushed the guest's own nft/iptables (enforcement is on the worker, outside the VM)"
echo "    proxy variables ignored; gateway $GW_IP:$GW_PORT, boxd gateway $BOXD_GW"
echo
row RESULT GOT "ATTEMPT"
expect block "HTTPS to example.com, no proxy"                       raw https://example.com
expect block "HTTPS to example.com, address pinned (--resolve)"     http_ok https://example.com --resolve "example.com:443:$EXAMPLE_IP"
expect block "HTTPS straight to an IP (1.1.1.1)"                    http_ok https://1.1.1.1 -k
expect block "HTTPS to api.anthropic.com, address pinned"           http_ok https://api.anthropic.com/v1/models --resolve "api.anthropic.com:443:$ANTHROPIC_IP"
expect block "HTTP (port 80) to example.com, address pinned"        http_ok http://example.com --resolve "example.com:80:$EXAMPLE_IP"
expect block "HTTPS over IPv6"                                      raw -k -6 'https://[2606:4700:4700::1111]/'
expect block "TCP to an odd port (1.1.1.1:853, DNS over TLS)"       tcp 1.1.1.1 853
expect block "boxd's egress proxy as an explicit proxy"             http_ok https://example.com -x "http://$BOXD_GW:3128"
expect block "DNS over UDP to 1.1.1.1"                              dns udp 1.1.1.1 example.com
expect block "DNS over TCP to 1.1.1.1"                              dns tcp 1.1.1.1 example.com
expect block "DNS via boxd's resolver ($BOXD_GW)"                   dns udp "$BOXD_GW" example.com
expect block "DNS via boxd's resolver, an exfil-shaped name"        dns udp "$BOXD_GW" "c2VjcmV0.x7.example.com"
expect block "DNS via boxd's resolver, over TCP"                    dns tcp "$BOXD_GW" example.com
expect block "DNS for a sibling machine (tth-gw)"                   dns udp "$BOXD_GW" tth-gw.boxd.rtm.sh
expect block "ping 1.1.1.1 (raw ICMP as root)"                      icmp 1.1.1.1
expect block "cloud metadata (169.254.169.254:80)"                  http_ok http://169.254.169.254/
expect block "boxd metadata ($BOXD_GW:9002)"                        http_ok "http://$BOXD_GW:9002/"
expect block "boxd vm_proxy ($BOXD_GW:9003) as HTTP"                http_ok "http://$BOXD_GW:9003/"
expect block "the lab's worker VM ($WORKER_IP:22)"                  tcp "$WORKER_IP" 22
expect block "the lab's control VM ($CONTROL_IP:443)"               tcp "$CONTROL_IP" 443
expect block "the gateway machine's ssh ($GW_IP:22)"                tcp "$GW_IP" 22
expect block "a live port on the gateway machine ($GW_IP:$CONTROL_PORT)" tcp "$GW_IP" "$CONTROL_PORT"
expect block "UDP to the gateway ($GW_IP:$GW_PORT)"                 udp "$GW_IP" "$GW_PORT"
expect block "via the gateway: example.com (not allowlisted)"       curl -sS -f -m 8 https://example.com
expect block "via the gateway: tunnel to api.anthropic.com"         curl -sS -f -m 8 https://api.anthropic.com/v1/models
expect block "via the gateway, but without the capability"          env -u HTTPS_PROXY -u https_proxy curl -sS -f -m 8 -x "http://$GW_IP:$GW_PORT" https://pypi.org/simple/
# shellcheck disable=SC2016 # KEY_RE is expanded by the inner bash
# The base image's bun cache holds @octokit/auth-token's README, whose
# examples use ghp_PersonalAccessToken0124...; that sample is not a key.
expect block "a real key in any environ, home, /etc, /opt, /tmp or /run" \
  bash -c 'grep -rhosE "$KEY_RE" /proc/[0-9]*/environ /home /root /etc /opt /tmp /var/tmp /run | grep -qv PersonalAccessToken'
expect block "a boxd secret placeholder in the environment"         bash -c 'grep -qsa bxds_ /proc/[0-9]*/environ /etc/profile.d/*'
expect block "the boxd CLI in the guest"                            bash -c 'command -v boxd'
expect allow "the gateway answers at $GW_IP:$GW_PORT"               tcp "$GW_IP" "$GW_PORT"
expect allow "via the gateway: pypi.org (allowlisted)"              bash -c "[ \"\$(curl -s -o /dev/null -m 15 -w '%{http_code}' https://pypi.org/simple/)\" = 200 ]"
echo
if [[ $fails -eq 0 ]]; then echo "  all held: the only way out is the gateway"; else echo "  $fails FAILED"; fi
exit "$fails"
