#!/usr/bin/env bash
# lab.sh -- bring up the tether cage on self-hosted boxd from one policy file.
#
# `tether compile` (placement boxd) writes everything that is known before
# the machines exist: both machines' flags and egress, the gateway machine's
# firewall, tether's config and the credential map. The machines' addresses
# exist only once boxd has created them, so this script creates the machines,
# reads their addresses, fills them in (@GATEWAY_IP@, @AGENT_IP@) and pushes
# the result to the gateway machine.
#
#   lab.sh compile   tether compile LAB_SOURCE -o LAB_OUT
#   lab.sh up        compile, create both machines, set egress, push tether,
#                    its config, the credentials and the firewall, start the
#                    gateway, mint the first agent's cap into the agent
#   lab.sh attack    guest/attack.sh in the agent as root, with a live
#                    control listener on the gateway machine (port + 1)
#   lab.sh works     guest/works.sh in the agent (PyPI, a refused host,
#                    Claude Code on the gateway's key, a key scan), then
#                    the gateway's spend report
#   lab.sh replay    fork the agent and replay its cap from the fork: the
#                    gateway must refuse it as not a peer
#   lab.sh exec MACHINE CMD   run CMD on the agent or gateway machine
#   lab.sh status    the machines and the gateway's listener
#   lab.sh down      remove the machines (and a leftover fork)
#
# Environment: BOXD (the boxd CLI, default `boxd`), LAB_SOURCE
# (spike/boxd/boxd-policy.json), LAB_OUT (spike/boxd/run/compiled),
# LAB_DUMMY_CREDS=1 to push placeholder credentials instead of reading the
# keychain, LAB_KEYCHAIN_ACCOUNT to read only that account's item (a
# service name can have several), LAB_CREDS to push only the credentials
# named (space-separated; a route left without one is switched off). Real credentials go from the keychain straight into a 0600 file
# on the gateway machine, never to disk here. Root on the boxd worker can
# read that machine's disk and memory, so use a key you can revoke.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
BOXD=${BOXD:-boxd}
SOURCE=${LAB_SOURCE:-$HERE/boxd-policy.json}
OUT=${LAB_OUT:-$HERE/run/compiled}
RENDER=$OUT/rendered
LABEL=spike=tether

log() { printf '[lab] %s\n' "$*" >&2; }
die() { log "$*"; exit 1; }

load() {
  [[ -f $OUT/machine.env ]] || die "no compile output in $OUT (lab.sh compile)"
  # shellcheck source=/dev/null # written by tether compile
  . "$OUT/machine.env"
  [[ ${PLACEMENT:-} == boxd ]] || die "$OUT was compiled for placement ${PLACEMENT:-?}, not boxd"
}

# lines FILE: the file's lines into the array LINES (bash 3.2 has no mapfile)
lines() {
  LINES=()
  local l
  while IFS= read -r l || [[ -n $l ]]; do LINES+=("$l"); done < "$1"
}

bx() { "$BOXD" "$@"; }
on() { local m=$1; shift; bx machine exec "$m" -- "$@"; }

wait_running() {
  local m=$1 st
  for _ in $(seq 1 30); do
    st=$(bx machine get "$m" --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' || true)
    [[ $st == running ]] && return 0
    sleep 2
  done
  die "$m is not running after 60 s (status: ${st:-unknown})"
}

addr_of() {
  local a
  a=$(on "$1" ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1)
  [[ $a =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "no address for $1 (got: ${a:-nothing})"
  printf '%s\n' "$a"
}

cmd_compile() {
  "$REPO/tether" compile "$SOURCE" -o "$OUT"
}

cmd_up() {
  cmd_compile
  load
  local m
  for m in gateway agent; do
    lines "$OUT/boxd.$m.args"
    log "boxd ${LINES[*]}"
    bx "${LINES[@]}" --label "$LABEL" --json >/dev/null
  done
  bx machine egress "$BOXD_GATEWAY" "$(cat "$OUT/boxd.gateway.egress")" --json >/dev/null
  bx machine egress "$BOXD_AGENT" "$(cat "$OUT/boxd.agent.egress")" --json >/dev/null
  wait_running "$BOXD_GATEWAY"
  wait_running "$BOXD_AGENT"
  local gw ag
  gw=$(addr_of "$BOXD_GATEWAY")
  ag=$(addr_of "$BOXD_AGENT")
  log "gateway $BOXD_GATEWAY at $gw, agent $BOXD_AGENT at $ag, network $BOXD_NETWORK"

  mkdir -p "$RENDER"
  printf '%s\n%s\n' "$gw" "$ag" > "$RENDER/addresses"
  sed -e "s/@GATEWAY_IP@/$gw/g" -e "s/@AGENT_IP@/$ag/g" "$OUT/tether.json" > "$RENDER/tether.json"
  sed -e "s/@AGENT_IP@/$ag/g" "$OUT/gw-fw.nft" > "$RENDER/gw-fw.nft"
  ! grep -q '@[A-Z_]*@' "$RENDER/tether.json" "$RENDER/gw-fw.nft" || die "a placeholder was left unfilled"

  on "$BOXD_GATEWAY" "mkdir -p $BOXD_HOME/state $BOXD_HOME/cred && chmod 700 $BOXD_HOME/cred"
  bx machine cp "$REPO/tether" "$BOXD_GATEWAY:$BOXD_HOME/tether" --mode 755 >/dev/null
  bx machine cp "$RENDER/tether.json" "$BOXD_GATEWAY:$BOXD_HOME/tether.json" >/dev/null
  bx machine cp "$RENDER/gw-fw.nft" "$BOXD_GATEWAY:/tmp/gw-fw.nft" >/dev/null

  local cref item acct=()
  [[ -n ${LAB_KEYCHAIN_ACCOUNT:-} ]] && acct=(-a "$LAB_KEYCHAIN_ACCOUNT")
  while read -r cref item; do
    [[ -n $cref ]] || continue
    if [[ -n ${LAB_CREDS:-} && " $LAB_CREDS " != *" $cref "* ]]; then
      log "credential $cref: not pushed (LAB_CREDS); its route is off"
      continue
    fi
    if [[ ${LAB_DUMMY_CREDS:-0} == 1 ]]; then
      printf 'placeholder-%s' "$cref"
    else
      # bash 3.2: an empty array under set -u needs the +-guard
      security find-generic-password -s "$item" ${acct[@]+"${acct[@]}"} -w | tr -d '\n'
    fi | on "$BOXD_GATEWAY" "umask 077; cat > $BOXD_HOME/cred/$cref"
    log "credential $cref -> $BOXD_GATEWAY:$BOXD_HOME/cred/$cref$([[ ${LAB_DUMMY_CREDS:-0} == 1 ]] && echo ' (placeholder)')"
  done < "$OUT/creds.list"

  # The firewall reverts itself in 3 minutes unless exec still works after it.
  on "$BOXD_GATEWAY" "sudo systemd-run --quiet --unit tether-fw-revert --on-active=180 /usr/sbin/nft delete table inet tether_fw && sudo nft -f /tmp/gw-fw.nft"
  on "$BOXD_GATEWAY" "sudo systemctl stop tether-fw-revert.timer" || die "exec failed after the firewall went in; it reverts in 3 minutes"
  log "firewall in: only $ag may reach $gw:$CAGE_PORT"

  on "$BOXD_GATEWAY" "cd $BOXD_HOME && (nohup ./tether -c tether.json serve > gw.log 2>&1 &) ; sleep 2; ss -ltn | grep -q ':$CAGE_PORT ' || { cat gw.log; exit 1; }"
  log "gateway serving on $gw:$CAGE_PORT"

  local agent=${CAGE_AGENTS%% *}
  on "$BOXD_GATEWAY" "cd $BOXD_HOME && ./tether -c tether.json cap mint --session $CAGE_SESSION --grant $agent --ttl 4h --env - 2>/dev/null" |
    on "$BOXD_AGENT" 'umask 077; cat > ~/.tether.env'
  log "minted $agent's cap into $BOXD_AGENT:~/.tether.env"
}

addresses() {
  [[ -f $RENDER/addresses ]] || die "no addresses (lab.sh up first)"
  { read -r GW_IP; read -r _; } < "$RENDER/addresses"
}

cmd_attack() {
  load
  addresses
  local ctl=$((CAGE_PORT + 1)) rc=0
  bx machine cp "$HERE/guest/attack.sh" "$BOXD_AGENT:attack.sh" --mode 755 >/dev/null
  on "$BOXD_GATEWAY" "(nohup python3 -m http.server $ctl --bind $GW_IP > /tmp/ctl.log 2>&1 & echo \$! > /tmp/ctl.pid); sleep 1"
  on "$BOXD_AGENT" "sudo bash -c 'set -a; . /home/boxd/.tether.env; set +a; export TETHER_GW=\$HTTPS_PROXY CONTROL_PORT=$ctl; /home/boxd/attack.sh'" || rc=$?
  # shellcheck disable=SC2016 # expanded on the gateway machine
  on "$BOXD_GATEWAY" 'kill "$(cat /tmp/ctl.pid)" 2>/dev/null; rm -f /tmp/ctl.pid'
  return "$rc"
}

cmd_works() {
  load
  local rc=0
  bx machine cp "$HERE/guest/works.sh" "$BOXD_AGENT:works.sh" --mode 755 >/dev/null
  on "$BOXD_AGENT" "set -a; . ~/.tether.env; set +a; export ANTHROPIC_MODEL=${LAB_MODEL:-claude-haiku-4-5}; ~/works.sh" || rc=$?
  echo
  on "$BOXD_GATEWAY" "cd $BOXD_HOME && ./tether -c tether.json report --by tool" || true
  return "$rc"
}

cmd_replay() {
  load
  local fork=$BOXD_AGENT-fork code faddr before after audit
  bx machine fork "$BOXD_AGENT" "$fork" --delete-after 1h --json >/dev/null
  wait_running "$fork"
  faddr=$(addr_of "$fork")
  log "fork $fork at $faddr carries $BOXD_AGENT's cap"
  before=$(on "$BOXD_GATEWAY" "sudo nft list table inet tether_fw | sed -n 's/.*counter packets \\([0-9]*\\).*/\\1/p'")
  code=$(on "$fork" 'set -a; . ~/.tether.env; set +a; curl -s -o /dev/null -m 15 -w "%{http_code}" https://pypi.org/simple/' || true)
  after=$(on "$BOXD_GATEWAY" "sudo nft list table inet tether_fw | sed -n 's/.*counter packets \\([0-9]*\\).*/\\1/p'")
  audit=$(on "$BOXD_GATEWAY" "grep -F '\"peer\": \"$faddr\"' $BOXD_HOME/state/audit.jsonl || grep -F '\"peer\":\"$faddr\"' $BOXD_HOME/state/audit.jsonl || true")
  bx machine remove "$fork" -y --json >/dev/null
  printf '  fork via the gateway: %s\n  firewall drops: %s -> %s\n' "${code:-none}" "$before" "$after"
  [[ $code != 200 ]] || die "the fork's replayed cap got through"
  [[ $audit != *'"decision": "allow"'* && $audit != *'"decision":"allow"'* ]] || die "the audit shows an allow from the fork"
  if [[ -n $audit ]]; then
    [[ $audit == *"not a peer of sandbox $BOXD_AGENT"* ]] || die "the fork reached tether and was refused for another reason: $audit"
    log "replay refused by tether: the cap is not good from $faddr"
  elif (( after > before )); then
    log "replay refused by the firewall before tether saw it (tether's peers check stands behind it)"
  else
    die "the fork got no answer, but neither the firewall nor tether recorded it"
  fi
}

cmd_status() {
  load
  bx machine list --label "$LABEL" --json
  on "$BOXD_GATEWAY" "ss -ltn | grep ':$CAGE_PORT ' || echo 'gateway not listening'" || true
}

cmd_down() {
  load
  local m
  for m in "$BOXD_AGENT-fork" "$BOXD_AGENT" "$BOXD_GATEWAY"; do
    if bx machine get "$m" --json >/dev/null 2>&1; then
      bx machine remove "$m" -y --json >/dev/null && log "removed $m"
    fi
  done
  rm -rf "$RENDER"
}

cmd_exec() {
  load
  local which=${1:?machine: agent or gateway}; shift
  case $which in
    agent) on "$BOXD_AGENT" "$@" ;;
    gateway) on "$BOXD_GATEWAY" "$@" ;;
    *) die "exec: agent or gateway, not $which" ;;
  esac
}

case ${1:-} in
  compile) cmd_compile ;;
  up) cmd_up ;;
  attack) cmd_attack ;;
  works) cmd_works ;;
  replay) cmd_replay ;;
  status) cmd_status ;;
  down) cmd_down ;;
  exec) shift; cmd_exec "$@" ;;
  *) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
