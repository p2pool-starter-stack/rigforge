class Rigforge < Formula
  desc "Provision and run a tuned XMRig worker for RandomX mining"
  homepage "https://github.com/p2pool-starter-stack/rigforge"
  url "https://github.com/p2pool-starter-stack/rigforge/releases/download/v1.19.0/rigforge-v1.19.0.tar.gz"
  sha256 "429af53f592eeeba88aa9a608467f14b975d76042305a2379159777dff4310bc"
  license "MIT"

  depends_on "bash"
  depends_on "flock"
  depends_on "jq"

  def install
    libexec.install Dir["*"]
    (libexec/".rigforge-package").write "brew\n"
    (bin/"rigforge").write_env_script libexec/"rigforge.sh",
      PATH:           "#{formula_opt_bin("bash")}:#{formula_opt_bin("jq")}:#{formula_opt_bin("flock")}:$PATH",
      RIGFORGE_STATE: "#{var}/rigforge"
  end

  def caveats
    <<~EOS
      Installing does nothing to this machine. For a new install, use a git clone for now, and
      do not upgrade from v1.19.0 or older yet: run `brew pin rigforge`. That upgrade deletes
      config.json and the backups, which those releases keep in the installed tree. Progress:
        https://github.com/p2pool-starter-stack/rigforge/issues/787
      The root-run units execute code from this user-writable tree, so any process running as
      you could edit what root later runs: on a Linux rig prefer the git or apt route.

      From the first release after v1.19.0, config.json, backups and data live in #{var}/rigforge
      and survive a brew upgrade, which replaces only the code in #{opt_libexec}.
      A running miner is never restarted automatically.
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/rigforge --version")
  end
end
