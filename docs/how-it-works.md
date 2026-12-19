# How It Works

RigForge compiles stock, upstream [XMRig](https://github.com/xmrig/xmrig) and wraps it in the setup,
hardware tuning, and service management that are otherwise fiddly to get right by hand. It is not a
custom miner. This page describes what the script does, step by step.

---

## The setup pipeline

A `setup` run executes these stages in order. Each is idempotent, so re-running skips work that's
already done.

1. Prerequisites: detect the OS (Linux vs. macOS — macOS is best effort, with
   degraded features) and install `jq` if it's missing. Privileged
   steps use `sudo` as needed, so run the script with `sudo` (or as root).
2. Config: create a minimal `config.json` interactively if none exists, then parse and validate
   it (see [Configuration](configuration.md)).
3. Rebuild decision: decide whether XMRig needs (re)building, based on the pinned
   version/commit vs. what's already compiled, a zero compiled-minimum marker, and a valid binary
   checksum.
4. Workspace: prepare the worker root. The prior install stays in place until its replacement has
   built (step 6).
5. Dependencies: install the build toolchain and runtime libraries for the OS (`cmake`, `libuv`,
   `hwloc`, OpenSSL, …).
6. Compile: clone XMRig at the pinned commit, patch the donate level, and build it in `xmrig.new`
   beside the live tree, then write and validate its `config.json` there. Only after the binary and
   configuration are both ready is the prior install archived, the build swapped in and old archives
   pruned, so a failed fetch, build or configuration leaves the running miner's binary and config
   untouched. The swap records `xmrig.swap` first; if it is interrupted between its two renames, the
   next `setup` or `upgrade` completes it (or restores the archive) once it reaches the compile step,
   before it builds.
   Output is captured to a logfile; `make -j` is capped by available RAM to avoid OOM on low-memory
   hosts.
7. Generate config: detect the CPU and write the tuned XMRig `config.json` (pools, donate level,
   HTTP API, and the per-CPU `cpu`/`randomx` sections). The file is rendered, overlaid, clamped and validated in a temp file beside it and
   written into `config.json` only on success, so a failure leaves the previous `config.json` intact.
   The live file is rewritten in place to keep its inode, owner and mode; a copy of the previous
   contents is taken first and written back if that final write fails or comes up short. If even
   that restore fails, the warning names the kept copy. A staged rebuild renames the file instead.
8. Kernel tuning (Linux): HugePages, MSR, and module loading.
9. Limits (Linux): `hugetlbfs` mounts, `fstab`, and memlock limits.
10. Service (Linux): install and enable the `xmrig` systemd unit with a performance governor and
    log rotation.
11. Finish: print next steps (and, if the kernel was tuned, the reboot prompt).

---

## Compile from source, pinned

RigForge builds XMRig from source rather than shipping a binary:

- Pinned to a known `XMRIG_VERSION` / `XMRIG_COMMIT`. The checkout is verified against the pinned
  commit (`git rev-parse HEAD` must match `XMRIG_COMMIT`, or the build aborts), so every worker runs the
  same audited source and supply-chain risk is bounded.
- The compiled donation minimum is always zero; the compiled default follows `DONATION` (zero when
  omitted). The runtime config controls the effective donation after a miner restart. Existing builds
  rebuild once on upgrade, recorded by the compiled-minimum marker; subsequent changes use `apply`
  without recompiling (see [Configuration](configuration.md#changing-settings-later)).
- Memory-guarded parallelism. `make -j` is capped based on available RAM, so the build doesn't OOM
  on small machines.
- Idempotent. If the pinned build already exists, setup skips the recompile. The
  [`upgrade`](operations.md#upgrading-xmrig-check-out-the-new-release-and-redeploy) command rebuilds when the pin changes, the compiled-minimum marker is missing or nonzero, or the
  binary checksum no longer matches.

---

## Hardware tuning

Most of the hashrate comes from configuration, not the silicon. RigForge uses XMRig's own
auto-detection and adds dedicated-miner defaults:

- Auto-detected thread count, ASM path, MSR preset and NUMA. XMRig reads the CPU topology and
  sizes everything to it (`cpu.rx: {}`, `cpu.asm: auto`, `randomx.wrmsr: true`, `randomx.numa: true`),
  which stays correct for CPUs a model-name table would miss. See
  [Hardware › How RigForge tunes](hardware.md#how-rigforge-tunes).
- Dedicated-miner defaults: `cpu.yield: false` (busy-wait for max hashrate) and `cpu.priority: 2`.
- RandomX fast mode by default: the full 2 GB dataset in memory for maximum hashrate. The narrow
  `xmrig.randomx` config can select `auto` or `light` and set the dataset initialization controls;
  these explicit settings are applied after measured tune overrides.
- Thread layout sized to L3. RandomX wants ~2 MB of L3 per thread, so XMRig sizes threads to the
  detected L3 rather than using every core.

---

## Measured tuning: the `tune` search

The defaults above are good, but a handful of knobs have a best value that varies per CPU: the RandomX
prefetch mode, `cpu.yield`, the thread count and placement (`cpu.rx`), `1gb-pages`, and, opt-in,
`cpu.huge-pages-jit` and `randomx.cache_qos`. The `tune` command measures the best value instead of
guessing. By default it's an iterative, noise-aware coordinate hill-climb:

1. Seed. Start from two candidate configurations, XMRig's auto baseline and an educated guess, so
   the search can escape a local optimum one seed happens to land in.
2. Climb. Sweep one knob at a time. For each, benchmark its candidate values (holding the others
   fixed) and adopt the best, but only if it beats the current best by a minimum relative margin, so
   benchmark noise can't masquerade as a win.
3. Repeat until plateau. Run passes over all knobs until a full pass yields no improvement, or a
   round cap is hit.

For a small knob space where you'd rather not risk a local optimum at all, `TUNE_SEARCH=grid` switches to
an exhaustive search of every combination: slower, but guaranteed to find the global best.

The thread search is SMT-aware. Rather than only nudging ±1 around the L3 ÷ 2 MB estimate, it also
tries XMRig's own auto value and the physical- and logical-core counts, because RandomX often peaks at
one thread per physical core (SMT siblings share the L2/L3 each thread needs).

A few design choices keep it reliable and cheap on jittery RandomX hardware:

- Median over max. Each candidate is measured as the median of several `xmrig --bench` runs, so one
  lucky spike doesn't crown a worse config.
- Contention-free. In `--bench` mode `tune` stops the miner service for the run (restarting it
  after, even if interrupted), so the benchmark isn't fighting a live miner for cores and huge pages.
  That contention is the biggest source of bogus readings.
- Memoized. Because a coordinate climb keeps revisiting the current point, every measured
  combination is cached, so a combo is never benchmarked twice.
- Serialized, and crash-proof. `tune` and `autotune` (the timer included) take a non-blocking lock
  on the worker root: a second `tune` started over a running sweep refuses and exits nonzero, while
  an overlapping `autotune` skips with status 0 — so the timer never double-sweeps a manual run and
  the re-tune at the end of `upgrade` still completes. A live sweep also snapshots the current
  `tune-overrides.json` (`tune-overrides-pre.json`) before applying any candidate, so if it is
  killed too hard for the exit-restore to run (SIGKILL, OOM, power loss), the next `tune` or
  `autotune` restores the pre-sweep tuning before it reads its baseline. A normal exit, `tune --clear`,
  and a `restore` that brings tuning back all drop the snapshot.

Reboot-bound knobs are handled explicitly. `1gb-pages` only matters once 1G HugePages are reserved (a
GRUB change plus reboot), so the search sweeps it only when they're actually present and otherwise skips
it with a note. The winning knobs are written to a separate overlay file (`tune-overrides.json`) that's
merged into the generated config, so your `config.json` is never edited.

### Tuning environment variables

Every part of the search is overridable; the defaults favour a thorough one-time run.

| Env var | Default | Meaning |
|---|---|---|
| `TUNE_SEARCH` | `climb` | `climb` (hill-climb, fast) or `grid` (exhaustive over all knob combos, thorough but slower). |
| `TUNE_ITERS` | `5` | Benchmark runs per candidate; the median is used. |
| `TUNE_BENCH` | `10M` | `xmrig --bench` size. Longer = steadier and closer to sustained load; set `1M` for a quick pass. |
| `TUNE_MIN_DELTA` | `0.01` | Minimum *relative* gain (1%) needed to adopt a change. |
| `TUNE_MAX_ROUNDS` | `3` | Cap on hill-climb passes per seed. |
| `TUNE_SEEDS` | `auto guess` | Starting points to climb from. |
| `TUNE_PREFETCH_MODES` | `0 1 2 3` | Prefetch-mode candidates. |
| `TUNE_YIELDS` | `true false` | `cpu.yield` candidates. |
| `TUNE_THREADS` | *(auto: SMT-aware set)* | `cpu.rx` thread-count candidates. Defaults to auto + physical/logical cores + an L3 window; override with an explicit list. |
| `TUNE_PRIORITIES` | `2` | `cpu.priority` candidates (single value ⇒ knob off; set e.g. `1 2 3 4 5` to sweep). |
| `TUNE_HPJIT` | *(off)* | Set `false true` to sweep `cpu.huge-pages-jit` (XMRig: small Ryzen boost, unstable hashrate). |
| `TUNE_CACHEQOS` | *(off)* | Set `false true` to sweep `randomx.cache_qos` (Intel L3 Cache Allocation Technology). |
| `TUNE_WRMSR` | *(off)* | Sweep the `randomx.wrmsr` MSR preset, e.g. `true false` (or a preset number). Rarely needed — XMRig auto-picks the right preset; set this only to confirm it on unusual hardware. Applied per-bench, no reboot. |
| `TUNE_POWER_CMD` | *(RAPL)* | Override the power source with a shell command that echoes **instantaneous watts** (IPMI, a smart plug, wall-AC). Without it, the built-in CPU-package RAPL reader is used on Linux. |
| `TUNE_TARGET` | *(follows `autotune` config)* | Optimize for `perf` (raw H/s) or `efficiency` (hashrate-per-watt). Defaults to the `autotune` config value (so a manual `tune` matches the scheduled run); `--perf`/`--efficiency` or this env var override. Efficiency needs a power source or falls back to `perf`. |
| `TUNE_TEMP_CMD` | *(Linux thermal zone)* | Optional shell command that echoes °C; defaults to `/sys/class/thermal/thermal_zone0/temp`. |
| `TUNE_SIGMA` | `1` | A change is adopted only when its gain also exceeds this many times the combined sample noise of the two candidates; `0` turns the noise band off. |
| `TUNE_ONEGB` | `true false` | `1gb-pages` candidates, swept only when 1G HugePages are reserved. |
| `TUNE_MIN_FREQ_MHZ` | *(80% of max boost)* | A candidate whose clock fell below this many MHz while measured is treated as throttled and never adopted; `0` turns the check off. |
| `TUNE_GUESS_PREFETCH` | `2` | Prefetch mode of the `guess` seed. |
| `TUNE_GUESS_THREADS` | *(L3 ÷ 2 MB)* | Thread count of the `guess` seed; `-1` (XMRig auto) when the L3 size is unknown. |
| `TUNE_LIVE_WARMUP` | `60` | Seconds `tune --live` and `tune --confirm` wait after applying a candidate before sampling. |
| `TUNE_LIVE_SAMPLES` | `3` | Hashrate samples per candidate in `tune --live` and `tune --confirm`; the median is used. |
| `TUNE_LIVE_INTERVAL` | `30` | Seconds between those live samples. |
| `TUNE_CONFIRM` | `0` | `1` is the same as passing `--confirm` to `tune`. |
| `TUNE_CONFIRM_MARGIN` | *(`TUNE_MIN_DELTA`)* | Relative gain the tuned config must show over the previous one in `tune --confirm` to be kept. |
| `TUNE_HISTORY` | `0` | `1` is the same as passing `--history` to `tune`. |
| `AUTOTUNE_TARGET` | *(follows `autotune` config)* | `perf` or `efficiency` for `autotune` and `tune --now`; setup writes the configured target into the timer unit. |
| `AUTOTUNE_MODES` | `0 1 2 3` | Prefetch modes `autotune` and `tune --now` try. |
| `AUTOTUNE_WARMUP` | `60` | Seconds `autotune` waits after each restart before sampling. |
| `AUTOTUNE_SAMPLES` | `3` | Hashrate samples per prefetch mode in `autotune`; the median is used. |
| `AUTOTUNE_INTERVAL` | `10` | Seconds between those samples. |
| `AUTOTUNE_MARGIN` | `0.01` | Relative gain a prefetch mode needs over the current one before `autotune` keeps it. |

The scheduled autotune timer passes only `AUTOTUNE_TARGET` to its run, so `AUTOTUNE_MODES`,
`AUTOTUNE_WARMUP`, `AUTOTUNE_SAMPLES`, `AUTOTUNE_INTERVAL` and `AUTOTUNE_MARGIN` apply only to a run
you start yourself: `autotune`, `tune --now`, or the re-tune at the end of `upgrade`.

### Power & efficiency

RandomX hashrate isn't free, so `tune` records watts per candidate and can rank by hashrate-per-watt.
On Linux it reads the CPU-package energy counter (RAPL) automatically, with no configuration, run as
root. Watts are sampled under load and averaged over the measurement window, so the figure reflects real
mining power. `tune --efficiency` (or `TUNE_TARGET=efficiency`) then picks the most efficient config
rather than the raw-fastest, useful for a power-cost or heat/PSU-constrained rig; without a power source
it warns and falls back to `perf`. To measure whole-system wall power instead of the CPU package alone,
point `TUNE_POWER_CMD` at a source that echoes instantaneous watts.

The periodic `autotune` takes the same target: set `"autotune": "efficiency"` in `config.json` and the
scheduled run ranks prefetch modes by hashrate-per-watt (sampling watts over the same live window), instead
of `"performance"`'s raw H/s. The target is baked into the systemd unit at setup; the same RAPL/`TUNE_POWER_CMD`
sources and the same fall-back-to-`perf`-with-a-warning behavior apply. See
[Operations → Live auto-tuning](operations.md#live-auto-tuning-opt-in).

> NOTE: `hs_per_watt` is relative, not absolute. It only compares candidates measured by the same method on
> the same machine. Built-in RAPL counts the CPU package only (not RAM, board, PSU loss); a smart plug
> counts whole-wall AC. Don't compare the number across methods or across rigs.

### Reservation-aware thread tuning

RandomX wants its scratchpads backed by HugePages. `setup` reserves a pool sized for an estimated thread
count; `tune` then benchmarks thread counts within that reservation. A thread count that needs more 2 MB
pages than are reserved still runs, but the extra threads fall back to normal pages, so its benchmark is a
floor rather than a fair reading. `tune` flags each such candidate `hugepages_capped: true` in
`rigforge-tune.json` and ends with a note listing the capped thread counts. To explore a higher count
fully, resize the reservation for it and re-tune:

```bash
sudo RIGFORGE_THREADS=<n> ./rigforge.sh setup   # sizes the HugePages reservation for <n> threads
sudo reboot                                     # the GRUB HugePages change needs a reboot
sudo ./rigforge.sh tune                         # now <n> threads benchmarks with full backing
```

Without `RIGFORGE_THREADS`, `setup` sizes for a numeric `cpu.rx` pinned in the `xmrig` overlay, or
else the tuned `cpu.rx` from `tune-overrides.json`, so once you've pinned or tuned, a plain
`sudo ./rigforge.sh setup` keeps the reservation matched to the thread count the miner runs.

Reservation sizing also follows `xmrig.randomx.mode`. `fast` and `auto` keep the existing
topology-aware dataset reservation; XMRig may fall back from `auto` at allocation time, but that does
not promise a smaller reservation. Explicit `light` disables 1 GB pages and reserves 2 MB pages for
one shared 256 MiB cache, one page per mining thread, a 10-page buffer, and the configured extra
headroom: `128 + threads + 10 + ceil(hugepages_reserve_extra_mb / 2)`. It does not replicate the cache
per NUMA node. `hugepages_pool_ceiling_mb` still caps the persisted 2 MB pool.

After a mode change, `apply` renders the miner config immediately; re-run `setup` and reboot to resize
the persistent reservation. Runtime changes remain grow-only, and the co-resident-host guard retains an
existing sufficient pool, so a previous larger reservation is not reclaimed automatically.

For how to run `tune` (the command, `--live`, `--efficiency`, `--confirm`, `--history`, and `--clear`),
see [Operations › Tuning](operations.md#tuning).

---

## Kernel & system tuning (Linux only)

These are why a reboot is needed on Linux:

- HugePages (1 GB + 2 MB in fast/auto; 2 MB only in light). Backs RandomX memory with huge pages to cut
  TLB misses. Fast/auto sizing is topology-aware; light uses a single shared cache (see
  `util/proposed-grub.sh`). Making it persistent edits
  GRUB, which takes effect on reboot. RigForge merges its parameters into the existing
  `GRUB_CMDLINE_LINUX_DEFAULT` instead of overwriting it, so other kernel params are preserved (a
  boot-safety fix). It edits only when the file has at most one `GRUB_CMDLINE_LINUX_DEFAULT=` line and
  that line is one plain double-quoted value. A single-quoted value, a trailing comment, more than one
  `GRUB_CMDLINE_LINUX_DEFAULT=` line or a value containing an escaped double quote is refused: setup
  and uninstall leave the file untouched and setup prints the parameters to add by hand. RigForge
  writes `/etc/default/grub.bak` only if none exists, so the original is kept. After `update-grub`,
  setup reads the generated `/boot/grub/grub.cfg` through `sudo` (it is root-only on Ubuntu 24.04) and checks that its first (default) kernel entry carries
  exactly the requested HugePages and MSR parameters, in order, with the right count for each page size.
  When it does not (a `/etc/default/grub.d/*.cfg` drop-in on Ubuntu cloud images reassigns or appends to
  the variable), setup writes `/etc/default/grub.d/99-rigforge.cfg`, which removes every managed token from
  the inherited value, keeps unrelated arguments byte for byte and appends the requested ones, replaces the
  file atomically and re-runs `update-grub`. Setup never touches an existing `99-rigforge.cfg` that lacks
  its first-line marker or is a symlink, and writes nothing when the entry already verifies. If the default
  entry still lacks the parameters, or the file cannot be written, setup warns that the reservation is not
  in effect and does not ask for a reboot. If `grub.cfg` is unreadable even through `sudo`, has no kernel entry, or
  `GRUB_DEFAULT`, in `/etc/default/grub` or a later `grub.d` drop-in, selects an entry other than the first, setup warns that it could not verify and keeps the
  reboot request.
  `uninstall` deletes `/etc/default/grub.d/99-rigforge.cfg` (and a `99-rigforge.cfg.new` left by an interrupted
  write) when it is a regular file with the first-line marker, strips the managed tokens from `/etc/default/grub`
  and runs `update-grub` once, so `/etc/default/grub.d` holds what it held before setup and the generated config
  no longer carries them. When setup had to create `/etc/default/grub.d` itself, the drop-in's last line says so
  and uninstall removes the directory too once it is empty. A symlink or an administrator-owned file of either
  name without the marker, and every other drop-in, are left untouched. A host switched to
  [shared-host mode](shared-host.md) after setup keeps the drop-in, as it keeps the other boot settings.
- MSR access. Loads the `msr` module and sets the hardware-prefetcher / cache model-specific
  registers XMRig recommends for the CPU. (Blocked by Secure Boot; see
  [troubleshooting](operations.md#troubleshooting).)
- `hugetlbfs` mounts + memlock limits. Mounts the 1 GB HugePage filesystem and raises `memlock` in
  `fstab` and `limits.conf` so XMRig can pin memory. These edits are applied once (append-only,
  deduplicated) so re-runs don't accumulate duplicate lines.

macOS (best effort) doesn't expose HugePages or MSRs,
so those stages are skipped there; the macOS path sets XMRig accordingly (and there's no systemd
service, so you run the miner yourself). See
[Operations › Running on macOS](operations.md#running-on-macos).

---

## Service management (Linux)

- systemd unit. XMRig runs as the `xmrig` service, enabled at boot, restarting on failure.
- `cpupower` performance governor. Pins the CPU to its performance frequency so it isn't throttled
  down mid-hash.
- Bounded logs. Ordinary installs compress and retain seven `xmrig.log` archives; appliance mode
  omits the file log and uses the image-capped systemd journal.
- Hardened unit. The service runs as root (required for the MSR mod and HugePages) but with
  defense-in-depth sandboxing: `NoNewPrivileges`, `ProtectSystem=full` (read-only `/usr`,`/etc`,…),
  `PrivateTmp`, `ProtectControlGroups`, `LockPersonality`, and `ReadWritePaths` limited to the worker
  root. Directives that would break RandomX are deliberately not set: `PrivateDevices` (hides
  `/dev/cpu/*/msr`), `MemoryDenyWriteExecute` (blocks the JIT), and `ProtectKernelModules`.
- Scoped `memlock`. Unlimited `memlock` is granted to the service (`LimitMEMLOCK=infinity`) and,
  for manual runs, to the mining user only in `limits.conf`, not to every account via `*`.

---

## Appliance mode (`RIGFORGE_APPLIANCE=1`)

The Pithead appliance image runs from a read-only root with a volatile `/etc` overlay: anything
setup writes there disappears at reboot, and the image's boot path re-runs setup every boot
instead. `RIGFORGE_APPLIANCE=1` adapts setup to that contract (pithead#797):

- No package install. The toolchain is baked into the image at build; setup verifies the tools it
  needs and fails naming any that are missing, rather than attempting an install that can't work
  on a read-only root. A prebuilt worker needs no compiler at all — the every-boot re-run keeps
  mining even without one.
- GRUB skipped deliberately. The kernel cmdline — including any 1 GB-hugepage reservation — is
  owned by the image. Without that reservation XMRig falls back to 2 MB pages at 100%: working,
  with a small known cost.
- Units in `/run`. The systemd units render into `/run/systemd/system` and are enabled with
  `systemctl enable --runtime`, so the enablement lives and dies with the boot, matching the
  re-run-every-boot model.
- Runtime mounts only. `hugetlbfs` is mounted directly instead of via `fstab`, and the
  `limits.conf` memlock append is skipped — the unit already sets `LimitMEMLOCK=infinity`, and
  interactive runs are not an appliance concern.
- Host egress audit. On a rig-role image (`/data/pithead/machine-role` reads `rig`; a coordinator
  running a local miner is untouched), setup runs, after the API firewall step, the image's
  `/usr/local/sbin/pithead-egress-audit` with `PITHEAD_EGRESS_ROLE=rig`, so the log-only
  `inet pithead_egress_audit` table (counters and a rate-limited log, nothing dropped) is the
  rig-role render of pithead's egress map. The loader is idempotent: an unchanged render with the
  table live does not reload, so counters keep accumulating across setup passes. It is skipped when
  the image does not carry the loader, and a failed load warns and never fails setup.

Runtime tuning is untouched: `modprobe msr`, the grow-only HugePages sysctl, and the performance
governor all work on a read-only root. `setup --dry-run` previews the appliance decisions with the
same logic. On a normal install, leave the flag unset — nothing changes.

---

## Safety & idempotency

RigForge is built to be re-run:

- Idempotent edits. System-file changes (`fstab`, `limits.conf`, `/etc/modules`) are append-only
  and deduplicated, so running setup twice never doubles a line.
- Non-destructive workspace. A prior install is archived, not overwritten, and only once its replacement has built.
- Fail-fast with context. An `ERR` trap names the step that failed; config input is validated
  before the build starts.
- Tested. A dependency-free suite fakes all hardware and privileged commands so every supported
  platform's config generation and a full deployment (run twice for idempotency) are asserted on any
  machine; a Docker end-to-end run validates the real Linux path. See the project README's
  testing section.

---

## See also

- [Hardware Requirements](hardware.md) — the tuning knobs and L3 math.
- [Operations & Maintenance](operations.md) — commands, upgrades, and troubleshooting.
- [Configuration](configuration.md) — the keys that drive the generated config.
