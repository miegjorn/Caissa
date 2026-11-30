#!/usr/bin/env bash
# REAL-OpenBao harness (Caissa#183): runs the cluster-touching setup scripts end to end against a throwaway dev-mode OpenBao, so a wrong CLI flag or API
# shape (the `bao token capabilities -accessor` that OpenBao 2.3.1 does not have) is caught HERE, not on the cluster. The unit tests use stubs; this
# one does not stub OpenBao.
#
#   scripts/test-realbao.sh            (needs docker and the LOCAL image openbao/openbao:2.3.1; it never pulls)
#
# Safety, all enforced below:
#   - one container, `--rm`, `--memory 256m --cpus 1`, `--network none` (no network, no published port: it is reached only with `docker exec`),
#     `no-new-privileges`, a random name `caissa-realbao-<hex>`; only that container is ever touched;
#   - a random dev root token (never printed, passed to the container through the environment and to scripts through stdin or a 0600 file);
#   - an EXIT/INT/TERM trap stops the container and removes the temp dir; at the end it checks `docker ps` for leftovers;
#   - the whole script runs under `nice -n 19 ionice -c 3`. Run it ONE AT A TIME and never during a rollout.
# A `kubectl` shim on PATH maps `exec -n <ns> <pod> -- cmd...` to `docker exec <container> cmd...` (stdin and exit codes preserved), answers the few
# `get` calls the scripts make, and keeps the Secrets the scripts create in a temp directory. It is NOT used against any cluster.
# Not in CI (CI has no dev OpenBao); run it before a real run on the cluster.
set -euo pipefail
if [[ -z "${REALBAO_NICED:-}" ]]; then REALBAO_NICED=1 exec nice -n 19 ionice -c 3 "$0" "$@"; fi
cd "$(dirname "$0")/.."
IMAGE="${REALBAO_IMAGE:-openbao/openbao:2.3.1}"
command -v docker >/dev/null || { echo "SKIP: docker is not available" >&2; exit 0; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || { echo "SKIP: image $IMAGE is not present locally (this harness never pulls)" >&2; exit 0; }
[[ -z "$(docker ps -q --filter name=caissa-realbao- 2>/dev/null)" ]] || { echo "error: a caissa-realbao-* container is already running; one harness at a time" >&2; exit 1; }

NAME="caissa-realbao-$(openssl rand -hex 4)"
T="$(mktemp -d)"; chmod 700 "$T"; mkdir -p "$T/bin" "$T/store"
ROOT="$(openssl rand -hex 16)"; printf '%s' "$ROOT" > "$T/root"; chmod 600 "$T/root"
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  docker stop -t 2 "$NAME" >/dev/null 2>&1 || true
  rm -rf "$T"
  left="$(docker ps -q --filter "name=$NAME" 2>/dev/null | wc -l | tr -d ' ')"
  echo "docker ps check: $left leftover container(s) named $NAME"
  exit "$rc"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM

fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }

BAO_DEV_ROOT_TOKEN_ID="$ROOT" docker run -d --rm --name "$NAME" --memory 256m --cpus 1 --network none --security-opt no-new-privileges \
  -e BAO_DEV_ROOT_TOKEN_ID "$IMAGE" server -dev >/dev/null
# root helper: token on stdin only
rb() { printf '%s\n' "$ROOT" | docker exec -i "$NAME" sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; '"$*"; }
for i in $(seq 1 40); do rb 'bao status >/dev/null 2>&1' && break; sleep 1; done
rb 'bao status >/dev/null 2>&1' || { echo "error: the dev OpenBao did not become ready" >&2; exit 1; }
ver="$(rb 'bao version' | head -c 60)"; echo "== real OpenBao: $ver (container $NAME, no network, 256m, 1 cpu)"

# ── the kubectl shim ───────────────────────────────────────────────────────────────────────────────────────────
cat > "$T/bin/kubectl" <<'SHIM'
#!/usr/bin/env bash
# maps the few kubectl calls the setup scripts make onto the dev container and a directory of fake Secrets
set -uo pipefail
S="$REALBAO_STORE"; B64() { base64 | tr -d '\n'; }
ns=""; args=("$@")
for ((i=0;i<${#args[@]};i++)); do [[ "${args[$i]}" == "-n" ]] && ns="${args[$((i+1))]}"; done
echo "kubectl ${args[0]:-} ${args[1]:-}" >> "$REALBAO_STORE/../kubectl.log"
case "${args[0]:-}" in
  get)
    case "${args[1]:-}" in
      pod) echo "pod/openbao-0" ;;
      secret)
        name="${args[2]}"
        if [[ "$name" == openbao ]]; then printf '%s' "$(cat "$REALBAO_ROOT")" | B64
        else
          field="token"; [[ "$*" == *"{.data.accessor}"* ]] && field="accessor"
          f="$S/$ns/$name/$field"; [[ -f "$f" ]] || exit 1; B64 < "$f"
        fi ;;
      *) echo "shim: unsupported get ${args[1]:-}" >&2; exit 99 ;;
    esac ;;
  exec)  # kubectl exec -i -n <ns> <pod> -- cmd...
    for ((i=0;i<${#args[@]};i++)); do [[ "${args[$i]}" == "--" ]] && break; done
    exec docker exec -i "$REALBAO_CONTAINER" "${args[@]:$((i+1))}" ;;
  create)  # kubectl create secret generic NAME -n NS --from-file=token=F --from-file=accessor=F --dry-run=client -o yaml
    name="${args[3]}"; tok=""; acc=""
    for a in "${args[@]}"; do case "$a" in --from-file=token=*) tok="$(cat "${a#--from-file=token=}")" ;; --from-file=accessor=*) acc="$(cat "${a#--from-file=accessor=}")" ;; esac; done
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: %s\ndata:\n  token: %s\n  accessor: %s\n' "$name" "$ns" "$(printf '%s' "$tok" | B64)" "$(printf '%s' "$acc" | B64)" ;;
  apply)  # kubectl apply --server-side --force-conflicts -f -
    y="$(cat)"; name="$(sed -n 's/^  name: //p' <<<"$y")"; sns="$(sed -n 's/^  namespace: //p' <<<"$y")"
    mkdir -p "$S/$sns/$name"; sed -n 's/^  token: //p' <<<"$y" | base64 -d > "$S/$sns/$name/token"; sed -n 's/^  accessor: //p' <<<"$y" | base64 -d > "$S/$sns/$name/accessor"
    echo "secret/$name serverside-applied" ;;
  *) echo "shim: unsupported kubectl ${args[0]:-}" >&2; exit 99 ;;
esac
SHIM
chmod +x "$T/bin/kubectl"
export PATH="$T/bin:$PATH" REALBAO_STORE="$T/store" REALBAO_ROOT="$T/root" REALBAO_CONTAINER="$NAME"

# ── seed the secrets the consumers read (random values, never printed) ────────────────────────────────────────
seedkv2() { rb "bao kv put secret/occitan/$1 $2=$(openssl rand -hex 8) >/dev/null"; }   # a random throwaway value on the dev instance
for p in gitlab github-app-id github-app-installation-id github-app-private-key gardian-root-token gardian-api-key anthropic; do seedkv2 "$p" value; done
seedkv2 synapse-admin-token token          # the field Guilhem's init reads
for c in gardian fondament amassada cor caissa charradissa nervi guilhem; do seedkv2 "matrix/$c-password" value; done
# matrix/farga-password is deliberately NOT seeded: agent-farga's own-path probe must be reported as inconclusive, not as a pass
rb 'bao kv get -field=value secret/occitan/gitlab >/dev/null' && ok "the dev KV v2 at secret/ is seeded" || bad "seeding failed"

run() { # <label> <args...>: runs the REAL script against the real OpenBao; its output is kept for assertions (no secret values in it: accessors only)
  local label="$1"; shift
  if scripts/setup-openbao-consumer-tokens.sh "$@" >"$T/out.$label" 2>&1; then ok "setup-openbao-consumer-tokens.sh $* exits 0"; else bad "setup-openbao-consumer-tokens.sh $* exited non-zero: $(grep -E '^error|WARNING|FAIL' "$T/out.$label" | head -3)"; fi
}

# 1) the dry run touches nothing
scripts/setup-openbao-consumer-tokens.sh --dry-run >"$T/out.dry" 2>&1 && ok "--dry-run runs" || bad "--dry-run failed"
# 2) the real runs, one group set at a time, in the order the runbook uses
run guilhem --only guilhem
grep -q "scoping ok" "$T/out.guilhem" && ok "guilhem: the scoping self-check passed against the REAL capabilities API" || bad "guilhem: no 'scoping ok'"
grep -q "ok: 'bao kv get -field=value" "$T/out.guilhem" && ok "guilhem: 'bao kv get -field=value' worked with the scoped token" || bad "guilhem: the kv get probe did not pass"
run jobs --only jobs
run minter --only minter
run percomp --per-component
n_ok="$(grep -c "scoping ok" "$T/out.percomp" || true)"; [[ "$n_ok" -eq 8 ]] && ok "per-component: 8 of 8 agent tokens passed the real scoping check" || bad "per-component: $n_ok of 8 passed scoping"
grep -q "inconclusive: .*matrix/farga-password" "$T/out.percomp" && ok "an unseeded own-path secret is reported inconclusive, not as a pass" || bad "agent-farga's unseeded path was not reported as inconclusive"
for s in agents/openbao-token-guilhem agents/openbao-token-jobs occitan-system/openbao-token-minter $(for c in gardian fondament farga amassada cor caissa charradissa nervi; do echo "agents/openbao-token-agent-$c"; done); do
  [[ -s "$T/store/${s%%/*}/${s##*/}/token" && -s "$T/store/${s%%/*}/${s##*/}/accessor" ]] || bad "Secret $s was not created"
done; ok "the 11 Secrets exist (guilhem, jobs, minter, 8 agents) in the right namespaces"

# 3) the runbook's probes, with the tokens THEMSELVES (stdin only): want 0 = allowed, want nonzero = denied
probe() { # <ns> <secret> <path under secret/occitan>  -> exit status of `bao kv get` with that token
  local ns="$1" name="$2" path="$3"
  kubectl get secret "$name" -n "$ns" -o 'jsonpath={.data.token}' | base64 -d | docker exec -i "$NAME" sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; bao kv get "$1" >/dev/null 2>&1; echo "$?"' sh "secret/occitan/$path"
}
want0() { local got; got="$(probe "$2" "$3" "$4")"; [[ "$got" == 0 ]] && ok "$1 (allowed)" || bad "$1: want 0, got '$got'"; }
want_no() { local got; got="$(probe "$2" "$3" "$4")"; [[ -n "$got" && "$got" != 0 ]] && ok "$1 (denied)" || bad "$1: want nonzero, got '$got'"; }
want0   "nervi reads its own password"                        agents openbao-token-agent-nervi matrix/nervi-password
want_no "nervi reads farga's password"                        agents openbao-token-agent-nervi matrix/farga-password
want_no "nervi reads guilhem's password"                      agents openbao-token-agent-nervi matrix/guilhem-password
want_no "nervi reads the Synapse admin token"                 agents openbao-token-agent-nervi synapse-admin-token
want_no "nervi reads gardian-root-token"                      agents openbao-token-agent-nervi gardian-root-token
want0   "jobs reads gitlab"                                   agents openbao-token-jobs gitlab
want_no "jobs reads a Matrix password"                        agents openbao-token-jobs matrix/nervi-password
want0   "guilhem reads the Synapse admin token (field token)" agents openbao-token-guilhem synapse-admin-token
want_no "guilhem reads gardian-root-token"                    agents openbao-token-guilhem gardian-root-token
want0   "minter reads gardian-root-token"                     occitan-system openbao-token-minter gardian-root-token
want_no "minter reads gitlab"                                 occitan-system openbao-token-minter gitlab
want_no "jobs reads the anthropic secret"                     agents openbao-token-jobs anthropic
# the exact field the Guilhem init container reads
tok_field() { kubectl get secret openbao-token-guilhem -n agents -o 'jsonpath={.data.token}' | base64 -d | docker exec -i "$NAME" sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; bao kv get -field=token secret/occitan/synapse-admin-token >/dev/null 2>&1; echo "$?"'; }
[[ "$(tok_field)" == 0 ]] && ok "guilhem's token reads -field=token of the Synapse admin token (what the init container runs)" || bad "guilhem cannot read -field=token"
# the token itself: orphan, periodic, only its policy (no default policy)
lkj() { rb "bao token lookup -accessor -format=json '$(cat "$T/store/agents/openbao-token-guilhem/accessor")'" | tr -d ' \n\t'; }
lkv="$(lkj)"
[[ "$lkv" == *'"policies":["consumer-guilhem-read"]'* ]] && ok "the token has exactly the policy consumer-guilhem-read (no default policy)" || bad "token policies: $(grep -o '"policies":\[[^]]*\]' <<<"$lkv")"
[[ "$lkv" == *'"orphan":true'* ]] && ok "the token is an orphan" || bad "token is not an orphan"
[[ "$lkv" == *'"period":2764800'* ]] && ok "the token is periodic, period 768h (2764800s)" || bad "token period: $(grep -o '"period":[0-9]*' <<<"$lkv")"
[[ "$lkv" == *'"id":""'* ]] && ok "lookup-by-accessor does not return the token value (id is empty)" || bad "lookup-by-accessor output carries an id"
unset lkv

# 4) a re-run replaces the token: the previous one must be looked up, recognised as ours and REVOKED (token lookup -accessor / token revoke -accessor)
old_acc="$(cat "$T/store/agents/openbao-token-guilhem/accessor")"; old_tok="$(cat "$T/store/agents/openbao-token-guilhem/token")"
run rerun --only guilhem
new_acc="$(cat "$T/store/agents/openbao-token-guilhem/accessor")"
[[ "$new_acc" != "$old_acc" ]] && ok "a re-run mints a new token" || bad "the re-run did not change the accessor"
grep -q "previous token (accessor $old_acc) revoked" "$T/out.rerun" && ok "the previous token was found, verified as ours and revoked" || bad "the previous token was not revoked: $(grep -E 'warning|note' "$T/out.rerun" | head -2)"
printf '%s\n' "$old_tok" | docker exec -i "$NAME" sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; bao kv get secret/occitan/gitlab >/dev/null 2>&1' && bad "the revoked token still works" || ok "the revoked token no longer works"
unset old_tok
# 5) a token that is NOT ours (wrong display name/policies) recorded in the Secret must not be revoked
other_acc="$(rb 'bao token create -orphan -policy=default -display-name=somebody-else -format=json' | sed -n 's/.*"accessor": *"\([^"]*\)".*/\1/p' | head -1)"
printf '%s' "$other_acc" > "$T/store/agents/openbao-token-jobs/accessor"
run foreign --only jobs
grep -q "belongs to a token that is not ours" "$T/out.foreign" && rb "bao token lookup -accessor -format=json '$other_acc' >/dev/null" && ok "a foreign accessor in the Secret is NOT revoked (still exists)" || bad "foreign token handling"
# 6) the scoping check must still FAIL CLOSED against the real API: a too-wide policy is refused and the new token is revoked
rb 'bao policy write consumer-wide-read - <<EOF
path "secret/data/*" { capabilities = ["read"] }
EOF' >/dev/null
wide_acc="$(rb 'bao token create -orphan -no-default-policy -policy=consumer-wide-read -display-name=wide -format=json' | sed -n 's/.*"accessor": *"\([^"]*\)".*/\1/p' | head -1)"
c="$(printf '%s\n' "$ROOT" | docker exec -i "$NAME" sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; bao write -format=json sys/capabilities-accessor accessor="$1" paths="$2" 2>/dev/null' sh "$wide_acc" secret/data/occitan/anthropic | tr -d ' \n')"
[[ "$c" == *'"read"'* ]] && ok "(control) the real capabilities API reports 'read' for a too-wide token on a path it must not have" || bad "control: the real API did not report read for a wide token: $c"

# the other cluster-touching scripts that talk to the same OpenBao
# seed-secret.sh: kv put / patch / -cas=0 against the real KV v2 (the value goes on stdin)
echo "== seed-secret.sh against the real OpenBao"
printf '%s' "harness-value-1" | scripts/seed-secret.sh occitan/harness-a >/dev/null 2>&1 && ok "seed-secret.sh: default put creates the secret" || bad "seed-secret.sh default put failed"
printf '%s' "harness-value-2" | scripts/seed-secret.sh occitan/harness-a --field extra >/dev/null 2>&1 && ok "seed-secret.sh: --field patches without dropping value" || bad "seed-secret.sh --field patch failed"
[[ "$(rb 'bao kv get -field=value secret/occitan/harness-a')" == "harness-value-1" && "$(rb 'bao kv get -field=extra secret/occitan/harness-a')" == "harness-value-2" ]] && ok "seed-secret.sh: both fields present after the patch" || bad "seed-secret.sh: fields wrong after the patch"
printf '%s' "x" | scripts/seed-secret.sh occitan/harness-missing --field token >/dev/null 2>&1 && bad "seed-secret.sh created a missing secret without --create" || ok "seed-secret.sh: a missing secret needs --create"
printf '%s' "harness-value-3" | scripts/seed-secret.sh occitan/harness-missing --field token --create >/dev/null 2>&1 && [[ "$(rb 'bao kv get -field=token secret/occitan/harness-missing')" == "harness-value-3" ]] && ok "seed-secret.sh: --create makes it (kv put -cas=0)" || bad "seed-secret.sh --create failed"
# with --field on an EXISTING secret the script patches that field (by design: --create only matters when the secret does not exist), keeping other fields
printf '%s' "harness-value-4" | scripts/seed-secret.sh occitan/harness-missing --field other --create >/dev/null 2>&1 && [[ "$(rb 'bao kv get -field=token secret/occitan/harness-missing')" == "harness-value-3" && "$(rb 'bao kv get -field=other secret/occitan/harness-missing')" == "harness-value-4" ]] && ok "seed-secret.sh: --field --create on an existing secret patches only that field" || bad "seed-secret.sh --create on an existing secret"

echo "== the one OpenBao command init-openbao.sh runs (the rest of that script is kubectl and the unseal key file, which a dev instance does not have)"
rb 'bao secrets enable -path=secret-harness kv-v2 2>&1' >/dev/null && ok "init-openbao.sh: 'bao secrets enable -path=<p> kv-v2' is valid syntax on OpenBao 2.3.1" || bad "bao secrets enable -path=<p> kv-v2 failed"
dup="$(rb 'bao secrets enable -path=secret kv-v2 2>&1' 2>&1 || true)"; [[ "$dup" == *"path is already in use"* ]] && ok "init-openbao.sh: an existing mount answers 'path is already in use' (the text the script tolerates)" || bad "unexpected answer for an existing mount"

echo "== setup-gardian-token-store.sh against the real OpenBao"
if scripts/setup-gardian-token-store.sh >"$T/out.gts" 2>&1; then ok "setup-gardian-token-store.sh exits 0 (policies, token, self-check)"; else bad "setup-gardian-token-store.sh failed: $(grep -E '^error|FAIL' "$T/out.gts" | head -3)"; fi

[[ "$fail" -eq 0 ]] && echo "real-OpenBao harness: all good" || { echo "real-OpenBao harness: FAILED" >&2; exit 1; }
