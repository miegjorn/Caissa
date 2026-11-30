#!/usr/bin/env bash
# Run ONCE after the first fresh OpenBao deployment (or after a cluster rebuild that
# creates a new PVC). Reads the generated unseal-key and root token from the PVC and
# patches the 'openbao' k8s Secret in both occitan-system and agents namespaces so
# that Gardian (BAO_TOKEN) and Guilhem's initContainer stay in sync.
#
# Usage:
#   scripts/init-openbao.sh
#   scripts/init-openbao.sh --namespace occitan-system --namespace agents
#   scripts/init-openbao.sh --no-agents      # do NOT copy the root token and unseal key into the agents namespace
#
# --no-agents is the target state once the fetch-tokens consumers use their scoped tokens
# (scripts/setup-openbao-consumer-tokens.sh, Caissa#86): the agent pods then never need, and must not hold, the root
# token. Do not use it before that migration, or Guilhem/agent init containers lose their OpenBao token.
set -euo pipefail
# First line of stdin, reading ALL of it. `... | head -1` under `set -o pipefail` can make the PRODUCER die of SIGPIPE (exit 141) when it writes after
# `head` has exited; the substitution then fails and `set -e` aborts the script silently (Caissa#169). This never closes the pipe early.
first_line() { local s; s="$(cat)"; printf '%s' "${s%%$'\n'*}"; }

NAMESPACES=(occitan-system agents)
OB_NS=occitan-system
NO_AGENTS=0

usage() { sed -n '2,14p' "$0"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace|-n) NAMESPACES+=("$2"); shift 2 ;;
    --ob-ns)        OB_NS="$2"; shift 2 ;;
    --no-agents)    NO_AGENTS=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ "$NO_AGENTS" -eq 1 ]]; then
  kept=(); for ns in "${NAMESPACES[@]}"; do [[ "$ns" == agents ]] || kept+=("$ns"); done; NAMESPACES=("${kept[@]}")
  echo "(--no-agents: the root token and unseal key will NOT be copied into the agents namespace)"
fi

OBPOD=$(kubectl get pod -n "$OB_NS" -l app.kubernetes.io/name=openbao -o name | first_line)
[[ -n "$OBPOD" ]] || { echo "error: no openbao pod found in $OB_NS" >&2; exit 1; }

echo "=== reading keys from OpenBao PVC ==="
UNSEAL=$(kubectl exec -n "$OB_NS" "$OBPOD" -- cat /bao/data/.unseal-key 2>/dev/null) \
  || { echo "error: /bao/data/.unseal-key not found — has OpenBao been initialised?" >&2; exit 1; }
TOKEN=$(kubectl exec -n "$OB_NS" "$OBPOD" -- cat /bao/data/.root-token 2>/dev/null) \
  || { echo "error: /bao/data/.root-token not found — has OpenBao been initialised?" >&2; exit 1; }

# Lengths only: never print any part of a secret (logs and terminal scrollback outlive this run).
echo "  unseal-key: read (len=${#UNSEAL})"
echo "  root-token: read (len=${#TOKEN})"

echo "=== patching openbao k8s Secret in namespaces: ${NAMESPACES[*]} ==="
# --server-side: a client-side apply would store the root token and unseal key in the last-applied-configuration annotation
# (`kubectl get secret -o yaml` shows it). Secrets applied client-side before this change keep the OLD annotation: drop it once with
#   kubectl annotate secret openbao -n <ns> kubectl.kubernetes.io/last-applied-configuration-
for ns in "${NAMESPACES[@]}"; do
  kubectl create secret generic openbao -n "$ns" \
    --from-file=token=<(printf '%s' "$TOKEN") \
    --from-file=unseal-key=<(printf '%s' "$UNSEAL") \
    --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f - 2>&1 | tail -1
  echo "  ✓ $ns"
done

echo "=== enabling KV v2 secrets engine at secret/ (no-op if already enabled) ==="
# In file-storage mode, no secrets engines are pre-mounted (unlike dev mode).
# Read token from the secret we just patched.
NEW_TOKEN=$(kubectl get secret openbao -n "$OB_NS" -o jsonpath='{.data.token}' | base64 -d)
# The token goes in on stdin (first line), never in the command line (visible in ps and the API audit).
printf '%s\n' "$NEW_TOKEN" | kubectl exec -i -n "$OB_NS" "$OBPOD" -- sh -c \
  'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; bao secrets enable -path=secret kv-v2 2>&1' \
  | grep -v "path is already in use" | head -1 || true

echo "=== restarting Gardian so it picks up the new BAO_TOKEN ==="
kubectl rollout restart deploy/gardian -n occitan-system 2>&1 | tail -1
echo "=== re-seed application secrets into OpenBao ==="
echo "  Run:"
echo "    echo -n \"\$ANTHROPIC_API_KEY\" | scripts/seed-secret.sh occitan/anthropic"
echo "    echo -n \"\$XAI_API_KEY\"         | scripts/seed-secret.sh occitan/xai"
echo "    echo -n \"\$GITHUB_TOKEN\"       | scripts/seed-secret.sh occitan/github"
echo "    echo -n \"\$GITLAB_TOKEN\"       | scripts/seed-secret.sh occitan/gitlab --restart agents/guilhem"
echo "    echo -n \"\$GHCR_PAT\"           | scripts/seed-secret.sh occitan/ghcr"
echo ""
echo "  Then recreate the ghcr-creds imagePullSecret from OpenBao:"
echo "    scripts/refresh-ghcr-creds.sh"
echo ""
echo "  To rotate the GHCR PAT later:"
echo "    echo -n \"\$NEW_PAT\" | scripts/seed-secret.sh occitan/ghcr"
echo "    scripts/refresh-ghcr-creds.sh"
