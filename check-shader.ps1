<#
.SYNOPSIS
  Compila shaders de obs-shaderfilter como lo hace OBS, para Direct3D (Windows)
  y OpenGL (macOS/Linux), sin abrir OBS.

.EXAMPLE
  check-shader.ps1 C:\src\mi-plugin\efecto.shader
  check-shader.ps1 C:\src\mi-plugin                     # todos los .shader de la carpeta y subcarpetas
  check-shader.ps1 archivo.shader -Dump C:\tmp\salida   # guarda el HLSL/GLSL que genera OBS
  check-shader.ps1 archivo.effect -Raw                  # efecto completo ("Override entire effect")
#>
param(
    [Parameter(Mandatory, Position = 0, ValueFromRemainingArguments)] [string[]] $Path,
    [switch] $D3D,
    [switch] $GL,
    [switch] $Raw,
    [string] $Dump
)

$bin = Join-Path $PSScriptRoot 'bin'
# libobs 31 (con la que se compiló la herramienta) está en bin; las DLL de
# FFmpeg que necesita se toman de la instalación de OBS
$env:PATH = "$bin;$env:PATH;C:\Program Files\obs-studio\bin\64bit"

$files = @(foreach ($p in $Path) {
    if (Test-Path $p -PathType Container) {
        Get-ChildItem $p -Recurse -Include *.shader, *.effect -File |
            Where-Object FullName -notmatch '\\(build|\.deps|release)[^\\]*\\' | ForEach-Object FullName
    } else {
        Resolve-Path $p | ForEach-Object Path
    }
})
if (-not $files) { Write-Error 'No hay shaders que revisar'; exit 2 }

$opts = @()
if ($D3D) { $opts += '--d3d' }
if ($GL) { $opts += '--gl' }
if ($Raw) { $opts += '--raw' }
if ($Dump) { New-Item -ItemType Directory -Force $Dump | Out-Null; $opts += '--dump', $Dump }

& (Join-Path $bin 'obs-shadercheck.exe') @opts @files
exit $LASTEXITCODE
