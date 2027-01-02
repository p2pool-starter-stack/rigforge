# ADR 0004: How the Rust binary reaches rigs and the appliance

- **Status:** Accepted. Records the owner's ruling of 2026-11-17 (delivery channels; x86_64 required, aarch64 best effort), the decision #707 was waiting on, and Pithead's answer to the paired issue #710. **The delivery described here is deferred:** the release-side half was built in #708 and switched off again before any release used it. No published release carries a binary, and none will while Bash is the default (owner's decision of 2026-12-19), until #709 turns the delivery on; per-channel implementation stays with #731 (apt), the ports #711–#713 and #718, and pithead#4212. ADR 0003 took the 0003 number after #707 was filed, so this record is 0004.
- **Date:** 2026-11-29
- **Deciders:** RigForge owner + maintainer; appliance delivery decided with Pithead (pithead#4212).

## Context

RigForge is being ported to a Rust binary in pieces (#669: the API server #711, the control receiver's read path #712 and write path #713, the fetch layer #718). Today's binary only reports `--version`; every rig still runs the Bash CLI. Rigs install from a release tag (`git clone --branch vX.Y.Z`, docs lint #584) and upgrade by checking out a newer tag — by hand, or unattended through `control_upgrade` (ADR 0002). Neither path carries a Rust toolchain, and the appliance re-runs setup every boot on a read-only root and cannot build. So from the moment a ported piece becomes the default the rig needs the built binary from somewhere, and where it comes from was undecided — blocking every default flip and unit change (#707).

Three things moved since the issue was filed. The release workflow learned to build static, stripped musl binaries per tag — x86_64 gating the publication, aarch64 best effort — to stage them under `bin/` inside both release bundles, and to list every binary asset in `SHA256SUMS` by file name (#708; removed from the workflow for v1.20.0, see Status). The owner ruled on 2026-11-17 that DIY installs get the binary through apt, Homebrew or the release zip and that appliances get it through the appliance's own updater, with x86_64 required and aarch64 best effort. Pithead decided the appliance half — binary baked in at image build from the release assets, matching binaries through the appliance updater — and closed #710 on it (pithead#4212). [ADR 0003](0003-package-ownership-upgrade-authority-and-key-custody.md) already governs the package channels themselves: ownership and upgrade authority, key custody, signing scope, Tor. What was missing is the record for the binary itself: how it is delivered to each install route, what verifies it, and what may execute it. That is this ADR.

## Decision

### D1. Delivery per channel

| Channel | How the binary arrives | Trust path |
|---|---|---|
| Release `.zip`/`.tar.gz` (#708, off until #709) | Inside the bundle: `bin/rigforge-<tag>-<arch>-unknown-linux-musl` under a `bin/` dir at the top of the deploy tree | `sha256sum -c SHA256SUMS`, the same checksums-only posture as the bundle itself (SECURITY.md) |
| apt (#731) | Inside the `.deb` | The signed feed with the pinned fingerprint (ADR 0003 D3–D6); apt refuses to install from an index not signed by that fingerprint |
| Homebrew (#732, shipped) | The formula installs the release tarball — the bundle above — whose tree carries `bin/` from the first tag cut after #709 turns the delivery on | The formula pins the tarball's SHA256, generated from `SHA256SUMS`; on macOS the binary plays no role (D7) |
| git clone / remote upgrade | Not in the tree. Setup or upgrade fetches the tag's release asset and verifies it against that release's `SHA256SUMS` before first use (option b) | GitHub over TLS — ADR 0002 D5 — plus the binding and pairing rules of D2 |
| Appliance (RigForge-only rig role, and Pithead+RigForge) | Baked in at image build from the release assets after an `SHA256SUMS` check; a pin move delivers the matching binary through the appliance's own updater, on the same signed, Tor-only path as the rest of the update (pithead#4212) | The updater's own signature and Tor-only path; no boot-time fetch, no build |

Never built on the rig (option (c), excluded by the owner's constraint), never committed to the tag (option (a), see Alternatives).

### D2. What the verification proves

`SHA256SUMS` proves the artifact is byte-identical to what CI built from the tagged commit; it never proves origin, and the channel supplies that (GitHub + TLS on the git route and the bundle route, the pinned fingerprint on apt, the updater's own signature on the appliance), exactly as SECURITY.md already frames the bundles. Immutable releases and the tag ruleset (ADR 0002 D10, ADR 0003 D3) make the tag→asset binding trustworthy, so a binary verified against the tag's own `SHA256SUMS` cannot be a mix-and-match for a different tree. A binary is never executed on a root-run path before that verification, and a checksum failure is a failed upgrade, not a warning.

### D3. Tor path, no clearnet fallback

The binary and `SHA256SUMS` fetches run through the same fetchers every RigForge fetch uses (`util/fetch-proxy.sh`): `tor_socks5` routes curl and git through `socks5h://` so names resolve at the proxy, and the preflight refuses a fetch outright when the configured proxy is unreachable — refusing to fetch, with no direct fallback. The appliance carries the fail-closed `127.0.0.1:9050` default when the key is unset. A binary fetch never opens a different path than the tree fetch it belongs to: a rig that reaches GitHub only through Tor fetches the binary that way or not at all. apt and brew route as fixed by ADR 0003 D8; the appliance updater is Tor-only per pithead#4212.

### D4. Swap and rollback

The binary swaps with its tree as a pair. On the git route the order is: fetch to a temporary file → verify against the release's `SHA256SUMS` → install (root-owned mode 0755, moved into place atomically) → run the new tree's setup → health gate. The previous binary is kept until the gate passes, and a rollback restores the previous binary together with the previous tree, so a tree and a binary that never shipped together can never run. A failed fetch or verification ends the upgrade terminal — `failed`, the running tree untouched — in the posture #840 established for failed fetches. The other channels inherit their package manager's semantics: apt keeps the previous package installed and its previous build running on a failed upgrade (ADR 0003 D2); brew replaces CLI code only and never restarts the miner (ADR 0003 D2); an appliance never installs a binary that fails its checksum and keeps its previous RigForge version (pithead#4212).

### D5. Transition: last Bash-only tag → first Rust tag → back

The last Bash-only tag ships no binary and needs none. The first Rust tag carries no binary in its tree either: an upgrade into it is run by the previous tag's Bash code checking out the new tree, and the new tree's own setup/upgrade step then fetches and verifies the release asset (D1) before any root-run unit executes it. A rig reaches a Rust default only with a verified binary in place; if that fetch fails the rig stays on its previous tag with its miner mining. Coming back: the remote path refuses downgrades outright (monotonic anti-rollback, ADR 0002 D10), and a manual checkout of a Bash-only tag needs no binary — that tree's units never reference `bin/` — so the checkout is a complete rollback by itself.

### D6. Privilege rule

The binary is owned by root (uid 0) with mode 0755: not writable by any non-root user, group bits included. The root guard (`util/root-guard.sh`) extends to `bin/` the check it already applies to `rigforge.sh`, `util/` and `systemd/` — ownership and mode along the whole path chain — and a root-run unit refuses to install or exec a binary the check fails; the only exception stays the root guard's existing recorded allowance. Installs write it with `install -m 0755` and owner `0:0`, never in place over an executable path. Channels whose prefix cannot be root-owned — the Linuxbrew user prefix — stay CLI-only behind the root-owned-code guard (ADR 0003 D7), and macOS runs the Bash route anyway (D7).

### D7. Architectures (owner ruling)

Once the delivery is on, x86_64 is **required**: a release that cannot build x86_64 does not publish — the release job gates on that build. aarch64 is **best effort**: its build may fail without stopping the release, which then publishes without the asset with a warning, and an aarch64 rig treats the missing asset as a fetch failure — it stays Bash, or stays put. Release binaries are Linux-musl only; macOS, the primary Homebrew consumer, runs the Bash route.

## Alternatives considered

- **Commit the binaries to the release tag (option (a)).** Rejected: the git history carries every binary forever, source review drowns in artifacts, and a clone then holds an executable file that nothing verified — this ADR's rule is verify-then-exec.
- **Build on the rig (option (c)).** Excluded by the owner's constraint: rigs and the appliance must not need a Rust toolchain, and the appliance's read-only root re-runs setup every boot and cannot build. Listed for completeness.
- **GitHub Release assets only.** The state at filing, not a delivery: a clone at a tag cannot see an asset, which is why the git route needs D1's fetch-and-verify.
- **Boot-time fetch on the appliance.** Rejected: the updater keeps one signed, Tor-only update path for the whole appliance, and a boot-time fetch adds a network dependency to every boot. Pithead ruled bake-in at image build plus updater delivery (pithead#4212, closing #710).
- **Sign the binary like the apt feed.** Not now, and consistent with ADR 0003 D5: assets stay checksums-only and the binary inherits its channel's anchor. If a future ruling signs release assets, amend this ADR.

## Consequences

- **Built before this record:** #708 — per-tag static binaries staged in `bin/` and listed in `SHA256SUMS`, off until #709. In the tree: the formula pinning the tarball, and the feed workflow, which verifies against the pinned fingerprint once the feed is live.
- **Shipped with the dispatcher (#706):** the root guard checks `.rigforge-impl`, `bin` and `bin/rigforge-rs` before `setup`, `upgrade` and `control-upgrade` act as root. It does not check other names under `bin/`, and the pre-exec re-check is owed by the pull request that makes `setup`, `upgrade` or `control-upgrade` native (the verbs that run as root over that tree; see the Root guard section of `docs/dev/rust-port/PARITY.md`).
- **Still to implement:** the git-route fetch, verify and paired swap, landing with the port that flips a channel's default; the fetch-layer port (#718); the `.deb` contents (#731); the appliance bake-in, updater delivery and its Rust-default gate (pithead#4212).
- **The default flip is gated per channel.** No port flips a default on a channel that cannot yet deliver a verified binary.
- **Docs follow implementation.** SECURITY.md's "checksums play no role on that path" stays true of the git route until the fetch ships — no binary exists on it today — and its Release-integrity section gains the binary rule in the change that ships the fetch, with this ADR as its source.

## References

- Issues: #707 (this decision), #669 (port epic), #708 (release assets, off until #709), #710 (paired Pithead issue), #711–#713 and #718 (ports), #731/#732 under epic #778 (DIY channels).
- Cross-repo: pithead#4212 (appliance delivery), pithead#4013 (appliance updater).
- Precedent: [ADR 0002](0002-remote-worker-upgrade.md) (D5 trust model, D10 platform guarantees), [ADR 0003](0003-package-ownership-upgrade-authority-and-key-custody.md) (D1 package ownership, D2 package upgrade behaviour, D3–D6 custody and signing, D8 Tor, D9 support matrix).
- Code: `scripts/build-release-bundle.sh`, `.github/workflows/release.yml`, `util/fetch-proxy.sh`, `util/root-guard.sh`, `util/upgrade-check.sh`.
