#!/bin/sh
# Tests for validate-endpoint.py. Offline (uses --no-resolve) except where noted.
# Run: sh sandbox/test-validate-endpoint.sh
cd "$(dirname "$0")" || exit 1
fail=0
check() { # expected_rc url [env...]
  want=$1; url=$2; shift 2
  env "$@" python3 -I ./validate-endpoint.py --no-resolve "$url" 2>/dev/null; rc=$?
  if [ "$rc" -ne "$want" ]; then echo "FAIL (rc=$rc want=$want): $url $*"; fail=1; else echo "ok   ($rc): $url"; fi
}
# allowed
check 0 https://api.x.ai/v1
check 0 https://api.openai.com/v1
check 0 https://generativelanguage.googleapis.com/v1beta/openai
check 0 https://eu.api.x.ai/v1
check 0 https://llm.example.org/v1 MODEL_ENDPOINT_ALLOWLIST=llm.example.org
# blocked: RFC-1918, loopback, link-local, metadata, v6
for u in http://10.0.0.1/ https://10.1.2.3/v1 https://172.16.0.5/ https://172.31.255.1/ \
         https://192.168.1.1/ https://127.0.0.1/ https://127.1.2.3:8443/ https://169.254.169.254/latest \
         "https://[::1]/" "https://[fc00::1]/" "https://[fe80::1]/" "https://[::ffff:10.0.0.1]/" https://0.0.0.0/ \
         https://2130706433/ https://0x7f.0.0.1/ https://017700000001/; do
  check 2 "$u"
done
# blocked: cluster-internal / local names
for u in https://localhost/ https://localhost:7500/ https://foo.localhost/ https://farga.occitan-system.svc.cluster.local:7500/ \
         https://farga.occitan-system.svc/ https://thing.cluster.local/ https://vault.internal/ https://printer.local/; do
  check 2 "$u"
  check 2 "$u" MODEL_ENDPOINT_ALLOWLIST=localhost,cluster.local,svc,local,internal
done
# blocked: scheme / userinfo / not allowlisted / trickery
check 2 http://api.x.ai/v1
check 2 ftp://api.x.ai/
check 2 "https://api.x.ai@evil.example/"
check 2 "https://api.x.ai:pw@api.x.ai/"
check 2 https://evil.example/v1
check 2 https://api.x.ai.evil.example/v1
check 2 https://notapi.x.ai.attacker.io/
check 2 https://evilapi.x.ai.example/
check 2 ""
check 2 "https:///path"
# trailing-dot and case normalisation
check 0 https://API.X.AI./v1
check 2 https://LOCALHOST./
exit $fail
