cask "app-archiver" do
  version "0.5.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/martinrusetski/app-archiver/releases/download/v#{version}/AppArchiver-v#{version}.dmg"
  name "App Archiver"
  desc "Archive big apps and games with their data, and restore them exactly"
  homepage "https://github.com/martinrusetski/app-archiver"

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "App Archiver.app"
  binary "#{appdir}/App Archiver.app/Contents/MacOS/apparchiver"

  # Signed with an Apple Development certificate and not notarized, matching the DMG's instructions.
  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/App Archiver.app"]
  end

  uninstall launchctl: "com.martinrusetski.apparchiver.helper"

  # Archives stay wherever they were saved. This removes only App Archiver's own records and settings.
  zap trash: [
    "~/Library/Application Support/App Archiver",
    "~/Library/Caches/com.martinrusetski.apparchiver",
    "~/Library/HTTPStorages/com.martinrusetski.apparchiver",
    "~/Library/Preferences/com.martinrusetski.apparchiver.plist",
  ]
end
