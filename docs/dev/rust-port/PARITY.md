# Rust port parity ledger

The parity ledger for the Rust port (#669): what the Rust binary runs and what stays Bash. Two
rules bind every entry here.

- Nothing is marked native without a green oracle run at the same head: the existing suites
  passing unchanged under `RIGFORGE_IMPL=rust` (the parity CI job of #706). A Rust unit test
  is not an oracle run.
- The default disposition is permanent Bash fallback. An item moves only if the benchmark
  (the baseline and control arm of #704, measured against #847) supports a port.

## Native surface at this head

None. The `rigforge-rs` binary implements only `--version` and is unreachable from the product:
the `RIGFORGE_IMPL` dispatcher of #706 is not merged, so every verb, timer and unit still runs the
Bash path, which remains the default. `rigforge-core` is the port's support library — JSON
parse/emit, number formatting, text rules, sha256 — with jq-pinned golden tests; no verb calls it.

## Dispositions: hardware-bound and platform-specific code

The items below are dispositioned as a group (#726): code bound to rig hardware, firmware, host
cgroups, a deprecated platform, or one-time shell glue.

| Item | Disposition | Why |
|---|---|---|
| `tune` (the verb, `tune_kernel`, the measurement helpers) | permanent Bash fallback | Mutates live machine state through a sudo re-exec: it stops and restarts the miner service, sweeps knobs through `xmrig --bench`, reads package power and temperatures from sysfs, sizes hugepages, and at setup may edit GRUB. Operator-invoked runs of minutes, so interpreter startup is noise next to the benchmark runs it performs. |
| `autotune` | permanent Bash fallback | The same privileged tune machinery on a live worker, Linux-only. It is opt-in and its timer defaults to monthly, so its startup cost is nothing like the 15-second refresh tick #704 measures; autotune is out of that measurement's scope and no benchmark supports porting it. |
| `bench` (`util/benchmark.sh`) | permanent Bash fallback | Runs `xmrig --bench` and judges the reported hash (offline, `--submit`, `--verify`). Every second of cost is the miner itself; the Bash around it scrubs the config, bounds the run and parses the verdict. It measures hardware correctness, so its proof is the rig, not CI. |
| `bios` | permanent Bash fallback | A read-only firmware audit (DMI, SMT, boost, NUMA topology, lockdown state) that prints vendor-specific menu guidance and never writes firmware; its only write is its own resumable state file. Linux-only, interactive, on the operator's machine, run rarely. |
| `util/stress.sh` | permanent Bash fallback | A release/hardware-test soak driver: it stops the service and the timers, runs `xmrig --stress` under a thermal trip-wire, then restores. It is a harness around the product, and the tracker scopes the real-hardware e2e scripts out of the port — they stay as oracle (#669). |
| `util/benchmark.sh` | permanent Bash fallback | Same file group as the `bench` verb: the safe-config scrub, FIFO capture and frequency/power sampling that `tune` measures with. No sudo and no systemd in it; the thing measured, not the product. |
| `util/shared-host.sh` | permanent Bash fallback | Enforces the shared-host budget by rewriting the systemd slice and the miner unit under sudo and reading cgroup v2 limits, Linux-only — all of it setup- and apply-time work. The only hot-path piece is its `shared_host` config-parse helper, which runs inside config load on every refresh tick; it is a port candidate only together with the config-state slices (#714, #716) and only if the refresh benchmark shows tick cost worth removing (#704, #717). |
| macOS and launchd paths (`mac_*` and the Darwin branches) | permanent Bash fallback | macOS was deprecated as a supported platform on 2026-09-14 (#493): best-effort support, marked deprecated in the source, and no test coverage of these paths — the only macOS CI is the formula-install `--version` smoke test. The port cannot change this: release binaries are Linux-musl only, on macOS the binary plays no role and macOS runs the Bash route (ADR 0004), and #728 may not remove the Bash paths macOS still uses (#669). The Bash *is* the shipped implementation. |
| `link_cli` | permanent Bash fallback | Creates the CLI symlink in the bin directory once at setup when `add_to_path` is set (skipped on package installs). A one-time `ln`; nothing to make native. |
| `completion` | permanent Bash fallback | Prints the bash/zsh completion scripts to stdout. The artifact is shell code the operator's own shell consumes; there is no rig-runtime cost to port away. |

## What reopens a disposition

- An item is ported only when the #704/#847 benchmark shows cost worth removing on its path
  **and** the #706 parity job is green for it at the same head. The flip itself is #727's
  decision, and #728 removes no Bash before the flip has soaked on the benches.
- The privileged hardware mutations (`tune`, `autotune`, `stress`) have no CI oracle for their
  real effect: the sandboxed suite covers the logic, while the mutation itself is proven only by
  `make e2e-real` / `make e2e-pithead` on a dedicated rig. How many hardware-bound tests can run
  in CI at all is unknown (#726); a port would grow that unverifiable privileged surface while the
  benchmark argues nothing for it.
- #706 extends this ledger to every verb and component with its evidence, the Bash-only test
  list, the `python3`/`jq` dependency question and the kcov floor treatment; #727 finalizes the
  native-versus-fallback state at the flip decision.
