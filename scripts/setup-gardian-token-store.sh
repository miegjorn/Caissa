#!/usr/bin/env bash
# Create the scoped OpenBao token Gardian uses instead of the root token, and store it as the k8s
# Secret `gardian-bao-token` (key `token`) that the chart reads when gardian.tokenStore.enabled=true.
#
# What it does (root token is read from the `openbao` Secret, like seed-secret.sh; no token ever goes
# on a command line, only on stdin):
#   1. writes two policies from deploy/openbao/policies/*.hcl.tmpl:
#        gardian-token-store  create/read/update on <mount>/data/<prefix>/*, read/list/delete on the metadata path
#                             (the token store; NO delete on the data path, Gardian#35)
#        gardian-read         read/list under <mount>/*/<org>/*                      (secrets Gardian resolves)
#   2. creates an ORPHAN, PERIODIC token with exactly those policies (+ `default`, which allows renew-self)
#   3. proves it works and is scoped: store write/read/hard-delete OK; sys/policy and data-path delete are denied
#   4. applies the Secret gardian-bao-token in occitan-system
#
# Re-running creates a NEW token and updates the Secret (rotation). It prints the new token's accessor so
# you can revoke the old one:  bao token revoke -accessor <old accessor>
#
# Usage:
#   scripts/setup-gardian-token-store.sh [--dry-run] [--restart] [--mount secret] [--org occitan]
#                                        [--prefix _gardian/tokens] [--period 768h] [--ns occitan-system]
#   --dry-run   print the plan and the rendered policies; touch nothing
#   --policies-only  only (re)write the two policies, then stop: no new token, no Secret, no restart. Use it to apply
#               a corrected policy to a cluster that already ran this script; policies are by name, so the existing
#               token picks the change up immediately.
#   --restart   restart deploy/gardian afterwards (it reads the Secret at start)
# Runbook: docs/runbooks/gardian-token-store.md
set -euo pipefail
# First line of stdin, reading ALL of it. `... | head -1` under `set -o pipefail` can make the PRODUCER die of SIGPIPE (exit 141) when it writes after
# `head` has exited; the substitution then fails and `set -e` aborts the script silently (Caissa#169). This never closes the pipe early.
first_line() { local s; s="$(cat)"; printf '%s' "${s%%$'\n'*}"; }

MOUNT=secret; ORG=occitan; PREFIX=_gardian/tokens; PERIOD=768h; OB_NS=occitan-system
DRY=0; RESTART=0; POLICIES_ONLY=0
HERE="$(cd "$(dirname "$0")/.." && pwd)"
POL_DIR="$HERE/deploy/openbao/policies"

usage() { sed -n '2,28p' "$0"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --restart) RESTART=1; shift ;;
    --policies-only) POLICIES_ONLY=1; shift ;;
    --mount)   MOUNT="$2"; shift 2 ;;
    --org)     ORG="$2"; shift 2 ;;
    --prefix)  PREFIX="$2"; shift 2 ;;
    --period)  PERIOD="$2"; shift 2 ;;
    --ns)      OB_NS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done
PREFIX="${PREFIX#/}"; PREFIX="${PREFIX%/}"

render() { sed -e "s|__MOUNT__|$MOUNT|g" -e "s|__PREFIX__|$PREFIX|g" -e "s|__ORG__|$ORG|g" "$1"; }
STORE_POLICY="$(render "$POL_DIR/gardian-token-store.hcl.tmpl")"
READ_POLICY="$(render "$POL_DIR/gardian-read.hcl.tmpl")"

if [[ "$DRY" -eq 1 ]]; then
  echo "== plan (dry run, nothing is touched) =="
  echo "namespace=$OB_NS mount=$MOUNT org=$ORG prefix=$PREFIX period=$PERIOD"
  echo "1. bao policy write gardian-token-store -   (rendered below)"
  echo "2. bao policy write gardian-read -          (rendered below)"
  echo "3. bao token create -orphan -period=$PERIOD -policy=gardian-token-store -policy=gardian-read"
  echo "4. self-check: write/read/delete a probe under $MOUNT/*/$PREFIX/; sys/policy must be denied"
  echo "5. kubectl apply Secret gardian-bao-token (key token) in $OB_NS"
  echo; echo "---- gardian-token-store ----"; echo "$STORE_POLICY"
  echo; echo "---- gardian-read ----"; echo "$READ_POLICY"
  exit 0
fi

OBPOD="$(kubectl get pod -n "$OB_NS" -l app.kubernetes.io/name=openbao -o name | first_line)"
[[ -n "$OBPOD" ]] || { echo "error: no openbao pod found in namespace $OB_NS" >&2; exit 1; }
ROOT_TOKEN="$(kubectl get secret openbao -n "$OB_NS" -o jsonpath='{.data.token}' | base64 -d)"
[[ -n "$ROOT_TOKEN" ]] || { echo "error: could not read the root token from secret/$OB_NS/openbao" >&2; exit 1; }

# Run a command inside the OpenBao pod. The token is the FIRST line of stdin (never argv, so it is not
# visible in `ps`); any further stdin is passed on to the command.
bao_as() { # <shell command using bao>
  kubectl exec -i -n "$OB_NS" "$OBPOD" -- sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; '"$*"
}

echo "== writing policies"
{ printf '%s\n' "$ROOT_TOKEN"; printf '%s\n' "$STORE_POLICY"; } | bao_as 'bao policy write gardian-token-store -' >/dev/null
{ printf '%s\n' "$ROOT_TOKEN"; printf '%s\n' "$READ_POLICY"; }  | bao_as 'bao policy write gardian-read -' >/dev/null
echo "   ok: gardian-token-store, gardian-read"
if [[ "$POLICIES_ONLY" -eq 1 ]]; then
  echo "== done (--policies-only): the existing token uses the updated policies immediately; no token, Secret or restart changed."
  exit 0
fi

echo "== creating the scoped token (orphan, periodic $PERIOD)"
NEW_JSON="$(printf '%s\n' "$ROOT_TOKEN" | bao_as \
  "bao token create -orphan -period=$PERIOD -policy=gardian-token-store -policy=gardian-read -display-name=gardian -format=json")"
NEW_TOKEN="$(printf '%s' "$NEW_JSON" | sed -n 's/.*"client_token": *"\([^"]*\)".*/\1/p' | first_line)"
ACCESSOR="$(printf '%s' "$NEW_JSON" | sed -n 's/.*"accessor": *"\([^"]*\)".*/\1/p' | first_line)"
unset NEW_JSON
[[ -n "$NEW_TOKEN" ]] || { echo "error: could not parse the new token" >&2; exit 1; }

echo "== self-check with the NEW token"
# Raw KV v2 API paths (not `bao kv`, whose mount-version pre-flight needs extra sys/ access).
PROBE="$PREFIX/by-id/_setup-check-$$"
# The probe is written and read through the data path, a data-path delete is attempted and MUST be refused
# (the store only hard-deletes through the metadata path; granting delete on the data path was too wide),
# then the probe is removed through the metadata path.
{ printf '%s\n' "$NEW_TOKEN"; printf '{"data":{"ok":"1"}}'; } | bao_as \
  "bao write $MOUNT/data/$PROBE - >/dev/null && bao read $MOUNT/data/$PROBE >/dev/null" \
  || { echo "error: the new token cannot write/read under $MOUNT/*/$PREFIX/" >&2; exit 1; }
if printf '%s\n' "$NEW_TOKEN" | bao_as "bao delete $MOUNT/data/$PROBE >/dev/null 2>&1"; then
  printf '%s\n' "$NEW_TOKEN" | bao_as "bao delete $MOUNT/metadata/$PROBE >/dev/null 2>&1" || true
  echo "error: the new token can DELETE on the data path; the policy is too wide (Gardian#35: create/read/update only)" >&2; exit 1
fi
printf '%s\n' "$NEW_TOKEN" | bao_as "bao delete $MOUNT/metadata/$PROBE >/dev/null" \
  || { echo "error: the new token cannot hard-delete via $MOUNT/metadata/$PREFIX/ (needed by revocation)" >&2; exit 1; }
echo "   ok: token store write/read, hard-delete via metadata; data-path delete denied"
if printf '%s\n' "$NEW_TOKEN" | bao_as 'bao policy list >/dev/null 2>&1'; then
  echo "error: the new token can list policies (sys/policy); it is NOT scoped as intended" >&2; exit 1
fi
echo "   ok: sys/policy is denied"

echo "== applying Secret gardian-bao-token in $OB_NS"
printf '%s' "$NEW_TOKEN" | kubectl create secret generic gardian-bao-token -n "$OB_NS" \
  --from-file=token=/dev/stdin --dry-run=client -o yaml | kubectl apply -f - >/dev/null
unset NEW_TOKEN ROOT_TOKEN
echo "   ok. accessor of the new token: $ACCESSOR   (revoke the previous one with: bao token revoke -accessor <old>)"

if [[ "$RESTART" -eq 1 ]]; then
  kubectl rollout restart -n "$OB_NS" deploy/gardian >/dev/null && echo "== restarted deploy/gardian"
else
  echo "== done. Gardian reads the Secret at start: restart it (or pass --restart) after enabling gardian.tokenStore."
fi
