#!/usr/bin/env python3
"""Prueba de humo de un plugin dentro del OBS de obs-test (WSL), por obs-websocket.

Uso: smoke.py <puerto> <imagen.png> <carpeta de salida> <kind> [<kind> ...]
Cada kind lleva prefijo: filter:<id>, input:<id> o transition:<id>.
Imprime una línea por revisión: OK / FALLA / AVISO <nombre>: <detalle>.
"""
import base64
import json
import sys
import time

import websocket

port, image, outdir, kinds = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
fails = 0


def gate(state, name, detail=""):
    global fails
    if state == "FALLA":
        fails += 1
    print(f"{state:<6} {name}{': ' + detail if detail else ''}", flush=True)


ws = None
for _ in range(90):
    try:
        ws = websocket.create_connection(f"ws://127.0.0.1:{port}", subprotocols=["obswebsocket.json"], timeout=30)
        break
    except Exception:
        time.sleep(1)
if not ws:
    gate("FALLA", "websocket", f"OBS no respondió en el puerto {port} en 90 s")
    sys.exit(1)

json.loads(ws.recv())  # Hello
ws.send(json.dumps({"op": 1, "d": {"rpcVersion": 1, "eventSubscriptions": 0}}))
json.loads(ws.recv())  # Identified
rid = 0


def req(kind, data=None):
    global rid
    rid += 1
    ws.send(json.dumps({"op": 6, "d": {"requestType": kind, "requestId": str(rid), "requestData": data or {}}}))
    while True:
        m = json.loads(ws.recv())
        if m.get("op") == 7 and m["d"]["requestId"] == str(rid):
            st = m["d"]["requestStatus"]
            return st["result"], m["d"].get("responseData") or {}, st.get("comment", "")


time.sleep(5)  # que termine de cargar la colección de escenas
ok, v, _ = req("GetVersion")
gate("OK", "OBS", f"{v.get('obsVersion')} / {v.get('platformDescription')}")

_, il, _ = req("GetInputKindList", {"unversioned": False})
_, fl, _ = req("GetSourceFilterKindList")
_, tl, _ = req("GetTransitionKindList")
known = {"input": set(il.get("inputKinds", [])), "filter": set(fl.get("sourceFilterKinds", [])),
         "transition": set(tl.get("transitionKinds", []))}


def stats(path_png_b64):
    raw = base64.b64decode(path_png_b64.split(",", 1)[1])
    return raw


req("CreateScene", {"sceneName": "zz-smoke"})
req("SetCurrentProgramScene", {"sceneName": "zz-smoke"})
req("CreateInput", {"sceneName": "zz-smoke", "inputName": "zz-smoke-img", "inputKind": "image_source",
                    "inputSettings": {"file": image}})
time.sleep(1)

for k in kinds:
    typ, kid = k.split(":", 1)
    # los kinds pueden venir versionados (x_v2); se acepta el nombre con o sin versión
    match = [x for x in known.get(typ, set()) if x == kid or x.rsplit("_v", 1)[0] == kid]
    if not match:
        gate("FALLA", f"{typ} {kid}", "OBS no lo registró (¿el plugin no cargó?)")
        continue
    kid = match[0]
    gate("OK", f"{typ} {kid}", "registrado")
    if typ == "filter":
        ok, _, c = req("CreateSourceFilter", {"sourceName": "zz-smoke-img", "filterName": f"zz-{kid}",
                                              "filterKind": kid, "filterSettings": {}})
        target = "zz-smoke"
    elif typ == "input":
        ok, _, c = req("CreateInput", {"sceneName": "zz-smoke", "inputName": f"zz-{kid}", "inputKind": kid,
                                       "inputSettings": {}})
        target = "zz-smoke"
    else:
        continue
    if not ok:
        gate("FALLA", f"crear {kid}", c)
        continue
    time.sleep(3)
    ok, shot, c = req("GetSourceScreenshot", {"sourceName": target, "imageFormat": "png", "imageWidth": 640})
    if not ok:
        gate("FALLA", f"dibujar {kid}", c)
    else:
        raw = stats(shot["imageData"])
        with open(f"{outdir}/{kid}.png", "wb") as fh:
            fh.write(raw)
        gate("OK", f"dibujar {kid}", f"captura de {len(raw)} bytes en {kid}.png")
    if typ == "filter":
        req("RemoveSourceFilter", {"sourceName": "zz-smoke-img", "filterName": f"zz-{kid}"})
    else:
        req("RemoveInput", {"inputName": f"zz-{kid}"})

req("RemoveScene", {"sceneName": "zz-smoke"})
req("RemoveInput", {"inputName": "zz-smoke-img"})
ws.close()
sys.exit(1 if fails else 0)
