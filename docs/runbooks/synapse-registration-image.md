# Synapse's generate-registration image (Caissa#160)

Synapse's `generate-registration` init container runs `charradissa-daemon --generate-registration` from the Charradissa image. It used
to follow `charradissa.imageTag`, which Charradissa's CI rewrites on every merge, so every Charradissa pin changed Synapse's pod
template and rolled Synapse (about a minute, Element sessions dropped).

It now uses its own value, **`synapse.registrationImageTag`**, which is **required** (no fallback to `charradissa.imageTag`: a blank
value fails the render, so the coupling cannot silently come back). CI never writes it. A Charradissa pin now rolls only the
Charradissa pod.

## When to bump it
Only in the PR that changes what `--generate-registration` outputs (the namespace regexes, the appservice `url`, `sender_localpart`,
the registration id). Set it to the Charradissa tag that contains the change. Expect **one** Synapse roll when that PR merges.
If the registration output has not changed, leave it alone: the registration file is regenerated at every Synapse start from the
config and tokens anyway, and an older generator that emits the same file is correct.

## Check
`scripts/helm-check.sh` asserts that the init image follows `synapse.registrationImageTag` and is a `sha-` tag, that changing
`charradissa.imageTag` leaves the Synapse Deployment byte-identical, and that an empty value fails the render.

## Verified live
After this landed (Caissa#171), the first Charradissa pin made by the shared pin action (`6ebd4f7`, `sha-35fec1f`) rolled only Charradissa
(new pod `charradissa-9cf957fdd-jwwjz`, 1/1). Synapse's pod `synapse-6996d9ff64-dltwx` did not change (156 minutes old, no restart) and its
init container still ran `charradissa:sha-0e74c42`, pinned independently by `synapse.registrationImageTag`. No Element session was dropped.
