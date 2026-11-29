# Which commit is a running caissa image?

Tracking: Caissa#121. The lean `ghcr.io/miegjorn/caissa` image (tick-poller, Farga token minter, matrix bootstrap, guilhem sidecars)
used to float on `:latest`. CI (`build-guilhem` in `.github/workflows/build.yml`) now pins it to `sha-<short>` in the chart values
(`scripts/pin-caissa-image.sh`) right after pushing the image, so `values.yaml` on `main` says what runs.

- From a pod: `kubectl get pod <pod> -o jsonpath='{.status.containerStatuses[*].imageID}'` gives the digest actually running.
- Digest -> commit: new images carry `org.opencontainers.image.revision` (the build now passes the metadata action's labels):
  `docker buildx imagetools inspect ghcr.io/miegjorn/caissa@sha256:<digest> --format '{{json .Image}}'` and read the label. Older
  images have no label: list the package versions (`gh api /orgs/miegjorn/packages/container/caissa/versions`) and match the digest
  to the `sha-<short>` tag.
- An image only exists for a commit if `build` ran: it is path-filtered (src, caissa-cli, Cargo, Dockerfile, sandbox), so a
  deploy-only commit has no image of its own; the pin always names the commit that built it.
