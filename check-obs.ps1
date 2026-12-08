<#
.SYNOPSIS
    Compila shaders y efectos con libobs de verdad (dummyobs), en OpenGL y Direct3D 11.

.DESCRIPTION
    Usa el obs.dll, libobs-opengl/libobs-d3d11 y obs-shaderfilter del OBS instalado, sin abrir
    la interfaz ni tocar su configuración. Cada shader lo compila el driver de la tarjeta de
    video, como dentro de OBS. Ojo: el driver de NVIDIA acepta GLSL que el estándar no permite
    (pow(vec3, float), conversiones (float)x); macOS y Mesa (Linux) son estrictos. Por eso
    check-shader.ps1 (glslang) sigue siendo el que decide; este confirma que OBS lo carga.

.EXAMPLE
    .\check-obs.ps1 C:\ruta\repo            # todos los .shader y data\effects\*.effect
    .\check-obs.ps1 -GL archivo.shader      # solo OpenGL (-D3D: solo Direct3D)
#>
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)] [string[]] $Path,
    [switch] $GL,
    [switch] $D3D,
    [string] $Obs = 'C:\Program Files\obs-studio'
)
$exe = Join-Path $PSScriptRoot 'dummyobs\build\Release\dummyobs.exe'
if (-not (Test-Path $exe)) { throw "Falta $exe; compílalo con cmake (ver README)" }

$files = @(foreach ($p in $Path) {
    if (Test-Path $p -PathType Container) {
        Get-ChildItem $p -Recurse -File -Include *.shader, *.effect |
            Where-Object { $_.FullName -notmatch '\\(build[^\\]*|\.deps|release)\\' } |
            ForEach-Object FullName
    } else { (Resolve-Path $p).Path }
})
if (-not $files) { throw 'No hay archivos' }

$modes = @()
if ($GL -or -not $D3D) { $modes += '-gl' }
if ($D3D -or -not $GL) { $modes += '-d3d' }

$failed = 0
Push-Location (Join-Path $Obs 'bin\64bit')
try {
    foreach ($m in $modes) {
        & $exe $m ($Obs -replace '\\', '/') @files
        $failed += $LASTEXITCODE
    }
} finally { Pop-Location }
exit $failed
