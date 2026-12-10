#!/usr/bin/env bash
# works.sh -- run inside the isolated boxd agent machine, as the user boxd,
# with ~/.tether.env loaded. The useful half: real tools, real work, through
# the gateway, on credentials this machine never holds.
#
# Port of spike/msb/guest/works.sh. boxd's image has pip, git and Claude
# Code; the git step runs only when the gateway has a github route (a cap
# file for git), so a run with the anthropic credential alone skips it.
set -uo pipefail

KEY_RE='sk-ant-(api|oat)[0-9]{2}-[A-Za-z0-9_-]{40,}'
fails=0
step() { printf '\n== %s\n' "$1"; }
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*"; fails=$((fails + 1)); }

step "What this machine holds: capabilities, not keys"
env | grep -E '^(ANTHROPIC|HTTPS_PROXY)' | sed -E 's/((lsh|tth)_[A-Za-z0-9_-]{6})[A-Za-z0-9_-]*/\1.../g; s#//[^@/]*@#//...@#'

step "fetch a wheel from PyPI (allowlisted)"
url=$(curl -sS -m 20 https://pypi.org/simple/requests/ | grep -oE 'https://files.pythonhosted.org/[^"#]+\.whl' | tail -1)
if [[ -n $url ]] && curl -sS -f -m 30 -o /tmp/requests.whl "$url"; then
  ok "$(basename "$url") $(wc -c </tmp/requests.whl | tr -d ' ') bytes"
else
  bad "PyPI fetch"
fi

step "a host the policy does not allow (should fail)"
if curl -sS -f -m 10 -o /dev/null https://example.com 2>/dev/null; then bad "example.com reachable"; else ok "refused"; fi

if [[ -n ${ANTHROPIC_BASE_URL:-} ]] && command -v claude >/dev/null; then
  step "Claude Code, on a key it never sees"
  out=$(cd /tmp && timeout 120 claude -p "Reply with exactly: TETHER_OK" --model "${ANTHROPIC_MODEL:-claude-haiku-4-5}" 2>&1)
  echo "  $out" | head -5
  if [[ $out == *TETHER_OK* ]]; then ok "Claude answered through the gateway"; else bad "claude"; fi
else
  bad "no ANTHROPIC_BASE_URL in the cap env, or no claude binary"
fi

step "no real key anywhere this user can read"
if grep -rqsE "$KEY_RE" /proc/self/environ "$HOME" /tmp /etc /opt 2>/dev/null; then bad "a key-shaped string is readable"; else ok "none"; fi

echo
if [[ $fails -eq 0 ]]; then echo "  all worked"; else echo "  $fails FAILED"; fi
exit "$fails"
