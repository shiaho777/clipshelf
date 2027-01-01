cask "clipshelf" do
  version "2.0.0"
  sha256 "eea7c0d063e649b5559513dba536e034ea69c9a63ad8533807c4d2b1ed5a3966"

  url "https://github.com/shiaho777/clipshelf/releases/download/v#{version}/ClipShelf-#{version}.dmg"
  name "ClipShelf"
  desc "macOS menu bar clipboard history with rules and app-aware paste"
  homepage "https://github.com/shiaho777/clipshelf"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: ">= :ventura"

  app "ClipShelf.app"

  zap trash: [
    "~/Library/Application Support/ClipShelf",
    "~/Library/Preferences/com.nicebro.ClipShelf.plist",
    "~/Library/Caches/com.nicebro.ClipShelf",
    "~/Library/LaunchAgents/com.nicebro.ClipShelf.plist",
    "~/Library/Saved Application State/com.nicebro.ClipShelf.savedState",
  ]
end
