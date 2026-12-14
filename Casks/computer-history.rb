cask "computer-history" do
  version "0.4"
  sha256 "7c875e0a06893b85b85f5de9b82bb12b4673af6fe6aada612c531377e8778820"

  url "https://github.com/squircles-llc/computer-history/releases/download/v#{version}/Computer-History-#{version}.zip"
  name "Computer History"
  desc "Records the screen and makes it searchable"
  homepage "https://github.com/squircles-llc/computer-history"

  depends_on arch: :arm64
  depends_on macos: :golden_gate

  app "Computer History.app"

  uninstall quit: "llc.squircles.computer-history"

  zap trash: [
    "~/Library/Application Support/llc.squircles.computer-history",
    "~/Library/Caches/llc.squircles.computer-history",
    "~/Library/HTTPStorages/llc.squircles.computer-history",
    "~/Library/Preferences/llc.squircles.computer-history.plist",
    "~/Library/Saved Application State/llc.squircles.computer-history.savedState",
  ]
end
