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
    window = webview.create_window("Clean3000", url, width=1280, height=860, min_size=(980, 640),
                                   background_color="#0E0E0F")
    window.events.closed += lambda: os._exit(0)
    webview.start()
    os._exit(0)


if __name__ == "__main__":
    main()
