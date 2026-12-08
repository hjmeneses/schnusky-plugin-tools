#!/bin/bash
# Mide cuántas fugas deja el OBS de obs-test sin plugins de hjmeneses y lo guarda en
# /root/smoke-baseline-leaks (lo usa smoke.sh).
set -uo pipefail
D=/usr/local/lib/x86_64-linux-gnu/obs-plugins; OFF=/tmp/smoke-off; mkdir -p $OFF
own="k2i-voicebox light-trace live-glass markdown-fx psx-fire shader-dock squircle schnusky-fx schnusky-loupe jjanamorphic-lens svg-vector scene-explorer"
for p in $own; do [ -e $D/$p.so ] && mv $D/$p.so $OFF/; done
pkill -TERM -x obs; sleep 2
export HOME=/root/smoke-home DISPLAY=:99 QT_QPA_PLATFORM=xcb LD_LIBRARY_PATH=/usr/local/lib/x86_64-linux-gnu
[ -d $HOME/.config/obs-studio ] || { mkdir -p $HOME/.config; cp -r /root/.config/obs-studio $HOME/.config/; }
pgrep -x Xvfb >/dev/null || (Xvfb :99 -screen 0 1920x1080x24 >/dev/null 2>&1 &)
(cd /usr/local/bin && exec obs --disable-shutdown-check --disable-missing-files-check --disable-updater >/dev/null 2>&1) &
P=$!; sleep 20; kill -TERM $P; for i in $(seq 1 40); do kill -0 $P 2>/dev/null || break; sleep 0.5; done
mv $OFF/*.so $D/ 2>/dev/null
LOG=$(ls -t "$HOME"/.config/obs-studio/logs/*.txt | head -1)
n=$(grep -oE 'Number of memory leaks: [0-9]+' "$LOG" | grep -oE '[0-9]+$' | tail -1)
echo "${n:-0}" > /root/smoke-baseline-leaks; echo "base de fugas sin plugins propios: ${n:-?}"