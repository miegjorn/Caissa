#!/usr/bin/env bash
# Self-test for scripts/check-secrets-argv.py: every fixture below must be caught, every benign one must pass (Caissa#125).
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
case_() { # <expect: bad|ok> <relative path> <content> <label>
  rm -rf "$T/r"; mkdir -p "$T/r/scripts" "$T/r/docs" "$T/r/deploy" "$T/r/.github/workflows" "$T/r/sandbox"
  mkdir -p "$(dirname "$T/r/$2")"; printf '%b' "$3" > "$T/r/$2"
  rc=0; python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1 || rc=$?
  case "$rc" in 0) got=ok ;; 1) got=bad ;; *) got="error(exit $rc)" ;; esac   # `bad` means exit 1 exactly: a crash or an unscannable tree is not a detection
  [ "$got" = "$1" ] && echo "ok:   $4" || { echo "FAIL: $4 (expected $1, got $got)" >&2; fail=1; }
}
case_ ok  scripts/a.sh 'echo hello\n' "a clean script passes"
case_ bad sandbox/a.sh 'curl -H "Authorization: Bearer ${KEY}" https://x\n' "sandbox/ is scanned: a bearer token in curl's argv"
case_ ok  sandbox/a.sh 'printf "header = \"Authorization: Bearer %%s\"\\n" "$K" | curl -K - https://x\n' "sandbox/: the stdin curl config form passes"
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
# --- round 2b: quoted and glued commands (these were caught by the first guard and must keep being caught)
case_ bad scripts/a.sh "sh -c 'curl -u a:b https://x'\n" "sh -c 'curl -u …'"
case_ bad scripts/a.sh "kubectl exec p -- sh -c \"curl -H 'Authorization: Bearer \$T' https://x\"\n" "kubectl exec -- sh -c \"curl -H 'Authorization…'\""
case_ bad deploy/a.yaml 'command: ["sh","-c","curl -u a:b https://x"]\n' "a YAML array command with curl -u"
case_ bad .github/workflows/w.yml 'steps:\n  - run: "curl -u a:b https://x"\n' "run: \"curl -u …\""
case_ bad scripts/a.sh 'foo;curl -u a:b https://x\n' "foo;curl -u (glued after a separator)"
case_ bad scripts/a.sh '\\curl -u a:b https://x\n' "\\curl -u"
case_ bad scripts/a.sh '/usr/bin/curl -u a:b https://x\n' "/usr/bin/curl -u"
case_ bad scripts/a.sh 'bash --login -x run.sh\n' "bash --login -x"
case_ bad scripts/a.sh 'bash -o xtrace x.sh\n' "bash -o xtrace"
case_ bad scripts/a.sh "curl -H \$'Authorization: Bearer x' https://x\n" "curl -H \$'Authorization…'"
case_ bad scripts/a.sh "curl -H ' Authorization: Bearer x' https://x\n" "curl -H ' Authorization…' (leading space)"
case_ bad scripts/a.sh 'docker login ghcr.io -u me -ppw\n' "docker login -ppw"
case_ bad scripts/a.sh 'podman login ghcr.io -u me -p pw\n' "podman login -p"
case_ bad scripts/a.sh 'x --api-key=abc\n' "--api-key=value"
case_ bad scripts/a.sh 'x --apikey abc\n' "--apikey value"
case_ ok  scripts/a.sh 'docker buildx build --secret id=npm,src=$HOME/.npmrc .\n' "docker buildx --secret id=… (the safe mechanism) is clean"
case_ ok  scripts/a.sh 'podman run --secret mysecret img\n' "podman run --secret NAME is clean"
case_ bad deploy/a.yaml 'command: ["x", "--client-secret", "$(X)"]\n' "a YAML array --client-secret"
case_ bad deploy/a.yaml 'args:\n  - --client-secret\n  - $(X)\n' "a YAML list --client-secret then its value"
case_ ok  scripts/a.sh 'curl -sS https://x | python3 -c "print(1)"\n' "an unrelated pipeline is clean"
case_ bad docs/a.md '````bash\n```\ncurl -u a:b h\n```\n````\n' "a nested fence does not end the outer block early"
# a directory that cannot be listed must be reported, not skipped
if [ "$(id -u)" -ne 0 ]; then
  rm -rf "$T/r"; mkdir -p "$T/r/scripts/sub"; echo 'echo hi' > "$T/r/scripts/sub/a.sh"; chmod 000 "$T/r/scripts/sub"
  rc=0; python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1 || rc=$?; chmod 755 "$T/r/scripts/sub"
  [ "$rc" -eq 2 ] && echo "ok:   an unlistable subdirectory is reported (exit 2), not skipped" || { echo "FAIL: an unlistable subdirectory was skipped (exit $rc)" >&2; fail=1; }
fi
rm -rf "$T/r"; mkdir -p "$T/r/other"
rc=0; python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] && echo "ok:   a root with none of the scanned directories exits 2" || { echo "FAIL: an empty root exited $rc" >&2; fail=1; }
# timing: every construct that is scanned per token must stay linear (hard bound, 20k-100k characters)
timed() { # <label> <python expression producing the file> <max seconds>
  rm -rf "$T/r"; mkdir -p "$T/r/scripts"; python3 -c "$2" > "$T/r/scripts/a.sh"
  start=$(date +%s); python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1 || true; took=$(( $(date +%s) - start ))
  [ "$took" -le "$3" ] && echo "ok:   $1 scans in ${took}s (<= $3s)" || { echo "FAIL: $1 took ${took}s (limit $3s)" >&2; fail=1; }
}
timed "100k characters of repeated 'curl x '" 'print("curl x " * 15000)' 3
timed "100k characters of repeated 'docker login '" 'print("docker login " * 7500)' 3
timed "100k characters of repeated 'set '" 'print("set " * 25000)' 3
timed "100k characters of repeated 'bash -c '" 'print("bash -c " * 12000)' 3
timed "100k characters of repeated '--x-token '" 'print("--x-token y " * 8000)' 3
timed "100k digits on one line (redirect lexing)" 'print("1" * 100000)' 3
timed "a 40k-character short-flag cluster after set (set -xxxx…x!)" 'print("set -" + "x" * 40000 + "!")' 3
timed "a 40k-character short-flag cluster after curl (-ssss…!)" 'print("curl -" + "s" * 40000 + "!")' 3
# 100k backticks in a Markdown file
rm -rf "$T/r"; mkdir -p "$T/r/docs"; python3 -c 'print("`" * 100000)' > "$T/r/docs/a.md"
start=$(date +%s); python3 -I scripts/check-secrets-argv.py "$T/r" >/dev/null 2>&1 || true; took=$(( $(date +%s) - start ))
[ "$took" -le 3 ] && echo "ok:   100k backticks in a Markdown file scan in ${took}s (<= 3s)" || { echo "FAIL: 100k backticks took ${took}s" >&2; fail=1; }
# --- corpus: every shape in leaks.txt must be flagged and every shape in benign.txt must pass (one file per line, one guard run each)
corpus() { # <leaks|benign>
  rm -rf "$T/r"; mkdir -p "$T/r/scripts" "$T/r/docs" "$T/r/deploy" "$T/r/.github"
  local n=0 line
  while IFS= read -r line; do n=$((n+1)); printf '%s\n' "$line" > "$T/r/scripts/c$(printf '%03d' $n).sh"; done < "scripts/fixtures/secrets-argv/$1.txt"
  python3 -I scripts/check-secrets-argv.py "$T/r" 2> "$T/corpus.err" >/dev/null || true
  echo "$n"
}
n_leaks="$(corpus leaks)"; caught="$(grep -c '^scripts/c[0-9]*\.sh:' "$T/corpus.err" || true)"
[ "$caught" -eq "$n_leaks" ] && echo "ok:   corpus: all $n_leaks leak shapes are flagged" || { echo "FAIL: corpus: only $caught of $n_leaks leak shapes flagged; missed:" >&2
  i=0; while IFS= read -r line; do i=$((i+1)); grep -q "^scripts/c$(printf '%03d' $i)\.sh:" "$T/corpus.err" || echo "   $i: $line" >&2; done < scripts/fixtures/secrets-argv/leaks.txt; fail=1; }
n_ben="$(corpus benign)"; flagged="$(grep -c '^scripts/c[0-9]*\.sh:' "$T/corpus.err" || true)"
[ "$flagged" -eq 0 ] && echo "ok:   corpus: none of the $n_ben benign shapes is flagged" || { echo "FAIL: corpus: $flagged benign shapes flagged:" >&2; grep '^scripts/c' "$T/corpus.err" >&2; fail=1; }
# Markdown corpus (R1: a bullet that STARTS with a flag is a command even if it says "not"/"never"; prose bullets that merely mention a flag are fine)
mdcorpus() { # <leaks-md|benign-md>
  rm -rf "$T/r"; mkdir -p "$T/r/scripts" "$T/r/docs" "$T/r/deploy" "$T/r/.github"
  local n=0 line
  while IFS= read -r line; do n=$((n+1)); printf '%s\n' "$line" > "$T/r/docs/m$(printf '%03d' $n).md"; done < "scripts/fixtures/secrets-argv/$1.txt"
  python3 -I scripts/check-secrets-argv.py "$T/r" 2> "$T/corpus.err" >/dev/null || true
  echo "$n"
}
n_ml="$(mdcorpus leaks-md)"; caught="$(grep -c '^docs/m[0-9]*\.md:' "$T/corpus.err" || true)"
[ "$caught" -eq "$n_ml" ] && echo "ok:   Markdown corpus: all $n_ml flag-leading bullets are flagged" || { echo "FAIL: Markdown corpus: only $caught of $n_ml flagged" >&2; cat "$T/corpus.err" >&2; fail=1; }
n_mb="$(mdcorpus benign-md)"; flagged="$(grep -c '^docs/m[0-9]*\.md:' "$T/corpus.err" || true)"
[ "$flagged" -eq 0 ] && echo "ok:   Markdown corpus: none of the $n_mb benign Markdown lines is flagged" || { echo "FAIL: Markdown corpus: $flagged benign lines flagged" >&2; cat "$T/corpus.err" >&2; fail=1; }
# .git is not scanned; a one-line ```code``` span does not open a fence that never closes
case_ ok  docs/.git/x 'curl -u a:b h\n' "a .git directory is not scanned"
case_ ok  docs/a.md '```echo hi``` is a one-line span.\n\nThen `curl -u a:b` is only a mention.\n' "a one-line triple-backtick span does not open a fence (a later backticked mention stays exempt)"
# Markdown specifics
case_ ok  docs/a.md '- Never use set -x in these scripts.\n' "a negated prose bullet mentioning set -x is not a use"
case_ ok  docs/a.md 'Avoid ``curl -u a:b`` here.\n' "a double-backtick span is exempt"
case_ bad docs/a.md '- curl -u a:b https://x\n' "a bullet that is a command is still caught"
# a nested fence must NOT end the outer block early: the command is only flagged because the fence tracking keeps it inside the block
case_ bad docs/a.md '````md\n```\n```\n  - --password=x\n````\n' "a --password args item after an inner fence close stays inside the outer fence"
[ "$fail" -eq 0 ] && echo "check-secrets-argv self-test: all good" || { echo "check-secrets-argv self-test: FAILED" >&2; exit 1; }
