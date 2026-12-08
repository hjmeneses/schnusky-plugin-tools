<#
.SYNOPSIS
  Prueba de humo de un plugin en Linux: el OBS 33 de la distro WSL obs-test.

.DESCRIPTION
  1. Baja de GitHub Actions el .deb de Ubuntu que el CI compiló para el commit actual
     (el artefacto <nombre>-<versión>-ubuntu-26.04-x86_64-<commit>).
  2. Lo instala en obs-test, abre OBS en una pantalla virtual (sin ventanas en el
     escritorio) con una copia de la configuración y el websocket en el puerto 4477.
  3. Revisa que cada filtro/fuente del plugin esté registrado, que se pueda crear y que
     dibuje (guarda una captura de cada uno), que OBS cierre solo y sin fugas de memoria.

  Los kinds se sacan del código (.id / .type de obs_source_info). Para fijarlos a mano:
  .gates.json -> { "smoke": [ "filter:mi_filtro", "input:mi_fuente" ] }

.EXAMPLE
  plugin-smoke-wsl.ps1 C:\src\mi-plugin
#>
param([Parameter(Position = 0)] [string] $Repo = '.', [string] $Out, [string] $Distro = 'obs-test')

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path $Repo).Path
$bs = Get-Content (Join-Path $Repo 'buildspec.json') -Raw | ConvertFrom-Json
$name = $bs.name; $ver = $bs.version
$sha = (git -C $Repo rev-parse HEAD).Trim(); $sha9 = $sha.Substring(0, 9)
# el remoto de la rama actual (en los forks es 'fork', no 'origin' = el repo original)
$remote = (git -C $Repo rev-parse --abbrev-ref '@{u}' 2>$null) -replace '/.*$', ''
if (-not $remote) { $remote = 'origin' }
$origin = git -C $Repo remote get-url $remote
$gh = [regex]::Match($origin, 'github\.com[:/]([^/]+/[^/.]+)').Groups[1].Value
if (-not $Out) { $Out = Join-Path $env:TEMP "plugin-smoke\$name" }
if (Test-Path $Out) { Remove-Item $Out -Recurse -Force }
New-Item -ItemType Directory $Out -Force | Out-Null
Write-Host "== $name $ver ($sha9) en WSL $Distro" -ForegroundColor Cyan

# kinds que registra el plugin
$kinds = @()
$cfgPath = Join-Path $Repo '.gates.json'
if (Test-Path $cfgPath) { $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json; if ($cfg.smoke) { $kinds = @($cfg.smoke) } }
if (-not $kinds) {
	foreach ($f in git -C $Repo ls-files 'src/*.c' 'src/*.cpp' 'src/**/*.c' 'src/**/*.cpp') {
		$lines = [IO.File]::ReadAllLines((Join-Path $Repo $f))
		for ($i = 0; $i -lt $lines.Count; $i++) {
			if ($lines[$i] -notmatch '\.id\s*=\s*"([^"]+)"') { continue }
			$id = $Matches[1]
			$win = ($lines[[Math]::Max(0, $i - 15)..[Math]::Min($lines.Count - 1, $i + 15)]) -join "`n"
			$t = [regex]::Match($win, 'OBS_SOURCE_TYPE_(INPUT|FILTER|TRANSITION)')
			if ($t.Success) { $kinds += "$($t.Groups[1].Value.ToLower()):$id" }
		}
	}
	$kinds = @($kinds | Select-Object -Unique)
}
if (-not $kinds) { Write-Host 'AVISO  no encontré filtros ni fuentes (¿es un dock?): solo se revisa que cargue' -ForegroundColor Yellow }
else { Write-Host "--     kinds: $($kinds -join ', ')" -ForegroundColor DarkGray }

# .deb del CI para este commit
$art = "$name-$ver-ubuntu-26.04-x86_64-$sha9"
$list = gh api "repos/$gh/actions/artifacts?name=$art&per_page=5" | ConvertFrom-Json
$a = @($list.artifacts | Where-Object { -not $_.expired }) | Select-Object -First 1
if (-not $a) {
	Write-Host "FALLA  .deb: el CI no tiene '$art' (haz push y espera a que termine el CI de este commit)" -ForegroundColor Red
	exit 1
}
gh run download $a.workflow_run.id -R $gh -n $art -D "$Out\deb" | Out-Null
$deb = Get-ChildItem "$Out\deb" -Recurse -Include '*.deb', '*.tar.xz' | Where-Object { $_.Name -notmatch 'dbgsym|source' } |
	Sort-Object { $_.Extension -ne '.deb' } | Select-Object -First 1
if (-not $deb) { Write-Host "FALLA  .deb: el artefacto no trae un .deb ni un .tar.xz" -ForegroundColor Red; exit 1 }
Write-Host "OK     .deb: $($deb.Name) (run $($a.workflow_run.id))" -ForegroundColor Green

function ConvertTo-WslPath([string]$p) { '/mnt/' + $p.Substring(0, 1).ToLower() + $p.Substring(2).Replace('\', '/') }
$here = Join-Path $PSScriptRoot 'smoke'
# los .sh deben tener LF para bash
$sh = Join-Path $here 'smoke.sh'; [IO.File]::WriteAllText($sh, [IO.File]::ReadAllText($sh).Replace("`r`n", "`n"))
wsl -d $Distro -u root -- bash (ConvertTo-WslPath $sh) (ConvertTo-WslPath $deb.FullName) $name (ConvertTo-WslPath $Out) @kinds 2>&1 | ForEach-Object {
	$c = if ($_ -match '^FALLA') { 'Red' } elseif ($_ -match '^AVISO') { 'Yellow' } elseif ($_ -match '^OK') { 'Green' } else { 'Gray' }
	Write-Host $_ -ForegroundColor $c
}
$code = $LASTEXITCODE
Write-Host "== capturas y log en $Out" -ForegroundColor $(if ($code) { 'Red' } else { 'Green' })
exit $code
