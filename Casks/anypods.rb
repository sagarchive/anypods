cask "anypods" do
  version "0.3.2"
  sha256 "5ef11d4dca766f64d3816ee7cdf929eb3d7243d1d4ec4f76d94959aba7111e1e"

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
