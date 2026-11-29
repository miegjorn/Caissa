# pin-image: ordered, race-safe image pin (Caissa#163)

Replaces the inline `update-caissa` jobs in the service repos. It pins one scalar in a Caissa values file, **never overwrites a
newer pin**, and survives a lost push race. Merges that land within a minute otherwise finish in any order, and an older
image can overwrite a newer pin (this happened with Farga: three pins out of order, the cluster pinned the oldest code).

## What it does
1. Each attempt starts from Caissa's current `main` (`fetch` + `reset --hard`), so a lost push race loses no edit.
2. Ordering guard: compares the currently pinned commit with this build through the service repo's compare API.
   `ahead` or `identical` pins; `behind` or `diverged` leaves the pin alone (exit 0). **An unknown pinned commit fails the job and
   overwrites nothing** (set `allow-unknown-pin: true` only for the first pin of a placeholder).
3. A missing or renamed key fails; a key is never created. The edit is verified after writing, and only that one line changes
   (comments, quotes and layout are untouched; no `yq` needed on the runner).
4. Pushes with a bounded retry (default 5 attempts, backing off).

## Use it
Check out Caissa **into a subdirectory** and use the action from that checkout, so no cross-repo action access setting is needed
and the action version is the one on Caissa's `main`:

```yaml
  update-caissa:
    runs-on: ubuntu-latest
    needs: build
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    # No `concurrency:` group here, on purpose (see "Concurrency" below).
    steps:
      - uses: actions/checkout@v4
        with:
          repository: miegjorn/Caissa
          token: ${{ secrets.MIEGJORN_CI_TOKEN }}
          ref: main
          path: caissa
      - uses: ./caissa/.github/actions/pin-image
        with:
          working-directory: caissa
          values-file: deploy/charts/occitan/values.yaml
          values-path: farga.imageTag
          commit-scope: farga
          # service-repo, sha and github-token default to this repo, this commit and github.token
```

`github.token` must be able to read the service repo's commits (it can, for the workflow's own repo).
The push uses the credentials the Caissa checkout was made with (`MIEGJORN_CI_TOKEN`).

For a pin that is part of a longer value (for example Fondament's guilhem sandbox image) set `value-template`, with `%s` for the
7-character sha: `ghcr.io/miegjorn/caissa-sandbox:guilhem-sha-%s`. The pinned sha is read back out of the current value.

## Moving a repo over
Each service repo's session replaces its inline job with the snippet above (Gardian, Charradissa, Fondament and Corrier first;
nervi pins in its own repo and follows). Drop any `concurrency` block the old job had.

## Concurrency: do not add a group
The action is safe when several pin jobs overlap, and a `concurrency` group on the calling job can make things worse:
- Every attempt starts from Caissa's current `main` and re-runs the ancestry check, so overlapping jobs converge on the newest pin in
  either order: if the older job pushes first, the newer one is rejected, retries, sees `ahead` and pins; if the newer pushes first, the
  older one's retry sees `behind` and leaves it alone.
- GitHub keeps only **one pending job per group** and replaces it with the newest arrival. A late-arriving older job can therefore
  replace a pending newer one, and the newer pin never runs; the guard cannot help a job that does not run.
- The limit that remains is the push retry: pushes to Caissa `main` from every repo contend, and the retry is bounded (`attempts`,
  default 5). For a busy repo set `attempts: 10`. A job that exhausts them fails loudly; re-run it.

(An earlier version of this README required a group. It was wrong, and it was found by Fondament's review of its own workflows.)

## Tests
`scripts/test-pin-image-action.sh` (run by `scripts/helm-check.sh`) uses a bare repository and a stub `gh`.

## History
The first real run (Gardian, `update-caissa`) failed to load the manifest: a plain `description:` scalar contained `: ` and was a
YAML syntax error ("Mapping values are not allowed in this context", line 20). The failure was closed (no pin was written). Caissa's
test drove `pin.sh` directly and never loaded `action.yml`, so nothing caught it. `scripts/helm-check.sh` now parses every YAML file
under `.github/` (workflows and action manifests) with Helm's YAML parser, so a syntax error fails the Helm check. That check proves
the manifest parses, not that GitHub accepts every expression in it: the first adopter run is still the real test.
