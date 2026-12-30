class Rigforge < Formula
  desc "Provision and run a tuned XMRig worker for RandomX mining"
  homepage "https://github.com/p2pool-starter-stack/rigforge"
  url "https://github.com/p2pool-starter-stack/rigforge/releases/download/v1.19.0/rigforge-v1.19.0.tar.gz"
  sha256 "429af53f592eeeba88aa9a608467f14b975d76042305a2379159777dff4310bc"
  license "MIT"

  depends_on "bash"
  depends_on "cmake"
  depends_on "flock"
  depends_on "hwloc"
  depends_on "jq"
  depends_on "libuv"
  depends_on "openssl@3"

  def install
    libexec.install Dir["*"]
    (libexec/".rigforge-package").write "brew\n"
    (bin/"rigforge").write_env_script libexec/"rigforge.sh",
      PATH:           "#{formula_opt_bin("bash")}:#{formula_opt_bin("jq")}:" \
                      "#{formula_opt_bin("flock")}:#{formula_opt_bin("cmake")}:" \
                      "#{HOMEBREW_PREFIX}/bin:$PATH",
      RIGFORGE_STATE: "#{var}/rigforge"
  end

  def caveats
    <<~EOS
      Installing does nothing to this machine. Configure and provision explicitly:
        mkdir -p #{var}/rigforge
        cp #{opt_libexec}/config.minimal.json #{var}/rigforge/config.json
        sudo "$(command -v rigforge)" setup
      The root-run units execute code from this user-writable tree, so any process running as
      you could edit what root later runs: on a Linux rig prefer the git or apt route.

      config.json, backups and data live in #{var}/rigforge and survive a brew upgrade, which
      replaces only the code in #{opt_libexec}. Coming from a release that kept config.json in
      the installed tree: run `rigforge backup` before upgrading and `rigforge restore` afterwards,
      or copy the old file to #{var}/rigforge/config.json. A running miner is never
      restarted automatically; run `sudo "$(command -v rigforge)" apply` yourself after reviewing the release notes.
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/rigforge --version")
  end
end
