"""Clean3000 Mac app: native window around the local Clean3000 engine."""
import os
import sys
import json
import urllib.request

import clean3000


def selftest():
    """Used by the build: checks the engine, the interface file and the iPhone library."""
    url = clean3000.start_server()
    base = url.split("/#")[0]
    page = urllib.request.urlopen(base + "/", timeout=30).read()
    assert b"Clean3000" in page, "interface missing"
    req = urllib.request.Request(base + "/api/mac_system", data=b"{}", headers={
        "Content-Type": "application/json", "X-Clean3000-Token": clean3000.TOKEN})
    data = json.loads(urllib.request.urlopen(req, timeout=120).read())
    assert "disk" in data, data

    def call(name, body=None):
        r = urllib.request.Request(base + "/api/" + name, data=json.dumps(body or {}).encode(), headers={
            "Content-Type": "application/json", "X-Clean3000-Token": clean3000.TOKEN})
        return json.loads(urllib.request.urlopen(r, timeout=300).read())

    st = call("speed_status")
    assert st["total"] > 0 and st["used"] > 0, st
    assert st["apps"], "no processes"
    print("speed_status: pressure %s%%, used %.1f GB of %.1f GB, swap %.1f GB, %d apps, battery %s, uptime %s" % (
        st["pressure"], st["used"] / 2**30, st["total"] / 2**30, st["swap_used"] / 2**30, len(st["apps"]),
        st["battery"], st["uptime"]))
    print("speed_visuals:", call("speed_visuals"))
    print("speed_maint:", len(call("speed_maint")["tasks"]), "tasks")
    print("speed_spotlight:", call("speed_spotlight"))
    d = call("mac_dups", {"min_mb": 200})
    print("mac_dups:", len(d["group"]["items"]), "items")
    from pymobiledevice3.usbmux import list_devices  # noqa: F401
    from pymobiledevice3.lockdown import create_using_usbmux  # noqa: F401
    from pymobiledevice3.services.installation_proxy import InstallationProxyService  # noqa: F401
    from pymobiledevice3.services.afc import AfcService  # noqa: F401
    import certifi
    assert os.path.exists(certifi.where())
    import webview  # noqa: F401
    print("SELFTEST OK")


def main():
    if "--selftest" in sys.argv:
        selftest()
        os._exit(0)
    import webview
    url = clean3000.start_server()
    if os.environ.get("CLEAN3000_TAB"):
        url += "&tab=" + os.environ["CLEAN3000_TAB"]
    window = webview.create_window("Clean3000", url, width=1280, height=860, min_size=(980, 640),
                                   background_color="#0E0E0F")
    window.events.closed += lambda: os._exit(0)
    webview.start()
    os._exit(0)


if __name__ == "__main__":
    main()
