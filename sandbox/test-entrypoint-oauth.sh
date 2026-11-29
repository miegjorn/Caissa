#!/bin/sh
# Test (Caissa#124): sandbox/entrypoint.sh drops ANTHROPIC_API_KEY when CLAUDE_CODE_OAUTH_TOKEN is set and keeps it otherwise.
# Runs the exact block between the oauth-precedence markers, so a change to the real entrypoint is what is tested.
set -eu
cd "$(dirname "$0")"
block="$(sed -n '/^# --- oauth-precedence begin/,/^# --- oauth-precedence end/p' entrypoint.sh)"
[ -n "$block" ] || { echo "FAIL: oauth-precedence block not found in entrypoint.sh" >&2; exit 1; }
fail=0
run() { # <env assignments...> -> prints "[key][oauth]" as seen after the block
  env -i PATH="$PATH" "$@" sh -c "$block
printf '[%s][%s]' \"\${ANTHROPIC_API_KEY-UNSET}\" \"\${CLAUDE_CODE_OAUTH_TOKEN-UNSET}\""
}
r="$(run ANTHROPIC_API_KEY=apikey CLAUDE_CODE_OAUTH_TOKEN=oattoken)"
[ "$r" = "[UNSET][oattoken]" ] && echo "ok:   OAuth token present: ANTHROPIC_API_KEY is dropped, the OAuth token is kept" || { echo "FAIL: both set -> $r" >&2; fail=1; }
r="$(run ANTHROPIC_API_KEY=apikey)"
[ "$r" = "[apikey][UNSET]" ] && echo "ok:   no OAuth token: ANTHROPIC_API_KEY is kept" || { echo "FAIL: api key only -> $r" >&2; fail=1; }
r="$(run ANTHROPIC_API_KEY=apikey CLAUDE_CODE_OAUTH_TOKEN=)"
[ "$r" = "[apikey][]" ] && echo "ok:   an EMPTY OAuth token (optional secretKeyRef, key absent) does not drop the API key" || { echo "FAIL: empty oauth -> $r" >&2; fail=1; }
r="$(run CLAUDE_CODE_OAUTH_TOKEN=oattoken)"
[ "$r" = "[UNSET][oattoken]" ] && echo "ok:   OAuth token only: works with no API key at all" || { echo "FAIL: oauth only -> $r" >&2; fail=1; }
[ "$fail" -eq 0 ] && echo "entrypoint oauth test: all good" || exit 1
