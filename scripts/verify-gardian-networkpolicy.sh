#!/usr/bin/env bash
# Empirically verify the Gardian NetworkPolicy (gardian.networkPolicy.enabled) on a LIVE cluster.
# NetworkPolicy is silently ignored by a CNI that does not enforce it (kind's default may or may not),
# so this first proves enforcement with a canary in a throwaway namespace and only then tests Gardian:
#
#   canary    : server + client in a throwaway namespace under a deny-all policy; the client MUST be blocked.
#               If it is not, the CNI does not enforce NetworkPolicy and the Gardian results would be meaningless:
#               the script stops with exit 2.
#   gardian   : short-lived busybox pods call GET /health on gardian:7400 from each position.
#                 agents/ labelled like the Guilhem pod ............ ALLOWED  (the SRE watchdog)
#                 occitan-system/ labelled like the minter ......... ALLOWED
#                 agents/ any other label (stand-in for agent pods)  BLOCKED
#                 other namespace/ labelled like the Guilhem pod ... BLOCKED  (the namespace must match too)
#
# Test pods carry a failing readinessProbe so they never become Service endpoints (the stand-in for Guilhem
# shares its label with the real guilhem Service). Everything it creates is removed on exit.
#
# Usage: scripts/verify-gardian-networkpolicy.sh [--dry-run] [--image busybox:1.36] [--gardian-ns occitan-system]
# Exit: 0 all expectations met, 1 a Gardian expectation failed, 2 CNI does not enforce / setup error.
# Runbook: docs/runbooks/gardian-network-policy.md
set -uo pipefail

IMAGE=busybox:1.36; GNS=occitan-system; DRY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --image) IMAGE="$2"; shift 2 ;;
    --gardian-ns) GNS="$2"; shift 2 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
URL="http://gardian.${GNS}.svc.cluster.local:7400/health"
TNS="netpol-verify-$$"
LABEL_GUILHEM="app.kubernetes.io/name: guilhem"
LABEL_MINTER="app.kubernetes.io/name: farga-token-minter"
LABEL_OTHER="netpol-verify: stand-in-agent"

if [[ "$DRY" -eq 1 ]]; then
  cat <<PLAN
== plan (dry run, nothing is touched) ==
context : $(kubectl config current-context 2>/dev/null || echo '<kubectl not configured>')
image   : $IMAGE     target: $URL
1. create namespace $TNS (removed on exit)
2. canary in $TNS: server + client under deny-all ingress; client MUST be blocked (else exit 2)
3. from agents/           labelled "$LABEL_GUILHEM"  -> expect ALLOWED
4. from $GNS/ labelled "$LABEL_MINTER" -> expect ALLOWED
5. from agents/           labelled "$LABEL_OTHER" -> expect BLOCKED
6. from $TNS/ labelled "$LABEL_GUILHEM"  -> expect BLOCKED
PLAN
  exit 0
fi

command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 2; }
kubectl get svc gardian -n "$GNS" >/dev/null 2>&1 || { echo "service gardian not found in $GNS" >&2; exit 2; }
kubectl get networkpolicy gardian-ingress -n "$GNS" >/dev/null 2>&1 \
  || { echo "NetworkPolicy gardian-ingress not found in $GNS: enable gardian.networkPolicy.enabled and sync first" >&2; exit 2; }

CREATED=()   # "ns/pod" entries to clean up
cleanup() {
  for e in "${CREATED[@]:-}"; do [[ -n "$e" ]] && kubectl delete pod "${e#*/}" -n "${e%%/*}" --ignore-not-found --wait=false >/dev/null 2>&1; done
  kubectl delete namespace "$TNS" --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT

pod_yaml() { # <name> <ns> <label line> <shell command>
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $2, labels: {$3}}
spec:
  restartPolicy: Never
  containers:
    - name: c
      image: $IMAGE
      command: ["sh", "-c", "$4"]
      readinessProbe: {exec: {command: ["false"]}}
YAML
}

# run_probe <name> <ns> <label line>  -> prints ALLOWED | BLOCKED | ERROR
run_probe() {
  local name="$1" ns="$2" label="$3" out rc
  pod_yaml "$name" "$ns" "$label" "wget -T 5 -q -O /dev/null $URL >/dev/null 2>&1; echo RC=\$?; exit 0" | kubectl apply -f - >/dev/null 2>&1 \
    || { echo ERROR; return; }
  CREATED+=("$ns/$name")
  kubectl wait pod "$name" -n "$ns" --for=jsonpath='{.status.phase}'=Succeeded --timeout=90s >/dev/null 2>&1
  out="$(kubectl logs "$name" -n "$ns" 2>/dev/null | grep -o 'RC=[0-9]*' | tail -1)"
  case "$out" in "RC=0") echo ALLOWED ;; RC=*) echo BLOCKED ;; *) echo ERROR ;; esac
}

kubectl create namespace "$TNS" >/dev/null 2>&1 || { echo "cannot create namespace $TNS" >&2; exit 2; }

# ---- canary: does this CNI enforce NetworkPolicy at all? ----
echo "== canary: deny-all ingress in throwaway namespace $TNS"
kubectl apply -f - >/dev/null 2>&1 <<YAML || { echo "cannot create canary policy" >&2; exit 2; }
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny-all, namespace: $TNS}
spec: {podSelector: {}, policyTypes: [Ingress]}
YAML
pod_yaml canary-server "$TNS" "role: canary-server" "httpd -f -p 8080" | sed 's/failing//' | kubectl apply -f - >/dev/null 2>&1
CREATED+=("$TNS/canary-server")
kubectl wait pod canary-server -n "$TNS" --for=jsonpath='{.status.phase}'=Running --timeout=90s >/dev/null 2>&1
SERVER_IP="$(kubectl get pod canary-server -n "$TNS" -o jsonpath='{.status.podIP}' 2>/dev/null)"
[[ -n "$SERVER_IP" ]] || { echo "canary server did not start (image pull?). Use --image" >&2; exit 2; }
pod_yaml canary-client "$TNS" "role: canary-client" "wget -T 5 -q -O /dev/null http://$SERVER_IP:8080/ >/dev/null 2>&1; echo RC=\$?; exit 0" | kubectl apply -f - >/dev/null 2>&1
CREATED+=("$TNS/canary-client")
kubectl wait pod canary-client -n "$TNS" --for=jsonpath='{.status.phase}'=Succeeded --timeout=90s >/dev/null 2>&1
CANARY="$(kubectl logs canary-client -n "$TNS" 2>/dev/null | grep -o 'RC=[0-9]*' | tail -1)"
case "$CANARY" in
  RC=0) echo "FAIL (exit 2): the canary was NOT blocked. This CNI does not enforce NetworkPolicy; use one that does (e.g. Calico) before trusting any result." >&2; exit 2 ;;
  RC=*) echo "ok: the CNI enforces NetworkPolicy (canary blocked)" ;;
  *)    echo "canary produced no result (image pull or scheduling problem); cannot conclude" >&2; exit 2 ;;
esac

# ---- Gardian ----
fail=0
check() { # <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then printf 'ok:   %-62s %s\n' "$1" "$3"; else printf 'FAIL: %-62s expected %s, got %s\n' "$1" "$2" "$3" >&2; fail=1; fi
}
echo "== gardian: $URL"
check "agents/ labelled like the Guilhem pod (SRE watchdog)"  ALLOWED "$(run_probe vp-guilhem agents "$LABEL_GUILHEM")"
check "$GNS/ labelled like the Farga minter"                   ALLOWED "$(run_probe vp-minter "$GNS" "$LABEL_MINTER")"
check "agents/ any other pod (stand-in for agent pods)"        BLOCKED "$(run_probe vp-agent agents "$LABEL_OTHER")"
check "other namespace, labelled like the Guilhem pod"         BLOCKED "$(run_probe vp-otherns "$TNS" "$LABEL_GUILHEM")"

[[ "$fail" -eq 0 ]] && echo "gardian networkpolicy: all expectations met" || { echo "gardian networkpolicy: FAILED" >&2; exit 1; }
