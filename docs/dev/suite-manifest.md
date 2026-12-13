# Suite manifest

An isolation or parse-reuse change to `tests/run.sh` (rigforge#624) is safe only
if the complete set of assertions, simulated platforms and covered files survives
it. `tests/suite-manifest.py` records that set from one run and compares two runs.

## Recording a run

```sh
python3 tests/suite-manifest.py run serial.manifest -- bash tests/run.sh
python3 tests/suite-manifest.py run kcov.manifest --covered coverage/cobertura.xml -- bash tests/run.sh
```

The command's output passes through unchanged and its exit status is returned. The
manifest is a tab-separated text file, written after the command ends:

- `section`, `pass`, `fail`: every `== ... ==` header and every tick or cross line,
  in output order. A repeated name is a repeated row.
- `skip`: every `SKIP:` line with its reason and the section it appeared in. A `SKIP:` without a reason is refused.
- `platform`: for each simulated OS or CPU keyword (macOS, Linux, EPYC, Ryzen, X3D,
  Intel, arm64 and others) the number of passed assertions whose section or name
  carries it, so a lost variant changes a count.
- `covered`: the files a Cobertura XML or kcov `coverage.json` report names, when
  `--covered` is given. `tests/coverage.sh` is not changed; pass the report it
  leaves under `coverage/`.
- `exit`, `summary`, `count`, `end`: the exit status, the suite's own final tally
  (`tests/run.sh`'s counter), the tally of rows and the row count that proves the
  file is whole. The row tally is higher than the summary on the real suite
  (2910 against 2864 on the CI run of this change's head) because standalone suites
  that `tests/run.sh` calls print ticks of their own. A manifest therefore needs
  the summary to be at most the row tally, not equal to it.

A suite killed before its final line has no `summary` row.

## Aggregating and comparing

```sh
python3 tests/suite-manifest.py merge child1.manifest child2.manifest > isolated.manifest
python3 tests/suite-manifest.py compare serial.manifest isolated.manifest
```

`merge` is the aggregate guard for a driver that records one manifest per worker
(`suite-parallel.py` aggregates its workers itself and is recorded as one stream with
`run`; its own faults are covered below): it concatenates the children in
the order given, sums the children's summaries, lists each covered file once, and
exits 1, naming the child, when a manifest is absent, empty or truncated, a child
recorded a failed assertion row or a nonzero exit, a child has no summary (it
died), or its count or summary disagrees with its rows. No children is a usage
error (2).

`compare` applies the same checks to both manifests, then exits 1 with one line per
difference: rows missing from or added to the isolated run, a repeat count changed,
the same rows reordered, the summaries or platform counts differing, and covered
files differing (`--require-covered` also fails when either side has none, for a
comparison of two kcov runs). A skip is compared with its section, so one that moves to another
section is a difference; a skip that differs fails unless its reason matches
`--allow-skip REGEX`.

`tests/test-suite-manifest.sh` runs in `make test-suite` with synthetic suites, so it
costs seconds and needs no Docker. It proves each failure above and that merged
children equal the serial manifest.

## Comparing the real modes

The isolated mode (`tests/suite-parallel.py`, `make test-suite-parallel`, rigforge#876)
prints one stream: a `== suite-parallel: worker N (name) ==` banner per worker, then
that worker's output, one summed summary last. It runs the heavy section after the
main worker's, so the serial and isolated section order differ by design.
`compare --grouped` handles that: it drops the banners, groups the rows under their
section headers and compares each section's rows in order (missing, added,
count-changed or reordered rows inside a section fail, named with the section),
while the order of whole sections is free. Skips, summaries, platform counts and
covered files are still compared as above.

```sh
make test-suite-manifest-compare
```

records the whole suite serially and through `suite-parallel.py` into a temporary
directory and runs the grouped comparison. It takes about fifteen minutes (both modes
run in full), so it is opt-in and not part of `make test-suite`; a pull request that
changes how the suite is split should quote its result. `tests/test-suite-manifest.sh`
runs the real `suite-parallel.py` on a small fixture suite inside `make test-suite`
and checks that its manifest is identical to the serial one, that a lost or
changed assertion is named, and that a killed worker or a failed assertion in a
worker makes both the driver and the comparison fail.

The kcov job (`tests/coverage.sh`) emits no manifest; record one with
`--covered coverage/cobertura.xml` when comparing covered files.
