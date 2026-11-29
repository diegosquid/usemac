cask "usemac" do
  version "1.1.0"
  sha256 "d9724cdba3e392a058f87d426d2734888fe91e878bb83ca875e5e32dda9f5769"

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
