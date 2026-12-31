# Refresh tick and verb baseline (#704)

Committed measurement for the Rust port decision in #669. The script is
`tests/measure-refresh-baseline.sh`; its unit checks are
`tests/test-measure-refresh-baseline.sh`. The rig run is the `refresh-baseline`
phase of `tests/e2e-pithead.sh`; the KVM guest run is a step in
`tests/docs_replay.py`. This report records only runs of that script, plus the
earlier baseline and control-arm numbers cited from #818 and #847 where the
script did not exist. The raw rows that it names are in the repository, not in the release archives.

## Method

One fixture, the same inputs in every arm: two pools, 20 control outcome
files, a stubbed XMRig API and executable, and `systemctl`, `journalctl`,
`dmidecode`, `ip` and `lscpu` stubbed to fail, to keep host state out. The harness sets
`RIGFORGE_IMPL=bash`, so every number is the Bash implementation, and
`RIGFORGE_TEST_OVERRIDES=1`, without which `rigforge.sh` drops the path
overrides, and points every host path they cover (sysfs, `/proc`, DMI,
systemd, fstab, limits, GRUB and module files) at the fixture. Each raw file
carries a `miner` line: whether `pgrep` saw an `xmrig` process before and
after the measurement, from where the harness ran. Inside a container it
sees only the container's own processes, so it says nothing about the host.
Each (arm, verb) repetition is two runs of the same command. The timed run
has no wrappers on `PATH` and reports wall time, user plus system CPU time
and peak resident set. The counting run puts logging wrappers on `PATH` and
reports how many programs from a fixed list of 50-odd names (`jq`, `tr`,
`awk`, `sed`, `grep`, `date`, `curl`, `seq`, `timeout`, `openssl` and so on)
were started. The count is a lower bound: a program outside the list, or one
called by absolute path, is not counted. Wrapping costs one extra `sh` per
program, which is why the timed run does not use it.

Arms are interleaved repetition by repetition, and both the arm order and
the verb order rotate each repetition so no arm always runs first. One
warm-up repetition is discarded and at least five measured repetitions are
reported as median with spread (max minus min). The default cache state is
warm: the fixture exists before the warm-up and the page cache is not
dropped. `--cold` drops the page cache before every measured run and needs
root; no cold run is claimed here. Peak RSS is the `%M` of GNU
`/usr/bin/time` around the verb, so it is the largest process in the
verb's tree and not the measuring harness; a host without `/usr/bin/time`
reports it as unavailable. CPU time is the harness's child accounting and
includes `time` itself, well under a millisecond. The raw file records the
commit of each arm, with `-dirty` when `rigforge.sh`, `util/`, `VERSION` or
the harness differed from it.

The verbs are `version` (script parse and start-up, almost no spawns),
`api-refresh`, `status`, `doctor --json` and `apply --dry-run`. `doctor
--json` exits 1 on the fixture because it reports findings; it still runs
to completion. Three arms run in one session through `--script`/`--label`
pairs: `pre-818` is `069c359`, the parent of #818; `post-818` is `1743689`,
the merge of the cheap shell fix of #818 (one `jq` pass for plain config
keys, `${k,,}` instead of `tr`, one control-history build, one tail pass),
which is the control arm; `develop` is the tree this change was measured
on, to show nothing since has moved the numbers.

## Fixture run, container (this script)

Raw rows: `results/refresh-fixture-container.tsv`. A Linux container on an
8-core host, warm cache, 7 measured repetitions after 1
discarded warm-up, three arms interleaved. Median, with the spread in
brackets.

| Verb | Arm | Wall s | CPU s | Peak RSS KiB | Counted programs | of which `jq` |
|---|---|---|---|---|---|---|
| `api-refresh` | pre-818 | 0.525 (0.021) | 0.593 (0.024) | 7684 | 256 | 120 |
| `api-refresh` | post-818 | 0.207 (0.007) | 0.240 (0.010) | 7656 | 87 | 52 |
| `api-refresh` | develop | 0.210 (0.011) | 0.245 (0.010) | 8088 | 87 | 52 |
| `status` | pre-818 | 0.390 (0.016) | 0.431 (0.018) | 6824 | 183 | 80 |
| `status` | post-818 | 0.124 (0.006) | 0.137 (0.008) | 6836 | 41 | 32 |
| `status` | develop | 0.128 (0.008) | 0.142 (0.007) | 7196 | 41 | 32 |
| `apply --dry-run` | pre-818 | 0.415 (0.027) | 0.458 (0.031) | 7604 | 196 | 84 |
| `apply --dry-run` | post-818 | 0.146 (0.009) | 0.163 (0.010) | 7684 | 54 | 36 |
| `apply --dry-run` | develop | 0.149 (0.005) | 0.167 (0.006) | 8060 | 54 | 36 |
| `doctor --json` | pre-818 | 0.169 (0.013) | 0.179 (0.012) | 6852 | 75 | 37 |
| `doctor --json` | post-818 | 0.155 (0.012) | 0.164 (0.013) | 6836 | 60 | 37 |
| `doctor --json` | develop | 0.161 (0.010) | 0.168 (0.011) | 7100 | 60 | 37 |
| `version` | pre-818 | 0.043 (0.003) | 0.045 (0.004) | 6692 | 18 | 0 |
| `version` | post-818 | 0.027 (0.006) | 0.027 (0.004) | 6824 | 3 | 0 |
| `version` | develop | 0.030 (0.001) | 0.031 (0.001) | 7220 | 3 | 0 |

The cheap shell fix cuts a refresh tick from 256 to 87 counted programs and
from 0.59 to 0.24 CPU-seconds (about 2.5 times), `status` by about 3 times
and `apply --dry-run` by about 2.8 times. `doctor --json` moves only about
8% because its spawns were mostly not the ones #818 removed. `develop` is
slightly above the post-#818 arm on every verb (up to 5 ms of CPU and
0.4 MiB of peak RSS), far less than #818 removed. Peak RSS is 6.5 to 8 MiB for
every arm and verb: the largest process a verb starts is the Bash
interpreter, so memory is not where a port would save anything on the shell
side; a compiled replacement's own peak is a separate measurement.

## Earlier baseline and control arm (container, from #847)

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

Raw rows: `results/refresh-kvm-guest.tsv`, from `rigforge/tier4-kvm` job 5436
at `78f7a55`. The documented clone in the guest checks out the released tag,
so the `docs_replay` driver fetches the commit under test into a second
directory after setup has installed `jq`, and measures there. Single arm,
warm cache, 5 measured repetitions after 1 discarded warm-up, no `xmrig`
process running. Median, with the spread in brackets. The measurement step
passed; the job as a whole failed in a later check that also fails on
`develop` (#964).

| Verb | Wall s | CPU s | Peak RSS KiB | Counted programs | of which `jq` |
|---|---|---|---|---|---|
| `version` | 0.071 (0.002) | 0.072 (0.003) | 10112 | 3 | 0 |
| `api-refresh` | 0.416 (0.032) | 0.483 (0.036) | 11008 | 87 | 52 |
| `status` | 0.258 (0.004) | 0.285 (0.006) | 9984 | 41 | 32 |
| `doctor --json` | 0.315 (0.002) | 0.330 (0.004) | 10112 | 60 | 37 |
| `apply --dry-run` | 0.298 (0.006) | 0.332 (0.007) | 11008 | 54 | 36 |

## Rig-class host

Raw rows: `results/refresh-rig-class.tsv`, from `rigforge/tier4-e2e` job 5481
at `32e2a48` (phase `refresh-baseline`, passed). A borrowed rig-class host,
single arm (the tree under test, which contains #818), warm cache, 5 measured
repetitions after 1 discarded warm-up, fixture inputs. An `xmrig` process was
running both before and after the measurement, so these times were taken on a
host that was not idle. Median, with the spread in brackets.

| Verb | Wall s | CPU s | Peak RSS KiB | Counted programs | of which `jq` |
|---|---|---|---|---|---|
| `version` | 0.110 (0.014) | 0.106 (0.002) | 9216 | 3 | 0 |
| `api-refresh` | 0.716 (0.052) | 0.767 (0.022) | 9588 | 87 | 52 |
| `status` | 0.436 (0.016) | 0.458 (0.007) | 9720 | 41 | 32 |
| `doctor --json` | 0.626 (0.185) | 0.532 (0.012) | 9780 | 60 | 37 |
| `apply --dry-run` | 0.504 (0.024) | 0.522 (0.008) | 9984 | 54 | 36 |

The counted programs match the container and guest runs. CPU time is about
3 times the container's per verb; this run cannot separate the host's cores
from the running miner as the cause. The start-up floor is 0.106 of 0.767
CPU-seconds, about 14% of a tick. A tick costs 0.77 CPU-seconds here, about
74 CPU-minutes a day at one tick per 15 seconds. The earlier audit reading (a
96-thread host mining on every thread, systemd CPU accounting over 40 runs)
put one pre-#818 tick at a mean of 2.54 CPU-seconds, about 17% of one core;
it used a live rig's inputs, so it is not comparable to the fixture numbers.
The pre-#818 arm was not run on the rig.

## Interpreter startup versus spawns

`version` loads and parses the script and starts almost nothing, so it is the
start-up floor. On the post-#818 arm a tick costs 0.240 CPU-seconds against
0.027 for `version`: about 11% is interpreter start-up and parse, and about
89% is the work after it, which is 87 counted programs (52 of them `jq`) plus
the shell's own string work. Before #818 the floor was 0.045 of 0.593, about
8%. The script times whole verbs, not individual spawns, so it cannot split
that 89% between `jq`, the other programs and in-shell work; the `jq` count
is the only per-program figure it reports.

## Daily cost

At one tick per 15 seconds there are 5,760 ticks a day. On the fixture the
post-#818 arm costs 0.240 CPU-seconds per tick, about 23 CPU-minutes a day,
against about 57 for the pre-#818 arm. A mining rig's real cost includes
contention with the miner. The rig-class run had the miner running but no
idle run on the same host, so these runs do not measure that contention. No
hashrate impact is claimed by this report.
