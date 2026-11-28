#!/usr/bin/env bash
# Offline test for scripts/setup-gardian-token-store.sh using stub `kubectl` and `bao` commands.
# Proves the plumbing, NOT OpenBao's behaviour: policy rendering, which token each step uses, that the
# new token reaches the Secret, the denial self-check, and that no token ever appears in a command line.
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"; : > "$T/kubectl.argv"; : > "$T/bao.log"; : > "$T/applied.yaml"

cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$T/kubectl.argv"
case "$*" in
  "get pod "*"-o name") echo "pod/openbao-0" ;;
  "get secret openbao "*) printf '%s' "$(printf 'ROOT-TOKEN-VALUE' | base64)" ;;
  "exec -i -n "*) # drop everything up to `-- sh -c`, run the script locally with our stdin
      while [ "$1" != "--" ]; do shift; done; shift; exec "$@" ;;
  "create secret generic "*) cat > "$T/secret.stdin"; echo "kind: Secret"; echo "data-len: $(wc -c < "$T/secret.stdin" | tr -d ' ')" ;;
  "apply -f -") cat >> "$T/applied.yaml" ;;
  "rollout restart "*) echo restarted >> "$T/applied.yaml" ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 99 ;;
esac
STUB
cat > "$T/bin/bao" <<'STUB'
#!/usr/bin/env bash
# logs: <subcommand> | token-in-env | stdin(first 40 chars)
in=""; [ -t 0 ] || in="$(cat || true)"
echo "bao $* | token=${BAO_TOKEN:-} | stdin=$(printf '%s' "$in" | tr '\n' '~')" >> "$T/bao.log"
case "$1 $2" in
  "token create") printf '{\n  "auth": {\n    "client_token": "s.NEWTOKEN123",\n    "accessor": "ACCESSOR456"\n  }\n}\n' ;;
  "policy list") [ "${BAO_TOKEN:-}" = "s.NEWTOKEN123" ] && exit 2 || exit 0 ;;  # scoped token is denied
  "delete secret/data/"*) [ "${BAO_TOKEN:-}" = "s.NEWTOKEN123" ] && [ "${FAKE_WIDE:-0}" != 1 ] && exit 2 || exit 0 ;;  # data-path delete denied (Gardian#35)
esac
exit 0
STUB
chmod +x "$T/bin/kubectl" "$T/bin/bao"
export T PATH="$T/bin:$PATH"

fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }

scripts/setup-gardian-token-store.sh --restart >"$T/out.txt" 2>&1 || { cat "$T/out.txt"; bad "script exited non-zero"; }

grep -q 'policy write gardian-token-store.*token=ROOT-TOKEN-VALUE.*secret/data/_gardian/tokens/\*' "$T/bao.log" && ok "token-store policy written with the root token, rendered paths" || bad "token-store policy"
grep -q 'policy write gardian-read.*token=ROOT-TOKEN-VALUE.*secret/data/occitan/\*' "$T/bao.log" && ok "read policy written with the root token, rendered paths" || bad "read policy"
grep -q 'token create -orphan -period=768h -policy=gardian-token-store -policy=gardian-read' "$T/bao.log" && ok "orphan periodic token created with exactly the two policies" || bad "token create flags"
grep -q 'bao write secret/data/_gardian/tokens/by-id/_setup-check-.*token=s.NEWTOKEN123' "$T/bao.log" && ok "self-check write uses the NEW token under the token-store path" || bad "self-check write"
grep -q 'bao delete secret/metadata/_gardian/tokens/by-id/_setup-check-.*token=s.NEWTOKEN123' "$T/bao.log" && ok "self-check hard-deletes its probe via metadata" || bad "self-check delete"
grep -q 'policy list | token=s.NEWTOKEN123' "$T/bao.log" && ok "denial check ran with the NEW token" || bad "denial check"
grep -q 'bao delete secret/data/_gardian/tokens/by-id/_setup-check-.*token=s.NEWTOKEN123' "$T/bao.log" && ok "self-check tries a data-path delete with the NEW token (must be refused)" || bad "data-path delete not attempted"
grep -q 'bao delete secret/metadata/_gardian/tokens/by-id/_setup-check-.*token=s.NEWTOKEN123' "$T/bao.log" && ok "probe is hard-deleted via the metadata path" || bad "metadata hard-delete missing"

# the rendered token-store policy must match Gardian#35: update (needed for the single-use CAS race), no delete on data
pol="$(scripts/setup-gardian-token-store.sh --dry-run | sed -n '/gardian-token-store ----/,/gardian-read ----/p' | grep -v '^#')"
data_caps="$(printf '%s\n' "$pol" | awk '/path "secret\/data\/_gardian\/tokens\/\*"/{f=1} f&&/capabilities/{print; exit}')"
meta_caps="$(printf '%s\n' "$pol" | awk '/path "secret\/metadata\/_gardian\/tokens\/\*"/{f=1} f&&/capabilities/{print; exit}')"
[ "$data_caps" = '  capabilities = ["create", "read", "update"]' ] && ok "data path grants exactly create, read, update (no delete)" || bad "data path capabilities wrong: $data_caps"
[ "$meta_caps" = '  capabilities = ["read", "list", "delete"]' ] && ok "metadata path grants exactly read, list, delete" || bad "metadata path capabilities wrong: $meta_caps"
[ "$(cat "$T/secret.stdin")" = "s.NEWTOKEN123" ] && ok "Secret gardian-bao-token content is exactly the new token (via stdin)" || bad "secret content"
grep -q "gardian-bao-token" "$T/kubectl.argv" && grep -q -- "--from-file=token=/dev/stdin" "$T/kubectl.argv" && ok "Secret created from stdin" || bad "secret creation args"
grep -q restarted "$T/applied.yaml" && ok "--restart restarts gardian" || bad "restart"
if grep -E 'ROOT-TOKEN-VALUE|NEWTOKEN123' "$T/kubectl.argv" >/dev/null; then bad "a token appeared in a kubectl command line"; else ok "no token in any kubectl command line"; fi

# dry run must not call kubectl at all
: > "$T/kubectl.argv"
scripts/setup-gardian-token-store.sh --dry-run >/dev/null && [ ! -s "$T/kubectl.argv" ] && ok "--dry-run touches nothing" || bad "dry-run called kubectl"

# --policies-only rewrites the policies and nothing else (no token, no Secret, no restart)
: > "$T/bao.log"; : > "$T/kubectl.argv"; : > "$T/applied.yaml"
scripts/setup-gardian-token-store.sh --policies-only >"$T/out4.txt" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -eq 0 ] && grep -q 'policy write gardian-token-store' "$T/bao.log" && grep -q 'policy write gardian-read' "$T/bao.log" \
  && ! grep -q 'token create' "$T/bao.log" && ! grep -q 'create secret' "$T/kubectl.argv" && ! grep -q restarted "$T/applied.yaml"; } \
  && ok "--policies-only rewrites both policies and creates no token/Secret/restart" || bad "--policies-only did more (or less) than the policies (rc=$rc)"

# a token that CAN delete on the data path (policy too wide, the pre-Gardian#35 bug) must be rejected
: > "$T/bao.log"; rc=0; FAKE_WIDE=1 scripts/setup-gardian-token-store.sh >"$T/out3.txt" 2>&1 || rc=$?
{ [ "$rc" -ne 0 ] && grep -q "too wide" "$T/out3.txt"; } && ok "a token that can delete on the data path is rejected as too wide" || bad "too-wide token was accepted (rc=$rc)"

# a token that is NOT denied on sys/policy must make the script fail loudly
cat > "$T/bin/bao" <<'STUB'
#!/usr/bin/env bash
in=""; [ -t 0 ] || in="$(cat || true)"
case "$1 $2" in
  "token create") printf '{"auth": {"client_token": "s.NEWTOKEN123", "accessor": "A"}}\n' ;;
  "delete secret/data/"*) exit 2 ;;   # keep the data-path delete denied: this case isolates the sys/policy check
esac
exit 0
STUB
if scripts/setup-gardian-token-store.sh >"$T/out2.txt" 2>&1; then bad "script succeeded although the token could list policies"; else grep -q "NOT scoped" "$T/out2.txt" && ok "an over-privileged token is rejected" || bad "wrong failure message"; fi

if [ "$fail" -ne 0 ]; then echo "--- stub bao log (for debugging) ---" >&2; cut -c1-400 "$T/bao.log" >&2; fi
[ "$fail" -eq 0 ] && echo "setup-gardian-token-store test: all good" || { echo "setup-gardian-token-store test: FAILED" >&2; exit 1; }
