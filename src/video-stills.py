#!/usr/bin/env python3
"""
Video Stills
- Stills: one full-resolution JPG every N seconds, with optional crop.
- Clip: preview with sound, pick a range, export it as MP4 or GIF, with optional crop.
Requires: tkinterdnd2, imageio-ffmpeg  (both free, installed via pip).
Preview sound uses afplay, built into macOS.
"""

import os
import re
import sys
import zlib
import time
import queue
import base64
import shutil
import struct
import tempfile
import threading
import json
import ssl
import urllib.request
import subprocess
import tkinter as tk
from tkinter import ttk, filedialog, messagebox

try:
    from tkinterdnd2 import TkinterDnD, DND_FILES
    DND_OK = True
except Exception:
    DND_OK = False

VIDEO_EXT = {".mp4", ".mov", ".m4v", ".mkv", ".avi", ".webm", ".mts", ".m2ts",
             ".mpg", ".mpeg", ".wmv", ".flv", ".3gp", ".mxf", ".ts"}

RATIOS = {"Original": None, "4:5": 4 / 5, "9:16": 9 / 16, "1:1": 1.0}

BG = "#3a3a3c"
PANEL = "#47474a"
PANEL_HOVER = "#525256"
LINE = "#5a5a5e"
TRACK = "#545458"
TEXT = "#e6e6e6"
MUTED = "#b0b0b4"
FAINT = "#86868a"
WHITE = "#f5f5f5"
VIDEO_BG = "#2c2c2e"
OUTLINE_BTN = "#4f4f53"
OUTLINE_HOVER = "#5c5c61"
TICK = "#68686c"
RED = "#ff6b6b"
FONT = "Helvetica"

PREVIEW_MAX_W = 960          # preview render cap, keeps playback light on older Macs
PLAY_FPS = 12
AUDIO_LATENCY = 0.06         # afplay start-up delay, seconds
AUDIO_CHUNK = 45.0           # preview sound is prepared in chunks of this length


# ================================================================ helpers

def get_ffmpeg():
    """Return a working ffmpeg: bundled imageio-ffmpeg first, system ffmpeg second."""
    candidates = []
    try:
        import imageio_ffmpeg
        candidates.append(imageio_ffmpeg.get_ffmpeg_exe())
    except Exception:
        pass
    for p in (shutil.which("ffmpeg"), "/usr/local/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg"):
        if p:
            candidates.append(p)
    for exe in candidates:
        try:
            subprocess.run([exe, "-version"], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, check=True, timeout=20)
            return exe
        except Exception:
            continue
    return None


def probe(ffmpeg, path, input_args=None):
    """Duration, displayed width/height (rotation applied), fps and audio presence."""
    proc = subprocess.run([ffmpeg, "-hide_banner"] + (input_args or []) + ["-i", path],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, errors="replace")
    err = proc.stderr
    m = re.search(r"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)", err)
    if not m:
        raise RuntimeError("Could not read this video.")
    h, mn, s = m.groups()
    duration = int(h) * 3600 + int(mn) * 60 + float(s)

    w = hgt = None
    fps = 25.0
    for line in err.splitlines():
        if "Video:" in line:
            mm = re.search(r"[ ,](\d{2,5})x(\d{2,5})[ ,\[]", line + " ")
            if mm:
                w, hgt = int(mm.group(1)), int(mm.group(2))
            mf = re.search(r"([\d.]+)\s*fps", line)
            if mf:
                try:
                    fps = float(mf.group(1)) or 25.0
                except ValueError:
                    pass
            break
    if not w:
        raise RuntimeError("Could not read the video size.")

    rot = 0
    r1 = re.search(r"rotate\s*:\s*(-?\d+)", err)
    r2 = re.search(r"rotation of (-?[\d.]+) degrees", err)
    if r1:
        rot = int(r1.group(1))
    elif r2:
        rot = int(round(float(r2.group(1))))
    if abs(rot) % 180 == 90:
        w, hgt = hgt, w
    return {"duration": duration, "w": w, "h": hgt, "fps": fps,
            "audio": "Audio:" in err}


def crop_box(w, h, ratio, pos):
    """Crop rectangle (cw, ch, x, y) for a ratio and a 0..1 position."""
    if not ratio:
        return w, h, 0, 0
    if w / h > ratio:                       # wider than target: cut the sides
        ch = h - h % 2
        cw = int(h * ratio)
        cw -= cw % 2
        x = int((w - cw) * pos)
        x -= x % 2
        return cw, ch, x, 0
    cw = w - w % 2                          # taller than target: cut top and bottom
    ch = int(w / ratio)
    ch -= ch % 2
    y = int((h - ch) * pos)
    y -= y % 2
    return cw, ch, 0, y


def crop_filter(info, ratio, pos):
    if not ratio:
        return None
    cw, ch, x, y = crop_box(info["w"], info["h"], ratio, pos)
    return f"crop={cw}:{ch}:{x}:{y}"


def timecode(sec):
    sec = int(sec)
    return f"{sec // 3600:02d}-{(sec % 3600) // 60:02d}-{sec % 60:02d}"


def fmt_time(t):
    t = max(0.0, t)
    tenths = int(round(t * 10))
    h, rest = divmod(tenths, 36000)
    m, rest = divmod(rest, 600)
    return f"{h:02d}:{m:02d}:{rest // 10:02d}.{rest % 10}"


def fmt_len(t):
    if t < 60:
        return f"{t:.1f} s"
    tenths = int(round(t * 10))
    m, rest = divmod(tenths, 600)
    return f"{m}:{rest // 10:02d}.{rest % 10}"


def fmt_tick(t, step):
    if step < 1:
        tenths = int(round(t * 10))
        m, rest = divmod(tenths, 600)
        return f"{m}:{rest // 10:02d}.{rest % 10}"
    total = int(round(t))
    m, s = divmod(total, 60)
    h, m = divmod(m, 60)
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"


def nice_step(span, target=10):
    for s in (0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600):
        if span / s <= target:
            return s
    return 3600


def parse_time(s):
    s = s.strip().replace(",", ".")
    if not s:
        raise ValueError
    total = 0.0
    for part in s.split(":"):
        total = total * 60 + float(part)
    return total


def ratio_tag(name):
    return "original" if name == "Original" else name.replace(":", "x")


def unique_path(path):
    if not os.path.exists(path):
        return path
    base, ext = os.path.splitext(path)
    i = 2
    while os.path.exists(f"{base}-{i}{ext}"):
        i += 1
    return f"{base}-{i}{ext}"


def dim_png_b64(alpha=165):
    """1x1 black PNG with transparency, used to dim the area outside the crop."""
    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data +
                struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))
    png = (b"\x89PNG\r\n\x1a\n" +
           chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0)) +
           chunk(b"IDAT", zlib.compress(b"\x00\x00\x00\x00" + bytes([alpha]))) +
           chunk(b"IEND", b""))
    return base64.b64encode(png).decode()


def run_with_progress(cmd, total, progress_cb, stop_event, proc_holder):
    """Run ffmpeg with -progress on stdout, reporting 0..1. Returns (ok, error_text)."""
    err_file = tempfile.TemporaryFile(mode="w+")
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=err_file,
                            text=True, errors="replace")
    proc_holder.append(proc)
    for line in proc.stdout:
        if stop_event.is_set():
            proc.terminate()
            break
        if line.startswith("out_time_ms=") or line.startswith("out_time_us="):
            try:
                us = int(line.split("=")[1])
                progress_cb(min(1.0, us / 1e6 / total) if total > 0 else 0)
            except ValueError:
                pass
    proc.wait()
    proc_holder.remove(proc)
    err_file.seek(0)
    err = err_file.read().strip().splitlines()
    err_file.close()
    return proc.returncode == 0, (err[-1] if err else "ffmpeg error")


# ================================================================ jobs

LAST_STILL_ERROR = ""


def extract_stills(ffmpeg, path, interval, ratio_name, pos, progress_cb, stop_event,
                   input_args=None, out_dir=None, base=None):
    """One JPG every `interval` seconds. Returns (output_folder, count).
    `path` can also be a web address (with input_args for its headers)."""
    input_args = input_args or []
    info = probe(ffmpeg, path, input_args)
    duration = info["duration"]
    ratio = RATIOS[ratio_name]
    vf = crop_filter(info, ratio, pos)

    base = base or os.path.splitext(os.path.basename(path))[0]
    suffix = "" if not ratio else f"-{ratio_tag(ratio_name)}"
    out_dir = out_dir or os.path.join(os.path.dirname(path), f"{base} stills")
    os.makedirs(out_dir, exist_ok=True)

    times = []
    t = 0.0
    while t < duration - 0.05:
        times.append(t)
        t += interval
    if not times:
        times = [0.0]

    count = 0
    for i, t in enumerate(times):
        if stop_event.is_set():
            break
        out_file = os.path.join(out_dir, f"{base}-{timecode(t)}{suffix}.jpg")
        cmd = [ffmpeg, "-hide_banner", "-loglevel", "error", "-y",
               "-ss", f"{t:.3f}"] + input_args + ["-i", path, "-frames:v", "1"]
        if vf:
            cmd += ["-vf", vf]
        cmd += ["-q:v", "1", "-qmin", "1", out_file]       # highest JPG quality
        r = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                           text=True, errors="replace")
        if os.path.exists(out_file) and os.path.getsize(out_file) > 0:
            count += 1
        else:
            global LAST_STILL_ERROR
            LAST_STILL_ERROR = (r.stderr or "").strip()[-400:]
        progress_cb(i + 1, len(times))
    return out_dir, count


def export_clip(ffmpeg, path, info, start, end, fmt, ratio_name, pos,
                keep_audio, gif_width, progress_cb, stop_event, proc_holder):
    """Export the cut as MP4 or GIF next to the source video. Returns output path."""
    dur = end - start
    ratio = RATIOS[ratio_name]
    crop = crop_filter(info, ratio, pos)
    base = os.path.splitext(os.path.basename(path))[0]
    ext = ".mp4" if fmt == "MP4" else ".gif"
    out = unique_path(os.path.join(os.path.dirname(path),
                                   f"{base}-{timecode(start)}-{ratio_tag(ratio_name)}{ext}"))

    cmd = [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostats", "-y",
           "-progress", "pipe:1",
           "-ss", f"{start:.3f}", "-i", path, "-t", f"{dur:.3f}"]

    if fmt == "MP4":
        if crop:
            cmd += ["-vf", crop]
        cmd += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "18",
                "-pix_fmt", "yuv420p", "-movflags", "+faststart"]
        if keep_audio and info.get("audio"):
            cmd += ["-c:a", "aac", "-b:a", "192k"]
        else:
            cmd += ["-an"]
    else:
        chain = []
        if crop:
            chain.append(crop)
        chain.append("fps=15")
        chain.append(f"scale='min({gif_width},iw)':-1:flags=lanczos")
        graph = (",".join(chain) +
                 ",split[a][b];[a]palettegen=stats_mode=diff[p];"
                 "[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle")
        cmd += ["-filter_complex", graph, "-an", "-loop", "0"]
    cmd.append(out)

    ok, err = run_with_progress(cmd, dur, progress_cb, stop_event, proc_holder)
    if stop_event.is_set():
        if os.path.exists(out):
            os.remove(out)
        return None
    if not ok:
        raise RuntimeError(err)
    return out


# ================================================================ links (YouTube and other sites)

LINK_DIR = os.path.join(os.path.expanduser("~"), "Downloads", "Video Stills")
SUPPORT_DIR = os.path.join(os.path.expanduser("~"), "Library", "Application Support",
                           "Video Stills")
# AV1 is left out: the bundled ffmpeg reads H.264 and VP9
STILLS_FORMAT = "bv*[vcodec!^=av01][protocol^=http]/b[vcodec!^=av01][protocol^=http]/bv*/b"
CLIP_FORMAT = "bv*[vcodec!^=av01]+ba/b[vcodec!^=av01]/bv*+ba/b"


QUALITIES = ["Best", "2160p", "1440p", "1080p", "720p"]


def quality_sort(quality):
    """yt-dlp sort: closest resolution at or below the choice (smallest side,
    so vertical videos work too); the nearest one above if nothing is below."""
    if not quality or quality == "Best":
        return []
    return ["-S", f"res:{int(quality.rstrip('p'))}"]


def is_link(text):
    t = text.strip().lower()
    return t.startswith(("http://", "https://", "www.", "youtu.be/", "youtube.com/"))


def normalise_link(text):
    t = text.strip()
    return t if t.lower().startswith(("http://", "https://")) else "https://" + t


def safe_name(title):
    name = re.sub(r'[\\/:*?"<>|\n\r\t]+', " ", title or "video").strip(" .")
    return (name or "video")[:80].strip()


def ssl_context():
    try:
        import certifi
        return ssl.create_default_context(cafile=certifi.where())
    except Exception:
        return ssl.create_default_context()


def get_ytdlp(status_cb):
    """yt-dlp (free) kept in Application Support; downloaded the first time,
    updated at most once a day so YouTube keeps working."""
    os.makedirs(SUPPORT_DIR, exist_ok=True)
    path = os.path.join(SUPPORT_DIR, "yt-dlp")
    asset = "yt-dlp_macos" if sys.platform == "darwin" else "yt-dlp_linux"
    if not os.path.exists(path):
        status_cb("Downloading the YouTube helper (first time only)…")
        url = "https://github.com/yt-dlp/yt-dlp/releases/latest/download/" + asset
        tmp = path + ".part"
        with urllib.request.urlopen(url, context=ssl_context(), timeout=120) as r, \
                open(tmp, "wb") as fh:
            shutil.copyfileobj(r, fh)
        os.chmod(tmp, 0o755)
        os.replace(tmp, path)
    elif time.time() - os.path.getmtime(path) > 86400:
        status_cb("Checking the YouTube helper for updates…")
        try:
            subprocess.run([path, "-U"], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=120)
        except Exception:
            pass
        try:
            os.utime(path)
        except OSError:
            pass
    return path


def ffmpeg_link(ffmpeg):
    """yt-dlp wants a folder with a program called ffmpeg: link the bundled one."""
    d = os.path.join(SUPPORT_DIR, "bin")
    os.makedirs(d, exist_ok=True)
    link = os.path.join(d, "ffmpeg")
    try:
        if os.path.islink(link) and os.readlink(link) != ffmpeg:
            os.remove(link)
        if not os.path.exists(link):
            os.symlink(ffmpeg, link)
    except OSError:
        pass
    return d


def last_error_line(text):
    lines = [l for l in (text or "").strip().splitlines() if l.strip()]
    for l in reversed(lines):
        if "ERROR" in l:
            return l.replace("ERROR:", "").strip()
    return lines[-1] if lines else "could not read this link"


BOT_HINTS = ("confirm you", "sign in", "cookies", "not a bot", "429")
BROWSERS = ("chrome", "safari", "firefox", "brave", "edge")


def needs_browser_session(message):
    m = (message or "").lower()
    return any(h in m for h in BOT_HINTS)


def resolve_link(ytdlp, url, quality="Best"):
    """Title, duration, direct stream address and headers of the best video stream.
    If YouTube asks to confirm you are not a bot, it retries with the YouTube
    session of a browser on this Mac (Chrome, Safari, Firefox...)."""
    base = [ytdlp, "-J", "--no-playlist", "--no-warnings", "-f", STILLS_FORMAT] + \
        quality_sort(quality)
    proc = subprocess.run(base + [url], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, errors="replace", timeout=180)
    if proc.returncode != 0 and needs_browser_session(proc.stderr):
        for b in BROWSERS:
            p2 = subprocess.run(base + ["--cookies-from-browser", b, url],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, errors="replace", timeout=180)
            if p2.returncode == 0:
                proc = p2
                break
    if proc.returncode != 0:
        raise RuntimeError(last_error_line(proc.stderr))
    info = json.loads(proc.stdout)
    fmt = info if info.get("url") else (info.get("requested_formats") or [{}])[0]
    if not fmt.get("url"):
        raise RuntimeError("no playable video stream found")
    return {"title": info.get("title") or "video",
            "url": fmt["url"],
            "headers": fmt.get("http_headers") or info.get("http_headers") or {},
            "height": fmt.get("height")}


def ffmpeg_http_args(headers):
    args = ["-reconnect", "1"]
    ua = next((v for k, v in headers.items() if k.lower() == "user-agent"), None)
    if ua:
        args += ["-user_agent", ua]
    rest = "".join(f"{k}: {v}\r\n" for k, v in headers.items() if k.lower() != "user-agent")
    if rest:
        args += ["-headers", rest]
    return args


def download_link(ytdlp, ffmpeg, url, progress_cb, stop_event, proc_holder, quality="1080p"):
    """Downloads the video (with sound) into ~/Downloads/Video Stills. Returns the file."""
    try:
        return _download_link(ytdlp, ffmpeg, url, progress_cb, stop_event, proc_holder,
                              quality_sort(quality))
    except RuntimeError as e:
        if not needs_browser_session(str(e)):
            raise
        last = e
        for b in BROWSERS:
            try:
                return _download_link(ytdlp, ffmpeg, url, progress_cb, stop_event,
                                      proc_holder,
                                      quality_sort(quality) + ["--cookies-from-browser", b])
            except RuntimeError as e2:
                last = e2
        raise last


def _download_link(ytdlp, ffmpeg, url, progress_cb, stop_event, proc_holder, extra):
    os.makedirs(LINK_DIR, exist_ok=True)
    cmd = [ytdlp] + extra + ["--no-playlist", "--newline", "--no-warnings", "--no-part",
           "-f", CLIP_FORMAT, "--merge-output-format", "mp4",
           "--ffmpeg-location", ffmpeg_link(ffmpeg),
           "-o", os.path.join(LINK_DIR, "%(title).80B.%(ext)s"),
           "--progress-template", "download:PROG %(progress._percent_str)s",
           "--print", "after_move:filepath", url]
    err_file = tempfile.TemporaryFile(mode="w+")
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=err_file,
                            text=True, errors="replace")
    proc_holder.append(proc)
    out_path = None
    for line in proc.stdout:
        if stop_event.is_set():
            proc.terminate()
            break
        line = line.strip()
        if line.startswith("PROG"):
            m = re.search(r"([\d.]+)%", line)
            if m:
                progress_cb(float(m.group(1)) / 100)
        elif line and os.path.isabs(line):
            out_path = line
    proc.wait()
    proc_holder.remove(proc)
    err_file.seek(0)
    err = err_file.read()
    err_file.close()
    if stop_event.is_set():
        return None
    if proc.returncode != 0 or not out_path or not os.path.exists(out_path):
        raise RuntimeError(last_error_line(err))
    return out_path


# ================================================================ small widgets

class Seg(tk.Frame):
    """Segmented control built from labels (macOS ignores colours on tk.Button)."""

    def __init__(self, parent, options, var, command=None, size=12):
        super().__init__(parent, bg=BG)
        self.var = var
        self.command = command
        self.size = size
        self.items = {}
        for opt in options:
            lbl = tk.Label(self, text=opt, font=(FONT, size), padx=12, pady=4,
                           cursor="hand2", highlightthickness=0)
            lbl.pack(side="left", padx=(0, 4))
            lbl.bind("<Button-1>", lambda e, o=opt: self.select(o))
            self.items[opt] = lbl
        var.trace_add("write", lambda *a: self.refresh())
        self.refresh()

    def select(self, opt):
        self.var.set(opt)
        if self.command:
            self.command()

    def refresh(self):
        for opt, lbl in self.items.items():
            on = self.var.get() == opt
            lbl.configure(bg=WHITE if on else PANEL, fg=BG if on else TEXT,
                          font=(FONT, self.size, "bold" if on else "normal"),
                          highlightbackground=WHITE if on else LINE)


def button(parent, text, command, primary=False, outline=False, size=12, padx=12, pady=4):
    """Label-based button with hover state."""
    if primary:
        bg, fg, hover, border = WHITE, BG, "#ffffff", WHITE
    elif outline:
        bg, fg, hover, border = OUTLINE_BTN, WHITE, OUTLINE_HOVER, OUTLINE_BTN
    else:
        bg, fg, hover, border = PANEL, TEXT, PANEL_HOVER, LINE
    lbl = tk.Label(parent, text=text, bg=bg, fg=fg, cursor="hand2", padx=padx, pady=pady,
                   font=(FONT, size, "bold" if primary else "normal"),
                   highlightthickness=0, highlightbackground=border)
    lbl.enabled = True

    def click(e):
        if lbl.enabled:
            command()
    lbl.bind("<Button-1>", click)
    lbl.bind("<Enter>", lambda e: lbl.enabled and lbl.configure(bg=hover))
    lbl.bind("<Leave>", lambda e: lbl.configure(bg=bg))

    def set_enabled(on):
        lbl.enabled = on
        lbl.configure(fg=fg if on else FAINT, cursor="hand2" if on else "arrow")
    lbl.set_enabled = set_enabled
    return lbl


class ThinBar(tk.Canvas):
    """4 px progress line."""

    def __init__(self, parent):
        super().__init__(parent, height=4, bg=TRACK, highlightthickness=0)
        self.value = 0
        self.bind("<Configure>", lambda e: self.redraw())

    def __setitem__(self, key, v):
        self.value = max(0, min(100, v))
        self.redraw()

    def redraw(self):
        self.delete("all")
        w = self.winfo_width()
        if self.value > 0:
            self.create_rectangle(0, 0, w * self.value / 100, 4, fill=WHITE, outline="")


class Slider(tk.Canvas):
    """Flat slider drawn on a canvas (ttk sliders render as a white box on macOS)."""

    def __init__(self, parent, variable, command=None, length=120):
        super().__init__(parent, width=length, height=18, bg=BG, highlightthickness=0,
                         cursor="hand2")
        self.var = variable
        self.command = command
        self.enabled = True
        self.bind("<Configure>", lambda e: self.redraw())
        self.bind("<ButtonPress-1>", self.on_mouse)
        self.bind("<B1-Motion>", self.on_mouse)
        variable.trace_add("write", lambda *a: self.redraw())

    def state(self, flags):
        self.enabled = "disabled" not in flags
        self.configure(cursor="hand2" if self.enabled else "arrow")
        self.redraw()

    def on_mouse(self, e):
        if not self.enabled:
            return
        w = max(1, self.winfo_width() - 14)
        v = max(0.0, min(1.0, (e.x - 7) / w))
        self.var.set(v)
        if self.command:
            self.command(v)

    def redraw(self):
        self.delete("all")
        w = self.winfo_width()
        try:
            v = float(self.var.get())
        except (tk.TclError, ValueError):
            v = 0.0
        x = 7 + (w - 14) * v
        self.create_rectangle(7, 8, w - 7, 10, fill=TRACK, outline="")
        if self.enabled:
            self.create_rectangle(7, 8, x, 10, fill=MUTED, outline="")
        col = WHITE if self.enabled else FAINT
        self.create_oval(x - 6, 3, x + 6, 15, fill=col, outline="")


class LinkEntry(tk.Entry):
    """Entry with a grey hint text while empty."""

    def __init__(self, parent, hint, **kw):
        super().__init__(parent, **kw)
        self.hint = hint
        self.showing_hint = False
        self.bind("<FocusIn>", lambda e: self.clear_hint())
        self.bind("<FocusOut>", lambda e: self.put_hint())
        self.put_hint()

    def put_hint(self):
        if not self.get():
            self.showing_hint = True
            self.insert(0, self.hint)
            self.configure(fg=FAINT)

    def clear_hint(self):
        if self.showing_hint:
            self.delete(0, "end")
            self.configure(fg=WHITE)
            self.showing_hint = False

    def value(self):
        return "" if self.showing_hint else self.get().strip()


def caption(parent, text):
    return tk.Label(parent, text=text, bg=BG, fg=MUTED, font=(FONT, 10))


# ================================================================ app

class App:
    def __init__(self, root):
        self.root = root
        self.ffmpeg = get_ffmpeg()
        self.afplay = shutil.which("afplay")
        self.msgs = queue.Queue()
        self.stop_event = threading.Event()
        self.procs = []
        self.worker = None
        self.worker_kind = None
        self.jobs = []
        self.last_dir = None
        self.tmp = tempfile.mkdtemp(prefix="videostills-")

        # clip state
        self.clip_path = None
        self.clip_info = None
        self.start = 0.0
        self.end = 0.0
        self.preview_time = 0.0
        self.preview_token = 0
        self.preview_after = None
        self.resize_after = None
        self.img = None
        self.dim_src = None
        self.dim_cache = {}
        self.crop_rect = None
        self.crop_axis = "x"
        self.crop_range = 0
        self.crop_drag = None
        self.crop_hover = False
        self.press_on_video = False
        self.zoom_view = (0.0, 1.0)
        self.zoom_drag = None
        self.ov_mode = None
        self.loop_on = True
        self.ov_drag = False
        self.resume_after_drag = False
        self.playing = False
        self.play_token = 0
        self.play_procs = []
        self.audio_cache = {}
        self.audio_lock = threading.Lock()
        self.audio_seq = 0
        self.sound_on = True

        root.title("Video Stills")
        root.geometry("1100x720")
        root.minsize(1060, 640)
        root.configure(bg=BG)

        style = ttk.Style()
        try:
            style.theme_use("clam")
        except Exception:
            pass
        style.configure("Bar.Horizontal.TProgressbar", troughcolor=TRACK, background=WHITE,
                        bordercolor=TRACK, lightcolor=WHITE, darkcolor=WHITE, thickness=4)
        style.configure("Dark.Horizontal.TScale", background=WHITE, troughcolor=TRACK,
                        bordercolor=BG, lightcolor=WHITE, darkcolor=WHITE)

        self.dim_src = tk.PhotoImage(data=dim_png_b64())

        # ---- top bar
        top = tk.Frame(root, bg=BG)
        top.pack(fill="x", padx=20, pady=(14, 10))
        self.tab = tk.StringVar(value="Clip")
        Seg(top, ["Stills", "Clip"], self.tab, self.show_tab, size=13).pack(side="left")
        self.open_btn = button(top, "Open folder", self.open_folder)
        self.open_btn.pack(side="right")
        self.open_btn.set_enabled(False)
        lk = tk.Frame(top, bg=BG)
        lk.pack(side="left", padx=(18, 0))
        self.link = LinkEntry(lk, "Paste a YouTube link", width=30, font=(FONT, 12),
                              bg=PANEL, fg=WHITE, insertbackground=WHITE, relief="flat",
                              highlightthickness=1, highlightbackground=LINE,
                              highlightcolor=WHITE)
        self.link.pack(side="left", ipady=4)
        self.link.bind("<Return>", lambda e: self.on_link())
        self.link_btn = button(lk, "Get", self.on_link, primary=True, size=12, padx=14)
        self.link_btn.pack(side="left", padx=(6, 0))
        self.q_stills = tk.StringVar(value="Best")
        self.q_clip = tk.StringVar(value="1080p")
        self.q_btn = tk.Label(lk, text="", bg=PANEL, fg=WHITE, font=(FONT, 12), padx=10,
                              pady=4, cursor="hand2", width=7)
        self.q_btn.pack(side="left", padx=(6, 0))
        self.q_btn.bind("<Button-1>", self.open_quality_menu)
        self.q_btn.bind("<Enter>", lambda e: self.q_btn.configure(bg=PANEL_HOVER))
        self.q_btn.bind("<Leave>", lambda e: self.q_btn.configure(bg=PANEL))
        self.info_lbl = tk.Label(top, text="", bg=BG, fg=MUTED, font=(FONT, 11))
        self.info_lbl.pack(side="left", expand=True)

        # ---- footer
        foot = tk.Frame(root, bg=BG)
        foot.pack(side="bottom", fill="x", padx=20, pady=(6, 10))
        self.bar = ThinBar(foot)
        self.bar.pack(fill="x", pady=(0, 6))
        row = tk.Frame(foot, bg=BG)
        row.pack(fill="x")
        self.stop_btn = button(row, "Stop", self.stop, size=11, pady=2)
        self.stop_btn.pack(side="right")
        self.stop_btn.set_enabled(False)
        self.status = tk.Label(row, text="Ready", bg=BG, fg=MUTED, font=(FONT, 11), anchor="w")
        self.status.pack(side="left", fill="x", expand=True)

        # ---- body
        self.body = tk.Frame(root, bg=BG)
        self.body.pack(fill="both", expand=True, padx=20)
        self.stills_frame = tk.Frame(self.body, bg=BG)
        self.clip_frame = tk.Frame(self.body, bg=BG)
        self.build_stills(self.stills_frame)
        self.build_clip(self.clip_frame)

        for seq in ("<space>", "<Left>", "<Right>", "<Shift-Left>", "<Shift-Right>",
                    "<Key-i>", "<Key-I>", "<Key-o>", "<Key-O>", "<Key-plus>", "<Key-equal>",
                    "<Key-minus>", "<Key-l>", "<Key-L>"):
            root.bind_all(seq, self.on_key)

        if not self.ffmpeg:
            self.set_status("ffmpeg not found. Run: python3 -m pip install imageio-ffmpeg", RED)

        self.show_tab()
        self.root.after(30, self.poll)

    # ------------------------------------------------------------ tabs

    def show_tab(self):
        self.update_quality_btn()
        if self.tab.get() != "Clip":
            self.stop_play()
        self.stills_frame.pack_forget()
        self.clip_frame.pack_forget()
        (self.stills_frame if self.tab.get() == "Stills" else self.clip_frame).pack(
            fill="both", expand=True)
        if hasattr(self, "status") and not self.busy():
            self.set_status("Ready")
        self.update_info()

    def update_info(self):
        if self.tab.get() == "Clip" and self.clip_info:
            i = self.clip_info
            self.info_lbl.configure(text=f"{os.path.basename(self.clip_path)}  ·  "
                                         f"{i['w']}×{i['h']}  ·  {fmt_time(i['duration'])}")
        elif self.tab.get() == "Clip":
            self.info_lbl.configure(text="Drop a video to preview and cut it")
        else:
            self.info_lbl.configure(text="Drop videos to export full-resolution stills")

    # ------------------------------------------------------------ stills tab

    def build_stills(self, f):
        self.drop = tk.Label(
            f, text=("Drop video files here" if DND_OK else "Drag and drop unavailable")
                    + "\n\nor click to choose\n\nor paste a YouTube link at the top",
            bg=PANEL, fg=TEXT, font=(FONT, 15), cursor="hand2")
        self.drop.configure(height=4)
        self.drop.pack(fill="both", expand=True, pady=(0, 14))
        self.drop.bind("<Button-1>", lambda e: self.choose_stills())
        if DND_OK:
            self.drop.drop_target_register(DND_FILES)
            self.drop.dnd_bind("<<Drop>>", self.on_drop_stills)
            self.drop.dnd_bind("<<DropEnter>>", lambda e: self.drop.configure(bg=PANEL_HOVER))
            self.drop.dnd_bind("<<DropLeave>>", lambda e: self.drop.configure(bg=PANEL))

        row = tk.Frame(f, bg=BG)
        row.pack(fill="x", pady=(0, 4))

        c1 = tk.Frame(row, bg=BG)
        c1.pack(side="left", padx=(0, 28))
        caption(c1, "EVERY").pack(anchor="w")
        r = tk.Frame(c1, bg=BG)
        r.pack(anchor="w", pady=(3, 0))
        self.interval = tk.StringVar(value="10")
        tk.Spinbox(r, from_=1, to=600, width=5, textvariable=self.interval,
                   font=(FONT, 13), justify="center", bg=PANEL, fg=WHITE,
                   insertbackground=WHITE, buttonbackground=PANEL, relief="flat",
                   highlightthickness=1, highlightbackground=LINE,
                   highlightcolor=WHITE).pack(side="left", ipady=3)
        tk.Label(r, text="seconds", bg=BG, fg=TEXT, font=(FONT, 12)).pack(side="left", padx=8)

        c2 = tk.Frame(row, bg=BG)
        c2.pack(side="left", padx=(0, 28))
        caption(c2, "CROP").pack(anchor="w")
        self.s_ratio = tk.StringVar(value="Original")
        Seg(c2, list(RATIOS), self.s_ratio, self.update_stills_crop_ui).pack(anchor="w", pady=(3, 0))

        c3 = tk.Frame(row, bg=BG)
        c3.pack(side="left", fill="x", expand=True)
        caption(c3, "CROP POSITION").pack(anchor="w")
        pr = tk.Frame(c3, bg=BG)
        pr.pack(fill="x", pady=(6, 0))
        self.s_lo = tk.Label(pr, text="Left / Top", bg=BG, fg=MUTED, font=(FONT, 10))
        self.s_lo.pack(side="left")
        self.s_pos = tk.DoubleVar(value=0.5)
        self.s_scale = Slider(pr, self.s_pos)
        self.s_scale.pack(side="left", fill="x", expand=True, padx=8)
        self.s_hi = tk.Label(pr, text="Right / Bottom", bg=BG, fg=MUTED, font=(FONT, 10))
        self.s_hi.pack(side="left")
        self.update_stills_crop_ui()

    def update_stills_crop_ui(self):
        on = bool(RATIOS[self.s_ratio.get()])
        self.s_scale.state(["!disabled"] if on else ["disabled"])
        for l in (self.s_lo, self.s_hi):
            l.configure(fg=MUTED if on else FAINT)

    def videos_from(self, paths):
        return [p for p in paths
                if os.path.isfile(p) and os.path.splitext(p)[1].lower() in VIDEO_EXT]

    def ask_videos(self, multiple):
        types = [("Video", " ".join("*" + e for e in sorted(VIDEO_EXT))), ("All files", "*.*")]
        if multiple:
            return filedialog.askopenfilenames(title="Choose video files", filetypes=types)
        p = filedialog.askopenfilename(title="Choose a video", filetypes=types)
        return [p] if p else []

    def on_drop_stills(self, event):
        self.drop.configure(bg=PANEL)
        self.add_stills(self.root.tk.splitlist(event.data))

    def choose_stills(self):
        files = self.ask_videos(True)
        if files:
            self.add_stills(files)

    def add_stills(self, paths):
        if not self.ffmpeg:
            messagebox.showerror("Video Stills", "ffmpeg not found.")
            return
        videos = self.videos_from(paths)
        if not videos:
            self.set_status("No video files recognised", RED)
            return
        try:
            iv = float(self.interval.get())
            if iv <= 0:
                raise ValueError
        except ValueError:
            self.set_status("Interval must be a positive number", RED)
            return
        if self.busy() and self.worker_kind != "stills":
            self.set_status("Wait for the clip export to finish", RED)
            return
        for v in videos:
            self.jobs.append((v, iv, self.s_ratio.get(), self.s_pos.get()))
        if not self.busy():
            self.start_worker(self.run_stills_queue, "stills")
        else:
            self.set_status(f"Added to queue ({len(self.jobs)} waiting)")

    def run_stills_queue(self):
        done_total = 0
        while self.jobs and not self.stop_event.is_set():
            path, iv, ratio_name, pos = self.jobs.pop(0)
            name = os.path.basename(path)
            waiting = len(self.jobs)

            def cb(i, n, name=name, waiting=waiting):
                extra = f"  ·  {waiting} in queue" if waiting else ""
                self.msgs.put(("progress", i / n * 100, f"{name}  ·  {i}/{n}{extra}"))

            try:
                self.msgs.put(("status", f"Reading {name}…"))
                out_dir, count = extract_stills(self.ffmpeg, path, iv, ratio_name, pos,
                                                cb, self.stop_event)
                self.last_dir = out_dir
                done_total += count
            except Exception as e:
                self.msgs.put(("error", f"{name}: {e}"))
        if self.stop_event.is_set():
            self.jobs.clear()
            self.msgs.put(("done", f"Stopped. {done_total} stills saved."))
        else:
            self.msgs.put(("done", f"Done. {done_total} stills saved."))

    # ------------------------------------------------------------ links

    def on_link(self):
        text = self.link.value()
        if not text or not is_link(text):
            self.set_status("Paste a YouTube link (or another video page address)", RED)
            return
        if not self.ffmpeg:
            messagebox.showerror("Video Stills", "ffmpeg not found.")
            return
        if self.busy():
            self.set_status("Wait for the current job to finish", RED)
            return
        url = normalise_link(text)
        self.root.focus_set()
        if self.tab.get() == "Stills":
            try:
                iv = float(self.interval.get())
                if iv <= 0:
                    raise ValueError
            except ValueError:
                self.set_status("Interval must be a positive number", RED)
                return
            args = (url, iv, self.s_ratio.get(), self.s_pos.get(), self.q_stills.get())
            self.start_worker(lambda: self.run_link_stills(*args), "stills")
        else:
            self.stop_play()
            q = self.q_clip.get()
            self.start_worker(lambda: self.run_link_clip(url, q), "clip")

    def quality_var(self):
        return self.q_stills if self.tab.get() == "Stills" else self.q_clip

    def update_quality_btn(self):
        if hasattr(self, "q_btn"):
            self.q_btn.configure(text=f"{self.quality_var().get()}  \u25be")

    def open_quality_menu(self, e):
        m = tk.Menu(self.root, tearoff=0)
        var = self.quality_var()
        for q in QUALITIES:
            m.add_radiobutton(label=q, value=q, variable=var, command=self.update_quality_btn)
        try:
            m.tk_popup(self.q_btn.winfo_rootx(),
                       self.q_btn.winfo_rooty() + self.q_btn.winfo_height())
        finally:
            m.grab_release()

    def run_link_stills(self, url, iv, ratio_name, pos, quality="Best"):
        status = lambda t: self.msgs.put(("status", t))
        try:
            yt = get_ytdlp(status)
            status("Reading the link…")
            info = resolve_link(yt, url, quality)
            if info.get("height"):
                status(f"Reading {info['height']}p stream…")
            base = safe_name(info["title"])

            def cb(i, n):
                self.msgs.put(("progress", i / n * 100, f"{base}  ·  {i}/{n}"))

            folder, n = extract_stills(self.ffmpeg, info["url"], iv, ratio_name, pos, cb,
                                       self.stop_event,
                                       input_args=ffmpeg_http_args(info["headers"]),
                                       out_dir=os.path.join(LINK_DIR, f"{base} stills"),
                                       base=base)
            self.last_dir = folder
            word = "Stopped." if self.stop_event.is_set() else "Done."
            self.msgs.put(("done", f"{word} {n} stills saved in Downloads / Video Stills"))
        except Exception as e:
            self.msgs.put(("error", f"Link: {e}"))
            self.msgs.put(("done", None))

    def run_link_clip(self, url, quality="1080p"):
        status = lambda t: self.msgs.put(("status", t))
        try:
            yt = get_ytdlp(status)
            status(f"Downloading the video ({quality})…")

            def cb(p):
                self.msgs.put(("progress", p * 100, f"Downloading the video  ·  {int(p * 100)}%"))

            path = download_link(yt, self.ffmpeg, url, cb, self.stop_event, self.procs,
                                 quality)
            if not path:
                self.msgs.put(("done", "Stopped."))
                return
            self.last_dir = os.path.dirname(path)
            self.msgs.put(("load_clip", path))
            self.msgs.put(("done", None))
        except Exception as e:
            self.msgs.put(("error", f"Link: {e}"))
            self.msgs.put(("done", None))

    # ------------------------------------------------------------ clip tab layout

    def build_clip(self, f):
        # video
        self.canvas = tk.Canvas(f, bg=VIDEO_BG, highlightthickness=0, cursor="hand2",
                                height=120)
        self.canvas.pack(fill="both", expand=True)
        self.canvas.bind("<Configure>", self.on_canvas_resize)
        self.canvas.bind("<ButtonPress-1>", self.video_press)
        self.canvas.bind("<B1-Motion>", self.video_motion)
        self.canvas.bind("<ButtonRelease-1>", self.video_release)
        self.canvas.bind("<Motion>", self.video_hover)
        self.canvas.bind("<Leave>", lambda e: self.set_crop_hover(False))
        if DND_OK:
            self.canvas.drop_target_register(DND_FILES)
            self.canvas.dnd_bind("<<Drop>>", self.on_drop_clip)

        # transport
        tr = tk.Frame(f, bg=BG)
        tr.pack(fill="x", pady=(10, 4))
        self.play_btn = tk.Canvas(tr, width=34, height=34, bg=BG, highlightthickness=0,
                                  cursor="hand2")
        self.play_btn.pack(side="left")
        self.play_btn.bind("<Button-1>", lambda e: self.toggle_play())
        self.sound_btn = tk.Label(tr, text="♪", bg=PANEL, fg=WHITE, font=(FONT, 14),
                                  width=2, cursor="hand2", highlightthickness=0,
                                  highlightbackground=LINE)
        self.sound_btn.pack(side="left", padx=(8, 14))
        self.sound_btn.bind("<Button-1>", lambda e: self.toggle_sound())
        self.time_lbl = tk.Label(tr, text=fmt_time(0), bg=BG, fg=WHITE, font=(FONT, 17, "bold"))
        self.time_lbl.pack(side="left")
        self.total_lbl = tk.Label(tr, text="/ " + fmt_time(0), bg=BG, fg=MUTED, font=(FONT, 12))
        self.total_lbl.pack(side="left", padx=(6, 28))
        for label, kind in (("−1s", -1), ("−1f", "-f"), ("+1f", "+f"), ("+1s", 1)):
            b = button(tr, label, lambda k=kind: self.step(k), size=11, padx=10)
            b.pack(side="left", padx=(0, 4))
        self.loop_btn = tk.Label(tr, text="\u21bb Loop", font=(FONT, 11, "bold"), padx=12, pady=4,
                                 cursor="hand2", highlightthickness=0)
        self.loop_btn.pack(side="left", padx=(14, 0))
        self.loop_btn.bind("<Button-1>", lambda e: self.toggle_loop())
        self.set_end_btn = button(tr, "Set end   O", self.set_end_here, outline=True, size=11)
        self.set_end_btn.pack(side="right")
        self.set_start_btn = button(tr, "Set start   I", self.set_start_here, outline=True,
                                    size=11)
        self.set_start_btn.pack(side="right", padx=(0, 8))

        # overview timeline
        caption(f, "FULL VIDEO").pack(anchor="w", pady=(6, 0))
        self.ov = tk.Canvas(f, height=30, bg=BG, highlightthickness=0, cursor="hand2")
        self.ov.pack(fill="x")
        self.ov.bind("<Configure>", lambda e: self.draw_overview())
        self.ov.bind("<ButtonPress-1>", self.ov_press)
        self.ov.bind("<B1-Motion>", self.ov_motion)
        self.ov.bind("<ButtonRelease-1>", self.ov_release)

        # zoom timeline
        zr = tk.Frame(f, bg=BG)
        zr.pack(fill="x", pady=(6, 0))
        caption(zr, "ZOOM").pack(side="left", anchor="s")
        button(zr, "Fit", self.fit_selection, size=10, padx=8, pady=1).pack(side="right")
        button(zr, "+", lambda: self.zoom_by(1 / 1.6), size=11, padx=8, pady=0).pack(
            side="right", padx=(6, 6))
        self.zoom_var = tk.DoubleVar(value=0.0)
        self.zoom_scale = Slider(zr, self.zoom_var, command=self.on_zoom_slider, length=120)
        self.zoom_scale.pack(side="right")
        button(zr, "\u2212", lambda: self.zoom_by(1.6), size=11, padx=8, pady=0).pack(
            side="right", padx=(0, 6))
        self.zt = tk.Canvas(f, height=44, bg=BG, highlightthickness=0, cursor="hand2")
        self.zt.pack(fill="x", pady=(2, 0))
        self.zt.bind("<Configure>", lambda e: self.draw_zoom())
        self.zt.bind("<ButtonPress-1>", self.zoom_press)
        self.zt.bind("<B1-Motion>", self.zoom_motion)
        self.zt.bind("<ButtonRelease-1>", self.zoom_release)
        for w in (self.zt, self.ov):
            w.bind("<MouseWheel>", self.on_wheel)
            w.bind("<Shift-MouseWheel>", lambda e: self.on_wheel(e, horizontal=True))
            w.bind("<Button-4>", self.on_wheel)
            w.bind("<Button-5>", self.on_wheel)

        # bottom controls
        bot = tk.Frame(f, bg=BG)
        bot.pack(fill="x", pady=(10, 0))

        self.start_var = tk.StringVar(value=fmt_time(0))
        self.end_var = tk.StringVar(value=fmt_time(0))
        for lbl, var in (("START", self.start_var), ("END", self.end_var)):
            box = tk.Frame(bot, bg=BG)
            box.pack(side="left", padx=(0, 10))
            caption(box, lbl).pack(anchor="w")
            e = tk.Entry(box, textvariable=var, width=10, font=(FONT, 13), justify="center",
                         bg=PANEL, fg=WHITE, insertbackground=WHITE, relief="flat",
                         highlightthickness=1, highlightbackground=LINE, highlightcolor=WHITE)
            e.pack(ipady=3, pady=(3, 0))
            e.bind("<Return>", lambda ev: (self.apply_time_fields(), self.root.focus_set()))
            e.bind("<FocusOut>", lambda ev: self.apply_time_fields())

        lb = tk.Frame(bot, bg=BG)
        lb.pack(side="left", padx=(4, 16))
        caption(lb, "LENGTH").pack(anchor="w")
        self.len_lbl = tk.Label(lb, text="0.0 s", bg=BG, fg=WHITE, font=(FONT, 15, "bold"),
                                width=7, anchor="w")
        self.len_lbl.pack(anchor="w", pady=(3, 0))

        fb = tk.Frame(bot, bg=BG)
        fb.pack(side="left", padx=(0, 16))
        caption(fb, "FORMAT").pack(anchor="w")
        self.fmt = tk.StringVar(value="MP4")
        Seg(fb, ["MP4", "GIF"], self.fmt, self.update_format_ui).pack(anchor="w", pady=(3, 0))

        cb = tk.Frame(bot, bg=BG)
        cb.pack(side="left", padx=(0, 16))
        caption(cb, "CROP").pack(anchor="w")
        self.c_ratio = tk.StringVar(value="Original")
        self.c_pos = tk.DoubleVar(value=0.5)
        Seg(cb, list(RATIOS), self.c_ratio, self.on_crop_change).pack(anchor="w", pady=(3, 0))

        self.slot = tk.Frame(bot, bg=BG)
        self.slot.pack(side="left")
        self.audio_box = tk.Frame(self.slot, bg=BG)
        caption(self.audio_box, "AUDIO").pack(anchor="w")
        self.audio_var = tk.StringVar(value="Keep")
        Seg(self.audio_box, ["Keep", "Mute"], self.audio_var).pack(anchor="w", pady=(3, 0))
        self.gif_box = tk.Frame(self.slot, bg=BG)
        caption(self.gif_box, "GIF WIDTH").pack(anchor="w")
        self.gif_w = tk.StringVar(value="720")
        Seg(self.gif_box, ["1080", "720", "480"], self.gif_w).pack(anchor="w", pady=(3, 0))

        self.export_btn = button(bot, "Export clip", self.export, primary=True, size=14,
                                 padx=22, pady=8)
        self.export_btn.pack(side="right", anchor="s")

        self.update_format_ui()
        self.draw_play_btn()
        self.update_sound_btn()
        self.update_loop_btn()

    def update_format_ui(self):
        self.audio_box.pack_forget()
        self.gif_box.pack_forget()
        (self.audio_box if self.fmt.get() == "MP4" else self.gif_box).pack(anchor="w")

    # ------------------------------------------------------------ clip loading

    def on_drop_clip(self, event):
        vids = self.videos_from(self.root.tk.splitlist(event.data))
        if vids:
            self.load_clip(vids[0])
        else:
            self.set_status("No video file recognised", RED)

    def choose_clip(self):
        files = self.ask_videos(False)
        if files:
            self.load_clip(files[0])

    def load_clip(self, path):
        if not self.ffmpeg:
            messagebox.showerror("Video Stills", "ffmpeg not found.")
            return
        try:
            info = probe(self.ffmpeg, path)
        except Exception as e:
            self.set_status(f"{os.path.basename(path)}: {e}", RED)
            return
        self.stop_play()
        self.clear_audio_cache()
        self.clip_path = path
        self.clip_info = info
        self.img = None
        self.start = 0.0
        self.end = min(10.0, info["duration"])
        self.c_pos.set(0.5)
        self.zoom_view = (0.0, info["duration"])
        self.sync_fields()
        self.fit_selection()
        self.total_lbl.configure(text="/ " + fmt_time(info["duration"]))
        self.update_info()
        self.update_sound_btn()
        self.draw_play_btn()
        self.request_preview(0.0)
        if not info["audio"]:
            self.set_status("This video has no audio track")
        else:
            self.set_status("Space to play  ·  ← → one frame  ·  Shift ← → one second  ·  "
                            "I / O set start and end  ·  + / − zoom")

    # ------------------------------------------------------------ preview geometry

    def preview_geom(self):
        cw = max(50, self.canvas.winfo_width())
        ch = max(50, self.canvas.winfo_height())
        w, h = self.clip_info["w"], self.clip_info["h"]
        scale = min(cw / w, ch / h, PREVIEW_MAX_W / w)
        pw, ph = max(2, int(w * scale)), max(2, int(h * scale))
        return scale, pw, ph, (cw - pw) // 2, (ch - ph) // 2

    def on_canvas_resize(self, e):
        if self.resize_after:
            self.root.after_cancel(self.resize_after)
        self.resize_after = self.root.after(180, self.after_resize)
        self.draw_preview()

    def after_resize(self):
        self.resize_after = None
        if not self.clip_path:
            self.draw_preview()
            return
        if self.playing:
            self.start_play(self.preview_time)
        else:
            self.request_preview(self.preview_time)

    # ------------------------------------------------------------ still preview

    def request_preview(self, t, debounce=0):
        if not self.clip_path:
            return
        self.preview_time = max(0.0, min(t, self.clip_info["duration"] - 0.02))
        if not self.zoom_drag and not (self.ov_mode and self.ov_mode[0] == "box"):
            self.follow_playhead()
        self.update_time_ui()
        if self.preview_after:
            self.root.after_cancel(self.preview_after)
            self.preview_after = None
        if debounce:
            self.preview_after = self.root.after(debounce, self.fetch_preview)
        else:
            self.fetch_preview()

    def fetch_preview(self):
        self.preview_after = None
        self.preview_token += 1
        token = self.preview_token
        t = self.preview_time
        _, pw, ph, _, _ = self.preview_geom()
        path = self.clip_path

        def work():
            proc = subprocess.run([self.ffmpeg, "-hide_banner", "-loglevel", "error",
                                   "-ss", f"{t:.3f}", "-i", path, "-frames:v", "1", "-an",
                                   "-vf", f"scale={pw}:{ph}", "-f", "image2pipe",
                                   "-vcodec", "ppm", "-"],
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            self.msgs.put(("still", token, proc.stdout))

        threading.Thread(target=work, daemon=True).start()

    # ------------------------------------------------------------ drawing

    def dim(self, w, h):
        key = (w, h)
        img = self.dim_cache.get(key)
        if img is None:
            if len(self.dim_cache) > 40:
                self.dim_cache.clear()
            img = self.dim_src.zoom(w, h)
            self.dim_cache[key] = img
        return img

    def draw_preview(self):
        c = self.canvas
        c.delete("all")
        cw, ch = c.winfo_width(), c.winfo_height()
        self.crop_rect = None
        if not self.clip_path:
            c.configure(cursor="hand2")
            c.create_text(cw / 2, ch / 2, fill=TEXT, font=(FONT, 16), justify="center",
                          text=("Drop a video here\n\nor click to choose\n\n"
                                "or paste a YouTube link at the top" if DND_OK
                                else "Click to choose a video\n\nor paste a YouTube link at the top"))
            return
        if not self.img:
            c.create_text(cw / 2, ch / 2, fill=MUTED, font=(FONT, 12), text="Loading…")
            return
        scale, pw, ph, ox, oy = self.preview_geom()
        iw, ih = self.img.width(), self.img.height()
        ox, oy = (cw - iw) // 2, (ch - ih) // 2
        c.create_image(ox, oy, anchor="nw", image=self.img)

        ratio_name = self.c_ratio.get()
        ratio = RATIOS[ratio_name]
        if not ratio:
            return
        vw, vh = self.clip_info["w"], self.clip_info["h"]
        bw, bh, bx, by = crop_box(vw, vh, ratio, self.c_pos.get())
        sx, sy = iw / vw, ih / vh
        x1, y1 = int(round(bx * sx)), int(round(by * sy))
        x2, y2 = min(iw, int(round((bx + bw) * sx))), min(ih, int(round((by + bh) * sy)))
        # dim outside the crop
        for (ax, ay, aw, ah) in ((0, 0, x1, ih), (x2, 0, iw - x2, ih),
                                 (x1, 0, x2 - x1, y1), (x1, y2, x2 - x1, ih - y2)):
            if aw > 0 and ah > 0:
                c.create_image(ox + ax, oy + ay, anchor="nw", image=self.dim(aw, ah))
        c.create_rectangle(ox + x1, oy + y1, ox + x2 - 1, oy + y2 - 1, outline=WHITE, width=2)
        self.crop_rect = (ox + x1, oy + y1, ox + x2, oy + y2)
        self.crop_axis = "x" if vw / vh > ratio else "y"
        self.crop_range = (iw - (x2 - x1)) if self.crop_axis == "x" else (ih - (y2 - y1))

        tid = c.create_text(ox + x2 - 10, oy + y1 + 10, anchor="ne", text=ratio_name,
                            fill=WHITE, font=(FONT, 11, "bold"))
        bb = c.bbox(tid)
        if bb:
            r = c.create_rectangle(bb[0] - 5, bb[1] - 3, bb[2] + 5, bb[3] + 3, fill=BG, outline="")
            c.tag_lower(r, tid)
        if (self.crop_hover or self.crop_drag) and self.crop_range > 2:
            mx, my = ox + (x1 + x2) / 2, oy + (y1 + y2) / 2
            arrow = "⇆" if self.crop_axis == "x" else "⇅"
            tid = c.create_text(mx, my, text=f"{arrow}  drag", fill=WHITE, font=(FONT, 12))
            bb = c.bbox(tid)
            if bb:
                r = c.create_rectangle(bb[0] - 12, bb[1] - 6, bb[2] + 12, bb[3] + 6,
                                       fill=BG, outline="")
                c.tag_lower(r, tid)

    def update_time_ui(self):
        self.time_lbl.configure(text=fmt_time(self.preview_time))
        self.draw_overview()
        self.draw_zoom()

    # ------------------------------------------------------------ video interactions

    def in_crop(self, x, y):
        r = self.crop_rect
        return bool(r and r[0] <= x <= r[2] and r[1] <= y <= r[3] and self.crop_range > 2)

    def set_crop_hover(self, on):
        if on != self.crop_hover:
            self.crop_hover = on
            if not self.playing:
                self.draw_preview()

    def video_hover(self, e):
        if not self.clip_path:
            return
        inside = self.in_crop(e.x, e.y)
        self.canvas.configure(cursor=("sb_h_double_arrow" if self.crop_axis == "x"
                                      else "sb_v_double_arrow") if inside else "hand2")
        self.set_crop_hover(inside)

    def video_press(self, e):
        if not self.clip_path:
            self.choose_clip()
            return
        self.press_on_video = True
        self.press_xy = (e.x, e.y)
        if self.in_crop(e.x, e.y):
            self.crop_drag = {"x": e.x, "y": e.y, "pos": self.c_pos.get(), "moved": False}

    def video_motion(self, e):
        d = self.crop_drag
        if not d:
            return
        delta = (e.x - d["x"]) if self.crop_axis == "x" else (e.y - d["y"])
        if abs(delta) > 3:
            d["moved"] = True
        if d["moved"] and self.crop_range > 0:
            self.c_pos.set(max(0.0, min(1.0, d["pos"] + delta / self.crop_range)))
            self.draw_preview()

    def video_release(self, e):
        moved = bool(self.crop_drag and self.crop_drag["moved"])
        self.crop_drag = None
        if self.press_on_video and not moved:
            dx = abs(e.x - self.press_xy[0]) + abs(e.y - self.press_xy[1])
            if dx < 6:
                self.toggle_play()
        self.press_on_video = False
        self.draw_preview()

    def on_crop_change(self):
        self.c_pos.set(0.5)
        self.draw_preview()

    # ------------------------------------------------------------ zoom view

    def min_span(self):
        return min(1.0, self.clip_info["duration"]) if self.clip_info else 1.0

    def set_view(self, v0, v1):
        d = self.clip_info["duration"]
        span = max(self.min_span(), min(d, v1 - v0))
        if v0 < 0:
            v0 = 0.0
        if v0 + span > d:
            v0 = d - span
        self.zoom_view = (max(0.0, v0), max(0.0, v0) + span)
        self.sync_zoom_slider()
        self.draw_overview()
        self.draw_zoom()

    def fit_selection(self):
        if not self.clip_info:
            return
        span = self.end - self.start
        pad = max(span * 0.12, 0.5)
        self.set_view(self.start - pad, self.end + pad)

    def zoom_by(self, factor, anchor_t=None):
        if not self.clip_info:
            return
        v0, v1 = self.zoom_view
        if anchor_t is None:
            anchor_t = self.preview_time if v0 <= self.preview_time <= v1 else (v0 + v1) / 2
        d = self.clip_info["duration"]
        span = max(self.min_span(), min(d, (v1 - v0) * factor))
        frac = (anchor_t - v0) / max(1e-6, v1 - v0)
        self.set_view(anchor_t - frac * span, anchor_t - frac * span + span)

    def sync_zoom_slider(self):
        if not self.clip_info:
            return
        import math
        d, m = self.clip_info["duration"], self.min_span()
        span = self.zoom_view[1] - self.zoom_view[0]
        if d <= m:
            z = 0.0
        else:
            z = 1 - math.log(max(m, span) / m) / math.log(d / m)
        self.zoom_lock = True
        self.zoom_var.set(max(0.0, min(1.0, z)))
        self.zoom_lock = False

    def on_zoom_slider(self, v):
        if getattr(self, "zoom_lock", False) or not self.clip_info:
            return
        d, m = self.clip_info["duration"], self.min_span()
        span = m * (d / m) ** (1 - float(v)) if d > m else d
        v0, v1 = self.zoom_view
        cur = v1 - v0
        self.zoom_by(span / max(1e-6, cur))

    def follow_playhead(self):
        v0, v1 = self.zoom_view
        t = self.preview_time
        if t > v1 or t < v0:
            span = v1 - v0
            self.set_view(t - span * 0.1, t + span * 0.9)

    def wheel_steps(self, e):
        if getattr(e, "num", None) == 4:
            return 1
        if getattr(e, "num", None) == 5:
            return -1
        d = e.delta
        if abs(d) >= 120:
            d = d / 120 * 3
        return max(-6, min(6, d))

    def on_wheel(self, e, horizontal=False):
        if not self.clip_info:
            return
        steps = self.wheel_steps(e)
        if not steps:
            return
        v0, v1 = self.zoom_view
        if horizontal:
            dt = -steps * (v1 - v0) * 0.03
            self.set_view(v0 + dt, v1 + dt)
        else:
            self.zoom_by(1.08 ** (-steps), self.zoom_t(e.x))

    # ------------------------------------------------------------ handle dragging (shared)

    def drag_handle(self, which, t):
        d = self.clip_info["duration"]
        if which == "start":
            self.start = max(0.0, min(t, self.end - 0.1))
            self.request_preview(self.start, debounce=90)
        else:
            self.end = min(d, max(t, self.start + 0.1))
            self.request_preview(max(0.0, self.end - 0.05), debounce=90)
        self.sync_fields()

    def end_handle_drag(self, which):
        if self.resume_after_drag:
            self.start_play(self.start)
        else:
            self.request_preview(self.start if which == "start" else max(0.0, self.end - 0.05))

    # ------------------------------------------------------------ overview timeline

    def ov_x(self, t):
        w = self.ov.winfo_width()
        d = self.clip_info["duration"] if self.clip_info else 1
        return 10 + (w - 20) * (t / d if d else 0)

    def ov_t(self, x):
        w = self.ov.winfo_width()
        d = self.clip_info["duration"]
        return max(0.0, min(d, (x - 10) / max(1, w - 20) * d))

    def draw_overview(self):
        c = self.ov
        c.delete("all")
        w = c.winfo_width()
        c.create_rectangle(10, 12, w - 10, 18, fill=TRACK, outline="")
        if not self.clip_info:
            return
        v0, v1 = self.zoom_view
        bx0, bx1 = self.ov_x(v0), self.ov_x(v1)
        c.create_rectangle(bx0 - 3, 2, max(bx0 + 6, bx1 + 3), 28, outline=MUTED, width=1)
        xs, xe = self.ov_x(self.start), self.ov_x(self.end)
        c.create_rectangle(xs, 12, max(xs + 2, xe), 18, fill=WHITE, outline="")
        for x in (xs, xe):
            c.create_oval(x - 6, 9, x + 6, 21, fill="#ffffff", outline=BG, width=2)
        xp = self.ov_x(self.preview_time)
        c.create_rectangle(xp - 1, 3, xp + 1, 27, fill=RED, outline="")

    def ov_press(self, e):
        if not self.clip_info:
            return
        xs, xe = self.ov_x(self.start), self.ov_x(self.end)
        ds, de = abs(e.x - xs), abs(e.x - xe)
        self.ov_mode = None
        if min(ds, de) <= 8:
            self.resume_after_drag = self.playing
            self.stop_play()
            self.ov_mode = ("handle", "start" if ds <= de else "end")
            return
        v0, v1 = self.zoom_view
        if self.ov_x(v0) - 3 <= e.x <= self.ov_x(v1) + 3 and (v1 - v0) < self.clip_info["duration"] - 0.01:
            self.ov_mode = ("box_pending", e.x, v0, v1)
            return
        self.resume_after_drag = self.playing
        self.stop_play()
        self.ov_mode = ("scrub",)
        self.request_preview(self.ov_t(e.x), debounce=90)

    def ov_motion(self, e):
        m = getattr(self, "ov_mode", None)
        if not m:
            return
        if m[0] == "handle":
            self.drag_handle(m[1], self.ov_t(e.x))
        elif m[0] in ("box_pending", "box"):
            if m[0] == "box_pending" and abs(e.x - m[1]) < 4:
                return
            self.ov_mode = ("box", m[1], m[2], m[3])
            dt = self.ov_t(e.x) - self.ov_t(m[1])
            self.set_view(m[2] + dt, m[3] + dt)
        elif m[0] == "scrub":
            self.request_preview(self.ov_t(e.x), debounce=90)

    def ov_release(self, e):
        m = getattr(self, "ov_mode", None)
        self.ov_mode = None
        if not m:
            return
        if m[0] == "handle":
            self.end_handle_drag(m[1])
        elif m[0] == "box_pending":            # simple click inside the zoom box: seek
            self.seek(self.ov_t(e.x))
        elif m[0] == "scrub":
            t = self.ov_t(e.x)
            if self.resume_after_drag:
                self.start_play(t)
            else:
                self.request_preview(t)

    # ------------------------------------------------------------ zoom timeline

    def zoom_x(self, t):
        w = self.zt.winfo_width()
        v0, v1 = self.zoom_view
        return 12 + (w - 24) * (t - v0) / max(1e-6, v1 - v0)

    def zoom_t(self, x):
        w = self.zt.winfo_width()
        v0, v1 = self.zoom_view
        t = v0 + (x - 12) / max(1, w - 24) * (v1 - v0)
        return max(0.0, min(self.clip_info["duration"], t))

    def draw_zoom(self):
        c = self.zt
        c.delete("all")
        w = c.winfo_width()
        c.create_rectangle(12, 10, w - 12, 18, fill=TRACK, outline="")
        if not self.clip_info:
            return
        v0, v1 = self.zoom_view
        span = v1 - v0
        fps = self.clip_info["fps"] or 25
        px_per_frame = (w - 24) / max(1e-6, span) / fps
        if px_per_frame >= 6:                      # zoomed in: show single frames
            f0 = int(v0 * fps)
            f = f0
            while f / fps <= v1:
                x = self.zoom_x(f / fps)
                if x >= 12:
                    c.create_line(x, 21, x, 25, fill=TICK)
                f += 1
        step = nice_step(span)
        k = int(v0 // step) + (1 if v0 % step else 0)
        t = k * step
        while t <= v1 + 1e-6:
            x = self.zoom_x(t)
            c.create_line(x, 21, x, 28, fill=FAINT)
            c.create_text(x, 38, text=fmt_tick(t, step), fill=FAINT, font=(FONT, 9))
            t = round(t + step, 6)
        xs, xe = self.zoom_x(self.start), self.zoom_x(self.end)
        lo, hi = max(12, xs), min(w - 12, xe)
        if hi > lo:
            c.create_rectangle(lo, 10, hi, 18, fill=WHITE, outline="")
        for x in (xs, xe):
            if 3 <= x <= w - 3:
                c.create_oval(x - 9, 5, x + 9, 23, fill="#ffffff", outline=BG, width=2)
        if v0 <= self.preview_time <= v1:
            xp = self.zoom_x(self.preview_time)
            c.create_rectangle(xp - 1, 1, xp + 1, 28, fill=RED, outline="")

    def zoom_press(self, e):
        if not self.clip_info:
            return
        xs, xe = self.zoom_x(self.start), self.zoom_x(self.end)
        ds, de = abs(e.x - xs), abs(e.x - xe)
        if min(ds, de) <= 12:
            self.resume_after_drag = self.playing
            self.stop_play()
            self.zoom_drag = ("handle", "start" if ds <= de else "end")
            return
        self.resume_after_drag = self.playing
        self.stop_play()
        self.zoom_drag = ("scrub",)
        self.request_preview(self.zoom_t(e.x), debounce=60)

    def zoom_motion(self, e):
        m = getattr(self, "zoom_drag", None)
        if not m:
            return
        if m[0] == "handle":
            self.drag_handle(m[1], self.zoom_t(e.x))
        else:
            self.request_preview(self.zoom_t(e.x), debounce=60)

    def zoom_release(self, e):
        m = getattr(self, "zoom_drag", None)
        self.zoom_drag = None
        if not m:
            return
        if m[0] == "handle":
            self.end_handle_drag(m[1])
        else:
            t = self.zoom_t(e.x)
            if self.resume_after_drag:
                self.start_play(t)
            else:
                self.request_preview(t)

    # ------------------------------------------------------------ range fields and buttons

    def sync_fields(self, redraw=True):
        self.start_var.set(fmt_time(self.start))
        self.end_var.set(fmt_time(self.end))
        self.len_lbl.configure(text=fmt_len(self.end - self.start))
        if redraw:
            self.draw_overview()
            self.draw_zoom()

    def apply_time_fields(self):
        if not self.clip_info:
            return
        try:
            s = parse_time(self.start_var.get())
            en = parse_time(self.end_var.get())
        except ValueError:
            self.set_status("Use a time like 00:01:24.5, 1:24 or 84", RED)
            self.sync_fields()
            return
        d = self.clip_info["duration"]
        s = max(0.0, min(s, d - 0.1))
        en = max(s + 0.1, min(en, d))
        moved_start = abs(s - self.start) > 0.01
        moved_end = abs(en - self.end) > 0.01
        if not (moved_start or moved_end):
            self.sync_fields()
            return
        self.start, self.end = s, en
        self.sync_fields()
        if self.playing:
            self.start_play(self.start)
        elif moved_start:
            self.request_preview(self.start)
        else:
            self.request_preview(max(0.0, self.end - 0.05))

    def set_start_here(self):
        if not self.clip_info:
            return
        t = self.preview_time
        if t >= self.end - 0.1:
            self.end = min(self.clip_info["duration"], t + max(1.0, self.end - self.start))
        self.start = t
        self.sync_fields()
        if self.playing:
            self.start_play(self.start)

    def set_end_here(self):
        if not self.clip_info:
            return
        t = self.preview_time
        if t <= self.start + 0.1:
            self.start = max(0.0, t - max(1.0, self.end - self.start))
        self.end = max(t, self.start + 0.1)
        self.sync_fields()
        if self.playing:
            self.start_play(self.start)

    def step(self, kind):
        if not self.clip_info:
            return
        self.stop_play()
        frame = 1.0 / (self.clip_info["fps"] or 25)
        dt = {"-f": -frame, "+f": frame}.get(kind, kind)
        self.request_preview(self.preview_time + dt, debounce=60)

    def on_key(self, e):
        if self.tab.get() != "Clip" or isinstance(e.widget, (tk.Entry, tk.Spinbox)):
            return None
        if not self.clip_info:
            return None
        k = e.keysym
        shift = bool(e.state & 0x0001)
        if k == "space":
            self.toggle_play()
        elif k == "Left":
            self.step(-1 if shift else "-f")
        elif k == "Right":
            self.step(1 if shift else "+f")
        elif k in ("i", "I"):
            self.set_start_here()
        elif k in ("o", "O"):
            self.set_end_here()
        elif k in ("plus", "equal"):
            self.zoom_by(1 / 1.6)
        elif k == "minus":
            self.zoom_by(1.6)
        elif k in ("l", "L"):
            self.toggle_loop()
        else:
            return None
        return "break"

    # ------------------------------------------------------------ playback

    def draw_play_btn(self):
        c = self.play_btn
        c.delete("all")
        on = bool(self.clip_path)
        c.create_oval(1, 1, 33, 33, fill=WHITE if on else TRACK, outline="")
        col = BG if on else MUTED
        if self.playing:
            c.create_rectangle(12, 10, 15, 24, fill=col, outline="")
            c.create_rectangle(19, 10, 22, 24, fill=col, outline="")
        else:
            c.create_polygon(13, 9, 13, 25, 25, 17, fill=col, outline="")

    def can_play_sound(self):
        return bool(self.sound_on and self.afplay and self.clip_info and self.clip_info["audio"])

    def update_sound_btn(self):
        available = bool(self.afplay and (not self.clip_info or self.clip_info["audio"]))
        if not available:
            self.sound_btn.configure(text="♪", fg=FAINT, bg=PANEL, highlightbackground=LINE)
        elif self.sound_on:
            self.sound_btn.configure(text="♪", fg=BG, bg=WHITE, highlightbackground=WHITE)
        else:
            self.sound_btn.configure(text="♪", fg=MUTED, bg=PANEL, highlightbackground=LINE)

    def toggle_sound(self):
        if not self.afplay:
            self.set_status("Preview sound needs afplay (built into macOS)", RED)
            return
        self.sound_on = not self.sound_on
        self.update_sound_btn()
        if self.playing:
            self.start_play(self.preview_time)

    def update_loop_btn(self):
        on = self.loop_on
        self.loop_btn.configure(bg=WHITE if on else PANEL, fg=BG if on else MUTED,
                                highlightbackground=WHITE if on else LINE)

    def toggle_loop(self):
        self.loop_on = not self.loop_on
        self.update_loop_btn()
        if self.playing:
            self.start_play(self.preview_time)

    def toggle_play(self):
        if not self.clip_path:
            return
        if self.playing:
            self.stop_play()
        else:
            t = self.preview_time
            if t >= self.clip_info["duration"] - 0.1:
                t = self.start if self.loop_on else 0.0
            self.start_play(t)

    def seek(self, t):
        if self.playing:
            self.start_play(t)
        else:
            self.request_preview(t)

    def kill_play_procs(self):
        for p in list(self.play_procs):
            try:
                p.kill()
            except Exception:
                pass

    def stop_play(self):
        self.play_token += 1
        self.kill_play_procs()
        if self.playing:
            self.playing = False
            self.draw_play_btn()

    def start_play(self, t_from):
        if not self.clip_path:
            return
        self.stop_play()
        token = self.play_token
        self.playing = True
        self.draw_play_btn()
        _, pw, ph, _, _ = self.preview_geom()
        threading.Thread(target=self.play_worker,
                         args=(token, self.clip_path, t_from, pw, ph, self.can_play_sound()),
                         daemon=True).start()

    def clear_audio_cache(self):
        for f in self.audio_cache.values():
            try:
                os.remove(f)
            except OSError:
                pass
        self.audio_cache.clear()

    def audio_file(self, token, path, t, end, announce=False):
        """WAV of [t, end] for afplay, cached so loops start instantly."""
        key = (path, round(t, 2), round(end, 2))
        with self.audio_lock:
            f = self.audio_cache.get(key)
        if f and os.path.exists(f):
            return f
        with self.audio_lock:
            self.audio_seq += 1
            f = os.path.join(self.tmp, f"audio-{self.audio_seq}.wav")
        if announce:
            self.msgs.put(("status", "Preparing audio…"))
        proc = subprocess.Popen([self.ffmpeg, "-hide_banner", "-loglevel", "error", "-y",
                                 "-ss", f"{t:.3f}", "-i", path, "-t", f"{end - t:.3f}",
                                 "-vn", "-ac", "2", "-ar", "44100", "-c:a", "pcm_s16le", f],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.play_procs.append(proc)
        proc.wait()
        if proc in self.play_procs:
            self.play_procs.remove(proc)
        if announce:
            self.msgs.put(("status", ""))
        if token != self.play_token or proc.returncode != 0 or not os.path.exists(f):
            return None
        with self.audio_lock:
            if len(self.audio_cache) >= 8:          # drop the oldest chunks
                for k in list(self.audio_cache)[:4]:
                    try:
                        os.remove(self.audio_cache.pop(k))
                    except OSError:
                        pass
            self.audio_cache[key] = f
        return f

    def audio_chunks(self, t, seg_end):
        out = []
        c = t
        while c < seg_end - 0.02:
            out.append((c, min(seg_end, c + AUDIO_CHUNK)))
            c += AUDIO_CHUNK
        return out

    def audio_worker(self, token, path, t, chunks, t0, first_wav):
        """Plays the audio chunks one after another, locked to the shared clock t0."""
        alive = lambda: token == self.play_token
        prefetch = {}
        for i, (cs, ce) in enumerate(chunks):
            if not alive():
                return
            if i + 1 < len(chunks):                 # prepare the next chunk in the background
                nxt = chunks[i + 1]
                th = threading.Thread(target=lambda n=nxt: prefetch.__setitem__(
                    n, self.audio_file(token, path, n[0], n[1])), daemon=True)
                th.start()
            wav = first_wav if i == 0 else prefetch.get((cs, ce))
            if wav is None and i > 0:
                wav = self.audio_file(token, path, cs, ce)
            if not wav or not alive():
                return
            due = t0 + (cs - t) - AUDIO_LATENCY
            while alive() and time.monotonic() < due:
                time.sleep(0.005)
            if not alive():
                return
            proc = subprocess.Popen([self.afplay, wav], stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL)
            self.play_procs.append(proc)
            end_due = t0 + (ce - t)
            while alive() and time.monotonic() < end_due - 0.01 and proc.poll() is None:
                time.sleep(0.01)
            # let it finish naturally; the next chunk starts on schedule
            threading.Thread(target=lambda p=proc: (p.wait(), self.play_procs.remove(p)
                                                    if p in self.play_procs else None),
                             daemon=True).start()

    def spawn_video(self, path, t, end, pw, ph):
        proc = subprocess.Popen([self.ffmpeg, "-hide_banner", "-loglevel", "error",
                                 "-ss", f"{t:.3f}", "-i", path, "-t", f"{max(0.05, end - t):.3f}",
                                 "-an", "-sn", "-vf", f"fps={PLAY_FPS},scale={pw}:{ph}",
                                 "-f", "image2pipe", "-vcodec", "ppm", "-"],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.play_procs.append(proc)
        return proc

    def drop_proc(self, proc):
        if proc is None:
            return
        try:
            proc.kill()
            proc.wait(timeout=2)
        except Exception:
            pass
        if proc in self.play_procs:
            self.play_procs.remove(proc)

    def play_worker(self, token, path, t, pw, ph, with_audio):
        size = len(f"P6\n{pw} {ph}\n255\n".encode()) + pw * ph * 3
        alive = lambda: token == self.play_token
        dur = self.clip_info["duration"]
        while alive():
            # loop on and playhead before the end of the selection: play to the end, then loop
            looping = self.loop_on and t < self.end - 0.05
            seg_end = self.end if looping else dur
            if t >= seg_end - 0.05:
                break

            chunks = self.audio_chunks(t, seg_end) if with_audio else []
            first_wav = None
            if chunks:
                first_wav = self.audio_file(token, path, chunks[0][0], chunks[0][1],
                                            announce=chunks[0][1] - chunks[0][0] > 20)
                if not alive():
                    return

            vt = t
            vproc = self.spawn_video(path, vt, seg_end, pw, ph)
            buf = vproc.stdout.read(size)
            if len(buf) < size or not alive():
                self.drop_proc(vproc)
                break
            t0 = time.monotonic() + (AUDIO_LATENCY if first_wav else 0)
            if first_wav:
                threading.Thread(target=self.audio_worker,
                                 args=(token, path, t, chunks, t0, first_wav),
                                 daemon=True).start()
            k = 0
            while alive():
                ft = vt + k / PLAY_FPS
                delay = (ft - t) - (time.monotonic() - t0)
                if delay < -0.8:                          # decoding fell behind: jump ahead
                    self.drop_proc(vproc)
                    vt = t + (time.monotonic() - t0) + 0.3
                    if vt >= seg_end:
                        vproc = None
                        break
                    vproc = self.spawn_video(path, vt, seg_end, pw, ph)
                    k = 0
                    buf = vproc.stdout.read(size)
                    if len(buf) < size:
                        break
                    continue
                if delay > 0:
                    time.sleep(delay)
                if alive() and delay > -0.25:
                    self.msgs.put(("frame", token, ft, buf))
                k += 1
                buf = vproc.stdout.read(size)
                if len(buf) < size:
                    break
            self.drop_proc(vproc)
            # keep the clock running to the segment end so the sound can finish
            while alive() and time.monotonic() - t0 < (seg_end - t) - 0.02:
                time.sleep(0.01)
            if not alive():
                return
            if not looping or not self.loop_on:
                break
            self.kill_play_procs()                        # cut any leftover sound
            t = self.start
        if alive():
            self.msgs.put(("play_end", token))

    # ------------------------------------------------------------ export

    def export(self):
        if not self.clip_path:
            self.set_status("Drop a video first", RED)
            return
        if self.busy():
            self.set_status("Wait for the current job to finish", RED)
            return
        self.stop_play()
        self.apply_time_fields()
        args = (self.clip_path, self.clip_info, self.start, self.end, self.fmt.get(),
                self.c_ratio.get(), self.c_pos.get(), self.audio_var.get() == "Keep",
                int(self.gif_w.get()))
        if args[4] == "GIF" and self.end - self.start > 30:
            if not messagebox.askyesno("Video Stills",
                                       "GIFs longer than 30 seconds get very heavy. Continue?"):
                return

        def run():
            name = os.path.basename(args[0])
            fmt = args[4]

            def cb(p):
                self.msgs.put(("progress", p * 100,
                               f"Exporting {fmt}  ·  {name}  ·  {int(p * 100)}%"))

            try:
                out = export_clip(self.ffmpeg, *args, cb, self.stop_event, self.procs)
                if out:
                    self.last_dir = os.path.dirname(out)
                    self.msgs.put(("progress", 100, ""))
                    self.msgs.put(("done", f"Saved {os.path.basename(out)}"))
                else:
                    self.msgs.put(("done", "Stopped."))
            except Exception as e:
                self.msgs.put(("error", f"Export failed: {e}"))
                self.msgs.put(("done", None))

        self.start_worker(run, "clip")

    # ------------------------------------------------------------ worker plumbing

    def busy(self):
        return bool(self.worker and self.worker.is_alive())

    def start_worker(self, target, kind):
        self.stop_event.clear()
        self.worker_kind = kind
        self.stop_btn.set_enabled(True)
        self.export_btn.set_enabled(False)
        self.bar["value"] = 0
        self.worker = threading.Thread(target=target, daemon=True)
        self.worker.start()

    def stop(self):
        self.stop_event.set()
        for p in list(self.procs):
            try:
                p.terminate()
            except Exception:
                pass
        self.set_status("Stopping…")

    def open_folder(self):
        if self.last_dir and os.path.isdir(self.last_dir):
            if sys.platform == "darwin":
                subprocess.run(["open", self.last_dir])
            elif sys.platform.startswith("win"):
                os.startfile(self.last_dir)
            else:
                subprocess.run(["xdg-open", self.last_dir])

    def set_status(self, text, color=MUTED):
        self.status.configure(text=text, fg=color)

    def show_ppm(self, data):
        try:
            self.img = tk.PhotoImage(data=data, format="ppm")
        except tk.TclError:
            return
        self.draw_preview()

    def poll(self):
        frame = None
        try:
            while True:
                msg = self.msgs.get_nowait()
                kind = msg[0]
                if kind == "frame":
                    frame = msg
                elif kind == "play_end":
                    if msg[1] == self.play_token:
                        self.playing = False
                        self.draw_play_btn()
                elif kind == "still":
                    if msg[1] == self.preview_token and msg[2]:
                        self.show_ppm(msg[2])
                elif kind == "progress":
                    self.bar["value"] = msg[1]
                    if msg[2]:
                        self.set_status(msg[2], TEXT)
                elif kind == "status":
                    self.set_status(msg[1], TEXT)
                elif kind == "load_clip":
                    self.load_clip(msg[1])
                elif kind == "error":
                    self.set_status(msg[1], RED)
                elif kind == "done":
                    if msg[1]:
                        self.set_status(msg[1], WHITE)
                    self.stop_btn.set_enabled(False)
                    self.export_btn.set_enabled(True)
                    if self.last_dir:
                        self.open_btn.set_enabled(True)
        except queue.Empty:
            pass
        if frame and frame[1] == self.play_token and self.playing:
            self.preview_time = frame[2]
            self.show_ppm(frame[3])
            if not self.zoom_drag and not self.ov_mode:
                self.follow_playhead()
            self.update_time_ui()
        self.root.after(30, self.poll)


def main():
    root = TkinterDnD.Tk() if DND_OK else tk.Tk()
    app = App(root)

    def on_close():
        app.stop_play()
        app.stop()
        shutil.rmtree(app.tmp, ignore_errors=True)
        root.destroy()

    root.protocol("WM_DELETE_WINDOW", on_close)
    root.mainloop()


def selftest(out_dir):
    """Checks used by the build: ffmpeg, stills, clip export, GIF, and the window."""
    ok = True
    report = []

    def check(name, cond, extra=""):
        nonlocal ok
        ok = ok and bool(cond)
        report.append(f"{'PASS' if cond else 'FAIL'}  {name}  {extra}")

    os.makedirs(out_dir, exist_ok=True)
    ff = get_ffmpeg()
    check("ffmpeg found", ff, str(ff))
    check("drag and drop library", DND_OK)
    if not ff:
        print("\n".join(report))
        return 1
    src = os.path.join(out_dir, "test film.mp4")
    subprocess.run([ff, "-y", "-loglevel", "error", "-f", "lavfi",
                    "-i", "testsrc2=size=1920x1080:rate=25", "-f", "lavfi",
                    "-i", "sine=frequency=440", "-t", "12", "-c:v", "libx264",
                    "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest",
                    "-movflags", "+faststart", src])
    info = probe(ff, src)
    check("probe", info["w"] == 1920 and info["h"] == 1080 and info["audio"], str(info))
    ev = threading.Event()
    folder, n = extract_stills(ff, src, 5, "4:5", 0.5, lambda i, k: None, ev)
    check("stills 4:5", n == 3, f"{n} files in {folder}")
    mp4 = export_clip(ff, src, info, 2, 6, "MP4", "9:16", 0.3, True, 720,
                      lambda p: None, ev, [])
    i2 = probe(ff, mp4)
    check("clip MP4 9:16 with audio", i2["w"] == 606 and i2["h"] == 1080 and i2["audio"]
          and 3.8 < i2["duration"] < 4.3, str(i2))
    gif = export_clip(ff, src, info, 2, 4, "GIF", "1:1", 0.5, True, 480,
                      lambda p: None, ev, [])
    check("clip GIF 1:1", gif and os.path.getsize(gif) > 1000, str(gif))

    # links: yt-dlp download, reading a link, stills from a stream, download for Clip
    global LINK_DIR
    LINK_DIR = os.path.join(out_dir, "links")
    import http.server

    class RangeHandler(http.server.BaseHTTPRequestHandler):
        """Serves files with byte ranges, like YouTube's video servers."""

        def log_message(self, *a):
            pass

        def do_HEAD(self):
            self.do_GET(body=False)

        def do_GET(self, body=True):
            from urllib.parse import unquote
            fp = os.path.join(out_dir, unquote(self.path.lstrip("/")))
            if not os.path.isfile(fp):
                self.send_error(404)
                return
            size = os.path.getsize(fp)
            start, end = 0, size - 1
            rng = self.headers.get("Range")
            m = re.match(r"bytes=(\d*)-(\d*)", rng or "")
            if m:
                if m.group(1):
                    start = int(m.group(1))
                    if m.group(2):
                        end = min(int(m.group(2)), size - 1)
                else:
                    start = max(0, size - int(m.group(2)))
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            else:
                self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(end - start + 1))
            self.end_headers()
            if body:
                with open(fp, "rb") as fh:
                    fh.seek(start)
                    left = end - start + 1
                    try:
                        while left > 0:
                            chunk = fh.read(min(65536, left))
                            if not chunk:
                                break
                            self.wfile.write(chunk)
                            left -= len(chunk)
                    except (BrokenPipeError, ConnectionResetError):
                        pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RangeHandler)
    srv.handle_error = lambda *a, **k: None
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{srv.server_address[1]}/test%20film.mp4"
    try:
        yt = get_ytdlp(lambda t: None)
        check("YouTube helper downloaded", os.path.exists(yt), yt)
        li = resolve_link(yt, url)
        check("read link", li["url"].startswith("http"), li["title"])
        li720 = resolve_link(yt, url, "720p")
        check("read link with quality choice", li720["url"].startswith("http"),
              f"{li720.get('height')}p")
        folder, n = extract_stills(ff, li["url"], 5, "9:16", 0.5, lambda i, k: None, ev,
                                   input_args=ffmpeg_http_args(li["headers"]),
                                   out_dir=os.path.join(LINK_DIR, "link stills"),
                                   base="link")
        check("stills from link", n == 3, f"{n} files {LAST_STILL_ERROR!r}")
        got = download_link(yt, ff, url, lambda p: None, ev, [], "1080p")
        check("download link for Clip", got and probe(ff, got)["audio"], str(got))
    except Exception as e:
        check("links", False, repr(e))
    srv.shutdown()
    yurl = os.environ.get("VIDEO_STILLS_SELFTEST_YOUTUBE")
    if yurl:
        try:
            li = resolve_link(get_ytdlp(lambda t: None), yurl)
            folder, n = extract_stills(ff, li["url"], 60, "Original", 0.5, lambda i, k: None,
                                       ev, input_args=ffmpeg_http_args(li["headers"]),
                                       out_dir=os.path.join(LINK_DIR, "yt stills"), base="yt")
            report.append(f"INFO  YouTube stills: {n} files, {li.get('height')}p, {li['title']}")
        except Exception as e:
            report.append(f"INFO  YouTube not reachable from this machine: {e}")
    try:
        root = TkinterDnD.Tk() if DND_OK else tk.Tk()
        app = App(root)
        root.geometry("1100x720+40+40")
        root.update()
        app.load_clip(src)
        for _ in range(60):
            root.update()
            time.sleep(0.05)
        check("window and preview", app.img is not None)
        app.start_play(3.0)
        furthest = 0.0
        t_end = time.monotonic() + 3.0
        while time.monotonic() < t_end:
            root.update()
            furthest = max(furthest, app.preview_time)
            time.sleep(0.03)
        check("playback advances", furthest > 3.5, f"reached {furthest:.2f}")
        app.stop_play()
        root.update()
        root.destroy()
    except Exception as e:
        check("window", False, repr(e))
    text = "\n".join(report)
    print(text)
    with open(os.path.join(out_dir, "report.txt"), "w") as fh:
        fh.write(text + "\n")
    return 0 if ok else 1


if __name__ == "__main__":
    if os.environ.get("VIDEO_STILLS_SELFTEST"):
        sys.exit(selftest(os.environ["VIDEO_STILLS_SELFTEST"]))
    main()
