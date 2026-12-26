#!/usr/bin/env python3
"""Goes through the debug build on an Android TV, emulated or real, with a remote. Headphones are played by the app's own
DemoReceiver, so this needs no Bluetooth; radio_test.py is the one that uses it.

    python3 android/ci/tv_test.py android/tv/build/outputs/apk/debug/tv-debug.apk

Screenshots go to ./shots.
"""
import re
import sys
import time

from tv import APP, adb, api, card_is_up, demo, focus, focused, go_to, heard, key, log, no_crash, screen, sh, shot, texts, until, value

apk = sys.argv[1]
print(f"API {api}: {sh('getprop ro.product.model').strip()}, {sh('getprop ro.product.cpu.abilist').strip()}")
adb("uninstall", APP, check=False)
adb("install", apk)
adb("logcat", "-c")
sh("input keyevent KEYCODE_WAKEUP", check=False)

print("first start, nothing allowed yet")
sh(f"am start -W -n {APP}/.MainActivity")
until("the setup lines are there", lambda: "Finish setting up" in texts())
until("the remote stands on the first one", lambda: focused() in [n.get("content-desc") for n in screen() if n.get("content-desc")])
shot("1-setup")

print("everything allowed")
sh(f"appops set {APP} SYSTEM_ALERT_WINDOW allow")
wanted = ["BLUETOOTH_SCAN", "BLUETOOTH_CONNECT"] if api >= 31 else ["ACCESS_FINE_LOCATION"] + (["ACCESS_BACKGROUND_LOCATION"] if api in (29, 30) else [])
for permission in wanted:
    sh(f"pm grant {APP} android.permission.{permission}")
if api < 31:
    sh("settings put secure location_mode 3", check=False)
sh("svc bluetooth enable", check=False)
sh(f"am force-stop {APP}")
sh(f"am start -W -n {APP}/.MainActivity")
until("the setup lines are gone", lambda: (t := texts()) and "Allow cards over other apps" not in t and "Allow Bluetooth" not in t and "Allow location" not in t)
until("the service stays up", lambda: "isForeground=true" in sh(f"dumpsys activity services {APP}"))
has_bluetooth = "android.hardware.bluetooth" in sh("pm list features") and "This TV has no Bluetooth." not in texts()
print(f"  this emulator has Bluetooth: {has_bluetooth}")
if has_bluetooth and "Turn Bluetooth on" not in texts():
    until("the scan runs", heard("listening for headphones"))
shot("2-home")

print("a headset in pairing mode, while another app is on screen")
key("HOME")
time.sleep(2)
demo("--es advert f78624", "--ei rssi -70")
time.sleep(1.5)
assert not card_is_up(), "a headset far away must not show a card"
demo("--es advert f78624", "--ei rssi -45")
until("the card is over the other app", card_is_up)
until("and has the remote", lambda: "AnyPods card" in focus())
until("with the model's name and a button", lambda: {"realme Buds Air 5 Pro", "Pair"} <= set(texts()))
shot("3-pairing-card")
key("BACK")
until("Back closes it", lambda: not card_is_up())
assert "AnyPods" not in focus(), focus()

print("a case opened next to the TV")
demo("--es advert 0060c608a6654f80110033645a50", "--es from case")
until("the card is up", card_is_up)
time.sleep(0.6)
assert "AnyPods card" not in focus(), "a card without a button must leave the remote alone"
shot("4-case-card")
until("and goes by itself", lambda: not card_is_up(), 14)

print("headphones connect")
demo("--es connect WH-ULT900N")
until("the card is up", card_is_up)
assert "AnyPods card" not in focus()
time.sleep(0.8)
shot("5-connected-card")
until("and goes by itself", lambda: not card_is_up(), 10)

print("their controls, by remote")
sh(f"am start -W -n {APP}/.MainActivity")
until("the controls are there", lambda: "Noise control" in texts())
until("the remote stands on the first one", lambda: focused().startswith("Mode"))
assert value("Mode") == "Noise cancelling", focused()
shot("6-controls")
key("DPAD_RIGHT")
until("right switches to Transparency", lambda: value("Mode") == "Transparency")
until("the headset agreed, so its level appears", lambda: "Ambient level" in texts())
go_to("Ambient level")
before = int(value("Ambient level"))
key("DPAD_RIGHT", "DPAD_RIGHT", "DPAD_RIGHT", gap=0.05)
until("three presses are three steps", lambda: value("Ambient level") == str(before + 3))
time.sleep(1.5)
assert value("Ambient level") == str(before + 3), "the headset kept it"
go_to("Equalizer")
key("DPAD_CENTER")
until("OK opens the list", lambda: "✓" in texts())
shot("7-list")
key("DPAD_UP", "DPAD_CENTER")
until("picking changes it", lambda: (value("Equalizer") or "Custom") != "Custom")
go_to("Bass")
bass = int(value("Bass"))
key("DPAD_LEFT", gap=0)
key("DPAD_DOWN", "DPAD_RIGHT", gap=0)
time.sleep(2)
go_to("Bass", "UP")
assert int(value("Bass")) == bass - 1, f"the second band put the first one back: {focused()}"
shot("8-equalizer")
go_to("Connect to two devices")
go_to("Forget Pixel 9")
key("DPAD_CENTER")
until("forgetting asks first", lambda: "Cancel" in texts())
assert focused().startswith("Cancel")
key("BACK")
shot("9-devices")

print("a button on the headphones")
key("HOME")
time.sleep(1.5)
demo("--es hear 69170100000000")
until("the card is up", card_is_up)
time.sleep(0.5)
shot("10-mode-card")
assert re.search("card modeChanged: Noise control off", log())
until("and goes by itself", lambda: not card_is_up())
demo("--es hear 25000f00")
until("a low battery is announced", heard("card lowBattery"))
demo("--ez disconnect true")
until("they are gone", heard("disconnected: WH-ULT900N"))

print("the TV restarts")
adb("logcat", "-c")
adb("reboot")
time.sleep(5)
adb("wait-for-device")
until("the TV is back", lambda: sh("getprop sys.boot_completed", check=False).strip() == "1", 240)
until("the app is back by itself", lambda: "isForeground=true" in sh(f"dumpsys activity services {APP}", check=False), 120)
if has_bluetooth:
    until("and listens again", heard("listening for headphones"), 60)

no_crash()
print(f"PASSED on API {api}")
