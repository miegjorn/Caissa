#!/usr/bin/env bash
# Put (or rotate) a secret value in OpenBao, then optionally restart the consumers
# that read it (their initContainers re-pull on the next pod start).
#
# The value is read from STDIN so it never lands in argv, shell history, or `ps`.
#
# WARNING: without --field this uses `bao kv put`, which REPLACES every field of the secret (a new version holding only `value`).
# With --field <name> it uses `bao kv patch`: only that field is added or updated and the others are kept. Use --field whenever the
# secret may hold other fields (e.g. `anthropic` with both `value` and `oauth-token`).
#
# Usage:
#   echo -n "<value>" | scripts/seed-secret.sh <path> [--restart <ns>/<deployment>]...
#
# Examples:
#   echo -n "$GITHUB_TOKEN"             | scripts/seed-secret.sh occitan/github
#   echo -n "$GITLAN_PAT_CLASSIC_TOKEN" | scripts/seed-secret.sh occitan/gitlab --restart agents/guilhem
#   echo -n "$ANTHROPIC_API_KEY"        | scripts/seed-secret.sh occitan/anthropic
#   echo -n "$XAI_API_KEY"              | scripts/seed-secret.sh occitan/xai
#
# Flags:
#   --restart <ns>/<deployment>   restart a deployment after seeding (repeatable)
#   --mount <mount>               KV v2 mount (default: secret)
#   --field <field>               add/update ONLY this field, keeping the others (kv patch). The secret must already exist
#                                 unless --create is given. Without --field: replace the whole secret with {value: ...} (kv put)
#   --create                      with --field: create the secret (kv put) if it does not exist yet
#   --replace                     with --field: replace the whole secret with just that field (kv put), explicitly
#   --ns <namespace>              namespace OpenBao runs in (default: occitan-system)
set -euo pipefail

MOUNT=secret
FIELD=value
FIELD_SET=0
CREATE=0
REPLACE=0
OB_NS=occitan-system
SECRET_PATH=""
RESTARTS=()
HAVE_RESTARTS=0

usage() { sed -n '2,27p' "$0"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --restart) RESTARTS+=("$2"); shift 2 ;;
    --mount)   MOUNT="$2";       shift 2 ;;
    --field)   FIELD="$2"; FIELD_SET=1; shift 2 ;;
    --create)  CREATE=1;         shift ;;
    --replace) REPLACE=1;        shift ;;
    --ns)      OB_NS="$2";       shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*)        echo "unknown flag: $1" >&2; usage; exit 1 ;;
    *)         SECRET_PATH="$1"; shift ;;
  esac
done

for v in "MOUNT=$MOUNT" "FIELD=$FIELD" "OB_NS=$OB_NS"; do
  [[ "${v#*=}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "error: invalid ${v%%=*} value (allowed: letters, digits, . _ -)" >&2; exit 1; }
done
[[ "$SECRET_PATH" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || [[ -z "$SECRET_PATH" ]] || { echo "error: invalid secret path" >&2; exit 1; }
if [[ "$FIELD_SET" -eq 0 && ( "$CREATE" -eq 1 || "$REPLACE" -eq 1 ) ]]; then echo "error: --create/--replace only apply together with --field" >&2; exit 1; fi
if [[ "$CREATE" -eq 1 && "$REPLACE" -eq 1 ]]; then echo "error: --create and --replace are mutually exclusive" >&2; exit 1; fi
# put = replace everything; patch = keep the other fields
MODE=put; [[ "$FIELD_SET" -eq 1 && "$REPLACE" -eq 0 ]] && MODE=patch

[[ -n "$SECRET_PATH" ]] || { echo "error: secret path required (e.g. occitan/gitlab)" >&2; usage; exit 1; }
if [[ -t 0 ]]; then
  echo "error: pipe the value on stdin, e.g.: echo -n \"\$TOKEN\" | $0 $SECRET_PATH" >&2
  exit 1
fi
VALUE="$(cat)"
[[ -n "$VALUE" ]] || { echo "error: empty value on stdin" >&2; exit 1; }

OBPOD="$(kubectl get pod -n "$OB_NS" -l app.kubernetes.io/name=openbao -o name | head -1)"
[[ -n "$OBPOD" ]] || { echo "error: no openbao pod found in namespace $OB_NS" >&2; exit 1; }

# Resolve the root token: prefer the k8s secret (file-storage mode), fall back to
# BAO_DEV_ROOT_TOKEN_ID env (dev mode — only set inside the pod in dev mode).
ROOT_TOKEN="$(kubectl get secret openbao -n "$OB_NS" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)"
[[ -n "$ROOT_TOKEN" ]] || { echo "error: could not read openbao token from secret/$OB_NS/openbao" >&2; exit 1; }

# stdin: first line is the OpenBao token (read by the remote shell, so it never appears in a command line),
# the rest is the value (`=-` reads it from stdin). Mode, path and field are positional parameters, never interpolated.
# patch: keep the other fields; if the secret does not exist, fail clearly unless --create.
REMOTE='IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200
case "$3" in
  put) bao kv put "$1" "$2"=- ;;
  patch)
    if bao kv get "$1" >/dev/null 2>&1; then bao kv patch "$1" "$2"=-
    elif [ "$4" = 1 ]; then bao kv put "$1" "$2"=-
    else echo "error: $1 does not exist yet; use --create to create it with just this field" >&2; exit 3; fi ;;
esac'
{ printf '%s\n' "$ROOT_TOKEN"; printf '%s' "$VALUE"; } | kubectl exec -i -n "$OB_NS" "$OBPOD" -- sh -c "$REMOTE" sh "$MOUNT/$SECRET_PATH" "$FIELD" "$MODE" "$CREATE" >/dev/null

# Length only: never print any part of the value.
echo "✓ seeded $MOUNT/$SECRET_PATH field $FIELD via kv $MODE (len=${#VALUE})"

if [[ ${#RESTARTS[@]} -gt 0 ]]; then
  for r in "${RESTARTS[@]}"; do
    ns="${r%%/*}"; dep="${r#*/}"
    kubectl rollout restart -n "$ns" "deployment/$dep" >/dev/null
    echo "✓ restarted deployment $ns/$dep (initContainer re-pulls the secret)"
  done
fi
