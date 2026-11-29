#!/bin/sh
# Test (Caissa#137): the GitHub App JWT (mint-github-token.sh) and the model API key (entrypoint.sh) reach curl on
# stdin (`-K -`), never in argv. A stub curl records its argv and stdin; the secrets must be only in stdin.
set -eu
cd "$(dirname "$0")"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
cat > "$T/bin/curl" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$STUB_DIR/argv"
case " $* " in *" -K - "*) cat > "$STUB_DIR/stdin" ;; *) : > "$STUB_DIR/stdin" ;; esac
# honour -o <file> and -w so callers see a plausible response
out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
[ -n "$out" ] && printf '{"token":"t"}' > "$out"
printf '201'
STUB
chmod +x "$T/bin/curl"
fail=0
check() { # <label> <secret>
  if grep -qF "$2" "$T/argv"; then echo "FAIL: $1: secret is in curl's argv" >&2; fail=1
  elif grep -qF "$2" "$T/stdin"; then echo "ok:   $1: secret is only on stdin"
  else echo "FAIL: $1: secret reached neither argv nor stdin" >&2; fail=1; fi
}

# 1) mint-github-token.sh: run it with /creds redirected into the temp dir
sed "s#/creds/#$T/creds/#g; s#/tmp/gh-app-token-resp.json#$T/resp.json#g" mint-github-token.sh > "$T/mint.sh"
mkdir "$T/creds"; echo 123 > "$T/creds/github-app-id"; echo 456 > "$T/creds/github-app-installation-id"
openssl genrsa -out "$T/creds/github-app-private-key.pem" 2048 2>/dev/null
touch "$T/creds/tokens.env" "$T/creds/.git-credentials"
( PATH="$T/bin:$PATH" STUB_DIR="$T" sh -c ". '$T/mint.sh'; mint_installation_token" ) >/dev/null 2>&1 || true
jwt="$(sed -n 's/^header = "Authorization: Bearer \(.*\)"$/\1/p' "$T/stdin")"
case "$jwt" in eyJ*.*.*) check "mint-github-token" "$jwt" ;; *) echo "FAIL: mint-github-token: no JWT config on stdin" >&2; fail=1 ;; esac

# 2) entrypoint.sh: run the marked curl block with a key that needs escaping
block="$(sed -n '/^    # --- curl-stdin-config begin/,/^    # --- curl-stdin-config end/p' entrypoint.sh)"
[ -n "$block" ] || { echo "FAIL: curl-stdin-config block not found in entrypoint.sh" >&2; exit 1; }
key='sk-test"quote\back-SECRET123'
PATH="$T/bin:$PATH" STUB_DIR="$T" _API_KEY="$key" _API_BASE=https://example.invalid/v1 MODEL=m SYSTEM='""' USER='""' MODEL_JSON='"m"' \
  sh -c "$block" >/dev/null 2>&1 || true
grep -q 'SECRET123' "$T/argv" && { echo "FAIL: entrypoint: API key is in curl's argv" >&2; fail=1; } || true
grep -qF 'header = "Authorization: Bearer sk-test\"quote\\back-SECRET123"' "$T/stdin" \
  && echo "ok:   entrypoint: the key is on stdin, quoted and escaped for a curl config" || { echo "FAIL: entrypoint: expected escaped key config on stdin: $(cat "$T/stdin")" >&2; fail=1; }

[ "$fail" -eq 0 ] && echo "sandbox curl-argv test: all good" || exit 1
