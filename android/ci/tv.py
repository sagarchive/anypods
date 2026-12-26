"""Looks at an Android TV and presses its remote, with nothing but adb."""
import os
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

APP = "dev.anypods.tv"
shots = Path("shots")
shots.mkdir(exist_ok=True)


on_failure = []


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
            for explain in on_failure:
                explain()
            sys.exit(f"FAILED on API {api}: {what}")
        time.sleep(0.2)


def wait_for_boot():
    time.sleep(5)
    adb("wait-for-device")
    until("the TV is back", lambda: sh("getprop sys.boot_completed", check=False).strip() == "1", 240)


def start_over():
    """Now and then the emulated Android 12 stops answering uiautomator for good, while the app runs on. Nothing can be read
    from the screen then, so the TV is restarted and the test starts again, once."""
    if os.environ.get("STARTED_OVER"):
        sys.exit(f"FAILED on API {api}: Android's screen reader stopped answering, twice")
    print("  Android's screen reader stopped answering: restarting the TV and starting over", flush=True)
    os.environ["STARTED_OVER"] = "1"
    adb("reboot")
    wait_for_boot()
    os.execv(sys.executable, [sys.executable, *sys.argv])


unread = 0


def screen():
    """Everything in the window that has the remote."""
    global unread
    sh("rm -f /sdcard/w.xml; uiautomator dump /sdcard/w.xml", check=False)
    text = sh("cat /sdcard/w.xml", check=False)
    try:
        nodes = list(ET.fromstring(text[text.index("<?xml"):]).iter("node"))
        unread = 0
    except (ValueError, ET.ParseError):
        # One dump can fail while the screen changes. Five in a row, each after a timeout of 5 s, cannot be that.
        unread += 1
        if unread >= 5 and "Timeout while connecting UiAutomation" in adb("logcat", "-d", "-s", "AndroidRuntime:E"):
            start_over()
        return []
    # The emulators' own apps crash now and then, and their dialog covers everything. One about AnyPods stays, and fails the test.
    crashed = next((n.get("text") for n in nodes if re.search("has stopped|keeps stopping|isn't responding", n.get("text") or "")), None)
    if crashed and "AnyPods" not in crashed:
        print(f"  (closing: {crashed})", flush=True)
        key("DPAD_CENTER")
    return nodes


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


def no_crash():
    crashes = adb("logcat", "-d", "-s", "AndroidRuntime:E")
    assert APP not in crashes, crashes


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


api = int(sh("getprop ro.build.version.sdk"))


def value(line):
    now = focused()
    return now[len(line) + 2:] if now.startswith(line + ", ") else None


def install(apk):
    print(f"API {api}: {sh('getprop ro.product.model').strip()}, {sh('getprop ro.product.cpu.abilist').strip()}")
    adb("uninstall", APP, check=False)
    adb("install", apk)
    adb("logcat", "-c")
    sh("input keyevent KEYCODE_WAKEUP", check=False)


def allow_everything():
    # Android 14 writes this to disk so late that a power cut would undo it. The second command writes it now.
    sh(f"appops set {APP} SYSTEM_ALERT_WINDOW allow; appops write-settings")
    if api >= 31:
        wanted = ["BLUETOOTH_SCAN", "BLUETOOTH_CONNECT"]
    else:
        wanted = ["ACCESS_FINE_LOCATION"] + (["ACCESS_BACKGROUND_LOCATION"] if api in (29, 30) else [])
        sh("settings put secure location_mode 3", check=False)
    for permission in wanted:
        sh(f"pm grant {APP} android.permission.{permission}")
    sh("svc bluetooth enable", check=False)
    sh(f"am force-stop {APP}")
    sh(f"am start -W -n {APP}/.MainActivity")
