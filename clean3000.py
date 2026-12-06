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

VERSION = "1.1"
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
    ("Homebrew downloads", H("Library", "Caches", "Homebrew")),
    ("pip cache", H("Library", "Caches", "pip")),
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

    def child_group(key, title, root, note, risk="safe", skip=()):
        paths = [p for p in children(root) if p not in skip]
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
                "Temporary files apps rebuild on their own. Close the apps before cleaning.",
                skip=(H("Library", "Caches", "Homebrew"), H("Library", "Caches", "pip")))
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


# ================================================================ SPEED
STATE_FILE = os.path.join(SUPPORT_DIR, "state.json")


def _run(args, timeout=30):
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except Exception as e:
        return 1, "", str(e)


def _state():
    try:
        with open(STATE_FILE) as fh:
            return json.load(fh)
    except Exception:
        return {}


def _save_state(st):
    os.makedirs(SUPPORT_DIR, exist_ok=True)
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(st, fh)
    os.replace(tmp, STATE_FILE)


# ---------------------------------------------------------------- parsers (pure, unit tested)
def parse_vm_stat(text):
    """vm_stat output -> dict of page counts plus page size."""
    out = {"page_size": 4096}
    m = re.search(r"page size of (\d+) bytes", text)
    if m:
        out["page_size"] = int(m.group(1))
    for line in text.splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        v = v.strip().rstrip(".")
        if v.isdigit():
            out[k.strip().strip('"').lower()] = int(v)
    return out


def memory_used(vm, total):
    """Like Activity Monitor: app memory + wired + compressed."""
    ps = vm.get("page_size", 4096)
    anon = vm.get("anonymous pages")
    if anon is None:  # older macOS without the anonymous counter
        anon = vm.get("pages active", 0) + vm.get("pages inactive", 0) - vm.get("file-backed pages", 0)
    app = max(0, anon - vm.get("pages purgeable", 0))
    used = (app + vm.get("pages wired down", 0) + vm.get("pages occupied by compressor", 0)) * ps
    return max(0, min(total, used)), vm.get("pages occupied by compressor", 0) * ps


def parse_swap(text):
    """'total = 2048.00M  used = 1234.50M  free = 813.50M  (encrypted)' -> used bytes, total bytes."""
    def val(name):
        m = re.search(name + r"\s*=\s*([\d.]+)([KMGT])", text)
        if not m:
            return 0
        mult = {"K": 1024, "M": 1024 ** 2, "G": 1024 ** 3, "T": 1024 ** 4}[m.group(2)]
        return int(float(m.group(1)) * mult)
    return val("used"), val("total")


def parse_boottime(text):
    m = re.search(r"sec\s*=\s*(\d+)", text)
    return int(m.group(1)) if m else None


def parse_therm(text):
    """pmset -g therm -> CPU speed limit in percent (100 = no throttling)."""
    m = re.search(r"CPU_Speed_Limit\s*=\s*(\d+)", text)
    return int(m.group(1)) if m else 100


def parse_battery(data):
    """ioreg -rn AppleSmartBattery -a (plist bytes) -> dict or None."""
    try:
        arr = plistlib.loads(data)
    except Exception:
        return None
    if not arr:
        return None
    b = arr[0] if isinstance(arr, list) else arr
    design = b.get("DesignCapacity") or 0
    full = b.get("AppleRawMaxCapacity") or b.get("MaxCapacity") or 0
    if full and full <= 100 and b.get("NominalChargeCapacity"):
        full = b.get("NominalChargeCapacity")
    health = round(100.0 * full / design) if design and full else None
    if health is not None:
        health = max(1, min(100, health))
    return {"cycles": b.get("CycleCount"), "design_cycles": b.get("DesignCycleCount9C") or 1000,
            "health": health, "charging": bool(b.get("IsCharging")), "plugged": bool(b.get("ExternalConnected")),
            "percent": b.get("CurrentCapacity") if (b.get("CurrentCapacity") or 0) <= 100 else None}


def parse_ps(text):
    """ps -axo pid=,rss=,%cpu=,comm= -> list of (pid, rss_bytes, cpu, path)."""
    out = []
    for line in text.splitlines():
        parts = line.strip().split(None, 3)
        if len(parts) < 4:
            continue
        try:
            out.append((int(parts[0]), int(parts[1]) * 1024, float(parts[2].replace(",", ".")), parts[3]))
        except ValueError:
            continue
    return out


def app_bundle(path):
    """Outermost .app bundle in an executable path, or None."""
    i = path.find(".app/")
    if i < 0:
        return path if path.endswith(".app") else None
    return path[: i + 4]


USER_APP_ROOTS = ("/Applications/", H("Applications") + "/")


def group_processes(procs):
    """Group processes by app bundle; returns list of dicts sorted by memory."""
    groups = {}
    for pid, rss, cpu, path in procs:
        bundle = app_bundle(path)
        key = bundle or os.path.basename(path) or path
        g = groups.setdefault(key, {"key": key, "bundle": bundle, "rss": 0, "cpu": 0.0, "count": 0, "pids": []})
        g["rss"] += rss
        g["cpu"] += cpu
        g["count"] += 1
        g["pids"].append(pid)
    out = []
    for g in groups.values():
        b = g["bundle"]
        name = os.path.basename(b)[:-4] if b else g["key"]
        g["name"] = name
        g["user_app"] = bool(b) and b.startswith(USER_APP_ROOTS)
        out.append(g)
    out.sort(key=lambda g: -g["rss"])
    return out


def parse_launchctl_disabled(text):
    """launchctl print-disabled -> {label: disabled_bool}."""
    out = {}
    for m in re.finditer(r'"([^"]+)"\s*=>\s*(true|false|disabled|enabled)', text):
        out[m.group(1)] = m.group(2) in ("true", "disabled")
    return out


# ---------------------------------------------------------------- status
def speed_status(body):
    total = 0
    code, out, _ = _run(["sysctl", "-n", "hw.memsize"])
    if code == 0 and out.strip().isdigit():
        total = int(out.strip())
    _, vmtxt, _ = _run(["vm_stat"])
    used, compressed = memory_used(parse_vm_stat(vmtxt), total) if total else (0, 0)
    _, lvl, _ = _run(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"])
    level = int(lvl.strip()) if lvl.strip().isdigit() else 1
    _, freepct, _ = _run(["sysctl", "-n", "kern.memorystatus_level"])
    pressure = 100 - int(freepct.strip()) if freepct.strip().isdigit() else (round(100 * used / total) if total else 0)
    _, sw, _ = _run(["sysctl", "-n", "vm.swapusage"])
    swap_used, swap_total = parse_swap(sw)
    _, bt, _ = _run(["sysctl", "-n", "kern.boottime"])
    boot = parse_boottime(bt)
    uptime = int(time.time() - boot) if boot else None
    _, th, _ = _run(["pmset", "-g", "therm"])
    speed_limit = parse_therm(th)
    _, pstxt, _ = _run(["ps", "-axo", "pid=,rss=,%cpu=,comm="])
    procs = parse_ps(pstxt)
    kernel = sum(c for pid, r, c, p in procs if pid == 0 or os.path.basename(p) == "kernel_task")
    try:
        bat = parse_battery(subprocess.run(["ioreg", "-rn", "AppleSmartBattery", "-a"], capture_output=True,
                                           timeout=20).stdout)
    except Exception:
        bat = None

    apps = []
    for g in group_processes(procs)[:40]:
        if g["rss"] < 50 * 1024 * 1024 and len(apps) >= 6:
            break
        item = {"name": g["name"], "rss": g["rss"], "cpu": round(g["cpu"], 1), "count": g["count"],
                "system": not g["user_app"]}
        if g["user_app"]:
            bid = ""
            try:
                with open(os.path.join(g["bundle"], "Contents", "Info.plist"), "rb") as fh:
                    bid = plistlib.load(fh).get("CFBundleIdentifier", "")
            except Exception:
                pass
            if bid:
                item["id"] = reg("app", bundle=g["bundle"], bid=bid, name=g["name"])
            else:
                item["system"] = True
        apps.append(item)
        if len(apps) >= 10:
            break

    disk = disk_info()
    tips = []
    if level >= 4 or pressure >= 80:
        tips.append("Memory pressure is high. Quit apps you are not using, starting from the top of Heavy apps now.")
    if swap_used >= 2 * 1024 ** 3:
        tips.append("Swap in use: %.1f GB. A restart clears it and is the fastest fix on an 8 GB Mac." % (swap_used / 1024 ** 3))
    if uptime and uptime > 7 * 86400:
        tips.append("The Mac has been on for %d days. Restart it once a week to keep it fast." % (uptime // 86400))
    if disk and disk["total"] and disk["free"] / disk["total"] < 0.15:
        tips.append("Less than 15% of the disk is free. macOS needs space for swap: clean the Mac tab first.")
    if speed_limit < 100 or kernel > 60:
        tips.append("The Mac is slowing itself down because of heat. Keep the vents free; if it happens often, have the fans cleaned.")
    return {"total": total, "used": used, "compressed": compressed, "level": level, "pressure": max(0, min(100, pressure)),
            "swap_used": swap_used, "swap_total": swap_total, "uptime": uptime, "speed_limit": speed_limit,
            "kernel_cpu": round(kernel, 1), "battery": bat, "disk": disk, "apps": apps, "tips": tips}


def speed_quit(body):
    rec = get_reg(body.get("id"), "app")
    bid = rec["bid"]
    if not re.match(r"^[A-Za-z0-9.\-_]+$", bid):
        raise UserError("This app cannot be quit from here.")
    code, _, err = _run(["osascript", "-e", 'tell application id "%s" to quit' % bid], timeout=60)
    if code != 0:
        if "-128" in err:
            raise UserError("%s did not quit (cancelled in the app)." % rec["name"])
        raise UserError("%s did not quit: %s" % (rec["name"], err.strip() or "unknown reason"))
    return {"ok": True}


def speed_restart(body):
    code, _, err = _run(["osascript", "-e", 'tell application "System Events" to restart'], timeout=60)
    if code != 0:
        raise UserError("macOS did not start the restart: " + (err.strip() or "unknown reason"))
    return {"ok": True}


# ---------------------------------------------------------------- startup items
KNOWN_AGENTS = [
    ("keystone", "Google Updater"), ("com.google.GoogleUpdater", "Google Updater"),
    ("com.adobe.ccxprocess", "Adobe Creative Cloud helper"), ("com.adobe.AdobeCreativeCloud", "Adobe Creative Cloud"),
    ("com.adobe.GC", "Adobe Genuine Service"), ("com.adobe.ARM", "Adobe Acrobat Updater"),
    ("com.adobe.acc", "Adobe Creative Cloud"), ("com.dropbox", "Dropbox"), ("us.zoom", "Zoom"),
    ("com.spotify", "Spotify"), ("com.microsoft.update", "Microsoft AutoUpdate"),
    ("com.microsoft.autoupdate", "Microsoft AutoUpdate"), ("com.microsoft.OneDrive", "OneDrive"),
    ("com.skype", "Skype"), ("com.teamviewer", "TeamViewer"), ("org.virtualbox", "VirtualBox"),
    ("com.oracle.java", "Java Updater"), ("com.logitech", "Logitech"), ("com.wacom", "Wacom"),
    ("com.docker", "Docker"), ("com.valvesoftware", "Steam"), ("com.epicgames", "Epic Games"),
]

AGENT_DIRS = [
    (H("Library", "LaunchAgents"), "gui", False, "Your account"),
    ("/Library/LaunchAgents", "gui", True, "All users"),
    ("/Library/LaunchDaemons", "system", True, "System service"),
]


def _friendly(label, program):
    low = label.lower()
    for key, name in KNOWN_AGENTS:
        if key.lower() in low:
            return name
    if program:
        b = app_bundle(program)
        if b:
            return os.path.basename(b)[:-4]
        return os.path.basename(program)
    return label


def _login_items():
    lines = ['set out to ""', 'tell application "System Events"', 'repeat with li in every login item',
             'set out to out & (name of li) & tab & (path of li) & linefeed', 'end repeat', 'end tell', 'return out']
    args = ["osascript"]
    for l in lines:
        args += ["-e", l]
    code, out, err = _run(args, timeout=60)
    if code != 0:
        return None, err.strip()
    items = []
    for line in out.splitlines():
        if "\t" in line:
            name, path = line.split("\t", 1)
            if name.strip():
                items.append((name.strip(), path.strip()))
    return items, ""


def speed_startup(body):
    uid = os.getuid()
    st = _state()
    items = []
    li, li_err = _login_items()
    for name, path in (li or []):
        items.append({"id": reg("login", name=name, path=path), "name": name, "sub": "Login item",
                      "on": True, "admin": False})
    for name, path in (st.get("removed_login_items") or {}).items():
        if li is not None and any(n == name for n, _ in li):
            continue
        items.append({"id": reg("login", name=name, path=path), "name": name, "sub": "Login item · off",
                      "on": False, "admin": False})
    _, gtxt, _ = _run(["launchctl", "print-disabled", "gui/%d" % uid])
    _, stxt, _ = _run(["launchctl", "print-disabled", "system"])
    disabled = {"gui": parse_launchctl_disabled(gtxt), "system": parse_launchctl_disabled(stxt)}
    for folder, domain, admin, where in AGENT_DIRS:
        for p in children(folder):
            if not p.endswith(".plist"):
                continue
            try:
                with open(p, "rb") as fh:
                    pl = plistlib.load(fh)
            except Exception:
                continue
            label = pl.get("Label") or os.path.basename(p)[:-6]
            if label.startswith("com.apple."):
                continue
            prog = pl.get("Program") or (pl.get("ProgramArguments") or [""])[0]
            off = disabled[domain].get(label, bool(pl.get("Disabled")))
            when = "runs at login" if pl.get("RunAtLoad") or pl.get("KeepAlive") else ""
            if pl.get("StartInterval"):
                iv = int(pl["StartInterval"])
                when = "runs every %s" % ("hour" if iv == 3600 else ("%d min" % (iv // 60) if iv < 3600 else "%d hours" % (iv // 3600)))
            sub = " · ".join(x for x in [where, folder.replace(HOME, "~", 1), when] if x)
            items.append({"id": reg("agent", label=label, path=p, domain=domain, admin=admin),
                          "name": _friendly(label, prog), "sub": sub, "label": label, "on": not off, "admin": admin})
    return {"items": items, "login_error": li_err if li is None else ""}


def _admin_sh(cmd, timeout=3600):
    esc = cmd.replace("\\", "\\\\").replace('"', '\\"')
    script = 'do shell script "%s" with administrator privileges' % esc
    code, out, err = _run(["osascript", "-e", script], timeout=timeout)
    if code != 0:
        if "-128" in err:
            raise UserError("Cancelled.")
        raise UserError(err.strip() or "The admin command did not run.")
    return out


def _shq(s):
    import shlex
    return shlex.quote(s)


def speed_startup_set(body):
    on = bool(body.get("on"))
    iid = body.get("id")
    uid = os.getuid()
    with _REG_LOCK:
        rec = _REG.get(iid)
    if not rec or rec.get("kind") not in ("login", "agent"):
        raise UserError("This item is no longer valid. Open the Speed tab again.")
    if rec["kind"] == "login":
        st = _state()
        removed = st.setdefault("removed_login_items", {})
        name, path = rec["name"], rec["path"]
        if on:
            if not path or not os.path.exists(path):
                raise UserError("%s is no longer installed." % name)
            esc = path.replace("\\", "\\\\").replace('"', '\\"')
            script = 'tell application "System Events" to make login item at end with properties {path:"%s", hidden:false}' % esc
            code, _, err = _run(["osascript", "-e", script])
            if code != 0:
                raise UserError("macOS refused: " + err.strip())
            removed.pop(name, None)
        else:
            esc = name.replace("\\", "\\\\").replace('"', '\\"')
            code, _, err = _run(["osascript", "-e", 'tell application "System Events" to delete login item "%s"' % esc])
            if code != 0:
                raise UserError("macOS refused: " + err.strip())
            removed[name] = path
        _save_state(st)
        return {"ok": True}
    label, path, domain = rec["label"], rec["path"], rec["domain"]
    if not re.match(r"^[A-Za-z0-9.\-_]+$", label):
        raise UserError("This item has an unusual name and is left as it is.")
    target = ("gui/%d/%s" % (uid, label)) if domain == "gui" else ("system/" + label)
    dom = ("gui/%d" % uid) if domain == "gui" else "system"
    if on:
        cmd = "launchctl enable %s; launchctl bootstrap %s %s 2>/dev/null; true" % (target, dom, _shq(path))
    else:
        cmd = "launchctl disable %s; launchctl bootout %s 2>/dev/null; true" % (target, target)
    if domain == "system":
        _admin_sh(cmd)
    else:
        code, _, err = _run(["/bin/sh", "-c", cmd])
    return {"ok": True}


# ---------------------------------------------------------------- visuals
def _read_bool(domain, key):
    code, out, _ = _run(["defaults", "read", domain, key])
    return code == 0 and out.strip() in ("1", "true", "YES")


def _read_float(domain, key):
    code, out, _ = _run(["defaults", "read", domain, key])
    try:
        return float(out.strip()) if code == 0 else None
    except ValueError:
        return None


def speed_visuals(body):
    return {"transparency": _read_bool("com.apple.universalaccess", "reduceTransparency"),
            "motion": _read_bool("com.apple.universalaccess", "reduceMotion"),
            "dock": _read_float("com.apple.dock", "autohide-delay") == 0.0,
            "dock_autohide": _read_bool("com.apple.dock", "autohide")}


def speed_visuals_set(body):
    key, on = body.get("key"), bool(body.get("on"))
    if key in ("transparency", "motion"):
        k = "reduceTransparency" if key == "transparency" else "reduceMotion"
        code, _, err = _run(["defaults", "write", "com.apple.universalaccess", k, "-bool", "true" if on else "false"])
        if code != 0:
            _run(["open", "x-apple.systempreferences:com.apple.preference.universalaccess?Seeing_Display"])
            return {"ok": False, "opened": True,
                    "message": "macOS protects this setting. System Preferences is open on Accessibility > Display: "
                               "tick \"%s\" there." % ("Reduce transparency" if key == "transparency" else "Reduce motion")}
        return {"ok": True, "message": "Saved. Log out and back in to see the change everywhere."}
    if key == "dock":
        if on:
            _run(["defaults", "write", "com.apple.dock", "autohide-delay", "-float", "0"])
            _run(["defaults", "write", "com.apple.dock", "autohide-time-modifier", "-float", "0.35"])
            _run(["defaults", "write", "com.apple.dock", "launchanim", "-bool", "false"])
        else:
            for k in ("autohide-delay", "autohide-time-modifier", "launchanim"):
                _run(["defaults", "delete", "com.apple.dock", k])
        _run(["killall", "Dock"])
        return {"ok": True, "message": "Dock updated."}
    raise UserError("Unknown setting.")


# ---------------------------------------------------------------- Spotlight
SPOTLIGHT_PLIST = "/System/Volumes/Data/.Spotlight-V100/VolumeConfiguration.plist"
SPOTLIGHT_SUGGEST = [H("Dropbox"), H("Downloads"), H("Library", "CloudStorage"), H("Developer"), H("Projects"),
                     H("Sites"), H("Movies"), H("Library", "Application Support", "MobileSync")]


def speed_spotlight(body):
    st = _state()
    excluded = [p for p in st.get("spotlight_excluded", [])]
    suggest = [p for p in SPOTLIGHT_SUGGEST if os.path.isdir(p) and p not in excluded]
    return {"excluded": [{"id": reg("spot", path=p), "path": p.replace(HOME, "~", 1)} for p in excluded],
            "suggest": [{"id": reg("spot", path=p), "path": p.replace(HOME, "~", 1)} for p in suggest]}


def _spotlight_cmd(path, add):
    """Root shell script that adds or removes one folder in Spotlight's privacy list."""
    head = ('F=%s; P=%s; PB=/usr/libexec/PlistBuddy; ' % (_shq(SPOTLIGHT_PLIST), _shq(path)))
    if add:
        body = ('i=0; found=0; while v=$($PB -c "Print :Exclusions:$i" "$F" 2>/dev/null); do '
                '[ "$v" = "$P" ] && found=1; i=$((i+1)); done; '
                '[ $found = 1 ] || defaults write "${F%.plist}" Exclusions -array-add "$P"; ')
    else:
        body = ('i=0; while v=$($PB -c "Print :Exclusions:$i" "$F" 2>/dev/null); do '
                'if [ "$v" = "$P" ]; then $PB -c "Delete :Exclusions:$i" "$F"; else i=$((i+1)); fi; done; ')
    return head + body + "killall mds 2>/dev/null; true"


def speed_spotlight_set(body):
    add = bool(body.get("add"))
    if body.get("pick"):
        code, out, err = _run(["osascript", "-e", 'POSIX path of (choose folder with prompt "Folder to keep out of Spotlight")'],
                              timeout=600)
        if code != 0:
            raise UserError("Cancelled.")
        path = os.path.realpath(out.strip())
        add = True
    else:
        with _REG_LOCK:
            rec = _REG.get(body.get("id"))
        if not rec or rec.get("kind") != "spot":
            raise UserError("This item is no longer valid. Open the Speed tab again.")
        path = rec["path"]
    if not os.path.isdir(path) or path in ("/", HOME, "/System", "/Applications", "/Users"):
        raise UserError("Pick a normal folder, not the whole disk or home folder.")
    try:
        _admin_sh(_spotlight_cmd(path, add), timeout=120)
    except UserError as e:
        if str(e) == "Cancelled.":
            raise
        _run(["open", "x-apple.systempreferences:com.apple.preference.spotlight?Privacy"])
        raise UserError("macOS did not allow the change. Spotlight settings are open on Privacy: "
                        "drag the folder there (or give Clean3000 Full Disk Access and retry).")
    st = _state()
    lst = st.setdefault("spotlight_excluded", [])
    if add and path not in lst:
        lst.append(path)
    if not add and path in lst:
        lst.remove(path)
    _save_state(st)
    return speed_spotlight({})


# ---------------------------------------------------------------- maintenance
LSREGISTER = ("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/"
              "Support/lsregister")
MAINT = {
    # key: (user command or None, root command or None)
    "dns": (None, "dscacheutil -flushcache; killall -HUP mDNSResponder"),
    "periodic": (None, "periodic daily weekly monthly"),
    "fonts": ("qlmanage -r cache >/dev/null 2>&1; qlmanage -r >/dev/null 2>&1; atsutil databases -removeUser >/dev/null 2>&1",
              "atsutil databases -remove >/dev/null 2>&1"),
    "openwith": (LSREGISTER + " -kill -r -domain local -domain system -domain user", None),
    "reindex": (None, "mdutil -E / >/dev/null"),
    "verify": (None, "diskutil verifyVolume / 2>&1 | tail -3"),
    "purge": (None, "purge"),
    "snapshots": (None, "tmutil thinlocalsnapshots / 999999999999 4 >/dev/null 2>&1"),
}
MAINT_NAMES = {"dns": "Flush DNS cache", "periodic": "Run maintenance scripts", "fonts": "Clear font and Quick Look caches",
               "openwith": "Rebuild \"Open With\" menu", "reindex": "Reindex Spotlight", "verify": "Verify disk",
               "purge": "Free inactive memory", "snapshots": "Thin Time Machine snapshots"}


def speed_maint(body):
    st = _state()
    return {"last": st.get("maint_last"), "tasks": [{"key": k, "name": MAINT_NAMES[k]} for k in MAINT]}


def speed_maint_run(body):
    keys = [k for k in (body.get("tasks") or []) if k in MAINT]
    if not keys:
        raise UserError("Pick at least one task.")
    before = disk_info()
    results = {}
    for k in keys:
        user_cmd = MAINT[k][0]
        if user_cmd:
            code, out, err = _run(["/bin/sh", "-c", user_cmd], timeout=900)
            results[k] = "ok" if code == 0 else (err.strip()[-200:] or "failed")
    root = [(k, MAINT[k][1]) for k in keys if MAINT[k][1]]
    if root:
        marker = "@@C3K@@"
        script = "; ".join("echo %s%s; %s" % (marker, k, c) for k, c in root)
        out = _admin_sh(script + "; true", timeout=3600)
        chunks = out.split(marker)
        for ch in chunks[1:]:
            k, _, rest = ch.partition("\n") if "\n" in ch else (ch.strip(), "", "")
            k = k.strip()
            msg = rest.strip()
            if k == "verify":
                results[k] = msg.splitlines()[-1] if msg else "done"
            elif results.get(k, "ok") == "ok":
                results[k] = "ok"
    after = disk_info()
    st = _state()
    st["maint_last"] = int(time.time())
    _save_state(st)
    freed = max(0, (after or {}).get("free", 0) - (before or {}).get("free", 0))
    return {"results": [{"key": k, "name": MAINT_NAMES[k], "result": results.get(k, "ok")} for k in keys],
            "freed": freed, "disk": after, "last": st["maint_last"]}


# ---------------------------------------------------------------- duplicates
SF_DATALESS = 0x40000000


def _digest(path, full=False):
    import hashlib
    h = hashlib.blake2b(digest_size=20)
    with open(path, "rb") as fh:
        if full:
            for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                h.update(chunk)
        else:
            h.update(fh.read(65536))
            try:
                fh.seek(-65536, 2)
            except OSError:
                pass
            h.update(fh.read(65536))
    return h.hexdigest()


def find_duplicates(paths_sizes, full_hash=True):
    """paths_sizes: list of (path, size, mtime). Returns groups of identical files, newest first in each group."""
    by_size = {}
    for p, s, m in paths_sizes:
        by_size.setdefault(s, []).append((p, s, m))
    groups = []
    for s, lst in by_size.items():
        if len(lst) < 2:
            continue
        by_quick = {}
        for p, s2, m in lst:
            try:
                by_quick.setdefault(_digest(p), []).append((p, s2, m))
            except Exception:
                continue
        for q in by_quick.values():
            if len(q) < 2:
                continue
            by_full = {}
            for p, s2, m in q:
                try:
                    by_full.setdefault(_digest(p, True) if full_hash else "q", []).append((p, s2, m))
                except Exception:
                    continue
            for f in by_full.values():
                if len(f) >= 2:
                    f.sort(key=lambda x: -x[2])
                    groups.append(f)
    groups.sort(key=lambda g: -(g[0][1] * (len(g) - 1)))
    return groups


def scan_duplicates(body):
    min_mb = max(1, min(int(body.get("min_mb") or 5), 10000))
    args = ["find", HOME, "-xdev", "(", "-path", H("Library"), "-o", "-path", H(".Trash")]
    for n in PRUNE_NAMES:
        args += ["-o", "-name", n]
    args += [")", "-prune", "-o", "-type", "f", "-size", "+%dk" % (min_mb * 1024), "-print0"]
    cands = []
    for p in _find(args):
        try:
            st = os.lstat(p)
        except Exception:
            continue
        if getattr(st, "st_flags", 0) & SF_DATALESS or st.st_blocks * 512 < st.st_size * 0.5:
            continue  # cloud placeholder: reading it would download it
        cands.append((p, st.st_size, st.st_mtime))
    groups = find_duplicates(cands)
    items = []
    for g in groups[:400]:
        keep = g[0][0]
        for p, s, m in g[1:]:
            note = "Same as " + keep.replace(HOME, "~", 1) + " (kept, newest)"
            if "/Dropbox" in p or "/CloudStorage/" in p:
                note += " · synced folder: deleted from the cloud too"
            iid = reg("fs", path=p, mode="trash", root=os.path.dirname(p), size=s)
            items.append({"id": iid, "name": os.path.basename(p), "sub": p.replace(HOME, "~", 1), "size": s,
                          "risk": "caution", "note": note, "reveal": True})
    total = sum(i["size"] for i in items)
    return {"group": {"key": "dups", "title": "Duplicate files (%d groups)" % len(groups),
                      "note": "Same content, byte by byte. The newest copy of each file is kept; the extra copies go to the Trash.",
                      "items": items}, "total": total}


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
    "mac_dups": scan_duplicates,
    "speed_status": speed_status, "speed_quit": speed_quit, "speed_restart": speed_restart,
    "speed_startup": speed_startup, "speed_startup_set": speed_startup_set,
    "speed_visuals": speed_visuals, "speed_visuals_set": speed_visuals_set,
    "speed_spotlight": speed_spotlight, "speed_spotlight_set": speed_spotlight_set,
    "speed_maint": speed_maint, "speed_maint_run": speed_maint_run,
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
