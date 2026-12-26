#!/usr/bin/env python3
"""
Video Stills
Tabs: each tab is one video (file or link). Preview with sound, pick a range,
export stills every N seconds and MP4/GIF clips, with optional crop.
Interface: HTML in the Mac's own WebKit (pywebview). Engine: ffmpeg + yt-dlp.
"""

import os
import re
import sys
import zlib
import time
import json
import ssl
import uuid
import base64
import shutil
import struct
import hashlib
import secrets
import tempfile
import threading
import subprocess
import urllib.request
import urllib.parse
import urllib.error
import http.server

VIDEO_EXT = {".mp4", ".mov", ".m4v", ".mkv", ".avi", ".webm", ".mts", ".m2ts",
             ".mpg", ".mpeg", ".wmv", ".flv", ".3gp", ".mxf", ".ts"}

RATIOS = {"Original": None, "4:5": 4 / 5, "9:16": 9 / 16, "1:1": 1.0}

HOME = os.path.expanduser("~")
CACHE_DIR = os.path.join(HOME, "Library", "Caches", "Video Stills")


def resource_dir():
    base = getattr(sys, "_MEIPASS", os.path.dirname(os.path.abspath(__file__)))
    return os.path.join(base, "ui")


# ================================================================ engine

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
    vcodec = acodec = ""
    mc = re.search(r"Input #0, ([^,]+(?:,[^,\s]+)*), from", err)
    container = mc.group(1) if mc else ""
    ma = re.search(r"Audio: (\w+)", err)
    if ma:
        acodec = ma.group(1)
    for line in err.splitlines():
        if "Video:" in line:
            mv = re.search(r"Video: (\w+)", line)
            if mv:
                vcodec = mv.group(1)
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
            "audio": "Audio:" in err, "vcodec": vcodec, "acodec": acodec,
            "container": container}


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
        return ["-S", "res,vcodec:h264,acodec:m4a"]
    return ["-S", f"res:{int(quality.rstrip('p'))},vcodec:h264,acodec:m4a"]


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
    def tidy(l):
        l = l.replace("ERROR:", "").strip()
        l = re.sub(r"^\[[^\]]+\]\s*[^:]{0,80}:\s*", "", l)      # "[site] id: " prefix
        l = re.sub(r"\s*\((caused by|please report|use --).*$", "", l, flags=re.I)
        return l.strip().rstrip(";") or "could not read this link"
    for l in reversed(lines):
        if "ERROR" in l:
            return tidy(l)
    return tidy(lines[-1]) if lines else "could not read this link"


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



# ================================================================ links without downloading

def link_info(ytdlp, url):
    """Everything yt-dlp knows about the page (all formats), no download.
    Retries with the browser's YouTube session if YouTube asks for it."""
    base = [ytdlp, "-J", "--no-playlist", "--no-warnings"]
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
    if info.get("_type") == "playlist" and info.get("entries"):
        info = info["entries"][0]
    return info


def _fmts(info):
    fl = [f for f in (info.get("formats") or []) if f.get("url")]
    if not fl and info.get("url"):
        fl = [info]
    return fl


def _has_v(f):
    return f.get("vcodec") not in ("none",)


def _has_a(f):
    return f.get("acodec") not in ("none",)


def _http(f):
    return str(f.get("protocol") or "https").startswith("http")


def _short_side(f):
    w, h = f.get("width") or 0, f.get("height") or 0
    return min(w, h) if w and h else (h or w or 0)


def pick_preview(info):
    """Light stream with sound that WebKit plays: H.264 + AAC in MP4, up to 720p."""
    fl = [f for f in _fmts(info) if _http(f) and _has_v(f)]
    both = [f for f in fl if _has_a(f)]
    good = [f for f in both if str(f.get("vcodec") or "avc1").startswith("avc1")
            and (f.get("ext") in (None, "mp4", "m4v", "mov"))]
    for group in (good, both, fl):
        if group:
            small = [f for f in group if _short_side(f) <= 720] or group
            return max(small, key=lambda f: (_short_side(f), f.get("tbr") or 0))
    raise RuntimeError("no playable stream found on this page")


def pick_export(info, quality):
    """Best video stream for the chosen quality, plus the best audio stream."""
    fl = [f for f in _fmts(info) if _http(f) and _has_v(f)
          and not str(f.get("vcodec") or "").startswith("av01")]
    if not fl:
        fl = [f for f in _fmts(info) if _has_v(f)]
    if not fl:
        raise RuntimeError("no video stream found on this page")
    target = None if quality in (None, "", "Best") else int(str(quality).rstrip("p"))
    pool = fl
    if target:
        under = [f for f in fl if _short_side(f) <= target]
        pool = under or [min(fl, key=_short_side)]
    top = max(_short_side(f) for f in pool)
    pool = [f for f in pool if _short_side(f) == top]
    video = max(pool, key=lambda f: (str(f.get("vcodec") or "avc1").startswith("avc1"),
                                     f.get("tbr") or 0))
    audio = None
    if video.get("acodec") == "none":                 # video-only stream: add the audio one
        al = [f for f in _fmts(info) if _http(f) and _has_a(f) and not _has_v(f)]
        if al:
            audio = max(al, key=lambda f: (f.get("ext") == "m4a", f.get("abr") or f.get("tbr") or 0))
    return video, audio


def export_clip_link(ffmpeg, video, audio, info, title, start, end, fmt, ratio_name, pos,
                     keep_audio, gif_width, progress_cb, stop_event, proc_holder):
    """Clip straight from the online streams: only the chosen part is read."""
    dur = end - start
    ratio = RATIOS[ratio_name]
    crop = crop_filter(info, ratio, pos)
    os.makedirs(LINK_DIR, exist_ok=True)
    base = safe_name(title)
    ext = ".mp4" if fmt == "MP4" else ".gif"
    out = unique_path(os.path.join(LINK_DIR, f"{base}-{timecode(start)}-{ratio_tag(ratio_name)}{ext}"))
    vargs = ffmpeg_http_args(video.get("http_headers") or {})
    cmd = [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostats", "-y", "-progress", "pipe:1",
           "-ss", f"{start:.3f}"] + vargs + ["-i", video["url"]]
    with_audio = fmt == "MP4" and keep_audio
    if with_audio and audio:
        cmd += ["-ss", f"{start:.3f}"] + ffmpeg_http_args(audio.get("http_headers") or {}) + \
               ["-i", audio["url"]]
    cmd += ["-t", f"{dur:.3f}"]
    if fmt == "MP4":
        cmd += ["-map", "0:v:0"]
        if with_audio:
            cmd += ["-map", "1:a:0" if audio else "0:a:0?"]
        if crop:
            cmd += ["-vf", crop]
        cmd += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p",
                "-movflags", "+faststart"]
        cmd += ["-c:a", "aac", "-b:a", "192k"] if with_audio else ["-an"]
    else:
        chain = ([crop] if crop else []) + ["fps=15", f"scale='min({gif_width},iw)':-1:flags=lanczos"]
        cmd += ["-filter_complex", ",".join(chain) + ",split[a][b];[a]palettegen=stats_mode=diff[p];"
                "[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle", "-an", "-loop", "0"]
    cmd.append(out)
    ok, err = run_with_progress(cmd, dur, progress_cb, stop_event, proc_holder)
    if stop_event.is_set():
        if os.path.exists(out):
            os.remove(out)
        return None
    if not ok:
        raise RuntimeError(err)
    return out


# ================================================================ preview proxies

PLAYABLE_V = {"h264", "hevc", "prores"}
PLAYABLE_A = {"", "aac", "mp3", "alac", "pcm_s16le", "pcm_s24le"}


def preview_plan(info, path):
    """direct: WebKit plays the file as it is; remux: copy the picture into an MP4;
    transcode: make a light H.264 preview copy."""
    ext = os.path.splitext(path)[1].lower()
    mp4ish = ext in (".mp4", ".mov", ".m4v") or "mp4" in info.get("container", "")
    if info.get("vcodec") in PLAYABLE_V:
        if mp4ish and info.get("acodec", "") in PLAYABLE_A:
            return "direct"
        return "remux"
    return "transcode"


def proxy_path(path):
    st = os.stat(path)
    key = hashlib.sha1(f"{path}|{st.st_size}|{st.st_mtime}".encode()).hexdigest()[:16]
    os.makedirs(CACHE_DIR, exist_ok=True)
    return os.path.join(CACHE_DIR, f"preview-{key}.mp4")


def prune_cache(keep=6):
    try:
        files = sorted((os.path.join(CACHE_DIR, f) for f in os.listdir(CACHE_DIR)
                        if f.startswith("preview-")), key=os.path.getmtime)
        for f in files[:-keep]:
            os.remove(f)
    except OSError:
        pass


def make_proxy(ffmpeg, path, info, plan, progress_cb, stop_event, procs):
    out = proxy_path(path)
    if os.path.exists(out) and os.path.getsize(out) > 0:
        os.utime(out)
        return out
    tmp = out + ".part.mp4"
    cmd = [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostats", "-y",
           "-progress", "pipe:1", "-i", path, "-map", "0:v:0", "-map", "0:a:0?"]
    if plan == "remux":
        cmd += ["-c:v", "copy"]
    else:
        cmd += ["-vf", "scale=-2:'min(720,ih)'", "-c:v", "libx264", "-preset", "ultrafast",
                "-crf", "23", "-pix_fmt", "yuv420p"]
    cmd += ["-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart", tmp]
    ok, err = run_with_progress(cmd, info["duration"], progress_cb, stop_event, procs)
    if stop_event.is_set():
        if os.path.exists(tmp):
            os.remove(tmp)
        return None
    if not ok:
        raise RuntimeError(err)
    os.replace(tmp, out)
    prune_cache()
    return out


# ================================================================ jobs (two at a time)

class Job:
    def __init__(self, kind, label):
        self.id = uuid.uuid4().hex[:10]
        self.kind = kind
        self.label = label
        self.state = "waiting"
        self.progress = 0.0
        self.text = "Waiting"
        self.result = {}
        self.error = ""
        self.stop_event = threading.Event()
        self.procs = []

    def to_dict(self):
        return {"id": self.id, "kind": self.kind, "label": self.label, "state": self.state,
                "progress": round(self.progress, 4), "text": self.text,
                "result": self.result, "error": self.error}


class Jobs:
    def __init__(self, slots=2):
        self.jobs = {}
        self.slots = threading.Semaphore(slots)
        self.lock = threading.Lock()

    def submit(self, kind, label, fn, heavy=True):
        job = Job(kind, label)
        with self.lock:
            self.jobs[job.id] = job

        def run():
            got = False
            while heavy and not job.stop_event.is_set():
                if self.slots.acquire(timeout=0.2):
                    got = True
                    break
            try:
                if job.stop_event.is_set():
                    job.state, job.text = "stopped", "Stopped"
                    return
                job.state, job.text = "running", "Starting…"
                fn(job)
                if job.stop_event.is_set():
                    job.state, job.text = "stopped", "Stopped"
                elif job.state == "running":
                    job.state = "done"
                    job.progress = 1.0
            except Exception as e:
                job.state, job.error = "error", str(e)
                job.text = f"Error: {e}"
            finally:
                if got:
                    self.slots.release()

        threading.Thread(target=run, daemon=True).start()
        return job

    def stop(self, job_id):
        job = self.jobs.get(job_id)
        if job:
            job.stop_event.set()
            for p in list(job.procs):
                try:
                    p.terminate()
                except Exception:
                    pass

    def snapshot(self):
        with self.lock:
            return {k: j.to_dict() for k, j in self.jobs.items()}


# ================================================================ app back end

class Backend:
    def __init__(self, ffmpeg):
        self.ffmpeg = ffmpeg
        self.jobs = Jobs(2)
        self.media = {}
        self.links = {}
        self.events = []
        self.window = None
        self.token = secrets.token_hex(16)

    # ---- helpers
    def media_url(self, path):
        mid = hashlib.sha1(path.encode()).hexdigest()[:12]
        self.media[mid] = path
        return f"/media/{mid}/{urllib.parse.quote(os.path.basename(path))}"

    def push_event(self, ev):
        self.events.append(ev)

    # ---- API
    def api_ping(self, a):
        return {"ok": True, "ffmpeg": bool(self.ffmpeg)}

    def api_choose_files(self, a):
        if not self.window:
            return {"paths": []}
        import webview
        types = ("Video files (" + ";".join("*" + e for e in sorted(VIDEO_EXT)) + ")",
                 "All files (*.*)")
        res = self.window.create_file_dialog(webview.OPEN_DIALOG, allow_multiple=True,
                                             file_types=types)
        return {"paths": list(res or [])}

    def api_open_path(self, a):
        path = a["path"]
        if not os.path.isfile(path):
            raise RuntimeError("File not found")
        info = probe(self.ffmpeg, path)
        plan = preview_plan(info, path)
        out = {"path": path, "name": os.path.basename(path), "info": info, "plan": plan}
        if plan == "direct":
            out["url"] = self.media_url(path)
            return out
        existing = proxy_path(path)
        if os.path.exists(existing) and os.path.getsize(existing) > 0:
            out["url"] = self.media_url(existing)
            return out

        def fn(job):
            job.text = "Preparing preview…"

            def cb(p):
                job.progress = p
                job.text = f"Preparing preview  ·  {int(p * 100)}%"
            got = make_proxy(self.ffmpeg, path, info, plan, cb, job.stop_event, job.procs)
            if got:
                job.result = {"url": self.media_url(got)}
                job.text = "Preview ready"
        job = self.jobs.submit("proxy", os.path.basename(path), fn)
        out["job"] = job.id
        return out

    def resolve(self, url, job=None):
        say = (lambda t: setattr(job, "text", t)) if job else (lambda t: None)
        yt = get_ytdlp(say)
        say("Reading the link…")
        info = link_info(yt, url)
        preview = pick_preview(info)
        return {"info": info, "preview": preview, "time": time.time(), "url": url}

    def link(self, lid):
        rec = self.links.get(lid)
        if not rec:
            raise RuntimeError("Link expired, paste it again")
        if time.time() - rec["time"] > 3 * 3600:          # stream addresses expire
            fresh = self.resolve(rec["url"])
            rec.update(fresh)
        return rec

    def api_open_link(self, a):
        url = normalise_link(a["url"])

        def fn(job):
            job.text = "Getting the YouTube helper…"
            rec = self.resolve(url, job)
            lid = hashlib.sha1(url.encode()).hexdigest()[:12]
            self.links[lid] = rec
            info, pv = rec["info"], rec["preview"]
            v, _ = pick_export(info, "Best")
            duration = float(info.get("duration") or 0)
            w, h, fps = v.get("width") or pv.get("width"), v.get("height") or pv.get("height"), v.get("fps")
            if not (duration and w and h):                # sites that give no details: ask ffmpeg
                job.text = "Reading the video details…"
                pi = probe(self.ffmpeg, v["url"], ffmpeg_http_args(v.get("http_headers") or {}))
                duration = duration or pi["duration"]
                w, h, fps = w or pi["w"], h or pi["h"], fps or pi["fps"]
                info["duration"] = duration
            job.result = {"link": lid, "title": info.get("title") or "video",
                          "duration": duration, "w": w, "h": h, "fps": float(fps or 25),
                          "preview": f"/remote/{lid}/preview",
                          "preview_h": _short_side(pv) or min(w, h)}
            job.text = "Ready"
        job = self.jobs.submit("resolve", url, fn, heavy=False)
        return {"job": job.id}

    def link_streams(self, lid, quality):
        rec = self.link(lid)
        video, audio = pick_export(rec["info"], quality)
        title = rec["info"].get("title") or "video"
        w, h = video.get("width"), video.get("height")
        if not (w and h):
            pi = probe(self.ffmpeg, video["url"], ffmpeg_http_args(video.get("http_headers") or {}))
            w, h = pi["w"], pi["h"]
        info = {"w": w, "h": h, "duration": float(rec["info"].get("duration") or 0)}
        return video, audio, info, title

    def api_export_stills(self, a):
        if a.get("link"):
            return self.export_stills_link(a)
        path, iv = a["path"], float(a["interval"])
        ratio, pos = a.get("ratio", "Original"), float(a.get("pos", 0.5))

        def fn(job):
            def cb(i, n):
                job.progress = i / n
                job.text = f"{i} / {n} stills"
            folder, n = extract_stills(self.ffmpeg, path, iv, ratio, pos, cb, job.stop_event)
            job.result = {"folder": folder, "count": n}
            job.text = f"{n} stills saved"
        job = self.jobs.submit("stills", os.path.basename(path), fn)
        return {"job": job.id}

    def export_stills_link(self, a):
        iv, ratio, pos = float(a["interval"]), a.get("ratio", "Original"), float(a.get("pos", 0.5))
        quality = a.get("quality", "Best")

        def fn(job):
            job.text = "Reading the stream…"
            video, audio, info, title = self.link_streams(a["link"], quality)
            base = safe_name(title)

            def cb(i, n):
                job.progress = i / n
                job.text = f"{i} / {n} stills  ·  {min(info['w'], info['h'])}p"
            folder, n = extract_stills(self.ffmpeg, video["url"], iv, ratio, pos, cb, job.stop_event,
                                       input_args=ffmpeg_http_args(video.get("http_headers") or {}),
                                       out_dir=os.path.join(LINK_DIR, f"{base} stills"), base=base)
            job.result = {"folder": folder, "count": n}
            job.text = f"{n} stills saved in Downloads / Video Stills"
        job = self.jobs.submit("stills", a["link"], fn)
        return {"job": job.id}

    def export_clip_link(self, a):
        quality = a.get("quality", "1080p")

        def fn(job):
            fmt = a.get("fmt", "MP4")
            job.text = "Reading the stream…"
            video, audio, info, title = self.link_streams(a["link"], quality)

            def cb(p):
                job.progress = p
                job.text = f"Exporting {fmt}  ·  {int(p * 100)}%"
            out = export_clip_link(self.ffmpeg, video, audio, info, title, float(a["start"]),
                                   float(a["end"]), fmt, a.get("ratio", "Original"),
                                   float(a.get("pos", 0.5)), bool(a.get("keep_audio", True)),
                                   int(a.get("gif_width", 720)), cb, job.stop_event, job.procs)
            if out:
                job.result = {"file": out, "folder": os.path.dirname(out)}
                job.text = f"Saved {os.path.basename(out)}"
        job = self.jobs.submit("clip", a["link"], fn)
        return {"job": job.id}

    def api_export_clip(self, a):
        if a.get("link"):
            return self.export_clip_link(a)
        path = a["path"]
        info = probe(self.ffmpeg, path)

        def fn(job):
            fmt = a.get("fmt", "MP4")

            def cb(p):
                job.progress = p
                job.text = f"Exporting {fmt}  ·  {int(p * 100)}%"
            out = export_clip(self.ffmpeg, path, info, float(a["start"]), float(a["end"]), fmt,
                              a.get("ratio", "Original"), float(a.get("pos", 0.5)),
                              bool(a.get("keep_audio", True)), int(a.get("gif_width", 720)),
                              cb, job.stop_event, job.procs)
            if out:
                job.result = {"file": out, "folder": os.path.dirname(out)}
                job.text = f"Saved {os.path.basename(out)}"
        job = self.jobs.submit("clip", os.path.basename(path), fn)
        return {"job": job.id}

    def api_clipboard(self, a):
        """Text on the Mac clipboard, for the Paste button."""
        try:
            out = subprocess.run(["pbpaste"], stdout=subprocess.PIPE, timeout=5).stdout
            return {"text": out.decode("utf-8", "replace").strip()}
        except Exception:
            return {"text": ""}

    def api_check_link(self, a):
        url = normalise_link(a["url"])

        def fn(job):
            job.text = "Checking…"
            yt = get_ytdlp(lambda t: setattr(job, "text", t))
            job.text = "Checking…"
            info = link_info(yt, url)
            fl = [f for f in _fmts(info) if _has_v(f)]
            if not fl:
                raise RuntimeError("no video found on this page")
            top = max((_short_side(f) for f in fl), default=0)
            sound = any(_has_a(f) for f in _fmts(info))
            dur = float(info.get("duration") or 0)
            job.result = {"ok": True, "title": info.get("title") or "",
                          "site": info.get("extractor_key") or "", "top": top,
                          "sound": sound, "duration": dur}
            job.text = "Works"
        job = self.jobs.submit("check", url, fn, heavy=False)
        return {"job": job.id}

    def api_stop(self, a):
        self.jobs.stop(a["id"])
        return {"ok": True}

    def api_poll(self, a):
        ev, self.events = self.events, []
        return {"jobs": self.jobs.snapshot(), "events": ev}

    def api_open_folder(self, a):
        p = a.get("path") or ""
        if p == "LINKS":
            os.makedirs(LINK_DIR, exist_ok=True)
            p = LINK_DIR
        if os.path.isdir(p):
            subprocess.run(["open", p] if sys.platform == "darwin" else ["xdg-open", p])
        elif os.path.isfile(p):
            subprocess.run(["open", "-R", p] if sys.platform == "darwin"
                           else ["xdg-open", os.path.dirname(p)])
        return {"ok": True}


# ================================================================ local web server

def make_server(backend):
    ui = resource_dir()

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass

        def send_body(self, code, body, ctype):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            u = urllib.parse.urlparse(self.path)
            if u.path in ("/", "/index.html"):
                q = urllib.parse.parse_qs(u.query)
                if q.get("t", [""])[0] != backend.token:
                    return self.send_body(403, b"forbidden", "text/plain")
                with open(os.path.join(ui, "index.html"), "rb") as fh:
                    body = fh.read().replace(b"__TOKEN__", backend.token.encode())
                return self.send_body(200, body, "text/html; charset=utf-8")
            if u.path.startswith("/media/"):
                parts = u.path.split("/")
                fp = backend.media.get(parts[2] if len(parts) > 2 else "")
                if not fp or not os.path.isfile(fp):
                    return self.send_body(404, b"not found", "text/plain")
                return self.send_file(fp, head=False)
            if u.path.startswith("/remote/"):
                return self.send_remote(u.path.split("/")[2])
            return self.send_body(404, b"not found", "text/plain")

        def send_remote(self, lid):
            """Passes the online preview stream through, with byte ranges, so the
            player works like with a local file (and the page can read its frames)."""
            try:
                rec = backend.link(lid)
            except Exception:
                return self.send_body(404, b"not found", "text/plain")
            for attempt in (0, 1):
                f = rec["preview"]
                headers = dict(f.get("http_headers") or {})
                if self.headers.get("Range"):
                    headers["Range"] = self.headers["Range"]
                req = urllib.request.Request(f["url"], headers=headers)
                try:
                    up = urllib.request.urlopen(req, timeout=30, context=ssl_context())
                    break
                except urllib.error.HTTPError as e:
                    if e.code in (403, 410) and attempt == 0:
                        rec.update(backend.resolve(rec["url"]))
                        continue
                    return self.send_body(e.code, b"upstream error", "text/plain")
                except Exception:
                    return self.send_body(502, b"upstream error", "text/plain")
            self.send_response(up.status)
            for h in ("Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"):
                if up.headers.get(h):
                    self.send_header(h, up.headers[h])
            if not up.headers.get("Accept-Ranges"):
                self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
            try:
                while True:
                    chunk = up.read(262144)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                up.close()

        def do_HEAD(self):
            u = urllib.parse.urlparse(self.path)
            if u.path.startswith("/media/"):
                parts = u.path.split("/")
                fp = backend.media.get(parts[2] if len(parts) > 2 else "")
                if fp and os.path.isfile(fp):
                    return self.send_file(fp, head=True)
            self.send_response(404)
            self.end_headers()

        def send_file(self, fp, head):
            size = os.path.getsize(fp)
            start, end = 0, size - 1
            m = re.match(r"bytes=(\d*)-(\d*)", self.headers.get("Range") or "")
            if m:
                if m.group(1):
                    start = int(m.group(1))
                    if m.group(2):
                        end = min(int(m.group(2)), size - 1)
                elif m.group(2):
                    start = max(0, size - int(m.group(2)))
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            else:
                self.send_response(200)
            ext = os.path.splitext(fp)[1].lower()
            ctype = {".mov": "video/quicktime", ".webm": "video/webm"}.get(ext, "video/mp4")
            self.send_header("Content-Type", ctype)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(end - start + 1))
            self.end_headers()
            if head:
                return
            with open(fp, "rb") as fh:
                fh.seek(start)
                left = end - start + 1
                try:
                    while left > 0:
                        chunk = fh.read(min(262144, left))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        left -= len(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        def do_POST(self):
            u = urllib.parse.urlparse(self.path)
            if not u.path.startswith("/api/") or self.headers.get("X-Token") != backend.token:
                return self.send_body(403, b"{}", "application/json")
            n = int(self.headers.get("Content-Length") or 0)
            try:
                args = json.loads(self.rfile.read(n) or b"{}")
            except ValueError:
                args = {}
            fn = getattr(backend, "api_" + u.path[5:], None)
            if not fn:
                return self.send_body(404, b'{"error":"no such call"}', "application/json")
            try:
                res = fn(args)
                body = json.dumps({"ok": True, "data": res}).encode()
            except Exception as e:
                body = json.dumps({"ok": False, "error": str(e)}).encode()
            self.send_body(200, body, "application/json")

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


# ================================================================ window

def bind_drop(window, backend):
    from webview.dom import DOMEventHandler

    def on_drop(e):
        files = (e.get("dataTransfer") or {}).get("files", [])
        paths = [f.get("pywebviewFullPath") for f in files if f.get("pywebviewFullPath")]
        vids = [p for p in paths if os.path.splitext(p)[1].lower() in VIDEO_EXT]
        if vids:
            backend.push_event({"type": "open", "paths": vids})
        elif paths:
            backend.push_event({"type": "toast", "text": "No video files recognised"})

    def noop(e):
        pass
    doc = window.dom.document
    doc.events.dragenter += DOMEventHandler(noop, True, True)
    doc.events.dragstart += DOMEventHandler(noop, True, True)
    doc.events.dragover += DOMEventHandler(noop, True, True, debounce=500)
    doc.events.drop += DOMEventHandler(on_drop, True, True)


def fix_mac_keys():
    """pywebview's own handling of the Command keys fails inside WebKit, so
    Cmd+V, C, X, A, Z did nothing. Send them through the normal Mac actions,
    and keep the right-click menu (Paste, Copy) in text fields."""
    try:
        import AppKit
        import objc
        from webview.platforms import cocoa
        Host = cocoa.BrowserView.WebKitHost
    except Exception:
        return False
    actions = {"x": "cut:", "c": "copy:", "v": "paste:", "a": "selectAll:"}
    cmd_flag = getattr(AppKit, "NSEventModifierFlagCommand", 1 << 20)
    shift_flag = getattr(AppKit, "NSEventModifierFlagShift", 1 << 17)

    def keyDown_(self, event):
        flags = event.modifierFlags()
        if flags & cmd_flag:
            ch = (event.charactersIgnoringModifiers() or "").lower()
            if ch in actions:
                AppKit.NSApp.sendAction_to_from_(actions[ch], None, self)
                return
            if ch == "z":
                AppKit.NSApp.sendAction_to_from_("redo:" if flags & shift_flag else "undo:", None, self)
                return
            if ch == "q":
                AppKit.NSApp.terminate_(self)
                return
        objc.super(Host, self).keyDown_(event)

    def willOpenMenu_withEvent_(self, menu, event):
        pass

    objc.classAddMethods(Host, [
        objc.selector(keyDown_, selector=b"keyDown:", signature=b"v@:@"),
        objc.selector(willOpenMenu_withEvent_, selector=b"willOpenMenu:withEvent:", signature=b"v@:@@"),
    ])
    return True


def main():
    import webview
    fix_mac_keys()
    backend = Backend(get_ffmpeg())
    srv = make_server(backend)
    url = f"http://127.0.0.1:{srv.server_address[1]}/?t={backend.token}"
    window = webview.create_window("Video Stills", url, width=1140, height=780,
                                   min_size=(1000, 680), background_color="#3a3a3c")
    backend.window = window
    demo = os.environ.get("VIDEO_STILLS_OPEN")
    if demo:
        backend.push_event({"type": "open", "paths": [demo]})

    def started(w):
        w.events.loaded.wait(20)
        try:
            bind_drop(w, backend)
        except Exception:
            pass
        ui_test = os.environ.get("VIDEO_STILLS_UI_TEST")
        if ui_test:
            threading.Thread(target=run_ui_test, args=(w, ui_test), daemon=True).start()
    webview.start(started, window)


def run_ui_test(window, report_path):
    """Opens a video in the real WebKit window, plays it muted and reports."""
    lines = []
    try:
        time.sleep(4)
        for _ in range(40):
            st = window.evaluate_js("JSON.stringify(window.app ? app.testState() : null)")
            if st and st != "null" and json.loads(st).get("duration", 0) > 0:
                break
            time.sleep(0.5)
        st0 = json.loads(window.evaluate_js("JSON.stringify(app.testState())"))
        lines.append(f"{'PASS' if st0.get('duration', 0) > 5 else 'FAIL'}  ui video loaded  {st0}")
        window.evaluate_js("app.testPlay()")
        time.sleep(3)
        st1 = json.loads(window.evaluate_js("JSON.stringify(app.testState())"))
        moved = st1.get("time", 0) - st0.get("time", 0)
        lines.append(f"{'PASS' if moved > 1.5 else 'FAIL'}  ui playback  moved {moved:.2f}s  {st1}")
        window.evaluate_js("app.testPause()")
        # Cmd+V typed into the link field
        subprocess.run(["pbcopy"], input=b"https://example.com/paste-test", timeout=5)
        window.evaluate_js("app.testFocusLink()")
        time.sleep(0.5)
        native_key(window, "v")
        time.sleep(1.2)
        val = window.evaluate_js("document.getElementById('link').value")
        lines.append(f"{'PASS' if val == 'https://example.com/paste-test' else 'FAIL'}  ui Cmd+V pastes into the link field  {val!r}")
        native_key(window, "a")
        time.sleep(0.4)
        sel = window.evaluate_js("(function(){var e=document.getElementById('link');return e.selectionEnd-e.selectionStart})()")
        lines.append(f"{'PASS' if sel and int(sel) > 10 else 'FAIL'}  ui Cmd+A selects the text  {sel}")
    except Exception as e:
        lines.append(f"FAIL  ui test  {e!r}")
    with open(report_path, "w") as fh:
        fh.write("\n".join(lines) + "\n")
    time.sleep(2)
    window.destroy()


def native_key(window, ch):
    """Sends a real Command+key event to the app window (used by the build test)."""
    import AppKit
    from PyObjCTools import AppHelper
    from webview.platforms import cocoa
    done = threading.Event()

    def go():
        try:
            bv = list(cocoa.BrowserView.instances.values())[0]
            win = bv.window
            win.makeKeyAndOrderFront_(None)
            win.makeFirstResponder_(bv.webview)
            ev = AppKit.NSEvent.keyEventWithType_location_modifierFlags_timestamp_windowNumber_context_characters_charactersIgnoringModifiers_isARepeat_keyCode_(
                AppKit.NSEventTypeKeyDown, (0, 0), AppKit.NSEventModifierFlagCommand, 0,
                win.windowNumber(), None, ch, ch, False, {"v": 9, "a": 0, "c": 8}.get(ch, 0))
            win.sendEvent_(ev)
        finally:
            done.set()
    AppHelper.callAfter(go)
    done.wait(5)


# ================================================================ self-test (used by the build)

def selftest(out_dir):
    ok = True
    report = []

    def check(name, cond, extra=""):
        nonlocal ok
        ok = ok and bool(cond)
        report.append(f"{'PASS' if cond else 'FAIL'}  {name}  {extra}")

    os.makedirs(out_dir, exist_ok=True)
    ff = get_ffmpeg()
    check("ffmpeg found", ff, str(ff))
    src = os.path.join(out_dir, "test film.mp4")
    subprocess.run([ff, "-y", "-loglevel", "error", "-f", "lavfi",
                    "-i", "testsrc2=size=1920x1080:rate=25", "-f", "lavfi",
                    "-i", "sine=frequency=440", "-t", "12", "-c:v", "libx264",
                    "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest",
                    "-movflags", "+faststart", src])
    mkv = os.path.join(out_dir, "test remux.mkv")
    subprocess.run([ff, "-y", "-loglevel", "error", "-i", src, "-c", "copy", mkv])
    avi = os.path.join(out_dir, "test transcode.avi")
    subprocess.run([ff, "-y", "-loglevel", "error", "-i", src, "-c:v", "mpeg4", "-q:v", "5",
                    "-c:a", "mp3", avi])
    info = probe(ff, src)
    check("probe", info["w"] == 1920 and info["audio"] and info["vcodec"] == "h264", str(info))
    ev = threading.Event()
    folder, n = extract_stills(ff, src, 5, "4:5", 0.5, lambda i, k: None, ev)
    check("stills 4:5", n == 3, f"{n} files")
    mp4 = export_clip(ff, src, info, 2, 6, "MP4", "9:16", 0.3, True, 720, lambda p: None, ev, [])
    i2 = probe(ff, mp4)
    check("clip MP4 9:16 with audio", i2["w"] == 606 and i2["audio"], str(i2))
    gif = export_clip(ff, src, info, 2, 4, "GIF", "1:1", 0.5, True, 480, lambda p: None, ev, [])
    check("clip GIF 1:1", gif and os.path.getsize(gif) > 1000, str(gif))

    # API over the local server
    global CACHE_DIR, LINK_DIR
    CACHE_DIR = os.path.join(out_dir, "cache")
    LINK_DIR = os.path.join(out_dir, "links")
    be = Backend(ff)
    srv = make_server(be)
    base = f"http://127.0.0.1:{srv.server_address[1]}"

    def call(name, **args):
        req = urllib.request.Request(base + "/api/" + name, data=json.dumps(args).encode(),
                                     headers={"X-Token": be.token,
                                              "Content-Type": "application/json"})
        res = json.loads(urllib.request.urlopen(req, timeout=60).read())
        if not res["ok"]:
            raise RuntimeError(res["error"])
        return res["data"]

    def wait(job_id, limit=300):
        t0 = time.time()
        while time.time() - t0 < limit:
            j = call("poll")["jobs"][job_id]
            if j["state"] in ("done", "error", "stopped"):
                return j
            time.sleep(0.3)
        return {"state": "timeout"}

    try:
        page = urllib.request.urlopen(f"{base}/?t={be.token}", timeout=10).read()
        check("interface page served", b"Video Stills" in page and be.token.encode() in page)
        o = call("open_path", path=src)
        check("open MP4 plays directly", o["plan"] == "direct" and o.get("url"), o["plan"])
        r = urllib.request.Request(base + o["url"], headers={"Range": "bytes=100-199"})
        resp = urllib.request.urlopen(r, timeout=10)
        check("video served with byte ranges", resp.status == 206 and len(resp.read()) == 100)
        o2 = call("open_path", path=mkv)
        j = wait(o2["job"])
        check("MKV gets a quick preview copy", o2["plan"] == "remux" and j["state"] == "done", j["state"])
        o3 = call("open_path", path=avi)
        j = wait(o3["job"])
        check("AVI gets a converted preview", o3["plan"] == "transcode" and j["state"] == "done", j["state"])
        js = [call("export_stills", path=src, interval=2, ratio="1:1", pos=0.5)["job"],
              call("export_stills", path=src, interval=3, ratio="Original", pos=0.5)["job"],
              call("export_clip", path=src, start=1, end=3, fmt="MP4", ratio="4:5", pos=0.5,
                   keep_audio=True, gif_width=720)["job"]]
        time.sleep(0.6)
        states = [j2["state"] for k, j2 in call("poll")["jobs"].items() if k in js]
        check("two jobs at a time, the third waits",
              states.count("running") <= 2 and "waiting" in states, str(states))
        res = [wait(x) for x in js]
        check("all three jobs finish", all(r["state"] == "done" for r in res),
              str([r.get("text") for r in res]))
    except Exception as e:
        check("api", False, repr(e))

    # links: yt-dlp download from a seekable local server
    class RangeHandler(http.server.BaseHTTPRequestHandler):
        """Serves files with byte ranges, like YouTube's video servers."""

        def log_message(self, *a):
            pass

        def do_HEAD(self):
            self.do_GET(body=False)

        def do_GET(self, body=True):
            fp = os.path.join(out_dir, urllib.parse.unquote(self.path.lstrip("/")))
            if not os.path.isfile(fp):
                self.send_error(404)
                return
            size = os.path.getsize(fp)
            start, end = 0, size - 1
            m = re.match(r"bytes=(\d*)-(\d*)", self.headers.get("Range") or "")
            if m:
                if m.group(1):
                    start = int(m.group(1))
                    if m.group(2):
                        end = min(int(m.group(2)), size - 1)
                elif m.group(2):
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
    lsrv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RangeHandler)
    lsrv.handle_error = lambda *a, **k: None
    threading.Thread(target=lsrv.serve_forever, daemon=True).start()
    try:
        jl = call("open_link", url=f"http://127.0.0.1:{lsrv.server_address[1]}/test%20film.mp4")["job"]
        j = wait(jl)
        r = j.get("result", {})
        check("read link (no download)", j["state"] == "done" and r.get("link") and
              r.get("duration", 0) > 10, j.get("text", "") + " " + j.get("error", ""))
        jc = wait(call("check_link", url=f"http://127.0.0.1:{lsrv.server_address[1]}/test%20film.mp4")["job"])
        check("Check: a working link says it works", jc["state"] == "done" and jc["result"].get("ok"),
              str(jc.get("result")) + jc.get("error", ""))
        jb = wait(call("check_link", url=f"http://127.0.0.1:{lsrv.server_address[1]}/nothing-here")["job"])
        check("Check: a broken link gives a reason", jb["state"] == "error" and jb.get("error"),
              jb.get("error", "")[:80])
        if shutil.which("pbcopy"):
            subprocess.run(["pbcopy"], input=b"clipboard-test", timeout=5)
            check("Paste button reads the clipboard", call("clipboard")["text"] == "clipboard-test")
        rq = urllib.request.Request(base + r["preview"], headers={"Range": "bytes=0-999"})
        resp = urllib.request.urlopen(rq, timeout=20)
        check("link preview streams with byte ranges", resp.status == 206 and len(resp.read()) == 1000)
        js1 = call("export_stills", link=r["link"], interval=4, ratio="4:5", pos=0.5, quality="Best")["job"]
        js2 = call("export_clip", link=r["link"], start=2, end=5, fmt="MP4", ratio="9:16", pos=0.5,
                   keep_audio=True, gif_width=720, quality="1080p")["job"]
        a1, a2 = wait(js1), wait(js2)
        check("stills from link stream", a1["state"] == "done" and a1["result"].get("count") == 3,
              a1.get("text", "") + a1.get("error", ""))
        f2 = a2.get("result", {}).get("file")
        p2 = probe(ff, f2) if f2 else {}
        check("clip from link stream with audio", a2["state"] == "done" and p2.get("audio") and
              2.8 < p2.get("duration", 0) < 3.3, a2.get("text", "") + a2.get("error", ""))
        check("nothing downloaded", not any(n.endswith(".mp4") and "test film.mp4" == n
                                            for n in os.listdir(LINK_DIR)), str(os.listdir(LINK_DIR)))
    except Exception as e:
        check("links", False, repr(e))
    yurl = os.environ.get("VIDEO_STILLS_SELFTEST_YOUTUBE")
    if yurl:
        try:
            info = link_info(get_ytdlp(lambda t: None), yurl)
            pv = pick_preview(info)
            vv, aa = pick_export(info, "1080p")
            report.append(f"INFO  YouTube read: preview {_short_side(pv)}p, export {_short_side(vv)}p, audio {bool(aa)}")
        except Exception as e:
            report.append(f"INFO  YouTube not reachable from this machine: {str(e)[:120]}")
    srv.shutdown()
    lsrv.shutdown()
    text = "\n".join(report)
    print(text)
    with open(os.path.join(out_dir, "report.txt"), "w") as fh:
        fh.write(text + "\n")
    return 0 if ok else 1


if __name__ == "__main__":
    if os.environ.get("VIDEO_STILLS_SELFTEST"):
        sys.exit(selftest(os.environ["VIDEO_STILLS_SELFTEST"]))
    if os.environ.get("VIDEO_STILLS_SERVE_ONLY"):
        # development: interface in any browser, no window
        be = Backend(get_ffmpeg())
        s = make_server(be)
        print(f"http://127.0.0.1:{s.server_address[1]}/?t={be.token}", flush=True)
        if os.environ.get("VIDEO_STILLS_OPEN"):
            be.push_event({"type": "open", "paths": [os.environ["VIDEO_STILLS_OPEN"]]})
        while True:
            time.sleep(3600)
    main()
