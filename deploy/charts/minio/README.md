# minio chart (Fondament registry S3 store)

S3-compatible object storage for the Fondament registry (bucket `fondament-registry`), plus a bucket-init Job.

## The images are a third-party fork and a stop-gap

The official MinIO images are **no longer pullable**: Docker Hub `minio/minio` and `minio/mc` answer
`denied: requested access to the resource is denied`, and `quay.io/minio/*` has no manifests (checked with
`docker manifest inspect`, with working controls on both registries; Caissa#96).

The chart therefore defaults to **`pgsty/minio` and `pgsty/mc`, a community-maintained fork of upstream MinIO**
(Docker Hub description: "Community-maintained fork of minio/minio"):

| Value | Default |
|---|---|
| `image` + `imageTag` | `pgsty/minio` : `RELEASE.2026-08-04T00-00-00Z@sha256:b6bfe723...` |
| `mcImage` + `mcImageTag` | `pgsty/mc@sha256:b532278b...` (`mcImageTag` empty: pinned by digest) |

- It is **not run or audited by us**, and the client identifies itself as "Silo object storage client, based on MinIO
  technology". It stores the Fondament registry, so treat this as **temporary**.
- Both are pinned by the multi-arch **image index digest**, so a retag upstream cannot change what runs and amd64 and arm64
  nodes both work. `pgsty/mc` only publishes `latest*` tags, which is why it has no version tag.
- **Long-term replacement: Garage, tracked in Caissa#102.**

Re-resolve a digest (no pull needed): `docker buildx imagetools inspect pgsty/minio:<tag>` and read `Digest:`.

## Overriding

Set all four values (for example in the ArgoCD app's `helm.values`) to use any other image. `imageTag` and `mcImageTag` may be
empty when the image reference already contains `@sha256:...`.

## What was verified (and what was not)

On a developer machine with local Docker, using the exact pinned references: both images pull; `minio --version` and
`mc --version` run; the chart's server command (`minio server /data --console-address :9001`) answers
`/minio/health/ready` with HTTP 200; the `mc` image has a shell and the chart's bucket-init commands
(`mc alias set` then `mc mb --ignore-existing`) create the bucket and are idempotent on a second run; an S3 put/get/list on the
bucket round-trips. **Not verified:** a pull by the kind nodes' own containerd, and the Fondament registry's S3 client against this
server. Run the chart on the cluster and check the bucket-init Job completes.
