# Getting Started

Install and tune an XMRig worker from a fresh machine. The `rigforge.sh` entrypoint and bundled `util/` helpers drive the
whole process, and most of it is automated.

> **TL;DR**
>
> ```bash
> cd /opt &&
> sudo git clone --branch v1.20.0 https://github.com/p2pool-starter-stack/rigforge.git &&
> cd rigforge
> sudo ./rigforge.sh
> ```
>
> Enter your pool URL and optional stratum password (an `.onion` pool also offers a SOCKS proxy override), let it build, and on Linux reboot once to apply the
> kernel tuning. The `xmrig` service starts automatically after the reboot.

---

## 1. Prerequisites

| Requirement | Recommendation |
|---|---|
| **Operating system** | **Ubuntu 24.04 is fully supported** (Ubuntu 22.04+ and Debian 12 also work). **macOS is best effort**: most of it works and some features are degraded (see [Running on macOS](operations.md#running-on-macos)); other Linux distros are courtesy. |
| **CPU** | 64-bit x86 with **AVX2** is strongly recommended for RandomX performance. More and faster cores mean more hashrate. |
| **RAM** | **~2.3 GB free** for RandomX fast mode (a 2080 MB dataset + 256 MB cache), plus ~2 MB of L3 cache per mining thread. **4 GB+** recommended. |
| **Privileges** | `root` for `setup` (it installs packages and tunes the kernel, so run it with `sudo`). Looking is free: `status` and `logs` never need root. |
| **Network** | The worker must reach your pool / stack host on its Stratum port (Pithead uses **3333**). LAN pools need no Tor; an `.onion` pool needs a Tor SOCKS proxy that you install and run yourself. |

> 📐 Full sizing guidance, including minimum vs. recommended specs and the per-CPU tuning profiles,
> is in **[Hardware Requirements](hardware.md)**. The **stack host** these workers connect to is sized
> separately in [Pithead's hardware guide](https://github.com/p2pool-starter-stack/pithead/blob/main/docs/hardware.md).

You don't need to install build dependencies yourself. RigForge installs the toolchain (`cmake`,
`libuv`, `hwloc`, …) for you on first run, and the Debian and Homebrew packages bring it with them. You only need `git` to clone the repo.

### Choose an install route

| Route | Pick it when | Who upgrades it | Tor |
|---|---|---|---|
| **apt** (Debian, Ubuntu) | A Linux rig that should track signed releases and stay current through the system's own updates ([not live yet](#install-with-apt-debian--ubuntu-on-linux)) | `apt upgrade rigforge`; the package owns the tree | [apt recipe](#running-the-install-routes-behind-tor) |
| **brew** (macOS best effort, Linuxbrew CLI only) | A macOS machine. Brew cannot do the root tuning | `brew upgrade rigforge`; never restarts a miner | [brew recipe](#running-the-install-routes-behind-tor) |
| **git or tarball** | You want the stronger trust anchor (the release tag, or `SHA256SUMS`), a pinned version, or the tree beside your config | You, by checking out the next tag, or the opt-in remote upgrade | `tor_socks5` |

| Action | apt | brew | git or tarball |
|---|---|---|---|
| Install | key and source below, then `sudo apt install rigforge` | tap and install below | [section 2](#2-get-the-code) |
| First run | `sudo rigforge setup` | `sudo "$(command -v rigforge)" setup` | `sudo ./rigforge.sh` |
| Upgrade | `sudo apt update && sudo apt upgrade rigforge` | `brew update && brew upgrade rigforge`; from v1.19.0 or older, [back up first](#upgrading-brew-from-v1190-or-older) | git: `sudo git fetch --tags && sudo git checkout vX.Y.Z`, then `sudo ./rigforge.sh upgrade` (no `sudo` before `git` in a clone that belongs to you). Tarball: [these steps](#upgrading-a-tarball-tree) |
| Hold | `sudo apt-mark hold rigforge` (undo: `unhold`) | `brew pin rigforge` (undo: `unpin`) | stay on your tag |
| Remove | `sudo rigforge uninstall` if you ran setup, then `sudo apt remove rigforge` | macOS: `rigforge disable`, then `rigforge stop`. Linux after setup: `sudo "$(command -v rigforge)" uninstall`. Then `brew uninstall rigforge` | Linux: `sudo ./rigforge.sh uninstall`. macOS: `./rigforge.sh disable`, then `./rigforge.sh stop` |
| Purge | `sudo rigforge uninstall` if you ran setup, then `sudo apt purge rigforge` | remove, then `brew untap p2pool-starter-stack/rigforge` and `rm -rf "$(brew --prefix)/var/rigforge"` | remove, then delete the directory, which takes `config.json` with it |

What each remove keeps: `apt remove` stops and disables the units `setup` rendered for the package and
keeps `/var/lib/rigforge` (config and state). `apt purge` deletes that directory too, including
`config.json`. From the first release after v1.19.0, `brew uninstall` removes the code and keeps
`config.json`, backups and data in `$(brew --prefix)/var/rigforge`; v1.19.0 and older keep them inside
the installed tree, which `brew uninstall` deletes, so
[back up and copy the archive out](#upgrading-brew-from-v1190-or-older) first. `rigforge uninstall` removes
the service and the system changes and keeps `config.json`.

**On macOS, stop the miner before you remove the code.** `uninstall` is Linux only, and neither
`brew uninstall` nor deleting a directory stops a miner or removes its login agent. `rigforge disable`
removes the agent that `rigforge enable` installed, and `rigforge stop` ends a miner started by hand. Run
both, without `sudo`, or the miner can keep running and start again at each login.

**Neither remove nor purge reverts system tuning.** `apt remove`, `apt purge` and `brew uninstall` leave
GRUB, HugePages, MSR, fstab, limits and sysctl as `setup` left them. Only `rigforge uninstall` undoes
them, and remove and purge delete the `rigforge` command, so run it first. If the package is already
gone, install it again, run `uninstall`, then remove it.

### Install with apt (Debian / Ubuntu on Linux)

> **The feed is not live yet.** Until the first signed release, the key URL below returns 404 and
> [`packaging/apt/fingerprint`](../packaging/apt/fingerprint) holds `pending-key-generation`, not a
> fingerprint. Use the git or tarball route until then.

apt accepts a signature from any key in the keyring file, so never install the downloaded file itself:
`gpg` and apt can read a crafted file differently. Import it into a throwaway keyring and write out only the
key pinned in [`packaging/apt/fingerprint`](../packaging/apt/fingerprint) on `main`, pasting that value as
`PINNED`. The key is installed only if the export holds exactly that one key:

```bash
PINNED=<the 40-hex value from packaging/apt/fingerprint>
tmp=$(mktemp -d)
curl -fsSL https://p2pool-starter-stack.github.io/rigforge/apt/rigforge.asc |
  gpg --homedir "$tmp" --batch --quiet --import
sudo install -d -m 0755 /etc/apt/keyrings
gpg --homedir "$tmp" --batch --export "$PINNED" >"$tmp/rigforge.gpg"
gpg --show-keys --with-colons "$tmp/rigforge.gpg" |
  awk -F: -v want="$PINNED" '$1=="pub"||$1=="sec"{n++} $1=="fpr"&&f==""{f=$10} END{ok=(n==1&&f==toupper(want)); print (ok?"MATCH":"MISMATCH"); exit !ok}' &&
  sudo install -m 0644 "$tmp/rigforge.gpg" /etc/apt/keyrings/rigforge.gpg
```

Anything but `MATCH` means stop: do not add the source, and delete any copy from an earlier attempt with
`sudo rm /etc/apt/keyrings/rigforge.gpg`.

Do not use `apt-key`. Then add the Deb822 source, which pins the key with `Signed-By`, and install:

```bash
printf 'Types: deb\nURIs: https://p2pool-starter-stack.github.io/rigforge/apt/\nSuites: ./\nSigned-By: /etc/apt/keyrings/rigforge.gpg\n' |
  sudo tee /etc/apt/sources.list.d/rigforge.sources >/dev/null
sudo apt update && sudo apt install rigforge
```

**A first install does nothing until you run `sudo rigforge setup`.** The package puts the release bundle
(without the developer notes under `docs/dev`) in the root-owned `/usr/lib/rigforge`, adds the one-shot
upgrade unit, and installs a `/usr/bin/rigforge` that runs it with `RIGFORGE_LIB=/usr/lib/rigforge` and
`RIGFORGE_STATE=/var/lib/rigforge` ([where files live](operations.md#where-files-live)). `setup` creates
`config.json`, the XMRig build and every other piece of state under `/var/lib/rigforge`; that directory
is root's, so run `backup` and `restore` with `sudo` too.

**Upgrades.** `apt upgrade rigforge` on a configured host queues the
[package upgrade](operations.md#upgrading-through-apt), which restarts the miner automatically after it
succeeds. On failure the previous build keeps running, except on a shared host, where the miner stops before
the build and stays stopped; `sudo rigforge status` and `sudo rigforge doctor`
show it, `journalctl -u rigforge-upgrade` has the log, and `sudo rigforge upgrade` retries. Defer upgrades
with `sudo apt-mark hold rigforge`.

### Install with Homebrew (macOS best effort, Linux extra)

The repository is its own Homebrew tap, installed by URL:

```bash
brew tap p2pool-starter-stack/rigforge https://github.com/p2pool-starter-stack/rigforge.git
brew install p2pool-starter-stack/rigforge/rigforge
```

**Installing is inert, and a first install does nothing until you run `rigforge setup`.** It puts a
`rigforge` command on your `PATH` (with `bash`, `jq`, `flock` and the tools that build the miner) and changes nothing else. Setup stays
explicit: copy `config.minimal.json` to `$(brew --prefix)/var/rigforge/config.json` (the formula's
caveats print the exact commands), then run `sudo "$(command -v rigforge)" setup` (the full path, because
sudo's `secure_path` may not include the Homebrew prefix). There is no service block, and
`brew upgrade rigforge` never restarts a running miner. From the first release after v1.19.0,
`config.json`, backups and data live in `$(brew --prefix)/var/rigforge` and survive an upgrade, which
replaces only the code. **v1.19.0 does not read that directory:** copy
`config.minimal.json` to `$(brew --prefix)/opt/rigforge/libexec/config.json` instead. Brew cannot do the root tuning (GRUB, HugePages, MSR): on Linux, that is
`rigforge setup`'s job, and Linuxbrew's user-owned prefix is not a safe place for code that root-run units
execute, so prefer the apt or git route on a Linux rig.

#### Upgrading brew from v1.19.0 or older

Those releases keep `config.json`, backups and data inside the installed tree, which `brew upgrade`
deletes. The tap gets a new release some time after it is published: run `brew update && brew info rigforge`
first, and go on only when it names a version newer than yours. On macOS, stop a running miner, copy `config.json` to the new location, back up, and copy the
archive out before upgrading:

```bash
rigforge stop
mkdir -p "$(brew --prefix)/var/rigforge" &&
  cp "$(brew --prefix)/opt/rigforge/libexec/config.json" "$(brew --prefix)/var/rigforge/" &&
  rigforge backup &&
  cp "$(brew --prefix)/opt/rigforge/libexec/backups/"rigforge-backup-*.tar.gz ~/ &&
  brew update && brew upgrade rigforge
```

Then restore, with `YYYYMMDD-HHMMSS` replaced by the name `backup` printed:

```bash
rigforge restore ~/rigforge-backup-YYYYMMDD-HHMMSS.tar.gz &&
  sudo "$(command -v rigforge)" setup &&
  rigforge start
```

`setup` rebuilds the miner, because the old build went with the old tree. If you had run `rigforge enable`,
run it again in place of `start`, so the login agent points at the new build.

On a Linux host that ran `setup` from brew, move to the apt or git route instead: releases after v1.19.0
refuse to run `setup` from the user-owned brew prefix unless you pass `--no-root-guard`. Take the backup
above, run `sudo "$(command -v rigforge)" uninstall`, install the other route and `restore` there.

### Upgrading a tarball tree

An unpacked release has no `.git` directory, so unpack the new release beside the old one and move your
config and tuning across. In the old directory, `sudo ./rigforge.sh backup` (without `sudo` in a tree that
belongs to you) prints the archive's path. `restore` and `upgrade` run as root, so unpack the new release in
a folder that root alone can change, such as `/opt`, with `vX.Y.Z` set to the new release:

```bash
cd /opt &&
  sudo curl -fLO https://github.com/p2pool-starter-stack/rigforge/releases/download/vX.Y.Z/rigforge-vX.Y.Z.tar.gz &&
  sudo curl -fLO https://github.com/p2pool-starter-stack/rigforge/releases/download/vX.Y.Z/SHA256SUMS &&
  sha256sum -c SHA256SUMS --ignore-missing &&
  sudo tar --no-same-owner -xzf rigforge-vX.Y.Z.tar.gz &&
  cd rigforge-vX.Y.Z &&
  sudo cp /path/to/old/config.json . &&
  sudo ./rigforge.sh restore /path/to/old/backups/rigforge-backup-YYYYMMDD-HHMMSS.tar.gz &&
  sudo ./rigforge.sh upgrade
```

Copy `config.json` first: `restore` keeps the `HOME_DIR` of the config already in place, and drops it when
there is none. If `upgrade` refuses because a non-root user could change the new tree, follow its message
([Privileges](operations.md#privileges)). If you set `add_to_path`, then run `sudo ./rigforge.sh` once,
because only `setup` repoints the `rigforge` command. Keep the old directory until the miner runs from the
new one.

### Running the install routes behind Tor

RigForge does not install or run Tor. It guarantees only that its own fetches can use a SOCKS5 proxy,
typically a local Tor client you run yourself, with no clearnet fallback. Package managers fetch on their
own, so each route needs its proxy set by you, and `socks5h` makes the proxy resolve names:

- **Before the first `setup`.** The first-run wizard writes only your pool, so on a rig that must not
  connect directly, create `config.json` yourself first, where your route reads it, with the proxy in it:
  `{"pools": [{"url": "YOUR_POOL_HOST:3333", "socks5": "127.0.0.1:9050"}], "tor_socks5": "127.0.0.1:9050"}`.
  `tor_socks5` sends `setup`'s package installs and the XMRig clone through the proxy, and the pool's
  `socks5` sends the miner's own connection there; leave `socks5` out only for a pool on your own LAN
  ([configuration](configuration.md#configuration-reference)). The exception is `jq`, which `setup` installs
  before it can read the file, so install it through the proxy first (on Linux, with the apt file below in
  place, `sudo apt update && sudo apt install jq`). In a clone that belongs to root, start with an empty
  file of your own: `sudo install -m 600 -o "$USER" /dev/null config.json`. Then fill it in without
  `sudo`. Do not run that command again later, because it empties the file.
- **apt.** Write `/etc/apt/apt.conf.d/90rigforge-tor` with the two lines
  `Acquire::http::Proxy "socks5h://127.0.0.1:9050/";` and `Acquire::https::Proxy "socks5h://127.0.0.1:9050/";`,
  then run the key `curl` above with `--proxy socks5h://127.0.0.1:9050`. apt fails when the proxy is down;
  it does not go direct.
- **brew.** Run `export ALL_PROXY=socks5h://127.0.0.1:9050` in the shell before the `brew` commands. It
  covers both the curl downloads and the git fetches behind `brew tap` and `brew update`.
- **git or tarball, and the rig's own fetches.** Set `"tor_socks5": "127.0.0.1:9050"` in `config.json`.
  `upgrade --check`, the XMRig clone and the remote-upgrade fetch use it, and a package install's
  `upgrade --check` too ([configuration](configuration.md#configuration-reference)). It does not reach
  the `git` commands you type, so save the proxy in the clone. Either clone with
  `cd /opt && sudo git clone -c http.proxy=socks5h://127.0.0.1:9050 --branch v1.20.0 https://github.com/p2pool-starter-stack/rigforge.git`,
  or in an existing clone run `sudo git config http.proxy socks5h://127.0.0.1:9050`. Your `sudo git fetch --tags` at
  each upgrade then uses it. In a clone that belongs to you, leave out `sudo` in both. For a tarball, add `--proxy socks5h://127.0.0.1:9050` to each `curl`.
- **Direct download fallback.** Where a package manager cannot be routed, fetch the release tarball and
  `SHA256SUMS` from the [releases page](https://github.com/p2pool-starter-stack/rigforge/releases) through
  the proxy (`curl --proxy socks5h://127.0.0.1:9050 -LO <url>`), then verify with
  `sha256sum -c SHA256SUMS --ignore-missing` before unpacking.

### Support matrix

| Platform | Support |
|---|---|
| Ubuntu 24.04 (amd64) | Full: apt, git and tarball routes, every feature |
| Ubuntu 26.04 | Full on the apt route when [#733](https://github.com/p2pool-starter-stack/rigforge/issues/733) ships |
| Debian 12, Ubuntu 22.04, other Linux | Courtesy; the git route works |
| macOS | Best effort, degraded: no root tuning (GRUB, HugePages, MSR), no systemd service; start the miner yourself |
| Linuxbrew | CLI only |

[Pithead](https://github.com/p2pool-starter-stack/pithead) is the companion product; RigForge works
against any RandomX Stratum pool without it.

---

## 2. Get the code

<!-- docs-replay:clone:begin -->

```bash
cd /opt &&
sudo git clone --branch v1.20.0 https://github.com/p2pool-starter-stack/rigforge.git &&
cd rigforge
```

<!-- docs-replay:clone:end -->

On Linux, clone with `sudo` into a folder that only root can change, such as `/opt`. `setup` installs
services that run this code as root, so from v1.20.0 on it refuses a clone in your home folder and names
the first path that fails ([Privileges](operations.md#privileges)). The clone belongs to root, so use `sudo` for `git`,
`backup`, `restore` and `support-bundle`. `setup` gives `config.json` to you, so you can edit it without
`sudo`. On macOS, clone into your home folder and leave out `sudo` before `git`.

Do not clone into `/tmp` or `/var/tmp`. The miner's unit sets `PrivateTmp=true`, which
hides both from the service, so with the default `HOME_DIR` (the worker lives
inside the checkout) a checkout under either path leaves `xmrig.service` unable to start
(systemd reports `226/NAMESPACE`).

Want to see exactly what setup would do to this machine before handing it root? The dry run
prints a numbered plan (missing packages, the GRUB diff, HugePages count, units) and changes
nothing — it doesn't even need sudo:

<!-- docs-replay:dry-run:begin -->

```bash
./rigforge.sh setup --dry-run
```

<!-- docs-replay:dry-run:end -->

Have your **pool URL** ready, a `host:port`. For a Pithead stack that's the stack machine's address
and its proxy port `3333` (e.g. `stack.lan:3333`); with Pithead you do **not** need a wallet, since the
stack handles payouts centrally.

> Mining to a public pool (SupportXMR, etc.) instead of Pithead? Public pools pay **you**, so they
> expect your Monero wallet address as the login (and usually a TLS port). First-run setup leaves the wallet and TLS fields for you, so afterwards set `pools[].user` to your wallet (and `tls`) and run
> `sudo ./rigforge.sh apply`. There's a copy-paste example in
> [Configuration › Connecting to a public pool](configuration.md#connecting-to-a-public-pool-supportxmr-etc).
> Otherwise your hashes credit the rig's hostname instead of you.

---

## 3. Run setup

<!-- docs-replay:setup:begin -->

```bash
sudo ./rigforge.sh
```

<!-- docs-replay:setup:end -->

`setup` is the default command and is safe to re-run. On a fresh machine it walks through:

1. **Dependencies.** Installs the build toolchain and runtime libraries for your OS.
2. **First-run config.** If there's no `config.json`, it asks for your **pool URL** and optional
   stratum password (Enter skips it). An `.onion` host also offers a SOCKS proxy override, defaulting
   to `127.0.0.1:9050`; install and run Tor yourself. It writes a minimal config. (You can also pre-create one; see
   [Configuration](configuration.md).)
3. **Build.** Clones and compiles XMRig from source, pinned to a known version/commit and patched to
   your `DONATION` level. Build output is captured to a logfile.
4. **Hardware tuning.** Detects your CPU and writes a matching XMRig config (NUMA, ASM, thread layout,
   MSR). See [How It Works](how-it-works.md).
5. **Kernel tuning (Linux only).** Configures **HugePages** (1 GB and 2 MB), MSR access, `hugetlbfs`
   mounts, and memlock limits. The GRUB change requires a **reboot**.
6. **Service.** Installs and enables the `xmrig` systemd service with a `cpupower` performance
   governor and log rotation.

Re-running `setup` is **idempotent**: it skips the (slow) recompile when the pinned XMRig is already
built, and it won't duplicate the kernel/limits edits. Later on, to apply a `config.json` edit use
[`apply`](operations.md#applying-configuration-changes); to redeploy a release and rebuild when its pin, compiled-minimum marker or binary checksum requires it,
use [`upgrade`](operations.md#upgrading-xmrig-check-out-the-new-release-and-redeploy).

**Optional: a `rigforge` command on your PATH.** Set `"add_to_path": true` in `config.json` and setup
installs a `rigforge` symlink in `/usr/local/bin`, so you can run it from any directory (`sudo rigforge
doctor`, `sudo rigforge tune`, …) instead of `./rigforge.sh`. It's **off by default**, so this guide
uses `./rigforge.sh` throughout. (`uninstall` removes the symlink.)

---

## 4. Reboot (Linux only)

To apply HugePages and the other kernel tuning, a reboot is **required** on Linux. The script tells
you when:

<!-- docs-replay:reboot:begin -->

```bash
sudo reboot
```

<!-- docs-replay:reboot:end -->

After the reboot the `xmrig` service starts automatically. (macOS needs no reboot.)

---

## 5. Verify it's mining

```bash
sudo systemctl status xmrig      # service should be active (running)
sudo journalctl -u xmrig -f      # live logs — watch for accepted shares
```

Confirm the optimizations applied:

```bash
sudo ./rigforge.sh doctor                       # the one-stop health check (HugePages, MSR, governor, …)
sudo ./rigforge.sh bios                         # guided BIOS checklist for what the OS can't set (XMP/EXPO, SMT, PBO)
grep Huge /proc/meminfo                         # HugePages_Total should be non-zero
grep -i msr data/worker/xmrig.log               # MSR mod applied (no errors)
```

`<WORKER_ROOT>` is `data/worker` inside the repo by default. If you see MSR errors, you may need to
**disable Secure Boot** in your BIOS/UEFI; see [Operations › Troubleshooting](operations.md#troubleshooting).

> **On macOS** the steps above (the `systemd` service and the HugePages/MSR checks) don't apply:
> there's no service and no kernel tuning. Start the miner yourself with `./rigforge.sh start` (then
> `status` / `logs` / `stop`); see [Operations › Running on macOS](operations.md#running-on-macos).

---

## 6. Connect to Pithead dashboard (optional)

Running a [Pithead](https://github.com/p2pool-starter-stack/pithead) stack? The dashboard discovers workers from the mining connection, but to show enriched stats (RigForge version, health probes, tune state, watchdog status), each rig's **sister API** must be enabled. If your worker appears in **Workers Alive** without these status chips, the sister API is off.

Enable it by adding an `api` block to `config.json`, with `ACCESS_TOKEN` set to your rig's pool `user` (the dashboard label):

```json
{
    "pools": [
        { "url": "your-stack:3333", "user": "garage-rig" }
    ],
    "api": "enabled",
    "ACCESS_TOKEN": "garage-rig"
}
```

Then, on the Linux rig, `sudo ./rigforge.sh apply` activates the sister API on `:8081` (the sister API is part of the Linux service install — a macOS dev build accepts the config but runs no API). Set `ACCESS_TOKEN` to match the rig name so Pithead can use `workers.api_auth: name` mode (the simplest setup). For other token strategies and the full API contract, see [Pithead Integration › Sister API](pithead-integration.md#sister-api-optional-8081).

---

## Next steps

- [Configuration](configuration.md): every config key, and how the XMRig config is generated.
- [Operations & Maintenance](operations.md): the command reference, logs, upgrades, troubleshooting.
- [Pithead Integration](pithead-integration.md): how the dashboard discovers and reads each worker.
