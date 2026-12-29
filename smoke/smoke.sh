#!/bin/bash
# Prueba de humo en la distro obs-test (WSL, Ubuntu 26.04, OBS 33.0.2 en /usr/local).
# Uso: smoke.sh <paquete.deb> <nombre del plugin> <carpeta de salida> <kind> [<kind> ...]
# Instala el .deb, abre OBS en una pantalla virtual (Xvfb :99) con una copia de la
# configuración y el websocket en 4477, corre smoke.py y cierra OBS revisando que no
# se trabe y que no deje fugas de memoria.
set -uo pipefail
DEB=$1; NAME=$2; OUT=$3; shift 3
HERE=$(cd "$(dirname "$0")" && pwd)
PORT=4477
SMOKE_HOME=/root/smoke-home
fails=0
gate() { printf '%-6s %s\n' "$1" "$2"; [ "$1" = FALLA ] && fails=$((fails + 1)); }

# 1. instalar el paquete y enlazarlo al OBS de /usr/local (ver /root/link.sh)
export DEBIAN_FRONTEND=noninteractive
# desde OBS 33 los plugins van en obs-modules/plugins; obs-plugins es la carpeta "legado"
LIB=lib/x86_64-linux-gnu; SHARE=share/obs
mkdir -p /usr/local/{$LIB,$SHARE}/{obs-modules/plugins,obs-plugins}
rm -rf /usr/local/{$LIB,$SHARE}/{obs-modules/plugins,obs-plugins}/"$NAME" /usr/local/$LIB/{obs-modules/plugins,obs-plugins}/"$NAME.so"
if [[ "$DEB" == *.tar.xz ]]; then
	# el CI de algunos forks empaqueta un .tar.xz con la estructura de /usr: va directo a /usr/local
	if tar -xJf "$DEB" -C /usr/local >/tmp/smoke-apt.txt 2>&1; then gate OK "instalar $(basename "$DEB")"
	else gate FALLA "instalar $(basename "$DEB"): $(tail -1 /tmp/smoke-apt.txt)"; exit 1; fi
else
	# las actualizaciones automáticas de Ubuntu pueden tener dpkg tomado: esperar hasta 10 min
	if apt-get -o DPkg::Lock::Timeout=600 install -y -qq --reinstall "$DEB" >/tmp/smoke-apt.txt 2>&1; then
		gate OK "instalar $(basename "$DEB")"
	else
		gate FALLA "instalar $(basename "$DEB"): $(tail -1 /tmp/smoke-apt.txt)"; exit 1
	fi
	for d in obs-modules/plugins obs-plugins; do
		[ -e "/usr/$LIB/$d/$NAME.so" ] || continue
		ln -sfn "/usr/$LIB/$d/$NAME.so" "/usr/local/$LIB/$d/$NAME.so"
		ln -sfn "/usr/$SHARE/$d/$NAME" "/usr/local/$SHARE/$d/$NAME"
		# librerías que el plugin trae junto a él (ONNX Runtime de schnusky-depth-engine)
		[ -d "/usr/$LIB/$d/$NAME" ] && ln -sfn "/usr/$LIB/$d/$NAME" "/usr/local/$LIB/$d/$NAME"
	done
fi
if [ -e "/usr/local/$LIB/obs-modules/plugins/$NAME.so" ]; then gate OK "carpeta de OBS 33 (obs-modules/plugins)"
else gate AVISO "instalado en obs-plugins: OBS 33 lo marca como legado"; fi

# 2. OBS limpio: copia de la configuración de obs-test, websocket sin contraseña en 4477
pkill -TERM -x obs; for i in $(seq 1 20); do pgrep -x obs >/dev/null || break; sleep 0.5; done; pkill -KILL -x obs 2>/dev/null
rm -rf "$SMOKE_HOME"; mkdir -p "$SMOKE_HOME/.config"
cp -r /root/.config/obs-studio "$SMOKE_HOME/.config/"
rm -rf "$SMOKE_HOME/.config/obs-studio/logs" "$SMOKE_HOME/.config/obs-studio/.sentinel"
# el aviso "Closing Dockable Window" es un diálogo modal que a veces sale al cerrar y
# deja a OBS esperando: se marca como ya visto (user.ini en OBS 31+, global.ini antes)
for ini in user.ini global.ini; do
	f="$SMOKE_HOME/.config/obs-studio/$ini"; [ -f "$f" ] || continue
	sed -i '/^WarnedAboutClosingDocks=/d; s/^FirstRun=true$/FirstRun=false/' "$f"
	if grep -q '^\[General\]' "$f"; then sed -i 's/^\[General\]$/[General]\nWarnedAboutClosingDocks=true/' "$f"
	else printf '[General]\nWarnedAboutClosingDocks=true\n' >> "$f"; fi
done
mkdir -p "$SMOKE_HOME/.config/obs-studio/plugin_config/obs-websocket"
cat > "$SMOKE_HOME/.config/obs-studio/plugin_config/obs-websocket/config.json" <<EOF
{"alerts_enabled": false, "auth_required": false, "first_load": false, "server_enabled": true, "server_password": "", "server_port": $PORT}
EOF

pgrep -x Xvfb >/dev/null || (Xvfb :99 -screen 0 1920x1080x24 >/dev/null 2>&1 &)
sleep 1
export HOME=$SMOKE_HOME DISPLAY=:99 QT_QPA_PLATFORM=xcb LD_LIBRARY_PATH=/usr/local/lib/x86_64-linux-gnu
(cd /usr/local/bin && exec obs --disable-shutdown-check --disable-missing-files-check --disable-updater >/dev/null 2>&1) &
OBS_PID=$!

# 3. revisiones por websocket
python3 "$HERE/smoke.py" $PORT "$HERE/smoke.png" "$OUT" "$@"
[ $? -eq 0 ] || fails=$((fails + 1))

# 4. cerrar: OBS debe salir solo (Live Glass se trababa al cerrar)
kill -TERM $OBS_PID 2>/dev/null
dock_warn=0
for i in $(seq 1 40); do
	kill -0 $OBS_PID 2>/dev/null || break
	# el aviso "Closing Dockable Window" es de OBS, no del plugin: se acepta con Enter
	if [ $dock_warn = 0 ] && [ $i -ge 6 ]; then
		w=$(xdotool search --onlyvisible --name '^Closing Dockable Window$' 2>/dev/null | head -1)
		if [ -n "$w" ]; then dock_warn=1; xdotool windowfocus --sync "$w" 2>/dev/null; sleep 0.2; xdotool key Return 2>/dev/null; fi
	fi
	sleep 0.5
done
[ $dock_warn = 1 ] && gate AVISO "cerrar OBS: OBS mostró su aviso 'Closing Dockable Window' y se aceptó con Enter"
if kill -0 $OBS_PID 2>/dev/null; then
	# evidencia: qué ventanas hay (un diálogo modal detiene el cierre) y una captura
	wins=$(xwininfo -root -tree 2>/dev/null | grep -oE '0x[0-9a-f]+ "[^"]+"' | while read -r id name; do
		xwininfo -id "$id" 2>/dev/null | grep -q IsViewable && echo "$name"; done | grep -vE '^"(obs|OBS)"$' | sort -u | tr '\n' ' ')
	xwd -root -display :99 2>/dev/null | convert xwd:- "$OUT/cierre-trabado.png" 2>/dev/null
	gdb -p $OBS_PID -batch -ex "thread apply all bt 12" > "$OUT/cierre-hilos.txt" 2>&1
	gate FALLA "cerrar OBS: seguía abierto 20 s después de pedirle salir; ventanas: ${wins:-ninguna}"; kill -KILL $OBS_PID
else
	gate OK "cerrar OBS"
fi

# 5. log: el módulo cargó y no hay fugas
LOG=$(ls -t "$SMOKE_HOME/.config/obs-studio/logs/"*.txt 2>/dev/null | head -1)
cp "$LOG" "$OUT/obs-log.txt" 2>/dev/null
if grep -q "Failed to load module.*$NAME\|$NAME.*failed to load" "$LOG"; then
	gate FALLA "módulo $NAME: $(grep -m1 "$NAME" "$LOG")"
elif grep -qE "^\S+:\s+$NAME\.so$|^\S+:\s+'?$NAME'?$" "$LOG" || grep -q "$NAME" "$LOG"; then
	gate OK "módulo $NAME cargado"
else
	gate FALLA "módulo $NAME no aparece en el log"
fi
leaks=$(grep -oE 'Number of memory leaks: [0-9]+' "$LOG" | grep -oE '[0-9]+$' | tail -1)
# OBS 33 en esta distro deja 1 fuga aun sin plugins propios (medido 2026-12-08 sin
# ningún plugin de hjmeneses); la base se guarda en /root/smoke-baseline-leaks y se
# puede borrar para volver a medirla con smoke-baseline.sh
base=$(cat /root/smoke-baseline-leaks 2>/dev/null || echo 0)
if [ -z "$leaks" ]; then gate AVISO "fugas: el log no tiene el conteo (¿no cerró bien?)"
elif [ "$leaks" -le "$base" ]; then gate OK "fugas de memoria: $leaks (OBS solo deja $base)"
else gate FALLA "fugas de memoria: $leaks, OBS solo deja $base: el plugin agrega $((leaks - base))"; fi
exit $((fails > 0))
