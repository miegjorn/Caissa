# OpenBao Kubernetes auth: ServiceAccounts, bootstrap, and on-cluster verification

Tracking: Caissa#104 (ServiceAccounts + auth-delegator, chart flag) and Caissa#105 (this bootstrap). Part of Gardian#12.

Nothing here changes how Gardian authenticates (it still uses a static `BAO_TOKEN`, Caissa#77). This only makes Kubernetes
auth available, with a read-only role for the Charradissa provisioner (exact path `secret/occitan/synapse-admin-token` only, no wildcard) (and for Guilhem once its policy exists).

## Order matters
1. **Sync the chart with `openbaoKubernetesAuth.enabled: true`** (the `occitan` ArgoCD app values). This creates ServiceAccounts
   `openbao` and `charradissa-provisioner`, the ClusterRoleBinding `openbao-auth-delegator`, and **restarts the OpenBao pod**
   (`strategy: Recreate`, so OpenBao is briefly unavailable: Gardian and anything resolving secrets fail until it is back).
2. **Unseal.** The pod's entrypoint unseals itself from the key on the PVC (`/bao/data/.unseal-key`); no manual step is expected.
   Confirm before going on (names/booleans only):
   `kubectl -n occitan-system exec deploy/openbao -- bao status` shows `Sealed false`.
   If it stays sealed, do not continue: check `kubectl -n occitan-system logs deploy/openbao` (never print the key) and the PVC.
3. **Check TokenReview is allowed** (expected `yes`):
   `kubectl auth can-i create tokenreviews --as=system:serviceaccount:occitan-system:openbao`
4. **Dry run, then run the bootstrap** (reads the root token from Secret `openbao`, sends it on stdin only, prints no secret):
   `scripts/setup-openbao-kubernetes-auth.sh --dry-run` then `scripts/setup-openbao-kubernetes-auth.sh`.
   It refuses to run while the pod is not on ServiceAccount `openbao`. Running it twice changes nothing (the second run says
   "already enabled" and rewrites identical config/roles). Its self-check reads the config and each role back as root.
5. **Verify a real login** (not covered by the offline test). From a pod running as `charradissa-provisioner`
   (for example temporarily set `replicas: 1` on the Charradissa Deployment, or a one-off pod with that `serviceAccountName`).
   Keep tokens out of command lines and output: put the login token in a shell variable and pass it on stdin or via `BAO_TOKEN`.
   - login succeeds, and the login response shows the policies and TTL (no separate `token lookup`: `lookup-self` needs the default policy,
     which these tokens deliberately do not have). Do NOT print the token: save the response and read only the non-secret fields:
     `bao write -format=json auth/kubernetes/login role=charradissa-provisioner jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token > /tmp/login.json`
     then show only `.auth.policies` (must be exactly `["provisioner-read"]`, no `default`) and `.auth.lease_duration` (900 or less), and
     `rm /tmp/login.json` afterwards; take `.auth.client_token` into `BAO_TOKEN` for the next checks without echoing it;
   - allowed (print only the exit code, never the value): `bao kv get -field=token secret/occitan/synapse-admin-token >/dev/null 2>&1; echo $?`
     must print `0`. The field is `token`, which is what Guilhem's `fetch-tokens` reads (Caissa#107: seed with `scripts/seed-secret.sh occitan/synapse-admin-token --field token --create` the first time (without `--create` a missing secret is refused; later updates need no `--create`));
   - **must all be denied** (each prints a non-zero exit code; redirect everything so a wrong policy cannot print a secret):
     `bao kv get secret/occitan/gardian-root-token >/dev/null 2>&1; echo $?`, the same for `secret/occitan/gardian-api-key`,
     `secret/occitan/anthropic`, `secret/_gardian/tokens/by-id/x`, and `bao kv list secret/ >/dev/null 2>&1; echo $?`, `bao kv list secret/occitan >/dev/null 2>&1; echo $?`;
     a write must be refused too, against a path that holds no real secret: `bao kv put secret/occitan/_probe x=y >/dev/null 2>&1; echo $?`
     (never the synapse-admin-token path);
   - **identity binding**: a login as the `default` ServiceAccount (any pod without `serviceAccountName`) against role `charradissa-provisioner`,
     and a login as `charradissa-provisioner` against role `guilhem` (if that role exists), must both be refused.
   Record the results on Gardian#12.
6. `bao auth list` shows `kubernetes/`.

## Rollback (in this order)
1. Revert any client that logs in with these roles (the C5 Charradissa wiring) so nothing depends on them.
2. `bao policy delete provisioner-read`, as root. Do NOT delete `gardian-token-store` or `gardian-read`: this bootstrap never wrote them and Gardian's live token depends on them.
3. `bao auth disable kubernetes` removes the method, its config and every role.
4. Set `openbaoKubernetesAuth.enabled` back to `false`: the ClusterRoleBinding disappears and the OpenBao pod returns to the default ServiceAccount.
   That restarts it: confirm it comes back sealed-then-unsealed (`bao status` shows `Sealed false`) before declaring done.

## Not covered / caveats
- Offline tests use stubs: they prove the script's arguments, idempotence and token handling, not that OpenBao accepts them.
  Step 5 is the real test.
- The `guilhem` role is only created when the policy `consumer-guilhem-read` exists (Caissa#86); the script will not give it a wider one.
- Policies are versioned in `deploy/openbao/policies/*.hcl.tmpl` and only `provisioner-read` is written by the bootstrap (Gardian's own policies belong to `setup-gardian-token-store.sh --policies-only`). Switching Gardian's `BAO_TOKEN` to a scoped token is Caissa#87/#101.
