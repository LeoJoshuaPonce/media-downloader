# Media Downloader

A terminal-based media downloader (`yt-dlp` + `ffmpeg`) for **Windows 11** and **Android (Termux)** with playlist support, parallel downloads, and one-tap/one-click launcher shortcuts.

---

## Windows Setup

### 1. Clone and install
Open PowerShell and run:
```powershell
git clone https://github.com/LeoJoshuaPonce/media-downloader.git
cd media-downloader
powershell -ExecutionPolicy Bypass -File .\install.ps1
```
- `install.ps1` installs **PowerShell 7** (via `winget`) if missing and creates a **Media Downloader** shortcut on your Desktop.
- On the first run, `dl.ps1` automatically prompts to install `yt-dlp` and `ffmpeg` if they are not installed.

### 2. Run
Double-click **Media Downloader** on your Desktop, or run:
```powershell
pwsh ./dl.ps1
```

### 3. Update
```powershell
cd path\to\media-downloader
git pull
```

---

## Android Setup (Termux)

### 1. Install Termux & Termux:Widget
Install both **Termux** and **Termux:Widget** from the **same source** (**F-Droid** or **GitHub** — avoid the outdated Play Store version, and make sure both apps share the same signature).

### 2. Clone and install
Open Termux and run this one-line setup command:
```bash
pkg install -y git && git clone https://github.com/LeoJoshuaPonce/media-downloader.git && cd media-downloader && bash ./install-termux.sh
```
This will:
- Request Android storage access (`termux-setup-storage`)
- Install `python`, `ffmpeg`, and `yt-dlp` (via `pip`)
- Create the `~/.shortcuts/Media Downloader` launcher script (runs `dl.py`)

### 3. Add the Home Screen Shortcut
1. Long-press an empty area on your Android home screen → **Widgets**.
2. Find **Termux:Widget**, drag the **1×1 shortcut** widget onto your home screen, and select **Media Downloader**.
3. On Android 10+, grant Termux **"Display over other apps"** permission if prompted so the widget can open Termux.

### 4. Update
```bash
cd ~/media-downloader
git pull
```

---

## Where Files Are Saved

| Format | Windows | Android (Termux) |
| --- | --- | --- |
| Audio (`mp3`) | `Music` folder (`~/Music`) | `~/storage/music` (Music) |
| Video (`mp4`) | `Videos` folder (`~/Videos`) | `~/storage/movies` (Movies/Videos) |

Config and download archives are stored in `~/.mediadl/` (`config.json`, `archive-mp3.txt`, `archive-mp4.txt`).

---

## Usage & Controls

- **Interactive mode:** Launch the shortcut (or run `pwsh ./dl.ps1` on Windows / `python3 ./dl.py` on Android) and enter the URL and format (`mp3` or `mp4`). After each session, choose whether to continue downloading or exit.
- **Cancel mid-download:** Press `C` (or `Ctrl+C`) to stop the current download and automatically delete any partial files.
- **CLI examples:**
  ```powershell
  ./dl.ps1 -Url "https://youtu.be/XXXXXXXXXXX" -Format mp3
  ./dl.ps1 -Url "https://www.youtube.com/playlist?list=PL..." -Format mp4 -Metadata -Range 1-5 -Jobs 4
  ./dl.ps1 -Url "https://youtu.be/XXXXXXXXXXX" -Format mp4 -NoArchive -CookiesFromBrowser chrome
  ./dl.ps1 -Update
  ```
  (On Android/Linux/macOS, `python3 ./dl.py` supports the equivalent flags: `--url`, `--format`, `--metadata`, `--single`, `--range`, `--max-height`, `--bitrate`, `--out-dir`, `--jobs`, `--no-archive`, `--cookies`, `--cookies-from-browser`, `--yes`, and `--update`.)
