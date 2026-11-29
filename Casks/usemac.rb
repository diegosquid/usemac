cask "usemac" do
  version "1.1.1"
  sha256 "def16c76ad3a845d4dc05f218e3787ee82ff3c5ddcc75f1fab515144e1c9161b"

  url "https://usemac.app/downloads/usemac-#{version}-arm64.dmg"
  name "UseMac"
  desc "Native macOS GUI and Chrome background automation for AI agents"
  homepage "https://usemac.app"

  livecheck do
    url "https://usemac.app/appcast.xml"
    strategy :sparkle, &:short_version
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "UseMac.app"
  binary "#{appdir}/UseMac.app/Contents/Helpers/usemac"

  zap trash: [
    "~/Library/Application Support/UseMac",
    "~/Library/Caches/app.usemac",
    "~/Library/HTTPStorages/app.usemac",
    "~/Library/Preferences/app.usemac.plist",
  ]
end
