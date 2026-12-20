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

The verbs measured are `version` (script parse and start-up, almost no
spawns), `api-refresh`, `status`, `doctor --json` and `apply --dry-run`. The
fixture carries a stub XMRig executable so `apply --dry-run` plans the apply
instead of stopping at the missing build. `doctor --json` exits 1 on the
fixture because it reports findings; it still runs to completion. The control
arm is the tree after #818 (one `jq` pass for plain config keys, `${k,,}`
instead of `tr`, one control-history build, one tail pass); the baseline arm
is its parent, `069c359`. Both run in one interleaved session through
`--script`/`--label` pairs, and the raw file records the commit of each arm.

## Fixture run, container (this script)

Raw rows: `results/refresh-fixture-container.tsv`. A Linux container on an
otherwise idle 8-core host, warm cache, 7 measured repetitions after 1
discarded warm-up, arms interleaved. Median (spread = max minus min).

| Verb | Arm | Wall s | CPU s | Peak RSS KiB | Programs started | of which `jq` |
|---|---|---|---|---|---|---|
| `api-refresh` | pre-#818 | 0.631 (0.029) | 0.702 (0.032) | 12032 | 257 | 120 |
| `api-refresh` | control, #818 | 0.239 (0.007) | 0.282 (0.008) | 12048 | 88 | 52 |
| `status` | pre-#818 | 0.477 | 0.504 | 12076 | 183 | 80 |
| `status` | control, #818 | 0.145 | 0.159 | 12024 | 41 | 32 |
| `apply --dry-run` | pre-#818 | 0.501 | 0.531 | 12084 | 198 | 84 |
| `apply --dry-run` | control, #818 | 0.174 | 0.189 | 12060 | 56 | 36 |
| `doctor --json` | pre-#818 | 0.220 | 0.230 | 12076 | 85 | 38 |
| `doctor --json` | control, #818 | 0.202 | 0.212 | 12084 | 68 | 38 |
| `version` | pre-#818 | 0.053 | 0.055 | 12060 | 18 | n/a |
| `version` | control, #818 | 0.032 | 0.033 | 12052 | 3 | n/a |

The cheap shell fix cuts a refresh tick from 257 to 88 programs and from 0.70
to 0.28 CPU-seconds (about 2.5 times), and `status` and `apply --dry-run` by
about 3 times. `doctor --json` barely moves because its spawns were not the
ones #818 removed. Peak RSS is flat at about 12 MiB: it is the largest single
process the verb starts, which is the Bash interpreter, so the shell's memory
is not what a port would save.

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
`docs_replay` driver, which measures `version`, `api-refresh`, `status`, `doctor --json`
and `apply --dry-run` in the disposable guest (three measured repetitions,
one warm-up, warm cache). The raw output and the job id are recorded here
when the job completes.

## Rig-class host

Pending: a `rigforge/tier4-e2e` job with `--phases refresh-baseline` on the
head of this change measures the same five verbs on a borrowed rig-class host
(five measured repetitions, one warm-up, warm cache). The raw output and the
job id are recorded here when the job completes. Earlier rig readings from
the #704 audit (a 96-thread host mining on every thread, systemd CPU
accounting over 40 runs) put one pre-#818 tick at a mean of 2.54 CPU-seconds,
about 17% of one core at one run per 15 seconds; that figure includes
contention with the miner and is not comparable to the fixture numbers.

## Interpreter startup versus spawns

`version` loads and parses the script and starts almost nothing, so it is the
start-up floor. On the control arm a tick costs 0.282 CPU-seconds against
0.033 for `version`: about 12% is interpreter start-up and parse, about 88%
is the work after it, which is 88 started programs (52 of them `jq`) plus the
shell's own string work. Before #818 the floor was 0.055 of 0.702, about 8%.
The script times whole verbs, not individual spawns, so it cannot split the
88% between `jq`, the other programs and in-shell work; the `jq` count is the
only per-program figure it reports.

## Daily cost

At one tick per 15 seconds there are 5,760 ticks a day. On the fixture the control arm costs
0.282 CPU-seconds per tick, about 27 CPU-minutes a day, against 67 for the
pre-#818 arm; but a mining rig's real cost
includes contention with the miner, which only the rig-class run measures.
No hashrate impact is claimed by this report.
