#!/usr/bin/env bash
# Lint and render every Helm chart under deploy/charts, offline (no cluster, no cargo, no images).
# Used by .github/workflows/helm-check.yml and runnable locally: scripts/helm-check.sh
#
# Checks:
#   1. `helm lint` + `helm template` for every chart with default values
#   2. the occitan chart with its optional pieces enabled (authentik, the Farga write-token minter
#      together with the Gardian admin secrets it requires)
#   3. the minter's safety guard still fires: rendering it WITHOUT gardian.adminSecrets must fail
set -euo pipefail

cd "$(dirname "$0")/.."
command -v helm >/dev/null || { echo "helm not found on PATH" >&2; exit 1; }
helm version --short

fail=0
step() { printf '\n=== %s\n' "$*"; }

check_chart() { # <chart dir> [helm --set args...]
  local chart="$1"; shift
  if ! helm lint "$chart" "$@"; then echo "FAIL: helm lint $chart $*" >&2; fail=1; fi
  if ! helm template ci "$chart" "$@" >/dev/null; then echo "FAIL: helm template $chart $*" >&2; fail=1; fi
}

step "every chart, default values"
for chart in deploy/charts/*/; do
  [ -f "$chart/Chart.yaml" ] || continue
  echo "--- $chart"
  check_chart "${chart%/}"
done

step "occitan with authentik enabled"
check_chart deploy/charts/occitan --set authentik.enabled=true

step "occitan with the Farga write-token minter + Gardian admin secrets + authentik enabled"
check_chart deploy/charts/occitan \
  --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true --set authentik.enabled=true

step "occitan with the Gardian OpenBao token store enabled (scoped token + renewal CronJob)"
check_chart deploy/charts/occitan --set gardian.tokenStore.enabled=true
check_chart deploy/charts/occitan --set gardian.tokenStore.enabled=true --set gardian.adminSecrets.enabled=true \
  --set fargaWriteToken.enabled=true --set authentik.enabled=true

step "minio images must be pinned (never :latest or untagged); the official images are gone (Caissa#96)"
mi="$(helm template ci deploy/charts/minio | grep -oE 'image: "?[^" ]+' | sed -E 's/image: "?//' | sort -u || true)"
pin_fail=0
while IFS= read -r img; do
  [ -z "$img" ] && continue
  if grep -q '@sha256:[0-9a-f]\{16,\}' <<<"$img"; then continue; fi          # digest pin
  if grep -qE ':[A-Za-z0-9._-]+$' <<<"${img##*/}" && ! grep -qE ':latest$' <<<"$img"; then continue; fi   # explicit non-latest tag
  echo "FAIL: minio chart renders an unpinned image '$img'" >&2; pin_fail=1
done <<<"$mi"
if [ "$pin_fail" -eq 0 ]; then echo "ok: every rendered minio image is pinned"; else fail=1; fi

step "no secret material is printed (chart shell blocks and scripts)"
leak=0
# chart templates must not echo the OpenBao init/unseal/root variables
if grep -nE 'echo[^|>#]*\$\{?(ROOT|UNSEAL|INIT)\}?([^A-Za-z_]|$)' deploy/charts/*/templates/*.yaml | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'; then
  echo "FAIL: a chart template echoes OpenBao init/unseal/root material (above)" >&2; leak=1; fi
# scripts must not print any slice of a value (the \${VAR:0:N} prefix pattern)
if grep -nE '\$\{[A-Za-z_]+:0:[0-9]+\}' scripts/*.sh | grep -v 'helm-check.sh'; then
  echo "FAIL: a script prints a prefix of a value (above)" >&2; leak=1; fi
if [ "$leak" -eq 0 ]; then echo "ok: no secret printing found"; else fail=1; fi

step "Gardian NetworkPolicy (off by default; when on it must never fail open or admit a whole namespace)"
check_chart deploy/charts/occitan --set gardian.networkPolicy.enabled=true
if helm template ci deploy/charts/occitan | grep -q "kind: NetworkPolicy"; then
  echo "FAIL: a NetworkPolicy is rendered with default values (it must be opt-in)" >&2; fail=1
else echo "ok: no NetworkPolicy by default"; fi
np="$(helm template ci deploy/charts/occitan --set gardian.networkPolicy.enabled=true | awk '/^kind: NetworkPolicy/{f=1} f&&/^---/{exit} f')"
ns_n=$(grep -c "namespaceSelector:" <<<"$np" || true); pod_n=$(grep -c "podSelector:" <<<"$np" || true)
# one podSelector for the policy target + one per allowed peer; every peer's namespaceSelector must be paired with its own
if [ "$ns_n" -ge 1 ] && [ "$pod_n" -eq $((ns_n + 1)) ]; then echo "ok: every allowed peer pairs a namespace with pod labels ($ns_n peers)"
else echo "FAIL: NetworkPolicy has $ns_n namespaceSelector(s) but $pod_n podSelector(s): a peer is not pod-scoped" >&2; fail=1; fi
if grep -q "name: guilhem" <<<"$np" && ! grep -qE "^\s*- namespaceSelector: \{\}" <<<"$np"; then echo "ok: the Guilhem pod (watchdog) is allowed, no match-all namespace peer"
else echo "FAIL: expected the guilhem pod peer and no match-all namespace peer" >&2; fail=1; fi
out=$(helm template ci deploy/charts/occitan --set gardian.networkPolicy.enabled=true \
  --set 'gardian.networkPolicy.allowFrom[0].name=whole-ns' --set 'gardian.networkPolicy.allowFrom[0].namespace=agents' 2>&1) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] && grep -q "must set both namespace and podLabels" <<<"$out"; then echo "ok: a whole-namespace allow entry is refused"
else echo "FAIL: a whole-namespace allow entry was accepted" >&2; fail=1; fi
empty="$(helm template ci deploy/charts/occitan --set gardian.networkPolicy.enabled=true --set 'gardian.networkPolicy.allowFrom=null' | awk '/^kind: NetworkPolicy/{f=1} f&&/^---/{exit} f')"
if grep -q "ingress: \[\]" <<<"$empty" && ! grep -v '^[[:space:]]*#' <<<"$empty" | grep -q "from:"; then echo "ok: an empty allow-list denies all ingress (never a bare from:)"
else echo "FAIL: an empty allow-list does not render deny-all" >&2; fail=1; fi

step "OpenBao images must be pinned to a version (never :latest or untagged)"
unpinned=0
for args in "deploy/charts/occitan" "deploy/charts/occitan --set gardian.tokenStore.enabled=true --set gardian.adminSecrets.enabled=true --set fargaWriteToken.enabled=true" \
            "deploy/charts/guilhem" "deploy/charts/component-agents" "deploy/charts/dispatcher"; do
  # shellcheck disable=SC2086
  imgs="$(helm template ci $args | grep -oE 'image: "?[^" ]*openbao/openbao[^" ]*' | sed -E 's/image: "?//' | sort -u || true)"
  while IFS= read -r img; do
    [ -z "$img" ] && continue
    if ! grep -qE ':[0-9]+\.[0-9]+\.[0-9]+$' <<<"$img"; then echo "FAIL: unpinned OpenBao image '$img' rendered by: $args" >&2; unpinned=1; fi
  done <<<"$imgs"
done
if [ "$unpinned" -eq 0 ]; then echo "ok: every rendered OpenBao image is pinned"; else fail=1; fi

step "OpenBao entrypoint behaviour (fake bao, offline): key on stdin, failed unseal fails the container (Caissa#91)"
if ! scripts/test-openbao-entrypoint.sh; then echo "FAIL: openbao-entrypoint test" >&2; fail=1; fi

step "no secret-in-argv patterns anywhere in scripts, docs, charts or workflows (Caissa#91/#125)"
# scripts/check-secrets-argv.py joins backslash continuations and scans scripts/ docs/ deploy/ .github/ (see its docstring for the exemptions).
if python3 -I scripts/check-secrets-argv.py; then echo "ok: no --from-literal, --password/--auth-token/--token, -hmac/-macopt key, curl -u/-H credential or shell tracing"; else echo "FAIL: a secret-in-argv pattern was found (above)" >&2; fail=1; fi
step "the secret-in-argv guard itself catches its fixtures (self-test)"
if ! scripts/test-check-secrets-argv.sh; then echo "FAIL: check-secrets-argv self-test" >&2; fail=1; fi

step "OpenBao entrypoint keeps the unseal key out of command lines (Caissa#91)"
ep="$(helm template ci deploy/charts/occitan | awk '/^  entrypoint.sh: \|/{f=1;next} f&&/^---/{exit} f')"
if [ -z "$ep" ]; then echo "FAIL: could not extract the OpenBao entrypoint from the render" >&2; fail=1
else
  # Comment lines are ignored. Any `operator unseal` invocation, or a sys/unseal write that is not fed by key=-, is a leak.
  # Backslash-newline continuations are joined first, so `bao operator \<newline> unseal KEY` cannot hide on a second line.
  code="$(printf '%s\n' "$ep" | grep -vE '^[[:space:]]*#' | sed -e ':a' -e '/\\$/N; s/\\\n[[:space:]]*/ /; ta')"
  # any `operator ... unseal` (flags or `--` in between included), and any `unseal` subcommand not via sys/unseal key=-
  if printf '%s\n' "$code" | grep -qE 'operator[^;|&]*unseal'; then echo "FAIL: entrypoint uses 'bao operator ... unseal' (key in argv)" >&2; fail=1; fi
  if printf '%s\n' "$code" | grep -E 'sys/unseal' | grep -vqE 'key=-'; then echo "FAIL: entrypoint writes sys/unseal without key=- (key in argv)" >&2; fail=1; fi
  if ! printf '%s\n' "$code" | grep -qE 'sys/unseal key=-'; then echo "FAIL: entrypoint no longer unseals via 'sys/unseal key=-'" >&2; fail=1; fi
  # Whatever follows `bao write sys/unseal` (minus the `< "$UNSEAL_FILE"` redirect) must not expand a variable or substitution.
  if printf '%s\n' "$code" | grep -E 'bao write sys/unseal' | sed -E 's/< "\$UNSEAL_FILE"//; s/^.*bao write sys\/unseal//' | grep -qE '\$'; then echo "FAIL: entrypoint expands a variable on the unseal command line" >&2; fail=1; fi
fi

step "scoped OpenBao tokens for the fetch-tokens consumers (Caissa#86): no consumer may keep the root Secret once selected"
tok_fail=0
# every BAO_TOKEN env entry in a rendered chart, as the Secret name it reads
bao_secret_names() { awk '/- name: BAO_TOKEN/{f=1} f&&/secretKeyRef:/{k=1} f&&k&&/^[[:space:]]*name:/{print $2; f=0;k=0}'; }
for spec in "guilhem openbaoTokenSecret=openbao-token-guilhem openbao-token-guilhem" "component-agents openbaoTokenSecret=openbao-token-agents,openbaoJobsTokenSecret=openbao-token-jobs openbao-token-agents_openbao-token-jobs"; do
  set -- $spec; chart="$1"; setv="${2//,/ --set }"; want="${3//_/ }"
  names="$(helm template ci "deploy/charts/$chart" --set $setv | bao_secret_names | sort -u | tr '\n' ' ')"
  if [ "$names" = "$want " ]; then echo "ok: $chart reads its OpenBao token only from $want"; else echo "FAIL: $chart BAO_TOKEN Secrets are '[$names]', expected only '$want'" >&2; tok_fail=1; fi
  def="$(helm template ci "deploy/charts/$chart" | bao_secret_names | sort -u | tr '\n' ' ')"
  [ "$def" = "openbao " ] && echo "ok: $chart default still uses the legacy Secret (opt-in)" || { echo "FAIL: $chart default changed: '[$def]'" >&2; tok_fail=1; }
done
if helm template ci deploy/charts/dispatcher | grep -q "OPENBAO_TOKEN_SECRET"; then echo "FAIL: dispatcher renders OPENBAO_TOKEN_SECRET by default (flag-off output must equal main)" >&2; tok_fail=1; else echo "ok: dispatcher default render has no OPENBAO_TOKEN_SECRET"; fi
if helm template ci deploy/charts/dispatcher --set openbaoTokenSecret=openbao-token-jobs | grep -A1 "OPENBAO_TOKEN_SECRET" | grep -q "openbao-token-jobs"; then echo "ok: dispatcher passes the scoped Secret name to dispatched Jobs"; else echo "FAIL: dispatcher does not pass OPENBAO_TOKEN_SECRET" >&2; tok_fail=1; fi
mn="$(helm template ci deploy/charts/occitan --set openbaoTokens.enabled=true --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true)"
renew_n=$(grep -c "^  name: openbao-token-renew-" <<<"$mn" || true)
[ "$renew_n" -eq 4 ] && echo "ok: one renewal CronJob per scoped token (4)" || { echo "FAIL: expected 4 renewal CronJobs, found $renew_n" >&2; tok_fail=1; }
one="$(helm template ci deploy/charts/occitan --set openbaoTokens.enabled=true --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true --set openbaoTokens.renew.groups.guilhem=false --set openbaoTokens.renew.groups.agents=false --set openbaoTokens.renew.groups.jobs=false | grep -c "^  name: openbao-token-renew-" || true)"
[ "$one" -eq 1 ] && echo "ok: a renewal CronJob renders only for an enabled group" || { echo "FAIL: disabling 3 groups left $one renewal CronJobs" >&2; tok_fail=1; }
grep -c "optional: true" <<<"$(awk 'BEGIN{RS="\n---\n"} /name: openbao-token-renew-/ {print}' <<<"$mn")" | grep -qx 4 && echo "ok: renewal secretKeyRefs are optional (fail fast, no wedge)" || { echo "FAIL: renewal secretKeyRefs are not all optional" >&2; tok_fail=1; }
[ "$(grep -c "automountServiceAccountToken: false" <<<"$(awk 'BEGIN{RS="\n---\n"} /name: openbao-token-renew-/ {print}' <<<"$mn")")" -eq 4 ] && echo "ok: renewal pods do not mount a service account token" || { echo "FAIL: renewal pods mount a service account token" >&2; tok_fail=1; }
minter_doc="$(awk 'BEGIN{RS="\n---\n"} /kind: CronJob/ && /name: farga-token-minter/ {print}' <<<"$mn")"
if [ -n "$minter_doc" ] && bao_secret_names <<<"$minter_doc" | sort -u | grep -qx "openbao-token-minter"; then echo "ok: the minter's fetch-admin-secrets uses openbao-token-minter"; else echo "FAIL: the minter CronJob does not use openbao-token-minter when openbaoTokens.enabled" >&2; tok_fail=1; fi
helm template ci deploy/charts/occitan | grep -q "openbao-token-renew-" && { echo "FAIL: renewal CronJobs rendered by default" >&2; tok_fail=1; } || echo "ok: no renewal CronJobs by default"
check_chart deploy/charts/occitan --set openbaoTokens.enabled=true --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true
[ "$tok_fail" -eq 0 ] || fail=1

step "OpenBao Kubernetes auth, part 1: ServiceAccounts + auth-delegator only, off by default (Caissa#104)"
ka_fail=0
base_all="$(helm template ci deploy/charts/occitan)"
ka_all="$(helm template ci deploy/charts/occitan --set openbaoKubernetesAuth.enabled=true)"
grep -qE "name: (openbao-auth-delegator|charradissa-provisioner)$" <<<"$base_all" && { echo "FAIL: Kubernetes-auth objects rendered by default" >&2; ka_fail=1; } || echo "ok: nothing rendered by default"
crb="$(awk 'BEGIN{RS="\n---\n"} /kind: ClusterRoleBinding/ {print}' <<<"$ka_all")"
[ "$(grep -c '^kind: ClusterRoleBinding' <<<"$crb")" -eq 1 ] && grep -q 'name: system:auth-delegator' <<<"$crb" && grep -q 'name: openbao$' <<<"$crb" \
  && echo "ok: exactly one ClusterRoleBinding: system:auth-delegator for the openbao ServiceAccount" || { echo "FAIL: expected exactly one ClusterRoleBinding to system:auth-delegator for openbao" >&2; ka_fail=1; }
# nothing else gains a permission: the set of Role/RoleBinding/ClusterRole objects must equal the default render's
rb() { grep -E '^kind: (Role|RoleBinding|ClusterRole|ClusterRoleBinding)$' | sort | uniq -c; }
[ "$(rb <<<"$ka_all" | grep -v ClusterRoleBinding)" = "$(rb <<<"$base_all" | grep -v ClusterRoleBinding)" ] && echo "ok: no other Role/RoleBinding/ClusterRole added" || { echo "FAIL: enabling Kubernetes auth added other RBAC objects" >&2; ka_fail=1; }
grep -E 'verbs|resources' <<<"$crb" >/dev/null && { echo "FAIL: the ClusterRoleBinding block carries rules" >&2; ka_fail=1; }
for pair in "openbao openbao" "charradissa charradissa-provisioner"; do
  set -- $pair
  d="$(awk -v n="$1" 'BEGIN{RS="\n---\n"} /kind: Deployment/ && $0 ~ ("\n  name: " n "\n") {print}' <<<"$ka_all")"
  grep -q "serviceAccountName: $2" <<<"$d" && echo "ok: Deployment $1 runs as ServiceAccount $2" || { echo "FAIL: Deployment $1 does not reference ServiceAccount $2" >&2; ka_fail=1; }
done
check_chart deploy/charts/occitan --set openbaoKubernetesAuth.enabled=true
[ "$ka_fail" -eq 0 ] || fail=1

step "Caissa ships no competing ArgoCD root or project (Occitan is the single root; Caissa#129)"
if grep -rlE '^kind: (AppProject)|name: occitan-root' deploy/argocd 2>/dev/null | grep -q .; then echo "FAIL: deploy/argocd defines an AppProject or occitan-root; Occitan owns those" >&2; fail=1
else
  # Occitan owns these: corrier fondament guilhem minio nervi occitan via deploy/apps/, and dispatcher + component-agents as manual-apply
  # manifests in Occitan/deploy/apps-manual/ (applied by hand with kubectl apply -f)
  owned="occitan guilhem minio fondament nervi corrier dispatcher component-agents"; bad_app=0
  for f in deploy/argocd/apps/*.yaml; do [ -e "$f" ] || continue; n="$(awk '/^kind: Application/{k=1} k&&/^  name:/{print $2; exit}' "$f")"; for o in $owned; do [ "$n" = "$o" ] && { echo "FAIL: $f defines Application $n, which Occitan's root owns" >&2; bad_app=1; fail=1; }; done; done
  [ "$bad_app" -eq 0 ] && echo "ok: no AppProject, no occitan-root, no Application owned by Occitan's root under deploy/argocd"
fi

step "anthropic.credentialType (Caissa#124): default unchanged, oauth makes the OAuth key required and the API key optional"
ac_fail=0
# optional flag of each credential env var, read within that variable's own block ("none" when the line is absent)
cred_flags() { awk '/- name: /{cur=($3=="ANTHROPIC_API_KEY")?"api":(($3=="CLAUDE_CODE_OAUTH_TOKEN")?"oauth":""); if(cur!="")seen[cur]="none"; next} cur!=""&&/optional:/{seen[cur]=$2} END{for(k in seen)print k":"seen[k]}' | sort -u | tr '\n' ' '; }
for chart in guilhem component-agents; do
  d_api="$(helm template ci "deploy/charts/$chart" | cred_flags)"
  d_oa="$(helm template ci "deploy/charts/$chart" --set anthropic.credentialType=oauth | cred_flags)"
  case "$d_api" in "api:false oauth:true "|"api:none oauth:true ") echo "ok: $chart default: API key required, OAuth key optional" ;; *) echo "FAIL: $chart default flags are '[$d_api]'" >&2; ac_fail=1 ;; esac
  [ "$d_oa" = "api:true oauth:false " ] && echo "ok: $chart oauth: API key optional, OAuth key required" || { echo "FAIL: $chart oauth flags are '[$d_oa]'" >&2; ac_fail=1; }
done
helm template ci deploy/charts/dispatcher | grep -q ANTHROPIC_CREDENTIAL_TYPE && { echo "FAIL: dispatcher renders ANTHROPIC_CREDENTIAL_TYPE by default" >&2; ac_fail=1; } || echo "ok: dispatcher default render has no ANTHROPIC_CREDENTIAL_TYPE"
helm template ci deploy/charts/dispatcher --set anthropic.credentialType=oauth | grep -A1 ANTHROPIC_CREDENTIAL_TYPE | grep -q '"oauth"' && echo "ok: dispatcher passes oauth to the Job builder" || { echo "FAIL: dispatcher does not pass oauth" >&2; ac_fail=1; }
for chart in guilhem component-agents dispatcher; do
  helm template ci "deploy/charts/$chart" --set anthropic.credentialType=bogus >/dev/null 2>&1 && { echo "FAIL: $chart accepts an unknown credentialType" >&2; ac_fail=1; } || echo "ok: $chart refuses an unknown credentialType"
done
[ "$ac_fail" -eq 0 ] || fail=1

step "checksum/config on the pods that mount a chart ConfigMap, and it changes with the ConfigMap (Caissa#140)"
cs_fail=0
for spec in "occitan:openbao" "occitan:gardian" "occitan:element" "occitan:charradissa" "guilhem:guilhem"; do
  chart="${spec%%:*}"; dep="${spec##*:}"
  doc="$(helm template ci "deploy/charts/$chart" | awk -v n="$dep" 'BEGIN{RS="\n---\n"} /kind: Deployment/ && $0 ~ ("\n  name: " n "\n") {print}')"
  grep -qE 'checksum/config: [0-9a-f]{64}' <<<"$doc" && echo "ok: Deployment $dep carries checksum/config" || { echo "FAIL: Deployment $dep has no checksum/config" >&2; cs_fail=1; }
done
agents_n="$(helm template ci deploy/charts/component-agents | grep -c 'checksum/config: [0-9a-f]\{64\}')"
[ "$agents_n" -ge 8 ] && echo "ok: every component agent Deployment carries checksum/config ($agents_n)" || { echo "FAIL: only $agents_n component-agent checksums" >&2; cs_fail=1; }
# the value must follow the ConfigMap: edit the OpenBao entrypoint in a temp copy and the pod's checksum must change
ct="$(mktemp -d)"; cp -r deploy "$ct/"
before="$(helm template ci deploy/charts/occitan | grep -A0 'checksum/config' | sort -u | tr '\n' ' ')"
sed -i 's/\[openbao\] unsealing\.\.\./[openbao] unsealing (edited)/' "$ct/deploy/charts/occitan/templates/_helpers.tpl"
after="$(helm template ci "$ct/deploy/charts/occitan" | grep -A0 'checksum/config' | sort -u | tr '\n' ' ')"
[ "$before" != "$after" ] && echo "ok: editing the OpenBao entrypoint changes the pod's checksum/config" || { echo "FAIL: the checksum did not change with the ConfigMap" >&2; cs_fail=1; }
rm -rf "$ct"
# postgresql and synapse are deliberately NOT annotated (init-only SQL; Synapse is Recreate with a PVC): see Caissa#140
for dep in postgresql synapse; do
  helm template ci deploy/charts/occitan | awk -v n="$dep" 'BEGIN{RS="\n---\n"} /kind: (Deployment|StatefulSet)/ && $0 ~ ("\n  name: " n "\n") {print}' | grep -q 'checksum/config' && { echo "FAIL: $dep has a checksum/config (intentionally excluded, see #140)" >&2; cs_fail=1; } || true
done
[ "$cs_fail" -eq 0 ] || fail=1

step "pin-caissa-image.sh pins every use of the caissa image to sha-<short> (Caissa#121)"
pin_fail=0
pt="$(mktemp -d)"; cp -r deploy "$pt/"; scripts/pin-caissa-image.sh abcdef1234567 "$pt" >/dev/null
for c in guilhem occitan dispatcher; do
  set -- ; [ "$c" = occitan ] && set -- --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true
  rendered="$(helm template ci "$pt/deploy/charts/$c" "$@")"
  if grep -E 'ghcr.io/miegjorn/caissa(:latest|"?$)' <<<"$rendered" | grep -q .; then echo "FAIL: $c still renders a floating caissa image after pinning" >&2; pin_fail=1
  else echo "ok: $c renders no floating caissa image after pinning"; fi
  grep -q 'caissa:sha-abcdef1' <<<"$rendered" && echo "ok: $c uses caissa:sha-abcdef1" || { echo "FAIL: $c does not use the pinned tag" >&2; pin_fail=1; }
done
helm template ci "$pt/deploy/charts/occitan" | grep -E 'caissa' | grep -E 'image:' | grep -vq 'sha-abcdef1' && { echo "FAIL: a caissa image in the occitan chart is not pinned" >&2; pin_fail=1; } || true
for pair in "guilhem:IfNotPresent" "dispatcher:IfNotPresent"; do
  c="${pair%%:*}"; want="${pair##*:}"
  pol="$(helm template ci "$pt/deploy/charts/$c" | awk '/caissa:sha-abcdef1/{f=1} f&&/imagePullPolicy/{print $2; f=0}' | sort -u | tr '\n' ' ')"
  [ "$pol" = "$want " ] && echo "ok: pinned $c image uses $want" || { echo "FAIL: pinned $c pull policy is '[$pol]'" >&2; pin_fail=1; }
done
# only an immutable-looking reference gets IfNotPresent: an untagged image or :main keeps pulling
for ref in "ghcr.io/miegjorn/caissa" "ghcr.io/miegjorn/caissa:main"; do
  pol="$(helm template ci deploy/charts/guilhem --set "caissaImage=$ref" | awk -v r="image: $ref" '$0 ~ /^ *image: /{f=($0 ~ ("^ *" r "$"))} f&&/imagePullPolicy/{print $2; f=0}' | sort -u | tr '\n' ' ')"
  [ "$pol" = "Always " ] && echo "ok: '$ref' keeps pullPolicy Always" || { echo "FAIL: '$ref' pull policy is '[$pol]', want Always" >&2; pin_fail=1; }
done
# a renamed or removed key must break the pin script loudly, and the check must be per block (removing fargaWriteToken.imageTag must NOT
# be satisfied by tickPoller.imageTag being pinned)
for mut in "caissaImage:x:deploy/charts/guilhem/values.yaml:s/^caissaImage:/caissaImageX:/" \
           "tickPoller.imageTag:x:deploy/charts/occitan/values.yaml:/^tickPoller:/,/^[a-zA-Z]/ s/^  imageTag:/  imageTagX:/" \
           "fargaWriteToken.imageTag:x:deploy/charts/occitan/values.yaml:/^fargaWriteToken:/,/^[a-zA-Z]/ s/^  imageTag:/  imageTagX:/" \
           "matrixBootstrap.image:x:deploy/charts/occitan/values.yaml:/^matrixBootstrap:/,/^[a-zA-Z]/ s/^  image: ghcr.io/  imageX: ghcr.io/" \
           "dispatcher.tag:x:deploy/charts/dispatcher/values.yaml:s/^  tag:/  tagX:/"; do
  IFS=: read -r _n _k file expr <<<"$mut"
  rm -rf "$pt/bad"; mkdir -p "$pt/bad"; cp -r deploy "$pt/bad/"
  sed -E "$expr" "$pt/bad/$file" > "$pt/bad/x" && cat "$pt/bad/x" > "$pt/bad/$file"
  scripts/pin-caissa-image.sh abcdef1234567 "$pt/bad" >/dev/null 2>&1 && { echo "FAIL: the pin script accepted a missing value ($_n)" >&2; pin_fail=1; } || echo "ok: the pin script fails when $_n cannot be found"
done
rm -rf "$pt"
[ "$pin_fail" -eq 0 ] || fail=1

step "per-component agent tokens (Caissa#117): off by default, one Secret per agent when on, a renewal CronJob per listed component"
pc_fail=0
pc="$(helm template ci deploy/charts/component-agents --set openbaoTokenPerComponent=true --set openbaoJobsTokenSecret=openbao-token-jobs | bao_secret_names | sort -u | tr '\n' ' ')"
case "$pc" in *"openbao-token-agent-nervi "*"openbao-token-agent-gardian "*|*"openbao-token-agent-gardian "*"openbao-token-agent-nervi "*) echo "ok: per-component mode: each agent reads openbao-token-agent-<name>" ;; *) echo "FAIL: per-component Secrets are '[$pc]'" >&2; pc_fail=1 ;; esac
case "$pc" in *"openbao "*|*"openbao-token-agents "*) echo "FAIL: per-component mode (with the jobs token set) still references the root or the shared agents Secret: [$pc]" >&2; pc_fail=1 ;; *) echo "ok: per-component mode references no shared token" ;; esac
rc_n="$(helm template ci deploy/charts/occitan --set openbaoTokens.enabled=true --set 'openbaoTokens.renew.components={nervi,farga}' | grep -c '^  name: openbao-token-renew-agent-')"
[ "$rc_n" -eq 2 ] && echo "ok: a renewal CronJob per listed component" || { echo "FAIL: expected 2 per-component renewal CronJobs, found $rc_n" >&2; pc_fail=1; }
out="$(helm template ci deploy/charts/component-agents --set openbaoTokenPerComponent=true 2>&1 || true)"
grep -q 'needs openbaoJobsTokenSecret' <<<"$out" && echo "ok: per-component mode with the default (root) jobs token fails the render" || { echo "FAIL: per-component + root jobs token renders" >&2; pc_fail=1; }
out="$(helm template ci deploy/charts/occitan --set 'openbaoTokens.renew.components={nervi}' 2>&1 || true)"
grep -q 'nothing would renew' <<<"$out" && echo "ok: renew.components without openbaoTokens.enabled fails the render" || { echo "FAIL: renew.components with the flag off renders" >&2; pc_fail=1; }
helm template ci deploy/charts/occitan --set openbaoTokens.enabled=true --set 'openbaoTokens.renew.components={nervi,nervi}' | grep -c '^  name: openbao-token-renew-agent-' | grep -qx 1 && echo "ok: duplicate components render one CronJob" || { echo "FAIL: duplicate components not deduped" >&2; pc_fail=1; }
out="$(helm template ci deploy/charts/occitan --set openbaoTokens.enabled=true --set openbaoTokens.renew.enabled=false --set 'openbaoTokens.renew.components={nervi}' 2>&1 || true)"
grep -q 'nothing would renew' <<<"$out" && echo "ok: renew.components with renew.enabled=false fails the render" || { echo "FAIL: renew.components with renew.enabled=false renders" >&2; pc_fail=1; }
out="$(helm template ci deploy/charts/component-agents --set openbaoJobsTokenSecret= 2>&1 || true)"
grep -q 'must not be empty' <<<"$out" && echo "ok: an empty openbaoJobsTokenSecret fails the render" || { echo "FAIL: an empty openbaoJobsTokenSecret renders" >&2; pc_fail=1; }
[ "$pc_fail" -eq 0 ] || fail=1

step "seed-secret.sh: --field patches one field and keeps the others; put replaces (stubbed kubectl/bao, offline)"
if ! scripts/test-seed-secret.sh; then echo "FAIL: seed-secret test" >&2; fail=1; fi

step "element.homeserverBaseUrl: defaults to synapse.publicBaseurl, override changes only Element's base_url (Caissa#139)"
el_fail=0
bu() { grep -m1 '"base_url"' | sed -E 's/.*"base_url": *"([^"]*)".*/\1/'; }
d="$(helm template ci deploy/charts/occitan | bu)"
[ "$d" = "http://occitane.guilhem:8008" ] && echo "ok: default base_url is synapse.publicBaseurl ($d)" || { echo "FAIL: default element base_url is '$d'" >&2; el_fail=1; }
o="$(helm template ci deploy/charts/occitan --set element.homeserverBaseUrl=http://localhost:8008 | bu)"
[ "$o" = "http://localhost:8008" ] && echo "ok: element.homeserverBaseUrl overrides base_url" || { echo "FAIL: override base_url is '$o'" >&2; el_fail=1; }
s2="$(helm template ci deploy/charts/occitan --set element.homeserverBaseUrl=http://localhost:8008 | grep -c 'public_baseurl: "http://occitane.guilhem:8008"\|public_baseurl: http://occitane.guilhem:8008')"
[ "$s2" -ge 1 ] && echo "ok: Synapse's public_baseurl is untouched by the override" || { echo "FAIL: Synapse public_baseurl changed or not found" >&2; el_fail=1; }
[ "$el_fail" -eq 0 ] || fail=1

step "ci-pin-images.sh: retry redoes all edits, an older build cannot overwrite a newer pin (local bare repo, offline)"
if ! scripts/test-ci-pin-images.sh; then echo "FAIL: ci-pin-images test" >&2; fail=1; fi

step "every workflow and action manifest under .github parses as YAML (a plain scalar with ': ' broke pin-image's first real run)"
yml_fail=0
yd="$(mktemp -d)"; mkdir -p "$yd/chart/templates" "$yd/chart/files"
printf 'apiVersion: v2\nname: yamlcheck\nversion: 0.0.0\n' > "$yd/chart/Chart.yaml"
cat > "$yd/chart/templates/check.yaml" <<'TPL'
{{- range $path, $_ := .Files.Glob "files/*" }}
{{- $r := fromYaml ($.Files.Get $path) }}
{{- if hasKey $r "Error" }}{{ fail (printf "%s: %s" $path $r.Error) }}{{ end }}
{{- end }}
apiVersion: v1
kind: ConfigMap
metadata:
  name: yamlcheck
TPL
yn=0
while IFS= read -r f; do
  cp "$f" "$yd/chart/files/$(printf '%s' "$f" | tr '/' '_')"; yn=$((yn+1))
done < <(git ls-files '.github/*.yml' '.github/*.yaml')
if [ "$yn" -eq 0 ]; then echo "FAIL: found no YAML under .github to check" >&2; yml_fail=1
elif out="$(helm template yamlcheck "$yd/chart" 2>&1)"; then echo "ok: all $yn YAML files under .github parse"
else echo "FAIL: a YAML file under .github does not parse: $(printf '%s' "$out" | head -3)" >&2; yml_fail=1; fi
rm -rf "$yd"
[ "$yml_fail" -eq 0 ] || fail=1

step "guilhem image pipeline: single writer, ordered, never overwrites a tag (Caissa#172)"
bg_fail=0
bw=.github/workflows/build.yml; dw=.github/workflows/build-guilhem-dispatch.yml
# Assertions read the workflows WITHOUT comments, so a comment cannot satisfy a check.
wfcode() { sed -E 's/^[[:space:]]*#.*$//; s/[[:space:]]+#[[:space:]].*$//' "$1"; }
# one step's text: from its `- name: <name>` line up to the next step
wfstep() { wfcode "$1" | awk -v n="$2" '$0 == "      - name: " n {f=1; print; next} f&&/^      - /{exit} f'; }
need() { # <label> <file-or-text description> <command...>: runs the command, fails the step if it fails
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "ok: $label"; else echo "FAIL: $label" >&2; bg_fail=1; fi
}
bcode="$(wfcode "$bw")"; dcode="$(wfcode "$dw")"
# no workflow may have a repository_dispatch trigger yet (the Fondament sender is agreed separately)
if grep -lE '^\s*repository_dispatch:' .github/workflows/*.yml >/dev/null 2>&1; then echo "FAIL: a workflow has a repository_dispatch trigger: $(grep -lE '^\s*repository_dispatch:' .github/workflows/*.yml | tr '\n' ' ') (Caissa#172: the sender is not agreed yet)" >&2; bg_fail=1
else echo "ok: no workflow has a repository_dispatch trigger yet"; fi
need "build.yml path filters include caissa-core/**" grep -q "'caissa-core/\*\*'" <<<"$bcode"
# build.yml: one WORKFLOW-level group for main (never cancelled); the build-guilhem job has no group of its own
need "build.yml serializes main at workflow level (group build-caissa-main, cancel-in-progress false)" bash -c 'grep -q "^concurrency:" <<<"$1" && grep -qF "group: \${{ github.ref == '"'"'refs/heads/main'"'"' && '"'"'build-caissa-main'"'"' || format('"'"'build-caissa-{0}'"'"', github.run_id) }}" <<<"$1" && grep -q "^  cancel-in-progress: false" <<<"$1"' _ "$bcode"
need "the build-guilhem job has no job-level concurrency group (arrival order would be build-finish order)" bash -c '! awk "/^  build-guilhem:/{f=1;next} f&&/^  [a-z]/{exit} f" <<<"$1" | grep -q "concurrency:"' _ "$bcode"
tagstep="$(wfstep "$bw" 'Compute the image tag')"; exstep="$(wfstep "$bw" 'Does the image tag already exist?')"
bnp="$(wfstep "$bw" 'Build guilhem sandbox image')"; bpr="$(wfstep "$bw" 'Build guilhem sandbox image (pull request, :latest base)')"
pushstep="$(wfstep "$bw" 'Tag and push')"; pinstep="$(wfstep "$bw" 'Update guilhem and caissa chart image tags')"
need "build.yml derives the tag with scripts/guilhem-tag.sh" grep -q 'bash scripts/guilhem-tag.sh "$(git rev-parse HEAD)" ../Fondament' <<<"$tagstep"
need "build.yml checks whether the tag exists (scripts/image-tag-exists.sh), non-PR only" bash -c 'grep -q "image-tag-exists.sh" <<<"$1" && grep -qF "if: github.event_name != '"'"'pull_request'"'"'" <<<"$1"' _ "$exstep"
need "the non-PR build uses the pushed caissa image and is skipped when the tag exists" bash -c 'grep -qF -- "--caissa-image \"ghcr.io/miegjorn/caissa:sha-\${CAISSA7}\"" <<<"$1" && grep -qF "if: github.event_name != '"'"'pull_request'"'"' && steps.exists.outputs.exists != '"'"'true'"'"'" <<<"$1"' _ "$bnp"
need "the :latest build runs on pull requests ONLY (otherwise both builds run and the pinned base is lost)" bash -c 'grep -qF "if: github.event_name == '"'"'pull_request'"'"'" <<<"$1" && ! grep -q -- "--caissa-image" <<<"$1"' _ "$bpr"
need "build.yml pushes the tag only when it does not exist yet" bash -c 'grep -q "docker push ghcr.io/miegjorn/caissa-sandbox:\$TAG" <<<"$1" && grep -qF "steps.exists.outputs.exists != '"'"'true'"'"'" <<<"$1" && grep -qF "github.event_name != '"'"'pull_request'"'"'" <<<"$1"' _ "$pushstep"
need "build.yml pins on main with the caissa and fondament shas from the one derivation" bash -c 'grep -qF "ci-pin-images.sh \"\$PIN_SHA\" \"\$PIN_FONDAMENT\"" <<<"$1" && grep -q "steps.tag.outputs.caissa" <<<"$1" && grep -q "steps.tag.outputs.fondament" <<<"$1" && grep -qF "github.ref == '"'"'refs/heads/main'"'"'" <<<"$1"' _ "$pinstep"
# build-guilhem-dispatch.yml
dtrig="$(awk '/^on:/{f=1;next} f&&/^[a-z]/{exit} f' <<<"$dcode" | grep -E '^  [a-z_]+:' | tr -d ' :\n')"
need "the dispatch workflow triggers on workflow_dispatch only (got '$dtrig')" test "$dtrig" = "workflow_dispatch"
need "the dispatch workflow has its own group, and non-main runs get a group of their own" bash -c 'grep -qF "group: \${{ github.ref == '"'"'refs/heads/main'"'"' && '"'"'build-guilhem-dispatch'"'"' || format('"'"'build-guilhem-dispatch-{0}'"'"', github.run_id) }}" <<<"$1" && grep -q "cancel-in-progress: false" <<<"$1" && ! grep -q "build-caissa-main" <<<"$1"' _ "$dcode"
need "the dispatch workflow runs on main only, with a timeout, and read-only GITHUB_TOKEN permissions" bash -c 'grep -qF "if: github.ref == '"'"'refs/heads/main'"'"'" <<<"$1" && grep -q "timeout-minutes:" <<<"$1" && [ "$(awk "/^permissions:/{f=1;next} f&&/^[a-z]/{exit} f" <<<"$1" | grep -vc "^\s*$")" = 1 ] && awk "/^permissions:/{f=1;next} f&&/^[a-z]/{exit} f" <<<"$1" | grep -qx "  contents: read"' _ "$dcode"
need "the dispatch workflow reads the base with guilhem-dispatch-base.sh from the pinned tag (not main's HEAD)" bash -c 'grep -q "guilhem-dispatch-base.sh\" deploy/charts/occitan/values.yaml" <<<"$1"' _ "$dcode"
need "the dispatch workflow takes its scripts from main (copies in RUNNER_TEMP) and never runs bash scripts/ from the base checkout" bash -c 'grep -q "cp scripts/ci-pin-images.sh scripts/guilhem-tag.sh scripts/guilhem-dispatch-base.sh scripts/image-tag-exists.sh" <<<"$1" && ! grep -qE "bash \"?scripts/" <<<"$1"' _ "$dcode"
need "the dispatch workflow builds from the base commit on the deployed caissa image" bash -c 'grep -q "git checkout --detach \"\$BASE\"" <<<"$1" && grep -qF -- "--caissa-image \"ghcr.io/miegjorn/caissa:sha-\${BASE7}\"" <<<"$1"' _ "$dcode"
need "the dispatch workflow derives the tag with the shared script and never overwrites an existing tag" bash -c 'grep -q "pipeline/guilhem-tag.sh\" \"\$BASE\" ../Fondament" <<<"$1" && grep -q "pipeline/image-tag-exists.sh" <<<"$1" && grep -qF "steps.exists.outputs.exists != '"'"'true'"'"'" <<<"$1"' _ "$dcode"
dbuild="$(wfstep "$dw" 'Build the guilhem sandbox image on the deployed caissa binary')"; dpush="$(wfstep "$dw" 'Tag and push')"
need "the dispatch workflow's build step is skipped when the tag exists" grep -qF "if: steps.exists.outputs.exists != 'true'" <<<"$dbuild"
need "the dispatch workflow's PUSH step is skipped when the tag exists (never overwrite a tag)" bash -c 'grep -qF "if: steps.exists.outputs.exists != '"'"'true'"'"'" <<<"$1" && grep -q "docker push ghcr.io/miegjorn/caissa-sandbox:\$TAG" <<<"$1"' _ "$dpush"
need "the dispatch workflow pushes the image only when absent, then pins ONLY the guilhem image" bash -c 'grep -q "docker push ghcr.io/miegjorn/caissa-sandbox:\$TAG" <<<"$1" && grep -qF -- "--guilhem-only \"\$BASE\" \"\$FONDAMENT\"" <<<"$1"' _ "$dcode"
need "the dispatch workflow reads no event payload or input" bash -c '! grep -qE "client_payload|github\.event\.inputs|inputs\." <<<"$1"' _ "$dcode"
need "every checkout in the dispatch workflow is explicit about ref: main (5), siblings do not persist credentials (4), Caissa has full history" bash -c '[ "$(grep -c "ref: main" <<<"$1")" -ge 5 ] && [ "$(grep -c "persist-credentials: false" <<<"$1")" -ge 4 ] && grep -q "fetch-depth: 0" <<<"$1"' _ "$dcode"
for sc in ci-pin-images guilhem-tag guilhem-dispatch-base image-tag-exists; do [ -x "scripts/$sc.sh" ] || { echo "FAIL: scripts/$sc.sh is missing or not executable" >&2; bg_fail=1; }; done
scripts/test-build-guilhem-tag.sh || bg_fail=1
[ "$bg_fail" -eq 0 ] || fail=1

step "pin-image composite action: ordered, race-safe pin (Caissa#163)"
if ! scripts/test-pin-image-action.sh; then echo "FAIL: pin-image action test" >&2; fail=1; fi

step "ArgoCD sync-waves inside the occitan chart: every resource annotated, dependency order respected, no wave waits on a LoadBalancer Service (Caissa#146)"
sw_fail=0
for flags in "" "--set authentik.enabled=true --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true --set openbaoTokens.enabled=true --set gardian.networkPolicy.enabled=true --set openbaoKubernetesAuth.enabled=true --set fargaOptimizer.enabled=true"; do
  # shellcheck disable=SC2086
  if ! helm template ci deploy/charts/occitan $flags | python3 -I -c '
import sys, re
docs = [d for d in re.split(r"(?m)^---\s*$", sys.stdin.read()) if "kind:" in d]
def field(d, rx):
    m = re.search(rx, d, re.M); return m.group(1).strip() if m else None
res = []
for d in docs:
    kind = field(d, r"^kind: (\S+)"); name = field(d, r"^metadata:\n(?:  [^\n]*\n)*?  name: ([^\n]+)")
    w = field(d, r"^  annotations:\n    argocd\.argoproj\.io/sync-wave: \"(-?\d+)\"")
    lb = bool(re.search(r"^  type: LoadBalancer", d, re.M)) and kind == "Service"
    res.append((kind, name, None if w is None else int(w), lb))
bad = []
for kind, name, w, lb in res:
    if w is None: bad.append(f"{kind}/{name} has no argocd.argoproj.io/sync-wave")
def wave(kind, name_prefix):
    ws = [w for k, n, w, _ in res if k == kind and n and n.startswith(name_prefix) and w is not None]
    return ws[0] if ws else None
pg  = max(w for k, n, w, _ in res if k == "StatefulSet" and w is not None)
ob  = wave("Deployment", "openbao"); ga = wave("Deployment", "gardian"); fa = wave("Deployment", "farga")
sy  = wave("Deployment", "synapse"); ch = wave("Deployment", "charradissa")
ns  = [w for k, n, w, _ in res if k == "Namespace"]
cfg = [w for k, n, w, _ in res if k in ("ConfigMap", "PersistentVolumeClaim", "ServiceAccount")]
workloads = [w for k, n, w, _ in res if k in ("Deployment", "StatefulSet", "CronJob") and w is not None]
def lt(a, b, label):
    if a is None or b is None or not a < b: bad.append(f"order violated: {label} ({a} !< {b})")
lt(max(ns), min(cfg), "namespaces < config/PVC/ServiceAccount")
lt(max(cfg), min(pg, ob), "config/PVC/ServiceAccount < postgres/openbao")
lt(max(pg, ob), min(ga, fa), "postgres/openbao < gardian/farga")
lt(max(ga, fa), sy, "gardian/farga < synapse")
lt(sy, ch, "synapse < charradissa")
for kind, name, w, lb in res:
    if lb and not (w is not None and w > max(workloads)): bad.append(f"LoadBalancer Service {name} (wave {w}) must be in a wave after every workload: a kind LoadBalancer stays Progressing and would block later waves")
print("\n".join(bad)); sys.exit(1 if bad else 0)
'; then echo "FAIL: sync-wave check failed (flags: ${flags:-default})" >&2; sw_fail=1; else echo "ok: sync-waves (${flags:+all optional pieces on}${flags:-default render})"; fi
done
[ "$sw_fail" -eq 0 ] || fail=1

step "component-agents: fargaProject override (Caissa#164)"
fp_def="$(helm template ci deploy/charts/component-agents | grep -A1 'name: FARGA_PROJECT' | grep -c 'value: "occitan"' || true)"
fp_on="$(helm template ci deploy/charts/component-agents --set fargaProject=occitan | grep -A1 'name: FARGA_PROJECT' | grep -c 'value: "occitan"' || true)"
fp_all="$(helm template ci deploy/charts/component-agents --set fargaProject=occitan | grep -c 'name: FARGA_PROJECT')"
{ [ "$fp_def" -eq 0 ] && [ "$fp_on" -eq "$fp_all" ] && [ "$fp_all" -ge 16 ]; } \
  && echo "ok: FARGA_PROJECT defaults to each agent's name and fargaProject=occitan overrides all $fp_all sites" || { echo "FAIL: fargaProject override (default occitan=$fp_def, overridden=$fp_on of $fp_all)" >&2; fail=1; }

step "Farga optimizer token minter: off by default, wired correctly when on (Caissa#151)"
fo_fail=0
offr="$(helm template ci deploy/charts/occitan --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true)"
grep -qE 'farga-optimizer|FARGA_GARDIAN_TOKEN_FILE|OPTIMIZER_' <<<"$offr" && { echo "FAIL: optimizer resources/env render while fargaOptimizer is off" >&2; fo_fail=1; } || echo "ok: nothing optimizer-related renders when fargaOptimizer is off"
onr="$(helm template ci deploy/charts/occitan --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true --set fargaOptimizer.enabled=true)"
farga_dep="$(awk 'BEGIN{RS="\n---\n"} /kind: Deployment/ && /\n  name: farga\n/ {print}' <<<"$onr")"
fo_cj="$(awk 'BEGIN{RS="\n---\n"} /kind: CronJob/ && /name: farga-optimizer-token-minter/ {print}' <<<"$onr")"
fo_role="$(awk 'BEGIN{RS="\n---\n"} /\nkind: Role\n/ && /name: farga-optimizer-token-minter/ {print}' <<<"$onr")"
chk() { # <label> <ok-if-zero command...>
  local label="$1"; shift
  if "$@"; then echo "ok: $label"; else echo "FAIL: $label" >&2; fo_fail=1; fi
}
chk "Farga mounts the optimizer Secret as a directory with no subPath" bash -c 'grep -q "mountPath: /run/secrets/farga-optimizer" <<<"$1" && ! grep -v "^ *#" <<<"$1" | grep -q "subPath"' _ "$farga_dep"
chk "the optimizer Secret volume is optional (Farga starts before the first mint)" bash -c 'grep -A3 "name: farga-optimizer-token$" <<<"$1" | grep -q "secretName: farga-optimizer-token" && grep -A5 "name: farga-optimizer-token$" <<<"$1" | grep -q "optional: true"' _ "$farga_dep"
chk "FARGA_GARDIAN_TOKEN_FILE points into the mounted directory" grep -q 'value: /run/secrets/farga-optimizer/token' <<<"$farga_dep"
chk "OPTIMIZER_PR_MODE defaults to off" bash -c 'grep -A1 "name: OPTIMIZER_PR_MODE" <<<"$1" | grep -q "value: \"off\""' _ "$farga_dep"
chk "the minter CronJob runs every 30 minutes, concurrency Forbid, agent-token mode, one namespace" bash -c 'grep -q "schedule: \"\*/30 \* \* \* \*\"" <<<"$1" && grep -q "concurrencyPolicy: Forbid" <<<"$1" && grep -q -- "--mode=agent-token" <<<"$1" && [ "$(grep -c -- "--namespace=" <<<"$1")" = 1 ]' _ "$fo_cj"
chk "the minter Role is pinned to the single Secret farga-optimizer-token (get/patch)" bash -c 'grep -q "resourceNames: \[\"farga-optimizer-token\"\]" <<<"$1" && ! grep -qE "list|watch|delete|\*" <<<"$1"' _ "$fo_role"
chk "the optimizer minter has its OWN ServiceAccount (not the write-token minter's) and a bounded runtime" bash -c 'grep -q "serviceAccountName: farga-optimizer-token-minter" <<<"$1" && grep -q "activeDeadlineSeconds:" <<<"$1"' _ "$fo_cj"
chk "the optimizer Role is bound only to the optimizer ServiceAccount" bash -c 'b="$(awk "BEGIN{RS=\"\\n---\\n\"} /kind: RoleBinding/ && /name: farga-optimizer-token-minter/ {print}" <<<"$1")"; grep -q "name: farga-optimizer-token-minter" <<<"$b" && ! grep -q "name: farga-token-minter" <<<"$b"' _ "$onr"
chk "the optimizer Secret is not rendered by the chart (the minter owns it; ArgoCD must not self-heal it)" bash -c '! grep -qE "^kind: Secret" <<<"$(awk "BEGIN{RS=\"\\n---\\n\"} /name: farga-optimizer-token\$/ {print}" <<<"$1")"' _ "$onr"
for bad in "--set fargaWriteToken.enabled=false --set gardian.adminSecrets.enabled=true" "--set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=false"; do
  # shellcheck disable=SC2086
  helm template ci deploy/charts/occitan --set fargaOptimizer.enabled=true $bad >/dev/null 2>&1 && { echo "FAIL: fargaOptimizer rendered without its prerequisites ($bad)" >&2; fo_fail=1; } || echo "ok: fargaOptimizer fails closed without its prerequisites"
done
[ "$fo_fail" -eq 0 ] || fail=1

step "Namespaces and stateful PVCs must not be pruned or deleted with the Application (Caissa#130)"
pp_fail=0
for flags in "" "--set authentik.enabled=true --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true"; do
  # shellcheck disable=SC2086
  if ! helm template ci deploy/charts/occitan $flags | python3 -I -c '
import sys, re
docs = [d for d in re.split(r"(?m)^---\s*$", sys.stdin.read()) if "kind:" in d]
need = {("Namespace", "occitan-system"), ("Namespace", "agents"), ("PersistentVolumeClaim", "openbao-data"), ("PersistentVolumeClaim", "farga-data"), ("PersistentVolumeClaim", "synapse-media")}
seen, bad = set(), []
for d in docs:
    kind = re.search(r"^kind: (\S+)", d, re.M); name = re.search(r"^metadata:\n(?:  [^\n]*\n)*?  name: ([^\n#]+)", d, re.M)
    kind = kind and kind.group(1); name = name and name.group(1).strip()
    has = re.search(r"^    argocd\.argoproj\.io/sync-options: Prune=false,Delete=false\b", d, re.M)
    if kind == "PersistentVolumeClaim" or (kind, name) in need:
        seen.add((kind, name))
        if not has: bad.append(f"{kind}/{name} lacks sync-options Prune=false,Delete=false")
for m in sorted(need - seen): bad.append(f"expected {m[0]}/{m[1]} not rendered")
print("\n".join(bad)); sys.exit(1 if bad else 0)
'; then echo "FAIL: prune-protection check failed (flags: ${flags:-default})" >&2; pp_fail=1; else echo "ok: namespaces and PVCs are protected from prune/delete (${flags:-default render})"; fi
done
[ "$pp_fail" -eq 0 ] || fail=1

step "synapse/element Service types are configurable, default unchanged (Caissa#132)"
st_fail=0
st_def="$(helm template ci deploy/charts/occitan | awk 'BEGIN{RS="\n---\n"} /\nkind: Service\n/ && /\n  name: (synapse|element)\n/ {print}' | grep -c '^  type: LoadBalancer')"
[ "$st_def" -eq 2 ] && echo "ok: the default synapse and element Services stay LoadBalancer" || { echo "FAIL: default Service types changed ($st_def of 2 are LoadBalancer)" >&2; st_fail=1; }
st_set="$(helm template ci deploy/charts/occitan --set synapse.service.type=ClusterIP --set element.service.type=NodePort | awk 'BEGIN{RS="\n---\n"} /\nkind: Service\n/ && /\n  name: (synapse|element)\n/ {print}' | grep '^  type:' | sort | tr '\n' ' ')"
[ "$st_set" = "  type: ClusterIP   type: NodePort " ] && echo "ok: the configured types render for both Services" || { echo "FAIL: configured types render as '$st_set'" >&2; st_fail=1; }
helm template ci deploy/charts/occitan --set synapse.service.type=Bogus >/dev/null 2>&1 && { echo "FAIL: an invalid Service type rendered" >&2; st_fail=1; } || echo "ok: an invalid Service type fails the render"
[ "$st_fail" -eq 0 ] || fail=1

step "Synapse's generate-registration image has its own pin, decoupled from charradissa.imageTag (Caissa#160)"
rg_fail=0
syn() { awk 'BEGIN{RS="\n---\n"} /kind: Deployment/ && /\n  name: synapse\n/ {print}'; }
base_syn="$(helm template ci deploy/charts/occitan | syn)"
init_img="$(grep -A2 'name: generate-registration' <<<"$base_syn" | sed -nE 's/^ *image: *//p' | head -1)"
reg_tag="$(sed -nE '/^synapse:/,/^[a-zA-Z]/ s/^  registrationImageTag: (sha-[0-9a-f]+).*/\1/p' deploy/charts/occitan/values.yaml | head -1)"
[ -n "$reg_tag" ] && [ "$init_img" = "ghcr.io/miegjorn/charradissa:$reg_tag" ] && echo "ok: the init container runs charradissa:synapse.registrationImageTag ($reg_tag), a sha- tag" || { echo "FAIL: generate-registration image is '$init_img', registrationImageTag '$reg_tag'" >&2; rg_fail=1; }
moved="$(helm template ci deploy/charts/occitan --set charradissa.imageTag=sha-deadbee | syn)"
[ "$moved" = "$base_syn" ] && echo "ok: changing charradissa.imageTag does not change the Synapse Deployment (no Synapse roll)" || { echo "FAIL: a Charradissa image pin changes the Synapse Deployment" >&2; rg_fail=1; }
bumped="$(helm template ci deploy/charts/occitan --set synapse.registrationImageTag=sha-1234567 | syn | grep -A2 'name: generate-registration' | sed -nE 's/^ *image: *//p' | head -1)"
[ "$bumped" = "ghcr.io/miegjorn/charradissa:sha-1234567" ] && echo "ok: bumping synapse.registrationImageTag changes the init image" || { echo "FAIL: bumped init image is '$bumped'" >&2; rg_fail=1; }
helm template ci deploy/charts/occitan --set synapse.registrationImageTag= >/dev/null 2>&1 && { echo "FAIL: an empty registrationImageTag rendered (no required-guard)" >&2; rg_fail=1; } || echo "ok: an empty registrationImageTag fails the render (no silent fallback to charradissa.imageTag)"
helm template ci deploy/charts/occitan --set charradissa.appservice.enabled=false --set synapse.registrationImageTag= >/dev/null 2>&1 && echo "ok: the value is not required when the Charradissa appservice is off" || { echo "FAIL: registrationImageTag required although charradissa.appservice is off" >&2; rg_fail=1; }
[ "$rg_fail" -eq 0 ] || fail=1

step "Farga optimizer sweep: dry-run only, default OFF, refuses an unlimited budget (Caissa#178)"
sw_fail=0
farga_doc() { awk 'BEGIN{RS="\n---\n"} /kind: Deployment/ && /\n  name: farga\n/ {print}'; }
off_farga="$(helm template ci deploy/charts/occitan | farga_doc)"
grep -q 'OPTIMIZER_' <<<"$off_farga" && { echo "FAIL: OPTIMIZER_* renders while farga.sweep is off" >&2; sw_fail=1; } || echo "ok: nothing OPTIMIZER_* renders while farga.sweep is off (default render unchanged)"
on_farga="$(helm template ci deploy/charts/occitan --set farga.sweep.enabled=true | farga_doc)"
ev() { grep -A1 "name: $1\$" <<<"$on_farga" | sed -nE 's/^ *value: "?([^"]*)"?$/\1/p' | head -1; }
{ [ "$(ev OPTIMIZER_SWEEP_ENABLED)" = true ] && [ "$(ev OPTIMIZER_PR_MODE)" = dry-run ] && [ "$(ev OPTIMIZER_DAILY_TOKEN_BUDGET)" = 200000 ] && [ "$(ev OPTIMIZER_SWEEP_INTERVAL_HOURS)" = 6 ]; } \
  && echo "ok: with the flag on: OPTIMIZER_SWEEP_ENABLED=true, PR_MODE=dry-run, DAILY_TOKEN_BUDGET=200000, SWEEP_INTERVAL_HOURS=6" || { echo "FAIL: sweep env values (enabled=$(ev OPTIMIZER_SWEEP_ENABLED) mode=$(ev OPTIMIZER_PR_MODE) budget=$(ev OPTIMIZER_DAILY_TOKEN_BUDGET) hours=$(ev OPTIMIZER_SWEEP_INTERVAL_HOURS))" >&2; sw_fail=1; }
grep -A5 'name: OPTIMIZER_API_KEY$' <<<"$on_farga" | tr -d ' \n' | grep -q 'secretKeyRef:name:anthropickey:farga-api-keyoptional:true' \
  && echo "ok: OPTIMIZER_API_KEY comes from Secret anthropic key farga-api-key, optional" || { echo "FAIL: OPTIMIZER_API_KEY is not the optional anthropic/farga-api-key secretKeyRef" >&2; sw_fail=1; }
grep -qE 'name: ANTHROPIC_API_KEY' <<<"$on_farga" && { echo "FAIL: the sweep wiring touches ANTHROPIC_API_KEY (the librarian's key)" >&2; sw_fail=1; } || echo "ok: ANTHROPIC_API_KEY is not set or remapped by the sweep"
grep -qE 'name: (OPTIMIZER_REPO|OPTIMIZER_BASE_BRANCH|GARDIAN_URL|FARGA_GARDIAN_TOKEN_FILE)$' <<<"$on_farga" && { echo "FAIL: the sweep wiring sets a GitHub or Gardian variable" >&2; sw_fail=1; } || echo "ok: no GitHub or Gardian variable is set (nothing contacts either)"
for bad in "farga.sweep.prMode=open" "farga.sweep.prMode=" "farga.sweep.dailyTokenBudget=0" "farga.sweep.dailyTokenBudget=-5" "farga.sweep.dailyTokenBudget=abc" "farga.sweep.intervalHours=0"; do
  helm template ci deploy/charts/occitan --set farga.sweep.enabled=true --set "$bad" >/dev/null 2>&1 && { echo "FAIL: farga.sweep accepted $bad" >&2; sw_fail=1; } || echo "ok: farga.sweep refuses $bad"
done
helm template ci deploy/charts/occitan --set farga.sweep.enabled=true --set fargaOptimizer.enabled=true --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true >/dev/null 2>&1 \
  && { echo "FAIL: farga.sweep and fargaOptimizer rendered together (duplicate OPTIMIZER_PR_MODE)" >&2; sw_fail=1; } || echo "ok: farga.sweep and fargaOptimizer cannot both be on"
helm template ci deploy/charts/occitan --set farga.sweep.prMode=open --set farga.sweep.dailyTokenBudget=0 >/dev/null 2>&1 && echo "ok: invalid sweep values are not evaluated while the flag is off" || { echo "FAIL: invalid sweep values break the default (flag off) render" >&2; sw_fail=1; }
[ "$sw_fail" -eq 0 ] || fail=1

step "known-bad OpenBao CLI forms must not come back (found only on the real cluster, Caissa#183)"
bb_fail=0
# OpenBao 2.3.1: `bao token capabilities` has no -accessor flag, and `bao token lookup` has no -field flag. scripts/test-realbao.sh proves it against a real OpenBao.
for f in scripts/*.sh; do
  case "$f" in scripts/test-*|scripts/helm-check.sh) continue ;; esac
  hits="$(grep -nE 'bao token capabilities -accessor|bao token lookup[^|]*-field' "$f" | grep -vE '^[0-9]+: *#' || true)"
  [ -z "$hits" ] || { echo "FAIL: $f uses an OpenBao CLI form that does not exist in 2.3.1:" >&2; echo "$hits" >&2; bb_fail=1; }
done
[ "$bb_fail" -eq 0 ] && echo "ok: no script uses 'bao token capabilities -accessor' or 'bao token lookup -field'"
bash -n scripts/test-realbao.sh && [ -x scripts/test-realbao.sh ] && echo "ok: scripts/test-realbao.sh (the real-OpenBao harness, run by hand, not in CI) is present and parses" || { echo "FAIL: scripts/test-realbao.sh is missing, not executable or has a syntax error" >&2; bb_fail=1; }
[ "$bb_fail" -eq 0 ] || fail=1

step "no early-exit pipe consumers under pipefail in the scripts that touch the cluster (Caissa#169)"
ep_fail=0
# Mechanism, deterministic: a producer that writes more than the pipe buffer, and `| head -1` under pipefail, exits 141 (SIGPIPE); first_line does not.
# (The status is read explicitly: errexit is ignored inside a subshell that is the left side of `||`.)
ep_big() { seq 1 200000; }
ep_rc=0; ( set -o pipefail; x="$(ep_big | head -1)"; st=$?; exit $st ) >/dev/null 2>&1 || ep_rc=$?
[ "$ep_rc" -ne 0 ] && echo "ok: (demo) '| head -1' under pipefail fails with a large producer (status $ep_rc), which is how a script can abort silently" || { echo "FAIL: the SIGPIPE demo did not fail; the premise of this check is wrong on this shell" >&2; ep_fail=1; }
eval "$(grep -h '^first_line()' scripts/setup-openbao-consumer-tokens.sh)"
ep_rc=0; ( set -o pipefail; x="$(ep_big | first_line)"; st=$?; [ "$x" = 1 ] && exit $st; exit 99 ) >/dev/null 2>&1 || ep_rc=$?
[ "$ep_rc" -eq 0 ] && echo "ok: first_line reads all its input, takes the first line and never fails the pipeline" || { echo "FAIL: first_line failed the same pipeline (status $ep_rc)" >&2; ep_fail=1; }
for f in scripts/setup-*.sh scripts/seed-secret.sh scripts/init-openbao.sh scripts/refresh-ghcr-creds.sh scripts/ci-pin-images.sh scripts/guilhem-tag.sh scripts/guilhem-dispatch-base.sh scripts/image-tag-exists.sh scripts/pin-caissa-image.sh; do
  [ -f "$f" ] || continue
  hits="$(grep -nE '\| *head( |$|\))' "$f" | grep -vE '^[0-9]+: *#|\|\| *true *$' || true)"
  [ -z "$hits" ] && echo "ok: $f has no '| head' pipe consumer" || { echo "FAIL: $f pipes into head under pipefail (use first_line or cut):" >&2; echo "$hits" >&2; ep_fail=1; }
done
[ "$ep_fail" -eq 0 ] || fail=1

step "Charradissa default agent route is blank (Caissa#157)"
cd_cm="$(helm template ci deploy/charts/occitan | awk 'BEGIN{RS="\n---\n"} /kind: ConfigMap/ && /name: charradissa-config/ {print}')"
grep -qE '^    \[agents\]$' <<<"$cd_cm" && [ "$(awk '/^    \[agents\]$/{f=1;next} f&&/^    default = /{print;exit}' <<<"$cd_cm")" = '    default = ""' ] \
  && echo 'ok: charradissa-config renders [agents] default = ""' || { echo 'FAIL: charradissa-config [agents] default is not blank' >&2; fail=1; }

step "component-agents CronJobs: staggered schedules, suspend knob, no runtime apt (Caissa#150)"
ca_fail=0
ca="$(helm template ci deploy/charts/component-agents)"
grep -q 'apt-get' <<<"$ca" && { echo "FAIL: a component-agents CronJob runs apt-get at runtime" >&2; ca_fail=1; } || echo "ok: no apt-get in any rendered component-agents CronJob"
for kind in ingest issue-sync scan; do
  n="$(grep -A12 "name: [a-z]*-$kind\$" <<<"$ca" | grep -c '^  schedule:')"
  d="$(awk -v k="$kind" '/^kind: CronJob/{c=1} c&&/^  name: .*-/{ if ($0 ~ ("-" k "$")) f=1; else f=0 } f&&/^  schedule:/{print $2,$3,$4,$5,$6; f=0}' <<<"$ca" | sort -u | wc -l | tr -d ' ')"
  [ "$d" -eq 8 ] && echo "ok: the 8 $kind CronJobs have 8 distinct schedules" || { echo "FAIL: $kind has $d distinct schedules, want 8" >&2; ca_fail=1; }
done
off="$(helm template ci deploy/charts/component-agents --set cronjobs.stagger.enabled=false | awk '/^kind: CronJob/{c=1} c&&/^  name: .*-scan$/{f=1} f&&/^  schedule:/{print; f=0}' | sort -u | wc -l | tr -d ' ')"
[ "$off" -eq 1 ] && echo "ok: stagger.enabled=false gives every scan CronJob the same schedule" || { echo "FAIL: stagger off still differs ($off)" >&2; ca_fail=1; }
sus="$(helm template ci deploy/charts/component-agents --set cronjobs.scan.suspend=true | awk '/^kind: CronJob/{c=1} c&&/^  name: .*-/{n=$2} /^  suspend: true/{print n}' | sort -u | tr '\n' ' ')"
case "$sus" in *"-scan "*) [ "$(wc -w <<<"$sus")" -eq 8 ] && ! grep -q -- '-ingest\|-issue-sync' <<<"$sus" && echo "ok: cronjobs.scan.suspend=true suspends the 8 scan CronJobs only" || { echo "FAIL: suspend affects [$sus]" >&2; ca_fail=1; } ;; *) echo "FAIL: suspend knob did not suspend the scan jobs [$sus]" >&2; ca_fail=1 ;; esac
[ "$ca_fail" -eq 0 ] || fail=1

step "minter guard: enabling the minter without gardian.adminSecrets must fail to render"
set +e
out=$(helm template ci deploy/charts/occitan --set fargaWriteToken.enabled=true 2>&1)
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
  echo "FAIL: expected the render to fail, but it succeeded (guard is gone)" >&2; fail=1
elif ! grep -q "requires gardian.adminSecrets.enabled" <<<"$out"; then
  echo "FAIL: render failed, but not with the guard message:" >&2; echo "$out" | head -5 >&2; fail=1
else
  echo "ok: guard fired as expected"
fi

step "setup-gardian-token-store.sh (stubbed kubectl/bao, offline)"
if ! scripts/test-setup-gardian-token-store.sh; then echo "FAIL: setup-gardian-token-store test" >&2; fail=1; fi

step "verify-gardian-networkpolicy.sh decision logic (stubbed kubectl, offline)"
if ! scripts/test-verify-gardian-networkpolicy.sh; then echo "FAIL: verify-gardian-networkpolicy test" >&2; fail=1; fi

step "OpenBao policy templates: exact blocks and capabilities (Caissa#106)"
# Parse the HCL path blocks instead of grepping: comments are stripped, every block must be found, and the capabilities of each
# block must be EXACTLY the expected set (a renamed glob, an extra block, a `+` wildcard or an indented second path all fail).
if python3 -I - deploy/openbao/policies <<'PY'
import re, sys, pathlib
d = pathlib.Path(sys.argv[1])
def blocks(name):
    txt = "\n".join(l for l in (d / name).read_text().splitlines() if not l.lstrip().startswith("#"))
    rest = re.sub(r'path\s+"([^"]*)"\s*\{\s*capabilities\s*=\s*\[([^\]]*)\]\s*\}', "", txt)
    if rest.strip():
        raise SystemExit(f"{name}: unparsed text outside path blocks: {rest.strip()[:80]!r}")
    return [(m.group(1), [c.strip().strip('"') for c in m.group(2).split(",") if c.strip()])
            for m in re.finditer(r'path\s+"([^"]*)"\s*\{\s*capabilities\s*=\s*\[([^\]]*)\]\s*\}', txt)]
def expect(name, want):
    got = blocks(name)
    if sorted((p, sorted(c)) for p, c in got) != sorted((p, sorted(c)) for p, c in want):
        raise SystemExit(f"{name}: blocks differ.\n  got:  {got}\n  want: {want}")
    for p, _ in got:
        if re.search(r'[*+]', p.replace("/*", "", 1) if p.endswith("/*") else p):
            raise SystemExit(f"{name}: wildcard in path {p!r}")
expect("provisioner-read.hcl.tmpl", [("__MOUNT__/data/__ORG__/synapse-admin-token", ["read"])])
expect("gardian-read.hcl.tmpl", [("__MOUNT__/data/__ORG__/*", ["read"]),
                                  ("__MOUNT__/metadata/__ORG__/*", ["read", "list"])])
# the directory must hold exactly these templates: a new broad .hcl.tmpl must be reviewed here, not slip in unchecked
have = sorted(p.name for p in d.iterdir() if p.is_file())
want = ["gardian-read.hcl.tmpl", "gardian-token-store.hcl.tmpl", "provisioner-read.hcl.tmpl"]
if have != want:
    raise SystemExit(f"policy templates differ from the reviewed set: {have} != {want}")
expect("gardian-token-store.hcl.tmpl", [("__MOUNT__/data/__PREFIX__/*", ["create", "read", "update"]),
                                         ("__MOUNT__/metadata/__PREFIX__/*", ["read", "list", "delete"])])
print("ok")
PY
then echo "ok: the three policy templates have exactly the reviewed blocks and capabilities, and nothing else is in the directory"; else echo "FAIL: policy template guard" >&2; fail=1; fi


step "setup-openbao-kubernetes-auth.sh (stubbed kubectl/bao, offline)"
if ! scripts/test-setup-openbao-kubernetes-auth.sh; then echo "FAIL: setup-openbao-kubernetes-auth test" >&2; fail=1; fi

step "setup-openbao-consumer-tokens.sh: exact-path read-only policies, scoping proof (stubbed, offline)"
if ! scripts/test-setup-openbao-consumer-tokens.sh; then echo "FAIL: setup-openbao-consumer-tokens test" >&2; fail=1; fi

step "verify-farga-token-secrets.sh never prints a secret (stubbed kubectl, offline)"
if ! scripts/test-verify-farga-token-secrets.sh; then echo "FAIL: verify-farga-token-secrets test" >&2; fail=1; fi

step "OpenBao scripts keep tokens out of command lines (stubbed kubectl, offline)"
if ! scripts/test-tokens-off-argv.sh; then echo "FAIL: tokens-off-argv test" >&2; fail=1; fi

if [ "$fail" -ne 0 ]; then echo; echo "helm-check: FAILED" >&2; exit 1; fi
echo; echo "helm-check: all good"
