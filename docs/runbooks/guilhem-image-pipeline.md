# The guilhem sandbox image: who builds it, how it is tagged, how it is pinned (Caissa#172)

## Single writer
Caissa's `build-guilhem` job is the only writer of the guilhem image and of its pins (`deploy/charts/guilhem`, `component-agents` and the
dispatcher `agentImage`). It checks out Fondament, Amassada, Corrier and nervi at `main` when it starts and runs `caissa build guilhem
--fondament-path ../Fondament`, so the image carries all five mains as of that moment. Fondament's own `build-guilhem.yml` used to build and
pin the same tag from a different base; that is being retired (below).

## The tag
`guilhem-sha-<caissa7>-<fondament7>`: the first seven characters of the Caissa checkout's HEAD and of the Fondament checkout's HEAD that
this image was built from. A Fondament-only change therefore gives a new tag, so the pin changes and Guilhem rolls. One step derives both
and validates them (`scripts/test-build-guilhem-tag.sh` runs that exact step), and the same full shas go to the pin step
(`scripts/ci-pin-images.sh <caissa-sha> <fondament-sha>`), so the tag pushed and the tag pinned cannot differ. An empty or malformed sha fails the build.

## Ordering
The pin step's guard compares the Caissa commit only (the `caissa` image pin, a commit of this repository): an older Caissa build never
overwrites a newer pin, even if it carries a newer Fondament sha (the Fondament change then rides the next Caissa build). Builds on `main` are
serialized by a concurrency group; anything not on `main` (pull requests, a `workflow_dispatch` from a branch) has its own group.

## Transition
While Fondament's stopgap (the pin action with `allow-unknown-pin`) still writes plain `guilhem-sha-<fondament7>`, nothing gets stuck: Caissa's
guard never reads the guilhem tag, and the next Caissa pin replaces whatever value is there (plain or combined) in all three files. Fondament's
action fails closed (no pin written) if `allow-unknown-pin` is removed before it stops pinning.

## The binary inside the image
`build.yml` builds the guilhem image `FROM ghcr.io/miegjorn/caissa:sha-<caissa7>`, the image its own `build` job just pushed
(`caissa build guilhem --caissa-image ...`), so the sha in the tag identifies the binary inside. Pull requests push no caissa image and keep `:latest`.

## Rebuilding for a Fondament change: `build-guilhem-dispatch.yml`
For a Fondament change with no Caissa push. **Manual (`workflow_dispatch`) only for now.**
- The base is the commit of the currently pinned caissa image (`tickPoller.imageTag`), not main's HEAD (usually a bot pin commit with no
  image). The build checks that commit out, so the Dockerfile, the staged files and the binary agree, and takes Fondament, Amassada, Corrier
  and nervi at `main` now. Tag: `guilhem-sha-<base7>-<fondament7>`.
- It pins **only** the three guilhem tags (`ci-pin-images.sh --guilhem-only`): the `caissa` image pins (dispatcher, tick poller, minters,
  matrixBootstrap) do not move, so nothing but what shares the guilhem image rolls.
- **Stale base:** if the pinned caissa image moved while this ran, the pin step fails with "stale base" and pins nothing. Re-run it (it will
  use the new base). A normal Caissa push build already brings the Fondament main of its own start.
- Serialized on its own (group `build-guilhem-dispatch`, never cancelled), main only, and it reads no event payload or input.

## Not live yet: the Fondament sender
Fondament sending `repository_dispatch` (event `fondament-updated`) to trigger the rebuild is **not enabled**. It is added after a real
manual run of the workflow above, with its own review, as a trigger on `build-guilhem-dispatch.yml` only. Until then `scripts/helm-check.sh`
fails if any workflow has a `repository_dispatch` trigger. Contract once enabled: the event carries no payload that any step reads.
