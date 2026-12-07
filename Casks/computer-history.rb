cask "computer-history" do
  version "0.1"
  sha256 "4e33d5b6f5558db9a867b77fd8636d40b07374bbe8732a6edee3cc57a48a30a0"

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
