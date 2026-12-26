<div align="center">

# AnyPods

**Native macOS controls for any Bluetooth headphones.**
Noise control, equalizer, battery and routing in the menu bar and at the notch, for headphones macOS has no controls for.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black) ![Apple silicon and Intel](https://img.shields.io/badge/Apple%20silicon%20%2B%20Intel-universal-black) ![Swift 6](https://img.shields.io/badge/Swift-6-black) ![License MIT](https://img.shields.io/badge/license-MIT-black)

<img src="Assets/screenshots/settings-light.png" alt="AnyPods Settings and EQ window" width="760">

</div>

Headphone makers ship their controls in phone apps. On a Mac you get a volume slider and nothing else. AnyPods talks to the headphones directly over Bluetooth, so noise cancelling, transparency, the equalizer and the rest are one click away in the menu bar, with no phone and no account.

It is a menu-bar app: no Dock icon, no window until you ask for one.

## What you get

| | |
|---|---|
| **Menu-bar panel** | Noise mode, battery (left bud, case and right bud for earbuds), equalizer, ULT mode, spatial audio and output switching. Controls your headphones don't report are left out. |
| **Notch pill** | Grows out of the notch when headphones connect, with the noise modes one click away. It also shows up when a button on the headphones changes something. |
| **Case-open card** | With no other headphones connected, open the case of your earbuds and their battery appears, with a Connect button. Headphones in pairing mode get a Pair button (not yet tried with a real headset). |
| **One equalizer** | Flat, Bass, Warm, Vocal and Bright mean the same curve on every headphone with adjustable bands, fitted to its own frequencies and range. Drag any band and it becomes your Custom curve, saved per headphone. The maker's own presets sit in a separate menu. |
| **Settings & EQ** | The full equalizer, button and touch remapping, multipoint devices, scenes (noise mode and sound settings saved for one-tap recall), low-battery alerts, preferences and a diagnostics log. |
| **Stays out of the way** | With nothing connected the menu-bar icon hides (you can turn that off). Controls are ready about a second after connecting, and nothing is written to the headphones until you change something. |
| **Any Bluetooth headset** | Output switching, battery where macOS can read it, and *Stereo audio lock*, which stops macOS dropping to call-quality audio when the Mac mic is in use. |

<p align="center">
  <img src="Assets/screenshots/panel-light.png" alt="Menu-bar panel with realme earbuds, light" width="260">
  &nbsp;
  <img src="Assets/screenshots/panel-dark.png" alt="Menu-bar panel with Sony headphones, dark" width="260">
</p>

<table align="center">
  <tr>
    <td valign="top">
      <img src="Assets/screenshots/pill.png" alt="Notch pill, expanded" width="330"><br>
      <img src="Assets/screenshots/pill-case.png" alt="Case-open card with earbud and case battery" width="330">
    </td>
    <td valign="top">
      <img src="Assets/screenshots/pill-transparency.png" alt="Notch pill after a noise-mode change" width="330"><br>
      <img src="Assets/screenshots/pill-ult.png" alt="Notch pill after an ULT change" width="330">
    </td>
  </tr>
</table>

*Screenshots use demo data (`ANYPODS_DEMO=1`), not a real device.*

## Supported headphones

Support is per protocol, and each row says how far it has been tested. If you have one of these and it works (or doesn't), please say so in an issue.

| Headphones | Status | Controls |
|---|---|---|
| **Sony WH-ULT900N (ULT WEAR)** | Core controls tested on hardware; Stage 1 controls awaiting hardware test | Tested: noise cancelling / Transparency / Off, Transparency level, Focus on voice, EQ presets, ULT Power Sound, battery, button notifications, NC/AMB button preset. Newly implemented (pending hardware check): dynamic EQ band/step discovery, custom curve, other button/touch presets, multipoint and source switching, wear auto-pause, Speak-to-Chat, Auto Power-Off, LDAC/DSEE, Safe Listening |
| **Other Sony headphones on Sony's current protocol** (newer WH and WF models) | Expected to work, untested | Whatever the model reports. Controls it does not answer are simply not shown |
| **Sony WH-1000XM4 and older** | Not supported yet | Likely use Sony's older protocol. Falls back to the universal controls below |
| **Nothing and CMF** | Implemented from protocol analysis, untested on hardware | Noise control, battery, low-latency mode, EQ (presets, 3-band, 8-band), touch gestures, wear detection, multipoint, Ultra Bass, spatial audio, LDAC, find my buds. Only what the headset answers for is shown |
| **realme Buds Air 5 Pro** (related realme buds may work) | Partly tested on hardware | Tested: battery, noise cancelling / Adaptive / Transparency / Off, game mode, case-open card. Awaiting hardware check: noise cancelling strength by ear, EQ presets and custom EQ, Dynamic Bass, touch remapping, multipoint, LDAC, spatial audio |
| **Bose (QuietComfort and others on BMAP)** | Implemented from protocol analysis, untested on hardware | Battery, noise modes, EQ, button mapping, multipoint. Newer models make Bose require a cloud sign-in for some writes (name, multipoint toggle, auto-off); AnyPods reports those as needing sign-in and does not attempt it |
| **Sennheiser (MOMENTUM, ACCENTUM and others on GAIA)** | Implemented from protocol analysis, untested on hardware | Battery, noise control, EQ, touch remapping, wear detection, auto power-off, multipoint |
| **JBL (Harman protocols)** | Implemented from protocol analysis, untested on hardware | Battery, noise modes, EQ, touch gestures, multipoint |
| **Samsung Galaxy Buds** | Discovery only | Control lives in per-model plugin apps we do not have, so Buds are listed but not controlled |
| **Apple AirPods and Beats** | macOS controls them | Listed with battery. AnyPods links to System Settings for Spatial Audio and the rest |
| **Everything else** | Universal controls only | Output switching, battery where macOS can read it, Stereo audio lock. Volume stays on the Mac's own keys, as macOS applies it only while audio plays |

Where a row says untested, the driver was built from analysis of the vendors' own apps and checked against simulated headsets, never a real one. If you own one of these, running it with `ANYPODS_DEBUG=1` and sending the trace is the most useful thing you can do. Destructive commands (factory reset, firmware update, calibration) are blocked in every driver.

## Install

The `main` branch is ahead of the latest release. The case-open card, the shared equalizer and the realme fixes are there if you [build from source](#build-from-source).

### Homebrew

```bash
brew tap sagarchive/anypods https://github.com/sagarchive/anypods
brew install --cask anypods
```

Update with `brew upgrade --cask anypods`, remove with `brew uninstall --cask anypods`. The app is not notarized yet, so the cask clears macOS's quarantine flag for you after installing.

### Download

1. Download **`AnyPods-<version>-macOS.dmg`** (or the `.zip`) from the [Releases](../../releases) page.
2. Open the disk image and drag **AnyPods** to **Applications**. (With the zip, unzip it and drag the app across.)
3. The app is signed ad hoc, not notarized, so the first launch needs one extra step. **Right-click the app, choose Open, then Open again.** (Or run `xattr -dr com.apple.quarantine /Applications/AnyPods.app` once.)
4. Allow Bluetooth when macOS asks.
5. Look for the headphone icon in the menu bar.

Requires macOS 14 or later. The build is universal (Apple silicon and Intel). Only Apple silicon has been tested.

Verify a download: `shasum -a 256 <file>` should match the `.sha256` file next to it on the Releases page.

### Using it

- **Click the menu-bar icon** for the panel. The icon appears when headphones connect and shows the battery level (both behaviours are in Settings).
- **`⌃⌥N`** cycles noise modes from anywhere. **`⌃⌥H`** shows the pill.
- **Settings & EQ** opens from the panel footer, the pill's arrow button, or `⌘,`.
- Connecting headphones shows the pill. The window never opens by itself.

### On Android TV

AnyPods for TV brings the same cards and controls to Android TV, Google TV and Fire TV, driven with the remote. It is new and **has not been tried on a real TV or with real headphones yet**, only on emulated ones (see [below](#how-the-tv-app-is-tested)).

<p align="center">
  <img src="Assets/screenshots/tv-controls.jpg" alt="AnyPods on a TV: earbud batteries on the left, noise control and equalizer on the right" width="640">
</p>
<p align="center">
  <img src="Assets/screenshots/tv-card.jpg" alt="Card over another app: realme Buds Air 5 Pro, ready to pair with this TV" width="400">
</p>

- **Cards over any app.** Headphones in pairing mode get a Pair button, an opened case shows its battery. A card takes the remote only while it has a button, and Back closes it.
- **Controls** for Sony headphones on the current protocol and realme earbuds, the same as in the table above: noise control, equalizer and sound profiles, button remapping, multipoint and the rest. Nothing, Bose, Sennheiser and JBL are not in the TV app yet.
- **Everything else** gets cards, pairing and, where Android knows it, the battery.

There is no release yet. [Build it](#build-from-source), or take `anypods-tv` from the latest *Android TV* run under Actions, and install it with `adb install tv-release.apk`. Builds from Actions are signed with a throwaway key, so uninstall the old one first.

| TV | Works? |
|---|---|
| Android TV and Google TV, Android 7.1 and later | Yes |
| Fire TV with Fire OS 6, 7, 8 or 14 | It should, on the same Android versions. Not tried |
| Fire TV Stick 4K Select, HD (2026), 4K (2026) and later | No. They run [Vega OS](https://developer.amazon.com/apps-and-games/build/fire-tv), which has no Android apps |
| Set-top boxes from TV providers | Only if the box lets you install your own apps. Many do not |

Things to know:

- **Cards need a permission** the app asks for on first start. Some TVs, among them Android 9, have no screen for it. Then run this once from a computer: `adb shell "appops set dev.anypods.tv SYSTEM_ALERT_WINDOW allow; appops write-settings"`. Without the permission, cards show as short text messages.
- **Up to Android 11** apps may only look for Bluetooth headphones with the location permission and location switched on. AnyPods never reads your location.
- **On a few TVs Google shows its own pairing card** (Chromecast with Google TV, Google TV Streamer and Onn 4K Plus, for example). AnyPods' own starts switched off there.
- **Your TV may ask once more** before it pairs, and may not let apps connect or disconnect paired headphones. AnyPods then opens the TV's settings.

## Privacy

Everything stays on your Mac or TV. AnyPods makes no network requests and has no account, analytics or telemetry. It reads your paired Bluetooth devices and talks to the ones you use. See [PRIVACY.md](PRIVACY.md).

## Build from source

Requires macOS 14 or later and a Swift 6 toolchain. The Command Line Tools are enough. Xcode is only needed to notarize.

```bash
swift test                      # protocol and driver tests, no hardware needed
swift run AnyPods               # ANYPODS_DEMO=1 shows the full UI with canned data
./Scripts/package-app.sh        # dist/AnyPods.app plus a .zip, a .dmg and their checksums (universal)
```

With only the Command Line Tools, `swift test` can fail on a missing `TestingMacros` plugin. Use:

```bash
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

The TV app needs JDK 17 or later and the Android SDK:

```bash
cd android
./gradlew :core:test                                   # protocols and pairing logic, on any computer
./gradlew :tv:assembleRelease                          # tv/build/outputs/apk/release/tv-release.apk
python3 ci/tv_test.py tv/build/outputs/apk/debug/tv-debug.apk      # walks through the app on a connected TV or emulator
```

Handy environment variables while developing:

| Variable | Effect |
|---|---|
| `ANYPODS_DEBUG=1` | Trace the connection and every Bluetooth frame on stderr |
| `ANYPODS_DEMO=1` | Run with demo devices, no hardware |
| `ANYPODS_DEMO_BUDS=1` | With the above, demo earbuds instead of over-ear headphones |
| `ANYPODS_SNAPSHOT=<dir>` | Render every surface to PNG (light and dark) and exit |
| `ANYPODS_OPENWINDOW=<seconds>` | Open Settings & EQ after a delay |

## How it works

- **`AnyPodsCore`** is portable Swift 6: the device and capability model, bundled JSON model profiles (`Sources/AnyPodsCore/Resources/`), wire-format codecs and protocol drivers for Sony, Nothing, realme, Bose, Sennheiser and JBL. Drivers are tested against simulated headsets, including late-applying writes and button-press notifications.
- **`AnyPodsMac`** is the SwiftUI and AppKit app: Bluetooth discovery, registry-driven driver attachment, Classic RFCOMM and CoreBluetooth BLE GATT transports, CoreAudio, the status item and panel, the notch pill and the Settings window.
- A driver asks the headphones what they support at connect and builds the UI from the answer, so a control only appears when the headphones answered for it.
- Nothing is written at connect. Every write is read back and checked before the UI settles.
- Power: no polling and no repeating timers. A refused control channel is retried five times over about a minute and a half, then left until you connect, wake the Mac or open the panel. Headphone adverts (for the case-open and pairing cards) are listened for only while pop-ups are on and no headphones are connected, never during sleep or in Low Power Mode. While other Fast Pair headphones are in range, that listener restarts every 15 to 30 seconds (every 2 for half a minute after a nearby case opens or closes); with none in range it only waits.
- `anypods-sdpdump "<name>"` prints a paired headset's Bluetooth services, read-only. It is the first thing to run when adding a model.
- `anypods-nearbyprobe` measures what the pop-up cards depend on (advert timing, signal strength, how long a search takes) with a headset in pairing mode next to the Mac. Read-only.

### How the TV app is tested

`android/core` is a Kotlin copy of the Fast Pair, Sony and realme code, because many TV boxes are too small and too old for a Swift runtime. Three things keep it honest, all on every push:

- **Same bytes.** `AndroidConformanceTests` records whole conversations between the Swift drivers and simulated headsets, and what every Swift parser makes of damaged packets. The Kotlin code has to reproduce those files byte for byte. After a deliberate protocol change, regenerate them with `ANYPODS_WRITE_CONFORMANCE=1 swift test --filter AndroidConformance`.
- **Real remote keys.** `android/ci/tv_test.py` walks through the app on emulated TVs with Android 7.1, 9, 11, 12 and 14, including a restart.
- **Real Bluetooth stack.** `android/ci/radio_test.py` puts a software headset next to an emulated TV with Android 12 and 14. It advertises, gets paired from the card, plays the headset's side of the control protocol, and checks that a key press on the TV arrives.

## Adding your headphones

A good report includes the exact model, firmware version, macOS and Mac model, what you tried, and whether the headphones confirmed each change. Run the app with `ANYPODS_DEBUG=1`, reproduce the problem, and attach the trace. Look it over before posting: device names often contain your own name. A similar model name is not evidence of compatibility.

## Roadmap

- [x] Sony, Nothing / CMF, realme, Bose, Sennheiser and JBL drivers
- [x] Menu-bar panel, notch pill, case-open card, Settings window, global hotkeys
- [x] One equalizer across headphones, scenes, low-battery alerts
- [x] Android TV app (Sony and realme)
- [ ] Hardware verification for each brand, and of the TV app
- [ ] Sony's older protocol (WH-1000XM4 and earlier)
- [ ] Samsung Galaxy Buds control
- [ ] Notarized releases and auto-update

## Disclaimer

AnyPods is independent community software. It is not affiliated with, endorsed by or sponsored by Apple, Sony, Nothing, CMF, realme, Bose, Sennheiser, JBL, Samsung or any other manufacturer. Brand and product names are used only to identify compatibility. It never touches firmware. Use it at your own risk.

## License

[MIT](LICENSE)
