#!/usr/bin/env bash
# Self-test for scripts/check-secrets-argv.py: every fixture below must be caught, every benign one must pass (Caissa#125).
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
case_() { # <expect: bad|ok> <relative path> <content> <label>
  rm -rf "$T/r"; mkdir -p "$T/r/scripts" "$T/r/docs" "$T/r/deploy" "$T/r/.github/workflows"
  mkdir -p "$(dirname "$T/r/$2")"; printf '%b' "$3" > "$T/r/$2"
  if python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1; then got=ok; else got=bad; fi
  [ "$got" = "$1" ] && echo "ok:   $4" || { echo "FAIL: $4 (expected $1, got $got)" >&2; fail=1; }
}
case_ ok  scripts/a.sh 'echo hello\n' "a clean script passes"
case_ bad scripts/a.sh 'kubectl create secret generic a --from-literal=k=v\n' "--from-literal"
case_ bad scripts/a.sh 'kubectl create secret docker-registry r \\\n  --docker-password=x\n' "--docker-password on a continuation line"
case_ bad deploy/a.yaml 'args:\n  - --password=$(X)\n' "a YAML args item --password=..."
case_ bad deploy/a.yaml 'command: ["x", "--password", "y"]\n' "array form --password"
case_ bad deploy/a.yaml 'command: ["argocd", "--auth-token", "$(T)"]\n' "array form --auth-token"
case_ bad deploy/a.yaml 'command: ["x", "--token", "y"]\n' "array form --token"
case_ bad scripts/a.sh 'x --token abc\n' "--token with a space"
case_ ok  scripts/a.sh 'x --token-file abc\n' "--token-file is not --token"
case_ bad scripts/a.sh 'curl -u user:pw https://x\n' "curl -u"
case_ bad scripts/a.sh 'curl -su user:pw https://x\n' "curl -su"
case_ bad scripts/a.sh 'curl --user=a:b https://x\n' "curl --user="
case_ bad scripts/a.sh 'curl -s \\\n  -H "Authorization: Bearer $T" https://x\n' "curl -H Authorization on a continuation line (the old matrix-reset shape)"
case_ bad scripts/a.sh 'curl -sH "X-Vault-Token: $T" https://x\n' "curl -sH X-Vault-Token"
case_ bad scripts/a.sh 'openssl dgst -sha1 -hmac "$K"\n' "openssl -hmac KEY"
case_ bad scripts/a.sh 'openssl dgst -macopt hexkey:$K\n' "-macopt hexkey:"
case_ bad scripts/a.sh 'set -x\n' "set -x"
case_ bad scripts/a.sh 'set -euxo pipefail\n' "set -euxo"
case_ bad scripts/a.sh 'set -o xtrace\n' "set -o xtrace"
case_ bad scripts/a.sh 'set -e -x\n' "set -e -x"
case_ bad scripts/a.sh 'bash -e -x run.sh\n' "bash -e -x"
case_ bad scripts/a.sh '#!/bin/bash -x\necho hi\n' "a #!/bin/bash -x shebang"
case_ ok  scripts/a.sh '#!/usr/bin/env bash\nset -euo pipefail\n' "a normal shebang and set -euo pipefail pass"
case_ bad .github/workflows/w.yml 'jobs:\n  a:\n    steps:\n      - run: |\n          set -x\n' "set -x in a workflow run step"
case_ bad scripts/a.sh 'X=`curl -u a:b http://h`\n' "a backticked command substitution in a script is NOT exempt"
case_ ok  docs/a.md 'Never use `--password` on a command line.\n' "a backticked mention in Markdown is exempt"
case_ ok  docs/a.md '- avoid `--from-literal` here\n' "a Markdown bullet mention is exempt"
case_ bad docs/a.md '```yaml\nargs:\n  - --password=$(X)\n```\n' "a --password args item inside a fenced block in Markdown is caught"
case_ ok  scripts/a.sh '# do not use --password here\n' "a comment is exempt"
case_ bad scripts/a.sh 'x --password=hunter2 # trailing comment\n' "a trailing comment does not exempt the line"
case_ ok  docs/proposals/farga-write-token.md 'curl -H "Authorization: Bearer $T" x\n' "the one allow-listed doc passes"
case_ bad docs/proposals/farga-write-token.md.bak 'curl -H "Authorization: Bearer $T" x\n' "the allow-list is anchored (a .bak copy is caught)"
[ "$fail" -eq 0 ] && echo "check-secrets-argv self-test: all good" || { echo "check-secrets-argv self-test: FAILED" >&2; exit 1; }
