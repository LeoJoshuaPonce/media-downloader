#!/usr/bin/env bash
# Run once after cloning on Android (Termux):
#   bash ./install-termux.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DL_SCRIPT="$SCRIPT_DIR/dl.py"

if [ ! -f "$DL_SCRIPT" ]; then
    echo "Error: dl.py not found next to install-termux.sh." >&2
    exit 1
fi

if [ ! -d "$HOME/storage" ]; then
    echo "Granting Termux storage access (accept the Android prompt if shown)..."
    termux-setup-storage || true
fi

echo "Installing dependencies (python, ffmpeg, yt-dlp)..."
pkg update -y
for pkg_name in python ffmpeg; do
    if ! command -v "$pkg_name" >/dev/null 2>&1; then
        pkg install -y "$pkg_name"
    fi
done

if ! command -v yt-dlp >/dev/null 2>&1; then
    python3 -m pip install --upgrade yt-dlp
fi

SHORTCUT_DIR="$HOME/.shortcuts"
SHORTCUT_FILE="$SHORTCUT_DIR/Media Downloader"
mkdir -p "$SHORTCUT_DIR"

cat > "$SHORTCUT_FILE" <<EOF
#!/usr/bin/env bash
cd "$SCRIPT_DIR" || exit 1
exec python3 "$DL_SCRIPT"
EOF
chmod +x "$SHORTCUT_FILE"

echo ""
echo "Shortcut created: $SHORTCUT_FILE"
echo "Next: install Termux:Widget (same source as Termux), then add the"
echo "1x1 Termux:Widget shortcut to your home screen and pick 'Media Downloader'."
