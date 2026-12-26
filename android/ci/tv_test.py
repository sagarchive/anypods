#!/usr/bin/env python3
"""Drives the debug build on an Android TV emulator (or a real TV) with nothing but adb and remote-control keys.

    python3 android/ci/tv_test.py android/tv/build/outputs/apk/debug/tv-debug.apk [folder for screenshots]
"""
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

APP = "dev.anypods.tv"
apk, shots = sys.argv[1], Path(sys.argv[2] if len(sys.argv) > 2 else "shots")
shots.mkdir(parents=True, exist_ok=True)


def adb(*args, check=True, binary=False):
    done = subprocess.run(["adb", *args], capture_output=True, timeout=180)
    if check and done.returncode:
        raise RuntimeError(f"adb {args}: {done.stderr.decode()}{done.stdout.decode()}")
    return done.stdout if binary else done.stdout.decode(errors="replace")


def sh(command, check=True):
    return adb("shell", command, check=check)


def key(*names, gap=0.25):
    for name in names:
        sh(f"input keyevent KEYCODE_{name}")
        time.sleep(gap)


def shot(name):
    (shots / f"api{api}-{name}.png").write_bytes(adb("exec-out", "screencap", "-p", binary=True))


def until(what, test, seconds=15.0):
    end = time.time() + seconds
    while True:
        value = test()
        if value:
            print(f"  ok  {what}", flush=True)
            return value
        if time.time() > end:
            shot("failed")
            print(adb("logcat", "-d", "-s", "AnyPods:*", "AndroidRuntime:E"))
            print(sh("dumpsys window windows | grep -E 'Window #|mCurrentFocus|mFocusedApp'", check=False))
            print([(n.get("text"), n.get("focused")) for n in screen() if n.get("text")])
            sys.exit(f"FAILED on API {api}: {what}")
        time.sleep(0.2)


def screen():
    """Everything in the window that has the remote."""
    sh("rm -f /sdcard/w.xml; uiautomator dump /sdcard/w.xml", check=False)
    text = sh("cat /sdcard/w.xml", check=False)
    try:
        return list(ET.fromstring(text[text.index("<?xml"):]).iter("node"))
    except (ValueError, ET.ParseError):
        return []


def texts():
    return [n.get("text") for n in screen() if n.get("text")]


def focused():
    """The line or button the remote stands on, as one string."""
    for n in screen():
        if n.get("focused") == "true":
            return n.get("content-desc") or n.get("text") or ""
    return ""


def log():
    return adb("logcat", "-d", "-v", "epoch", "-s", "AnyPods:*")


def heard(pattern):
    return lambda: re.search(pattern, log())


def windows():
    return sh("dumpsys window windows", check=False)


def card_is_up():
    return "AnyPods card" in windows()


def focus():
    return "\n".join(l for l in windows().splitlines() if "mCurrentFocus" in l) or sh("dumpsys window | grep mCurrentFocus", check=False)


def demo(*extras):
    sh(f"am broadcast -n {APP}/.DemoReceiver " + " ".join(extras))


def go_to(line, direction="DOWN"):
    """Moves the remote until it stands on `line`."""
    for _ in range(60):
        now = focused()
        if now.startswith(line):
            return now
        key(f"DPAD_{direction}", gap=0.1)
    shot("failed")
    sys.exit(f"FAILED on API {api}: never reached '{line}', last was '{now}'")


def value(line):
    now = focused()
    return now[len(line) + 2:] if now.startswith(line + ", ") else None


api = int(sh("getprop ro.build.version.sdk"))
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
go_to("Clear Bass")
bass = int(value("Clear Bass"))
key("DPAD_LEFT", gap=0)
key("DPAD_DOWN", "DPAD_RIGHT", gap=0)
time.sleep(2)
go_to("Clear Bass", "UP")
assert int(value("Clear Bass")) == bass - 1, f"the second band put the first one back: {focused()}"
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

crashes = adb("logcat", "-d", "-s", "AndroidRuntime:E")
assert APP not in crashes, crashes
print(f"PASSED on API {api}")
