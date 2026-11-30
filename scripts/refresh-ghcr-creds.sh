#!/usr/bin/env bash
# Recreate the ghcr-creds imagePullSecret from OpenBao (or env var for cold-start).
#
# Normal use (after seeding occitan/ghcr into OpenBao):
#   scripts/refresh-ghcr-creds.sh
#
# Cold-start / rotation outside OpenBao:
#   read -rs GHCR_PAT; export GHCR_PAT      # not `GHCR_PAT=<token> ...`: that lands in shell history
#   scripts/refresh-ghcr-creds.sh --from-env
#
# Seeding the token into OpenBao first:
#   echo -n "$GHCR_PAT" | scripts/seed-secret.sh occitan/ghcr
#
# Flags:
#   --from-env           read from GHCR_PAT env var instead of OpenBao
#   --username <user>    docker-username for ghcr.io (default: bedardpl)
#   --namespace <ns>     additional namespace (repeatable)
#   --ob-ns <namespace>  namespace OpenBao runs in (default: occitan-system)
# bash only: relies on <(...) so secrets reach kubectl as file descriptors, never as arguments.
set -euo pipefail
# First line of stdin, reading ALL of it. `... | head -1` under `set -o pipefail` can make the PRODUCER die of SIGPIPE (exit 141) when it writes after
# `head` has exited; the substitution then fails and `set -e` aborts the script silently (Caissa#169). This never closes the pipe early.
first_line() { local s; s="$(cat)"; printf '%s' "${s%%$'\n'*}"; }

NAMESPACES=(occitan-system agents)
OB_NS=occitan-system
FROM_ENV=0
DOCKER_USER="${GHCR_USER:-bedardpl}"
MOUNT=secret
FIELD=value

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-env)     FROM_ENV=1;         shift   ;;
    --username)     DOCKER_USER="$2";   shift 2 ;;
    --namespace|-n) NAMESPACES+=("$2"); shift 2 ;;
    --ob-ns)        OB_NS="$2";         shift 2 ;;
    -h|--help)      sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [[ $FROM_ENV -eq 1 ]]; then
  [[ -n "${GHCR_PAT:-}" ]] || { echo "error: GHCR_PAT env var required with --from-env" >&2; exit 1; }
  TOKEN="$GHCR_PAT"
  echo "→ reading GHCR PAT from env (cold-start mode)"
else
  OBPOD="$(kubectl get pod -n "$OB_NS" -l app.kubernetes.io/name=openbao -o name | first_line)"
  [[ -n "$OBPOD" ]] || { echo "error: no openbao pod in $OB_NS — use --from-env for cold-start" >&2; exit 1; }
  ROOT_TOKEN="$(kubectl get secret openbao -n "$OB_NS" -o jsonpath='{.data.token}' | base64 -d)"
  TOKEN="$(printf '%s\n' "$ROOT_TOKEN" | kubectl exec -i -n "$OB_NS" "$OBPOD" -- sh -c \
    'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; bao kv get -field="$1" "$2"' sh "$FIELD" "$MOUNT/occitan/ghcr")"
  [[ -n "$TOKEN" ]] || {
    echo "error: empty value at secret/occitan/ghcr — seed it first:" >&2
    echo "  echo -n \"\$GHCR_PAT\" | scripts/seed-secret.sh occitan/ghcr" >&2
    exit 1
  }
  echo "→ reading GHCR PAT from OpenBao (secret/occitan/ghcr, len=${#TOKEN})"
fi

json_esc() { # escape \ and " ; refuse control characters (they cannot be in a registry user or PAT)
  local v="$1"
  [[ "$v" != *[[:cntrl:]]* ]] || { echo "error: a control character in the registry user or token" >&2; return 1; }
  command -v iconv >/dev/null 2>&1 || { echo "error: iconv is required to validate the registry user and token" >&2; return 1; }
  if ! printf '%s' "$v" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
    echo "error: the registry user or token is not valid UTF-8" >&2; return 1
  fi
  v="${v//\\/\\\\}"; v="${v//\"/\\\"}"
  printf '%s' "$v"
}
dockercfg_json() { # <user> <pat>
  local u p a
  [[ -n "$1" ]] || { echo "error: the registry user (--username / GHCR_USER) is empty" >&2; return 1; }
  u="$(json_esc "$1")" && p="$(json_esc "$2")" || return 1
  a="$(printf '%s:%s' "$1" "$2" | base64 | tr -d '\n')" && [[ -n "$a" ]] || return 1
  printf '{"auths":{"ghcr.io":{"username":"%s","password":"%s","auth":"%s"}}}' "$u" "$p" "$a"
}

for ns in "${NAMESPACES[@]}"; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - 2>/dev/null | grep -v "^$" || true
  # Build the dockerconfigjson in-process and hand it over as a file descriptor: `--docker-password=` would put
  # the PAT in kubectl's command line. Values are JSON-escaped; a failure here is fatal (no empty "auth").
  DOCKERCFG="$(dockercfg_json "$DOCKER_USER" "$TOKEN")" || { echo "error: could not build the dockerconfigjson" >&2; exit 1; }
  kubectl create secret generic ghcr-creds \
    --namespace "$ns" \
    --type=kubernetes.io/dockerconfigjson \
    --from-file=.dockerconfigjson=<(printf '%s' "$DOCKERCFG") \
    --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts --field-manager=caissa-refresh-ghcr -f -   # not client-side: it would copy the PAT into last-applied-configuration
  echo "✓ ghcr-creds updated in $ns"
done

echo ""
echo "Pods in ImagePullBackoff will retry automatically within ~5 min."
echo "To force immediate retry after a long outage:"
echo "  kubectl delete pods -n occitan-system -l app.kubernetes.io/part-of=occitan"
echo "  kubectl rollout restart deployment/guilhem -n agents"
