cask "tokometer" do
  version "1.5.4"
  sha256 "d8d8d58a2a928caa68bd552c78908f9d93ceb1e5721275d0781bd8085dfb78d4"

  url "https://github.com/ryan-flow/tokometer/releases/download/v#{version}/Tokometer-#{version}.zip"
  name "Tokometer"
  desc "Menu bar app showing tokens per second for Claude Code, Codex, GitHub Copilot, Antigravity, OpenCode, Grok Build, pi and OMP"
  homepage "https://github.com/ryan-flow/tokometer"

  depends_on macos: :sonoma

  app "Tokometer.app"

  uninstall quit: "io.github.dzeveckij.tokometer"

  zap trash: [
    "~/Library/Application Support/Tokometer",
    "~/Library/Preferences/io.github.dzeveckij.tokometer.plist",
  ]

  caveats <<~EOS
    Tokometer is not notarized. If macOS refuses to open it, run:
      xattr -dr com.apple.quarantine #{appdir}/Tokometer.app
  EOS
end
