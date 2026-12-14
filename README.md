# Schnusky Plugin Tools

[Español](#español) · [English](#english)

---

## Español

Herramientas con las que se prueban los plugins de OBS de [hjmeneses](https://github.com/hjmeneses): revisan shaders sin abrir OBS, bloquean un `git push` que rompería el CI y hacen una prueba de humo del paquete de Linux en un OBS real. Cada plugin tiene un `TESTING.md` que dice qué se revisa en él.

Requisitos: Windows con PowerShell 7, [GitHub CLI](https://cli.github.com/) con sesión iniciada (para bajar los paquetes del CI) y, para la prueba de Linux, WSL.

### El protocolo

| Paso | Cuándo | Herramienta |
|---|---|---|
| 1. Shaders | mientras desarrollas | `check-shader.ps1`, `check-obs.ps1` |
| 2. Gates | en cada `git push` (hook) | `plugin-gates.ps1` |
| 3. CI | en GitHub, cada push | workflows del repo (Windows, macOS, Ubuntu) |
| 4. Prueba de humo en Linux | cuando el CI termina | `plugin-smoke-wsl.ps1` |
| 5. Prueba visual | antes de una versión | OBS portátil aparte, nunca el de uso diario |

### `check-shader.ps1`: compilar shaders sin OBS

```powershell
check-shader.ps1 efecto.shader                # un archivo
check-shader.ps1 C:\src\mi-plugin             # todos los .shader/.effect de la carpeta
check-shader.ps1 -GL efecto.shader            # solo OpenGL (-D3D: solo Direct3D)
check-shader.ps1 -Raw efecto.effect           # efecto completo ("Override entire effect")
check-shader.ps1 -Dump C:\tmp\out x.shader    # guarda el HLSL/GLSL que genera OBS
```

`obs-shadercheck.exe` hace lo mismo que OBS al cargar el filtro:

1. Envuelve el archivo en la plantilla de obs-shaderfilter 2.6.1 (en OpenGL agrega `#define OPENGL 1` y quita `[loop]`).
2. Lo pasa por el parser de efectos de libobs (`effect-parser.c`).
3. Direct3D: los mismos reemplazos de libobs-d3d11 y `D3DCompile` (`vs_4_0`/`ps_4_0`). OpenGL: el convertidor HLSL→GLSL de libobs-opengl (`gl-shaderparser.c`) y luego [glslang](https://github.com/KhronosGroup/glslang).

Cada error dice la línea de tu archivo; código de salida 0 = todo compila. glslang es tan estricto como macOS y Mesa, así que es el que decide: el driver de NVIDIA acepta GLSL que esos rechazan.

![check-shader.ps1 sobre dos shaders: grayscale.shader compila en D3D y GL; split.shader usa vec4, que GL acepta pero Direct3D rechaza con el error X3004 en la línea 10, y el código de salida es 1](images/check-shader.png)

### `check-obs.ps1`: contra el libobs instalado

`dummyobs` arranca el libobs del OBS instalado con su módulo gráfico real, sin interfaz y sin tocar su configuración. Carga los `.shader` con el obs-shaderfilter instalado y los `.effect` con `gs_effect_create_from_file`.

```powershell
check-obs.ps1 C:\src\mi-plugin        # OpenGL y Direct3D
check-obs.ps1 -GL efecto.shader       # solo OpenGL
```

### `plugin-gates.ps1`: lo que el CI rechazaría

```powershell
plugin-gates.ps1 C:\src\mi-plugin [-SkipShaders]
```

Código de salida 1 si algo falla. Para correrlo en cada push, en `.git/hooks/pre-push` del plugin:

```sh
#!/bin/sh
exec pwsh -NoProfile -File C:/ruta/a/plugin-gates.ps1 "$(git rev-parse --show-toplevel)"
```

- **Nivel 1, CI y empaquetado** (para repos de [obs-plugintemplate](https://github.com/obsproject/obs-plugintemplate)):
  - el Ubuntu del `os: [...]` del build coincide con el que empaqueta `push.yaml` (si no, el release sale sin `.deb`);
  - macOS en `macos-26`;
  - `AUTOMOC_COMPILER_PREDEFINES OFF` si el plugin activa AUTOMOC con Qt encendido (Xcode 26);
  - los scripts de `.github/scripts` y `.run-format.zsh` con modo 100755, y `build-aux/run-*` como symlinks (si no, exit 126);
  - correo en `buildspec.json` (CPackDeb lo exige);
  - versión `X.Y.Z`, tags dentro de la historia de HEAD y, si HEAD tiene tag, igual a la versión;
  - las imágenes del README están en git;
  - aviso si `.deps` se configuró desde otra carpeta.
- **Nivel 2, shaders:** cada `.shader`/`.effect` del repo compila en D3D y OpenGL, sin casts estilo C, nombres reservados de GLSL (`sample`, `input`, `output`…), `Sample()` en bucles de vueltas por píxel (lo rechaza el compilador de D3D; el gate dice si usar `SampleLevel` o `SampleGrad`) ni `.effect` sin `technique`.
- **Nivel 3, reglas del repo**, en `.gates.json`:

```json
{
  "forbid": [
    { "pattern": "gs_image_file_t\\b", "paths": ["src"], "why": "OBS 33 lo quitó: usar gs_image_file_ex_*" }
  ],
  "smoke": ["filter:mi_filtro", "input:mi_fuente"]
}
```

`forbid` falla si la expresión aparece fuera de un comentario `//`. `smoke` es opcional: fija qué revisa la prueba de humo (si no, se saca del código).

### En el CI de GitHub

`.github/workflows/gates.yaml` corre `plugin-gates.ps1` en GitHub Actions, también en los pull requests, sin depender de esta máquina. Se agrega como un job en `push.yaml` y `pr-pull.yaml` del plugin:

```yaml
  gates:
    name: Gates 🚦
    uses: hjmeneses/schnusky-plugin-tools/.github/workflows/gates.yaml@main
```

Corre en Windows (el compilador de Direct3D viene con el sistema) y baja el verificador de shaders del release `shadercheck-1`: `obs-shadercheck.exe` con el libobs 31 y las DLL de FFmpeg con que se compiló, más glslang 16. Son binarios de proyectos libres; el `NOTICE.txt` del paquete dice de dónde sale el código de cada uno. La prueba de humo en Linux (`plugin-smoke-wsl.ps1`) sigue siendo local.
### `plugin-smoke-wsl.ps1`: prueba de humo en Linux

```powershell
plugin-smoke-wsl.ps1 C:\src\mi-plugin [-Distro obs-test] [-Out carpeta]
```

1. Baja de GitHub Actions el `.deb` (o `.tar.xz`) que el CI compiló **para el commit actual**.
2. Lo instala en una distro de WSL dedicada con OBS 33 y abre OBS en una pantalla virtual (Xvfb), con una copia de la configuración y el websocket en el puerto 4477.
3. Por cada filtro o fuente del plugin: está registrado, se crea y dibuja (guarda una captura).
4. OBS cierra solo en menos de 20 s, y las fugas de memoria no pasan de las que deja OBS sin plugins propios (`smoke/smoke-baseline.sh` mide esa base).

La distro necesita OBS 33 en `/usr/local`, `xvfb`, `xdotool`, `x11-utils`, `imagemagick`, `gdb` y `python3-websocket`. Si OBS se traba al cerrar, la prueba guarda la captura de pantalla, la lista de ventanas y la pila de cada hilo.

### Compilar

```powershell
cmake -S obs-shadercheck -B obs-shadercheck\build -A x64 -DOBS_SRC=<obs-studio> -DOBS_LIB=<obs.lib>
cmake --build obs-shadercheck\build --config Release
cmake -S dummyobs -B dummyobs\build -A x64 -DOBS_SRC=<obs-studio 33>
cmake --build dummyobs\build --config Release
```

`<obs-studio>` puede ser el que ya compila la plantilla de plugins en `.deps`. `check-shader.ps1` busca en `bin\` el `obs-shadercheck.exe`, las DLL de libobs y glslang 16; las DLL de FFmpeg se toman del OBS instalado. Los binarios no están en el repo.

### Límites

- macOS no tiene prueba en ejecución: solo compila en el CI.
- Las pruebas revisan que compile, cargue, dibuje y cierre; no si se ve bien.

### Uso de IA

Estas herramientas se escribieron con ayuda de Claude (Anthropic), con revisión y pruebas del autor.

---

## English

The tools used to test [hjmeneses](https://github.com/hjmeneses)'s OBS plugins: they check shaders without opening OBS, block a `git push` that would break CI, and smoke-test the Linux package in a real OBS. Each plugin has a `TESTING.md` saying what is checked for it.

Requirements: Windows with PowerShell 7, [GitHub CLI](https://cli.github.com/) signed in (to download CI packages) and, for the Linux test, WSL.

### The protocol

| Step | When | Tool |
|---|---|---|
| 1. Shaders | while developing | `check-shader.ps1`, `check-obs.ps1` |
| 2. Gates | on every `git push` (hook) | `plugin-gates.ps1` |
| 3. CI | on GitHub, every push | the repo's workflows (Windows, macOS, Ubuntu) |
| 4. Linux smoke test | once CI finishes | `plugin-smoke-wsl.ps1` |
| 5. Visual test | before a release | a separate portable OBS, never the everyday one |

### `check-shader.ps1`: compile shaders without OBS

```powershell
check-shader.ps1 effect.shader                # one file
check-shader.ps1 C:\src\my-plugin             # every .shader/.effect in the folder
check-shader.ps1 -GL effect.shader            # OpenGL only (-D3D: Direct3D only)
check-shader.ps1 -Raw effect.effect           # full effect ("Override entire effect")
check-shader.ps1 -Dump C:\tmp\out x.shader    # save the HLSL/GLSL OBS generates
```

`obs-shadercheck.exe` does what OBS does when it loads the filter:

1. Wraps the file in obs-shaderfilter 2.6.1's template (for OpenGL it adds `#define OPENGL 1` and drops `[loop]`).
2. Runs libobs' effect parser (`effect-parser.c`).
3. Direct3D: libobs-d3d11's token replacements and `D3DCompile` (`vs_4_0`/`ps_4_0`). OpenGL: libobs-opengl's HLSL→GLSL converter (`gl-shaderparser.c`), then [glslang](https://github.com/KhronosGroup/glslang).

Every error points at the line in your file; exit code 0 means everything compiles. glslang is as strict as macOS and Mesa, so it has the final say: NVIDIA's driver accepts GLSL those reject.

![check-shader.ps1 on two shaders: grayscale.shader compiles for D3D and GL; split.shader uses vec4, which GL accepts but Direct3D rejects with error X3004 on line 10, and the exit code is 1](images/check-shader.png)

### `check-obs.ps1`: against the installed libobs

`dummyobs` starts the installed OBS's libobs with its real graphics module, with no UI and without touching its settings. It loads `.shader` files through the installed obs-shaderfilter and `.effect` files with `gs_effect_create_from_file`.

```powershell
check-obs.ps1 C:\src\my-plugin        # OpenGL and Direct3D
check-obs.ps1 -GL effect.shader       # OpenGL only
```

### `plugin-gates.ps1`: what CI would reject

```powershell
plugin-gates.ps1 C:\src\my-plugin [-SkipShaders]
```

Exit code 1 if anything fails. To run it on every push, in the plugin's `.git/hooks/pre-push`:

```sh
#!/bin/sh
exec pwsh -NoProfile -File C:/path/to/plugin-gates.ps1 "$(git rev-parse --show-toplevel)"
```

- **Level 1, CI and packaging** (for [obs-plugintemplate](https://github.com/obsproject/obs-plugintemplate) repos):
  - the Ubuntu in the build's `os: [...]` matches the one `push.yaml` packages (otherwise the release has no `.deb`);
  - macOS on `macos-26`;
  - `AUTOMOC_COMPILER_PREDEFINES OFF` when the plugin turns AUTOMOC on with Qt enabled (Xcode 26);
  - `.github/scripts` and `.run-format.zsh` with mode 100755, and `build-aux/run-*` as symlinks (otherwise exit 126);
  - an email in `buildspec.json` (CPackDeb requires it);
  - an `X.Y.Z` version, tags inside HEAD's history and, if HEAD is tagged, matching the version;
  - README images tracked in git;
  - a warning if `.deps` was configured from another folder.
- **Level 2, shaders:** every `.shader`/`.effect` in the repo compiles for D3D and OpenGL, with no C-style casts, reserved GLSL names (`sample`, `input`, `output`…), `Sample()` in loops whose iteration count varies per pixel (the D3D compiler rejects it; the gate says whether to use `SampleLevel` or `SampleGrad`) or `.effect` without a `technique`.
- **Level 3, repo rules**, in `.gates.json`:

```json
{
  "forbid": [
    { "pattern": "gs_image_file_t\\b", "paths": ["src"], "why": "OBS 33 removed it: use gs_image_file_ex_*" }
  ],
  "smoke": ["filter:my_filter", "input:my_source"]
}
```

`forbid` fails if the expression appears outside a `//` comment. `smoke` is optional: it pins what the smoke test checks (otherwise it is read from the code).

### In GitHub CI

`.github/workflows/gates.yaml` runs `plugin-gates.ps1` on GitHub Actions, pull requests included, without depending on this machine. Add it as a job in the plugin's `push.yaml` and `pr-pull.yaml`:

```yaml
  gates:
    name: Gates 🚦
    uses: hjmeneses/schnusky-plugin-tools/.github/workflows/gates.yaml@main
```

It runs on Windows (the Direct3D compiler ships with the OS) and downloads the shader checker from the `shadercheck-1` release: `obs-shadercheck.exe` with the libobs 31 and FFmpeg DLLs it was built against, plus glslang 16. They are binaries of free projects; the package's `NOTICE.txt` says where each one's source comes from. The Linux smoke test (`plugin-smoke-wsl.ps1`) is still local.
### `plugin-smoke-wsl.ps1`: Linux smoke test

```powershell
plugin-smoke-wsl.ps1 C:\src\my-plugin [-Distro obs-test] [-Out folder]
```

1. Downloads from GitHub Actions the `.deb` (or `.tar.xz`) CI built **for the current commit**.
2. Installs it in a dedicated WSL distro with OBS 33 and starts OBS on a virtual display (Xvfb), with a copy of the settings and the websocket on port 4477.
3. For every filter or source in the plugin: it is registered, can be created and draws (a screenshot is saved).
4. OBS quits on its own within 20 s, and memory leaks do not exceed those of OBS without the author's plugins (`smoke/smoke-baseline.sh` measures that baseline).

The distro needs OBS 33 in `/usr/local`, `xvfb`, `xdotool`, `x11-utils`, `imagemagick`, `gdb` and `python3-websocket`. If OBS hangs on exit, the test saves a screenshot, the window list and every thread's stack.

### Building

```powershell
cmake -S obs-shadercheck -B obs-shadercheck\build -A x64 -DOBS_SRC=<obs-studio> -DOBS_LIB=<obs.lib>
cmake --build obs-shadercheck\build --config Release
cmake -S dummyobs -B dummyobs\build -A x64 -DOBS_SRC=<obs-studio 33>
cmake --build dummyobs\build --config Release
```

`<obs-studio>` can be the one the plugin template already builds in `.deps`. `check-shader.ps1` looks in `bin\` for `obs-shadercheck.exe`, the libobs DLLs and glslang 16; FFmpeg DLLs come from the installed OBS. Binaries are not in the repo.

### Limits

- macOS has no runtime test: it only builds in CI.
- The tests check that a plugin compiles, loads, draws and quits; not whether it looks right.

### AI use

These tools were written with help from Claude (Anthropic), reviewed and tested by the author.

## License / Licencia

GPL-2.0-or-later, like OBS Studio. `obs-shadercheck/src/gl-shaderparser.c` comes from libobs-opengl and `template.h` from obs-shaderfilter.
