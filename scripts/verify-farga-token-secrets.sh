#!/usr/bin/env bash
# READ-ONLY check of what the Farga write-token minter wrote (docs/proposals/farga-write-token.md).
# For each consumer namespace it inspects the Secret `farga-write-token` and reports ONLY: whether it exists, its key
# names, whether `token` is non-empty and how long it is, whether `previous` is present, and whether every namespace
# holds the SAME token, and which pods that use the Secret started BEFORE it was last written (they read it at start, so
# they need a restart; a warning, or a failure with --strict). It never prints a value, a hash or any part of one (Caissa#90), and it changes nothing.
#
# Usage: scripts/verify-farga-token-secrets.sh [--namespaces "agents occitan-system nervi"] [--job-ns occitan-system]
#                                              [--min-len 32] [--strict] [--dry-run]
# Exit: 0 everything as expected, 1 a check failed, 2 cannot run (no kubectl/cluster).
set -uo pipefail
NAMESPACES="agents occitan-system nervi"; JOB_NS=occitan-system; MIN_LEN=32; DRY=0; STRICT=0; SECRET=farga-write-token
while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespaces) NAMESPACES="$2"; shift 2 ;;
    --job-ns) JOB_NS="$2"; shift 2 ;;
    --min-len) MIN_LEN="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --strict) STRICT=1; shift ;;   # a stale pod becomes a failure (exit 1) instead of a warning
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
if [[ "$DRY" -eq 1 ]]; then
  echo "plan (read-only): kubectl get secret $SECRET in: $NAMESPACES; kubectl get cronjob/jobs in $JOB_NS. Prints key names and lengths only."; exit 0
fi
command -v kubectl >/dev/null && command -v python3 >/dev/null || { echo "kubectl and python3 are required" >&2; exit 2; }
kubectl version --request-timeout=10s >/dev/null 2>&1 || { echo "cannot reach the cluster (kubectl)" >&2; exit 2; }

fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
pod_report=""; total_stale=0   # accumulated per namespace, printed after the Secret section
fp_list=""   # in-memory only: per-namespace digests, compared and never printed

# Summarise a Secret JSON from stdin WITHOUT emitting any value: prints "keys=<k,k> token_len=<n> previous=<yes|no> owner=<label>"
summarize='
import sys, json, base64, hashlib
d = json.load(sys.stdin)
data = d.get("data") or {}
tok = base64.b64decode(data["token"]).decode("utf-8", "replace").strip() if "token" in data else ""
owner = ((d.get("metadata") or {}).get("labels") or {}).get("app.kubernetes.io/managed-by", "-")
print("keys=%s token_len=%d previous=%s owner=%s" % (",".join(sorted(data)), len(tok), "yes" if "previous" in data and base64.b64decode(data["previous"]).strip() else "no", owner))
print("DIGEST:" + (hashlib.sha256(tok.encode()).hexdigest() if tok else ""))
# when the Secret was last WRITTEN: the newest managedFields entry, else its creation time (never a value)
md = d.get("metadata") or {}
times = [f.get("time") for f in (md.get("managedFields") or []) if f.get("time")] or [md.get("creationTimestamp", "")]
print("TIME:" + max(times))
'

# Pods read secretKeyRef env at START: any pod that references the Secret and started before it was last written
# still runs without (or with the previous) token and must be restarted. Prints names and timestamps only.
pods_py='
import sys, json, os
from datetime import datetime
def t(x): return datetime.fromisoformat(x.replace("Z", "+00:00"))
sec = t(os.environ["SECRET_TIME"]); name = os.environ["SECRET_NAME"]
stale = fresh = 0
for p in json.load(sys.stdin).get("items", []):
    if (p.get("status") or {}).get("phase") not in ("Running", "Pending"): continue
    spec = p.get("spec") or {}
    uses = any(((e.get("valueFrom") or {}).get("secretKeyRef") or {}).get("name") == name
               for c in (spec.get("containers") or []) + (spec.get("initContainers") or []) for e in (c.get("env") or []))
    if not uses: continue
    started = (p.get("status") or {}).get("startTime") or p["metadata"].get("creationTimestamp", "")
    pn = p["metadata"]["name"]
    if started and t(started) < sec:
        stale += 1; print("STALE %s  started=%s  secret_written=%s" % (pn, started, os.environ["SECRET_TIME"]))
    else:
        fresh += 1; print("fresh %s  started=%s" % (pn, started))
print("SUMMARY stale=%d fresh=%d" % (stale, fresh))
'
echo "== Secrets $SECRET"
for ns in $NAMESPACES; do
  if ! json="$(kubectl get secret "$SECRET" -n "$ns" -o json 2>/dev/null)"; then bad "$ns: Secret $SECRET not found"; continue; fi
  res="$(printf '%s' "$json" | python3 -I -c "$summarize" 2>/dev/null)"; unset json
  out="$(sed -n 1p <<<"$res")"; dg="$(sed -n 's/^DIGEST://p' <<<"$res")"; stime="$(sed -n 's/^TIME://p' <<<"$res")"; unset res
  pres="$(kubectl get pods -n "$ns" -o json 2>/dev/null | SECRET_TIME="$stime" SECRET_NAME="$SECRET" python3 -I -c "$pods_py" 2>/dev/null)" || pres=""
  if [[ -n "$pres" ]]; then
    pod_report+="$(grep -v '^SUMMARY' <<<"$pres" | sed "s|^|     $ns: |")"$'\n'
    pn_stale="$(sed -n 's/^SUMMARY stale=\([0-9]*\).*/\1/p' <<<"$pres")"; total_stale=$(( total_stale + ${pn_stale:-0} ))
  else pod_report+="     $ns: (could not list pods)"$'\n'; fi
  echo "     $ns: $out"
  len="$(sed -n 's/.*token_len=\([0-9]*\).*/\1/p' <<<"$out")"
  [[ "$out" == keys=*token* ]] || bad "$ns: no 'token' key"
  [[ "${len:-0}" -ge "$MIN_LEN" ]] && ok "$ns: token is non-empty and at least $MIN_LEN characters" || bad "$ns: token is empty or shorter than $MIN_LEN characters (len=${len:-0})"
  [[ "$out" == *owner=caissa-mint-token* ]] && ok "$ns: written by the minter" || bad "$ns: not labelled app.kubernetes.io/managed-by=caissa-mint-token (not written by the minter?)"
  fp_list+="$dg "
done
distinct="$(printf '%s\n' $fp_list | sort -u | grep -c . || true)"
[[ "$distinct" -le 1 && -n "${fp_list// /}" ]] && ok "every namespace holds the SAME token" || bad "namespaces hold different tokens (distinct=$distinct)"
unset fp_list

echo "== Pods that read $SECRET (started before the Secret was last written => need a restart)"
printf '%s' "$pod_report"
if [[ "$total_stale" -eq 0 ]]; then ok "no pod that uses the Secret started before it was written"
else echo "WARN: $total_stale pod(s) started before the Secret was last written and run without the current token: restart them (kubectl rollout restart), then re-run this check" >&2; [[ "$STRICT" -eq 1 ]] && fail=1; fi

echo "== Minter jobs in $JOB_NS"
kubectl get cronjob farga-token-minter -n "$JOB_NS" >/dev/null 2>&1 && ok "CronJob farga-token-minter exists" || bad "CronJob farga-token-minter not found in $JOB_NS"
jobs="$(kubectl get jobs -n "$JOB_NS" -o jsonpath='{range .items[*]}{.metadata.name}{" succeeded="}{.status.succeeded}{" failed="}{.status.failed}{"\n"}{end}' 2>/dev/null | grep -i 'mint' || true)"
[[ -n "$jobs" ]] && sed 's/^/     /' <<<"$jobs" || echo "     (no minter Jobs found)"
grep -q 'succeeded=1' <<<"$jobs" && ok "at least one minter Job succeeded" || bad "no successful minter Job"
last="$(kubectl get jobs -n "$JOB_NS" --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | grep -i mint | tail -1)"
if [[ -n "$last" ]]; then
  echo "== last minter Job log, outcome lines only ($last)"
  kubectl logs -n "$JOB_NS" "$last" 2>/dev/null | grep -E '^\[mint-token\] Secret ' | sed 's/^/     /' || true
fi

[[ "$fail" -eq 0 ]] && echo "farga token secrets: all checks passed" || { echo "farga token secrets: FAILED" >&2; exit 1; }
