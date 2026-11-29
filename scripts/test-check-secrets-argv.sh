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
# --- round 2 (Caissa#143)
case_ bad scripts/a.sh 'curl -H"Authorization: Bearer $T" https://x\n' "curl -H\"Authorization…\" with no space"
case_ bad scripts/a.sh 'curl -H "PRIVATE-TOKEN: $T" https://x\n' "curl -H PRIVATE-TOKEN (GitLab)"
case_ bad scripts/a.sh 'curl -H "X-API-Key: $T" https://x\n' "curl -H X-API-Key"
case_ bad scripts/a.sh 'curl -H "Cookie: s=$T" https://x\n' "curl -H Cookie"
case_ ok  scripts/a.sh 'curl -H "Accept: application/json" https://x\n' "curl -H Accept is fine"
case_ ok  scripts/a.sh '# note about the next line \\\necho ok\n' "a comment line ending in a backslash is not joined to the next line"
case_ bad scripts/a.sh '# note \\\ncurl -u a:b https://x\n' "a real command after a trailing-backslash comment is still scanned"
case_ bad docs/a.md '- "--password=hunter2"\n' "a Markdown bullet with a quoted --password is caught"
case_ bad docs/a.md '- curl -u a:b https://x\n' "a Markdown bullet with a curl -u command is caught"
case_ bad docs/a.md '```bash\nx `curl -u a:b h`\n```\n' "backticks inside a fenced block do not exempt"
case_ ok  docs/a.md 'Do not pass `curl -u a:b` on a command line.\n' "a backticked mention in prose is exempt"
case_ bad scripts/a.sh 'gh x --github-token=abc\n' "--github-token=value"
case_ bad scripts/a.sh 'x --client-secret abc\n' "--client-secret value"
case_ ok  scripts/a.sh 'kubectl get secret --secret-name x\n' "--secret-name is not a credential flag"
case_ ok  scripts/a.sh 'x --token-file /run/t\n' "--token-file is not a credential flag"
case_ bad scripts/a.sh 'docker login ghcr.io -u me -p pw\n' "docker login -p"
case_ bad scripts/a.sh 'bash -o pipefail -x run.sh\n' "bash -o pipefail -x"
case_ ok  scripts/a.sh 'sh -c "run -x"\n' "a -x inside a -c script is not tracing"
# error handling: nothing may be skipped silently
python3 -I scripts/check-secrets-argv.py "$T/does-not-exist" >/dev/null 2>&1 && { echo "FAIL: a nonexistent root exited 0" >&2; fail=1; } || echo "ok:   a nonexistent root exits non-zero"
rm -rf "$T/r"; mkdir -p "$T/r/scripts" "$T/r/real"; echo 'echo hi' > "$T/r/real/a.sh"; ln -s ../real "$T/r/scripts/linked"
rc=0; python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1 || rc=$?; [ "$rc" -eq 2 ] && echo "ok:   a symlinked directory is reported (exit 2), not skipped" || { echo "FAIL: a symlinked directory was skipped silently" >&2; fail=1; }
if [ "$(id -u)" -ne 0 ]; then
  rm -rf "$T/r"; mkdir -p "$T/r/scripts"; echo 'echo hi' > "$T/r/scripts/a.sh"; chmod 000 "$T/r/scripts/a.sh"
  rc=0; python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1 || rc=$?; [ "$rc" -eq 2 ] && echo "ok:   an unreadable file is reported (exit 2), not skipped" || { echo "FAIL: an unreadable file was skipped silently" >&2; fail=1; }
  chmod 600 "$T/r/scripts/a.sh"
fi
# a very long line must not take quadratic time
rm -rf "$T/r"; mkdir -p "$T/r/scripts"; python3 -c 'print("curl " + "-s " * 6000)' > "$T/r/scripts/a.sh"
start=$(date +%s); python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1 || true; took=$(( $(date +%s) - start ))
[ "$took" -le 3 ] && echo "ok:   a 20k-character curl line is scanned in ${took}s (linear)" || { echo "FAIL: a long curl line took ${took}s" >&2; fail=1; }
[ "$fail" -eq 0 ] && echo "check-secrets-argv self-test: all good" || { echo "check-secrets-argv self-test: FAILED" >&2; exit 1; }
