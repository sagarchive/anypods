#!/usr/bin/env python3
"""The whole way over (virtual) air: a software headset in pairing mode next to an emulated TV, through Android's own
Bluetooth stack. Run it on an emulator whose Bluetooth goes through netsim (API 31 and later). Needs `pip install bumble[android]`.

    python3 android/ci/radio_test.py android/tv/build/outputs/apk/debug/tv-debug.apk
"""
import re
import sys
import time

from tv import APP, adb, allow_everything, api, card_is_up, focus, focused, heard, install, key, log, no_crash, screen, sh, shot, texts, until, value, windows
from virtual_headset import NAME, OFF, TRANSPARENCY, VirtualHeadset

google = "com.google.android.feature.FAST_PAIRING" in sh("pm list features")
print(f"API {api}: Google's own pairing card on this TV: {google}")
if google:
    print("  (ours is off by default there)")
install(sys.argv[1])
allow_everything()
until("the app listens", heard("listening for headphones"))
key("HOME")
headset = VirtualHeadset("android-netsim")
headset.power_on()
time.sleep(1)

print("the headset goes into pairing mode")
start = float(sh("date +%s.%N").strip()) if api >= 26 else time.time()
headset.pairing_mode(True)
try:
    until("the card is up", card_is_up, 30)
except SystemExit:
    print(sh("dumpsys bluetooth_manager | grep -iE 'enabled|state:|scan|anypods' | head -60", check=False))
    raise
line = next(l for l in log().splitlines() if "card nearby" in l)
print(f"  {float(line.split()[0]) - start:.2f} s from the first advert to the card")
until("with its name and a button", lambda: {NAME, "Pair"} <= set(texts()))
shot("20-radio-card")
print("  windows:", [l.split()[-1].rstrip("}:") for l in windows().splitlines() if "Window #" in l])
until("the search behind the card found it", lambda: any("connection from" in l for l in headset.log) or heard("searching")(), 20)

print("one press on the remote")
key("DPAD_CENTER")


ways = iter([
    lambda n: key("DPAD_CENTER"), lambda n: key("ENTER"), lambda n: key("DPAD_UP", "DPAD_CENTER"), lambda n: sh("input tap %d %d" % middle(n)),
    lambda n: sh("input keyevent --longpress KEYCODE_DPAD_CENTER"),
] * 3)


def middle(node):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.get("bounds")))
    return (x1 + x2) // 2, (y1 + y2) // 2


def paired():
    """Some Android versions ask once more, in their own dialog."""
    if re.search("paired with", log()):
        return True
    nodes = screen()
    button = next((n for n in nodes if n.get("text") in ("Pair", "PAIR", "OK", "Yes", "Allow")), None)
    if button is not None and "AnyPods card" not in focus():
        print("  ", time.strftime("%H:%M:%S"), focus().strip()[-90:], [(n.get("class").split(".")[-1], n.get("text"), "F" if n.get("focused") == "true" else "", "C" if n.get("clickable") == "true" else "", n.get("bounds")) for n in nodes if n.get("text") or n.get("focused") == "true" or n.get("clickable") == "true"])
        shot("21-system-question")
        next(ways)(button)
        time.sleep(1)
    return re.search("paired with", log())


try:
    until("the TV is paired with it", paired, 60)
except SystemExit:
    print(focus(), "stands on:", focused())
    print("\n".join(l[:200] for l in adb("logcat", "-d").splitlines() if re.search("(?i)bond|pairing|ssp|btm_sec|btif_dm|IntentFirewall", l) and "dex2oat" not in l and "app_process" not in l)[-7000:])
    print("\n".join(headset.packets.lines[-90:]))
    raise
headset.pairing_mode(False)
shot("22-paired")

print("sound and controls")
by_itself = True
try:
    end = time.time() + 12
    while time.time() < end and not re.search("connected: ", log()):
        time.sleep(0.5)
    by_itself = bool(re.search("connected: ", log()))
finally:
    print(f"  Android connected the sound by itself: {by_itself}")
if not by_itself:
    headset.reconnect()   # what earbuds do when they come out of the case
until("the TV sends its sound there", heard(f"connected: {NAME}"), 40)
until("the control link is up", lambda: "control link" in headset.log, 30)
sh(f"am start -W -n {APP}/.MainActivity")
until("its controls are on the screen", lambda: (value("Mode") == "Noise cancelling"), 30)
assert "Game mode (less delay)" in texts() or "Sound" in texts(), texts()
shot("23-radio-controls")
key("DPAD_RIGHT", "DPAD_RIGHT")
until("a press on the remote reaches the headset", lambda: headset.noise == TRANSPARENCY, 10)
until("and the screen shows what the headset answered", lambda: value("Mode") == "Transparency")

print("a press on the headset")
key("HOME")
time.sleep(1.5)
headset.press_noise_button(OFF)
until("the TV shows it", heard("card modeChanged: Noise control off"))
shot("24-radio-mode-card")
no_crash()
print(f"PASSED over the air on API {api}")
