#!/usr/bin/env bash
# Enable OpenBao's Kubernetes auth method and create one role per client ServiceAccount (Caissa#105, item C2 of Gardian#12).
# Re-runnable: every step is idempotent and `auth enable` only runs when `kubernetes/` is absent.
#
# Prerequisite (Caissa#104): the chart flag `openbaoKubernetesAuth.enabled=true` has been synced, so the OpenBao pod runs as
# ServiceAccount `openbao` (which holds system:auth-delegator and can call TokenReview). The script refuses to run otherwise.
#
# What it does (root token is read from Secret `openbao` in the OpenBao namespace; it only ever travels on stdin, never in a
# command line, and is never printed):
<<<<<<< HEAD
#   1. writes the policies from deploy/openbao/policies/*.hcl.tmpl (versioned, Caissa#106):
#        provisioner-read     read on ONE exact path, <mount>/data/<org>/synapse-admin-token (no wildcard, list, write, metadata): attached to the roles below
#      Gardian's own policies (`gardian-token-store`, `gardian-read`) are deliberately NOT written here: they already exist on a
#      cluster set up with scripts/setup-gardian-token-store.sh (which knows that cluster's --mount/--org/--prefix; rewriting them with
#      this script's defaults could break Gardian's live token). Apply them with `setup-gardian-token-store.sh --policies-only`.
=======
#   1. writes the policy `provisioner-read`: read on the ONE exact path <mount>/data/<org>/synapse-admin-token (no wildcard, no list,
#      no write, no metadata). That is the only secret the Charradissa provisioner is documented to need (Caissa#107, Charradissa#38).
>>>>>>> origin/main
#   2. enables auth method `kubernetes/` if absent; writes auth/kubernetes/config from INSIDE the pod (in-cluster API host + CA;
#      no reviewer JWT is stored: OpenBao uses its own ServiceAccount token, which is why #104 grants auth-delegator)
#   3. one role per client ServiceAccount, bound to that exact SA name AND namespace, short TTL:
#        charradissa-provisioner (occitan-system) -> policy provisioner-read
#        guilhem (agents)                          -> policy consumer-guilhem-read (Caissa#86); skipped with a warning if that
#                                                     policy does not exist yet (this script will not grant it a wider one)
#   4. self-check as root: `kubernetes/` is listed, config has the host, every role is bound as intended
# It does NOT perform a login: that needs a projected token from a client pod (verified on the cluster, see the runbook).
#
# Usage: scripts/setup-openbao-kubernetes-auth.sh [--dry-run] [--ns occitan-system] [--mount secret] [--org occitan] [--ttl 15m]
#   --dry-run  print the plan and the policy; touch nothing
# Runbook: docs/runbooks/openbao-kubernetes-auth.md
set -euo pipefail

OB_NS=occitan-system; MOUNT=secret; ORG=occitan; TTL=15m; DRY=0
<<<<<<< HEAD
POL_DIR="$(cd "$(dirname "$0")/.." && pwd)/deploy/openbao/policies"
usage() { sed -n '2,26p' "$0"; }
=======
usage() { sed -n '2,22p' "$0"; }
>>>>>>> origin/main
need_val() { [[ $# -ge 2 && -n "$2" ]] || { echo "error: $1 needs a value" >&2; usage; exit 1; }; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --ns) need_val "$@"; OB_NS="$2"; shift 2 ;;
    --mount) need_val "$@"; MOUNT="$2"; shift 2 ;;
    --org) need_val "$@"; ORG="$2"; shift 2 ;;
    --ttl) need_val "$@"; TTL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done
for v in "OB_NS=$OB_NS" "MOUNT=$MOUNT" "ORG=$ORG"; do
  [[ "${v#*=}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || { echo "error: invalid ${v%%=*} value (allowed: letters, digits, _ and -, not starting with - or .)" >&2; exit 1; }
done
# 0 would mean "the system default" (about 32 days) in OpenBao, so it is refused; leading zeros would be read as octal.
[[ "$TTL" =~ ^[1-9][0-9]{0,5}[smh]$ ]] || { echo "error: --ttl must look like 900s, 15m or 1h (positive, no leading zero)" >&2; exit 1; }
case "${TTL: -1}" in s) TTL_SEC="${TTL%?}" ;; m) TTL_SEC=$(( ${TTL%?} * 60 )) ;; h) TTL_SEC=$(( ${TTL%?} * 3600 )) ;; esac
[[ "$TTL_SEC" -le 3600 ]] || { echo "error: --ttl above 1h is refused: these are short-lived logins" >&2; exit 1; }

# role name | service account | namespace | policy | required (1 = fail if the policy is missing, 0 = skip with a warning)
ROLES=(
  "charradissa-provisioner|charradissa-provisioner|occitan-system|provisioner-read|1"
  "guilhem|guilhem|agents|consumer-guilhem-read|0"
)
<<<<<<< HEAD
render() { sed -e "s|__MOUNT__|$MOUNT|g" -e "s|__ORG__|$ORG|g" "$1"; }
POLICY_NAMES="provisioner-read"
for n in $POLICY_NAMES; do [[ -f "$POL_DIR/$n.hcl.tmpl" ]] || { echo "error: missing $POL_DIR/$n.hcl.tmpl" >&2; exit 1; }; done

if [[ "$DRY" -eq 1 ]]; then
  echo "== plan (dry run, nothing is touched): namespace=$OB_NS mount=$MOUNT org=$ORG ttl=$TTL"
  echo "1. bao policy write $POLICY_NAMES   (rendered below)"
  echo "2. bao auth enable kubernetes   (only if absent); bao write auth/kubernetes/config (in-cluster host + CA)"
  for r in "${ROLES[@]}"; do IFS='|' read -r rn sa ns pol req <<<"$r"; echo "3. role $rn: bound to ServiceAccount $ns/$sa, policy $pol, ttl $TTL$([[ $req -eq 0 ]] && echo ' (skipped if the policy is missing)')"; done
  echo "4. self-check as root"; for n in $POLICY_NAMES; do echo; echo "---- $n ----"; render "$POL_DIR/$n.hcl.tmpl"; done
=======
PROV_POLICY="# Read-only access for the Charradissa provisioner (Caissa#105): ONE exact path, no wildcard. No list, no write, no metadata, nothing under
# _gardian/tokens or sys/. Generated by scripts/setup-openbao-kubernetes-auth.sh.
path \"$MOUNT/data/$ORG/synapse-admin-token\" {
  capabilities = [\"read\"]
}"

if [[ "$DRY" -eq 1 ]]; then
  echo "== plan (dry run, nothing is touched): namespace=$OB_NS mount=$MOUNT org=$ORG ttl=$TTL"
  echo "1. bao policy write provisioner-read -   (below)"
  echo "2. bao auth enable kubernetes   (only if absent); bao write auth/kubernetes/config (in-cluster host + CA)"
  for r in "${ROLES[@]}"; do IFS='|' read -r rn sa ns pol req <<<"$r"; echo "3. role $rn: bound to ServiceAccount $ns/$sa, policy $pol, ttl $TTL$([[ $req -eq 0 ]] && echo ' (skipped if the policy is missing)')"; done
  echo "4. self-check as root"; echo; echo "---- provisioner-read ----"; echo "$PROV_POLICY"
>>>>>>> origin/main
  exit 0
fi

OBPOD="$(kubectl get pod -n "$OB_NS" -l app.kubernetes.io/name=openbao -o name | head -1)"
[[ -n "$OBPOD" ]] || { echo "error: no openbao pod found in namespace $OB_NS" >&2; exit 1; }
read -r POD_SA POD_PHASE POD_DEL <<<"$(kubectl get "$OBPOD" -n "$OB_NS" -o jsonpath='{.spec.serviceAccountName} {.status.phase} {.metadata.deletionTimestamp}')"
[[ "${POD_PHASE:-}" == "Running" && -z "${POD_DEL:-}" ]] || { echo "error: the OpenBao pod is not Running (phase '${POD_PHASE:-unknown}') or is terminating; wait for the restart to finish and re-run" >&2; exit 1; }
[[ "$POD_SA" == "openbao" ]] || { echo "error: the OpenBao pod runs as ServiceAccount '${POD_SA:-default}', not 'openbao'. Enable openbaoKubernetesAuth (Caissa#104), let it sync and the pod restart, then re-run." >&2; exit 1; }
ROOT_TOKEN="$(kubectl get secret openbao -n "$OB_NS" -o jsonpath='{.data.token}' | base64 -d)"
[[ -n "$ROOT_TOKEN" ]] || { echo "error: could not read the root token from secret/$OB_NS/openbao" >&2; exit 1; }

# Run a command in the OpenBao pod. The token is the FIRST line of stdin (never argv); further stdin goes to the command.
bao_as() { kubectl exec -i -n "$OB_NS" "$OBPOD" -- sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; '"$*"; }
root() { printf '%s\n' "$ROOT_TOKEN" | bao_as "$@"; }

<<<<<<< HEAD
echo "== policies (from $POL_DIR)"
for n in $POLICY_NAMES; do
  { printf '%s\n' "$ROOT_TOKEN"; render "$POL_DIR/$n.hcl.tmpl"; } | bao_as "bao policy write $n -" >/dev/null
  echo "   written: $n"
done
=======
echo "== policy provisioner-read (read on $MOUNT/data/$ORG/synapse-admin-token only)"
{ printf '%s\n' "$ROOT_TOKEN"; printf '%s\n' "$PROV_POLICY"; } | bao_as 'bao policy write provisioner-read -' >/dev/null
echo "   ok"
>>>>>>> origin/main

echo "== auth method kubernetes/"
al="$(root 'bao auth list -format=json')"
if grep -q '"kubernetes/"' <<<"$al"; then
  echo "   already enabled"
else
  root 'bao auth enable kubernetes' >/dev/null
  echo "   enabled"
fi
# Run inside the pod: KUBERNETES_SERVICE_* and the mounted CA are the in-cluster values. No token_reviewer_jwt: OpenBao falls back
# to its own ServiceAccount token, which holds system:auth-delegator (Caissa#104).
# (an IPv6 service host must be bracketed; issuer validation is disabled explicitly: the issuer differs between distributions)
root 'h="${KUBERNETES_SERVICE_HOST}"; case "$h" in *:*) h="[$h]" ;; esac; bao write auth/kubernetes/config kubernetes_host="https://${h}:${KUBERNETES_SERVICE_PORT}" kubernetes_ca_cert=@/var/run/secrets/kubernetes.io/serviceaccount/ca.crt disable_iss_validation=true' >/dev/null
echo "   config written (in-cluster API host + CA)"

echo "== roles"
made=()
for r in "${ROLES[@]}"; do
  IFS='|' read -r rn sa ns pol req <<<"$r"
  if ! root "bao policy read $pol >/dev/null 2>&1"; then
    if [[ "$req" -eq 1 ]]; then echo "error: policy $pol does not exist; cannot create role $rn" >&2; exit 1; fi
    echo "   warning: policy $pol does not exist yet; role $rn skipped (re-run after creating it, e.g. scripts/setup-openbao-consumer-tokens.sh)" >&2
    continue
  fi
  root "bao write auth/kubernetes/role/$rn bound_service_account_names=$sa bound_service_account_namespaces=$ns token_policies=$pol token_no_default_policy=true token_ttl=$TTL token_max_ttl=$TTL" >/dev/null
  made+=("$r"); echo "   role $rn -> $ns/$sa, policy $pol, ttl $TTL"
done

echo "== self-check (as root)"
bad=0
al="$(root 'bao auth list -format=json' || true)"
grep -q '"kubernetes/"' <<<"$al" && echo "   ok: kubernetes/ is listed" || { echo "error: kubernetes/ is not listed" >&2; bad=1; }
<<<<<<< HEAD
pl="$(root 'bao policy list' 2>/dev/null || true)"
for n in $POLICY_NAMES; do grep -qx "$n" <<<"$pl" && echo "   ok: policy $n is listed" || { echo "error: policy $n is not listed" >&2; bad=1; }; done
=======
>>>>>>> origin/main
host="$(root 'bao read -field=kubernetes_host auth/kubernetes/config' 2>/dev/null || true)"
[[ "$host" == https://* ]] && echo "   ok: auth/kubernetes/config has an in-cluster https host" || { echo "error: auth/kubernetes/config has no https host" >&2; bad=1; }
for r in "${made[@]}"; do
  IFS='|' read -r rn sa ns pol req <<<"$r"
  names="$(root "bao read -field=bound_service_account_names auth/kubernetes/role/$rn" 2>/dev/null || true)"
  nss="$(root "bao read -field=bound_service_account_namespaces auth/kubernetes/role/$rn" 2>/dev/null || true)"
  pols="$(root "bao read -field=token_policies auth/kubernetes/role/$rn" 2>/dev/null || true)"
  ttl="$(root "bao read -field=token_ttl auth/kubernetes/role/$rn" 2>/dev/null || true)"
  mttl="$(root "bao read -field=token_max_ttl auth/kubernetes/role/$rn" 2>/dev/null || true)"
  nodef="$(root "bao read -field=token_no_default_policy auth/kubernetes/role/$rn" 2>/dev/null || true)"
  if [[ "$names" == "[$sa]" && "$nss" == "[$ns]" && "$pols" == "[$pol]" && "$ttl" == "$TTL_SEC" && "$mttl" == "$TTL_SEC" && "$nodef" == "true" ]]; then
    echo "   ok: role $rn is bound to exactly $ns/$sa, policy $pol only (no default policy), ttl and max ttl ${TTL_SEC}s"
  else echo "error: role $rn is not as intended (names=$names namespaces=$nss policies=$pols ttl=$ttl max_ttl=$mttl no_default_policy=$nodef)" >&2; bad=1; fi
done
unset ROOT_TOKEN
[[ "$bad" -eq 0 ]] || exit 1
echo "== done. Not verified here: an actual login from a client pod (see docs/runbooks/openbao-kubernetes-auth.md)."
