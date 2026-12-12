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

`merge` is the aggregate guard for isolated workers: it concatenates the children in
the order given, sums the children's summaries, lists each covered file once, and
exits 1, naming the child, when a manifest is absent, empty or truncated, a child
recorded a failed assertion row or a nonzero exit, a child has no summary (it
died), or its count or summary disagrees with its rows. No children is a usage
error (2).

`compare` applies the same checks to both manifests, then exits 1 with one line per
difference: rows missing from or added to the isolated run, a repeat count changed,
the same rows reordered, the summaries or platform counts differing, and covered
files differing. A skip is compared with its section, so one that moves to another
section is a difference; a skip that differs fails unless its reason matches
`--allow-skip REGEX`.

`tests/test-suite-manifest.sh` runs in `make test-suite` with synthetic suites, so it
costs seconds and needs no Docker. It proves each failure above and that merged
children equal the serial manifest.

## Not yet wired

The isolated worker mode is rigforge#876 (pull request #925), not yet merged.
Until it lands, no real isolated run exists to compare with `tests/run.sh`, and
the kcov job does not produce manifests. Two things must be settled then: its
workers must write one manifest each and the aggregate must go through `merge`,
and the serial and isolated streams must agree on section order (its single stream
adds a `== suite-parallel: worker ... ==` banner section per worker and prints the
workers one after the other, so the heavy section is not where the serial run has
it). Running both modes twice is about fifteen minutes, so the comparison is an
opt-in or CI step, not part of `make test-suite`. The offline fault-injection test
is what runs in `make test-suite`.
