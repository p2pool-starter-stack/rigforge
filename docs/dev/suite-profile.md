# Suite profile and inventory

`make test-suite` runs `tests/run.sh` (one process, thousands of assertions)
followed by a list of standalone suites. Nothing recorded where the time goes or
which suites run from where, so an isolation or caching change (#624) could drop
or double-run assertions without anyone noticing. This page is the measured
"before" and the rule for keeping the suite inventory true.

## Profiling a run

```sh
RIGFORGE_SUITE_PROFILE=1 make test-suite
```

With the variable set to any non-empty value (leave it unset to turn it off), the
Makefile runs `tests/run.sh` through `tests/suite-profile.py`. Without it, the
recipe is the same `bash tests/run.sh` as before. The wrapper passes the suite's
stdout through unchanged and writes one `suite-profile:` line per `== ... ==`
section to stderr (seconds, tick lines printed under it, section name), then the
whole-suite total of `tests/run.sh`. `tests/run.sh` is not touched; its line count
is pinned by `docs/dev/file-budget.tsv`.

`tests/test-suite-profile.sh` proves the output is byte-identical, the exit status
is preserved and the report carries the elapsed seconds, both by calling the
wrapper and by running the first recipe line that `make -n test-suite` prints with
and without the variable, in the environment and on the command line, with any
`MAKEFLAGS` inherited from an outer `make` cleared. A suite killed by a signal exits
with 128 plus the signal number through the wrapper, as it does without it. A bare `--` is a usage error (status 2).

The CI `Test suite` job sets the variable, so every CI run logs its own profile.
`python3 tests/suite-profile.py --aggregate LOG...` reads such logs (timestamped
or not) and prints per-section median and p90 seconds plus the whole-suite figures.

A section's time is the time from its header line to the next header line, as seen
on the pipe, so it includes the standalone suites that run inside it. Sections that
a sourced suite prints for itself (for example `tests/test-control-upgrade.sh`) are
rows of their own.

## Running the suite in two workers

`make test-suite-parallel` (or `python3 tests/suite-parallel.py`) runs the same
`tests/run.sh` across two isolated worker processes. It is opt-in: `make test-suite`
stays the serial run, and `tests/coverage.sh` (kcov) keeps measuring the serial
`tests/run.sh`. `--workers 1` runs `tests/run.sh` itself.

The driver reads `tests/suite-groups.tsv`, four tab-separated columns per row:
the worker name, `only`, `shared` or `section`, a start anchor and an end anchor
(a literal line prefix each). The start anchor must match exactly one line; the range
runs from it to the first line at or after it that starts with the end anchor, so an
end anchor such as `done` closes the nearest block, and a range that ends early leaves
assertion lines in the shared part of the preamble, which `--check` refuses (below).

- `only` rows give a range to the named worker alone. `main` owns the
  assertion-bearing lines of the preamble; `heavy` owns the black-box appliance
  section, which takes about 265 of the roughly 575 serial seconds.
- `shared` rows (worker `all`) run in every worker. They hold the setup that a
  worker's own range reads from an earlier section and that makes no assertion
  (`main_steps`, `HOST_OS` with `e2e_setup` and `e2e_run`, `WDR`, `wd_calls`, `ST`
  with `run_status`). A range that needs more of an earlier section's state either
  gets another shared row or stays in `main`.
- `section` rows give the whole `echo "== ... =="` section with that exact header
  text (end anchor empty) to the named worker.
- Every other preamble line (stubs, helpers, hardware fixture variables) runs in
  every worker. Everything else runs in `main`, in file order. The
  `SUITE_COMPLETE=1` summary runs in every worker.

Each worker is a generated copy of `tests/run.sh` with the other workers' lines
removed and `ROOT` pinned to the checkout. It runs as its own bash process group
with its own `mktemp` sandbox (so its own `RIGFORGE_CONTROL_LOCK` and
`RIGFORGE_REVISION_KEY`, exported hardware-fixture variables, `PASS` and `FAIL`
counters, background PIDs and `EXIT` trap) under its own `TMPDIR`, with the sandbox
named `sandbox.*` there. Test servers pick
their port from `RIGFORGE_SUITE_PORT_BASE` plus `RANDOM` modulo
`RIGFORGE_SUITE_PORT_SPAN`; worker 1 gets 20000 to 29999 and worker 2 30000 to 39999,
and the serial default is the old 20000 to 39999. A resource that two sections share
(a fixed path, a port, a mutated global) belongs in one worker: keep both sections in
the same group.

An interrupt or termination of the driver kills both workers' process groups and
removes the work folder. The driver fails closed, each with a named line on stderr and no pass summary:

| Fault | Diagnostic |
|---|---|
| a worker killed by a signal | `worker N (name) was killed by signal S before its summary` |
| a worker that exits without its summary line, with any status | `worker N (name) exited S without a final summary line` |
| a worker still running after `RIGFORGE_SUITE_WORKER_TIMEOUT` (default 1800 s) | `worker N (name) timed out after Ts without finishing` |
| a worker whose exit status disagrees with its summary | `exited S although its summary reports ...` |
| a `sandbox.*` folder left in a worker's `TMPDIR` | `worker N (name) leaked its sandbox: ...` |

When every worker finishes cleanly the driver prints each worker's output without its
own summary, then `suite-parallel: worker N (name): P passed, F failed in T s` per
worker, the wall time, and one `rigforge tests: P passed, F failed` line with the
summed counts. Before any worker starts, every run (and `python3
tests/suite-parallel.py --check`, which then stops) resolves the groups against
`tests/run.sh`, parses every generated worker script with `bash -n` and refuses a
worker script, other than `main`'s, that still holds an assertion or suite call
outside its own ranges (the line that would count twice). `--check` also requires
each section header in exactly one worker. A start anchor that no longer matches
exactly one line, or a refused script, stops the run with status 2, so editing
`tests/run.sh` around an anchor is caught before a run.

`tests/test-suite-parallel.sh` injects each fault into a fixture suite, and
`tests/test-suite-liveness.sh` runs the real bootstrap and summary of `tests/run.sh`
through the driver for the aggregated path. Other temporary entries that the
suites themselves leave in a worker's `TMPDIR` are reported on a line of their own,
as they would sit in `/tmp` in the serial run, and do not fail the run. The driver defaults
`RIGFORGE_TEST_OVERRIDES` to 1 in each worker, as the Makefile does for the serial
target.

## Baseline

Three runs of the CI `Test suite` job (`make test-suite` with
`RIGFORGE_SUITE_PROFILE=1`) on the `ubuntu-24.04` runner, all on head f989d68 of
the pull request that added this page: one run and two reruns of the same job.
Job ids: 145338863771, 145347061181 and 145353783831. Each run ended with
`rigforge tests: 2858 passed, 0 failed` and the same 239 sections. The same
`tests/run.sh` run without the variable (job 145314443337, head 7d47f86) ended with
the identical `2858 passed, 0 failed`.

| Run | `tests/run.sh` seconds (profile total) | Whole `make test-suite` step seconds |
|---|---|---|
| 1 | 656.9 | 720 |
| 2 | 577.5 | 631 |
| 3 | 585.9 | 640 |

| | Median s | p90 s (nearest rank over three runs) |
|---|---|---|
| `tests/run.sh` | 585.9 | 656.9 |
| Whole `make test-suite` | 640 | 720 |

The step seconds are the job's step start and end times, so they include the
recipes that follow `tests/run.sh`: 54 to 63 s for the 33 standalone suites. The
CI whole-job median of 8.1 minutes (p90 18.7) in the operator's review on
rigforge#624 covers all CI runs of the repository, not these three.

Per-section median and p90 over the three runs, the 15 slowest of 239. 173 sections
take under a second. The top three take 60% of the section time and the top five 63%.

| Section | Median s | p90 s |
|---|---|---|
| black-box: appliance mode (pithead#797 R1) | 264.3 | 265.6 |
| black box: the msr-apply pre-start step still runs to the end as root | 54.5 | 60.6 |
| unit: e2e-real watchdog cleanup restores prior service state (#462) | 33.7 | 43.7 |
| unit: doctor's sister-feed check follows control's api implication (#507) | 9.9 | 10.2 |
| pool schema fields (#527) | 7.7 | 9.5 |
| unit: sister API config keys (#99) | 6.9 | 8.8 |
| unit: _control_commit — validate, backup, merge, atomic (#236) | 6.5 | 7.6 |
| unit: ensure_config_exists interactive first-run | 6.4 | 9.4 |
| black-box: tune variance-aware acceptance gate (#63) | 6.0 | 6.1 |
| unit: staged rebuild swaps in and prunes old build archives (#4, #612) | 5.9 | 7.8 |
| config ownership and setup service transitions (#529) | 5.0 | 8.0 |
| unit: _control_commit — masked pool secrets survive a pools edit (#415) | 5.0 | 6.2 |
| (preamble) | 4.9 | 6.0 |
| contract guard: wire-shape fixtures (#351) | 4.8 | 6.0 |
| unit: root-guard refuses root-run units on a tree a non-root user can write (#783) | 4.6 | 5.5 |

All 239 rows are committed in
[`suite-profile-baseline.tsv`](suite-profile-baseline.tsv), produced by
`python3 tests/suite-profile.py --aggregate` over the three job logs.

### The parse hotspot

`parse_and_print` and `parse_rc` (`tests/run.sh`) run `source "$SCRIPT"` in a
subshell for every fixture, so `rigforge.sh` is re-read and re-parsed each time.
`tests/run.sh` has 223 `source "$SCRIPT"` sites. One bare `source rigforge.sh` in a
fresh `bash` cost 25 ms on a local Linux host (20 starts in 0.50 s). The dynamic
number of sources per run was not counted. The profile shows that the parse cost
alone cannot explain the run time: the three slowest sections, none of them parse
loops, are 60% of the total, and the rest of the unit sections are mostly under a
second. Any parse-reuse change should be measured against the per-section rows
above, not assumed.

## Inventory

`docs/dev/suite-inventory.tsv` lists every unit of the suite, one per line, in call
order:

- `section`: a `== ... ==` header in `tests/run.sh`, plus `(preamble)` for what runs
  before the first header (190 rows). A header that expands a variable is listed
  as written, for example `linux $HOST_OS deployment`.
- `sourced`: a suite sourced into `tests/run.sh`, sharing its pass counter (11).
- `chained`: a suite `tests/run.sh` runs as a subprocess, including the ones run by
  loops and the Python ones (48).
- `make`: a suite `make test-suite` runs after `tests/run.sh` (34).

Columns: kind, unit, caller, call site (the run.sh section header above the call, or
the make target), stream passes, standalone passes.

Stream passes are the tick lines `tests/run.sh` printed for the unit in one run.
Sections and sourced suites partition the stream: it carries 2904 ticks, the 2858 of
`tests/run.sh`'s own counter plus 46 printed by chained suites that use the same
tick. The attribution reads the saved output: a header starts a section or a sourced
suite, and inside a sourced suite a tick whose text matches an assertion of
`tests/run.sh` and not of the suite goes back to the section, so assertions that
`tests/run.sh` makes after a `source` returns are not credited to the file. A
sourced suite that prints no header of its own is picked up at its first assertion
(`tests/test-donation-tor.sh`); `tests/test-randomx-mode.sh` prints no tick at all and
shows `-`. Chained and make rows show `-` in this column.

A GitHub log masks secret-looking words as `***`; in the CI log the #125 header reads
`sends a *** when ACCESS_TOKEN is set`. A masked header or tick is matched with
`***` standing for any text, and a masked header that matches no unit or more than
one stops the generation. The output must end in `rigforge tests: N passed, 0
failed` with N above zero, must carry at least N tick lines and must have printed
every section header of `tests/run.sh`; a failed, partial or short run stops the
generation before anything is written. Colour codes are removed both as raw escape
bytes (the suite's own output) and in the `^[` form that `gh run view --log`
prints.

Standalone passes belong to chained and make suites: the suite's own count when run
alone, from its `N passed`, `passed=N`, `passed N` or `Ran N tests` line, or else its
result records: lines that start with a tick, `PASS` or `ok`. A closing line such as
`pool schema fields: PASS` is a footer, not a record, and counts only when the suite
prints no leading records at all. A suite that prints neither shows `-`.

A chained suite gets the arguments `tests/run.sh` passes it, with `$SCRIPT` and
`$ROOT` resolved; one whose arguments or environment prefix need any other
`tests/run.sh` variable (stubs, a fixture folder) is not run and shows `-`. The
generator never runs a sourced suite on its own: those are fragments that rely on the
variables and temporary folders `tests/run.sh` sets up, and one of them writes through
an unset variable. `-` also means a suite failed on the generating host
(`tests/test-release-bundle.sh` needs `zip`). The standalone count of a chained suite
is not added to the stream count of the section it runs in.

Each measured suite runs in its own process group with `HOME`, `TMPDIR` and the
Python cache in a scratch folder, and with every inherited `RIGFORGE_*` setting
removed except `RIGFORGE_TEST_OVERRIDES=1`, so a caller's `RIGFORGE_STATE` cannot be
written. Chained suites also get the control lock and revision key paths in the
scratch folder, as `tests/run.sh` gives them; make suites do not, as `make` does
not. A suite gets 120 seconds (`SUITE_INVENTORY_TIMEOUT`); when it ends or times out,
the whole process group is killed and reaped, also when the generator itself is
interrupted, so a background listener it started cannot outlive it or its scratch
folder.

Disjoint means no suite file is called twice, which is the check; assertions are
not compared one by one. `tests/suite-inventory.py --check` fails when a suite
appears at two call sites (also two identical lines in one section), when it
appears in both `tests/run.sh` and the Makefile `test-suite` recipe in any of the
recognised forms (`bash`, `sh`, `python3`, `source` or `.`, a `$ROOT`, `${ROOT}` or
a quoted or unquoted repository-relative path, or direct execution), when the recipe
does not run `tests/run.sh` exactly once, and when a recipe line is not recognised.

A recognised recipe line is one command: optional `PYTHON*`, `LC_*`, `LANG` or `TZ`
settings with plain values, `bash` or `python3`, optional single-letter flags, and one
`tests/` file, nothing after it. A second command on the same line (`&&`, `;`, a
command substitution), any other setting such as `BASH_ENV`, and a make conditional
(`ifdef`, `ifeq`, `else`, `endif` and the like) that wraps a recipe line are refused
as unrecognised; a conditional below the recipe that wraps another target is not.
Blank and comment lines inside the recipe are skipped, as `make` skips them. The
Makefile must hold exactly one rule that names `test-suite` as a target, with no
other target and no prerequisite on that line, so a prerequisite gated on a make
variable (`ifdef EXTRA` around a second `test-suite:` line, or
`test-suite: $(EXTRA_SUITES)`), which a dry run with that variable unset would not
show, is refused. The check then runs `make -n test-suite` on the checkout, once with
`RIGFORGE_SUITE_PROFILE` unset and once set to 1 as CI runs it, with every
`MAKEFLAGS`, `MAKELEVEL` and `MAKEFILES` setting inherited from an outer `make`
cleared, and requires exactly the recipe lines it read, in order (the profiled run
with `tests/run.sh` behind the wrapper), so a prerequisite target, one taken only by
the profiled run, or a second `test-suite` rule that overrides the recipe cannot add,
repeat or replace a suite unseen. A rule in an included makefile, or under a target
name built from a variable, is seen by that dry run only, and the dry run clears
inherited settings: a prerequisite gated on a make variable there is outside the
check. The selftest runs this check on the checkout itself and its mutations on a
copy that links every other top-level file, so an included makefile is read in
both. Suites that those suites call in turn
(for example `tests/test-donation.sh` running `tests/test-e2e-donation.sh`) are not
listed.

### Keeping it true

`tests/test-suite-inventory.sh` runs in `make test-suite`. It fails when
`tests/run.sh` or the Makefile gains or loses a section header or a suite call that
`docs/dev/suite-inventory.tsv` does not list, and its cases show each of those
mutations red. It takes the recipe lines, the `tests/run.sh` line, a sourced suite
and a section header it mutates from the checkout rather than from constants, so
adding or removing a suite together with its inventory row keeps it green; one case
appends a suite with its row and expects a pass. `tests/test-suite-inventory-generate.sh` covers regeneration on a
fixture tree: a missing, failed or partial output keeps the committed bytes, a
sourced fragment is never launched, a measured suite writes neither the caller's
state folder nor the checkout, a timed-out suite's background child is killed, and
each unit gets its own count.

After an intended change, take the output of a finished `tests/run.sh` (a CI log of
the `Test suite` job works, or `bash tests/run.sh`, which takes about ten minutes) and regenerate:

```sh
log=$(mktemp)
if bash tests/run.sh >"$log" 2>/dev/null; then
    python3 tests/suite-inventory.py --generate "$log"
fi
rm -f "$log"
```

The generator builds the new file next to the old one, runs the selftest against it,
checks it with `--check`, records the selftest's own count and only then replaces
the committed file; any failure leaves the old file as it was. It runs every
chained and make suite once, which takes a few minutes.
