# Refresh tick and verb baseline (#704)

Committed measurement for the Rust port decision in #669. The script is
`tests/measure-refresh-baseline.sh`; its unit checks are
`tests/test-measure-refresh-baseline.sh`. The rig run is the `refresh-baseline`
phase of `tests/e2e-pithead.sh`; the KVM guest run is a step in
`tests/docs_replay.py`. This report records only runs of that script, plus the
earlier baseline and control-arm numbers cited from #818 and #847 where the
script did not exist.

## Method

One fixture, the same inputs in every arm: two pools, 20 control outcome
files, a stubbed XMRig API, and `systemctl`, `journalctl`, `dmidecode`, `ip`
and `lscpu` stubbed to fail, so no host state leaks in. Each run measures
wall time, user plus system CPU time, peak resident set of the largest
waited-for child, and the count of external programs started through a PATH
of logging wrappers (including the `jq` subset). Arms are interleaved
repetition by repetition, one warm-up repetition is discarded, and at least
five measured repetitions are reported as median with spread (max minus min).
The default cache state is warm: the fixture files exist before the warm-up
and the page cache is not dropped. `--cold` drops the page cache before each
measured repetition and needs root; no cold run is claimed here. CPU time and
peak RSS come from child resource accounting, so peak RSS is the largest
single child's peak, not a sum over the tree.

The verbs measured are `api-refresh`, `status`, `doctor --json` and
`apply --dry-run`. The control arm is the current `develop` tree, which
already contains the cheap shell fix of #818 (one `jq` pass for plain config
keys, `${k,,}` instead of `tr`, one control-history build, one tail pass).
The pre-#818 baseline is not re-measured by this script; the numbers below
for it come from the #818 and #847 records on the same fixture shape.

## Baseline and control arm (container, from #847)

Interleaved in one container session, medians of 45 idle ticks and 32 ticks
under four busy loops. Ratios are the point; the machine was busy, so read
the ratios, not the milliseconds.

| Variant | Programs started | CPU per tick, idle | CPU per tick, busy |
|---|---|---|---|
| `develop` before #818 | 285 | 405 ms | 708 ms |
| #818 (control arm) | 100 | 182 ms | 293 ms |

The #847 record also timed single-process stand-ins on the same inputs at
about 45 to 50 times less CPU in Rust and C and about 30 times in Go; those
stand-ins skip checks the shell makes, so they are a ceiling, not a product.

## KVM guest

Pending: a `rigforge/tier4-kvm` job on the head of this change runs the
`docs_replay` driver, which measures `api-refresh`, `status`, `doctor --json`
and `apply --dry-run` in the disposable guest (three measured repetitions,
one warm-up, warm cache). The raw output and the job id are recorded here
when the job completes.

## Rig-class host

Pending: a `rigforge/tier4-e2e` job with `--phases refresh-baseline` on the
head of this change measures the same four verbs on a borrowed rig-class host
(five measured repetitions, one warm-up, warm cache). The raw output and the
job id are recorded here when the job completes. Earlier rig readings from
the #704 audit (a 96-thread host mining on every thread, systemd CPU
accounting over 40 runs) put one pre-#818 tick at a mean of 2.54 CPU-seconds,
about 17% of one core at one run per 15 seconds; that figure includes
contention with the miner and is not comparable to the fixture numbers.

## Interpreter startup versus spawns

Pending the guest and rig runs. The script reports the `jq` share of
external spawns per tick, and a `version` run can be taken as an
interpreter-and-parse proxy by running the script with a single arm and
comparing verb timings; until those runs land, the split between
interpreter startup and `jq` and other spawns is not claimed.

## Daily cost

At one tick per 15 seconds there are 5,760 ticks a day. The fixture CPU
figures above are per tick on idle and busy hosts; multiplying a fixture
median by 5,760 gives the fixture's daily CPU, but a mining rig's real cost
includes contention with the miner, which only the rig-class run measures.
No hashrate impact is claimed by this report.
