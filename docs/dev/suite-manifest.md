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
- `skip`: every `SKIP:` line with its reason. A `SKIP:` without a reason is refused.
- `platform`: for each simulated OS or CPU keyword (macOS, Linux, EPYC, Ryzen, X3D,
  Intel, arm64 and others) the number of passed assertions whose section or name
  carries it, so a lost variant changes a count.
- `covered`: the files a Cobertura XML or kcov `coverage.json` report names, when
  `--covered` is given. `tests/coverage.sh` is not changed; pass the report it
  leaves under `coverage/`.
- `exit`, `summary`, `count`, `end`: the exit status, the suite's own final tally,
  the tally of rows and the row count that proves the file is whole.

A suite killed before its final line has no `summary` row.

## Aggregating and comparing

```sh
python3 tests/suite-manifest.py merge child1.manifest child2.manifest > isolated.manifest
python3 tests/suite-manifest.py compare serial.manifest isolated.manifest
```

`merge` is the aggregate guard for isolated workers: it concatenates the children in
the order given and exits 1, naming the child, when a manifest is absent, empty or
truncated, a child recorded a failed assertion or a nonzero exit, a child has no
summary (it died), or its summary disagrees with its rows. No children is a usage
error (2).

`compare` applies the same checks to both manifests, then exits 1 with one line per
difference: rows missing from or added to the isolated run, a repeat count changed,
the same rows reordered, platform counts differing, and covered files differing. A
skip present in only one run fails unless a reason matches `--allow-skip REGEX`.

`tests/test-suite-manifest.sh` runs in `make test-suite` with synthetic suites, so it
costs seconds and needs no Docker. It proves each failure above and that merged
children equal the serial manifest.

## Not yet wired

The isolated worker mode is rigforge#876, still open. Until it lands, no real
isolated run exists to compare with `tests/run.sh`, and the kcov job does not
produce manifests. When #876 lands, its workers must write one manifest each, the
aggregate must go through `merge`, and a CI step must run `compare` on a serial and
an isolated run, with `--covered` on the kcov run.
