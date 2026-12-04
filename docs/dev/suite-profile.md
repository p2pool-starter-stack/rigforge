# Suite profile and inventory

`make test-suite` runs `tests/run.sh` (one process, thousands of assertions)
followed by a list of standalone suites. Nothing records where the time goes or
which suites run from where, so an isolation or caching change (#624) could drop
or double-run assertions without anyone noticing. This page is the measured
"before" and the rule for keeping the suite inventory true.

## Profiling a run

```sh
RIGFORGE_SUITE_PROFILE=1 make test-suite
```

With the variable set to any non-empty value (leave it unset to turn it off), the Makefile runs `tests/run.sh` through
`tests/suite-profile.py`. Without it, the recipe is the same `bash tests/run.sh`
as before. The wrapper passes the suite's stdout through unchanged and writes one
`suite-profile:` line per `== ... ==` section to stderr (seconds, tick lines
printed under it, section name), then the whole-suite total. `tests/run.sh` is not
touched; its line count is pinned by `docs/dev/file-budget.tsv`.
`tests/test-suite-profile.sh` proves the output is byte-identical, the exit status
is preserved and the report carries the elapsed seconds.

A section's time is the time from its header line to the next header line, as seen
on the pipe, so it includes the standalone suites that run inside it. Sections that
a sourced suite prints for itself (for example `tests/test-control-upgrade.sh`) are
rows of their own.

## Baseline

Three consecutive runs of `bash tests/run.sh` under the wrapper, with
`RIGFORGE_TEST_OVERRIDES=1` as the Makefile sets it, on a Linux x86_64 host
(Ubuntu 26.04, 8 cores). This is the same OS family as the `ubuntu-24.04` CI runner
but not the runner itself; the operator's review on rigforge#624 reports a CI whole-job median of
8.1 minutes (p90 18.7) on its own hardware. All three runs ended with `2858 passed, 0 failed` and the same
239 runtime sections.

| Run | Whole-suite seconds |
|---|---|
| 1 | 568.2 |
| 2 | 575.7 |
| 3 | 589.6 |

Whole-suite median 575.7 s, p90 589.6 s (nearest rank over three runs). The standalone
suites the Makefile runs after `run.sh` took about 4.5 minutes in sequence when
measured one by one for the inventory; that figure includes starting each one cold
and is not a CI number.

Per-section median and p90 over the three runs, the 15 slowest of 239. 180 sections
take under a second. The top five take 64.6% of the section time.

| Section | Median s | p90 s |
|---|---|---|
| black-box: appliance mode (pithead#797 R1) | 264.4 | 264.7 |
| black box: the msr-apply pre-start step still runs to the end as root | 52.9 | 53.3 |
| unit: e2e-real watchdog cleanup restores prior service state (#462) | 34.3 | 41.0 |
| unit: doctor's sister-feed check follows control's api implication (#507) | 9.9 | 10.4 |
| pool schema fields (#527) | 7.3 | 7.4 |
| unit: ensure_config_exists interactive first-run | 6.1 | 7.0 |
| unit: _control_commit — validate, backup, merge, atomic (#236) | 5.9 | 6.0 |
| unit: sister API config keys (#99) | 5.8 | 6.8 |
| unit: staged rebuild swaps in and prunes old build archives (#4, #612) | 5.5 | 5.8 |
| config ownership and setup service transitions (#529) | 4.8 | 4.8 |
| black-box: tune (iterative hill-climb, multi-knob) (#54) | 4.7 | 5.1 |
| (preamble) | 4.6 | 5.1 |
| unit: root-guard refuses root-run units on a tree a non-root user can write (#783) | 4.5 | 4.9 |
| black-box: tune variance-aware acceptance gate (#63) | 4.5 | 4.7 |
| unit: _control_commit — masked pool secrets survive a pools edit (#415) | 4.4 | 4.5 |

All 239 rows are committed in
[`suite-profile-baseline.tsv`](suite-profile-baseline.tsv).

### The parse hotspot

`parse_and_print` and `parse_rc` (`tests/run.sh`) run `source "$SCRIPT"` in a
subshell for every fixture, so `rigforge.sh` is re-read and re-parsed each time.
`tests/run.sh` has 223 `source "$SCRIPT"` sites. One bare `source rigforge.sh` in a
fresh `bash` costs 25 ms here (20 starts in 0.50 s). The dynamic number of sources
per run was not counted. The profile shows that the parse cost alone cannot explain
the run time: the three slowest sections, none of them parse loops, are 61% of the
total, and the rest of the unit sections are mostly under a second. Any parse-reuse
change should be measured against the per-section rows above, not assumed.

## Inventory

`docs/dev/suite-inventory.tsv` lists every unit of the suite, one per line, in call
order:

- `section`: a `== ... ==` header in `tests/run.sh`, plus `(preamble)` for what runs
  before the first header (190 rows).
- `sourced`: a suite sourced into `tests/run.sh`, sharing its pass counter (11).
- `chained`: a suite `tests/run.sh` runs as a subprocess, including the ones run by
  loops and the Python ones (48).
- `make`: a suite `make test-suite` runs after `tests/run.sh` (33).

Columns: kind, unit, caller, call site (the run.sh section header above the call, or
the make target), stream passes, standalone passes.

Stream passes are the tick lines `tests/run.sh` printed under the unit in the profiled
run. Sections and sourced suites partition the stream: the stream carries 2904 ticks,
the 2858 of `tests/run.sh`'s own counter plus 46 printed by chained suites that use the
same tick. A sourced suite that prints its own `== ... ==` header gets its own count;
one that prints none (`tests/test-donation-tor.sh`, `tests/test-randomx-mode.sh`) is
folded into the section above it and shows `-`. Chained and make rows show `-` in this
column.

Standalone passes are the suite's own count when run alone, from its `N passed`,
`passed=N` or `Ran N tests` line, or else its count of `PASS`, `ok` and tick lines. `-`
means it needs fixtures `tests/run.sh` builds (PATH stubs, exported functions) or it
failed on the host that generated the file; `tests/test-release-bundle.sh` needs `zip`.
The standalone count of a chained suite is not added to the stream count of the section
it runs in.

Disjoint means no suite file is called twice, which is the check; assertions are
not compared one by one. `tests/suite-inventory.py --check`
fails when a suite appears at two call sites, or in both `tests/run.sh` and the
Makefile `test-suite` recipe. Suites that those suites call in turn (for example
`tests/test-donation.sh` running `tests/test-e2e-donation.sh`) are not listed.

### Keeping it true

`tests/test-suite-inventory.sh` runs in `make test-suite`. It fails when
`tests/run.sh` or the Makefile gains or loses a section header or a suite call that
`docs/dev/suite-inventory.tsv` does not list, and its cases show each of those
mutations red. After an intended change, regenerate with:

```sh
RIGFORGE_SUITE_PROFILE=1 make test-suite 2>profile.err >/dev/null
python3 tests/suite-inventory.py --generate profile.err
```

The generator runs every standalone suite once, which takes a few minutes.
