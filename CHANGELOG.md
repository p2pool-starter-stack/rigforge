# Changelog

All notable changes to RigForge are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project aims to follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). The current version is in
[`VERSION`](./VERSION); see [`RELEASING.md`](./RELEASING.md) for how a release is cut.

## [Unreleased]

## [1.20.0] - 2027-01-01

### Upgrade notes

- **A new install refuses a code folder that a normal user can write to (#783, #827).**
  On Linux, `setup` and `upgrade` install units that run as root from the RigForge folder. They now stop when a non-root user could change that code or a folder above it, and name the first path that fails. Clone with `sudo` into `/opt`, as [Getting Started](docs/getting-started.md) now shows, or pass `--no-root-guard` to accept the folder as it is. That exception is recorded and also covers later upgrades. A git install whose miner service is already installed keeps working: if `/etc/rigforge-root-guard` does not exist yet, it is allowed once with a warning, the allowance is recorded in that file, and its remote upgrades continue. The check asks only whether a miner service is installed, not which folder it uses, and the file records one folder: the first clone on that machine that gets the allowance keeps it. Any other user-writable clone, the original install included, is then refused until you make it root-owned or run it with `--no-root-guard`, which moves the record to it. An install without `.git`, for example from the release archive, gets no such allowance: make its folder root-owned or pass `--no-root-guard`. See [Operations › Privileges](docs/operations.md#privileges).
- **Homebrew: do not upgrade from 1.19.0 or older yet.**
  Those releases keep `config.json` and the backups inside the folder that `brew upgrade` replaces. The tap still installs 1.19.0. Run `brew pin rigforge` now; the steps for the change come with the new formula (#787). See [Getting Started › Upgrading brew](docs/getting-started.md#upgrading-brew-from-v1190-or-older).
- **`xmrig.randomx.mode: "auto"` picks light mode below about 2080 MiB of available memory (#683, #801).** On Linux, a miner that already runs in fast mode keeps it. When the available memory cannot be read, as on the default macOS path, `auto` keeps its setting and `setup` reports `available memory unknown`; on Linux `doctor` reports it too. The default stays `fast`.
- **`restore` no longer takes `HOME_DIR` from the backup (#900).**
  It keeps the value this install has, warns when the backup's was different, and puts the tuning files in this install's worker folder. If a rebuilt rig needs its own `HOME_DIR`, run `setup` with it before you restore.
- **An invalid `xmrig.cpu.rx` is refused (#531, #773).** Examples are an empty list or a CPU number the machine does not have. Such a value used to reach XMRig unchecked.
- **Environment overrides meant for the test suite, such as `SYSTEMD_DIR` and `XMRIG_VERSION`, now need `RIGFORGE_TEST_OVERRIDES=1` (#895).** The settings documented for operators are unchanged.

### Added

- **Update an appliance rig over the control port (#699, #955, #956, #957).**
  `POST :8082/update` accepts a request for an operating-system update and answers at once. The appliance's own updater then downloads and checks the update, and `GET :8082/update/status` answers with the outcome, also after the reboot. Only `ACCESS_TOKEN` and the names in the new `ACCESS_TOKENS_UPDATE` list may use them. Requests are rate-limited, a second update is refused while one runs, and a rig that is not an appliance never runs one: it answers 403, or 202 and then the status `rejected` with a pointer to the git upgrade path.
- **Restart the miner over the control port (#874, #921).**
  `POST :8082/restart` restarts the miner. Only `ACCESS_TOKEN` and the names in the new `ACCESS_TOKENS_RESTART` list may call it. It has a cooldown and is refused during a thermal hold. The request can still be answered 202 then and be rejected afterwards, so poll `GET :8082/status?change_id=<id from the 202>`.
- **Release a rig from its Pithead (#681, #954).**
  `POST :8082/release` asks the rig to replace its `ACCESS_TOKEN`. Only `ACCESS_TOKEN` itself may call it. The answer 202 means accepted, not done; the outcome is in `status.json` on the rig and the new token in the file `released-token`. After a successful run the old `ACCESS_TOKEN` no longer works, unless an entry in `ACCESS_TOKENS` has the same value: named tokens stay valid until you remove them. The changes, upgrades and restarts it had staged are dropped. `control` and `control_upgrade` are off and `api_allow_from` is empty, so the control port stays closed until you set `api_allow_from` and turn `control` on again on the rig. Until then the read API ports are not limited to one address. On an appliance rig, change the token in the appliance's own configuration too, because a reboot can bring the old settings back. The miner can restart. A system update that was accepted earlier is not dropped and can still run. If the run fails, the old token can stay usable until you finish it on the rig, as [Operations](docs/operations.md) describes.
- **Package routes for Debian, Ubuntu and Homebrew (#731, #732, #782, #785, #795, #805, #806, #808, #833).**
  The release carries a `.deb`, and there is a Homebrew tap for macOS. Its formula does not install the build tools yet, so use a git clone for a new install on a Mac (#787). Installing changes nothing until you run `rigforge setup`. A later update of the `.deb` runs the RigForge upgrade by itself, which can rebuild and restart the miner. `upgrade`, dependency handling and remote upgrades recognize a packaged install. The signed apt feed is not live yet; [Getting Started › Choose an install route](docs/getting-started.md#choose-an-install-route) says what works today.
- **State can live apart from the code (#780, #781, #826).**
  `RIGFORGE_LIB` and `RIGFORGE_STATE` name the two folders. The `.deb` sets both and the Homebrew formula sets `RIGFORGE_STATE`; a git checkout behaves as before.
- **On an appliance rig, `setup` loads the image's audit table for outgoing connections (#796, #910).**
  The table counts and logs and blocks nothing. An image without it is left as it is.
- **Per-thread CPU pins and topology evidence (#531, #773).**
  An explicit `xmrig.cpu.rx` list with one CPU per thread is accepted. A list longer than the `threads` cap, or than the thread count XMRig picks by itself, is cut to its first entries. The support bundle includes the hardware topology that XMRig saw, when the miner can export it and a `timeout` command exists; otherwise `manifest.json` names the reason, such as `no-timeout-binary`.
- **Changes replaced before they ran are reported as `superseded` (#817, #961).**
  A replaced config change used to stay `pending` forever, and a replaced upgrade request left no record.
- **`doctor` shows which CPUs the miner's threads run on (#531, #773)**, and warns when other accounts can read `config.json` (#838).

### Changed

- **XMRig 6.27.0 (#982, #983).**
  `setup` and `upgrade` build it from source. On a shared host the miner stops while it builds, and stays stopped if the build fails, also when a remote upgrade then rolls back (#1000). Start it with `sudo ./rigforge.sh start`. Hashrate on an AMD EPYC test rig is the same as with 6.26.0. Solo mining with `daemon-zmq-port` is not tested with this version.
- **The API refresh starts fewer programs (#818, #848)**, and the feed server and the control receiver no longer wake up twice a second (#852, #854). Both leave more of the CPU to the miner.
- **On Linux, a root-owned code folder keeps the worker folder root-owned too (#894, #895).**
  This needs every folder above the worker folder to belong to root and to be writable by root alone. The miner program, its checksum, the tune files and the log are no longer handed to the operator account there. Symbolic links inside the worker folder are removed with a warning, and a miner program that root does not own is rebuilt. `config.json` stays the operator's.
- **HugePages boot settings survive Ubuntu cloud images (#914, #917).**
  `setup` writes a GRUB drop-in when another drop-in would override its settings, and checks the generated boot entry. `uninstall` removes the drop-in and regenerates the boot menu (#915, #926).
- **`stress` and the benchmarks use only the `cpu` section and the other XMRig settings that RigForge knows (#900).** Other settings, such as a custom `wrmsr` list, are left out, and GPU mining is off, so results can differ from earlier runs.
- **`uninstall` removes the control state and leaves wildcard `memlock` lines alone (#825, #835).**

### Security

- **Secrets stay out of program arguments, messages and world-readable files.**
  Pool passwords and the API token no longer pass through `jq` arguments (#884, #900). Pool addresses, pool user names and proxies still do. A rejected token, or a pool address or proxy in `config.json` written with a user name or password before an `@`, is no longer repeated in the error (#886, #888). The question for the pool address in the first `setup` still shows an address that it rejects. RigForge creates and restores `config.json` readable by its owner only (#837, #838, #900). `setup` and `upgrade` also try this on an existing file; check it with `ls -l config.json`.
- **The API token goes to the miner's API port only while the miner runs (#838).** It used to go there every 15 seconds, also with the miner stopped.
- **A control change to the proxy of a pool with a stored password must send that password again (#895).** Otherwise a changed proxy could have received a stored password.
- **Root checks more of the names it uses inside folders that another account can write.**
  More privileged steps check the control spool, the status records, the tune files, the swap marker, restore archives and the benchmark config before they use them (#837, #883, #887, #900). `backup` and `support-bundle` do not replace an existing archive, and refuse an archive name that is already a link (#978, #981). Both leave out a tuning file that is a symbolic link, and a support bundle also a miner log, miner config or benchmark record that is one (#948, #997). Reading these files now needs Perl with its `Fcntl` module, which Debian, Ubuntu, macOS and the Pithead appliance image have; whoever builds another image must include it. Run `restore` with `sudo` only where root alone can change the folder of `config.json`. The API firewall rules live in the root-owned unit folder (#895).
- **The control port blocks an address after ten wrong tokens in a minute (#699).** It then answers 429 to GET and POST requests from that address, also with the right token, until the minute has passed. It works from the next `setup` or `upgrade` on, which renews the control unit.
- **The feed server and the control receiver drop a client whose request has not arrived within ten seconds (#889).**

### Fixed

- **The thermal watchdog works when something else is wrong (#812, #834).**
  An unrelated error in `config.json` used to stop it, so a hot miner kept running. A miner started during a hold is now stopped again, and a `max_temp_c` with a leading zero is read correctly.
- **`tune` and `autotune` no longer overlap, and the next run undoes the candidate that a killed sweep left in place (#870).**
- **Tuning results are compared fairly (#814, #815, #839, #843).**
  A reading without a power figure is compared on raw hashrate, `autotune` measures a winner a second time before it adopts it, and a plain `tune` keeps the settings that an earlier run pinned.
- **The `threads` cap respects the CPUs the service may use (#746, #764).** This closes the known issue of 1.19.0.
- **`TUNE_` and `AUTOTUNE_` settings survive the `sudo` re-run (#823, #832).**
- **RigForge refuses to edit a GRUB line it cannot parse and keeps the first backup (#813, #830).** The rewrite used to drop kernel parameters from such a line.
- **A remote upgrade that could not fetch says so, and an unfinished install is run again (#816, #840).** Files that a remote upgrade creates belong to the owner of the checkout (#798, #800).
- **The control receiver refuses more invalid values at once (#821, #942).**
  It answers 400 to a `max_temp_c` written with spaces or with digits other than 0 to 9, and to `NaN` or `Infinity`. Some other invalid values, such as `watchdog_interval_min` 0, still get 202 first and the status `rejected` afterwards.
- **`api-refresh` reports a failed write, and `restore` saves the current `config.json` before it replaces it (#820, #841).**
- **An interrupted `restore` keeps the old tuning file instead of a half-written one (#996).**
- **HugePages are sized correctly when the L3 cache is printed in GiB (#819, #831).**
- **`uninstall` switches off each service on its own (#663, #742).**
  One missing unit file used to leave the others enabled, and they showed as not found after a reboot.

## [1.19.0] - 2026-11-19

### Added

- **Validated XMRig configuration overlay (#526, #604).**
  A top-level `xmrig` object in `config.json` sets XMRig keys RigForge does not model. It is deep-merged after tuned overrides and before the `threads` cap. `apply` and `apply --dry-run` now validate a staged copy with `xmrig --dry-run` before anything is installed, so they need the built XMRig executable and at least one enabled pool. A parser failure leaves the live config and service untouched. `pools`, `http`, `donate-level`, `donate-over-proxy`, `opencl` and `cuda` are protected and refused. An undocumented key warns but is passed through. A knob set in `xmrig` is operator-owned, so `tune` leaves it alone, and a `tune` candidate that cannot be rendered with the overlay is skipped. `doctor` and `tune` report the pinned dotted key names. The sister feed's `config` block carries the overlay as read-only context when it is non-empty; writes to it through the control path are still refused.

- **RandomX mode and initialization are configurable (#532, #605).**
  `xmrig.randomx.mode` (`fast` by default, `auto` or `light`), `init` and `init-avx2` are now settable instead of hard-coded. An explicit `light` reserves 2MB HugePages only, so a host with little free memory can mine; `auto` can fall back inside XMRig but still reserves for `fast`. `apply` renders the config. To resize the persistent reservation, re-run `setup` and reboot; the reservation never shrinks automatically. `doctor` reports the configured mode, `doctor` and `status` report the live algorithm when it is not `rx/0`, and `doctor` warns before a `fast` start when available memory plus free HugePages is below about 2080 MiB.

- **Solo mining against a node, with node health reported (#528, #645).**
  A pool entry accepts a `daemon+http://` or `daemon+https://` URL, or `"daemon": true` on a bare host and port, plus `daemon-poll-interval`, `daemon-job-timeout` and `daemon-zmq-port`. A scheme URL implies `daemon: true`, and an explicit `false` with it is refused. `socks5` and `tls-fingerprint` are refused on a daemon pool because the pinned miner ignores them, and `self-select`, `submit-to-origin` and `spend-secret-key` warn and are dropped. Daemon HTTPS encrypts but does not authenticate the peer, and `doctor`'s HTTPS RPC check uses curl CA verification, so it can warn while the miner connects. The sister feed labels these connections `connection.mode: "daemon"`, inferred from the active configured pool when XMRig's summary lacks it, and `doctor` and `apply` warn on node problems instead of treating missing Stratum shares as an outage.

- **Opt-in shared-host resource profile (#577, #611).**
  `shared_host` (`cpu_quota_percent` 1 to 10000, `memory_max_mb` 3072 to 1048576, and `existing_host_tuning: "preserve"`) runs the miner and RigForge's own compile and tune helpers inside an owned `rigforge.slice` on a Linux systemd host with cgroup v2 and no swap, leaving at least 1024 MiB outside the ceiling. `existing_host_tuning: "preserve"` is required when converting an already installed dedicated unit, which also means stopping the miner first. RigForge verifies the effective limits after systemd activates them and refuses to start the miner if they cannot be read back. The unit has no auto-restart, so a failed budget check leaves the miner stopped; after a failed `setup` or `upgrade` that stopped it, run `start`. While a loaded unit is out of profile, starts and restarts are refused until `apply` runs, but the watchdog thermal stop still works. The profile uses ordinary pages and leaves existing host settings alone; full `tune`, `bench` and `stress` are refused. Setup and `upgrade` size the rebuild to `memory_max_mb` and stop a running miner first. Disabling the profile stops the slice once it is empty. See [Shared-host profile](docs/shared-host.md).

- **JSON health reports (#440, #606).**
  `doctor --json` writes one JSON object to stdout (`version`, `exit`, `summary` and `checks` with `id`, `status` and `message`) with stable check IDs, and the human report goes to stderr. Automation should use `exit` rather than row statuses: a critical finding has status `warn`, and `fail` is reserved. On non-Linux hosts the Linux-only check is skipped and `checks` is empty.

- **A warning when the source configuration changes after generation (#445, #609).**
  `doctor` and `status` report whether `config.json` and the tune overlay still match the last generated miner config, and point at `apply` when they differ. The record is written only when the staged config is published, never for a refused or dry-run `apply`.

- **Benchmark verification and a bounded stress test (#533, #610).**
  `bench` now runs XMRig's offline benchmark with its known seed and reference hash and reports H/s only for a verified result. Offline `tune` rejects a whole candidate if any iteration fails hash verification. `bench --submit` explicitly publishes the result to the upstream benchmark service, which receives hardware and performance information, and verifies it online; `bench --verify ID` repeats that check. Benchmark state is saved to `rigforge-bench.json` and included in `support-bundle`. `stress [--minutes N]` (default 30, range 1 to 1440) is a Linux offline load test that reports pass or fail and peak temperature, re-runs under sudo like `tune` and `bios`, and has a shell completion entry. On normal completion, error or interrupt it restores the prior miner state, timers included; an over-temperature failure instead leaves the miner stopped under a thermal hold that the watchdog lifts after cooling. Plain `bench`, offline `tune` and `stress` submit nothing. The `bios` confirmation now points to `stress` before retuning.

- **The sister feed identifies the rig (#452, #637, #680, #694).**
  `rigforge.appliance`, `rigforge.stamp` (the baked `RIGFORGE_REF` provenance), `rigforge.os_version` (the appliance image marker, `null` on standalone rigs) and `rigforge.rig_id` (echoed from the new optional top-level `rig_id` config key, empty by default and never invented) are added. Authenticated summary reads also carry `rigforge.identity` (a truncated MAC prefix, a truncated board UUID and the CPU model). The unauthenticated feed never carries `identity`, and none of these values authenticates anything. Additive: existing consumers are unaffected.

- **RigForge's own fetches can go through a SOCKS5 proxy (#668, #674).**
  `tor_socks5` (`host:port`) routes `upgrade --check`, the pinned XMRig clone in `setup` and `upgrade`, and the remote-upgrade `git fetch` through one proxy with remote DNS and no direct fallback. The proxy is checked before an upgrade starts, an unreadable config is refused, and `NO_PROXY`, curlrc and git system or global config cannot bypass it. `doctor` gains a `tor-socks5` row. RigForge does not install or run Tor.

### Changed

- **Appliance rigs default to Tor and refuse a non-zero DONATION (#696, #697).**
  On an appliance rig, `setup` writes `tor_socks5: "127.0.0.1:9050"` into `config.json` once when the key is absent; `upgrade`, `apply` and the control path treat an unset key as that local default. An explicit `null` is the direct opt-out, and plain hosts keep their current behavior. Because the donation pool would dial direct, `DONATION` must be `0` while `tor_socks5` is set: `setup`, `upgrade`, `apply`, `autotune`, `tune`, `bios` and the control applier and upgrader refuse a higher value, and so does the control receiver (HTTP 400; an unreadable config is refused too), including on an appliance rig whose `tor_socks5` is unset. A rig that already carries a non-zero `DONATION` keeps its watchdog (thermal stop and wedge recovery), sister feed, `status` and miner start working; the feed reports the conflict as `health.config_conflict` until `DONATION` is set to `0` (#762, #763). With `tor_socks5` set, `setup`'s package-manager installs (`apt`, `dnf`, `pacman`, `brew`) also go through the proxy; only the `jq` bootstrap, which runs before the config can be read, stays yours to route.

- **XMRig logging defaults to plain output (#530, #693).**
  Linux rigs now get `colors: false`, so the log and journal carry no ANSI escapes, and the 60 second report cadence is pinned explicitly. `verbose`, `syslog`, `print-time` and `health-print-time` are set through the `xmrig` overlay. The support bundle records the five logging values in effect (`xmrig-logging.json`). The change reaches a running miner at the next `apply`.

- **RigForge owns the generated XMRig config (#529, #608).**
  The generated `config.json` now sets `autosave: false` and `watch: false`, so XMRig no longer rewrites it or hot-reloads a hand edit. Edit the repo-root `config.json` and run `apply`; a hand edit to the generated file is overwritten at the next regeneration. On Linux, `setup` now restarts the miner when the generated config changed or XMRig was rebuilt; an unchanged `setup` re-run still leaves a running miner alone, and a `setup` with a reboot pending only enables the service. A missing `config.json` after generation no longer aborts `setup`.

- **Pool fields are preserved (#527, #607).**
  Optional pool keys that RigForge used to drop, including `rig-id`, `nicehash`, `algo`, `coin` and `sni`, now pass through to the generated config, and an invalid `algo` or `coin` is rejected.

- **Stratum password guidance points at the Pithead dashboard (#661).**
  The setup prompt and the integration guide send you to the **Connect a miner** block for the shared secret, and note that `pithead setup`, `up`, `apply` and `status` say whether authentication is on but never print it.

- **Benchmark claims are qualified (#580, #639).**
  The README no longer quotes numeric uplifts. The benchmark report presents the earlier results as historical observations with CPU-package (RAPL) power only, adds a candidate comparison protocol, and states that the existing numbers carry no submitted benchmark IDs. A dated report for the baked revision is still outstanding (#580).

- **`rigforge.sh` must stay beside its bundled `util/` directory.**
  `rigforge.sh` now sources its helpers from the adjacent `util/` directory when it starts, so every command, not only `setup`, needs `util/` beside it. Keep the two together.

### Fixed

- **The `threads` cap is honored (#588, #632, #601).**
  XMRig 6.26.0 ignores a bare integer `cpu.rx`, so the setup cap was silently dropped and the miner used every core. `cpu.rx` is now written only in forms XMRig honors: an empty profile object `{}` for auto (it was `-1`), a profile object when a count is requested, or the observed auto array. On Linux, a bounded probe finds the profile XMRig picks on the host, and every requested count, the setup cap and each tune candidate, is clamped to it, so a cap cannot raise the thread count above what the probe observed. If the probe cannot run, RigForge warns and applies the cap without that ceiling (see also Known issues). Rigs that set `threads` mined on every core before this fix and will drop to the capped count after `apply`, with a corresponding hashrate change.

- **A failed shared-host safeguard render no longer leaks a secret-bearing temp config (#666, #673).**
  A failing `jq` exited before the temporary `config.json` (pool passwords, `ACCESS_TOKEN`) was removed, and each retry left another copy in the build directory. The render now returns an error, reports through the normal render-failure path and cleans up.

- **A failed, unloaded control receiver no longer blocks later runs (#659, #675).**
  After control was disabled while the receiver unit was in the failed state, `setup`, `upgrade` and `apply` refused to run ("control receiver could NOT be reconciled") until `systemctl reset-failed`. A failed, unloaded receiver is now treated as stopped.

- **Upgrade hands the rebuilt tree to `miner_user` before restarting the miner (#660, #676).**
  A `miner_user` rig used to restart its miner before it owned the rebuilt XMRig tree.

- **The shared-host start guard no longer blocks the watchdog's stop path (#665, #677).**
  A `shared_host` rig whose loaded unit was out of profile exited every watchdog tick at the guard, so a miner above `max_temp_c` was never stopped and wedge recovery did nothing. The guard now runs only before the two start actions, the thermal-hold lift and the wedge restart.

- **`status` names the shared-host profile instead of staying silent (#744, #745).**
  When `config.json` exists, `status` now always prints a shared-host profile block: the effective limits when enforced, `Not enforced: <reason>; run apply`, `Unsupported: <reason>`, or `Resource profile: unknown` with the reason when it cannot read `config.json`, for example without sudo. It never prompts for a password and exits 0.

- **Tests and tooling.**
  - Load requests started by the `api-impact` phase no longer outlive it while holding the rig lock and failing later phases (#653, #671).
  - The API allowlist's accept rule is proven from a non-loopback source, and `shared-host` is refused as a worker-proof group (#667, #679).
  - Docs replay, API allowlist and uninstall checks are automated (#586, #617).

### Known issues

- On a host where `xmrig.service` is limited to fewer CPUs than the host has (an `AllowedCPUs=` drop-in or a cpuset), the `threads` cap and a tuned thread count are compared with an auto-selection measured outside that limit, so a value above XMRig's in-service auto-selection can oversubscribe the allowed CPUs. Unrestricted hosts and the shared-host profile are unaffected (#746).

## [1.18.1] - 2026-11-08

### Changed

- **XMRig donation is opt-in, and lowering it takes effect (#602, #603).**
  Omitted `DONATION` now defaults to zero; explicit values in `config.json` are preserved.
  Existing XMRig builds rebuild once on upgrade to install a compiled donation minimum of zero.
  Subsequent donation reductions take effect on `apply`, which restarts XMRig, without rebuilding.
  `doctor` warns when the donation level XMRig reports differs from the configured value. A rig that omits `DONATION` now reports `0` in the feed's `config` block, where it used to report `1`.

- **Appliance rigs refuse pool edits from the control path (#583, #590).**
  On an appliance rig Pithead's configuration owns the pool, so a Worker Inspect pool edit used to look applied and then revert at reboot. A control request that contains `pools` now finishes `rejected` with reason `appliance-pools-read-only` before any config write, including a request that mixes pools with tuning. Tuning-only requests still apply, and ordinary rigs still accept pool edits. HTTP 202 still means staged; poll the change ID for the outcome.

- **Quick-start clones are pinned to the release tag, and the upgrade recipe follows (#584, #585).**
  The README and getting-started guide clone `--branch v1.18.1` instead of the default `develop` branch. A tag checkout is a detached HEAD, so the documented upgrade is now `git fetch --tags && git checkout vX.Y.Z && sudo ./rigforge.sh upgrade`, and the `upgrade --check` hint and help text say the same.

### Fixed

- **A failed XMRig rebuild no longer removes the live miner (#612, #615).**
  `setup` and `upgrade` used to move the live `xmrig/` tree aside before cloning and building its replacement, so a failed clone or build left no binary or `config.json`, and repeated failures pruned the last good archive. Every existing build rebuilds once on this upgrade (#602), so the rebuild now happens in `xmrig.new` beside the live tree and is swapped in only after it succeeds.

- **A rebuilt miner is activated with a valid configuration (#635, #652).**
  The candidate `config.json` is written and validated inside the new build before the swap, so a failure leaves the live miner untouched. The swap is recorded before its first rename, and the next `setup` or `upgrade` rolls an interrupted swap forward or restores the archive.

- **A failed config render keeps the last valid miner config (#634, #651).**
  The XMRig config used to be rendered straight into the live `config.json`, so a failing write truncated it. It is now rendered, overlaid, clamped and validated in a temporary file and installed only when complete, with the previous contents restored if the final write fails; the runtime apply then returns an error instead of restarting the miner on a stale config. A malformed `tune-overrides.json` now fails the render instead of being skipped silently.

- **Setup and upgrade still apply the API firewall when the sister API fails to start (#613, #614).**
  A failed sister API made `setup` and `upgrade` abort before the firewall, so a new `api_allow_from` was never applied and upgrade also skipped its miner restart and ownership reconciliation. Both now finish the control path, firewall and remaining steps, then warn and exit non-zero, as `apply` already did.

- **The sister API and control receiver start from a private home checkout (#362, #595).**
  Their unprivileged `DynamicUser` could not open the Python entrypoint under a `0750` home, so the sister API stayed down while `apply` reported success. Each entrypoint is now loaded through systemd credentials beside its config, and `apply` reports sister-API render, start, refresh and listener failures with a non-zero exit after completing the rest of its reconciliation.

- **A rejected miner restart is no longer reported as applied (#630, #648).**
  `apply` used to swallow a failed `systemctl restart`, so `apply` and the control path recorded the new payout as applied. `apply` now warns, finishes its reconciliation and exits non-zero, and control-apply rolls back with reason `could not restart the miner` unless another failure reason was already set.

- **Remote upgrade fails closed when its throttle state cannot be saved (#636, #650).**
  A failed `flock` or attempt-timestamp write was ignored, so with an unwritable timestamp every newer-version remote upgrade ran without a rate limit. Either failure now refuses the upgrade as `failed`.

- **The persistent HugePages ceiling holds when reserved headroom is preserved (#633, #642).**
  With `hugepages_pool_ceiling_mb` set and non-zero reserved headroom, the guard that preserves a co-resident reservation could replace a correctly capped proposal with an oversized existing 2MB reservation. An existing reservation is now kept only when it meets demand and stays within the 2MB ceiling; the 1GB pool is still excluded.

- **The thermal watchdog retries after a failed stop or start (#631, #638).**
  The hold was recorded even when stopping the miner failed, and cleared before a recovery start succeeded, so later timer ticks could skip the retry, including after `max_temp_c` was removed. The hold is now created only after a successful stop and cleared only after a successful start; a failed command warns and the next tick retries.

- **Tests and tooling.**
  - The worker↔Pithead gate can bind its results to an exact head, platform and plan and print one `worker-proof:` receipt, checked by a new validator (#620, #641).
  - The `network` phase waits up to 30 seconds for the sister snapshot to recover after a restart before its wire check (#563, #654).
  - The coverage runner verifies a cached `jq` against its pinned checksum on every use and clears stale reports before setup (#621, #643).
  - Contract-harness credentials no longer appear in process arguments (#559, #561).
  - `make test-suite` fails when the aggregate suite exits early with status zero, and the timer-refresh fixtures run under macOS Bash 3.2 (#549, #593).
  - markdownlint-cli2 is pinned to 0.23.3 and watched by the weekly tool-pin check (#544, #592).
  - A hosted CI job runs real `setup` from a `0750` home on fresh Ubuntu 24.04, and the control harness waits for listener readiness before its first POST (#362, #595).
  - The real-hardware `dev-fee` phase proves the one-time donation rebuild and the runtime reductions on a freshly built miner (#602, #603).

### Security

- **The public configuration revision no longer lets a feed reader test pool-password guesses (#629, #647).**
  The `revision` served beside the masked feed was a bare SHA-256 of the unmasked config, so anyone holding the feed could check password guesses offline. It is now keyed with a per-rig random secret in `.rigforge-revision-key` (mode 0600, git-ignored, never served, not in backups or support bundles). The first feed refresh after upgrading creates the key, so every rig's revision changes once with no new `last_change_id`; a poller that flags unrecorded revision moves will report one drift per rig. Deleting the key causes the same one-time move.

- **A revoked token can no longer keep writing through a stale control receiver (#626, #640).**
  When a named token was revoked and the control receiver could not be replaced, the old process kept the token it had loaded and its writes were still applied. The receiver is now stopped before any unit or credential change, and killed if systemd refuses the stop; if both fail, the run warns that revocation is not confirmed. `setup`, `upgrade` and `apply` exit non-zero when the receiver cannot be reconciled, after still reconciling the firewall, and `apply` records a failure reason for the control path. The receiver unit is now `Type=notify` and reports ready only after it has loaded credentials and bound its port. Disabling control now removes the unit files even when remote upgrade was never enabled. `docs/pithead-integration.md` describes where the revocation boundary sits.

- **The writable control receiver stays down when the API firewall fails to load (#628, #646).**
  On first enable, a rejected `nft` load used to leave the receiver running without its source restriction (bearer auth still applied), and at boot nothing ordered the receiver after the rule load. The receiver unit now loads the firewall in `ExecStartPre` and refuses to start if `nft` rejects the rules, and a settings change stops the receiver, loads the rules, and only then restarts it.

- **The root remote-upgrade throttle no longer uses receiver-writable files (#627, #644).**
  The root upgrader opened its throttle lock and timestamp in state the unprivileged receiver could write, so a compromised receiver could plant a symlink and redirect a privileged write. Throttle state now lives in the upgrade unit's own `0700` state directory, unsafe objects are refused, and lock or timestamp errors fail closed. The old files are not migrated, so the first remote-upgrade attempt after upgrading starts a fresh cooldown.

## [1.18.0] - 2026-10-02

### Added

- **One access token per consuming stack: `ACCESS_TOKENS` (#516, #521).**
  An optional name-to-token map beside `ACCESS_TOKEN`. Every entry authenticates the sister API (`:8081`, raw or its own HMAC-derived read bearer, under the same rule `ACCESS_TOKEN` already had) and the writable control path (`:8082`). A production stack and a bench that borrows the rig can therefore hold separate credentials and rotate them independently. `ACCESS_TOKEN` stays the master: it is XMRig's own `:8080` token and the credential the control path's liveness and rollback probe uses. A named entry is a full control credential, not a read-only one. The support bundle masks `ACCESS_TOKENS` values too.

- **The read feed keeps recent control outcomes (#519, #525).**
  `rigforge.control_history` mirrors the control path's `changes/` ring, in the same `{change_id, status, reason}` shape as `rigforge.control`. A consumer without the control token can therefore still read an earlier change's terminal result after a second change supersedes it. A malformed entry is dropped without hiding the entries after it.

- **First-run setup for `.onion` pools (#520, #548).**
  Setup recognizes an onion pool, explains that Tor must be installed and running, and writes the default SOCKS proxy or a validated interactive override. `doctor` warns when a configured proxy does not accept TCP connections. The check is advisory and never dials a stopped, proxied miner directly.

### Changed

- **`control` implies the sister feed (#507, #517).**
  A rig configured with only `control: "enabled"` now also serves the enriched read-only feed, because Pithead confirms an applied change through that feed. The implication is local only: `api` still cannot be turned on remotely, and a `control_port` equal to `api_port` is now refused. `doctor` derives the same implication.

- **The API refresh no longer spawns a process per core, and runs at normal CPU priority (#540, #541).**
  Per-core clocks are read without spawning processes, so the feed stays fresh on many-core rigs while they mine, including right after a thermal control apply.

- **Contribution rules (#496, #497).**
  `develop` merges on green checks plus an adversarial-review status recorded on the head by a session that did not author the change, as a squash after the branch is current. `AI_RULES.md` is the shared source for `AGENTS.md`, `CLAUDE.md` and `.cursorrules`.

### Deprecated

- **macOS is no longer a supported platform (#493, #504).**
  The macOS CI runner and its native e2e legs are gone. The Darwin code paths keep working but are marked deprecated and are untested as of 2026-09-14. The docs say so wherever macOS was described as supported.

### Fixed

- **A claimed control apply always records a terminal outcome (#509, #511).**
  An EXIT trap armed when the change is claimed records `failed` if the run dies mid-apply, instead of leaving it `pending` forever. The apply oneshot gets an explicit 600-second start timeout, so a slow full-path apply is no longer killed and then reported as a failure.

- **Remote upgrades are no longer killed by systemd's 90-second start timeout (#510, #524).**
  The control-upgrade oneshot fetches, checks out and rebuilds XMRig, so it opts out of the start timeout. Its throttle bounds how often it runs.

- **A control upgrade that dies records a terminal outcome (#535, #536).**
  Control upgrade shares control apply's EXIT floor. A run killed after it claims the intent no longer leaves `started` as its final record.

- **Partial refresh profiler overrides are cleaned up (#552).**
  The override is claimed before its contents are written and staged before atomic publication. A staging retry or a refused allocation is cleaned up.

- **Release e2e gates fail closed when mutation or restoration fails (#491, #492).**
  Later mutation phases stop after a failed prerequisite, cleanup errors reach the exit status, and recovery snapshots and original upgrade refs remain available until config, source, apply and runtime restoration succeed.

- **Tests and tooling.**
  - The bench e2e harness now drives a DONATION control apply on a real rig (#509, #512) and proves `ACCESS_TOKENS` live (#516). Its network phase proves that `control` implies the feed (#507).
  - Harness setup normalizes `control` and `control_upgrade` off before clearing a token (#514). `set_cfg` surfaces apply's error and exits 2 on a failed apply (#514, #522).
  - The control setup token is kept out of `jq` arguments (#560).
  - The apt prerequisite retry loop is driven end to end (#449, #498). The BSD watchdog assertion count is normalized (#501, #503).
  - File-budget baselines are pinned immutable (#500).
  - Timer-driven refresh timings are captured around thermal applies (#546, #547).
  - A v1.17.3 performance baseline is recorded for one bench rig (#490).
  - CI tool pins are refreshed (shfmt 3.14.1, diff-cover, zizmor) (#543).

## [1.17.3] - 2026-09-08

### Fixed

- **The topology leak scanner and its self-test now run on macOS (#487).**
  Its regex extraction no longer depends on GNU grep, while binary files remain excluded.

- **Linux CI no longer hangs in the tune median regression fixture (#482).**
  The blocking FIFO duplicate was removed; deterministic median conversion and tune throttle/adoption coverage remain.

- **Privileged control consumers are isolated and serialized (#479, #480).**
  Apply and upgrade share one root-owned lock, upgrades claim intents only in a systemd-created root-only runtime directory, and a post-rename sync error returns an accepted warning with the real change id instead of a false-negative `500`.

- **Appliance and control logging/storage stay bounded (#477, #478).**
  Appliance upgrades remove the legacy persistent XMRig log and route output only through the image-capped journal. The authenticated receiver bounds apply/upgrade requests, orphan spool temps, and pending-marker temps.

- **An in-progress sister-feed refresh no longer looks unscheduled (#476).**
  `doctor` and the real-hardware gate accept a retained payload while an active refresh temporarily hides the timer's next activation; missing payloads still fail.

- **Appliance journal evidence ignores ANSI color codes (#483).**
  `doctor` and the real-hardware gate can recognize healthy MSR setup and pool jobs in XMRig's colored systemd output.

- **Dependency-free checks report their results cleanly on macOS (#484, #485).**
  Extracted e2e helper checks use the suite's result counter, and an intentionally absent fixture no longer leaks a false shell diagnostic.

- **Accepted control changes are no longer starved behind mining or a global filesystem flush (#472).**
  The privileged apply worker runs at normal priority and fsyncs only the changed config and backup.

- **`doctor` safely waits for the writable control receiver (#278, #474).**
  Its authenticated health probe now passes the header through curl's stdin configuration and tolerates the brief socket-bind delay after systemd reports the receiver active.

## [1.17.2] - 2026-09-07

### Fixed

- **Pithead can read an adopted rig without holding its write-capable control token (#469).**
  The read-only sister API accepts a scoped HMAC-derived bearer while the writable control API
  continues to require the exact `ACCESS_TOKEN`. Existing raw API clients remain compatible.
  Derivation requires a cryptographically random token of at least 32 ASCII characters; shorter
  legacy tokens retain raw access but receive no derived read capability.

## [1.17.1] - 2026-09-07

### Fixed

- **The worker↔Pithead gate now follows the current timestamp and live-worker contracts (#464).**
  Historical energy rows no longer masquerade as a worker that is still online, and a stopped rig
  must become offline instead of disappearing before the dashboard's one-hour expiry (#466).

- **The real-hardware watchdog gate now proves its cleanup restored the miner runtime (#462).**
  A previously running miner is restarted after the deliberate thermal hold; a stopped one stays stopped.

- **`doctor` no longer reports a healthy refresh timer activation as a critical failure (#460).**
  It retries the transiently hidden next trigger while still failing a persistently absent schedule.

- **The real-hardware gate no longer mistakes an activating refresh timer for an unscheduled one
  (#458).** systemd briefly hides a timer's next trigger while its service activates. The gate now
  waits through that bounded window while still failing a persistently missing schedule.

- **The sister API refresh can recover instead of freezing indefinitely (#454).** Its 15-second
  timer now follows an independent wall-clock cadence instead of chaining each run to the refresh
  service's previous activation. Reinstalling units, a failed refresh, or a timed-out run therefore
  cannot remove the only future trigger while the miner continues hashing. Missed probes are not
  replayed after downtime. Summary and health payloads now carry the same UTC `generated_at` stamp,
  and `doctor` reports the timer's next and last trigger plus payload age, counting a missing schedule
  or a payload older than a minute as an issue.

- **Release promotion now pushes the commit that was actually audited (#451).** The release guide
  resolves the fetched remote tip to an explicit commit, pushes that object to `main`, and reads it
  back. It no longer uses a local branch name that can silently lag the remote. Tag publication is
  explicit and verifies the annotated tag's dereferenced commit instead of trusting `--follow-tags`.

- **A published release must also become the repository's latest release (#453).** The release guide
  now sets `make_latest` explicitly and verifies the endpoint used by rig upgrades. A publish-event
  workflow checks the same invariant for every full release and fails loudly on drift.

## [1.17.0] - 2026-09-05

### Added

- **A file-budget ratchet stops the big files getting bigger (#407).** `make lint` (and CI) now
  refuses a source file that grows past the ceiling recorded for it in `docs/dev/file-budget.tsv`,
  and refuses a new file over 800 lines outright. Ceilings only ever go down, checked against
  `develop`, and a row's first appearance has to record the file's real count rather than reserve
  headroom under it. Four files are budgeted today: `tests/run.sh`, `rigforge.sh`,
  `tests/e2e-real.sh` and `tests/e2e-pithead.sh`. Nothing has to be split to land this — the point
  is that the next thousand lines cannot arrive without a decision. Prose, JSON and binaries are
  exempt, each reason enumerated in the script. See CONTRIBUTING.md for what to do when the ratchet
  leaves no slack.

- **A pool can be dialled through a SOCKS5 proxy (#400).** XMRig has always supported a per-pool
  `socks5`, but RigForge rebuilt each pool from a fixed key set, so the key was dropped and the
  operator got a warning that it was ignored — leaving a rig no way to reach a stratum published as
  an onion service. `socks5` now passes through as `host:port`, emitted only when set, so no existing
  rig's generated config changes shape on its next apply. Its address is checked by the same
  validator as the pool `url`, which is now shared between the two rather than copied. RigForge
  points the miner at a proxy; running one is still the operator's to arrange.

### Fixed

- **A failed control-apply no longer leaks a root-owned backup, or stops pruning the ones it has
  (#438).** `config-backups/` was swept — capped to `KEEP_CONFIG_BACKUPS` and handed back to the
  operator — only on the branch where a change actually applied. The failed-install path added by
  #434 reached neither, so the snapshot it had taken stayed root-owned and nothing pruned the
  directory on that run at all. Reaching that path takes a persistent fault (a `chmod` or a rename
  the filesystem refuses), so every retry left another orphan on a rig that was already in trouble,
  and the terminal record said `backup: null` while the file sat on disk, referenced by nothing.
  The sweep now runs on that path too, and the snapshot itself is dropped there: the config it
  copied was never replaced, so the file duplicates the config still live and records nothing to go
  back to. Dropping it matters more than the sweep does — kept, an orphan is the newest file in the
  directory, so the retention cap would have evicted a real restore point in its favour on every
  failed retry. A snapshot left half-written by a failing `cp` is now cleaned up on the rejection
  path for the same reason.

- **A control change whose install failed is no longer recorded as `applied` (#434).** The tail of
  `_control_commit` is what actually puts the new `config.json` in place — a `chmod 600` on the
  candidate, then an atomic rename — and neither step was checked. If either failed the function
  still echoed `committed <backup>` and returned 0, so `control_apply` believed it and wrote a
  terminal `applied`: `GET /status` and the published `changes/<cid>.json` both announced a change
  the rig was not running, with no error anywhere and the miner restarted for a config that had not
  moved. Both steps are now guarded and the outcome is recorded as `failed` with a reason naming the
  step that lost the change. Nothing is applied on that path — the rename is same-directory, so the
  old config stays live and there is nothing to roll back — and it is deliberately not reported as
  `rejected`, which this project documents as an invalid change and would send the operator to fix a
  change that was fine. The script's `set -E` was never a backstop here: bash unsets `errexit`
  inside a command substitution unless `inherit_errexit` is set, and this script sets no `shopt`, so
  the `ERR` trap bought a log line and never a guard. Pre-existing, not a regression.

- **A rejected control change is now recorded as `rejected` instead of killing the applier (#426).**
  `control_apply` captured the commit result with a bare assignment, whose exit status *is* the
  command substitution's — and a bare assignment is not a tested context, so under the script's
  `set -Eeuo pipefail` every rejection aborted the run on that line. The `rc` read, the spool drain
  and the `rejected` status write all sat below the abort and none of them ran. A consumer polling
  `GET /status?change_id=…` therefore got `pending` forever for a change that had already been
  decided, while `status.json` still held the *previous* change's outcome, so a poller reading it
  without a change id saw a stale `applied`. Worse, the staged file was never removed, so
  `rigforge-control-apply.path` re-triggered the service until systemd's start limit tripped and left
  **both** units `failed` — the remote control path dead for every later change until someone drained
  the spool and reset the units by hand. `config.json` was untouched throughout; this was a reporting
  and availability defect, never a config-corruption one, and that guarantee is now asserted so a
  future rewrite cannot quietly lose it. Reachable over HTTP through any writable key whose value
  `parse_config` refuses, the receiver having already screened non-writable and unsafe keys with a
  400. The suite had a green assertion covering this branch the whole time: it drives `control_apply`
  as a *sourced* function under `set +e`, which switches off the exact mechanism that kills it in
  production. The regression test added here drives the verb as an executed script, with errexit and
  the `ERR` trap live.
- **A one-click or command-line `upgrade` now actually applies the release (#413).** `upgrade`
  returned early whenever the pinned XMRig version and commit were unchanged — which is *every*
  published release pair, the pin being byte-identical at all 25 tags v1.0.0 through v1.16.0 — so
  config regeneration, unit reinstall, the post-upgrade re-tune and the ownership reconcile were
  skipped on every upgrade any rig has ever run, and it reported success throughout. A release that
  changed the generated XMRig config or the systemd units therefore shipped those changes to disk
  without putting them into effect; the drift healed later by accident, at the next `apply`, with
  nothing ever reporting that it had been wrong. The one-click control-upgrade path inherited all of
  it, including its rollback branch, and its own `_wait_miner_live` gate passed trivially because the
  miner was never stopped.

  The compile stays conditional; the upgrade no longer is. `upgrade` now runs the same ungated
  sequence every `setup` re-run takes — which is safe for the same reason: the two steps that must not
  repeat carry their own rebuild guard internally rather than relying on a caller to gate them. It
  then **restarts**, because a regenerated `config.json` and a re-rendered unit are files on disk and
  not a changed rig until the service restarts — the same "written, reported applied, never in effect"
  gap one layer down. That restart is deliberately not conditional on the config having changed: the
  generated config carries `autosave: true`, so XMRig rewrites it at runtime and the on-disk copy is
  never byte-identical to a freshly generated one — a before/after comparison would report "changed"
  on every rig every time, the same restart dressed up as a measurement. A miner that was **not**
  running is left stopped, whether the operator stopped it or the watchdog's thermal cutoff did; the
  new config and unit take effect at its next deliberate `start`. The comment at the control-upgrade
  call site promised "regenerate config, reinstall units" throughout — it is now true rather than
  aspirational.

- **`apply` no longer force-starts a miner that is deliberately stopped (#396).** `_apply_runtime`
  ran `systemctl restart` unconditionally, and a restart on a stopped unit *starts* it — so any full
  `apply` reaching that line overrode the two ways a rig is legitimately offline: the watchdog's
  thermal hold (it stops the miner above `max_temp_c` and leaves it stopped until the temperature is
  5 °C back under the cutoff) and an operator's own `stop`. Raising `max_temp_c` on a rig that was
  currently held — the change the control path's #257 design exists to allow — brought the miner
  straight back up, still hot, with the cool-down skipped entirely. This reached the rig by three
  routes: a local `apply`, a control-apply carrying any key outside #381's restart-free allowlist,
  and the rollback re-apply that runs on *any* control-apply failure, fast path included.

  `apply` now preserves the run state it found: a running miner is restarted exactly as before, and a
  stopped one is left stopped with the regenerated config and re-rendered unit on disk, in force at
  its next deliberate start — the operator's, or the watchdog's own tick. The decision reads the
  run state rather than the watchdog's hold marker, which is what makes it cover a plain manual stop
  too, with no knowledge of *why* the rig is down. "Deliberately stopped" is narrow on purpose: the
  unit must be installed and systemd must report it exactly `inactive`. A `failed` unit — a crashed
  miner systemd gave up on — and a missing unit are not decisions anybody made, and both still take
  the restart, so `apply` keeps reviving a dead miner and still fails loudly when run before `setup`.

  `control-apply`'s full path was changed with it, for a reason that only shows up in combination:
  its success criterion was the liveness wait alone, so a held rig staying held would have been read
  as *this change's* failure and the change rolled back — and since the rollback's own re-apply holds
  the rig too, the recorded reason would then have blamed a liveness failure nobody could observe.
  It now applies the same "the run state did not degrade" criterion the #381 fast path already used:
  only a rig that was live and did not come back is a failure.

  `tune`, `autotune` and the tuning-abort restore are deliberately unchanged — they call
  `_apply_runtime` in a loop and measure the running miner between trials, and `tune --bench` stops
  the service itself and relies on the re-apply to bring it back, so preserving the run state there
  would strand a tune run rather than protect a hold. The preservation is opt-in per call site, and
  `apply` is the only caller that opts in. `apply --dry-run` reports whichever decision the real run
  would make.

- **A test stub's broken-pipe noise no longer reds the #410 controls (#419).** Every real consumer of
  `lscpu` closes the pipe at its first match, so the suite's `lscpu` stub is mid-write when the reader
  goes away. At SIGPIPE's default disposition it dies silently — which is why this never reproduced
  locally — but a harness that passes SIGPIPE down as ignored, as CI's does, turns the same write into
  an EPIPE that bash reports as `echo: write error: Broken pipe` on stderr. That landed on the stderr
  of the script under test, and three #410 controls assert that stderr is empty, so a fixture's noise
  read as the subject's output and invalidated the block reading against it. The stub's writes now
  drop their own write errors; its stdout is byte-identical. Test-only.
- **Every numeric config key now rejects a value bash cannot evaluate (#412).** This is #405's defect
  in eight more keys. Each range check was written `[ "$value" -gt MAX ]`, which on a value carrying
  more digits than bash can evaluate returns an error rather than false — so the check fell through
  and the value was accepted, behind a raw shell diagnostic on stderr. `hugepages_pool_ceiling_mb` is
  where that cost more than a confusing message: the HugePages write then skipped its ceiling block
  for the same reason, behind a stderr redirect that removed even that tell, so a rig whose
  `config.json` declared a hard cap on the pool reserved exactly as though no cap had been set, and
  said nothing. `DONATION`, `watchdog_interval_min`, `max_temp_c`, `threads`,
  `hugepages_reserve_extra_mb`, `api_port` and `control_port` had the same hole, as did the control
  API's applier-side backstop for `max_temp_c` — a safety check, where a staged temperature limit
  that the control server rejects outright was being committed instead. One shared guard now runs a
  digit-count check before the arithmetic, so the comparison only ever sees a value bash can
  evaluate, and every key keeps its own error message. It keys on digit count and nothing else, so
  nothing in range is affected — except a value written as a JSON *string* and padded PAST the width
  of that key's own maximum (`"065536"` where the maximum is `65536`), which used to be accepted and
  is now rejected. Padding that stays within the width (`"05120"`) is unaffected and still accepted,
  as with `:08080` in #405, and a padded JSON *number* is unaffected either way because jq normalises
  it (`065536` reaches the check as `65536`).
  The HugePages write now also refuses outright rather than skipping its ceiling in silence: a cap
  that can be dropped without a message is not a cap.

- **Editing `pools` from the dashboard no longer wipes the pool password (#415).** Two behaviours
  combined into a silent credential loss. The enriched feed served the writable config with
  `pools[].pass` and `tls-fingerprint` deleted — right about the value, wrong about the *fact* that
  one was set, so a consumer building an editor over that feed could not offer "leave blank to keep
  it". Its only choice was to send the `pools` array back without a password. The control applier
  overlays a change with jq's `*`, where arrays replace wholesale, and `parse_config` then defaults a
  missing `pass` to XMRig's throwaway `x` — a value that passes every check. So any `pools` edit
  re-keyed the rig to `x`, reported `applied`, and logged nothing; on a stack running stratum
  authentication the rig then stops mining with `Permission denied` and nothing says why.

  A set secret is now served as `{"__secret__": true}`, the same marker Pithead's Configuration view
  already uses, and the applier resolves it back to the stored value before the overlay — as it does
  for a key that is simply omitted, which is what an older consumer sends. Pools are matched by
  `url` + `user`: a pool credential authenticates an account at a host, so carrying a password
  across a changed url or user would be a different silent bug, not a fix for this one. A marker the
  rig cannot resolve is **rejected** (`unresolvable-secret-marker`) rather than dropped, because the
  point of the fix is that no credential changes quietly. An explicit value is still taken at face
  value: a real password replaces the old one, `""` still hits #408's rejection, and an unset secret
  is still absent from the feed, so "no marker" means "there is nothing here to keep".

  The value itself still never leaves the rig, and the rig's own `apply` is unaffected — it reads
  `config.json` directly and never had an overlay. Separately, `pass` must now be a **string**:
  `jq -r` renders a JSON object as its text and the empty object `{}` is two graph characters on one
  line, so it passed the existing charset rule and would have become the rig's literal password.
  That check is what makes the guarantee independent of every writer remembering to resolve a
  marker, rather than resting on the applier alone.

- **An empty-string `socks5` or `tls-fingerprint` no longer skips validation (#408).** Two
  predicates decided whether a pool key was set and they disagreed about `""`: the emit step keys
  on jq truthiness, so an empty string was written into the generated config, while validation read
  it through `// empty` and could not tell it from a key that was absent — so it was checked by
  nothing. Both keys now reject an empty string with a message naming what to do instead.
  `null` and an absent key are unchanged: still accepted, still kept out of the generated config.
  The `tls-fingerprint` half is the one that mattered. An empty pin is **not** the same as no pin:
  XMRig skips certificate verification only when the pin is unset, and an empty string is not
  unset — it is compared against every certificate and matches none, so a pool configured that way
  never connects. XMRig does say why: it logs `Failed to verify server certificate fingerprint`,
  followed by the fingerprint it computed and the empty one configured. What it cannot do is tell
  the operator that the empty value was never a pin in the first place, which is the confusion this
  rejects at validation time. RigForge rejects the value rather than dropping the key,
  because dropping it would silently convert that refusal into a pool that connects with no
  certificate verification at all.

- **A pool port too large to be a number no longer slips past validation (#405).** The range check
  read `[ "$port" -lt 1 ]`, and on a value bash cannot evaluate as an integer that returns an error
  rather than false — so the check fell through, an unusable port reached the generated config, and
  the operator got a raw shell diagnostic instead of the clear message the check exists to give. A
  digit-count guard now runs first. It keys on digit count and nothing else: the largest legal port
  is five digits, so nothing in range is affected — except a port padded PAST five digits, such as
  `:065535`, which used to be accepted and is now rejected. Padding that stays within five digits
  (`:08080`) is unaffected and still accepted, as before.

- **`hugepages_pool_ceiling_mb` now bounds the persisted reservation, not only the runtime write
  (#410).** The key was consumed by `_ensure_hugepages` alone. `util/proposed-grub.sh`, which
  computes the `hugepages=` RigForge merges into `GRUB_CMDLINE_LINUX_DEFAULT`, was never told about
  it — so a co-resident box that declared a ceiling got one until its next reboot and then silently
  stopped having one. The sequence: the runtime write is capped correctly, GRUB is rewritten from the
  uncapped page math, the next boot brings the 2MB pool up *above* the ceiling, and the grow-only
  runtime write — now seeing `current` past the ceiling — takes its already-at-ceiling branch and
  returns without writing. The pool cannot come back down, and the guard reports that everything is
  fine. The declared ceiling now reaches the cmdline calculation and caps the 2MB `hugepages=` the
  same way, flooring to whole pages so an odd value never renders a page past what was declared, and
  saying on stderr when the cap actually binds. Two deliberate limits, both pinned by tests: the
  ceiling still does not clamp the **1GB** dataset reservation, which is a separate pool the key has
  never described and which RandomX fast mode needs; and it does not clamp
  `proposed-grub.sh --runtime`, which reports the miner's *requirement* — clamping that would move
  the "pool already covers the miner" decision instead of bounding the pool, and would suppress the
  #398 warning that fires when the requirement genuinely exceeds the ceiling. Inert unless a config
  sets the key: with no ceiling declared the rendered cmdline is byte-for-byte what it was.

- **A failed watchdog re-render no longer reports the change as applied (#395).** `install_watchdog`
  ended on `systemctl enable ... || true`, so it returned success whatever had happened above it, and
  both apply paths called it under `|| true` — which also suppresses `set -e` for the whole call, so
  a unit write that could not land aborted nothing and surfaced nowhere. A control `/apply` changing
  `watchdog_interval_min` therefore recorded `applied` while the rig kept its old cadence, and nothing
  detected the divergence. The function now returns an honest status, `apply` and the restart-free
  fast path both act on it, and the outcome is recorded as `rolled_back` with a `reason` naming the
  watchdog instead of blaming a hashrate that never dropped.

## [1.16.0] - 2026-08-23

### Added

- **Control API: a restart-free fast path for `watchdog_interval_min` and `max_temp_c` (#381, from
  #344 item 1).** `control-apply` used to re-run the entire `apply` pipeline for every accepted
  change — regenerate XMRig's config, re-render its unit, restart the service, then poll for a live
  pool connection — even for a change that never touches XMRig at all. A change whose keys are
  *only* `watchdog_interval_min` and/or `max_temp_c` now reconciles just the watchdog timer and
  leaves XMRig running, closing the ~62s gap the original walkthrough measured for a single-key
  change. The allowlist is closed and checked as a subset match (a key not on it, including any
  future addition to the control-writable set, still takes the full path), and a fast-path failure
  falls back to the same full-pipeline rollback a failed restart already uses.

### Fixed

- **A new `hugepages_pool_ceiling_mb` bounds the grow-only HugePages write to a declared ceiling
  (#398).** `hugepages_reserve_extra_mb` adds declared co-resident headroom into the computed
  requirement; the grow-only write's availability check gives no credit back for pages a *different*
  consumer (a co-hosted Pithead stack) already holds from that same headroom, so the two combine
  into a double count no value of `hugepages_reserve_extra_mb` can correct — traced to an ~12 GiB
  pool request on an 8 GiB box (pithead#1103). `hugepages_pool_ceiling_mb` (default `0`, no
  ceiling) caps the write itself instead: when declared, `vm.nr_hugepages` is never grown past the
  ceiling regardless of how the requirement/availability arithmetic comes out — an odd declared MB
  value floors to the 2MB page below rather than rounding up past it. Inert unless a caller sets
  it — every existing config computes exactly as before.

## [1.15.2] - 2026-08-21

### Added

- **Control API: a `pending` state and an age on every status (#344).** `POST /apply` now records
  the accepted `change_id` as `pending` (with `accepted_at`) the instant it stages the change, so
  polling `GET /status?change_id=` during the apply window returns `pending` instead of the same
  404 an id that never existed gets. Every served `/status` body also carries a derived
  `age_seconds` next to its own timestamp, computed at serve time, so a days-old record can no
  longer read as fresh. A crashed or superseded run stays honestly `pending` with visibly growing
  age rather than being guessed into a fabricated outcome. The remaining walkthrough finding — a
  fast path for restart-free keys — is deliberately not in this release (#381).
- **Cross-repo wire-contract fixtures and a drift guard (#351).** `tests/contract/v1/` pins the
  sister-API feed shape and the full control `/status` vocabulary (including `pending`,
  `age_seconds`, and the no-history 503 body) as plain-JSON fixtures a sibling repo's CI can
  byte-compare, and `tests/run.sh` regenerates both through the real code paths — the bash writer
  AND the served HTTP layer — so a wire-shape change must consciously touch the fixture in the
  same PR.
- **e2e-real: a `watchdog` phase (#349).** The thermal-hold path run for real for the first time —
  the unit suite drives `watchdog()` entirely through stubs. The leg lowers `max_temp_c` below the
  live reading via the normal `apply` path, runs the verb once, asserts the stop, the hold marker,
  and an independent journal witness, and restores config + state + the running service on every
  exit path; skip decisions run before anything is mutated. First live firing on this release's
  gate: a real 92.5°C reading against a staged 87°C cutoff stopped, held, and restored cleanly.
  The gate run also widened the control phase's poll budget (150s -> 300s): a control-apply that
  restarts the miner legitimately takes ~150s on big-page hosts, and the old budget raced it.
- **The weekly pin report proves the sibling watchers are alive, and raises an issue only when
  something needs attention (#372, #378).** A scheduled watcher that silently stops firing looks
  identical to one with nothing to report, so `tool-bump.yml`'s weekly report now carries a
  watcher-liveness table for `xmrig-bump.yml` and `links.yml` (last schedule-event run, conclusion,
  age-based dead/stale verdict) under the same "unreachable is not current" doctrine as the pin
  rows — and the report is an issue only while a row is stale, dead, or unchecked: an all-current
  week closes the tracker with the final report and raises nothing.

### Fixed

- **doctor: MSR absence and MSR failure are different signals (#367).** When the MSR block's guard
  fails (no config.json, or no `xmrig.log` at the resolved path), doctor now says "MSR
  unverifiable" and names which input failed instead of silently skipping the block — the flake
  that failed both #66 release-gate assertions on a healthy rig. The e2e verify phase asserts the
  guard's inputs first, so a skipped block can never again read as "MSR not applied". Also cuts
  `_msr_log_status` from a whole-file awk scan (seen at 122MB) to a grep-led pipeline with the
  same last-match semantics.
- **Setup re-prompts on an invalid pool URL (#344).** A typo in the first-run prompt costs three
  lines, not the whole run — bounded by `SETUP_URL_TRIES` (default 3); EOF/non-interactive stdin
  still terminates.

### Documentation

- **Quick Start points enriched-coordinator setups at the sister API (#345).** Symptom-first: a
  rig in Workers Alive without the RigForge chips has its sister API off; the minimal `api` block
  snippet (Linux rigs — a macOS dev build accepts the config but runs no API) and a cross-link to
  the full contract close it.

## [1.15.1] - 2026-08-15

### Fixed

- **An unreachable worker API no longer aborts the run, or cries abort while succeeding (#364).**
  The API readers had a "propagate" mode that let curl's exit escape, so an unreachable miner would
  "surface upstream". Nothing upstream ever read it — every caller branches on an empty body — and
  letting it escape broke two different ways depending on the bash running the script:

  - **Any caller that was not guarded aborted outright.** Measured on a rig (Linux, bash 5.2): with
    the API refusing connections, `tune`/`autotune`'s sampling loop and a bare `_status_api_summary`
    both died with `[ERROR] rigforge aborted ... (exit 7)`. An API that went away mid-sweep — the
    miner restarting under you — took the sweep with it. This is the failure #210 first hit on
    miner-0 and papered over with a `|| true` at one call site.
  - **On bash 3.2 (macOS) even the guarded callers printed the abort banner.** `status` wraps its
    read in `( ... ) || true` and still emitted two `[ERROR] rigforge aborted while running 'status'`
    lines to stderr before printing its correct "worker API not reachable" line and exiting 0 — the
    reported shape. `set -E` inherits the ERR trap into the `$( )` the caller reads through, and 3.2
    does not carry the caller's suppressed-errexit context into that child, so the trap fires there
    once per frame the failure unwinds through. Bash 5.2 does carry it and stays quiet, which is why
    this showed up on dev machines and not on the rigs. Spending the line operators are taught to
    read as "something broke" on a routine, handled, exit-0 path is what made #341's real abort easy
    to miss.

  The mode is gone. Both readers now always return 0 with an empty body when the API is unreachable
  — the contract every caller already assumed — so neither failure shape is reachable, and #210's
  guard-inside-the-`$( )` idiom is no longer needed for these readers.

## [1.15.0] - 2026-08-15

### Added

- **The enriched feed mirrors the last control outcome (#346).** Pithead's host runner caps its
  synchronous `/status` poll after a worker-apply, so a slow auto-rollback outruns it and the change
  history row froze at `accepted`. The sister API's `rigforge` block now carries `control` —
  `{change_id, status, reason}` read from the control status file — so the next routine poll of the
  open read feed catches the terminal outcome without a new authenticated dial to the control port.
  A rig that never took a control change, or an unreadable/malformed status file, serves
  `control: null`; the mirror never breaks the feed.

- **`doctor` and `apply` now notice when the rig isn't mining at all (#343).** With `pools[0].url`
  pointed at an unresolvable host, XMRig loops on DNS errors forever — and `doctor` still said "all
  critical checks passed" while `apply` said "Applied config and restarted". Both now ask the miner
  itself: its local API's `connection.uptime` is positive exactly while a stratum connection is
  live. `doctor` gains a pool-connection check — connected reports the pool, connection age and
  accepted shares; running-but-disconnected counts as an issue (the rig is not mining); a silent
  API is advisory only; and with the service stopped, one guarded TCP dial of `pools[0]` stands in.
  `apply` polls briefly after the restart and warns when no live connection appears — warn, never
  refuse: the pool may be legitimately down at apply time, so the exit code stays 0.

### Fixed

- **An interrupted live sweep no longer persists the mid-sweep candidate (#347).** `tune --live`
  (and `tune --now --long`) applies every candidate straight into `tune-overrides.json` and restarts
  the miner on it, but the cleanup trap only restored the temp dir and the service — a Ctrl+C, a
  dropped SSH session, or an error mid-sweep left an arbitrary half-measured candidate saved and
  running, silently costing hashrate until the next re-tune. The trap now restores the pre-sweep
  overrides and restarts the miner on them, through the same restore step the `--confirm` revert leg
  uses. `autotune` (and `tune --now`) had the same gap with its per-trial prefetch merges; its trap
  restores the pre-sweep mode via the same merge the sweep uses, so knobs pinned by an offline
  `tune` survive the abort too.

- **`status` no longer aborts on a healthy rig (#341).** XMRig's `/2/summary` reports
  `"hugepages"` as an array (`[pages, total]`); the status renderer fed it to jq's `@tsv`,
  which rejects arrays — so the operator's first command printed an abort line instead of
  the stats block, on every rig running v1.14.0. The renderer now joins the pair as
  `HugePages: N/N`, scalars pass through, and the suite's shared fixture carries the real
  array shape so the class can't return.

## [1.14.0] - 2026-08-02

### Added

- **Missing AES-NI / AVX2 is surfaced instead of mining silently slow (#338).** RandomX without
  AES-NI falls back to XMRig's soft-AES path, roughly 4x slower, and nothing anywhere said why — the
  last undelivered acceptance criterion from #1. `setup`/`apply` now warn at configure time when the
  CPU flags lack `aes` (and, advisory, `avx2` — that one only slows dataset init), and `doctor`
  counts a missing AES-NI as an issue. Judged only when an x86-style `flags` line exists in
  `/proc/cpuinfo`; macOS, ARM and stubbed sandboxes read as unknown, and unknown never manufactures
  an issue (the #333 lockdown stance). Never aborts: a knowingly-old rig is a valid choice.

### Fixed

- **Debian: dependency install no longer fails on `linux-tools-common` (#327).** The apt dependency
  list named `linux-tools-common` unconditionally, but that package is Ubuntu-only — Debian ships
  cpupower as `linux-cpupower` — and apt's install transaction is all-or-nothing, so the one unknown
  name failed the ENTIRE install: git, build-essential and cmake never arrived either. `setup` now
  probes with `apt-cache show` (the same guard the kernel-versioned `linux-tools-$(uname -r)`
  package already had) and adds whichever name the distro actually ships; when neither exists it
  warns and moves on — cpupower is a tuning aid, never worth losing the compiler toolchain over.

## [1.13.1] - 2026-08-01

### Fixed

- **`doctor` detects kernel lockdown directly instead of inferring it from MSR failure (#333).**
  When kernel lockdown is active (distro kernels — Ubuntu, RHEL, Debian — enable it automatically
  under UEFI Secure Boot), every `/dev/cpu/*/msr` write is denied and the MSR prefetcher mod
  silently can't apply, costing ~5–15% RandomX. `doctor` only reacted after something downstream had
  already failed, and its remedy for the most common cause was wrong: `msr.allow_writes=on` is dead
  code under lockdown, because the kernel checks `security_locked_down(LOCKDOWN_MSR)` and returns
  before the `allow_writes` filter is ever consulted (`arch/x86/kernel/msr.c`). `doctor` now reads
  the actual state from `/sys/kernel/security/lockdown` *before* the MSR probes — cause before
  symptom — and flags active lockdown (`integrity` and `confidentiality` both block the write) as a
  counted issue naming the level, the cost, and the real fix (disable Secure Boot, with the
  board-specific menu path). Reading beats inferring from `mokutil`: Secure-Boot-implies-lockdown is
  a distro patch, not upstream behaviour. The three messages that guessed between causes now name
  the one that applies, the missing-`msr`-module hint no longer blames Secure Boot (the in-tree
  signed module loads fine under it — that's a modprobe/packaging problem), and `secure_boot` joins
  the guided `bios` checklist (#80), leading it, verified against the same securityfs probe so
  `doctor` and `bios` can't disagree. Unreadable securityfs stays advisory — unknown, never a
  manufactured issue.

## [1.13.0] - 2026-08-01

The pithead#797 appliance release: an opt-in setup mode for the read-only appliance image —
baked deps, runtime units, image-owned kernel cmdline — plus a grow-only runtime HugePages
reservation so a co-resident stack's pool is never shrunk out from under it.

### Added

- **Appliance mode: `RIGFORGE_APPLIANCE=1` (pithead#797 R1).** One opt-in env flag for running
  `setup` on the Pithead appliance image, whose root filesystem is read-only and whose `/etc` is a
  volatile overlay — every write there vanishes at reboot, and the image's boot path re-runs setup
  each boot instead of relying on persisted state. Under the flag, setup installs no packages (the
  toolchain is baked at image build; if a required tool is absent, setup fails naming it), skips the
  GRUB leg deliberately (the kernel cmdline, including any 1 GB-hugepage reservation, is
  image-owned), renders its systemd units into `/run/systemd/system` and enables them with
  `--runtime`, mounts `hugetlbfs` at runtime instead of appending to `fstab`, and skips the
  `limits.conf` memlock append (the unit already sets `LimitMEMLOCK=infinity`). Runtime tuning is
  unchanged: `modprobe msr`, the grow-only HugePages sysctl (#328), and the performance governor all
  work on a read-only root — each decision proven on the pithead#797 R0 bench. `setup --dry-run`
  previews the same decisions. Everything else (a normal Linux install, macOS) behaves exactly as
  before.

### Fixed

- **Runtime HugePages reservation is grow-only (#328).** `tune_kernel`'s runtime sysctl wrote the
  miner's computed requirement absolutely, which SHRINKS a pool another consumer already reserved
  (a co-hosted pithead stack's p2pool/monerod share the same 2MB pool) down to its in-use floor —
  zero free pages on both sides, measured live on the pithead#797 appliance bench. The write is now
  availability-based: pages the miner can draw on = free + whatever a running miner already holds;
  the pool grows by the shortfall only and never shrinks. Fresh single-purpose rigs see the same
  reservation as before; re-runs that find enough available write nothing. This is the runtime half
  of #305's co-resident keep-existing guard, and it applies with or without
  `hugepages_reserve_extra_mb` set. The `setup --dry-run` plan previews the same decision.

## [1.12.0] - 2026-07-19

The pithead#597 producer release: the control-upgrade `/status` contract a one-click worker
upgrade can poll without string-matching, a fail-closed anti-beacon throttle, corrected
security docs, and the remote-upgrade chain codified as a repeatable real-hardware e2e phase.

### Added

- **`control-upgrade` status contract: `started` / `noop` / `throttled` + version echo (#320).**
  Consumer findings from pithead's one-click worker upgrade (pithead#597): the oneshot now writes a
  non-terminal `started` record the moment it claims a staged intent (so a poller can tell mid-build
  from queued, and a `started` that outlives the oneshot means the run was lost); the already-on-target
  refusal reports `noop` and the throttle window reports `throttled` instead of collapsing into
  `failed`; a successful upgrade's `reason` names the landed version. Additive to the ADR 0002 D3/D6
  model — D6 amended in place, contract documented in Operations › Writable control path.
- **`tests/e2e-real.sh` grows an `upgrade` phase (#322).** Codifies the real-hardware
  control-upgrade run that caught both real bugs in this chain (#308's dubious-ownership silent git
  death, #318's origin/HEAD refusal) — invisible to the unit suite by design, since it stubs git. A
  noop leg proves the wire → path unit → root oneshot → `/status` round trip; a rollback leg forges
  a local tag unreachable from `origin/main` and asserts the D10 refusal rolls back with the tree,
  `VERSION`, and miner intact and the D6 throttle stamped; an opt-in `E2E_UPGRADE_TARGET` leg drives
  a real forward upgrade. Runs inside `all` between `control` and `perf`, with the same
  snapshot-and-revert guarantees. Also the producer half of pithead#597's cross-repo gate.

### Fixed

- **The anti-beacon throttle fails CLOSED on an unusable state dir (#321).** It used to proceed
  unthrottled (with a warn) when it couldn't take its lock — inverting the guard's whole purpose on
  exactly the kind of degraded box an attacker might arrange. Now the upgrade is refused with a
  `failed` status whose reason names the throttle state, distinct from `throttled` so a consumer
  doesn't retry-later forever against a broken rig.
- **Disabling the control path re-stops the receiver explicitly.** On the v1.12.0 pre-tag gate,
  a loaded systemctl transiently dropped the stop half of `disable --now`: the unit files were
  removed but the running receiver was left orphaned — a live write surface on a rig whose config
  said control was off. The disable path now issues one explicit re-stop (no-op when the stop
  landed). The `control` e2e phase also gained the polled receiver-up gate the `upgrade` phase
  ships with — its single-shot check hit the same pinned-CPU cold-start race on the gate run.
- **Security-doc drift on the remote-upgrade trust model (#321).** SECURITY.md claimed the remote
  path is "verified by SHA256SUMS hash only" — it never was; the real anchor is the ADR 0002 D5
  design (git checkout of the release tag over TLS, `origin/main` ancestry, immutable releases), and
  the doc now says so. ADR 0002 D8's "a flock serializes concurrent triggers" corrected in place:
  the only flock guards the throttle stamp; serialization is `Type=oneshot` + newest-wins spool
  draining.

## [1.11.2] - 2026-07-18

Consistency-audit patch: CLI-surface and docs cleanups, plus a real fix to the remote-upgrade
reachability guard surfaced by the first real-hardware `control-upgrade` e2e (miner-0).

### Fixed

- **`control-upgrade`'s reachability guard pins `origin/main` (#318).** The D10 guard checked the
  target tag against `origin/HEAD`; on a fresh clone that resolves to `develop` (the repo default),
  and release tags are merge commits on `main` that `develop` doesn't contain — so such a rig
  refused every legitimate remote upgrade with a rollback. Releases are cut from `main`, so the
  guard now checks ancestry against `origin/main` explicitly (fail-closed when the ref is absent,
  e.g. a single-branch clone). ADR 0002 D10 amended in place. Deployed rigs were unaffected (their
  clones point `origin/HEAD` at `main`).
- **`control-upgrade` joins the CLI surface (#312).** It's now listed in `help` with the other
  internal verbs, rejects stray arguments like its siblings, and is documented in
  Operations › Writable control path. The unknown-command hint no longer maintains a second,
  drifting verb list (it had silently lost `watchdog` and both control verbs) — it points at
  `help` instead.
- **Unknown-option errors name the verb's valid flags (#314).** Every `Unknown option for <verb>`
  message now both lists the flags that verb accepts and points at `help`; previously some verbs
  did one, some the other. New tests cover the previously untested backup/restore/support-bundle
  error paths, plus a drift guard on the template.
- **Test suite: the `control_upgrade` unit-test git stub no longer matches subcommands by position.**
  v1.11.1's `safe.directory` fix shifted git's argument positions, silently breaking the stub's
  `$3` dispatch — the two rollback tests failed on `develop` from that commit until now.

### Changed

- **README: "What it does" now covers day-2 operation.** New-user feature tour extended past
  provisioning: `tune`/`autotune`, the watchdog and `max_temp_c`, `doctor`/`status`, the `bios`
  walkthrough, `backup`/`restore`/`support-bundle`/`completion`, the opt-in Pithead control path,
  and clean `uninstall`.

## [1.11.1] - 2026-07-18

The first **published** v1.11 release. `v1.11.0` was tagged but not published: its remote worker-upgrade
path (#308) was inert on real rigs — fixed here. Everything under `[1.11.0]` below (co-resident
HugePages sizing #305, the remote worker-upgrade path #308) ships in this release, with the fix.

### Fixed

- **`control-upgrade` now works when triggered on a real rig (#308).** The privileged upgrade oneshot
  runs as root with no `$HOME`, so `git` couldn't read root's `safe.directory` config and fatally
  refused the operator-owned install as "dubious ownership" — every git call in the upgrade failed and
  the upgrade silently died (rolling back to the same, unbuilt state). Each `git` invocation in the
  upgrade path now pins `-c safe.directory="$SCRIPT_DIR"`, so fetch / reachability / checkout run
  regardless of the unit's environment; a drift guard keeps a future git call from dropping it. Caught
  by the real-hardware (miner-0) upgrade e2e — the stubbed unit suite can't reach it (it stubs git).

## [1.11.0] - 2026-07-18

Two opt-in capabilities that let a Pithead stack co-locate and remotely manage RigForge workers, both
designed ADR-first and default-off. Producers for pithead#593 (co-located local miner) and pithead#597
(one-click remote worker upgrade).

### Added

- **Co-resident HugePages sizing + a first-class thread cap (#305).** Two `config.json` keys so a
  RigForge miner can share a busy box (a Pithead stack host) without over-reserving or forcing a reboot.
  `hugepages_reserve_extra_mb` (default 0) adds that many MB to RigForge's computed mining reservation
  when it sizes both the GRUB reservation and the runtime pool, so the kernel's shared HugePage pool
  covers stack + miner while RigForge stays the sole writer. `threads` (empty = auto) caps the RandomX
  thread count as a ceiling — `min(auto, threads)`, e.g. `nproc-2` — sizing the reservation and clamping
  the generated `cpu.rx` after any tune overlay. A keep-existing guard leaves GRUB untouched (no reboot)
  when the box's ambient reservation already covers miner + headroom; scoped to co-resident mode so a
  normal host's sizing, MSR, and reboot behaviour are unchanged. CPU-generic (no model-specific
  branching); validated on real hardware.

- **Remote worker-upgrade control path (#308, [ADR 0002](docs/adr/0002-remote-worker-upgrade.md)).** An
  opt-in `control_upgrade` key (default off, only valid atop `control: enabled`) that lets a Pithead
  stack trigger a rig to upgrade its own RigForge to the latest release — a deliberate, ADR-recorded
  extension of the control channel from a tuning surface to a code-update one. The unprivileged receiver
  gains `POST :8082/upgrade` (403 unless enabled; strict `{"version":"vX.Y.Z"}`; staged as `upgrade-*.json`,
  a distinct spool glob from the config-apply path). A dedicated `rigforge-control-upgrade.{path,service}`
  pair fires the privileged `control-upgrade` verb, which treats the staged file as untrusted (root-owned
  handoff, symlink refusal), bounds the target to a *real, reachable, newer* release (monotonic
  anti-rollback + reachable-from-default-branch), throttles repeat runs, fetches by git-tag checkout, and
  is health-gated with rollback on any forward failure. Trust model: releases are checksummed, not signed
  — GitHub is the trust root (see [SECURITY.md](SECURITY.md#release-integrity)); the residual
  account-compromise risk is accepted deliberately.

### Docs

- **[ADR 0002](docs/adr/0002-remote-worker-upgrade.md)** records the remote-upgrade decision, the
  hash-only trust model, and the systemd/handoff hardening; **SECURITY.md** gains a Release-integrity
  section covering the trust root for the upgrade path.

## [1.10.0] - 2026-07-18

Follow-ups from the post-v1.9.0 re-validation of the 2026-07 repo scan: one operator-facing check
added, three ERR-trap / state-durability edges closed. All four issues (#278, #290, #296, #301) were
filed during the scan and its regression hunt.

### Added

- **`doctor` reports control-receiver health when the control path is enabled (#278).** With
  `control: enabled`, `doctor` now checks that `rigforge-control` is active and that its `/status`
  endpoint answers (an authed probe over loopback; `200`/`503` both count as up — `503` just means no
  change applied yet), so an operator (or Pithead) can't believe the writable path is live while the
  service is dead, crash-looping, or firewalled. Enabled-but-down is a counted issue with a
  `journalctl -u rigforge-control` hint; the token is never echoed; `doctor` stays silent when control
  is disabled.

### Fixed

- **An unverifiable `numa_nps`/`smt` BIOS item no longer vanishes from the resumable state (#296).**
  If a fresh probe comes back `unknown` at verify time (e.g. `lscpu` can't read the CPU model, or SMT
  isn't exposed in sysfs) the item is now kept `pending` — `memory_profile`/`power_boost` already
  resurrected, `numa_nps`/`smt` didn't — instead of silently dropping from `rigforge-bios.json`. The
  "can't verify" hint is also per-item now (the old text named `dmidecode`, wrong for NPS's
  `lscpu`/sysfs probe and SMT's sysfs probe).

- **A host with no RAPL power sensors no longer spams the ERR trap during tuning (#290, #301).** When
  RAPL watts sampling is on but the `powercap` sysfs is absent, `_rapl_sum` legitimately returns
  non-zero; under `set -Eeuo pipefail` that fired the misleading "[ERROR] rigforge aborted while
  starting up" line at every sample — the same class fixed for the hashrate grep in #277. Both the
  offline bench path (`_xmrig_bench`, #290) and the live-tune path (`_measure_live`, #301) now guard
  the sampling the way `_autotune_sample` already did. Cosmetic on the fleet (all rigs have RAPL);
  it only bit generic/older hardware.

## [1.9.0] - 2026-07-17

Fixes and hardening from the 2026-07 full-repo scan (five independent review passes over the whole
tree: security, shell correctness, util/tests/systemd, docs accuracy, and test gaps), plus a
post-merge re-validation pass over the result. All 13 scan issues (#265–#277) closed.

### Fixed

- **Explicit `false` pool booleans are honored (#265).** jq's `//` operator treats `false` like
  null, so `"enabled": false` (a parked failover pool) and `"keepalive": false` were silently
  rewritten to the `true` default — the pool mined anyway. A single-line restore pass (same shape
  as the #115 tls-fingerprint pass) re-attaches explicit falses after normalization, and the tune
  seeds (`_seed_g`/`_seed_wr`) keep an explicit base-config `false` instead of benchmarking with
  the wrong MSR/1G-pages behavior.
- **`tune --bench` no longer falsely rejects healthy candidates as "throttled to 0 MHz" (#266).**
  For an even sample count, awk printed large kHz medians in scientific notation (`4.6275e+06`),
  which the shell floor mangled into `4` — ~97% of candidates per run were rejected on real
  hardware and the search silently kept the seed baseline. The freq writer now floors to whole
  kHz; a follow-up keeps an empty sample set (no readable cpufreq) as "no reading" instead of a
  literal 0, which would have re-introduced the false trip from the other side.
- **The standalone `perf` release gate exits non-zero on a regression (#267).** `perf()` counted
  failures but never called `summary`, so `sudo bash tests/e2e-real.sh perf` printed a red
  regression and exited 0 — a scripted release check would have passed a slower build. The #214
  unit test now exercises the real exit plumbing instead of reimplementing it.
- **The guided `bios` flow walks and verifies the EPYC NPS item (#268).** `numa_nps` was detected
  and persisted (#201) but never rendered in the checklist and never verified — a pending-NPS-only
  state printed "Everything's already set" and a verify run silently dropped the item. It now
  guides to NPS4 (mirroring doctor's recommendation) and counts applied/still-pending correctly.
- **`restore` validates the backup's config before overwriting the live one (#274).** A corrupted
  or cross-host archive whose `config.json` fails `parse_config` is rejected with the live config
  left byte-untouched, instead of bricking a working rig until the next `apply`.
- **`control-apply` writes a terminal status on every exit path (#276).** An unreadable rollback
  snapshot used to ERR-trap the root oneshot out with *no* status written, leaving the receiver
  serving the stale previous outcome forever; it now records `failed` with the cause (additive
  fourth outcome next to `applied`/`rejected`/`rolled_back`). The two rollback outcomes are also
  distinguishable now: "rolled back and live" vs "rollback re-apply also failed to restore
  liveness".
- **`compute_build_jobs` caps at 1 job on sub-1GB hosts (#277).** Integer truncation made the RAM
  cap vanish on exactly the hosts it protects, compiling with `-j$(nproc)` — the OOM scenario the
  cap exists for. A zero-hashrate bench iteration also no longer spams the journal with misleading
  `[ERROR] rigforge aborted` lines from the ERR trap (#277).
- **`e2e-pithead` cleans up the right rig-lock holder sidecar (#269).** The cleanup still removed
  the pre-#244 `/run/rig-e2e.holder` path, so every run left a stale "miner-0 busy" breadcrumb at
  `/var/lock/rig-e2e.lock.holder` for the next blocked arrival; a drift guard now fails the suite
  if the old path ever reappears.
- **Docs accuracy (#271 + re-validation).** Coverage-scope claims (kcov instruments
  `rigforge.sh` + `util/proposed-grub.sh`, not all of `util/`), diff-cover's base branch, which
  verbs self-elevate vs use inline sudo, the Linux-only command list, the ADR's `control-apply`
  command name, the `failed` outcome in the control-status enums, and the NPS item in the
  guided-bios docs.

### Security

- **`config.json` is created mode 600 from the first byte (#270).** The fresh-config write went
  through the process umask before its `chmod 600`, leaving a short window where another local
  user could open the file the operator is about to fill with a wallet and `ACCESS_TOKEN`. Now
  created under `umask 077` like every other secrets-bearing file. (The 2026-07 security pass
  found nothing else: token comparison, control-path fail-closed posture, unit hardening, and
  secrets handling all came back clean.)

### Added

- **`control` phase in the release e2e (#272).** `tests/e2e-real.sh` now drives the writable
  control path (#236) against real systemd for the first time — enable, POST a change, watch the
  path-unit → root-oneshot chain reach `applied`, assert the config/revision/miner, then revert —
  with an idempotent cleanup trap that guarantees the rig never stays control-enabled. Wired into
  `all` between `verify` and `perf`, and into RELEASING.md's gate list.
- **Test-coverage batch from the scan (#273, #275, #276).** `uninstall` and `apply` now have
  coverage over the api/control units (a regression leaving the token-authed writable server
  running after uninstall is caught); five can't-fail assertions actually fail now (stratum-user
  label, dry-run drift guard, envsubst `NFT_PATH`, two-way reference-config key drift, the #reown
  skip is explicit); five failure paths are pinned (rollback double-failure, tune-abort restart,
  config-meta stamping on `apply`, changes-index prune, `api_refresh` partial failure). The two
  timing-sensitive tune black-box tests are Linux-gated (#292) — their plumbing is Linux sysfs,
  and the deterministic unit-level halves still run everywhere.

## [1.8.0] - 2026-07-13

### Added

- **Config revision + last-change provenance in the enriched feed (#254).** `rigforge.config_meta`
  now rides `GET :api_port/1/summary`: `{revision, changed_at, source, last_change_id}`. `revision` is
  a short content hash of the effective writable config — it changes iff that config changes, so a
  polling consumer can tell "same as last time I looked" from "changed under me" (and invalidate a
  stale editor prefill). It's over the *unmasked* config, so a pool-password change bumps it too. It's
  stamped on every path that rewrites the writable config — local `apply`, control-apply, restore —
  recording `source` (`control`/`local`/`restore`) and, for a control change, its `last_change_id`; a
  no-op apply or an autotune restart (autotune tunes runtime params, not the writable config) never
  false-bumps it. Additive.

- **Query a specific `change_id` on the control API (#255).** `GET :control_port/status?change_id=<16hex>`
  returns that change's recorded outcome (or `404`), so a caller whose confirmation was stepped on by
  a concurrent change can still record its own result — removing the accepted→poll race. The applier
  indexes each outcome under `changes/<change_id>.json` (last ~20). The no-arg `GET /status` still
  returns the most recent (backward compatible); auth unchanged (bearer). Additive.

- **Effective writable config in the enriched feed (#253).** `GET :api_port/1/summary` (= `/2/summary`)
  now carries `rigforge.config` — the rig's current writable config (`pools`, `DONATION`, `autotune`,
  `watchdog`, `watchdog_interval_min`, `max_temp_c`), exactly the keys the control path accepts, read
  the same way `parse_config` does (canonical strings). Lets Pithead's Worker Inspect prefill from a
  live rig read and round-trip read→edit→`POST /apply`. Served even when the miner is down (read from
  `config.json`). Pool secrets are masked: `pools[].pass` and any `tls-fingerprint` are omitted, so a
  round-trip that re-sends `pools` must re-supply the pool password. Additive — no existing key changes.

- **IPv6 `api_allow_from` (#243).** The API firewall scoping now accepts an IPv6 address/CIDR
  (rendering an `ip6 saddr` rule in the `inet rigforge` table) as well as IPv4, and the sister/control
  servers bind dual-stack when `api_bind`/`control_bind` is set to `::`. On an IPv6-primary LAN you
  can now pin the writable control path to the stack's v6 source instead of falling back to a broad
  LAN CIDR. The per-family charset stays the injection guard; malformed addresses and a bad prefix
  hard-error.

### Fixed

- **rig-lock holder write can never drop the flock (#249).** The shared `rig_lock` holder-marker
  write is now strictly display-only and best-effort (`plain write → sudo -n tee → || true`); under
  `set -Eeuo pipefail` a failed write to a non-writable holder path used to abort the run *after* the
  flock was acquired, dropping it and leaving the shared box UNRESERVED — the exact collision the
  lock exists to prevent. The EXIT-trap cleanup gained a `sudo -n rm` fallback for a root-written
  marker. A new self-test probes the kernel flock directly (a raw `flock -n` fails while a run holds
  it, succeeds after) so a "reports success but never held" regression can't return; this was also
  re-confirmed live on the rig during the release gate (a raw `flock -n` failed 91/91 probes across a
  perf run). The read-open from #242 stays the canonical approach — it holds the flock on FD 9 for the
  whole run and survives `fs.protected_regular=2`, which the sibling pithead#484 `exec 9>` does not;
  the pithead mirror should adopt the read-open for the two to be byte-identical. Test-infra only.

- **API firewall fails closed on a rejected ruleset (#248, pre-release scan).** `install_api_firewall` now
  checks that `nft -f` actually loaded the rules and hard-errors if it didn't, rather than `apply`
  swallowing the failure with `|| true` and still logging "firewall active". A charset-valid but
  structurally-invalid IPv6 `api_allow_from` could otherwise pass parse_config, fail to load, and
  leave the API ports open while the log claimed they were scoped. parse_config also now warns when
  `api_allow_from` is IPv6 but `api_bind`/`control_bind` are still IPv4 — a silent no-op scope.

- **rig-lock helper: portable timestamp + non-root holder default (#244).** The shared `rig_lock`
  breadcrumb now defaults beside the lock (`<lockfile>.holder`) instead of root-owned
  `/run/rig-e2e.holder` (a non-root box couldn't write there — noise, no breadcrumb), and stamps
  `date -u +%Y-%m-%dT%H:%M:%SZ` instead of the GNU-only `date -Iseconds` (BSD/macOS rejects `-I`).
  Mirrors the sibling pithead fix; both e2e helper copies stay identical. Also from a pre-release
  scan: dropped the `sudo chmod` fallback and added a symlink-path guard on the lock/holder (a
  planted symlink in world-writable `/run/lock` could otherwise redirect a root-side write).
  Test-infra only.

- **rig-lock survives a non-root reserve (#242).** The shared `rig_lock` helper now opens
  `/var/lock/rig-e2e.lock` read-only (`9<`) instead of write (`9>`). A lock file first created by a
  non-root `flock` (a manual reserve after a reboot clears the `/run/lock` tmpfs) is owned by that
  user, and `fs.protected_regular=2` then blocked even root's `O_CREAT`-write of it with EACCES,
  aborting the release perf gate until someone `rm`ed the file. A read-open is never guarded and
  `flock` works fine on a read fd, so this sidesteps it without ever removing a possibly-held lock.
  The `~/README.md` box contracts also now say to reserve as root. Test-infra only.

### Security

- **The remote control path can no longer strip thermal protection (#257).** A `POST :control_port/apply`
  that would disable the `watchdog`, or unset / set an out-of-band `max_temp_c` (a rig's thermal
  cutoff), is now refused with `400` at the receiver (`util/control-server.py`), with a mirrored
  applier-side backstop in `_control_commit`. Before this, such a change passed the liveness rollback
  gate (the miner keeps hashing) and was recorded as a normal successful `applied` — so Pithead's
  one-click Worker Inspect edit could silently remove a rig's thermal cutoff. A **local** `rigforge.sh
  apply` on the box is unaffected (operator physically present). Defense-in-depth: any *allowed* change
  touching `watchdog`/`max_temp_c` adds a `warnings[]` entry to the `/status` outcome (additive to the
  `/status` shape) so the dashboard can force an extra confirmation.

- **Documented the write-capable control-token posture (#256).** With the control path enabled, the
  `ACCESS_TOKEN` bearer is write-capable and travels in cleartext HTTP (no TLS); `api_allow_from` scopes
  the source but not the token in flight. `SECURITY.md`, `docs/pithead-integration.md`, and ADR 0001
  now state this explicitly and prescribe LAN isolation; on-LAN TLS is deliberately deferred (reverse
  proxy is the escape hatch). No code change — a conscious, documented decision.

## [1.7.0] - 2026-07-11

### Added

- **Writable control path (#236).** An opt-in, fail-closed producer for pithead's Worker Inspect:
  a *separate* authenticated endpoint (default `:8082`, `control`/`control_port`/`control_bind`)
  that lets the stack apply config changes through RigForge, so `config.json` stays the source of
  truth. Enabling it requires *both* `ACCESS_TOKEN` and `api_allow_from` (a writable API with no
  token or no pinned source is refused with a hard error), and the nftables scoping extends to the
  control port. An unprivileged receiver validates the shape of a change and stages it off the
  request path (so a write never touches mining); a path-triggered root oneshot snapshots the old
  config to a timestamped `config-backups/`, re-validates against RigForge's key allowlist (only
  `pools`, `DONATION`, `autotune`, `watchdog`(+interval), `max_temp_c` are writable — never
  identity, trust, path, or auth keys), writes it durably (fsync + atomic rename), applies it, and
  rolls back anything that doesn't come back to a live hashrate. `GET /status` reports the outcome
  with `source: "control"`. Design and decisions in `docs/adr/0001`. Linux-only; off by default.

## [1.6.0] - 2026-07-11

### Added

- **Thermal sensing works on hwmon-only boards (#208).** `_read_temp` falls back to the CPU hwmon
  (`k10temp`/`coretemp` `temp1_input`) when no `thermal_zone` exists — the shape of every rig in
  the production fleet, where the watchdog's `max_temp_c` and tune's temperature sampling were
  silently blind. A thermal zone still wins when present; nothing readable stays empty (a missing
  sensor never stops a miner). Docs carry the Tctl caveat: k10temp reads a control temperature
  that runs high by design, so damage-avoidance cutoffs belong well above the everyday reading.
- **Watchdog state on the wire (#212).** The sister API's `rigforge` object gains a `watchdog`
  block — mode, `thermal_hold`, `max_temp_c` / `resumes_below_c`, live `temp_c`, and the strike
  count — and `/health` carries it too. A thermally-held miner now says "held, resumes below N"
  on the one component still alive instead of looking mystery-dead; a wedge being counted is
  visible before the restart lands. Absent or garbled state files degrade to defaults, never a
  failed refresh.
- **EPYC NPS regression detection (#201).** A multi-CCD EPYC reporting a single NUMA node is NPS1
  — a BIOS update or CMOS reset silently eats the NPS4 setting and costs RandomX its per-node
  datasets. `doctor`'s firmware advisory and the guided `bios` walkthrough now flag it (with the
  AMD CBS menu path) via one shared detector; desktop parts and unverifiable topologies are never
  flagged. The generic `power_boost` menu text also gains the server-board spellings (cTDP /
  Package Power Limit / Determinism).

### Changed

- **Per-rig benchmark recording is now also the per-rig perf gate (#214).** `E2E_PERF_RECORD=1`
  judges against the committed baseline and best-ever history *before* writing; a regressed
  measurement fails the phase and records nothing (`E2E_PERF_FORCE=1` is the conscious
  re-record override). Previously the recording run — the only perf run most rigs ever got —
  skipped the judgment entirely.
- **Perf recording tells you how to finish the job (#206).** A recorded run prints the files to
  collect and the post-merge rig reset (`git checkout -- tests/perf-baselines/`) that keeps the
  next tag deploy from aborting on a dirty checkout; RELEASING.md carries the same step.
- **Tab completion caught up with the CLI (#207).** `setup`/`apply --dry-run`, `upgrade --check`,
  and `bios --perf/--efficiency` now complete, and a flag-level drift guard keeps future flags
  from shipping uncompleted.

### Security

- **Release signing removed by decision; checksums stay (#205).** The minisign machinery from
  #137 never actually signed a release (no keypair existed until the 2026-07-11 audit), and its
  protection only materializes for users who pin the public key outside the repo — nobody, for a
  project deployed from git tags. Rather than carry key-custody forever for a hypothetical,
  releases now ship `SHA256SUMS` only, and SECURITY.md says plainly what that does and doesn't
  prove. The signing machinery stays in git history if a download-based user base ever makes the
  trade worth it. Dependabot now watches the SHA-pinned actions, and a weekly workflow opens
  build-verified PRs when upstream XMRig releases (#225).

## [1.5.1] - 2026-07-10

### Fixed

- **watchdog: wedge recovery actually fires on an unreachable API (#210).** In v1.5.0 the check
  crashed (curl's exit rode `pipefail` out of the probe into an unguarded assignment under
  `set -e`) before the strike logic ran — so the exact condition the watchdog exists for, a live
  process with a dead API, was never recovered, and the failed oneshot spammed the journal every
  tick. Caught by the #139 live wedge test on miner-0. The probe guard now sits *inside* the
  command substitution (an outer `||` can't suppress the ERR trap firing in the subshell); the
  same shape made offline `upgrade --check` print ERR-trap noise ahead of its one warn line,
  fixed identically. Regression tests run both paths through the real dispatch, where the trap
  is live.

## [1.5.0] - 2026-07-10

### Security

- **Sister API hardening (2026-07-10 audit).** The one network-facing process no longer runs as
  root: `rigforge-api.service` gets `DynamicUser=yes`, reading the 0600 `config.json` through a
  systemd `LoadCredential` instead of owning it. The Bearer check is now constant-time
  (`hmac.compare_digest`) and a 10 s request-arrival timeout closes the single-connection
  slowloris hang on the deliberately single-threaded server. `doctor` gains one advisory line for
  the open-AND-unscoped posture (no `ACCESS_TOKEN`, no `api_allow_from`) — correct on the designed
  trusted LAN, loud enough to catch before a rig faces anything else.

### Changed

- **Consistency sweep (#149).** `doctor` now exits non-zero when critical issues are found
  (cron-friendly, matching Pithead's health verb). Extra arguments to no-arg verbs (`doctor foo`,
  Pithead's `setup --skip-deps` muscle memory) error with a pointer to help instead of being
  silently ignored. `uninstall` gains the same EOF-guarded prompt as every other prompt (a piped
  run aborts cleanly on the default-No path) and the same strict flag loop as `restore`. All
  unknown-flag errors share one template (`Unknown option for <verb>: '<arg>'`), the four
  "Aborting." suffixes are gone, and the reboot reminder speaks `[WARN]` like every other
  instruction. Docs: a Privileges note (which verbs sudo inline, which self-elevate, and that
  `status`/`logs`/`backup`/`restore` never need root — the docs used to prescribe `sudo` for
  looking), and a written config-key naming policy (legacy SCREAMING keys frozen; all new keys
  lowercase snake_case, matching Pithead). No key or verb was renamed.

### Added

- **Miner watchdog + optional thermal cutoff (#139).** `"watchdog": "enabled"` installs a systemd
  timer (every `watchdog_interval_min` minutes, default 5) running one health check per tick: two
  consecutive checks seeing 0 H/s or an unreachable worker API restart a wedged miner — the
  process-alive-but-mining-nothing case `Restart=always` can't see — while a single blip never
  does. `max_temp_c` (opt-in, empty by default) adds a runtime thermal cutoff: stop above it,
  start again exactly once below `max_temp_c - 5` (fixed 5 °C hysteresis). A stopped miner is left
  to systemd; an unreadable sensor never stops a healthy miner; the token never lands in unit
  files or logs. Same timer machinery as periodic autotune; Linux-only; removed cleanly on
  disable and by `uninstall`.
- **`upgrade --check` (#148).** On-demand "is there a newer RigForge?" — one unauthenticated query
  of GitHub's releases API, compared against the local `VERSION` with `sort -V`, printing the new
  version, release URL, and the upgrade recipe when you're behind (an "ahead of the latest
  release" note on develop checkouts, never a downgrade prompt). Runs exactly when you type it —
  nothing scheduled, no other verb calls it, so the "no version ping" promise in SECURITY.md
  stands — and always exits 0, so it's safe inside operator scripts. `doctor` stays fully offline;
  its all-clear summary now just mentions the command.
- **`support-bundle` (#147).** One verb collects everything a bug report needs — doctor output,
  version, configs, miner-log tail, tuning + unit files, hardware basics — into a mode-600 local
  tarball with secrets redacted structurally in jq (token/pass removed, wallet masked to
  first-4…last-4; a file jq can't parse is skipped, never shipped unredacted). Collects the
  minimum, uploads nothing, and says exactly what it did and didn't take.
- **`setup --dry-run` / `apply --dry-run` (#146).** A numbered, machine-specific plan of exactly
  what would happen — missing packages by name, build-or-skip, the exact GRUB cmdline
  before → after and whether a reboot follows, fstab/unit/timer actions — computed from read-only
  probes, no sudo, nothing touched. A printer function, not a DRY_RUN flag threaded through
  mutating code (a printer can't mutate by construction); a drift test pins the plan to every
  step in the real pipeline.
- **Shell completion (#145).** `completion bash|zsh` prints a static, zero-dependency tab-completion
  script (nothing auto-installs; `source <(rigforge completion bash)` opts in). Verbs and per-verb
  flags complete; a suite drift-guard diffs the script's verb list against the dispatch case, so a
  new verb can't ship without completion. zsh rides bash's script via bashcompinit — one list.
- **Live status summary (#143).** `status` now opens with a one-glance block from a single
  worker-API fetch — hashrate, pool, uptime (`1d 2h 3m`), accepted/rejected shares, huge pages —
  then the unchanged platform detail. Facts only (no ✓/! judgment — that's doctor's), never sudo,
  and a stopped miner or bad config degrades to one explanatory line plus the platform block.

- **Shared-rig lock for the release gates (#183).** `e2e-real` and `e2e-pithead` take a kernel
  `flock` on `/var/lock/rig-e2e.lock` before their first service- or API-touching action, so
  RigForge's rig-mutating gates and Pithead's e2e testing can't collide on the shared miner-0: a
  second arrival exits 75 (`EX_TEMPFAIL`) naming the holder (project, suite, pid, start time, via
  the `/run/rig-e2e.holder` sidecar), and `RIG_LOCK_WAIT=1` queues instead of failing. The lock
  dies with the holding process — a killed run needs no cleanup. Pithead's harness carries the
  same helper against the same path; the path is the whole contract. Test-harness only:
  `rigforge.sh` itself stays lock-free.

## [1.4.0] - 2026-07-10

### Fixed

- **Per-release benchmark history + anti-ratchet perf gate.** `E2E_PERF_RECORD` now also appends
  `{tag, recorded, bench_1m_hs}` to `tests/perf-baselines/<host>.history.jsonl`
  (`E2E_PERF_TAG=vX.Y.Z` names the release), and the perf gate judges measurements against the
  current baseline **and** the host's best-ever history entry — so refreshing baselines each
  release can never walk hashrate down tolerance-by-tolerance. Recording per release is now a
  documented RELEASING.md step; histories seeded from the v1.3.0 baselines for all eight rigs.
- **`apply` creates the miner user (#140).** Toggling `miner_user` via `apply` (its documented
  config-change path) rendered `User=` into the unit but only `setup` created the user, so the
  service crash-looped with `status=217/USER`. Caught live on miner-0 during the release gate;
  `apply` now runs the same guarded `useradd` as `setup`.

### Added

- **Signed releases (#137).** The release workflow signs `SHA256SUMS` with minisign
  (`SHA256SUMS.minisig`), so releases prove origin, not just integrity — every listed asset is
  covered by inclusion. Fork-safe: without the `MINISIGN_SECRET_KEY` secret the release publishes
  unsigned with a notice. Verification commands in `SECURITY.md` › Release signing.
- **Config typo lint (#138).** `parse_config` now warns on unknown top-level keys and pool fields
  (case-insensitive did-you-mean for near-misses, key names only — never values). A misspelled
  `ACCESS_TOKEN` previously just… didn't apply, silently. Warn, not error: an unknown key is at
  worst a no-op, and erroring would break fleet `apply`s on any future rename. `_`-prefixed keys
  are the comment convention; `RIG_NAME` is reserved for the flashable-image seed (#1).
- **Binary tamper evidence (#141).** `compile_xmrig` records the built binary's SHA-256 next to
  the existing commit pin; `doctor` recomputes and compares (a changed binary is a counted issue),
  and a mismatch also fails the "already built" check so the next `setup`/`upgrade` rebuilds —
  self-healing. Evidence, not proofing (root can rewrite the record too); legacy builds without a
  record are advisory only, never a forced fleet recompile.
- **Opt-in API firewall (#142).** `api_allow_from` (an IPv4/CIDR, default empty) scopes the
  read-only API port(s) — `:8080` always, `:8081` when the sister API is on — to that source plus
  loopback, via an own `inet rigforge` nftables table re-applied on boot and destroyed on
  `uninstall`. Matches only the API dports, so SSH and the outbound stratum connection are
  untouchable; the strict IPv4 validation doubles as the injection guard. The Pithead contract
  (`0.0.0.0`, `restricted:true`, the token rules) is unchanged — this layers network scoping
  under it. nftables only (Ubuntu 24.04's native firewall); a missing `nft` with the key set is a
  hard error, never a silent open port.
- **Opt-in non-root miner (#140).** `miner_user` runs xmrig as a dedicated nologin system user:
  RigForge applies the CPU's MSR preset root-side (`msr-apply`, an `ExecStartPre=+`) so the miner
  never needs `/dev/cpu/*/msr`; the generated config sets `randomx.wrmsr/rdmsr: false`; HugePages
  need no root (boot-time reservation + the unit's `LimitMEMLOCK`); `doctor` verifies both the
  unit's user and the applied preset by register read-back. On CPU families outside the verified
  preset tables the MSR boost is skipped with a warning — the reason this ships opt-in,
  default-off (empty = exactly today's root behavior). `uninstall` leaves the user in place with
  a removal hint (exact-removal discipline: we can't prove we created it).

## [1.3.0] - 2026-07-10

### Added

- **Guided BIOS tuning (#80).** `sudo ./rigforge.sh bios` walks the detect → guide → reboot →
  re-verify loop for the firmware settings tuning can't reach from the OS: the memory profile
  (XMP/EXPO/DOCP), SMT, and the CPU power/boost posture (`--efficiency` swaps the boost item for
  Eco-Mode + Curve Optimizer). Detection reuses `doctor`'s exact probes, the checklist gives the
  exact BIOS menu path for the detected board (ASUS/ASRock/Gigabyte/MSI + a generic fallback),
  pending items persist in `rigforge-bios.json` (included in `backup`/`restore`), and the next run
  re-verifies which changes actually took — an item only counts as applied when its OS-visible
  fingerprint flips, and an unverifiable item stays pending with an honest note. RigForge never
  writes BIOS itself.

### Fixed

- **Sister API re-architected so polling cannot shave hashrate (#164).** The release gate caught
  the v1.2.x per-connection design (systemd `Accept=yes` — the inetd model) costing 3-5% hashrate
  under worst-case polling on a 16-thread rig: every request paid a full process lifecycle (unit +
  cgroup + a 3,600-line bash parse + ~15 jq spawns), and four fix iterations (priorities, quotas,
  caching, pacing) proved no scheduler knob fixes a per-request-process architecture. It now works
  the way XMRig's own API does: a systemd timer runs the probe pass every 15s at idle priority and
  writes the response bodies atomically (the node_exporter textfile-collector pattern), and one
  tiny persistent server (python3 stdlib, ~80 lines, sandboxed, fail-closed on an unreadable
  config) ships those bytes — a request costs microseconds, on any rig, at any polling rate.
  Responses are at most ~15s stale, within the resolution of XMRig's own 10s hashrate window. The
  wire contract is unchanged (same routes, token rule, headers, key sets — the contract tests
  didn't move); upgrades remove the old socket units automatically. The `api-impact` gate phase
  now also bounds `/health` latency under full mining load (`E2E_API_LATENCY_S`).

## [1.2.1] - 2026-07-10

### Fixed

- **Sister API responsiveness under full mining load.** The per-request handler ran at `Nice=19` +
  `IOSchedulingClass=idle` (SCHED_IDLE-like) — on a rig where XMRig pins every core, that meant it
  was never scheduled, so a `/health` request took ~51s on a loaded 96-core EPYC. Relaxed to
  `Nice=10` (still yields to the miner — hashrate is unaffected, verified on the production fleet).
  The `e2e-pithead` `api-impact` phase now also bounds response latency under load, not just the
  hashrate hit — the half the original gate missed by running on a rig with spare cores.

## [1.2.0] - 2026-07-10

### Added

- **Sister API (#99).** Opt-in (`"api": "enabled"`) read-only stats superset on its own port
  (default `:8081`): XMRig's `/1/summary`+`/2/summary` passed through verbatim plus a namespaced
  `rigforge` object — applied tune knobs and the last tune run, RAPL watts and hashrate-per-watt,
  the doctor probes as JSON, and pinned version provenance — plus bare `/health` and `/tune`.
  Socket-activated (no resident process, no new dependencies), same `ACCESS_TOKEN` posture as
  `:8080`, sandboxed read-only handler running at idle CPU priority so it cannot shave hashrate.
- **Stratum password at first run (#113).** The interactive setup now asks for the stack's stratum
  password (Enter skips it); the docs gain the rotation runbook. Pairs with Pithead's opt-in
  `p2pool.stratum_password`.
- **`pools[].tls-fingerprint` (#115).** Pin the stratum server's certificate by its SHA-256.
  Verified against the pinned XMRig: without a pin, stratum TLS does **no** server authentication —
  the docs now state the trust model plainly, and a pin without `"tls": true` is a hard error.
- **Worker↔stack release gate (#114).** `make e2e-pithead` drives a real provisioned worker against
  a live Pithead stack: mining round-trip, the `:8080` contract, stratum auth accept/reject/rotation,
  dashboard visibility, dev-fee vs the compiled `donate.h` floor, and the sister-API
  hashrate-impact guard.
- **Standardized performance testing.** `e2e-real` gains a `perf` phase comparing the offline bench
  against a committed per-host baseline (`tests/perf-baselines/`); `e2e-pithead`'s `api-impact`
  phase owns the relative under-load measurement. A perf regression fails the release gate.
- **doctor: read-only API posture check (#135).** Warns when the live config no longer pins
  `http.restricted: true`.
- **Developer tooling.** `make dev-setup` (one-command local toolchain + git hooks), `make ci`
  (the full local CI mirror), actionlint in CI (workflow correctness beside zizmor's security
  audit), and commit-time markdown/yaml linting in pre-commit — all pinned, all single-sourced
  through the Makefile.

### Fixed

- **Bootstrap `config.json` permissions (#131).** The interactively created config is `chmod 600`
  from the moment it exists — previously it sat world-readable (with the wallet the operator is
  told to paste in) until the first `apply`.
- **`SERVICE_NAME` override (#133).** `install_service` installed/enabled/started a hardcoded
  `xmrig.service` regardless of the documented override, leaving a unit `uninstall` couldn't manage.
- **GRUB cmdline corruption (#134).** Kernel parameters containing `&`, `\`, or `|` now survive the
  `/etc/default/grub` rewrite (sed-replacement escaping in both `tune` and `uninstall`).
- **Robustness sweep (#135).** `warn`/`error` print to stderr; the tune cleanup trap is armed at
  temp-dir creation (no leak on live-mode aborts); a deny-list stops catastrophic `HOME_DIR` values
  (`/`, `/etc`, bare `/home`) before any `sudo rm -rf`; `awk -v` everywhere; lint file list derived
  from `git ls-files`.

### Documentation

- SECURITY.md, README and operations no longer claim the `:8080` API is token-gated by default
  (stale since v1.1.0); SECURITY.md documents the `:8081` posture (#132, #99).
- README states the licensing split (RigForge MIT, XMRig GPLv3 compiled from source on your
  machine) and whose wallet the donation address is (#136).
- `DONATION` docs now state that lowering it below the compiled `donate.h` floor requires a
  rebuild — XMRig clamps and autosaves the clamped value, so `apply` alone cannot lower it
  (caught by the first live `e2e-pithead` run).

## [1.1.0] - 2026-07-01

### Added

- **Supply-chain & secret-scanning CI gates (#117).** Three cross-cutting hardening gates on top of
  the existing SHA-pinned actions and commit-verified XMRig build:
  - **gitleaks** — a new `Security` workflow scans the full git history for committed secrets (pool
    credentials, tokens, the stratum access-password) on every push and PR, plus a matching
    [`.pre-commit-config.yaml`](./.pre-commit-config.yaml) hook so a leak is caught before it's pushed.
    The binary is version- and checksum-pinned, like the existing shellcheck/shfmt installs.
  - **Dependabot** ([`.github/dependabot.yml`](./.github/dependabot.yml)) — keeps the hand-pinned
    GitHub Actions current (`github-actions` ecosystem only; RigForge has no pip/npm/docker deps) and
    surfaces action security advisories.
  - **zizmor** — static-audits the workflows for template injection, over-broad `GITHUB_TOKEN`, and
    credential persistence, and (online) cross-references the actions we pin against the GitHub
    Advisory Database. Runs on push/PR plus a weekly schedule, so a CVE disclosed against a pinned
    action trips the gate even with no open PRs. Hardened the existing `ci.yml`/`release.yml` to a
    read-only default token and `persist-credentials: false` on checkout to make the audit clean.
- **DX glue + config/docs lint (#118).** Rounds out the non-shell tooling around the existing
  shellcheck/shfmt + kcov core:
  - **`.editorconfig`** — encodes the whitespace house style (`shfmt -i 4`, LF, final newline) so
    editors match CI without per-editor setup.
  - **pre-commit** — `.pre-commit-config.yaml` now orchestrates `make lint` (shellcheck/shfmt via the
    Makefile's `SHELL_FILES`, no duplicated list), the existing gitleaks hook, and freebie hygiene
    hooks (private-key detection, large-file guard, end-of-file + trailing-whitespace fixers).
  - **yamllint + markdownlint** — new CI gates (and `make lint-yaml` / `make lint-md`) over the
    workflows/configs and the docs, each with a tuned config (`.yamllint`, `.markdownlint-cli2.yaml`).
  - **lychee** — a link-checker (`make lint-links`) that runs on a weekly schedule rather than per-PR,
    since external links are flaky-by-nature.
- **Contributing: inbound contributions are MIT-licensed (#119).** `CONTRIBUTING.md` now states that
  contributions are licensed under the project's MIT License — a lightweight alternative to a CLA.

### Changed

- **Worker HTTP API is now OPEN (read-only) by default.** `ACCESS_TOKEN` no longer defaults to the rig
  name; left unset, the rig's `:8080` API is served `restricted` (read-only) with **no token** — which
  matches Pithead's new default no-auth stats probe, so a stock rig needs zero token coordination. Set
  `ACCESS_TOKEN` to require a `Bearer` token (then match it on the dashboard with `workers.api_auth:
  token`/`name`). Pairs with pithead [#171](https://github.com/p2pool-starter-stack/pithead/issues/171)
  / [#172](https://github.com/p2pool-starter-stack/pithead/issues/172).

### Fixed

- **Live tuning works with the new open API default.** Every live-hashrate read — `autotune` and its
  monthly timer, `tune --live`, `tune --confirm`, and the `upgrade` re-tune — always sent an
  `Authorization: Bearer` header. Once the API defaulted to open with no token, that empty Bearer drew a
  `401`, and under `set -e` the failed `curl -f` aborted the read, silently breaking live tuning on a
  stock config. The header is now sent only when `ACCESS_TOKEN` is set. The dependency-free suite stubs
  the API, so this surfaced only on the real-hardware release gate — which now sends its warmup probe the
  same way.

## [1.0.1] - 2026-06-13

### Fixed

- **HugePage sizing is now NUMA-aware (1 GB pages) (#111).** RandomX fast mode keeps a NUMA-local copy of the
  ~2080 MB dataset **per NUMA node**, but the reservation math multiplied the per-dataset 1 GB pages by the
  **socket** count, not the NUMA-node count. On a single-socket, multi-NUMA CPU — e.g. an EPYC 7642 with 4
  NUMA nodes — `setup` reserved 3× 1 GB instead of 12×, so after a reboot three of four nodes lost 1 GB
  backing and hashrate dropped hard. Sizing now scales the 1 GB reservation (and the pure-2 MB fallback)
  by NUMA nodes, detected via `lscpu` then `/sys/devices/system/node`, falling back to the socket count.
  2 MB scratchpad sizing is per-thread total and unaffected. Verified on a 4-NUMA EPYC (now reserves 12).

## [1.0.0] - 2026-06-13

First stable release. RigForge turns a fresh Ubuntu/Debian (or macOS) machine into a fully tuned
[XMRig](https://github.com/xmrig/xmrig) mining worker in **one command** — it compiles stock, upstream
XMRig from a pinned, commit-verified source, applies kernel- and CPU-level tuning for maximum RandomX
hashrate, and runs it as a managed service. Point it at any RandomX Stratum pool and walk away.
MIT-licensed, and validated end to end on a real Ryzen 7800X3D rig.

### What you get

- **One-command setup.** `sudo ./rigforge.sh` installs the build toolchain, compiles XMRig, tunes the
  kernel and CPU, writes a config from your pool URL, and starts a managed service. Idempotent and
  safe to re-run.
- **Real, measured gains.** Mining live on a Ryzen 7800X3D: **+3.5% hashrate and +7.6% efficiency** over
  stock XMRig — faster *and* cooler, because HugePages stop the CPU stalling on memory. On a 48-core EPYC
  the gap is **+6.6%**, where the per-CPU live tune also dodged a prefetch setting that *halves* RandomX
  on that chip. Method and honest caveats in [Benchmarks](docs/benchmarks.md).
- **Tuned for your CPU.** Builds on XMRig's cache-aware auto-detection (threads, asm, MSR, NUMA) with
  dedicated-miner defaults; `tune` then searches the fastest knobs for your exact silicon, and opt-in
  `autotune` keeps it dialed in on a monthly, hands-off schedule.
- **Simple to run.** `doctor` (one-stop health check), `status` / `logs` / `start` / `stop` / `restart`,
  `apply` (apply a config edit, no rebuild), `upgrade` (rebuild when the XMRig pin moves), and
  `backup` / `restore`.
- **Any RandomX pool** — solo, P2Pool, or a public pool like SupportXMR — and it's the companion miner
  for [Pithead](https://github.com/p2pool-starter-stack/pithead) if you run a stack.

### What it does to your machine — and how to undo it

RigForge runs as **root**, so here is exactly what you are getting into:

- **It is not a custom miner.** It builds *stock* upstream XMRig at a pinned commit that is verified
  against a hardcoded hash before it compiles — the same binary you would build yourself, minus the
  fiddly setup.
- **No telemetry, ever.** The only outbound traffic is your pool, that XMRig clone from GitHub, and your
  distro's package mirrors. No analytics, no version ping, no beacon.
- **Honest 1% dev fee.** XMRig's donation is left at its **1% upstream default** and goes to the XMRig
  project — RigForge substitutes no wallet of its own into the mining path. Set `"DONATION": 0` to turn
  it off entirely.
- **System changes, all reversible.** A `systemd` service, GRUB HugePage kernel parameters (one
  **reboot** required on Linux), MSR module access, `fstab` / `limits` entries, a `cpupower` performance
  governor, and a **read-only, token-gated stats API on `:8080`** that binds the LAN for the Pithead
  dashboard — firewall it off if you mine solo (see [SECURITY.md](SECURITY.md)). `uninstall` reverts
  every one of these and keeps your `config.json`.

### Platforms

Ubuntu 22.04+ / Debian 12 is the supported target; other apt/dnf/pacman distros work as a courtesy.
macOS is supported for development and light use — it builds and configures, but does no kernel tuning
and installs no service.

### Get started

```bash
git clone https://github.com/p2pool-starter-stack/rigforge.git
cd rigforge && chmod +x rigforge.sh
sudo ./rigforge.sh
```

The full walkthrough — prerequisites, the Linux reboot, and verification — is in
[Getting Started](docs/getting-started.md).

<details>
<summary><strong>Full 1.0.0 feature list</strong> — every capability and hardening that went into this release</summary>

#### Added

- **Privacy & security, documented up front (#109).** A new README "Privacy & security" section and a
  SECURITY.md "What RigForge exposes (and what it doesn't)" section state it plainly: **no telemetry** (the
  only outbound traffic is your pool, the commit-verified XMRig clone, and your distro's package mirrors);
  an **honest 1% dev fee** that is XMRig's own upstream default and is turned off with `"DONATION": 0`; and
  a **read-only, token-gated stats API** on `:8080` that binds the LAN for the Pithead dashboard — with the
  exact `ufw` commands to firewall it off when you don't run Pithead.
- **Release gate covers the live auto-tune engine, the periodic-tune timer, and every verb alias (#110).**
  The real-hardware gate (`tests/e2e-real.sh`) now drives `autotune` — the live prefetch sweep the monthly
  timer runs — against the running miner, asserts the autotune **timer install and teardown**, and
  exercises the `up`/`down`, `-v`/`--version`, `-h`/`--help` aliases, closing the gaps where the gate
  claimed "every verb" but skipped these.
- **Docs: benchmarks — measured stock-vs-tuned results on two CPUs.** A new [Benchmarks](docs/benchmarks.md)
  page (and a README highlight) reports hashrate **and** efficiency (H/s per watt) for stock XMRig vs.
  RigForge, measured **mining live** on a desktop **Ryzen 7800X3D** (+3.5% H/s, +7.6% efficiency) and a
  48-core **EPYC 7642** (+6.6% / +6.0%). On the EPYC RigForge also **matched an operator's hand-tuned
  config** and the per-CPU live tune **avoided a landmine** — prefetch mode 2 *halves* RandomX on the EPYC
  but *wins* on the X3D, which a fixed profile would get wrong. Honest caveats included (Transparent
  HugePages narrow the stock gap on modern kernels; efficiency and performance tuning converge because
  RandomX power is ~flat across configs on both chips). No code change.
- **`tune --now --short` / `--long` — pick the depth of an on-demand live re-tune.** `tune --now` (now
  also spelled `--short`) stays the quick prefetch-only pass the scheduled timer runs; `tune --now --long`
  runs the **full all-knob** live sweep (prefetch, `cpu.yield`, thread count, 1G-pages) against the running
  miner — the same search as `tune --live`, which remains as an alias. This gives one mental model for
  on-demand tuning: `tune --now` with a `--short`/`--long` depth, instead of remembering `--now` vs
  `--live`. (Offline `tune` / `tune --bench` is unchanged — fastest and cleanest, but rx/0 only; the live
  `--long` is the one to use when you mine a non-Monero RandomX variant whose algorithm `--bench` can't
  measure.)
- **Docs: connecting to a public pool (SupportXMR, etc.).** [Configuration › Pools](docs/configuration.md#connecting-to-a-public-pool-supportxmr-etc)
  now has two side-by-side, copy-paste recipes — a Pithead stack vs. a public pool — so it's obvious what
  to put where. The public-pool one spells out the one thing that trips people up: your **Monero wallet
  goes in `pools[].user`** (the pool pays whoever logs in), plus a worker name in `pass` and the pool's
  **TLS port** with `"tls": true`. Discoverability links added from the README, the docs index, Getting
  Started, and the FAQ; the pool-field reference is no longer framed as Pithead-only. No code change.
- **Docs: stratum authentication against a Pithead stack.** Pithead can now require a stratum
  password (`p2pool.stratum_password`); when it's on, a rig must send the matching pool `pass` or the
  proxy rejects it (`Permission denied`). [Pithead Integration](docs/pithead-integration.md#stratum-authentication-optional)
  and the [`pass` config reference](docs/configuration.md#pools-full-control) now explain how to set
  it — no code change, the existing `pools[].pass` field carries the secret. Added tests asserting a
  Pithead-style password (hex and `._:@-` literals) flows through verbatim and an invalid pass (with a
  space) is rejected.
- **`tune --history`** — a readable summary of this rig's tuning: the **winning tune options** applied
  right now (from `tune-overrides.json`), the last full `tune` run (target, best H/s, candidates tried),
  and — on Linux — the periodic auto-tuner's **schedule, next scheduled run**, and recent keep/rollback
  decisions (from the systemd journal). Read-only and best-effort; works without a built worker and
  degrades gracefully when nothing's been tuned yet.
- **Optional `rigforge` command on your PATH.** Set `"add_to_path": true` in `config.json` and `setup`
  installs a `rigforge` command — a symlink in `/usr/local/bin` pointing at the script — so you can run
  `sudo rigforge doctor` / `tune` / `apply` from any directory instead of `./rigforge.sh`. The script
  resolves itself through the symlink, so the repo (config.json, `util/`, the worker build) is still
  found. **Off by default** — setup makes no system-wide convenience change you didn't ask for.
  Best-effort and idempotent: it never fails a deploy, won't clobber a non-RigForge file already at that
  path, and `uninstall` removes it.
- **`tune` optimization target — raw hashrate vs. efficiency (#79).** `tune --efficiency` (or
  `TUNE_TARGET=efficiency`) ranks candidates by **hashrate-per-watt** instead of raw H/s — for power-cost
  or heat/PSU-constrained rigs. The variance gate (#63) carries over proportionally, and efficiency mode
  requires a power source (built-in RAPL or `TUNE_POWER_CMD`), falling back to `perf` with a warning when
  none is available. The chosen target is recorded in `rigforge-tune.json`. Default stays `perf`.
- **Periodic `autotune` target — `disabled` / `performance` / `efficiency` (#95).** The hands-off
  auto-tuner is now a single tri-state `autotune` key (advanced config only; **default `"disabled"`**).
  `"performance"` schedules a live tune for raw hashrate; `"efficiency"` schedules one for
  **hashrate-per-watt** — sampling watts over the same live window and ranking by H/s/W, extending the
  `tune --efficiency` target (#79) to the scheduled run. The target is baked into the systemd unit at setup
  so timer-driven runs optimize for what you chose; with no power source it falls back to `performance` and
  warns. `tune --history` shows the active target, and `apply` **reconciles the installed timer with
  config** (so changing the `autotune` target and running `apply` actually takes effect, not just shows the
  new value) and prints it. Legacy booleans still parse (`true` → `performance`,
  `false` → `disabled`); an unknown value hard-errors rather than silently disabling tuning.
  - **Re-tuning is event-driven.** Once the prefetch mode converges it's stable, so re-tuning happens when
    it actually matters: **`upgrade` re-tunes the new build** (the fastest knobs can shift between XMRig
    versions) once the rebuilt miner is live. The safety-net timer's default cadence is **monthly** — it
    only catches slow drift, so it doesn't churn the miner nightly to re-confirm a stable result. Override
    with `AUTOTUNE_ONCALENDAR`.
  - **Manual `tune` follows the same target.** A plain `tune` (or `tune --live`) now defaults its
    optimization target to the `autotune` config value, so "efficiency" means efficiency everywhere instead
    of the manual command silently optimizing raw hashrate. Override per-run with `--perf`/`--efficiency`.
    `tune` now **announces the target** at the start (`Optimization target: …`) and, run without `sudo`,
    **re-runs itself with `sudo`** (interactive only) instead of failing partway.
- **`doctor` BIOS/firmware advisory (#78).** `doctor` now reads what the booted OS exposes — board + BIOS
  version/date from `/sys/class/dmi/id`, the memory profile (rated vs. configured speed via `dmidecode`),
  and SMT state — and turns it into concrete, manual BIOS recommendations: enable **XMP/EXPO/DOCP** when
  RAM runs below its rated speed, and enable **SMT/Hyper-Threading** when it's off. Detect-and-recommend
  only — RigForge can't read or change BIOS setup variables from a running OS — so it's purely advisory
  and degrades gracefully when the probes aren't available.
- Hardware-aware tuning knobs: MSR verification & reservation-aware threads (#65, #66):
  - **MSR mod verification (#66):** `doctor` no longer just checks that the `msr` module loaded — it now
    confirms the prefetcher mod actually **applied**. It reads XMRig's own log line (`msr register values
    for "<preset>" … set successfully`) and, when `msr-tools` is present, reads the registers back with
    `rdmsr` and checks they hold the preset's values (verified against XMRig v6.26.0's table for
    `ryzen_17h/19h/19h_zen4/1Ah_zen5` and `intel`) — catching a write silently dropped by a hypervisor or
    kernel lockdown. `setup` now installs `msr-tools` so the check works out of the box.
  - **Opt-in `wrmsr` tuning knob (#66):** `tune` can sweep the MSR preset as a knob — `TUNE_WRMSR="true
    false"` (or a preset number) — applied per-bench (no reboot) and pinned to the winner only when it
    actually wins, like the other off-by-default knobs.
  - **Reservation-aware thread exploration (#65):** `tune` computes each candidate thread count's 2MB
    HugePage need (via the same `proposed-grub.sh` math `setup` uses) and flags any candidate that exceeds
    the current reservation as `hugepages_capped` in `rigforge-tune.json` — it ran *without* full
    huge-page backing, so its hashrate is a floor, not a fair reading. `tune` reports the capped thread
    counts and the documented resize path. `setup` now sizes the reservation for the **tuned** thread
    count (the pinned `cpu.rx`, or an explicit `RIGFORGE_THREADS=<n>`), so `setup` and `tune` stay
    consistent.
- Trustworthy tuning measurement & decisions (#62, #63, #64):
  - **Variance-aware acceptance (#63):** `tune` adopts a candidate only when its median beats the best by
    both the `TUNE_MIN_DELTA` floor **and** more than the combined sample-noise band (`TUNE_SIGMA` ×
    √(sd_cand² + sd_best²)), so jitter on noisy hardware can't trigger a phantom adoption. Each
    candidate's stddev is recorded in `rigforge-tune.json`. Applies to the hill-climb and grid searches.
  - **Thermal-throttle rejection (#62):** the default `--bench` window is already sustained (`TUNE_BENCH`
    10M ≈ minutes of load); `tune` now samples the effective CPU clock *throughout* each candidate's
    window and, if it dips below `TUNE_MIN_FREQ_MHZ` (default ~80% of max boost), flags the candidate as
    **throttled** in the log and never adopts it — so a thermally-throttled reading can't crown a config.
  - **Live A/B confirm (#64):** `tune --confirm` applies the winner, measures it live, then restores the
    previous config and measures that, and keeps the winner only if it genuinely wins live (else reverts
    and reports) — bridging the gap between offline `--bench` conditions and production.
- `doctor` now flags **hashrate-capping hardware** it can't fix but you can (#67): single-channel or
  slow RAM (parsed from `dmidecode`, run as root) and a power/boost-capped CPU clock (effective clock
  vs. max boost, checked while the miner is loaded) — since RandomX fast-mode is dataset-latency bound,
  these silently cost hashrate. Purely advisory, gated on tool/data availability, and degrades to a
  gentle note when `dmidecode`/sysfs aren't readable.
- Auto-tuning (#46, #54). `tune` searches for the fastest XMRig knobs for your CPU with an iterative,
  noise-aware coordinate hill-climb: starting from two seeds (XMRig's auto baseline and an educated
  guess) it sweeps the RandomX scratchpad prefetch mode, `cpu.yield`, and the RandomX thread count
  (`cpu.rx`, around L3 ÷ 2 MB), measures each candidate as the **median** of several `xmrig --bench`
  runs, adopts a change only when it beats the current best by a minimum margin (`TUNE_MIN_DELTA`), and
  stops when a full pass makes no gain (plateau). Every measured candidate is memoized so a combination
  is never benchmarked twice. The reboot-bound `1gb-pages` knob is swept only when 1G HugePages are
  actually reserved (otherwise skipped with a note). Results — every candidate with its samples, median,
  and optional watts/temperature for a hashrate-per-watt view — are logged to
  `<WORKER_ROOT>/rigforge-tune.json`; the winning knobs go to a separate `tune-overrides.json` that's
  merged into the generated config, so your `config.json` is never touched. `tune --live` measures
  against the running miner over steady-state API windows instead of `--bench`; `tune --clear` resets.
  Opt-in periodic live tuning via the `autotune` config key installs a systemd timer that runs `autotune`
  against the running miner, keeping a change only when it beats the baseline by a margin (else it rolls
  back).
- Auto-tuning robustness: `tune --bench` now **stops the miner service for the benchmark run** (and
  restarts it after, even on error) so readings aren't contended; the thread search is **SMT-aware**
  (tries the physical- and logical-core counts, not just an L3 ± window); `TUNE_SEARCH=grid` adds an
  exhaustive, local-optimum-proof search; `cpu.huge-pages-jit` and `randomx.cache_qos` are opt-in
  tunable knobs (`TUNE_HPJIT` / `TUNE_CACHEQOS`); and the default measurement is a steadier median of 5.
  `autotune` now compares a **median** of API samples and **merges** its prefetch change into existing
  overrides instead of overwriting them, so a prior `tune`'s thread count and `cpu.yield` survive. The
  default `TUNE_BENCH` is now `10M` (steadier, closer to sustained load — you tune once); `--bench` notes
  that it measures Monero's rx/0 and points other RandomX variants at `--live`; a pinned thread count
  carries a HugePages-resizing reminder; and `upgrade` nudges you to re-tune when saved tuning carries
  over to a new XMRig build.
- `backup` / `restore` commands (mirroring Pithead). `backup` snapshots the expensive, hard-to-recreate
  state — `config.json` + the tuning files (`tune-overrides.json`, `rigforge-tune.json`) — into a
  timestamped, owner-only `tar.gz` under `./backups`; `restore [-y] <archive>` puts it back (prompting
  before it overwrites). Recovers a worker after data loss without re-tuning, and rolls one machine's
  config + tuning across a fleet of identical machines. Tuning is CPU-specific, so it's only portable
  between identical CPUs.
- `uninstall` command: cleanly reverts every change setup made — removes the systemd service and
  logrotate policy, strips the HugePage/MSR lines from `fstab`/`limits.conf`/`/etc/modules`, reverts the
  managed GRUB kernel parameters, unmounts the 1G HugePage filesystem, and removes the worker
  build/logs (leaving `config.json`). Idempotent; prompts unless `--yes` (#12).
- Command surface: `apply`, `doctor`, `bench`, `status`, `logs`, `start`, `stop`, `restart`, `enable`,
  `disable`, and `version` subcommands alongside `setup`/`upgrade`/`help`. `doctor` is a read-only
  health check that verifies HugePages are reserved, the `msr` module is loaded, the CPU governor is
  `performance`, the service is active, and (from the XMRig log) that HugePages are 100% backed — with
  actionable hints. `apply` regenerates the config and restarts without rebuilding; `bench` runs a
  one-off `xmrig --bench` (#11, #45).
- The pool connection is now XMRig's native **`pools`** array, set directly in `config.json` — any
  port, TLS, and multiple pools for failover. Each entry needs a `host:port` `url`; other fields fall
  back to Pithead-friendly defaults — so the minimal config is a single
  `pools: [{ "url": "host:port" }]` (#21, #42).
- The rig's dashboard label is the pool `user` (defaults to the hostname); the API token follows the
  rig name so the Pithead `Bearer <rig name>` contract still holds. Two-tier config like Pithead: a
  minimal `config.json` (just a `pools` entry — everything else defaults) plus a
  `config.advanced.example.json` documenting every key and its default. The generated XMRig config is
  built entirely in-script — no template file and no `WORKER_CONFIG_FILE` key (#22, #23, #55).
- Dependency-free test suite, Ubuntu end-to-end container harness, and CI (#5).
- Test coverage gate (#68): `make coverage` measures line coverage of `rigforge.sh` +
  `util/proposed-grub.sh` via kcov (in a digest-pinned container, with a pinned static `jq`), and CI
  enforces both a committed **total floor** (`tests/coverage-floor.txt`, ratcheted up over time) and
  **patch coverage** of new/changed lines (`diff-cover` vs `main`) — self-contained, no external
  service. To credit black-box runs (not just sourced functions), the script's base directory is now
  overridable via `RIGFORGE_HOME` (defaults to the script's own dir, so a normal deploy is unchanged),
  letting the suite run the *real* `rigforge.sh` against a per-test sandbox instead of a copy. The CI
  `lint` job now runs `make lint` so its file list can't drift from the Makefile.
- Release smoke check (#61): `make smoke` (or `SMOKE_RUN_SETUP=1 make smoke`) runs the real worker
  through `xmrig --bench` — fully offline (no pool, wallet, or network) — as a manual, real-hardware
  pre-tag gate, passing only if a hashrate is reported and the run is clean. The unit/e2e suites stub
  XMRig and so can't prove the shipped binary actually starts and hashes; this does. `bench` now also
  fails loudly — surfacing the XMRig output — on `MEMORY ALLOC FAILED` or a config-parse error, not
  just on a missing hashrate. Documented as a required step in RELEASING.md; kept out of CI by design.
- Full real-hardware release e2e (`tests/e2e-real.sh` / `make e2e-real`), generalizing the bench smoke
  check: a phased pre-tag gate that runs the genuine deploy on a real Linux rig and asserts each step —
  `provision` (real deps + XMRig build + tuning + kernel tuning + service) → reboot → `verify` (doctor
  confirms HugePages/MSR/governor/service, `bench` produces a real hashrate, a short `tune` runs end to
  end) → `teardown` (`uninstall` + assert a clean revert). This is the "CI does all it can; the release
  gate does the rest for real" layer — it exercises everything the suites stub. Out of CI by design.
  Validated end-to-end on a real Ryzen 7800X3D rig, where it found and fixed two bugs the stubbed suites
  could never catch (#74, #75).
- Real macOS CI (#69): a `test-macos` job runs the suite on a macos-14 runner (and under Apple's bash
  3.2) instead of only simulating Darwin via stubs on Linux, plus a **native macOS e2e**
  (`tests/e2e/macos.sh` / `make test-e2e-macos`) that runs the real `rigforge.sh` end to end with only
  brew/git/cmake/make stubbed — exercising BSD `sed` (the donate.h patch), the macOS config profile,
  real `nohup`/PID-file process control, the real `launchctl` login agent (headless-tolerant), and BSD
  `tar`/`date` `backup`/`restore`.
- Headless-safe `setup`: dependency installation is non-interactive (an interactive `read` prompt aborted
  the run on a non-tty stdin under `set -e`) and passes `-o DPkg::Lock::Timeout` so a fresh-boot
  unattended-upgrades apt lock waits rather than fails (#74).
- `bench` / `tune --bench` work on real hardware: `xmrig --bench` prints its result then waits for
  Ctrl+C instead of exiting and block-buffers stdout, and the generated config redirected the result to
  a log file / would mine / served the API — so the measurement hung. The new `_xmrig_bench` helper runs
  xmrig against its own `--log-file`, waits for the `benchmark finished` line, then stops it (#75).
- Pinned, commit-verified XMRig build via `XMRIG_VERSION` / `XMRIG_COMMIT` (#18, #2).
- `upgrade` command and idempotent re-runs: re-running skips the (slow) recompile and service restart
  when the pinned XMRig is already built; old build archives are pruned so re-runs don't leak disk (#4).
- Every `config.json` field is validated before building, failing fast with a clear message: the pool
  `url` host (valid hostname / FQDN / IPv4 / bracketed-IPv6, no placeholders or metacharacters) and
  port (1–65535), `user`/`pass`/`ACCESS_TOKEN` character sets, the `keepalive`/`tls`/`enabled`
  booleans, `DONATION` (integer 0–100), and `HOME_DIR` (a clean absolute path) (#8).
- Build robustness: build output is captured to a logfile, an ERR trap names the failed step, and
  `make -j` is capped by available RAM to avoid OOM on low-memory hosts (#9).
- Pinned, checksum-verified `shellcheck` + `shfmt` formatting check in CI, plus a `make fmt` target (#6).
- Documented the Pithead worker-API contract (port 8080, read-only, token = rig name) in the docs (#24).
- Community-health files: SECURITY policy, CONTRIBUTING guide, issue/PR templates (#16).
- A `docs/` set (getting-started, hardware, configuration, operations, how-it-works, Pithead
  integration, FAQ) mirroring Pithead's structure; the README is slimmed to a quick-start that links
  out to it, and the release bundle now ships `docs/` (#25).
- Branded README header: a flame logo (`images/rigforge-mark.svg`, shared with the project website)
  and status badges (CI, license, platform, miner, companion), mirroring Pithead's header.
- `VERSION`, this changelog, `RELEASING.md`, and a tag-driven release pipeline that publishes a GitHub
  Release with `.zip`/`.tar.gz` deploy bundles, `SHA256SUMS`, and changelog-derived notes (#3, #36).

#### Changed

- **Live auto-tuning converges in one run.** Each `autotune` run **live-sweeps every prefetch mode**
  against the running miner and adopts the fastest (median measurement + a margin gate, else it keeps the
  current mode), converging in a single ~minutes-long pass. The safety-net timer fires **monthly** by
  default to catch slow drift; `AUTOTUNE_ONCALENDAR` changes the cadence and `AUTOTUNE_MODES` the modes
  swept. For a definitive all-knob sweep, run `tune`.
- **`status` and `logs` no longer prompt for sudo.** They're read-only — `systemctl status` is
  world-readable and the operator (in the `adm` group) can follow the service journal — so neither runs
  `sudo` anymore. The privileged verbs (`start`/`stop`/`restart`/`enable`/`disable`) still elevate as
  needed.
- Simplified the tuning docs for first-time users: `docs/operations.md` now leads with the one-time
  `tune` → `apply` path, a short "useful variants" table, and `tune --history`, with a pointer to
  `docs/how-it-works.md` for the rest. The search internals, the full `TUNE_*` environment-variable
  reference, and the power/efficiency and reservation-aware details moved to `how-it-works.md` (next to
  the mechanics they belong with), removing the duplication that made the section hard to follow.
- Repo readability polish: renamed `docs/tuning.md` → `docs/how-it-works.md` (matching the page title
  and every inbound link), the Linux container e2e `tests/e2e/run.sh` → `tests/e2e/linux.sh` (parallel to
  `tests/e2e/macos.sh`), and the `make test-stack` target → `make test-suite`. Added section banners + a
  table of contents to `rigforge.sh`, a suite index to `tests/run.sh`, and a `tests/README.md` mapping the
  test layers. Also fixed `make help`, which silently hid every target with a digit in its name
  (`test-e2e`, `test-e2e-macos`, `e2e-real`) — it now lists all ten. No behaviour change.
- CI now runs on Node-24 GitHub Actions: `actions/checkout` bumped to v6.0.3 (resolving the Node-20
  deprecation warning), with pinned `shellcheck` 0.11.0 and `diff-cover` 10.3.0. `util/proposed-grub.sh`
  now uses `#!/usr/bin/env bash` + `set -uo pipefail` and exact-match argument parsing, matching the rest
  of the repo. `make help` lists the targets.
- Hardened the `xmrig` systemd unit with defense-in-depth sandboxing (`NoNewPrivileges`,
  `ProtectSystem=full`, `PrivateTmp`, `ProtectControlGroups`, `LockPersonality`, `ReadWritePaths`
  scoped to the worker root) — chosen to not break the MSR mod, RandomX JIT, or HugePages. `memlock`
  is now scoped to the service (`LimitMEMLOCK=infinity`) and the mining user, instead of granted to
  every account via `*` (#13).
- Tuning: the generated XMRig config now relies on XMRig's cache-aware auto-detection (thread count,
  assembly path, MSR preset, NUMA) instead of matching CPU model names — fixing a wrong all-cores
  thread list on dual-CCD X3D parts (e.g. 7950X3D) — and sets dedicated-miner defaults (`cpu.yield:
  false`, `cpu.priority: 2`). Removed config keys XMRig silently ignores (the top-level `msr` object
  and `cpu.msr`); the MSR mod is driven by `randomx.wrmsr` (#43, #44).
- Generalized the project's language and config for any RandomX/XMRig pool: the docs and config lead
  with the generic worker use case rather than P2Pool specifically (#35).
- XMRig HTTP API on Linux is now read-only (`restricted: true`) while staying LAN-reachable, so
  Pithead can still read per-rig stats at `:8080` (#17, #7).
- Removed the `.local` / Avahi mDNS handling — point workers at an IP or DNS-resolvable hostname (#15, #14).
- `generate_xmrig_config` now builds the entire XMRig config from scratch with `jq`; the bundled
  `worker-config/example-config.json.template` and its `TEMPLATE_CONFIG` plumbing are gone, and
  `worker-config/` is dropped from the release bundle — one fewer file to keep in sync (#55).
- The full service surface — `start` / `stop` / `restart` / `status` / `logs` / `enable` / `disable` —
  now works on **macOS** (previously Linux-only). With no systemd there, `start`/`stop`/`status` manage
  XMRig as a background process tracked by a PID file; `enable`/`disable` install/remove a per-user
  **launchd LaunchAgent** (`~/Library/LaunchAgents/com.rigforge.xmrig.plist`) so the miner starts at
  login and restarts on crash. Once enabled, launchd owns the miner and the run verbs delegate to
  `launchctl`, so there's no competing process. After setup, macOS now points you at
  `./rigforge.sh start` instead of a raw `screen`/`xmrig` command.
- The macOS CPU profile now uses `cpu.priority: 2` (matching the Linux dedicated-miner default) instead
  of `5`. XMRig warns a priority above 2 can make the machine unresponsive, and macOS is a
  light-use/dev target — pinning it to the most aggressive level was inconsistent.
- The generated config now leaves `cpu.huge-pages-jit` at XMRig's upstream default (`false`) instead of
  forcing it on. XMRig documents the knob as only a "very small Ryzen boost" with "unstable hashrate" —
  not worth the jitter on a production rig (and it added noise to the `tune` search).
- Dropped `cpu.hwloc` from the generated config: it is **not** a recognized XMRig `cpu` JSON key (hwloc
  is enabled at build time via `WITH_HWLOC=ON` and used automatically), so emitting it was a silent
  no-op. No behaviour change — just a cleaner, fully-valid config.
- Docs: `apply` is now the documented path for applying a `config.json` edit (regenerate + restart) —
  a plain `setup` re-run regenerates the config but won't restart an already-built worker, so edits
  used to silently not take effect. Added a **Running on macOS** guide (what differs, how to launch the
  miner, which commands are Linux-only), a build-failure troubleshooting entry, and assorted accuracy
  fixes across the docs.

#### Fixed

- **`setup` re-run now applies your `config.json` edits (#109).** On a no-rebuild re-run, the regenerated
  config was written to the worker root instead of the build directory the service loads
  (`--config=$BUILD_DIR/config.json`), so an edit-then-`setup` silently kept mining the old config. setup
  now writes it where the service reads it, matching `apply` and the rebuild path.
- **A missing or failing `cpupower` can no longer wedge the miner (#109).** The performance-governor
  `ExecStartPre` is now best-effort (leading `-`); on VMs/cloud kernels with no active cpufreq driver — or
  distros that ship no `cpupower` — a failed governor-set no longer aborts startup into a `Restart=always`
  loop.
- **The first-run prompt validates the pool host before writing (#109).** A host-less URL like `:3333`
  used to pass the port check, get written, then fail `parse_config` — leaving a broken `config.json` that
  suppressed the prompt on the re-run. It's now rejected before anything is written.
- **The generated live config is written owner-only (`0600`) (#109).** It holds the pool/wallet and the
  HTTP API token, so a root `jq` redirect no longer leaves it world-readable.
- **`tune` no longer spuriously aborts mid-benchmark (and read 0 H/s).** `xmrig --bench` exits on its own
  when the benchmark finishes, so an unguarded `kill` of the (already-gone) process returned non-zero and,
  under `set -Eeuo pipefail`, fired the ERR trap **inside** the measurement subshell — aborting it before
  it returned the result. The symptom was a burst of `rigforge aborted while starting up (exit 1)` lines
  (one per `TUNE_ITERS` benchmark) and `measured 0 H/s` candidates. The kill is now guarded, so the result
  survives whether or not xmrig is still alive. A timing race, which is why it surfaced only on some hosts.
- **`doctor` no longer says "apply the items below" when there's nothing to apply.** The firmware/BIOS
  context line always promised "apply the items below in BIOS/UEFI", even when no XMP/EXPO or SMT
  recommendation followed (RAM already at its rated speed, SMT on). It now works out the recommendations
  first and says "no BIOS changes recommended" when everything's already optimal.
- **`setup` no longer prints a garbled CPU model.** Run as root, modern `lscpu` also emits a DMI-derived
  `BIOS Model name:` line (e.g. `…  Unknown CPU @ 4.2GHz`), and the unanchored `grep "Model name"`
  concatenated both — so every `setup` logged `Detected CPU: <model> <model> Unknown CPU @ 4.2GHz`.
  The model parse (and `doctor`'s) now anchor to `^Model name:`, showing just the clean model.
- **The periodic auto-tune no longer re-owns your files to root.** The `autotune` systemd timer runs as
  root with no `SUDO_USER`, so its post-run re-own was handing `data/worker` + `config.json` back to
  `root:root` on each run — undoing the operator-ownership fix and forcing `sudo` to edit `config.json`.
  The autotune service unit now bakes in `RIGFORGE_OPERATOR` (the operator captured at setup time) and
  the re-own honours it, so the timer hands files back to you. (The autotune `.service`/`.timer` are now
  rendered from templates in `systemd/`, alongside `xmrig.service.template`, instead of inline heredocs.)
- **`doctor` no longer aborts when run without `sudo`.** The RAM-layout probe runs `dmidecode` (root-only),
  so a non-root `doctor` made `dmidecode | awk` non-zero under `set -o pipefail` — tripping errexit and
  aborting the whole health check with a spurious "rigforge aborted" message right after the governor
  line. `_mem_summary` now always exits 0 (falling back to the "run as root" advisory), and `doctor`'s
  other optional probes (`rdmsr`, CPU clock, SMT) guard *inside* the command substitution so a missing
  sysfs file (e.g. on a VM) can't trip the trap either. Non-root `doctor` now completes cleanly.
- **`sudo` runs no longer leave root-owned files behind.** `setup`/`upgrade`/`tune`/`apply`/`restore`
  wrote the build, generated config, logs, and tuning files as root (and the first-run `config.json` was
  created root-owned), so an operator following the documented "edit `config.json` → `apply`" loop hit
  permission-denied and a non-`sudo` re-`setup`/`git clean` failed. Each command now hands the worker tree
  and `config.json` back to the invoking operator on completion.
- **A fresh `setup` no longer starts the miner before the mandatory reboot.** HugePages aren't reserved
  until the GRUB change takes effect on reboot, so the service is now **enabled** (not started) on a first
  install — it starts automatically after the reboot, instead of running degraded until then.
- `apply`/`tune` before `setup` now give a clear "no config — run setup first" message instead of
  "is not valid JSON"; the first-run prompt no longer aborts on a non-interactive stdin.
- **`tune` hashrate-per-watt was measured at idle (#81).** In `--bench` mode, watts were read *after* the
  benchmark finished and every `xmrig` child was killed — i.e. while the machine coasted back to idle —
  so `hs_per_watt` divided a loaded hashrate by idle power and couldn't rank candidates. Power is now
  sampled **under load and averaged over the window** (in both `--bench` and `--live`). Added a **built-in
  RAPL** reader (the CPU-package energy-counter delta — works on Linux as root with no `TUNE_POWER_CMD`),
  with `TUNE_POWER_CMD` kept as the instantaneous-watts override for IPMI / smart-plug / wall-AC sources;
  a single counter wrap is corrected. Documented that `hs_per_watt` is **relative within one method and
  machine** (RAPL = CPU package only; a smart plug = whole-wall AC), not an absolute or cross-rig figure.
- **Fail-closed worker-root resolution:** `uninstall`/`backup`/`restore` resolved `HOME_DIR` without the
  validation `parse_config` enforces, so a malformed or hostile `HOME_DIR` could flow into a privileged
  `sudo rm -rf`. The validation is now shared, and every consumer refuses an invalid `HOME_DIR`.
- **logrotate ownership:** the rotated `xmrig.log` is now recreated owned by the real operator
  (`SUDO_USER`), not `whoami` — which is `root` under `sudo ./rigforge.sh` and locked the operator out of
  a manual run.
- `compile_xmrig` removes any partial/stale clone before cloning, so a re-run after an interrupted or
  commit-mismatched build no longer aborts with "destination path already exists".
- `setup` no longer relies on `command -v` to decide whether a build *package* is installed (meaningless
  for `-dev`/meta packages) — it queries the package manager directly. The first-boot `jq` bootstrap now
  carries the same apt lock-timeout as the main dependency install (#74).
- GRUB configuration now **merges** the HugePage/MSR kernel parameters into the existing
  `GRUB_CMDLINE_LINUX_DEFAULT` instead of overwriting it, preserving other kernel params — a
  boot-safety fix (#19).
- The "run manually" hint pointed at a non-existent `--config` path; it now points at the build-dir
  config the systemd service actually uses (#20).
- `rigforge.sh` aborted under `set -u` when neither `SUDO_USER` nor `USER` was set (containers, cron,
  minimal CI); `REAL_USER` now falls back to `id -un` (#5).

</details>

[Unreleased]: https://github.com/p2pool-starter-stack/rigforge/compare/v1.4.0...main
[1.4.0]: https://github.com/p2pool-starter-stack/rigforge/releases/tag/v1.4.0
[1.3.0]: https://github.com/p2pool-starter-stack/rigforge/releases/tag/v1.3.0
[1.2.1]: https://github.com/p2pool-starter-stack/rigforge/releases/tag/v1.2.1
[1.2.0]: https://github.com/p2pool-starter-stack/rigforge/releases/tag/v1.2.0
[1.1.0]: https://github.com/p2pool-starter-stack/rigforge/releases/tag/v1.1.0
[1.0.1]: https://github.com/p2pool-starter-stack/rigforge/releases/tag/v1.0.1
[1.0.0]: https://github.com/p2pool-starter-stack/rigforge/releases/tag/v1.0.0
