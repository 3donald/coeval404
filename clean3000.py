#!/usr/bin/env python3
"""Clean3000: local cleaner for the Mac, the iPhone and mail attachments.

Runs a small server on 127.0.0.1 and opens the interface in the browser.
Nothing leaves the Mac: the only network connections are to the iPhone
(cable or Wi-Fi) and to the mail servers of the accounts you add.
"""
import os
import re
import ssl
import sys
import json
import time
import uuid
import email
import shutil
import imaplib
import plistlib
import secrets
import threading
import subprocess
import webbrowser
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import unquote
from concurrent.futures import ThreadPoolExecutor
from email.header import decode_header, make_header
from email.utils import parsedate_to_datetime

try:
    import certifi
except Exception:  # pragma: no cover
    certifi = None

VERSION = "1.0"
HOME = os.path.realpath(os.path.expanduser("~"))
APP_DIR = getattr(sys, "_MEIPASS", None) or os.path.dirname(os.path.abspath(__file__))
SUPPORT_DIR = os.path.join(HOME, "Library", "Application Support", "Clean3000")
ACCOUNTS_FILE = os.path.join(SUPPORT_DIR, "accounts.json")
EXPORT_DIR = os.path.join(HOME, "Downloads", "Clean3000")
KC_SERVICE = "Clean3000"
TOKEN = secrets.token_urlsafe(24)
MIN_SHOW = 1024 * 1024  # items under 1 MB are hidden
PORT = 0


class UserError(Exception):
    """An error with a message meant for the person using the app."""


def H(*parts):
    return os.path.join(HOME, *parts)


# ---------------------------------------------------------------- registry
# Every item shown in the interface gets a random id. The browser only ever
# sends ids back, never paths, so it can only act on what a scan found.
_REG = {}
_REG_LOCK = threading.Lock()


def reg(kind, **data):
    iid = uuid.uuid4().hex[:16]
    data["kind"] = kind
    with _REG_LOCK:
        _REG[iid] = data
    return iid


def get_reg(iid, kind):
    with _REG_LOCK:
        rec = _REG.get(iid)
    if not rec or rec.get("kind") != kind:
        raise UserError("This item is no longer valid. Run the scan again.")
    return rec


def drop_reg(iid):
    with _REG_LOCK:
        _REG.pop(iid, None)


# ---------------------------------------------------------------- helpers
def du(path):
    """Real disk usage of a file or folder, in bytes."""
    try:
        r = subprocess.run(["du", "-sk", path], capture_output=True, text=True, timeout=900)
        lines = [l for l in r.stdout.splitlines() if l.strip()]
        if not lines:
            return 0
        return int(lines[-1].split()[0]) * 1024
    except Exception:
        return 0


def sizes(paths):
    if not paths:
        return []
    with ThreadPoolExecutor(max_workers=6) as ex:
        return list(ex.map(du, paths))


def disk_info():
    target = "/System/Volumes/Data" if os.path.isdir("/System/Volumes/Data") else "/"
    try:
        u = shutil.disk_usage(target)
        return {"total": u.total, "used": u.total - u.free, "free": u.free}
    except Exception:
        return None


def children(root):
    try:
        return [os.path.join(root, n) for n in sorted(os.listdir(root)) if n != ".DS_Store"]
    except Exception:
        return []


def readable(path):
    try:
        os.listdir(path)
        return True
    except PermissionError:
        return False
    except Exception:
        return True


# ---------------------------------------------------------------- Mac scan
DEV_PATHS = [
    ("npm cache", H(".npm")),
    ("Yarn cache", H(".yarn", "berry", "cache")),
    ("Developer tools cache (~/.cache)", H(".cache")),
    ("Xcode DerivedData", H("Library", "Developer", "Xcode", "DerivedData")),
    ("Xcode iOS DeviceSupport", H("Library", "Developer", "Xcode", "iOS DeviceSupport")),
    ("iOS Simulator caches", H("Library", "Developer", "CoreSimulator", "Caches")),
    ("Gradle caches", H(".gradle", "caches")),
]

MEDIA_PATHS = [
    ("Adobe Media Cache Files", H("Library", "Application Support", "Adobe", "Common", "Media Cache Files"), "safe",
     "Premiere and After Effects rebuild it when needed."),
    ("Adobe Media Cache", H("Library", "Application Support", "Adobe", "Common", "Media Cache"), "safe",
     "Premiere and After Effects rebuild it when needed."),
    ("Spotify offline music", H("Library", "Application Support", "Spotify", "PersistentCache"), "caution",
     "Also removes songs downloaded for offline listening."),
]


def scan_mac():
    groups = []

    def child_group(key, title, root, note, risk="safe"):
        paths = children(root)
        items = []
        for p, s in zip(paths, sizes(paths)):
            if s < MIN_SHOW:
                continue
            iid = reg("fs", path=p, mode="remove", root=root, size=s)
            items.append({"id": iid, "name": os.path.basename(p), "sub": p.replace(HOME, "~", 1),
                          "size": s, "risk": risk})
        items.sort(key=lambda x: -x["size"])
        groups.append({"key": key, "title": title, "note": note, "items": items})

    def fixed_group(key, title, entries, note):
        found = [e for e in entries if os.path.isdir(e[1])]
        items = []
        for e, s in zip(found, sizes([e[1] for e in found])):
            if s < MIN_SHOW:
                continue
            label, path = e[0], e[1]
            risk = e[2] if len(e) > 2 else "safe"
            item_note = e[3] if len(e) > 3 else ""
            iid = reg("fs", path=path, mode="contents", root=path, size=s)
            items.append({"id": iid, "name": label, "sub": path.replace(HOME, "~", 1), "size": s,
                          "risk": risk, "note": item_note})
        items.sort(key=lambda x: -x["size"])
        groups.append({"key": key, "title": title, "note": note, "items": items})

    child_group("caches", "App caches", H("Library", "Caches"),
                "Temporary files apps rebuild on their own. Close the apps before cleaning.")
    child_group("logs", "Logs", H("Library", "Logs"), "Old activity and crash reports. Safe to remove.")
    fixed_group("dev", "Developer caches", DEV_PATHS,
                "Package and build caches. They download again only when a project needs them.")
    fixed_group("media", "Media app caches", MEDIA_PATHS, "Caches of creative and music apps.")

    # iPhone backups and iOS installers stored on the Mac
    backup_root = H("Library", "Application Support", "MobileSync", "Backup")
    b_items = []
    b_paths = [p for p in children(backup_root) if os.path.isdir(p)]
    for p, s in zip(b_paths, sizes(b_paths)):
        if s < MIN_SHOW:
            continue
        name, when = "iPhone or iPad backup", ""
        try:
            with open(os.path.join(p, "Info.plist"), "rb") as fh:
                info = plistlib.load(fh)
            name = "Backup of " + str(info.get("Device Name") or "device")
            d = info.get("Last Backup Date")
            if d:
                when = "Last backup " + d.strftime("%d %b %Y")
        except Exception:
            pass
        iid = reg("fs", path=p, mode="remove", root=backup_root, size=s)
        b_items.append({"id": iid, "name": name, "sub": when or p.replace(HOME, "~", 1), "size": s,
                        "risk": "caution", "note": "Keep at least the most recent backup of your iPhone."})
    for folder in ("iPhone Software Updates", "iPad Software Updates"):
        root = H("Library", "iTunes", folder)
        for p in children(root):
            if p.lower().endswith(".ipsw"):
                s = du(p)
                iid = reg("fs", path=p, mode="remove", root=root, size=s)
                b_items.append({"id": iid, "name": os.path.basename(p), "sub": "iOS installer already used",
                                "size": s, "risk": "safe"})
    b_items.sort(key=lambda x: -x["size"])
    groups.append({"key": "backups", "title": "iPhone backups and iOS installers",
                   "note": "Old device backups saved on this Mac.", "items": b_items})

    # Trash
    trash = H(".Trash")
    t_items = []
    if os.path.isdir(trash):
        s = du(trash)
        if s >= MIN_SHOW:
            iid = reg("fs", path=trash, mode="contents", root=trash, size=s)
            t_items.append({"id": iid, "name": "Empty the Trash", "sub": "~/.Trash", "size": s, "risk": "safe"})
    groups.append({"key": "trash", "title": "Trash", "note": "Files already in the Trash.", "items": t_items})

    fda = readable(trash) and readable(backup_root if os.path.isdir(backup_root) else HOME)
    return {"disk": disk_info(), "groups": groups, "fda": fda}


# ---------------------------------------------------------------- system (admin)
ADMIN_CMDS = {
    "sys_caches": "find /Library/Caches -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; true",
    "sys_logs": "find /private/var/log -type f \\( -name '*.gz' -o -name '*.bz2' -o -name '*.asl' \\) "
                "-delete 2>/dev/null; true",
    "tm_snapshots": "tmutil thinlocalsnapshots / 999999999999 4 >/dev/null 2>&1; true",
}


def list_snapshots():
    try:
        r = subprocess.run(["tmutil", "listlocalsnapshots", "/"], capture_output=True, text=True, timeout=60)
        return [l for l in r.stdout.splitlines() if "com.apple.TimeMachine" in l]
    except Exception:
        return []


def scan_system():
    logs = 0
    for dp, dn, fn in os.walk("/private/var/log", onerror=lambda e: None):
        for f in fn:
            if f.endswith((".gz", ".bz2", ".asl")):
                try:
                    logs += os.lstat(os.path.join(dp, f)).st_blocks * 512
                except Exception:
                    pass
    return {"caches": du("/Library/Caches"), "logs": logs, "snapshots": len(list_snapshots()), "disk": disk_info()}


def admin_run(action):
    cmd = ADMIN_CMDS.get(action)
    if not cmd:
        raise UserError("Unknown action.")
    esc = cmd.replace("\\", "\\\\").replace('"', '\\"')
    script = 'do shell script "%s" with administrator privileges' % esc
    r = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=3600)
    if r.returncode != 0:
        if "-128" in r.stderr:
            raise UserError("Cancelled.")
        raise UserError(r.stderr.strip() or "The admin command did not run.")


def mac_admin(body):
    before = disk_info()
    admin_run(body.get("action"))
    after = disk_info()
    freed = max(0, (after or {}).get("free", 0) - (before or {}).get("free", 0))
    return {"freed": freed, "disk": after, "system": scan_system()}


# ---------------------------------------------------------------- large files and node_modules
PRUNE_NAMES = ["node_modules", ".git", "*.photoslibrary", "*.photolibrary", "*.fcpbundle", "*.imovielibrary",
               "*.musiclibrary", "*.tvlibrary", "*.lrdata", "*.app", "*.vmwarevm", "*.pvm", "*.utm"]


def _find(args, timeout=1200):
    try:
        r = subprocess.run(args, capture_output=True, timeout=timeout)
        return [p for p in r.stdout.decode("utf-8", "replace").split("\0") if p]
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b"").decode("utf-8", "replace")
        return [p for p in out.split("\0") if p]
    except Exception:
        return []


def scan_big(body):
    min_mb = int(body.get("min_mb") or 500)
    min_mb = max(50, min(min_mb, 100000))
    args = ["find", HOME, "-xdev", "(", "-path", H("Library"), "-o", "-path", H(".Trash")]
    for n in PRUNE_NAMES:
        args += ["-o", "-name", n]
    args += [")", "-prune", "-o", "-type", "f", "-size", "+%dk" % (min_mb * 1024), "-print0"]
    found = []
    for p in _find(args):
        try:
            st = os.lstat(p)
        except Exception:
            continue
        real = st.st_blocks * 512  # skips cloud placeholders that use no disk space
        if real < min_mb * 1024 * 1024:
            continue
        found.append((real, p))
    found.sort(reverse=True)
    items = []
    for real, p in found[:300]:
        note = ""
        if "/Dropbox" in p or "/CloudStorage/" in p or "Google Drive" in p:
            note = "Synced folder: the file is deleted from the cloud too."
        iid = reg("fs", path=p, mode="trash", root=os.path.dirname(p), size=real)
        items.append({"id": iid, "name": os.path.basename(p), "sub": p.replace(HOME, "~", 1), "size": real,
                      "risk": "caution", "note": note, "reveal": True})
    return {"group": {"key": "big", "title": "Large files over %s" % (
        ("%d GB" % (min_mb // 1000)) if min_mb >= 1000 else ("%d MB" % min_mb)),
        "note": "These go to the Trash, so you can still recover them. Photos, Final Cut and app libraries are skipped.",
        "items": items}}


def scan_node_modules(body):
    args = ["find", HOME, "-xdev", "(", "-path", H("Library"), "-o", "-path", H(".Trash"), ")", "-prune",
            "-o", "-type", "d", "-name", "node_modules", "-prune", "-print0"]
    paths = _find(args)
    items = []
    for p, s in zip(paths, sizes(paths)):
        if s < MIN_SHOW:
            continue
        iid = reg("fs", path=p, mode="remove", root=os.path.dirname(p), size=s, require_name="node_modules")
        project = os.path.basename(os.path.dirname(p))
        items.append({"id": iid, "name": project, "sub": p.replace(HOME, "~", 1), "size": s, "risk": "safe",
                      "note": "Comes back with npm install.", "reveal": True})
    items.sort(key=lambda x: -x["size"])
    return {"group": {"key": "nm", "title": "node_modules folders",
                      "note": "Dependencies of JavaScript projects. Run npm install to get them back.",
                      "items": items}}


# ---------------------------------------------------------------- Mac delete
FORBIDDEN = {HOME, H("Library"), H("Library", "Application Support"), H("Library", "Caches"), H("Library", "Logs"),
             H("Documents"), H("Desktop"), H("Downloads"), H("Pictures"), H("Movies"), H("Music"),
             H("Library", "Mobile Documents"), H("Dropbox"), "/", "/Library", "/System", "/Users", "/Applications"}


def _within(path, root):
    root = root.rstrip(os.sep)
    return path == root or path.startswith(root + os.sep)


def _target(rec):
    p = rec["path"]
    full = os.path.join(os.path.realpath(os.path.dirname(p)), os.path.basename(p))
    root = os.path.realpath(rec["root"])
    if not _within(full, HOME) or full == HOME or (full in FORBIDDEN and rec["mode"] != "contents"):
        raise UserError("Blocked for safety: " + p)
    if rec["mode"] == "contents":
        if os.path.realpath(p) != root or root in FORBIDDEN:
            raise UserError("Blocked for safety: " + p)
        return os.path.realpath(p)
    if not _within(full, root) or full == root:
        raise UserError("Blocked for safety: " + p)
    if rec.get("require_name") and os.path.basename(full) != rec["require_name"]:
        raise UserError("Blocked for safety: " + p)
    return full


def _remove(p):
    try:
        if os.path.islink(p) or not os.path.isdir(p):
            os.remove(p)
        else:
            shutil.rmtree(p, ignore_errors=True)
    except FileNotFoundError:
        pass
    except Exception:
        pass


def _to_trash(p):
    dest_dir = H(".Trash")
    name = os.path.basename(p)
    dest = os.path.join(dest_dir, name)
    if os.path.exists(dest):
        stem, ext = os.path.splitext(name)
        dest = os.path.join(dest_dir, "%s %s%s" % (stem, time.strftime("%H.%M.%S"), ext))
    try:
        os.rename(p, dest)
        return
    except OSError:
        pass
    r = subprocess.run(["osascript", "-e", "on run argv", "-e",
                        'tell application "Finder" to delete (POSIX file (item 1 of argv) as alias)',
                        "-e", "end run", p], capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise UserError("Could not move to Trash: " + os.path.basename(p))


def mac_delete(body):
    ids = body.get("ids") or []
    freed, trashed, done, errors = 0, 0, [], []
    for iid in ids:
        try:
            rec = get_reg(iid, "fs")
            target = _target(rec)
            if not os.path.lexists(target):
                done.append(iid)
                drop_reg(iid)
                continue
            if rec["mode"] == "contents":
                for c in children(target):
                    _remove(c)
                left = du(target)
                freed += max(0, rec["size"] - left)
            elif rec["mode"] == "trash":
                _to_trash(target)
                trashed += rec["size"]
            else:
                _remove(target)
                left = du(target) if os.path.lexists(target) else 0
                freed += max(0, rec["size"] - left)
            done.append(iid)
            drop_reg(iid)
        except UserError as e:
            errors.append(str(e))
        except Exception as e:
            errors.append("%s: %s" % (iid, e))
    return {"freed": freed, "trashed": trashed, "done": done, "errors": errors, "disk": disk_info()}


def mac_reveal(body):
    rec = get_reg(body.get("id"), "fs")
    subprocess.run(["open", "-R", rec["path"]], timeout=20)
    return {"ok": True}


# ---------------------------------------------------------------- iPhone
APP_TIPS = {
    "net.whatsapp.WhatsApp": "In WhatsApp: Settings > Storage and Data > Manage Storage. Remove big videos and forwarded files.",
    "net.whatsapp.WhatsAppSMB": "In WhatsApp Business: Settings > Storage and Data > Manage Storage.",
    "ph.telegra.Telegraph": "In Telegram: Settings > Data and Storage > Storage Usage > Clear Cache. Set a cache limit there too.",
    "org.telegram.Telegram": "In Telegram: Settings > Data and Storage > Storage Usage > Clear Cache.",
    "com.burbn.instagram": "Instagram has no clear cache button: remove and reinstall the app to reset it.",
    "com.spotify.client": "In Spotify: Settings > Storage > Clear cache. Offline downloads count here too.",
    "com.zhiliaoapp.musically": "In TikTok: Profile > Settings > Free up space > Clear cache.",
    "com.google.chrome.ios": "In Chrome: Settings > Privacy and security > Delete browsing data.",
    "com.apple.mobilesafari": "On the iPhone: Settings > Safari > Clear History and Website Data.",
    "com.apple.MobileSMS": "On the iPhone: Settings > General > iPhone Storage > Messages > Review Large Attachments.",
    "com.apple.mobilemail": "Delete heavy emails in the Mail tab. To also drop the local copy, remove the Mail app and reinstall it from the App Store (your emails stay on the server).",
    "com.apple.mobileslideshow": "Photos: use the photo scan below and export the heavy videos before deleting them on the phone.",
    "com.google.ios.youtube": "YouTube: downloaded videos are in Library > Downloads.",
    "com.netflix.Netflix": "Netflix: delete downloaded episodes in My Netflix > Downloads.",
    "com.facebook.Facebook": "Facebook: remove and reinstall the app to reset its cache.",
    "com.toyopagroup.picaboo": "Snapchat: Settings > Clear Data > Clear Cache.",
    "com.hammerandchisel.discord": "Discord: Settings > Advanced > Clear Caches.",
    "com.tinyspeck.chatlyio": "Slack: Settings > Advanced > Reset Cache.",
    "com.google.Gmail": "Gmail app: remove and reinstall to clear its local cache.",
    "com.getdropbox.Dropbox": "Dropbox: Account > Clear Cache, and remove offline files.",
}
APP_ATTRS = ["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName", "ApplicationType",
             "StaticDiskUsage", "DynamicDiskUsage", "CFBundleShortVersionString"]


def _pmd():
    try:
        from pymobiledevice3.usbmux import list_devices
        from pymobiledevice3.lockdown import create_using_usbmux
    except Exception as e:
        raise UserError("iPhone support is not installed. Close Clean3000 and open Clean3000.command again. "
                        "Detail: %s" % e)
    return list_devices, create_using_usbmux


def _close(obj):
    fn = getattr(obj, "close", None)
    if callable(fn):
        try:
            fn()
        except Exception:
            pass


def _lockdown(udid, conn):
    _, create = _pmd()
    try:
        try:
            return create(serial=udid, connection_type=conn, autopair=True)
        except TypeError:
            return create(serial=udid)
    except UserError:
        raise
    except Exception as e:
        name = e.__class__.__name__
        msg = str(e) or name
        if "Pair" in name or "Password" in name or "Passcode" in name or "pair" in msg.lower():
            raise UserError("Unlock the iPhone, tap Trust and enter the passcode, then press Find iPhone again.")
        raise UserError("Could not talk to the iPhone (%s). Check the cable or the Wi-Fi setting and retry." % msg)


def iphone_devices(body):
    list_devices, _ = _pmd()
    try:
        raw = list_devices()
    except Exception as e:
        raise UserError("Could not list devices: %s" % e)
    devs = {}
    for d in raw:
        udid = getattr(d, "serial", None)
        conn = getattr(d, "connection_type", None) or "USB"
        if not udid:
            continue
        if udid in devs and devs[udid]["conn"] == "USB":
            continue
        devs[udid] = {"udid": udid, "conn": conn}
    out = []
    for d in devs.values():
        ld = None
        try:
            ld = _lockdown(d["udid"], d["conn"])
            d["name"] = ld.get_value(key="DeviceName")
            d["model"] = ld.get_value(key="ProductType")
            d["ios"] = ld.get_value(key="ProductVersion")
            d["ok"] = True
        except UserError as e:
            d["ok"], d["error"] = False, str(e)
        finally:
            _close(ld)
        out.append(d)
    return {"devices": out}


def _normalize_apps(apps):
    if isinstance(apps, dict):
        rows = []
        for k, v in apps.items():
            v = dict(v or {})
            v.setdefault("CFBundleIdentifier", k)
            rows.append(v)
        return rows
    return list(apps or [])


def iphone_overview(body):
    udid, conn = body.get("udid"), body.get("conn") or "USB"
    ld = _lockdown(udid, conn)
    try:
        disk = {}
        try:
            disk = ld.get_value(domain="com.apple.disk_usage") or {}
        except Exception:
            pass
        total = disk.get("TotalDiskCapacity") or disk.get("TotalDataCapacity")
        free = disk.get("AmountDataAvailable") or disk.get("TotalDataAvailable")
        try:
            from pymobiledevice3.services.installation_proxy import InstallationProxyService
        except Exception as e:
            raise UserError("iPhone support is incomplete: %s" % e)
        ip = InstallationProxyService(lockdown=ld)
        apps = None
        for attempt in (lambda: ip.get_apps(application_type="Any", calculate_sizes=True),
                        lambda: ip.get_apps(calculate_sizes=True)):
            try:
                apps = attempt()
                break
            except TypeError:
                continue
        if apps is None:
            apps = ip.browse(options={"ApplicationType": "Any", "ReturnAttributes": APP_ATTRS})
        rows = []
        for a in _normalize_apps(apps):
            bid = a.get("CFBundleIdentifier")
            if not bid:
                continue
            app_size = a.get("StaticDiskUsage")
            data_size = a.get("DynamicDiskUsage")
            if app_size is None and data_size is None and bid not in APP_TIPS:
                continue
            kind = a.get("ApplicationType") or ""
            row = {"name": a.get("CFBundleDisplayName") or a.get("CFBundleName") or bid, "bundle": bid,
                   "app": app_size, "data": data_size, "type": kind, "tip": APP_TIPS.get(bid, "")}
            if kind == "User":
                row["id"] = reg("app", udid=udid, conn=conn, bundle=bid, name=row["name"])
            rows.append(row)
        rows.sort(key=lambda r: -((r["data"] or 0) + (r["app"] or 0)))
        return {"total": total, "free": free, "apps": rows,
                "name": ld.get_value(key="DeviceName"), "ios": ld.get_value(key="ProductVersion")}
    finally:
        _close(ld)


def iphone_uninstall(body):
    rec = get_reg(body.get("id"), "app")
    ld = _lockdown(rec["udid"], rec["conn"])
    try:
        from pymobiledevice3.services.installation_proxy import InstallationProxyService
        InstallationProxyService(lockdown=ld).uninstall(rec["bundle"])
    except UserError:
        raise
    except Exception as e:
        raise UserError("Could not remove %s: %s" % (rec["name"], e))
    finally:
        _close(ld)
    drop_reg(body.get("id"))
    return {"ok": True}


def _afc(ld):
    try:
        from pymobiledevice3.services.afc import AfcService
    except Exception as e:
        raise UserError("iPhone support is incomplete: %s" % e)
    return AfcService(lockdown=ld)


def iphone_photos(body):
    udid, conn = body.get("udid"), body.get("conn") or "USB"
    ld = _lockdown(udid, conn)
    try:
        afc = _afc(ld)
        files, stack, count, total = [], ["/DCIM"], 0, 0
        while stack:
            d = stack.pop()
            try:
                names = afc.listdir(d)
            except Exception:
                continue
            for n in names:
                if n in (".", ".."):
                    continue
                p = d.rstrip("/") + "/" + n
                try:
                    st = afc.stat(p)
                except Exception:
                    continue
                if "DIR" in str(st.get("st_ifmt", "")).upper():
                    stack.append(p)
                    continue
                size = int(st.get("st_size", 0) or 0)
                count += 1
                total += size
                files.append((size, p))
        files.sort(reverse=True)
        items = []
        for size, p in files[:300]:
            if size < MIN_SHOW:
                break
            iid = reg("photo", udid=udid, conn=conn, remote=p, size=size)
            kind = "Video" if p.upper().endswith((".MOV", ".MP4", ".M4V")) else "Photo"
            items.append({"id": iid, "name": os.path.basename(p), "sub": kind + " · " + p, "size": size,
                          "risk": "safe"})
        return {"count": count, "total": total, "items": items}
    finally:
        _close(ld)


def iphone_export(body):
    ids = body.get("ids") or []
    by_dev = {}
    for iid in ids:
        rec = get_reg(iid, "photo")
        by_dev.setdefault((rec["udid"], rec["conn"]), []).append(rec)
    dest = os.path.join(EXPORT_DIR, "iPhone")
    os.makedirs(dest, exist_ok=True)
    saved, errors = 0, []
    for (udid, conn), recs in by_dev.items():
        ld = _lockdown(udid, conn)
        try:
            afc = _afc(ld)
            for rec in recs:
                local = os.path.join(dest, os.path.basename(rec["remote"]))
                try:
                    try:
                        try:
                            afc.pull(rec["remote"], dest, progress_bar=False)
                        except TypeError:
                            afc.pull(rec["remote"], dest)
                    except TypeError:
                        with open(local, "wb") as fh:
                            fh.write(afc.get_file_contents(rec["remote"]))
                    saved += 1
                except Exception as e:
                    errors.append("%s: %s" % (os.path.basename(rec["remote"]), e))
        finally:
            _close(ld)
    return {"saved": saved, "folder": dest, "errors": errors}


# ---------------------------------------------------------------- Mail (IMAP)
def _load_accounts():
    try:
        with open(ACCOUNTS_FILE) as fh:
            return json.load(fh)
    except Exception:
        return []


def _save_accounts(accs):
    os.makedirs(SUPPORT_DIR, exist_ok=True)
    with open(ACCOUNTS_FILE, "w") as fh:
        json.dump(accs, fh, indent=2)


def _kc_set(acct, pw):
    r = subprocess.run(["security", "add-generic-password", "-U", "-s", KC_SERVICE, "-a", acct, "-w", pw],
                       capture_output=True, text=True, timeout=30)
    if r.returncode != 0:
        raise UserError("Could not save the password in the Keychain.")


def _kc_get(acct):
    try:
        r = subprocess.run(["security", "find-generic-password", "-s", KC_SERVICE, "-a", acct, "-w"],
                           capture_output=True, text=True, timeout=30)
        return r.stdout.rstrip("\n") if r.returncode == 0 else None
    except Exception:
        return None


def _kc_del(acct):
    try:
        subprocess.run(["security", "delete-generic-password", "-s", KC_SERVICE, "-a", acct],
                       capture_output=True, timeout=30)
    except Exception:
        pass


def detect_host(addr):
    dom = addr.split("@")[-1].lower().strip()
    if dom in ("gmail.com", "googlemail.com"):
        return "imap.gmail.com"
    if dom in ("icloud.com", "me.com", "mac.com"):
        return "imap.mail.me.com"
    if dom in ("outlook.com", "hotmail.com", "live.com", "hotmail.it", "outlook.it"):
        return "outlook.office365.com"
    out = ""
    try:
        out = subprocess.run(["dig", "+short", "MX", dom], capture_output=True, text=True, timeout=15).stdout.lower()
    except Exception:
        pass
    if "google" in out:
        return "imap.gmail.com"
    if "outlook" in out or "office365" in out:
        return "outlook.office365.com"
    if "icloud" in out:
        return "imap.mail.me.com"
    if "aruba" in out:
        return "imaps.aruba.it"
    if "zoho" in out:
        return "imap.zoho.eu"
    return "imap." + dom


def _ssl_ctx():
    if certifi is not None:
        return ssl.create_default_context(cafile=certifi.where())
    return ssl.create_default_context()


def _connect(acc, password=None):
    pw = password if password is not None else _kc_get(acc["email"])
    if not pw:
        raise UserError("No password saved for %s. Remove the account and add it again." % acc["email"])
    try:
        M = imaplib.IMAP4_SSL(acc["host"], int(acc.get("port") or 993), ssl_context=_ssl_ctx(), timeout=60)
    except Exception as e:
        raise UserError("Could not reach %s (%s)." % (acc["host"], e))
    try:
        M.login(acc["email"], pw)
    except imaplib.IMAP4.error as e:
        try:
            M.logout()
        except Exception:
            pass
        hint = ""
        if acc["host"] == "imap.gmail.com":
            hint = " For Google accounts use an App Password, not the normal password."
        raise UserError("Login refused for %s.%s (%s)" % (acc["email"], hint, e))
    return M


def _logout(M):
    try:
        M.logout()
    except Exception:
        pass


LIST_RE = re.compile(r'^\((?P<flags>[^)]*)\)\s+(?P<delim>"(?:[^"\\]|\\.)*"|NIL)\s+(?P<name>.+)$')


def _folders(M):
    typ, data = M.list()
    out = []
    for raw in data or []:
        if raw is None:
            continue
        if isinstance(raw, tuple):
            line = raw[0].decode("utf-8", "replace") + '"' + raw[1].decode("utf-8", "replace") + '"'
        else:
            line = raw.decode("utf-8", "replace")
        line = re.sub(r"\{\d+\}$", "", line.strip())
        m = LIST_RE.match(line)
        if m:
            out.append({"flags": m.group("flags"), "name": m.group("name").strip()})
    return out


def _q(name):
    return name if name.startswith('"') else '"%s"' % name.replace("\\", "\\\\").replace('"', '\\"')


def _special(fl, flag):
    for f in fl:
        if flag.lower() in f["flags"].lower().split():
            return f["name"]
    return None


def _decode(value):
    if not value:
        return ""
    try:
        return str(make_header(decode_header(value))).strip()
    except Exception:
        return str(value).strip()


def _filename(raw):
    s = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw
    if "''" in s:  # RFC 2231: charset''percent-encoded
        cs, _, enc = s.partition("''")
        try:
            return unquote(enc, encoding=cs or "utf-8", errors="replace")
        except Exception:
            return unquote(enc)
    return _decode(s)


def _parse_fetch(fdata):
    msgs, cur = [], None
    start = re.compile(rb"^\d+ \(")
    for part in fdata or []:
        if isinstance(part, tuple):
            head = part[0] or b""
            if start.match(head):
                cur = {"meta": b"", "hdr": b""}
                msgs.append(cur)
            if cur is None:
                continue
            if b"HEADER.FIELDS" in head.upper():
                cur["meta"] += head
                cur["hdr"] = part[1] or b""
            else:
                cur["meta"] += re.sub(rb"\{\d+\}\s*$", b"", head)
                cur["meta"] += b' "' + (part[1] or b"").replace(b'"', b"") + b'" '
        elif isinstance(part, bytes):
            if start.match(part):
                cur = {"meta": part, "hdr": b""}
                msgs.append(cur)
            elif cur is not None:
                cur["meta"] += part
    out = []
    for m in msgs:
        uid = re.search(rb"UID (\d+)", m["meta"])
        size = re.search(rb"RFC822\.SIZE (\d+)", m["meta"])
        if not uid:
            continue
        names = []
        for raw in re.findall(rb'"(?:FILENAME|NAME)\*?"\s+"([^"]*)"', m["meta"], re.I):
            n = _filename(raw)
            if n and n not in names:
                names.append(n)
        hdr = email.message_from_bytes(m["hdr"] or b"")
        date = ""
        try:
            date = parsedate_to_datetime(hdr.get("Date")).strftime("%Y-%m-%d")
        except Exception:
            pass
        out.append({"uid": uid.group(1).decode(), "size": int(size.group(1)) if size else 0,
                    "from": _decode(hdr.get("From")), "subject": _decode(hdr.get("Subject")) or "(no subject)",
                    "date": date, "files": names})
    return out


def mail_accounts(body):
    accs = _load_accounts()
    return {"accounts": [{"email": a["email"], "host": a["host"], "has_password": bool(_kc_get(a["email"]))}
                         for a in accs]}


def mail_add(body):
    addr = (body.get("email") or "").strip()
    pw = body.get("password") or ""
    if "@" not in addr or not pw:
        raise UserError("Write the email address and the password.")
    host = (body.get("host") or "").strip() or detect_host(addr)
    acc = {"email": addr, "host": host, "port": 993}
    if host == "imap.gmail.com":
        pw = pw.replace(" ", "")
    M = _connect(acc, password=pw)
    _logout(M)
    _kc_set(addr, pw)
    accs = [a for a in _load_accounts() if a["email"].lower() != addr.lower()] + [acc]
    _save_accounts(accs)
    return mail_accounts({})


def mail_remove(body):
    addr = body.get("email") or ""
    _save_accounts([a for a in _load_accounts() if a["email"].lower() != addr.lower()])
    _kc_del(addr)
    return mail_accounts({})


def _account(addr):
    for a in _load_accounts():
        if a["email"].lower() == (addr or "").lower():
            return a
    raise UserError("Account not found: %s" % addr)


def _chunks(seq, n):
    for i in range(0, len(seq), n):
        yield seq[i:i + n]


def _scan_account(acc, min_mb):
    M = _connect(acc)
    results = []
    try:
        fl = _folders(M)
        gmail = acc["host"] == "imap.gmail.com"
        if gmail:
            targets = [(_special(fl, "\\All") or "INBOX", ["X-GM-RAW", '"has:attachment larger:%dM"' % min_mb])]
        else:
            skip = ("\\noselect", "\\trash", "\\junk", "\\drafts", "\\nonexistent")
            targets = [(f["name"], ["LARGER", str(min_mb * 1024 * 1024)]) for f in fl
                       if not any(s in f["flags"].lower() for s in skip)] or [("INBOX", ["LARGER", str(min_mb * 1048576)])]
        for folder, crit in targets:
            try:
                typ, _ = M.select(_q(folder), readonly=True)
            except Exception:
                continue
            if typ != "OK":
                continue
            typ, data = M.uid("SEARCH", *crit)
            if typ != "OK":
                continue
            uids = data[0].split() if data and data[0] else []
            for batch in _chunks(uids, 150):
                typ, fdata = M.uid("FETCH", b",".join(batch).decode(),
                                   "(UID RFC822.SIZE BODYSTRUCTURE BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)])")
                if typ != "OK":
                    continue
                for msg in _parse_fetch(fdata):
                    msg["account"] = acc["email"]
                    msg["id"] = reg("mail", acct=acc["email"], folder=folder, uid=msg["uid"], size=msg["size"],
                                    subject=msg["subject"], date=msg["date"])
                    results.append(msg)
    finally:
        _logout(M)
    return results


def mail_scan(body):
    min_mb = max(1, min(int(body.get("min_mb") or 5), 500))
    accs = [_account(body["email"])] if body.get("email") else _load_accounts()
    if not accs:
        raise UserError("Add an email account first.")
    items, errors = [], []
    for acc in accs:
        try:
            items += _scan_account(acc, min_mb)
        except UserError as e:
            errors.append(str(e))
    items.sort(key=lambda x: -x["size"])
    for it in items:
        it["name"] = it["subject"]
    return {"items": items, "errors": errors}


def _group_mail(ids):
    groups = {}
    for iid in ids:
        rec = get_reg(iid, "mail")
        groups.setdefault((rec["acct"], rec["folder"]), []).append((iid, rec))
    return groups


def _safe_name(s, limit=120):
    s = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "-", s or "").strip(" .")
    return (s or "file")[:limit]


def _unique(path):
    if not os.path.exists(path):
        return path
    stem, ext = os.path.splitext(path)
    i = 2
    while os.path.exists("%s %d%s" % (stem, i, ext)):
        i += 1
    return "%s %d%s" % (stem, i, ext)


def mail_save(body):
    saved, errors = 0, []
    for (acct, folder), recs in _group_mail(body.get("ids") or []).items():
        M = _connect(_account(acct))
        try:
            M.select(_q(folder), readonly=True)
            for iid, rec in recs:
                try:
                    typ, data = M.uid("FETCH", rec["uid"], "(BODY.PEEK[])")
                    raw = next((p[1] for p in data or [] if isinstance(p, tuple)), None)
                    if not raw:
                        raise UserError("message not found")
                    msg = email.message_from_bytes(raw)
                    folder_name = _safe_name("%s %s" % (rec.get("date") or "", rec.get("subject") or ""), 80)
                    dest = os.path.join(EXPORT_DIR, "Mail", _safe_name(acct), folder_name)
                    for part in msg.walk():
                        fn = part.get_filename()
                        if not fn or part.is_multipart():
                            continue
                        payload = part.get_payload(decode=True)
                        if payload is None:
                            continue
                        os.makedirs(dest, exist_ok=True)
                        with open(_unique(os.path.join(dest, _safe_name(_decode(fn)))), "wb") as fh:
                            fh.write(payload)
                        saved += 1
                except Exception as e:
                    errors.append("%s: %s" % (rec.get("subject"), e))
        finally:
            _logout(M)
    return {"saved": saved, "folder": os.path.join(EXPORT_DIR, "Mail"), "errors": errors}


def mail_trash(body):
    moved, done, errors = 0, [], []
    for (acct, folder), recs in _group_mail(body.get("ids") or []).items():
        M = _connect(_account(acct))
        try:
            trash = _special(_folders(M), "\\Trash")
            typ, _ = M.select(_q(folder))
            if typ != "OK":
                errors.append("Could not open %s in %s" % (folder, acct))
                continue
            caps = [c.decode() if isinstance(c, bytes) else c for c in (M.capabilities or ())]
            for batch in _chunks(recs, 200):
                uidset = ",".join(r["uid"] for _, r in batch)
                if trash and trash != folder:
                    if "MOVE" in caps:
                        typ, _ = M.uid("MOVE", uidset, _q(trash))
                    else:
                        typ, _ = M.uid("COPY", uidset, _q(trash))
                        if typ == "OK":
                            M.uid("STORE", uidset, "+FLAGS", "(\\Deleted)")
                            M.expunge()
                else:
                    typ, _ = M.uid("STORE", uidset, "+FLAGS", "(\\Deleted)")
                    M.expunge()
                if typ == "OK":
                    moved += len(batch)
                    for iid, _ in batch:
                        done.append(iid)
                        drop_reg(iid)
                else:
                    errors.append("Server refused the move in %s" % acct)
        finally:
            _logout(M)
    return {"moved": moved, "done": done, "errors": errors}


def mail_empty_trash(body):
    acc = _account(body.get("email"))
    M = _connect(acc)
    try:
        trash = _special(_folders(M), "\\Trash")
        if not trash:
            raise UserError("No Trash folder found for %s." % acc["email"])
        typ, _ = M.select(_q(trash))
        if typ != "OK":
            raise UserError("Could not open the Trash of %s." % acc["email"])
        typ, data = M.uid("SEARCH", "ALL")
        uids = data[0].split() if data and data[0] else []
        for batch in _chunks(uids, 500):
            M.uid("STORE", b",".join(batch).decode(), "+FLAGS", "(\\Deleted)")
        if uids:
            M.expunge()
        return {"deleted": len(uids)}
    finally:
        _logout(M)


# ---------------------------------------------------------------- server
def mac_scan(body):
    return scan_mac()


def mac_system(body):
    return scan_system()


def open_url(body):
    url = str(body.get("url") or "")
    if not url.startswith("https://"):
        raise UserError("Only https links can be opened.")
    subprocess.run(["open", url], timeout=20)
    return {"ok": True}


def quit_app(body):
    threading.Timer(0.5, lambda: os._exit(0)).start()
    return {"ok": True}


ROUTES = {
    "mac_scan": mac_scan, "mac_system": mac_system, "mac_admin": mac_admin, "mac_big": scan_big,
    "mac_nm": scan_node_modules, "mac_delete": mac_delete, "mac_reveal": mac_reveal,
    "iphone_devices": iphone_devices, "iphone_overview": iphone_overview, "iphone_uninstall": iphone_uninstall,
    "iphone_photos": iphone_photos, "iphone_export": iphone_export,
    "mail_accounts": mail_accounts, "mail_add": mail_add, "mail_remove": mail_remove, "mail_scan": mail_scan,
    "mail_save": mail_save, "mail_trash": mail_trash, "mail_empty_trash": mail_empty_trash,
    "open_url": open_url, "quit": quit_app,
}


class Handler(BaseHTTPRequestHandler):
    server_version = "Clean3000"

    def log_message(self, fmt, *args):
        pass

    def _host_ok(self):
        host = (self.headers.get("Host") or "").lower()
        return host in ("127.0.0.1:%d" % PORT, "localhost:%d" % PORT)

    def _send(self, code, payload, ctype="application/json"):
        body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self._host_ok():
            return self._send(403, {"error": "forbidden"})
        if self.path.split("?")[0] in ("/", "/index.html"):
            with open(os.path.join(APP_DIR, "index.html"), "rb") as fh:
                return self._send(200, fh.read(), "text/html; charset=utf-8")
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if not self._host_ok() or self.headers.get("X-Clean3000-Token") != TOKEN:
            return self._send(403, {"error": "forbidden"})
        name = self.path.split("?")[0].rsplit("/", 1)[-1]
        fn = ROUTES.get(name)
        if not fn or not self.path.startswith("/api/"):
            return self._send(404, {"error": "unknown action"})
        try:
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length) or b"{}") if length else {}
            self._send(200, fn(body))
        except UserError as e:
            self._send(400, {"error": str(e)})
        except Exception as e:
            print("Error in %s: %r" % (name, e), flush=True)
            self._send(500, {"error": "%s: %s" % (e.__class__.__name__, e)})


def start_server():
    """Start the local server in a background thread and return the app address."""
    global PORT
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    PORT = server.server_address[1]
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return "http://127.0.0.1:%d/#t=%s" % (PORT, TOKEN)


def main():
    url = start_server()
    print("Clean3000 %s is running." % VERSION)
    print("If the browser did not open, paste this address into it:\n  %s" % url)
    print("Close this window (or press Quit in the app) to stop Clean3000.", flush=True)
    if "--no-browser" not in sys.argv:
        threading.Timer(0.6, lambda: webbrowser.open(url)).start()
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
