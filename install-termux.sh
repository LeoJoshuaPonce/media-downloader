#!/usr/bin/env bash
# Run once after cloning on Android (Termux):
#   bash ./install-termux.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DL_SCRIPT="$SCRIPT_DIR/dl.ps1"

if [ ! -f "$DL_SCRIPT" ]; then
    echo "Error: dl.ps1 not found next to install-termux.sh." >&2
    exit 1
fi

if [ ! -d "$HOME/storage" ]; then
    echo "Granting Termux storage access (accept the Android prompt if shown)..."
    termux-setup-storage || true
fi

echo "Installing dependencies..."
pkg update -y
for tool in yt-dlp ffmpeg; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        pkg install -y "$tool"
    fi
done

if ! command -v pwsh >/dev/null 2>&1; then
    if ! pkg install -y powershell 2>/dev/null; then
        pkg install -y tur-repo
        pkg install -y powershell
    fi
fi

SHORTCUT_DIR="$HOME/.shortcuts"
SHORTCUT_FILE="$SHORTCUT_DIR/Media Downloader"
mkdir -p "$SHORTCUT_DIR"

cat > "$SHORTCUT_FILE" <<EOF
#!/usr/bin/env bash
cd "$SCRIPT_DIR" || exit 1
exec pwsh -NoLogo -File "$SCRIPT_DIR/dl.ps1"
EOF
chmod +x "$SHORTCUT_FILE"

echo ""
echo "Shortcut created: $SHORTCUT_FILE"
echo "Next: install Termux:Widget (same source as Termux), then add the"
echo "1x1 Termux:Widget shortcut to your home screen and pick 'Media Downloader'."
