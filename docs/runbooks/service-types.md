# Service types for synapse and element (Caissa#132)

`synapse.service.type` and `element.service.type` (default `LoadBalancer`, the previous hard-coded value) choose the type of the `synapse` and
`element` Services in `occitan-system`. Allowed: `LoadBalancer`, `ClusterIP`, `NodePort`; anything else fails the render.

## Why
On kind a `LoadBalancer` Service never gets an external address, so ArgoCD reports it `Progressing` forever. The chart already keeps these
Services in the last sync wave so nothing waits on them; `ClusterIP` or `NodePort` makes them Healthy and removes the need for an ArgoCD health override.

## What changes on the cluster, exactly
- **Merging the chart change alone changes nothing**: the default is the old value and the render is byte-identical (checked by `helm-check`). No pod rolls and
  no Service is touched.
- **Setting a value** rewrites that one Service object's `spec.type`. It does **not** restart any pod: Synapse and Element keep running, their sessions
  stay up, and nothing is re-created unless ArgoCD has to replace the Service (below).
- `kubectl port-forward svc/synapse` and `svc/element` work with every type: a port-forward targets the Service's port, not its external address. The existing
  Windows Element port-forwards are unaffected. In-cluster DNS names and ports do not change. Anything that used the LoadBalancer's external address
  (none on kind, where it never had one) would lose it.
- **Not verified on a live cluster:** Kubernetes normally drops the allocated `nodePort`s itself when a Service moves from `LoadBalancer` to `ClusterIP`.
  If ArgoCD reports an error on the Service after the change, replace just that Service (`Replace=true` sync option on it, or delete and let ArgoCD
  recreate it): the Service is stateless, the ClusterIP changes, and clients resolve it by name.
