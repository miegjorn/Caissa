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

## Not live yet: the dispatch path
Fondament changing without a Caissa push should rebuild and re-pin the image. That path (`repository_dispatch`, event `fondament-updated`) is
**not enabled**: it has open design questions (serializing across the `build` job, a dispatch must touch only the guilhem pins and not the caissa
image pins, and the image's Caissa binary must come from `caissa:sha-<caissa7>`, not `caissa:latest`). `scripts/helm-check.sh` fails if a
`repository_dispatch` trigger appears before that design is agreed. Contract once enabled: the event carries no payload that any step reads.
