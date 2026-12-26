import subprocess,sys,time
from tv import *
install(sys.argv[1])
def back():
    time.sleep(5); adb("wait-for-device")
    while sh("getprop sys.boot_completed",check=False).strip()!="1": time.sleep(1)
    time.sleep(8)
def state(w): print("EXP",w,"->",sh(f"appops get {APP} SYSTEM_ALERT_WINDOW",check=False).strip().replace("\n"," | "),flush=True)
print("EXP overlay screen:",sh("cmd package resolve-activity --brief -a android.settings.action.MANAGE_OVERLAY_PERMISSION",check=False).strip().replace("\n"," | "))
print("EXP bt screen:",sh("cmd package resolve-activity --brief -a android.settings.BLUETOOTH_SETTINGS",check=False).strip().replace("\n"," | "))
def go(name,*cmds,reboot="adb"):
    sh(f"appops reset {APP}",check=False)
    for c in cmds: print("EXP  $",c,sh(c,check=False).strip())
    state(name+" before"); time.sleep(20)
    if reboot=="adb": adb("reboot")
    else: sh(reboot,check=False)
    back(); state(name+" after")
go("plain",f"appops set {APP} SYSTEM_ALERT_WINDOW allow")
go("write",f"appops set {APP} SYSTEM_ALERT_WINDOW allow","appops write-settings")
go("uid",f"appops set --uid {APP} SYSTEM_ALERT_WINDOW allow","appops write-settings")
go("graceful",f"appops set {APP} SYSTEM_ALERT_WINDOW allow",reboot="svc power reboot")
