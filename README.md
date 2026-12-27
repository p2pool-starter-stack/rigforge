<div align="center">

<img src="./images/rigforge-mark.svg" alt="RigForge" width="110">

# RigForge

<h3 align="center">Provision a hardware-tuned XMRig miner in one command</h3>

[![CI](https://github.com/p2pool-starter-stack/rigforge/actions/workflows/ci.yml/badge.svg)](https://github.com/p2pool-starter-stack/rigforge/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)
![Platform: Ubuntu 22.04+ / Debian 12](https://img.shields.io/badge/Platform-Ubuntu%2022.04%2B%20%2F%20Debian%2012-E95420?logo=ubuntu&logoColor=white)
[![Miner: XMRig](https://img.shields.io/badge/Miner-XMRig-F26822?logo=monero&logoColor=white)](https://github.com/xmrig/xmrig)
[![Companion: Pithead](https://img.shields.io/badge/Companion-Pithead-F26822)](https://github.com/p2pool-starter-stack/pithead)

RigForge provisions a tuned [XMRig](https://github.com/xmrig/xmrig) mining worker on a fresh
Ubuntu/Debian machine. It installs the toolchain, compiles XMRig from source, applies
kernel- and CPU-level tuning for RandomX hashrate, and runs it as a managed service. Point it at a
pool to start mining.

Support policy: **Ubuntu 24.04 is fully supported**. **macOS is best effort**: most of RigForge
works there and some features are degraded (no kernel tuning, no systemd service) — see
[Running on macOS](docs/operations.md#running-on-macos).

It works against any RandomX Stratum pool, and it's the companion miner for
[Pithead](https://github.com/p2pool-starter-stack/pithead). Connect as many RigForge workers as
you like to your stack's single endpoint.

</div>

> RigForge is not a custom miner. It compiles stock, upstream XMRig and wraps it in the setup,
> hardware tuning, and service management that are otherwise fiddly to get right by hand.

---

## ✨ What it does

**Sets up the rig:**

- Installs build dependencies (`cmake`, `libuv`, `hwloc`, …) and compiles a pinned, commit-verified
  XMRig from source.
- Tunes for the detected CPU: XMRig's cache-aware auto-detection (thread count, assembly path, MSR
  preset, NUMA), plus dedicated-miner defaults.
- Applies kernel and system tuning on Linux: topology-aware HugePages (1 GB and 2 MB), MSR access
  for hardware-prefetcher control, and `hugetlbfs` mounts + memlock limits.
- Runs XMRig as a `systemd` service on Linux, with a `cpupower` performance governor and log
  rotation.
- Asks for your pool URL and optional password on first run; an `.onion` pool also offers a Tor SOCKS proxy override.
- Is idempotent: re-running skips the recompile when the pinned XMRig is already built and never
  double-applies system tuning.

**Then keeps it running:**

- `tune` measures the fastest XMRig knobs on your actual hardware (live against the running miner,
  or offline) and keeps the winners; it can optimize for raw hashrate or hashrate-per-watt, and
  `autotune` in `config.json` re-tunes on a monthly schedule.
- An opt-in `watchdog` restarts a wedged miner (alive but hashing 0 H/s), and with `max_temp_c` set
  it stops the miner above that temperature and resumes once it cools.
- `doctor` health-checks HugePages, the MSR mod, the governor, the service, and the pool
  connection (the miner's own view of it); `doctor --json` emits the same checks for automation,
  while `status` shows live hashrate, pool, uptime, and shares.
- `bios` is a guided, resumable walkthrough of the BIOS/UEFI changes RigForge can't make itself
  (XMP/EXPO, SMT, PBO/Eco Mode), and re-verifies what took after the reboot.
- `stress --minutes 30` checks Linux stability after BIOS changes; `bench` checks the computed hash
  as well as speed, and offline tuning rejects candidates that fail verification.
- `backup` and `restore` snapshot your config and tuning; `support-bundle` collects a redacted
  tarball for bug reports; `completion` prints bash/zsh tab-completion.
- Running a [Pithead](https://github.com/p2pool-starter-stack/pithead) fleet? An opt-in,
  token-authenticated control port lets the dashboard apply config changes remotely (and, behind a
  second opt-in, trigger a RigForge upgrade) while `config.json` stays authoritative; a token with
  the update scope can also read the last update check from `GET /update/status` and stage an update
  intent with `POST /update` (an appliance rig hands it to its image updater; a DIY rig refuses it). See
  [Pithead Integration](docs/pithead-integration.md).
- `uninstall` removes the service and reverts every system change it made.

---

## 📊 Does it actually help?

RigForge automates upstream XMRig tuning. The benefit depends on the hardware and the starting
OS configuration.

The [historical benchmark report](docs/benchmarks.md) records live-mining observations on a Ryzen
7800X3D and an EPYC 7642. These are illustrative results, not measurements of the RigForge baked
into Pithead 2.0.0. Reported power and efficiency use **CPU-package RAPL**, not wall power; they
do not establish whole-system efficiency or temperature gains.

No percentage uplift is established here for the current candidate. Numeric launch claims require
the [candidate comparison protocol](docs/benchmarks.md#candidate-comparison-protocol) and a dated
report for the exact baked revision.

---

## 🚀 Quick Start

On the machine you want to turn into a miner:

<!-- docs-replay:quick-start:begin -->

```bash
git clone --branch v1.19.0 https://github.com/p2pool-starter-stack/rigforge.git
cd rigforge
chmod +x rigforge.sh
sudo ./rigforge.sh
```

<!-- docs-replay:quick-start:end -->

The script needs root to install packages and tune the system. First-run setup asks for your pool URL
and optional password. For an `.onion` pool it offers a validated SOCKS proxy override, defaulting to
`127.0.0.1:9050`; install and run Tor yourself. It writes a minimal `config.json`. On Linux, reboot
once afterward to apply the HugePages tuning;
the `xmrig` service then starts automatically.

> Mining to a public pool like SupportXMR? Point `url` at the pool and set your Monero wallet
> as the pool `user` (most pools also want their TLS port). See
> [Configuration › Connecting to a public pool](docs/configuration.md#connecting-to-a-public-pool-supportxmr-etc).
> With a [Pithead](https://github.com/p2pool-starter-stack/pithead) stack you need no wallet, just the
> stack's `host:3333`.

➡️ **Full walkthrough:** [docs/getting-started.md](docs/getting-started.md)

Installing from a [release download](https://github.com/p2pool-starter-stack/rigforge/releases)
instead of a clone? Verify the checksums first:

```bash
sha256sum -c SHA256SUMS --ignore-missing
```

See [SECURITY.md › Release integrity](SECURITY.md#release-integrity) for what this does and
doesn't prove — deploying from a git checkout at the release tag is the stronger anchor.

**Prefer `apt`?** Debian and Ubuntu installs can track releases through the project's signed apt
repository. Install the signing key and check its printed fingerprint against
[`packaging/apt/fingerprint`](packaging/apt/fingerprint) in this repository:

```bash
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://p2pool-starter-stack.github.io/rigforge/apt/rigforge.asc |
  sudo tee /etc/apt/keyrings/rigforge.asc >/dev/null
gpg --show-keys --with-colons /etc/apt/keyrings/rigforge.asc | awk -F: '/^fpr/{print $10; exit}'
```

The printed fingerprint must match the pinned one. Then add the Deb822 source and install:

```bash
printf 'Types: deb\nURIs: https://p2pool-starter-stack.github.io/rigforge/apt/\nSuites: ./\nSigned-By: /etc/apt/keyrings/rigforge.asc\n' |
  sudo tee /etc/apt/sources.list.d/rigforge.sources >/dev/null
sudo apt update && sudo apt install rigforge
```

`sudo apt upgrade rigforge` keeps the worker current and first-run setup is unchanged
(`rigforge --version` confirms the install). An upgrade of a configured host is queued outside dpkg and restarts the miner only after it succeeds; `apt-mark hold rigforge` defers it ([operations](docs/operations.md#upgrading-through-apt)). What the signature proves, and how the key is held,
is in [SECURITY.md › Release integrity](SECURITY.md#release-integrity). Until the first signed
release is published the feed URL is not live and the pinned fingerprint file is a placeholder.

---

## 📚 Documentation

| Guide | What's inside |
|---|---|
| **[Getting Started](docs/getting-started.md)** | Prerequisites, install, first-run setup, the Linux reboot, and verification. |
| **[Hardware Requirements](docs/hardware.md)** | Worker CPU / RAM / HugePages requirements and the per-CPU tuning profiles. |
| **[Benchmarks](docs/benchmarks.md)** | Historical stock-vs-tuned observations, CPU-package (RAPL) power only, not wall power, and the candidate comparison protocol. |
| **[Configuration](docs/configuration.md)** | Every `config.json` key and default, and how the XMRig config is generated. |
| **[Shared-host profile](docs/shared-host.md)** | Opt-in CPU and memory bounds for co-resident workloads. |
| **[Operations & Maintenance](docs/operations.md)** | The full command reference, service management, logs, upgrades, and troubleshooting. |
| **[How It Works](docs/how-it-works.md)** | What the script actually does: compile, HugePages, MSR, NUMA, governor, service. |
| **[Pithead Integration](docs/pithead-integration.md)** | The worker ↔ dashboard contract: discovery via `:3333`, the read-only API on `:8080` (plus the optional enriched sister API on `:8081`), and the token rules. |
| **[FAQ](docs/faq.md)** | Common questions, plus why RigForge vs. doing it by hand. |

Browse the full index at **[docs/](docs/README.md)**.

---

## 🛠️ Common commands

The everyday tasks, each a single command. There's a task-by-task cheat sheet in
[Operations › Common tasks](docs/operations.md#common-tasks).

```bash
# Change a setting — edit config.json first, then:
sudo ./rigforge.sh apply        # regenerate config + restart (no rebuild)

# Upgrade to a new release (your clone is pinned to a tag, so check out the new one):
git fetch --tags && git checkout vX.Y.Z && sudo ./rigforge.sh upgrade   # apply the release: regenerate config, reinstall units, restart

sudo ./rigforge.sh tune --now   # run a live tune now — keep the best prefetch mode
sudo ./rigforge.sh doctor       # health check: HugePages, MSR, governor, service, pool connection
./rigforge.sh logs              # follow live logs, no root needed (also: status; sudo for start / stop / restart)
sudo ./rigforge.sh              # provision (or re-provision) the worker — idempotent
```

See [Operations › Commands](docs/operations.md#commands) for the full reference.

---

## 🔒 Privacy & security

RigForge runs as root, so it's worth being explicit about what it does and doesn't do:

- No telemetry. No analytics, no version ping, no usage beacon. (`upgrade --check` queries the
  GitHub releases API, but only when you run it — nothing is scheduled and nothing else calls it.)
  The only outbound traffic is
  to *your* pool, to the pinned XMRig source on GitHub (cloned and commit-verified before building),
  to RigForge's own origin for an opted-in remote upgrade, and to your distro's package mirrors.
  `tor_socks5` routes the GitHub fetches (`upgrade --check`, the XMRig clone, the remote-upgrade fetch)
  through a SOCKS5 proxy; package installs stay yours to route. Explicit `bench --submit` and `bench --verify ID` also contact
  the upstream benchmark service; submission publishes hardware and performance information.
- The XMRig donation defaults to **0%**. Set `"DONATION"` to a nonzero percentage to support
  the XMRig developers. After the one-time build migration on upgrade, lowering it takes effect
  with `apply`, without rebuilding. Explicit values in `config.json` are preserved.
- Each worker exposes XMRig's HTTP API on `:8080` for the
  [Pithead](https://github.com/p2pool-starter-stack/pithead) dashboard. It's `restricted` (read-only,
  can't control the miner) and open by default (set `ACCESS_TOKEN` in `config.json` to require a Bearer token). It binds the LAN by default; if you mine solo or to a public
  pool you don't need it at all and can firewall the port off.

Full detail, and the exact `ufw` commands to lock down `:8080`, are in [SECURITY.md](./SECURITY.md).

---

## 🧪 Testing & development

RigForge ships a dependency-free test suite plus an opt-in container end-to-end run. Both mirror the
CI jobs, so `make test` locally is what CI checks.

```bash
make lint        # shellcheck + shfmt the script, utilities, and test scripts
make test        # lint + the dependency-free suite (runs on macOS or Linux, no Docker)
make test-e2e    # full end-to-end in disposable Linux containers (needs Docker)
make test-e2e-macos # native macOS e2e: real rigforge.sh, real launchctl/nohup/BSD tools (macOS only, best effort, not run in CI)
make coverage    # measure rigforge.sh + util coverage via kcov, enforce the floor (needs Docker)
make smoke       # release pre-tag gate (quick): real xmrig --bench proves the built worker hashes (manual)
make e2e-real    # release pre-tag gate (full): real build+tune+bench+doctor+uninstall on a rig (root)
```

**What `make test` covers.** It sources `rigforge.sh` and exercises its functions in isolation, with
every external/privileged command (`git`, `make`, `cmake`, `sudo`, `systemctl`, `modprobe`,
`apt-get`, …) and all hardware detection (`uname`, `lscpu`, `sysctl`, `nproc`, `hostname`) replaced by
fakes on `PATH`. Because the hardware is faked, one run on any machine simulates every supported
platform. It asserts the generated XMRig config for EPYC / Ryzen X3D / generic-Linux inputs and the
best-effort macOS path, plus config parsing, `DONATION` validation, host resolution, and a full stubbed
deployment run (executed twice to prove idempotency).

**What `make test-e2e` adds.** It runs the *real* `rigforge.sh` end-to-end inside a throwaway
`ubuntu` container (RigForge's documented Linux target, `linux/amd64`), against a real, disposable
`/etc`. This validates the Linux-only deploy path with genuine tools (GNU `sed`, `envsubst`, the
`fstab`/`limits`/GRUB edits and their idempotency) which can't run natively on a macOS host. Only the
heavy XMRig compile and the package install are stubbed. `make test-e2e` fails when no container runtime is reachable; `make ci` skips it locally and hosted CI treats it as a failure.

No XMRig binary is compiled by the tests; the heavy native build is stubbed. The suite asserts the
*orchestration* (clone → patch `donate.h` → cmake → make) and the generated configuration instead.

**`make coverage`** measures line coverage of `rigforge.sh` + the shell helpers in `util/` by running the
suite under [kcov](https://github.com/SimonKagstrom/kcov) (in a digest-pinned container, since kcov is
Linux/ptrace based). The black-box tests run the *real* script against a sandbox via `RIGFORGE_HOME`
and the sandbox overrides (system paths, `XMRIG_VERSION`, `XMRIG_COMMIT`, `API_CMD`, `RIGFORGE_BIN`), which `rigforge.sh`
honours only with `RIGFORGE_TEST_OVERRIDES=1`; the Makefile exports it, so run a single test file as
`RIGFORGE_TEST_OVERRIDES=1 bash tests/<file>.sh`. Coverage passes it into the kcov container,
so both the sourced functions and the command-dispatch paths are credited. CI enforces two gates: a
committed **total floor** ([`tests/coverage-floor.txt`](tests/coverage-floor.txt), ratcheted up over
time) and, the important lever, **patch coverage** (`diff-cover` against the PR's base branch,
normally `develop`) so new/changed lines must be tested. Neither needs an external service.

**`make smoke`** closes that gap at release time. Because the suites never compile or run XMRig, they
can't prove the shipped binary actually starts and hashes. `make smoke` benches a real worker
(`xmrig --bench`, fully offline) on a real rig and passes only if a hashrate is reported and the run is
clean. It's a manual, Linux-only-for-full-effect pre-tag gate, not a CI job. See
[RELEASING.md](./RELEASING.md).

For how RigForge is versioned and released, see [RELEASING.md](./RELEASING.md) and
[CHANGELOG.md](./CHANGELOG.md).

---

## 🤝 Donate

If RigForge saved you time and you'd like to support it, donations to this XMR wallet (the
maintainer's wallet, separate from XMRig's own dev donation) are appreciated:

```text
486aGn4qhH1MkaASjnEWMDN7stD1SVtPF5fvihmjffeBE5ACL1u1jU95KxiqmoiaPZMexi4R4W11MLXut66XWVVF8wjAE5R
```

---

## 📝 License

Provided "as-is" under the [MIT License](./LICENSE).

RigForge itself is MIT; [XMRig](https://github.com/xmrig/xmrig) is GPLv3. RigForge clones and
compiles upstream XMRig source on your own machine and redistributes no XMRig binaries.
