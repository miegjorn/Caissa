#!/usr/bin/env bash
# Replace the OpenBao ROOT token used by the `fetch-tokens` initContainers with scoped, read-only tokens (Caissa#86).
#
# Four consumer groups, each with its own policy listing EXACT secret paths (no wildcard over the mount, no list, no write,
# nothing under _gardian/tokens, nothing under sys/):
#   guilhem  (ns agents)         gitlab, synapse-admin-token, github-app-{id,installation-id,private-key}, matrix/guilhem-password
#   agents   (ns agents)         gitlab, github-app-{id,installation-id,private-key}, matrix/<component>-password   [component agent Deployments]
#   agent-<component> (ns agents) gitlab, github-app-*, and ONLY matrix/<component>-password   [one token per component agent; created with
#                                --per-component or --only agent-<component>; replaces the shared `agents` token for the Deployments]
#   jobs     (ns agents)         gitlab, github-app-{id,installation-id,private-key}                              [dispatched Jobs, issue-sync/ingest CronJobs]
#   minter   (ns occitan-system) gardian-root-token, gardian-api-key                                                 [Farga write-token minter]
# For each group it writes the policy, creates an ORPHAN PERIODIC token with ONLY that policy (`-no-default-policy`; renew-self is
# granted explicitly), proves the scoping as root, and applies the k8s Secret the charts read (`openbao-token-<group>`, key `token`,
# plus `accessor`). A token that fails the proof is revoked. A re-run revokes the previous token recorded in the Secret.
# The root token is read from Secret `openbao` in the OpenBao namespace (occitan-system).
#
# Proof, per token, without printing or reading any secret value:
#   - as root, `bao token capabilities -accessor <accessor> <path>` shows `read` on every allowed path and `deny` on: the token
#     store, an unrelated secret, sys/policy, the mount root listing, and every path of the OTHER groups (an empty answer fails);
#   - the SAME command the init containers run (`bao kv get -field=value <path>`) is run against one allowed path with its output
#     discarded: a permission error fails the script (a not-yet-seeded path is reported as inconclusive, not as a pass).
# Tokens only travel on stdin (first line); nothing secret is in a command line, and no secret is printed.
#
# Usage: scripts/setup-openbao-consumer-tokens.sh [--dry-run] [--per-component] [--only guilhem|agents|jobs|minter|agent-<component>] [--mount secret] [--org occitan]
#        [--period 768h] [--ns-openbao occitan-system] [--components "gardian fondament ..."]
#   --dry-run  print the plan and the generated policies; touch nothing
# Runbook: docs/runbooks/openbao-consumer-tokens.md
set -euo pipefail
# First line of stdin, reading ALL of it. `... | head -1` under `set -o pipefail` can make the PRODUCER die of SIGPIPE (exit 141) when it writes after
# `head` has exited; the substitution then fails and `set -e` aborts the script silently (Caissa#169). This never closes the pipe early.
first_line() { local s; s="$(cat)"; printf '%s' "${s%%$'\n'*}"; }

MOUNT=secret; ORG=occitan; PERIOD=768h; OB_NS=occitan-system; ONLY=""; DRY=0; PER_COMPONENT=0
COMPONENTS="gardian fondament farga amassada cor caissa charradissa nervi"
usage() { sed -n '2,27p' "$0"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --per-component) PER_COMPONENT=1; shift ;;
    --only) ONLY="$2"; shift 2 ;;
    --mount) MOUNT="$2"; shift 2 ;;
    --org) ORG="$2"; shift 2 ;;
    --period) PERIOD="$2"; shift 2 ;;
    --ns-openbao) OB_NS="$2"; shift 2 ;;
    --components) COMPONENTS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done
# Values reach `sh -c` and the generated HCL: allow only plain identifiers.
for v in "MOUNT=$MOUNT" "ORG=$ORG" "PERIOD=$PERIOD" "OB_NS=$OB_NS"; do
  [[ "${v#*=}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "error: invalid ${v%%=*} value (allowed: A-Za-z0-9._-)" >&2; exit 1; }
done
# lowercase names only, no trailing dash: OpenBao lowercases policy names, so a mixed-case name would make `revoke_previous` miss its policy
for c in $COMPONENTS; do [[ "$c" =~ ^[a-z]([a-z0-9-]*[a-z0-9])?$ ]] || { echo "error: invalid component name in --components (allowed: lowercase letters, digits and -, starting with a letter, not ending with -)" >&2; exit 1; }; done
[[ -z "$ONLY" || "$ONLY" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "error: invalid --only value" >&2; exit 1; }

GITHUB_APP="github-app-id github-app-installation-id github-app-private-key"
group_paths() { # <group> -> secret paths relative to <org>/, one per line
  case "$1" in
    guilhem) for p in gitlab synapse-admin-token $GITHUB_APP matrix/guilhem-password; do echo "$p"; done ;;
    agents)  for p in gitlab $GITHUB_APP; do echo "$p"; done; for c in $COMPONENTS; do echo "matrix/$c-password"; done ;;
    jobs)    for p in gitlab $GITHUB_APP; do echo "$p"; done ;;
    agent-*) # one component agent: gitlab, github-app and ONLY its own Matrix password (Caissa#117)
             local c="${1#agent-}"; case " $COMPONENTS " in *" $c "*) ;; *) echo "unknown component '$c' for group $1" >&2; return 1 ;; esac
             for p in gitlab $GITHUB_APP "matrix/$c-password"; do echo "$p"; done ;;
    minter)  for p in gardian-root-token gardian-api-key; do echo "$p"; done ;;
    *) echo "unknown group $1" >&2; return 1 ;;
  esac
}
group_ns() { case "$1" in minter) echo occitan-system ;; *) echo agents ;; esac; }
render_policy() { # <group>
  echo "# Read-only access for the OpenBao fetch-tokens consumers of group '$1' (Caissa#86). EXACT paths only."
  echo "# No list, no write, nothing under _gardian/tokens, nothing under sys/. Generated by scripts/setup-openbao-consumer-tokens.sh."
  printf 'path "auth/token/renew-self" {\n  capabilities = ["update"]\n}\n\n'
  while IFS= read -r p; do
    printf 'path "%s/data/%s/%s" {\n  capabilities = ["read"]\n}\n\n' "$MOUNT" "$ORG" "$p"
  done < <(group_paths "$1")
}

BASE_GROUPS="guilhem agents jobs minter"; COMPONENT_GROUPS=""; for c in $COMPONENTS; do COMPONENT_GROUPS="$COMPONENT_GROUPS agent-$c"; done
# every group is compared against the others' paths for the sibling-denial checks. By default the four base groups are created;
# --per-component creates ONLY the agent-* groups instead; --only names exactly one group.
ALL_GROUPS="$BASE_GROUPS$COMPONENT_GROUPS"; GROUPS_TO_DO="$BASE_GROUPS"
# --per-component creates ONLY the per-agent tokens. It does not re-mint the shared `agents` token (it must stay retirable) and it does not
# touch guilhem, jobs or minter either: re-minting those would revoke the previous token while a running Guilhem or dispatcher still holds it.
[[ "$PER_COMPONENT" -eq 1 ]] && GROUPS_TO_DO="${COMPONENT_GROUPS# }"
[[ -n "$ONLY" ]] && GROUPS_TO_DO="$ONLY"
[[ -n "${GROUPS_TO_DO// /}" ]] || { echo "error: no groups to create (--per-component with an empty --components list?)" >&2; exit 1; }
for g in $GROUPS_TO_DO; do group_paths "$g" >/dev/null || exit 1; done

if [[ "$DRY" -eq 1 ]]; then
  echo "== plan (dry run, nothing is touched): mount=$MOUNT org=$ORG period=$PERIOD openbao-ns=$OB_NS"
  for g in $GROUPS_TO_DO; do
    echo; echo "---- group $g -> policy consumer-$g-read, token Secret openbao-token-$g in namespace $(group_ns "$g") ----"
    render_policy "$g"
  done
  exit 0
fi

OBPOD="$(kubectl get pod -n "$OB_NS" -l app.kubernetes.io/name=openbao -o name | first_line)"
[[ -n "$OBPOD" ]] || { echo "error: no openbao pod found in namespace $OB_NS" >&2; exit 1; }
ROOT_TOKEN="$(kubectl get secret openbao -n "$OB_NS" -o jsonpath='{.data.token}' | base64 -d)"
[[ -n "$ROOT_TOKEN" ]] || { echo "error: could not read the root token from secret/$OB_NS/openbao" >&2; exit 1; }

# Run a command in the OpenBao pod. The token is the FIRST line of stdin (never argv); further stdin goes to the command.
bao_as() { kubectl exec -i -n "$OB_NS" "$OBPOD" -- sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; '"$*"; }
bao_cmd() { local tok="$1"; shift; printf '%s\n' "$tok" | bao_as "$@"; }
# Same, but values are passed as POSITIONAL parameters ("$1", "$2" in the script), never interpolated into the shell text.
bao_argv() { local tok="$1" script="$2"; shift 2; printf '%s\n' "$tok" | kubectl exec -i -n "$OB_NS" "$OBPOD" -- sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; '"$script" sh "$@"; }
# no leading "-": an accessor such as "-self" would be read as an option by `bao token revoke`
valid_acc() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]]; }

# Capabilities of the token with accessor <acc> on <path>, one per line, evaluated by ROOT so no token travels anywhere. OpenBao 2.3.1's CLI has no
# `bao token capabilities -accessor` (flag provided but not defined), so this calls the API behind it, sys/capabilities-accessor. The reply is
#   one path:   {"data": {"capabilities": ["read"], "<path>": ["read"]}}
#   many paths: {"data": {"<path>": [...], "<path2>": [...]}}   (no "capabilities" key)
# so the PATH's own key is read first and "capabilities" is only a fallback for the single-path shape. FAIL CLOSED: any error, an unparsable or
# missing answer gives an EMPTY output, which every caller treats as a failed check, never as a pass.
caps_acc() { # <accessor> <path>
  valid_acc "$1" || return 0
  local out flat rest
  out="$(bao_argv "$ROOT_TOKEN" 'bao write -format=json sys/capabilities-accessor accessor="$1" paths="$2" 2>/dev/null' "$1" "$2")" || return 0
  flat="$(printf '%s' "$out" | tr -d ' \n\t')"
  rest="${flat#*\"data\":\{}"; [[ "$rest" != "$flat" ]] || return 0
  caps_of_key "$2" "$rest" || caps_of_key capabilities "$rest" || true
}
caps_of_key() { # <key> <flattened data object text> -> the array under that key, one element per line; status 1 if the key is absent
  local k="$1" t="$2" r
  r="${t#*\"$k\":\[}"; [[ "$r" != "$t" ]] || return 1
  r="${r%%\]*}"; r="${r//\"/}"; r="${r//,/$'\n'}"
  printf '%s\n' "$r"
}
revoke_acc() { valid_acc "$1" || return 1; bao_argv "$ROOT_TOKEN" 'bao token revoke -accessor "$1" >/dev/null 2>&1' "$1"; }
# Revoke the PREVIOUS token recorded in the Secret only if it is a well-formed accessor of a token that is really ours
# (display name consumer-<group>): a tampered Secret must not make this script revoke someone else's token (e.g. Gardian's).
revoke_previous() { # <accessor> <group> -> 0 revoked, 1 failed/skipped (message on stderr)
  local acc="$1" g="$2" dn pols out rc flat
  valid_acc "$acc" || { echo "   warning: the accessor stored in openbao-token-$g is malformed; ignoring it (nothing revoked)" >&2; return 1; }
  # Only an explicit "no such accessor" answer means the token is gone; any other lookup failure (permission, network, pod
  # restarting) says nothing about it and must not be reported as "already gone".
  # `bao token lookup` has no -field flag in OpenBao 2.3.1 ("flag provided but not defined: -field"), so ask for JSON and read the two fields from it.
  out="$(bao_argv "$ROOT_TOKEN" 'bao token lookup -accessor -format=json "$1" 2>&1' "$acc")" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    if grep -qiE 'invalid accessor|accessor not found|no such accessor' <<<"$out"; then
      echo "   note: the previous token is already gone (OpenBao does not know that accessor); nothing to revoke" >&2
    else
      echo "   warning: could not look up the previous token (accessor $acc): $(printf "%s" "$out" | cut -c1-120); NOT revoking it, check by hand" >&2
    fi
    return 1
  fi
  flat="$(printf '%s' "$out" | tr -d ' \n\t')"
  dn="$(printf '%s' "$flat" | sed -n 's/.*"display_name":"\([^"]*\)".*/\1/p' | first_line)"
  pols="$(printf '%s' "$flat" | sed -n 's/.*"policies":\(\[[^]]*\]\).*/\1/p' | first_line)"
  # ours = display name AND policies are exactly this group's read policy (the display name alone is only a label)
  if [[ "$dn" == "token-consumer-$g" && "$pols" == "[\"consumer-$g-read\"]" ]]; then
    revoke_acc "$acc" || { echo "   warning: revoking the previous token failed" >&2; return 1; }
  else
    echo "   warning: the accessor stored in openbao-token-$g belongs to a token that is not ours (display name '$dn', policies '$pols'); NOT revoking it" >&2; return 1
  fi
}
PENDING_ACC=""; PENDING_TOKEN=""
cleanup() { # runs on every exit path: a new token that was not committed to its Secret must not stay live
  local rc=$?
  trap '' INT TERM   # a second Ctrl-C must not interrupt the revoke below
  trap - EXIT
  if [[ -n "$PENDING_ACC" ]]; then revoke_acc "$PENDING_ACC" && echo "   revoked the uncommitted new token (accessor $PENDING_ACC)" >&2 || echo "   WARNING: could not revoke the uncommitted new token (accessor $PENDING_ACC); revoke it by hand" >&2
  elif [[ -n "$PENDING_TOKEN" ]]; then printf '%s\n' "$PENDING_TOKEN" | bao_as 'bao token revoke -self >/dev/null 2>&1' || echo "   WARNING: could not revoke an uncommitted new token that had no usable accessor" >&2; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
others_paths() { # <group> -> paths of the other groups that are not also in <group>
  local g="$1" o
  { for o in $ALL_GROUPS; do [[ "$o" == "$g" ]] || group_paths "$o"; done; } | sort -u | grep -vxFf <(group_paths "$g") || true
}

for g in $GROUPS_TO_DO; do
  ns="$(group_ns "$g")"
  echo "== group $g (Secret openbao-token-$g in $ns)"
  { printf '%s\n' "$ROOT_TOKEN"; render_policy "$g"; } | bao_as "bao policy write consumer-$g-read -" >/dev/null
  echo "   policy consumer-$g-read written"
  OLD_ACCESSOR="$(kubectl get secret "openbao-token-$g" -n "$ns" -o jsonpath='{.data.accessor}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  NEW_JSON="$(bao_cmd "$ROOT_TOKEN" "bao token create -orphan -no-default-policy -period=$PERIOD -policy=consumer-$g-read -display-name=consumer-$g -format=json")"
  NEW_TOKEN="$(printf '%s' "$NEW_JSON" | sed -n 's/.*"client_token": *"\([^"]*\)".*/\1/p' | first_line)"
  ACCESSOR="$(printf '%s' "$NEW_JSON" | sed -n 's/.*"accessor": *"\([^"]*\)".*/\1/p' | first_line)"
  unset NEW_JSON
  if valid_acc "$ACCESSOR"; then PENDING_ACC="$ACCESSOR"; else ACCESSOR=""; fi
  PENDING_TOKEN="$NEW_TOKEN"   # lets the exit trap revoke a token whose accessor could not be parsed
  [[ -n "$NEW_TOKEN" && -n "$ACCESSOR" ]] || { echo "error: could not parse a valid token and accessor for $g" >&2; exit 1; }
  abort_g() { echo "error: $1; the new token (accessor $ACCESSOR) will be revoked; NOT writing the Secret" >&2; exit 1; }

  bad=0
  while IFS= read -r p; do
    c="$(caps_acc "$ACCESSOR" "$MOUNT/data/$ORG/$p")"
    grep -qw read <<<"$c" || { echo "error: [$g] token cannot read $MOUNT/data/$ORG/$p (capabilities: ${c:-none})" >&2; bad=1; }
  done < <(group_paths "$g")
  must_deny() { # <path>; an empty answer is a failed check, not a pass
    local c; c="$(caps_acc "$ACCESSOR" "$1")"
    if [[ -z "$c" ]]; then echo "error: [$g] no capabilities answer for $1 (check could not run)" >&2; bad=1
    elif grep -qwE 'read|create|update|delete|list|sudo|patch|scan|root' <<<"$c"; then echo "error: [$g] token has [$c] on $1; it must have none (too wide)" >&2; bad=1; fi
  }
  for forbidden in "$MOUNT/data/_gardian/tokens/by-id/x" "$MOUNT/data/$ORG/anthropic" "$MOUNT/metadata/$ORG" "sys/policy" "$MOUNT/data/$ORG"; do must_deny "$forbidden"; done
  while IFS= read -r p; do [[ -n "$p" ]] && must_deny "$MOUNT/data/$ORG/$p"; done < <(others_paths "$g")
  [[ "$bad" -eq 0 ]] || abort_g "[$g] scoping check failed"
  echo "   scoping ok: read on exactly its $(group_paths "$g" | wc -l | tr -d ' ') paths; denied on the token store, other secrets, other groups' secrets, sys/ and the mount"

  # The init containers run `bao kv get -field=value <path>`: prove the scoped token works with that exact command. Output is
  # discarded (never printed); a permission error fails, a missing (unseeded) secret is only inconclusive.
  probe="$(group_paths "$g" | first_line)"; case "$g" in agent-*) probe="matrix/${g#agent-}-password" ;; esac   # an agent probes ITS OWN Matrix path
  err="$(printf '%s\n' "$NEW_TOKEN" | bao_as "e=\$(mktemp); bao kv get -field=value $MOUNT/$ORG/$probe >/dev/null 2>\"\$e\"; rc=\$?; tr -d '\\n' < \"\$e\" | cut -c1-200; rm -f \"\$e\"; exit \$rc")" && kvrc=0 || kvrc=$?
  if [[ "$kvrc" -eq 0 ]]; then echo "   ok: 'bao kv get -field=value $MOUNT/$ORG/$probe' works with the scoped token (output discarded)"
  elif grep -qiE 'permission denied|403' <<<"$err"; then abort_g "[$g] 'bao kv get' is denied for a path the policy should allow: $err"
  else echo "   inconclusive: $MOUNT/$ORG/$probe is not seeded yet, so 'bao kv get' could not be proven (the capabilities check above did pass)"; fi

  # Server-side apply: client-side apply would copy the token into the last-applied-configuration annotation.
  if ! kubectl create secret generic "openbao-token-$g" -n "$ns" --from-file=token=<(printf '%s' "$NEW_TOKEN") --from-file=accessor=<(printf '%s' "$ACCESSOR") --dry-run=client -o yaml \
       | kubectl apply --server-side --force-conflicts -f - >/dev/null; then abort_g "could not apply Secret openbao-token-$g"; fi
  unset NEW_TOKEN; PENDING_ACC=""; PENDING_TOKEN=""   # committed: the exit trap must not revoke it
  if [[ -n "$OLD_ACCESSOR" && "$OLD_ACCESSOR" != "$ACCESSOR" ]]; then
    revoke_previous "$OLD_ACCESSOR" "$g" && echo "   previous token (accessor $OLD_ACCESSOR) revoked"
  fi
  echo "   Secret openbao-token-$g applied in $ns; accessor $ACCESSOR (stored in the Secret). Restart the consumers: env from a Secret is read at pod start."
done
unset ROOT_TOKEN
echo "== done. Point the consumers at the new Secrets (docs/runbooks/openbao-consumer-tokens.md), then remove the root Secret from the agents namespace."
