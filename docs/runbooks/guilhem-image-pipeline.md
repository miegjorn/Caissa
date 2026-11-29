# The guilhem sandbox image: who builds it, how it is tagged, how it is pinned (Caissa#172)

## What is in the image
The persona (generated from the Fondament definition), the Fondament definitions, the sandbox files (entrypoint, sidecar, validators) and the
`caissa` binary, copied from a caissa image (below). Amassada, Corrier and nervi are checked out only as **compile inputs for the throwaway builder** that
runs `caissa build`; nothing of theirs is in the image except through the caissa binary. So a rebuild for a Fondament change picks up the new
Fondament, and cannot pick up newer Amassada, Corrier or nervi code.

## Single writer
Caissa's `build.yml` (`build-guilhem` job) is the only writer of the guilhem image and of its pins (`deploy/charts/guilhem`, `component-agents`
and the dispatcher `agentImage`); `build-guilhem-dispatch.yml` is its manual companion for Fondament-only changes. Fondament's own
`build-guilhem.yml` used to build and pin the same tag from a different base; that is being retired (below).

## The tag
`guilhem-sha-<caissa7>-<fondament7>`: the first seven characters of the Caissa commit and of the Fondament commit the image was built from. A
Fondament-only change therefore gives a new tag, so the pin changes and Guilhem rolls. One script derives and validates both
(`scripts/guilhem-tag.sh`, used by both workflows, tested by `scripts/test-build-guilhem-tag.sh`), and the same full shas go to the pin step
(`scripts/ci-pin-images.sh <caissa-sha> <fondament-sha>`), so the tag pushed and the tag pinned cannot differ. An empty or malformed sha fails the build.

**The tag is never overwritten.** The image is not reproducible (Claude Code and the SDK are installed unpinned), so re-running for the same commits
would replace the tag with a different image while the pin diff is empty and nothing rolls (the charts use `IfNotPresent`). Both workflows ask the
registry first (`scripts/image-tag-exists.sh`); if the tag exists they skip the build and the push and go straight to the idempotent pin. A registry
error other than "not found" fails the step instead of guessing.

## The binary inside the image
`build.yml` builds the guilhem image `FROM ghcr.io/miegjorn/caissa:sha-<caissa7>`, the image its own `build` job just pushed
(`caissa build guilhem --caissa-image ...`), so the sha in the tag identifies the binary inside. Pull requests push no caissa image and keep `:latest`.

## Ordering
- Runs on `main` of `build.yml` are serialized at **workflow** level (group `build-caissa-main`, never cancelled): arrival order is push order, and a
  replaced pending run is always older, its changes being in the newer commit. A job-level group would be entered in `build`-finish order and could
  drop a newer pending guilhem job. Anything not on `main` (pull requests, a `workflow_dispatch` from a branch) gets its own group.
- The pin step's guard compares the Caissa commit only (the `caissa` image pin, a commit of this repository): an older Caissa build never
  overwrites a newer pin, even if it carries a newer Fondament sha.

## Transition
While Fondament's stopgap (the pin action with `allow-unknown-pin`) still writes plain `guilhem-sha-<fondament7>`, nothing gets stuck: Caissa's
guard never reads the guilhem tag, and the next Caissa pin replaces whatever value is there (plain or combined) in all three files. Fondament's
action fails closed (no pin written) if `allow-unknown-pin` is removed before it stops pinning.

## Rebuilding for a Fondament change: `build-guilhem-dispatch.yml`
For a Fondament change with no Caissa push. **Manual (`workflow_dispatch`) only for now.**
- The base is the commit of the currently pinned caissa image (`tickPoller.imageTag`, read by `scripts/guilhem-dispatch-base.sh`), not main's HEAD
  (usually a bot pin commit with no image). The build checks that commit out, so the Dockerfile, the staged files and the binary agree, takes
  Fondament at `main` now, and builds `FROM caissa:sha-<base7>`. Tag: `guilhem-sha-<base7>-<fondament7>`. The scripts are copied from `main` before
  the base checkout (an older base may not have them) and run from the copies.
- It pins **only** the three guilhem tags (`ci-pin-images.sh --guilhem-only`): the `caissa` image pins do not move. **Note:** the dispatcher
  Deployment also reads the guilhem tag as `AGENT_IMAGE`, so it rolls too (and so do `component-agents`); nothing else does.
- **Stale base:** if the pinned caissa image moved while this ran, the pin step fails with "stale base" and pins nothing (it re-checks inside its
  push retry loop). Re-run it, it will use the new base. Re-run it also after a push build that ran during your dispatch (see the residual below).
- It fails closed until a push build that includes the `--caissa-image` change (#176) has pinned a caissa image (true today): the base image
  must exist.
- Serialized on its own (group `build-guilhem-dispatch`, never shared with `build.yml`; non-main runs get a group of their own), main only,
  60-minute timeout, read-only `GITHUB_TOKEN`, and it reads no event payload or input.

## Known residual
A push build that **started before** a Fondament change (so it checked out the older Fondament) and finishes after a dispatch rebuild has pinned will
pin its older Fondament over the dispatch's newer one, together with its newer Caissa. Neither image is a superset. It self-heals at the next push build,
or re-run the dispatch after such a build (it then bases on the new Caissa). It is not guarded: a guard would need a compare on a second repository
and would pin a tag that no image has.

## Not live yet: the Fondament sender
Fondament sending `repository_dispatch` (event `fondament-updated`) to trigger the rebuild is **not enabled**. It is added after a real manual run
of the workflow above, with its own review, as a trigger on `build-guilhem-dispatch.yml` only. Until then `scripts/helm-check.sh` fails if any
workflow has a `repository_dispatch` trigger. Contract once enabled: the event carries no payload that any step reads.
