#!/usr/bin/env python3
"""Media downloader (yt-dlp + ffmpeg) for Termux (Android) and Unix/Windows."""

import argparse
from collections import deque
import json
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

try:
    import termios
    import tty
    HAS_TERMIOS = True
except ImportError:
    HAS_TERMIOS = False

try:
    import msvcrt
    HAS_MSVCRT = True
except ImportError:
    HAS_MSVCRT = False

IS_TERMUX = (
    bool(os.environ.get("TERMUX_VERSION"))
    or str(Path.home()).startswith("/data/data/com.termux")
    or Path("/data/data/com.termux").exists()
)
DATA_DIR = Path.home() / ".mediadl"
CONFIG_PATH = DATA_DIR / "config.json"


def get_shared_termux_dir(kind: str) -> Path | None:
    sub = "Music" if kind == "mp3" else "Movies"
    link_name = "music" if kind == "mp3" else "movies"
    for c in (Path.home() / "storage" / link_name, Path("/storage/emulated/0") / sub):
        if c.exists() and os.access(c, os.W_OK):
            return c
    for base in (Path.home() / "storage" / "shared", Path("/storage/emulated/0")):
        if base.exists() and os.access(base, os.W_OK):
            return base / sub
    return None


def get_default_media_dir(kind: str) -> str:
    if IS_TERMUX:
        shared = get_shared_termux_dir(kind)
        if shared:
            return str(shared)
        return str(Path.home() / ("Music" if kind == "mp3" else "Videos"))
    return str(Path.home() / ("Music" if kind == "mp3" else "Videos"))


def write_config(cfg: dict) -> None:
    CONFIG_PATH.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    if os.name == "posix":
        try:
            os.chmod(CONFIG_PATH, 0o600)
        except OSError:
            pass


def default_config() -> dict:
    return {
        "musicDir": get_default_media_dir("mp3"),
        "videoDir": get_default_media_dir("mp4"),
        "maxHeight": 1080,
        "mp3Bitrate": 192,
        "jobs": 3,
    }


def load_config() -> dict:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    defaults = default_config()
    if not CONFIG_PATH.exists():
        write_config(defaults)
        return defaults

    try:
        loaded = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        if not isinstance(loaded, dict):
            raise ValueError("Config root must be a JSON object.")
    except (OSError, ValueError) as exc:
        print(f"\033[33mWarning: Could not read {CONFIG_PATH} ({exc}); using defaults.\033[0m")
        return defaults

    cfg = {**defaults, **loaded}
    if IS_TERMUX:
        changed = False
        for key, kind in (("musicDir", "mp3"), ("videoDir", "mp4")):
            cur = str(cfg.get(key, ""))
            if not cur or cur.startswith("/data/data/com.termux/"):
                shared = get_shared_termux_dir(kind)
                if shared:
                    cfg[key] = str(shared)
                    changed = True
        if changed:
            write_config(cfg)
    return cfg


def parse_int_setting(value, default: int) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def resolve_dir(p: str) -> Path:
    return Path(os.path.expandvars(os.path.expanduser(p)))


def confirm_action(message: str, yes_flag: bool = False) -> bool:
    if yes_flag:
        return True
    try:
        ans = input(f"{message} [Y/n] ").strip()
    except EOFError:
        return False
    return ans == "" or ans.lower().startswith("y")


def confirm_continue(yes_flag: bool) -> bool:
    if yes_flag or not sys.stdin.isatty():
        return False
    print()
    try:
        ans = input("Continue downloading? [Y/n] ").strip().lower()
    except EOFError:
        return False
    return ans == "" or ans.startswith("y")


def update_ytdlp() -> int:
    print("\033[90mUpdating yt-dlp...\033[0m")
    if IS_TERMUX:
        return subprocess.run([sys.executable, "-m", "pip", "install", "--upgrade", "yt-dlp"], check=False).returncode
    if not shutil.which("yt-dlp"):
        raise RuntimeError("'yt-dlp' was not found. Install it and retry.")
    return subprocess.run(["yt-dlp", "-U"], check=False).returncode


def assert_tools() -> None:
    for tool in ("yt-dlp", "ffmpeg"):
        if shutil.which(tool):
            continue
        if not IS_TERMUX:
            raise RuntimeError(f"'{tool}' was not found. Install it and retry.")
        if not confirm_action(f"'{tool}' was not found. Install it now?"):
            raise RuntimeError(f"'{tool}' is required.")
        if tool == "yt-dlp":
            subprocess.run([sys.executable, "-m", "pip", "install", "--upgrade", "yt-dlp"], check=True)
        else:
            subprocess.run(["pkg", "install", "-y", "ffmpeg"], check=True)
        if not shutil.which(tool):
            raise RuntimeError(f"'{tool}' still not found after install.")


_WIDTH_CACHE = [0.0, 79]


def get_line_width() -> int:
    now = time.monotonic()
    if now - _WIDTH_CACHE[0] < 0.5:
        return _WIDTH_CACHE[1]
    try:
        cols = shutil.get_terminal_size((80, 24)).columns - 1
        w = 79 if cols < 20 else cols
    except Exception:
        w = 79
    _WIDTH_CACHE[0] = now
    _WIDTH_CACHE[1] = w
    return w


def clear_line() -> None:
    sys.stdout.write("\r" + (" " * get_line_width()) + "\r")
    sys.stdout.flush()


def write_bar(pct: float, text: str) -> None:
    w = 24
    clamped = min(100.0, max(0.0, pct))
    fill = int(round(clamped / 100.0 * w))
    line = f"[{'#' * fill}{'-' * (w - fill)}] {pct:5.1f}%  {text}"
    max_w = get_line_width()
    if len(line) > max_w:
        line = line[:max_w]
    sys.stdout.write("\r" + line.ljust(max_w))
    sys.stdout.flush()


def parse_pct(s: str) -> float:
    try:
        return float(s.strip().rstrip("%"))
    except ValueError:
        return 0.0


def format_duration(sec) -> str:
    if not sec:
        return "--:--"
    total = int(float(sec))
    h, rem = divmod(total, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"


_WIN_RESERVED = frozenset(
    {"CON", "PRN", "AUX", "NUL", *(f"COM{i}" for i in range(1, 10)), *(f"LPT{i}" for i in range(1, 10))}
)


_SAFE_DIR_TRANS = str.maketrans(
    {ch: "_" for ch in '<>:"/\\|?*' + "".join(chr(c) for c in range(32))}
)


def get_safe_dir_name(name: str) -> str:
    if not name:
        return "Playlist"
    cleaned = name.translate(_SAFE_DIR_TRANS).strip().rstrip(". ")
    if not cleaned:
        return "Playlist"
    if cleaned.upper() in _WIN_RESERVED:
        return f"_{cleaned}"
    return cleaned


def validate_url(url: str) -> str:
    cleaned = (url or "").strip()
    if not cleaned:
        raise ValueError("A URL is required.")
    low8 = cleaned[:8].lower()
    if cleaned[0] == "-" or not (low8.startswith("http://") or low8.startswith("https://")):
        raise ValueError(f"Invalid URL '{cleaned}'. Expected an http:// or https:// URL.")
    return cleaned


def get_preview(
    target: str,
    is_single: bool,
    item_range: str,
    cookies: str = "",
    cookies_from_browser: str = "",
) -> dict:
    target = validate_url(target)
    cmd = ["yt-dlp", "-J", "--flat-playlist", "--no-warnings"]
    if is_single:
        cmd.append("--no-playlist")
    if item_range:
        cmd.extend(["--playlist-items", item_range])
    if cookies:
        cmd.extend(["--cookies", str(resolve_dir(cookies))])
    if cookies_from_browser:
        cmd.extend(["--cookies-from-browser", cookies_from_browser])
    cmd.extend(["--", target])
    proc = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8")
    if proc.returncode != 0:
        raise RuntimeError(f"Could not read URL:\n{proc.stderr.strip()}")
    return json.loads(proc.stdout)


def new_download_args(
    fmt: str,
    is_playlist: bool,
    type_dir: Path,
    archive: Path,
    height: int,
    kbps: int,
    metadata: bool,
    is_single: bool,
    item_range: str,
    custom_stem: str = "",
    no_archive: bool = False,
    temp_dir: Path | None = None,
    cookies: str = "",
    cookies_from_browser: str = "",
) -> list[str]:
    if custom_stem:
        stem = custom_stem
    elif is_playlist:
        stem = "%(playlist_title)s/%(playlist_index)03d - %(title)s [%(id)s]"
    else:
        stem = "%(title)s [%(id)s]"

    args = [
        "--newline", "--progress", "--no-warnings", "--no-simulate", "--ignore-errors",
        "--windows-filenames",
        "-P", str(type_dir),
        *(["-P", f"temp:{temp_dir}"] if temp_dir else []),
        "-o", f"{stem}.%(ext)s",
        "--progress-template",
        "download:@@%(info.playlist_index)s|%(info.n_entries)s|%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(info.title).60s",
        "--progress-template", "postprocess:##%(info.title).60s",
        "--print", "after_move:DONE|%(extractor_key)s|%(id)s|%(filepath)s",
    ]
    if not no_archive:
        args.extend(["--download-archive", str(archive)])

    if fmt == "mp3":
        args.extend(["-f", "bestaudio/best", "-x", "--audio-format", "mp3", "--audio-quality", f"{kbps}K"])
    else:
        sort_expr = f"res:{height},ext:mp4:m4a" if height > 0 else "ext:mp4:m4a"
        args.extend(["-f", "bv*+ba/b", "-S", sort_expr, "--merge-output-format", "mp4"])

    args.extend(["--embed-metadata", "--embed-thumbnail", "--convert-thumbnails", "jpg"])
    if metadata:
        args.extend([
            "--write-info-json", "--write-description",
            "-o", f"infojson:_meta/{stem}", "-o", f"description:_meta/{stem}",
        ])
    if is_single:
        args.append("--no-playlist")
    if item_range:
        args.extend(["--playlist-items", item_range])
    if cookies:
        args.extend(["--cookies", str(resolve_dir(cookies))])
    if cookies_from_browser:
        args.extend(["--cookies-from-browser", cookies_from_browser])
    return args


class RawKeyReader:
    """Non-blocking C / Ctrl+C detector on POSIX TTYs and Windows consoles."""

    def __init__(self) -> None:
        self.fd = sys.stdin.fileno() if sys.stdin.isatty() and HAS_TERMIOS else None
        self.win_tty = os.name == "nt" and HAS_MSVCRT and sys.stdin.isatty()
        self.old_attrs = None

    def __enter__(self):
        if self.fd is not None:
            self.old_attrs = termios.tcgetattr(self.fd)
            tty.setcbreak(self.fd)
        return self

    def __exit__(self, *_):
        if self.fd is not None and self.old_attrs is not None:
            termios.tcsetattr(self.fd, termios.TCSADRAIN, self.old_attrs)

    def cancel_pressed(self) -> bool:
        if self.win_tty:
            while msvcrt.kbhit():
                ch = msvcrt.getch()
                if ch in (b"c", b"C", b"\x03"):
                    return True
                if ch in (b"\x00", b"\xe0") and msvcrt.kbhit():
                    msvcrt.getch()
            return False
        if self.fd is None:
            return False
        ready, _, _ = select.select([self.fd], [], [], 0)
        if not ready:
            return False
        ch = os.read(self.fd, 1)
        return ch in (b"c", b"C", b"\x03")


def kill_proc_tree(proc: subprocess.Popen) -> None:
    try:
        if os.name == "posix":
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        else:
            proc.kill()
    except Exception:
        try:
            proc.kill()
        except Exception:
            pass


def spawn_ytdlp_proc(arg_list: list[str], target: str) -> subprocess.Popen:
    target = validate_url(target)
    return subprocess.Popen(
        ["yt-dlp", *arg_list, "--", target],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
        start_new_session=(os.name == "posix"),
    )


def parse_done_line(line: str, fallback_id: str = "") -> tuple[str, str, str]:
    payload = line[5:]
    parts = payload.split("|", 2)
    if len(parts) == 3:
        return parts[0].strip().lower(), parts[1].strip(), parts[2].strip()
    return "youtube", fallback_id, payload.strip()


def invoke_ytdlp_sequential(arg_list: list[str], target: str) -> dict:
    st = {"done": 0, "completed": set(), "errors": [], "cancelled": False}
    last_err = [""]
    io_lock = threading.Lock()
    proc = spawn_ytdlp_proc(arg_list, target)

    def read_err():
        assert proc.stderr is not None
        for line in proc.stderr:
            line = line.rstrip("\r\n")
            if line.strip():
                last_err[0] = line
            if line.startswith("ERROR:"):
                with io_lock:
                    st["errors"].append(line)
                    clear_line()
                    print(f"\033[31m{line}\033[0m")

    def read_out():
        assert proc.stdout is not None
        for line in proc.stdout:
            line = line.rstrip("\r\n")
            if line.startswith("@@"):
                f = line[2:].split("|", 5)
                if len(f) < 6:
                    continue
                prefix = f"[{f[0]}/{f[1]}] " if f[0].isdigit() and f[1].isdigit() else ""
                text = f"{prefix}{f[3].strip()} ETA {f[4].strip()}  {f[5]}"
                with io_lock:
                    write_bar(parse_pct(f[2]), text)
            elif line.startswith("##"):
                with io_lock:
                    clear_line()
                    sys.stdout.write("Processing (ffmpeg): " + line[2:])
                    sys.stdout.flush()
            elif line.startswith("DONE|"):
                _, _, done_path = parse_done_line(line)
                with io_lock:
                    st["done"] += 1
                    if done_path:
                        st["completed"].add(os.path.realpath(done_path))
                    clear_line()
                    print(f"\033[32m[OK] {Path(done_path).name}\033[0m")

    t_out = threading.Thread(target=read_out, daemon=True)
    t_err = threading.Thread(target=read_err, daemon=True)
    t_out.start()
    t_err.start()

    print("\033[90mPress C to cancel.\033[0m")
    try:
        with RawKeyReader() as keys:
            while proc.poll() is None:
                if keys.cancel_pressed():
                    st["cancelled"] = True
                    kill_proc_tree(proc)
                    break
                time.sleep(0.05)
    except KeyboardInterrupt:
        st["cancelled"] = True
        kill_proc_tree(proc)

    rc = proc.wait()
    t_out.join(timeout=2)
    t_err.join(timeout=2)
    if not st["cancelled"] and rc != 0 and not st["errors"]:
        msg = last_err[0] or f"yt-dlp exited with code {rc}"
        st["errors"].append(msg)
        clear_line()
        print(f"\033[31m{msg}\033[0m")
    return st


def format_parallel_status(done: int, total: int, statuses: list[tuple[int, str]], max_w: int) -> str:
    if max_w < 80:
        parts = [f"#{idx} {st_text.split(' (', 1)[0]}" for idx, st_text in statuses]
        line = f"[{done}/{total}] " + " | ".join(parts)
    else:
        parts = [f"#{idx}: {st_text}" for idx, st_text in statuses]
        line = f"[{done}/{total} done | {len(statuses)} active]  " + " | ".join(parts)
    return line[:max_w] if len(line) > max_w else line


def invoke_ytdlp_parallel(
    items: list[dict],
    playlist_dir: str,
    target_url: str,
    fmt: str,
    type_dir: Path,
    archive: Path,
    height: int,
    kbps: int,
    metadata: bool,
    max_jobs: int,
    temp_dir: Path | None = None,
    no_archive: bool = False,
    cookies: str = "",
    cookies_from_browser: str = "",
) -> dict:
    st = {"done": 0, "completed": set(), "errors": [], "cancelled": False}
    lock = threading.Lock()
    pending = deque(items)
    active: list[dict] = []
    archive_fp = None if no_archive else archive.open("a", encoding="utf-8")

    def spawn_worker(item: dict) -> dict:
        stem = f"{playlist_dir}/{item['index']:03d} - %(title)s [%(id)s]"
        if item["url"]:
            args = new_download_args(
                fmt, True, type_dir, archive, height, kbps, metadata, True, "", stem,
                no_archive=True, temp_dir=temp_dir, cookies=cookies, cookies_from_browser=cookies_from_browser,
            )
            tgt = item["url"]
        else:
            args = new_download_args(
                fmt, True, type_dir, archive, height, kbps, metadata, False, str(item["index"]), "",
                no_archive=True, temp_dir=temp_dir, cookies=cookies, cookies_from_browser=cookies_from_browser,
            )
            tgt = target_url

        tgt = validate_url(tgt)
        proc = spawn_ytdlp_proc(args, tgt)
        w = {"proc": proc, "item": item, "status": "starting", "last_err": "", "had_error": False}

        def pump_out():
            assert proc.stdout is not None
            for line in proc.stdout:
                line = line.rstrip("\r\n")
                if line.startswith("@@"):
                    f = line[2:].split("|", 6)
                    if len(f) >= 6:
                        pct = f[2].strip()
                        spd = f[3].strip()
                        with lock:
                            w["status"] = f"{pct} ({spd})" if spd and spd != "N/A" else pct
                elif line.startswith("##"):
                    with lock:
                        w["status"] = "ffmpeg"
                elif line.startswith("DONE|"):
                    ext_key, vid_id, done_path = parse_done_line(line, item["id"])
                    with lock:
                        st["done"] += 1
                        if done_path:
                            st["completed"].add(os.path.realpath(done_path))
                        if vid_id and archive_fp is not None:
                            archive_fp.write(f"{ext_key} {vid_id}\n")
                            archive_fp.flush()
                        clear_line()
                        print(f"\033[32m[OK] {Path(done_path).name}\033[0m")

        def pump_err():
            assert proc.stderr is not None
            for line in proc.stderr:
                line = line.rstrip("\r\n")
                with lock:
                    if line.strip():
                        w["last_err"] = line
                    if line.startswith("ERROR:"):
                        w["had_error"] = True
                        st["errors"].append(line)
                        clear_line()
                        print(f"\033[31m{line}\033[0m")

        w["t_out"] = threading.Thread(target=pump_out, daemon=True)
        w["t_err"] = threading.Thread(target=pump_err, daemon=True)
        w["t_out"].start()
        w["t_err"].start()
        return w

    print(f"\033[90mDownloading {len(items)} item(s) with {max_jobs} parallel workers. Press C to cancel.\033[0m")
    last_draw = 0.0
    try:
        with RawKeyReader() as keys:
            while pending or active:
                while len(active) < max_jobs and pending and not st["cancelled"]:
                    active.append(spawn_worker(pending.popleft()))

                finished_any = False
                for w in list(active):
                    if w["proc"].poll() is not None:
                        finished_any = True
                        w["t_out"].join(timeout=1)
                        w["t_err"].join(timeout=1)
                        rc = w["proc"].returncode
                        if not st["cancelled"] and rc != 0 and not w["had_error"]:
                            msg = w["last_err"] or f"Item #{w['item']['index']} exited with code {rc}"
                            with lock:
                                st["errors"].append(msg)
                                clear_line()
                                print(f"\033[31m{msg}\033[0m")
                        active.remove(w)

                if keys.cancel_pressed():
                    st["cancelled"] = True
                    for w in active:
                        kill_proc_tree(w["proc"])
                    break

                now = time.monotonic()
                if active and now - last_draw >= 0.15:
                    with lock:
                        max_w = get_line_width()
                        statuses = [(w["item"]["index"], w["status"]) for w in active]
                        line = format_parallel_status(st["done"], len(items), statuses, max_w)
                        sys.stdout.write("\r" + line.ljust(max_w))
                        sys.stdout.flush()
                    last_draw = now
                if not finished_any and (active or pending):
                    time.sleep(0.01)
    except KeyboardInterrupt:
        st["cancelled"] = True
        for w in active:
            kill_proc_tree(w["proc"])
    finally:
        for w in active:
            if st["cancelled"]:
                kill_proc_tree(w["proc"])
            w["proc"].wait()
            w["t_out"].join(timeout=1)
            w["t_err"].join(timeout=1)
        if archive_fp is not None:
            archive_fp.close()
    return st


def cleanup_temp_dir(temp_dir: Path) -> int:
    if not temp_dir.exists():
        return 0
    partial_count = 0

    def _remove_tree(path: Path) -> None:
        nonlocal partial_count
        try:
            with os.scandir(path) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            _remove_tree(Path(entry.path))
                        else:
                            partial_count += 1
                            os.unlink(entry.path)
                    except OSError:
                        pass
            os.rmdir(path)
        except OSError:
            pass

    _remove_tree(temp_dir)
    return partial_count


def load_archive_keys(archive: Path) -> tuple[set[tuple[str, str]], set[str]]:
    pairs: set[tuple[str, str]] = set()
    ids: set[str] = set()
    if archive.exists():
        for line in archive.read_text(encoding="utf-8").splitlines():
            parts = line.split()
            if len(parts) >= 2:
                pairs.add((parts[0].lower(), parts[1]))
                ids.add(parts[1])
    return pairs, ids


def entry_extractor_key(entry: dict, parent_info: dict) -> str:
    raw = str(entry.get("ie_key") or entry.get("extractor_key") or "").strip().lower()
    if not raw and entry is parent_info:
        raw = str(parent_info.get("extractor_key") or parent_info.get("extractor") or "").strip().lower()
    return raw


_UNAVAILABLE_TITLES = frozenset({"[Private video]", "[Deleted video]", "[Unavailable video]"})


def is_entry_unavailable(entry: dict) -> bool:
    if not entry.get("id"):
        return True
    return str(entry.get("title", "")).strip() in _UNAVAILABLE_TITLES


def is_entry_known(
    entry: dict,
    parent_info: dict,
    known_pairs: set[tuple[str, str]],
    known_ids: set[str],
) -> bool:
    vid_id = str(entry.get("id", ""))
    if not vid_id:
        return False
    ext_key = entry_extractor_key(entry, parent_info)
    if ext_key:
        return (ext_key, vid_id) in known_pairs
    return vid_id in known_ids


def scan_termux_media(paths: set[str], batch_size: int = 50) -> None:
    if not paths or not IS_TERMUX or not shutil.which("termux-media-scan"):
        return
    ordered = sorted(paths)
    for i in range(0, len(ordered), batch_size):
        try:
            subprocess.run(
                ["termux-media-scan", *ordered[i : i + batch_size]],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except Exception:
            break


def run_session(
    cfg: dict,
    url: str,
    fmt: str,
    item_range: str,
    is_single: bool,
    metadata: bool,
    height: int,
    kbps: int,
    out_dir: str,
    jobs: int,
    yes_flag: bool,
    last_format: list[str],
    no_archive: bool = False,
    cookies: str = "",
    cookies_from_browser: str = "",
) -> int:
    if not url:
        url = input("URL: ").strip()
    url = validate_url(url)
    if not fmt:
        f = input(f"Format (mp3/mp4) [{last_format[0]}]: ").strip().lower()
        fmt = f or last_format[0]
    if fmt not in ("mp3", "mp4"):
        raise ValueError(f"Unsupported format '{fmt}'. Use mp3 or mp4.")
    last_format[0] = fmt

    if out_dir:
        type_dir = resolve_dir(out_dir)
    elif fmt == "mp3":
        type_dir = resolve_dir(cfg.get("musicDir") or get_default_media_dir("mp3"))
    else:
        type_dir = resolve_dir(cfg.get("videoDir") or get_default_media_dir("mp4"))
    archive = DATA_DIR / f"archive-{fmt}.txt"

    print("\033[90mReading URL...\033[0m")
    info = get_preview(url, is_single, item_range, cookies=cookies, cookies_from_browser=cookies_from_browser)
    is_playlist = info.get("_type") == "playlist"
    entries = [e for e in (info.get("entries") or [] if is_playlist else [info]) if e]

    known_pairs, known_ids = (set(), set()) if no_archive else load_archive_keys(archive)

    unavailable = 0
    have = 0
    preview_tags: list[str] = []
    seen_keys: set[tuple[str, str]] = set()
    to_download: list[dict] = []
    for idx_fallback, e in enumerate(entries, start=1):
        if is_entry_unavailable(e):
            unavailable += 1
            preview_tags.append("[skip]")
            continue
        if is_entry_known(e, info, known_pairs, known_ids):
            have += 1
            preview_tags.append("[have]")
            continue
        preview_tags.append("[new] ")
        vid_id = str(e.get("id", ""))
        ext_key = entry_extractor_key(e, info)
        dedup_key = (ext_key, vid_id)
        if vid_id and dedup_key in seen_keys:
            continue
        if vid_id:
            seen_keys.add(dedup_key)
        p_idx = e.get("playlist_index")
        idx = int(p_idx) if p_idx is not None else idx_fallback
        w_url = e.get("webpage_url") or e.get("url") or ""
        w_str = str(w_url)
        w_low8 = w_str[:8].lower()
        item_url = w_str if (w_low8.startswith("http://") or w_low8.startswith("https://")) else ""
        to_download.append({"index": idx, "id": vid_id, "title": e.get("title", ""), "url": item_url})

    new_count = len(entries) - have - unavailable

    print()
    kind_label = "Playlist" if is_playlist else "Video"
    print(f"\033[36m{kind_label}: {info.get('title', '')}\033[0m")
    shown = min(10, len(entries))
    for e, tag in zip(entries[:shown], preview_tags[:shown]):
        print(f"  {tag} {e.get('title', '')}  ({format_duration(e.get('duration'))})")
    if len(entries) > shown:
        print(f"  ... and {len(entries) - shown} more")

    q = f"mp3 {kbps}k" if fmt == "mp3" else (f"mp4 up to {height}p" if height > 0 else "mp4 best")
    jobs_note = f" | parallel: {jobs}" if is_playlist and new_count > 1 and jobs > 1 else ""
    unavail_note = f", {unavailable} unavailable" if unavailable else ""
    print(f"\n{new_count} new, {have} already downloaded{unavail_note} | {q} | metadata: {'yes' if metadata else 'no'}{jobs_note}")
    print(f"Saving to: {type_dir}\n")

    if IS_TERMUX and os.path.realpath(type_dir).startswith("/data/data/com.termux/"):
        print("\033[33mWarning: Shared storage not linked; saving inside Termux private folder (apps won't scan it).\033[0m")
        print("\033[33mRun 'termux-setup-storage' in Termux and grant permission to save to Android Music/Movies.\033[0m\n")

    if new_count == 0:
        print("Nothing to download.")
        return 0
    if not confirm_action(f"Download {new_count} item(s)?", yes_flag):
        print("Aborted.")
        return 0

    type_dir.mkdir(parents=True, exist_ok=True)
    temp_dir = Path(tempfile.mkdtemp(prefix=".mediadl-tmp-", dir=type_dir))
    pl_dir = get_safe_dir_name(str(info.get("title", ""))) if is_playlist else ""
    try:
        if is_playlist and new_count > 1 and jobs > 1:
            res = invoke_ytdlp_parallel(
                to_download, pl_dir, url, fmt, type_dir, archive, height, kbps, metadata, jobs,
                temp_dir=temp_dir, no_archive=no_archive, cookies=cookies, cookies_from_browser=cookies_from_browser,
            )
        else:
            seq_stem = f"{pl_dir}/%(playlist_index)03d - %(title)s [%(id)s]" if is_playlist else ""
            yt_args = new_download_args(
                fmt, is_playlist, type_dir, archive, height, kbps, metadata, is_single, item_range, seq_stem,
                no_archive=no_archive, temp_dir=temp_dir, cookies=cookies, cookies_from_browser=cookies_from_browser,
            )
            res = invoke_ytdlp_sequential(yt_args, url)

        clear_line()
        if res["cancelled"]:
            deleted = cleanup_temp_dir(temp_dir)
            print(f"\033[33mCancelled. {res['done']} completed. Deleted {deleted} partial file(s).\033[0m")
            return 130
    finally:
        cleanup_temp_dir(temp_dir)

    scan_termux_media(res["completed"])

    print(f"Done: {res['done']} downloaded, {have} skipped (already downloaded), {len(res['errors'])} failed.")
    return 1 if res["errors"] else 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Media downloader (yt-dlp + ffmpeg)")
    parser.add_argument("--url", "-u", default="")
    parser.add_argument("--format", "-f", choices=["mp3", "mp4"], default="")
    parser.add_argument("--metadata", "-m", action="store_true")
    parser.add_argument("--single", "-s", action="store_true")
    parser.add_argument("--range", "-r", default="")
    parser.add_argument("--max-height", type=int, default=-1)
    parser.add_argument("--bitrate", type=int, default=-1)
    parser.add_argument("--out-dir", "-o", default="")
    parser.add_argument("--jobs", "-j", type=int, default=-1)
    parser.add_argument("--no-archive", action="store_true")
    parser.add_argument("--cookies", default="")
    parser.add_argument("--cookies-from-browser", default="")
    parser.add_argument("--yes", "-y", action="store_true")
    parser.add_argument("--update", "-U", action="store_true")
    args = parser.parse_args()

    try:
        if args.update:
            return update_ytdlp()

        cfg = load_config()
        assert_tools()
    except Exception as exc:
        if args.yes or not sys.stdin.isatty():
            raise
        print(f"\033[31m{exc}\033[0m")
        try:
            input("Press Enter to exit...")
        except EOFError:
            pass
        return 1

    height = args.max_height if args.max_height >= 0 else parse_int_setting(cfg.get("maxHeight"), 1080)
    kbps = args.bitrate if args.bitrate >= 0 else parse_int_setting(cfg.get("mp3Bitrate"), 192)
    cfg_jobs = parse_int_setting(cfg.get("jobs"), 3)
    jobs = max(1, min(8, args.jobs if args.jobs > 0 else cfg_jobs))
    cookies = args.cookies or str(cfg.get("cookies", "") or "")
    cookies_browser = args.cookies_from_browser or str(cfg.get("cookiesFromBrowser", "") or "")

    session_url = args.url
    session_fmt = args.format
    session_range = args.range
    session_single = args.single
    last_format = [session_fmt or "mp4"]
    exit_code = 0

    while True:
        try:
            exit_code = run_session(
                cfg,
                session_url,
                session_fmt,
                session_range,
                session_single,
                args.metadata,
                height,
                kbps,
                args.out_dir,
                jobs,
                args.yes,
                last_format,
                no_archive=args.no_archive,
                cookies=cookies,
                cookies_from_browser=cookies_browser,
            )
        except (EOFError, KeyboardInterrupt):
            print()
            break
        except Exception as exc:
            if args.yes or not sys.stdin.isatty():
                raise
            print(f"\033[31m{exc}\033[0m")
            exit_code = 1
        finally:
            session_url = ""
            session_fmt = ""
            session_range = ""
            session_single = False

        if not confirm_continue(args.yes):
            break

    return exit_code


if __name__ == "__main__":
    sys.exit(main())
