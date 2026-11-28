#!/usr/bin/env bash
# Offline test of scripts/verify-gardian-networkpolicy.sh's decision logic with a stub `kubectl` that
# simulates a cluster. Proves the script reports correctly; does NOT prove any real CNI's behaviour.
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"

cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# FAKE_ENFORCE=1 -> the CNI blocks the canary; FAKE_POLICY=correct|allow-all simulates what gardian-ingress does
args="$*"
case "$args" in
  "config current-context") echo fake ;;
  "get svc gardian "*|"get networkpolicy gardian-ingress "*) exit 0 ;;
  "create namespace "*) exit 0 ;;
  "apply -f -")
      y="$(cat)"
      name="$(printf '%s\n' "$y" | sed -n 's/^metadata: {name: \([^,]*\),.*/\1/p' | head -1)"
      ns="$(printf '%s\n' "$y" | sed -n 's/^metadata: {name: [^,]*, namespace: \([^,]*\),.*/\1/p' | head -1)"
      lbl="$(printf '%s\n' "$y" | sed -n 's/.*labels: {\(.*\)}}$/\1/p' | head -1)"
      [ -n "$name" ] && printf '%s|%s|%s\n' "$name" "$ns" "$lbl" >> "$T/pods" ;;
  "wait "*) exit 0 ;;
  "get pod canary-server "*) echo 10.0.0.9 ;;
  "logs "*)
      pod="$2"; line="$(grep "^$pod|" "$T/pods" | tail -1)"; ns="$(cut -d'|' -f2 <<<"$line")"; lbl="$(cut -d'|' -f3 <<<"$line")"
      if [ "$pod" = canary-client ]; then [ "${FAKE_ENFORCE:-1}" = 1 ] && echo RC=1 || echo RC=0; exit 0; fi
      if [ "${FAKE_POLICY:-correct}" = allow-all ]; then echo RC=0; exit 0; fi
      if { [ "$ns" = agents ] && grep -q 'name: guilhem' <<<"$lbl"; } || { [ "$ns" = occitan-system ] && grep -q 'farga-token-minter' <<<"$lbl"; }; then echo RC=0; else echo RC=1; fi ;;
  "delete "*) exit 0 ;;
  *) echo "unexpected kubectl: $args" >&2; exit 99 ;;
esac
STUB
chmod +x "$T/bin/kubectl"; export T PATH="$T/bin:$PATH"
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }

: > "$T/pods"; rc=0; FAKE_ENFORCE=1 FAKE_POLICY=correct scripts/verify-gardian-networkpolicy.sh >"$T/o1" 2>&1 || rc=$?
[ "$rc" -eq 0 ] && ok "correct policy on an enforcing CNI: exit 0" || { bad "expected exit 0, got $rc"; cat "$T/o1" >&2; }
[ "$(grep -c '^ok:' "$T/o1")" -ge 5 ] && ok "all four Gardian expectations + the canary reported ok" || bad "missing ok lines"

: > "$T/pods"; rc=0; FAKE_ENFORCE=0 scripts/verify-gardian-networkpolicy.sh >"$T/o2" 2>&1 || rc=$?
{ [ "$rc" -eq 2 ] && grep -q "does not enforce" "$T/o2"; } && ok "a CNI that does not enforce: exit 2, no Gardian verdict given" || bad "non-enforcing CNI must exit 2 (got $rc)"
grep -q "gardian:" "$T/o2" && bad "reported Gardian results despite a failed canary" || ok "no Gardian results after a failed canary"

: > "$T/pods"; rc=0; FAKE_ENFORCE=1 FAKE_POLICY=allow-all scripts/verify-gardian-networkpolicy.sh >"$T/o3" 2>&1 || rc=$?
{ [ "$rc" -eq 1 ] && grep -q "FAIL: agents/ any other pod" "$T/o3"; } && ok "an allow-all policy is caught: exit 1, stand-in agent pod reached Gardian" || { bad "allow-all policy must exit 1 (got $rc)"; cat "$T/o3" >&2; }

scripts/verify-gardian-networkpolicy.sh --dry-run >/dev/null && ok "--dry-run runs without a cluster" || bad "dry-run"

[ "$fail" -eq 0 ] && echo "verify-gardian-networkpolicy test: all good" || { echo "verify-gardian-networkpolicy test: FAILED" >&2; exit 1; }
