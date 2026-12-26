# Privacy

AnyPods works entirely on your Mac, or on your TV.

- **No network.** The app makes no network requests. There is no account, analytics, telemetry, advertising or cloud service.
- **What it reads.** The names, addresses and battery levels of your paired Bluetooth audio devices, so it can list them and show their state. While no headphones are connected and pop-ups are on, it also listens to the Bluetooth adverts headphones broadcast, to show the case-open and pairing cards; adverts are not stored. It connects for control only to the headphones you use.
- **What it writes to your headphones.** Nothing when it connects. Only the settings you change (noise mode, equalizer, ULT mode and the like).
- **What it stores.** Your preferences, saved scenes, and per headphone (by name) the last noise modes and your custom equalizer curve. Also a short list of which headphone models did not answer an optional question, so later connections are faster. All of it stays in the app's local preferences on your Mac.
- **Diagnostics.** The log lives in memory only (the last 200 entries) and is gone when you quit. It leaves the app only if you press "Copy redacted report" and paste it somewhere. Bluetooth addresses are masked in that report. Device names are not, and a name can contain yours ("Alex's AirPods"), so read it before you share it.
- **No microphone capture.** "Stereo audio lock" only changes which input macOS uses. AnyPods does not record audio.

**On Android TV** the same holds, and the app does not even ask for the permission to use the internet. Up to Android 11 it needs the location permission, because those versions count a Bluetooth search as location; it never reads your position. It stores its settings only. Its log (the last 300 lines, in memory) shows device names and the end of each address.

Device addresses, serial numbers and packet traces are sensitive device metadata. If you post a trace in an issue, review it first.
