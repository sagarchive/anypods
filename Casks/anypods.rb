cask "anypods" do
  version "0.2.0"
  sha256 "bf6b5d6b82e7ecc7881ebe1e92400b7282bb0159db9f5b1153bb0a98d91115c4"

  url "https://github.com/sagarchive/anypods/releases/download/v#{version}/AnyPods-#{version}-macOS.zip"
  name "AnyPods"
  desc "Menu-bar controls for Bluetooth headphones: noise control, equalizer and battery"
  homepage "https://github.com/sagarchive/anypods"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"

  app "AnyPods.app"

  # Ad-hoc signed, not notarized yet: clear the quarantine flag so it opens without the right-click step.
  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-dr", "com.apple.quarantine", "#{appdir}/AnyPods.app"]
  end

  zap trash: "~/Library/Preferences/app.anypods.AnyPods.plist"
end
