#!/usr/bin/env bash
# Offline test of scripts/setup-openbao-kubernetes-auth.sh with a stateful stub kubectl + bao. It EXECUTES the `sh -c` payload
# locally, so the stdin protocol (token as first stdin line, never in argv) is exercised. Proves plumbing, idempotence and the
# generated policy/role arguments, NOT OpenBao's or Kubernetes' behaviour (no real login is performed).
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin" "$T/state"
export T ROOT="s.ROOTTOKEN0123456789abcdef"
cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$T/argv.log"
case "$*" in
  "get pod -n "*"-o name") echo pod/openbao-0 ;;
  "get pod/openbao-0 "*serviceAccountName*) printf '%s %s %s' "${FAKE_SA-openbao}" "${FAKE_PHASE-Running}" "${FAKE_DEL-}" ;;
  "get secret openbao "*) printf '%s' "$ROOT" | base64 | tr -d '\n' ;;
  "exec -i -n "*) while [ "$1" != "--" ]; do shift; done; shift; PATH="$T/bin:$PATH" KUBERNETES_SERVICE_HOST=10.0.0.1 KUBERNETES_SERVICE_PORT=443 exec "$@" ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 99 ;;
esac
STUB
cat > "$T/bin/bao" <<'STUB'
#!/usr/bin/env bash
S="$T/state"; in="$(cat 2>/dev/null || true)"
[ "${BAO_TOKEN:-}" = "$ROOT" ] || { echo "bao: permission denied (token not delivered via stdin)" >&2; exit 2; }
echo "bao $*" >> "$T/bao.log"
case "$1 $2" in
  "policy write") printf '%s' "$in" > "$S/pol.$3" ;;
<<<<<<< HEAD
  "policy list") ls "$S" | sed -n 's/^pol\.//p' ;;
=======
>>>>>>> origin/main
  "policy read") [ -f "$S/pol.$3" ] || exit 2 ;;
  "auth list") if [ -f "$S/auth.kubernetes" ]; then echo '{"kubernetes/": {"type":"kubernetes"}, "token/": {}}'; else echo '{"token/": {}}'; fi ;;
  "auth enable") echo "enable $3" >> "$T/enables.log"; : > "$S/auth.kubernetes" ;;
  "write auth/kubernetes/config") shift 2; echo "$*" > "$S/config" ;;
  "write auth/kubernetes/role/"*) r="${2##*/}"; shift 2; echo "$*" > "$S/role.$r" ;;
  "read -field=kubernetes_host") sed -n 's/.*kubernetes_host=\([^ ]*\).*/\1/p' "$S/config" ;;
  "read -field="*) f="${2#-field=}"; r="${3##*/}"; ff="$f"; [ "$f" = token_max_ttl ] && ff=token_max_ttl; v="$(tr ' ' '\n' < "$S/role.$r" | sed -n "s/^${ff}=//p" | head -1)"
     case "$f" in
       bound_service_account_names|bound_service_account_namespaces|token_policies) echo "[$v]" ;;
       token_no_default_policy) echo "$v" ;;
       token_ttl|token_max_ttl) case "$v" in *m) echo $(( ${v%m} * 60 )) ;; *h) echo $(( ${v%h} * 3600 )) ;; *s) echo "${v%s}" ;; esac ;;
     esac ;;
esac
exit 0
STUB
chmod +x "$T/bin/kubectl" "$T/bin/bao"; export PATH="$T/bin:$PATH"
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
reset() { rm -rf "$T/state"; mkdir "$T/state"; : > "$T/argv.log"; : > "$T/bao.log"; : > "$T/enables.log"; }
run() { scripts/setup-openbao-kubernetes-auth.sh "$@" >"$T/out" 2>&1 && return 0 || return 1; }

reset; run && ok "first run: exit 0" || { bad "first run failed"; cat "$T/out" >&2; }
[ "$(wc -l < "$T/enables.log")" -eq 1 ] && ok "auth enable kubernetes ran once" || bad "auth enable count"
<<<<<<< HEAD
grep -qxF 'path "secret/data/occitan/synapse-admin-token" {' "$T/state/pol.provisioner-read" && [ "$(grep -c '^path ' "$T/state/pol.provisioner-read")" -eq 1 ] && ! grep -vE '^#' "$T/state/pol.provisioner-read" | grep -q '\*' && ok "provisioner-read grants ONE exact path (synapse-admin-token), no wildcard" || bad "provisioner policy path"
=======
grep -qxF 'path "secret/data/occitan/synapse-admin-token" {' "$T/state/pol.provisioner-read" && [ "$(grep -c '^path ' "$T/state/pol.provisioner-read")" -eq 1 ] && ! grep -q '\*' <(grep -vE '^#' "$T/state/pol.provisioner-read") && ok "provisioner-read grants ONE exact path (synapse-admin-token), no wildcard" || bad "provisioner policy path"
>>>>>>> origin/main
if [ "$(grep -c 'capabilities' "$T/state/pol.provisioner-read")" -eq 1 ] && grep -q 'capabilities = \["read"\]' "$T/state/pol.provisioner-read" && ! grep -vE '^#' "$T/state/pol.provisioner-read" | grep -qE 'list|metadata|create|update|delete|sudo|sys/'; then ok "provisioner-read is read-only: no list, metadata, write or sys/"; else bad "provisioner policy too wide"; fi
grep -q 'bound_service_account_names=charradissa-provisioner bound_service_account_namespaces=occitan-system token_policies=provisioner-read token_no_default_policy=true token_ttl=15m token_max_ttl=15m' "$T/state/role.charradissa-provisioner" && ok "role charradissa-provisioner is bound to its SA name AND namespace with a 15m TTL" || bad "charradissa role: $(cat "$T/state/role.charradissa-provisioner" 2>/dev/null)"
[ ! -e "$T/state/role.guilhem" ] && grep -q 'warning: policy consumer-guilhem-read does not exist' "$T/out" && ok "guilhem role is skipped with a warning while its policy does not exist (no wider policy substituted)" || bad "guilhem role should be skipped"
grep -q 'kubernetes_host=https://10.0.0.1:443 ' "$T/bao.log" && grep -q 'disable_iss_validation=true' "$T/bao.log" && grep -q 'kubernetes_ca_cert=@/var/run/secrets/kubernetes.io/serviceaccount/ca.crt' "$T/bao.log" && ! grep -q 'token_reviewer_jwt' "$T/bao.log" && ok "config uses the in-pod host + CA and stores no reviewer JWT" || bad "config args"
! grep -q 'gardian-root-token\|gardian-api-key\|anthropic' "$T/state/pol.provisioner-read" && ok "provisioner-read does not name gardian-root-token, gardian-api-key or any other secret" || bad "provisioner-read names another secret"
<<<<<<< HEAD
grep -q 'ok: policy provisioner-read is listed' "$T/out" && ok "self-check: provisioner-read is listed" || bad "policy list check"
[ ! -e "$T/state/pol.gardian-token-store" ] && [ ! -e "$T/state/pol.gardian-read" ] && ok "Gardian's own policies are NOT written (they belong to setup-gardian-token-store.sh)" || bad "the bootstrap wrote a gardian-* policy"
=======
>>>>>>> origin/main
grep -q 'ok: kubernetes/ is listed' "$T/out" && grep -q 'ok: role charradissa-provisioner is bound to exactly' "$T/out" && ok "self-check passed" || bad "self-check output"
grep -F "$ROOT" "$T/argv.log" "$T/out" "$T/bao.log" >/dev/null && bad "the root token appears in a command line or the output" || ok "the root token is in no kubectl command line and not in the output"

cp -r "$T/state" "$T/state1"; : > "$T/enables.log"
run && ok "second run: exit 0" || bad "second run failed"
[ ! -s "$T/enables.log" ] && ok "second run does not re-enable the auth method" || bad "re-enabled on the second run"
diff -r "$T/state1" "$T/state" >/dev/null && ok "second run leaves every policy, config and role unchanged" || bad "state changed on the second run"
grep -q 'already enabled' "$T/out" && ok "second run says already enabled" || bad "no 'already enabled'"

# once the Guilhem consumer policy exists, its role is created too
printf 'path "secret/data/occitan/gitlab" {}' > "$T/state/pol.consumer-guilhem-read"
run && grep -q 'bound_service_account_namespaces=agents token_policies=consumer-guilhem-read' "$T/state/role.guilhem" && ok "guilhem role is created, bound to agents/guilhem, once its policy exists" || bad "guilhem role"
<<<<<<< HEAD
{ [ "$(grep -ho 'token_policies=[^ ]*' "$T"/state/role.* | sort | tr '\n' ' ')" = "token_policies=consumer-guilhem-read token_policies=provisioner-read " ]; } && ok "each role carries only its own read policy (no gardian-* policy on any role)" || bad "unexpected role policies: $(grep -ho 'token_policies=[^ ]*' "$T"/state/role.* | tr '\n' ' ')"
=======
>>>>>>> origin/main

reset; FAKE_SA=default run && bad "ran although the pod is not on the openbao ServiceAccount" || { grep -q "not 'openbao'" "$T/out" && [ ! -s "$T/enables.log" ] && ok "refuses (and changes nothing) while the pod still runs as the default ServiceAccount"; } || bad "SA guard"
for a in "--ttl 0m" "--ttl 08m" "--ttl 99999h" "--ttl 2h" "--ns .." "--ns -x" "--org" ; do scripts/setup-openbao-kubernetes-auth.sh --dry-run $a >/dev/null 2>&1 && bad "bad value accepted: $a" || ok "refused: $a"; done
reset; FAKE_PHASE=Pending run && bad "ran against a pod that is not Running" || ok "refuses a pod that is not Running"
reset; FAKE_DEL=2026-11-28T00:00:00Z run && bad "ran against a terminating pod" || ok "refuses a terminating pod"
for a in "--ns a;b" "--mount x|y" "--org \$(z)" "--ttl 15"; do scripts/setup-openbao-kubernetes-auth.sh --dry-run $a >/dev/null 2>&1 && bad "unsafe value accepted: $a" || ok "refused: $a"; done
reset; scripts/setup-openbao-kubernetes-auth.sh --dry-run >/dev/null && [ ! -s "$T/argv.log" ] && ok "--dry-run calls nothing" || bad "dry-run touched kubectl"

[ "$fail" -eq 0 ] && echo "setup-openbao-kubernetes-auth test: all good" || { echo "setup-openbao-kubernetes-auth test: FAILED" >&2; exit 1; }
