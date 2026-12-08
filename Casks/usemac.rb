cask "usemac" do
  version "1.5.0"
  sha256 "d1f21deae4b1c857e1c3154b6f8363996ff8f781bf35a0add3864cf09f712923"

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
