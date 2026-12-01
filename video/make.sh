#!/bin/sh
# Records the scripted demo tour from the Touch Bar and renders the promo video.
#   video/make.sh [out.mp4]      (default: ~/Desktop/claude-touchbar.mp4; takes about 1.5 minutes)
# Needs a Touch Bar and ClaudeTouchBar installed. The bar shows the demo while it records.
set -e
cd "$(dirname "$0")/.."
OUT="${1:-$HOME/Desktop/claude-touchbar.mp4}"
FRAMES=$(mktemp -d)
mkdir -p build
swiftc -O video/render.swift -o build/render
pkill -x ClaudeTouchBar 2>/dev/null || true
sleep 0.5
python3 - "$FRAMES" <<'PY'
import subprocess, time, sys, os
d = sys.argv[1]
start = time.time() + 3.0
subprocess.run(["open", "-n", os.path.expanduser("~/Applications/ClaudeTouchBar.app"), "--args", "--demo-tour=%.3f" % start])
while time.time() < start - 0.3: time.sleep(0.05)
while time.time() < start + 34:
    t = time.time()
    subprocess.run(["screencapture", "-b", "-x", f"{d}/{t - start + 1:08.3f}.png"])
    time.sleep(max(0, 0.066 - (time.time() - t)))
PY
pkill -x ClaudeTouchBar 2>/dev/null || true
open "$HOME/Applications/ClaudeTouchBar.app"
build/render "$FRAMES" "$OUT"
rm -rf "$FRAMES"
