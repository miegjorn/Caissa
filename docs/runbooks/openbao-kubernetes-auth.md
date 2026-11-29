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
   - login succeeds: `bao write -field=token auth/kubernetes/login role=charradissa-provisioner jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token`;
   - `bao token lookup` (with that token) shows `policies [provisioner-read]` ONLY (no `default`) and a TTL at or below 15m;
   - allowed: `bao kv get -field=token secret/occitan/synapse-admin-token >/dev/null`;
   - **must all be denied (403)**: `bao kv get secret/occitan/gardian-root-token`, `bao kv get secret/occitan/gardian-api-key`,
     `bao kv get secret/occitan/anthropic`, `bao kv get secret/_gardian/tokens/by-id/x`, `bao kv list secret/`, `bao kv list secret/occitan`,
     and any write: `bao kv put secret/occitan/synapse-admin-token x=y` (against a scratch path, never a real secret);
   - **identity binding**: a login as the `default` ServiceAccount (any pod without `serviceAccountName`) against role `charradissa-provisioner`,
     and a login as `charradissa-provisioner` against role `guilhem` (if that role exists), must both be refused.
   Record the results on Gardian#12.
6. `bao auth list` shows `kubernetes/`.

## Rollback (in this order)
1. Revert any client that logs in with these roles (the C5 Charradissa wiring) so nothing depends on them.
2. `bao policy delete provisioner-read` (and `gardian-token-store` / `gardian-read` only if nothing else uses them: Gardian may), as root.
3. `bao auth disable kubernetes` removes the method, its config and every role.
4. Set `openbaoKubernetesAuth.enabled` back to `false`: the ClusterRoleBinding disappears and the OpenBao pod returns to the default ServiceAccount.
   That restarts it: confirm it comes back sealed-then-unsealed (`bao status` shows `Sealed false`) before declaring done.

## Not covered / caveats
- Offline tests use stubs: they prove the script's arguments, idempotence and token handling, not that OpenBao accepts them.
  Step 5 is the real test.
- The `guilhem` role is only created when the policy `consumer-guilhem-read` exists (Caissa#86); the script will not give it a wider one.
- Policies are versioned in `deploy/openbao/policies/*.hcl.tmpl` and all three (`provisioner-read`, `gardian-token-store`, `gardian-read`) are applied by the bootstrap; only `provisioner-read` is attached to a role. Switching Gardian's `BAO_TOKEN` to a scoped token is Caissa#87/#101.
