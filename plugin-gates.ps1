<#
.SYNOPSIS
  Gates para los plugins de OBS: revisa un repo antes de hacer push.

.DESCRIPTION
  Nivel 1, plantilla y CI (solo si el repo tiene buildspec.json):
    - El patrón de Ubuntu de push.yaml coincide con el runner de build-project.yaml.
    - macOS corre en macos-26.
    - Con Qt, AUTOMOC_COMPILER_PREDEFINES OFF (Xcode 26).
    - Permisos de ejecución y symlinks de la plantilla en el índice de git (error 126).
    - buildspec.json: correo de responsable (lo exige el .deb) y versión X.Y.Z.
    - Etiquetas: ninguna fuera de la historia de HEAD (heredadas de otro repo), y la
      etiqueta en HEAD coincide con la versión del buildspec.
    - Las imágenes que usa el README están en git (.gitignore de la plantilla).
    - Aviso: cachés de .deps que apuntan a otra carpeta.
  Nivel 2, shaders: cada .effect y .shader compila en Direct3D y OpenGL
    (check-shader.ps1), y no tiene casts estilo C, nombres reservados ni Sample()
    dentro de un bucle.
  Nivel 3, reglas propias del repo en .gates.json:
    { "forbid": [ { "pattern": "regex", "paths": ["src"], "why": "motivo" } ] }
    Las coincidencias dentro de un comentario // no cuentan.

  Código de salida 0 = todo pasa; 1 = alguna falla. Los avisos no fallan.

.EXAMPLE
  plugin-gates.ps1 C:\src\mi-plugin
  plugin-gates.ps1 . -SkipShaders
#>
param(
	[Parameter(Position = 0)] [string] $Repo = '.',
	[switch] $SkipShaders
)

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path $Repo).Path
$script:fails = 0
$script:warns = 0

function Write-Gate([string]$state, [string]$name, [string]$detail = '') {
	$color = @{ OK = 'Green'; FALLA = 'Red'; AVISO = 'Yellow'; '--' = 'DarkGray' }[$state]
	Write-Host ('{0,-6}' -f $state) -ForegroundColor $color -NoNewline
	Write-Host " $name$(if ($detail) { ": $detail" })"
	if ($state -eq 'FALLA') { $script:fails++ }
	if ($state -eq 'AVISO') { $script:warns++ }
}

function Invoke-Git { git -C $Repo @args 2>$null }
function Read-Text([string]$rel) {
	$p = Join-Path $Repo $rel
	if (Test-Path -LiteralPath $p) { [IO.File]::ReadAllText($p) } else { $null }
}

Write-Host "== $(Split-Path $Repo -Leaf)" -ForegroundColor Cyan
$tracked = @(Invoke-Git ls-files)

# ---------------------------------------------------------------- nivel 1
$buildspec = Read-Text 'buildspec.json'
if ($buildspec) {
	$push = Read-Text '.github/workflows/push.yaml'
	$build = Read-Text '.github/workflows/build-project.yaml'

	# Ubuntu: el patrón de empaquetado debe ser la versión del runner
	# solo la matriz del build (el job de formato puede correr en otra versión)
	$runner = if ($build) { [regex]::Matches($build, 'os:\s*\[([^\]]*)\]') | ForEach-Object { [regex]::Matches($_.Groups[1].Value, 'ubuntu-(\d\d\.\d\d)') } | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique } else { @() }
	$pattern = if ($push) { [regex]::Matches($push, "'ubuntu-(\d\d\.\d\d)-x86_64;") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique } else { @() }
	if (-not $runner -or -not $pattern) {
		Write-Gate AVISO 'Ubuntu' 'no encontré el runner o el patrón de empaquetado'
	} elseif (@($runner).Count -eq 1 -and @($pattern).Count -eq 1 -and $runner -eq $pattern) {
		Write-Gate OK 'Ubuntu' "runner y paquete en $runner"
	} else {
		Write-Gate FALLA 'Ubuntu' "runner $($runner -join ',') pero push.yaml empaqueta $($pattern -join ','): el release sale sin .deb"
	}

	# macOS en macos-26
	$mac = if ($build) { [regex]::Matches($build, 'runs-on:\s*(macos-[\w.-]+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique } else { @() }
	if (-not $mac) { Write-Gate '--' 'macOS' 'sin job de macOS' }
	elseif (@($mac | Where-Object { $_ -ne 'macos-26' }).Count) { Write-Gate FALLA 'macOS' "runner $($mac -join ','); debe ser macos-26" }
	else { Write-Gate OK 'macOS' 'macos-26' }

	# Qt + Xcode 26
	$cm = Read-Text 'CMakeLists.txt'
	# a Xcode 26 le afecta AUTOMOC: cuenta si el CMakeLists lo activa y Qt está encendido
	# (en la opción o en los presets); la plantilla trae el bloque aunque no se use
	$presets = Read-Text 'CMakePresets.json'
	$qtOn = ($cm -match 'option\(ENABLE_QT[^)]*\bON\)') -or ($presets -match '"ENABLE_QT"\s*:\s*(true|"ON")')
	$qt = ($cm -match 'AUTOMOC\s+ON') -and $qtOn
	if (-not $qt) { Write-Gate '--' 'Qt' 'no usa Qt' }
	elseif ($cm -match 'AUTOMOC_COMPILER_PREDEFINES\s+OFF') { Write-Gate OK 'Qt' 'AUTOMOC_COMPILER_PREDEFINES OFF' }
	else { Write-Gate FALLA 'Qt' 'falta set_target_properties(... AUTOMOC_COMPILER_PREDEFINES OFF): macOS falla con Xcode 26' }

	# permisos de ejecución y symlinks
	$stage = @{}
	foreach ($l in @(Invoke-Git ls-files -s)) { if ($l -match '^(\d{6}) \w+ \d\t(.+)$') { $stage[$Matches[2]] = $Matches[1] } }
	$bad = @()
	foreach ($f in '.github/scripts/build-macos', '.github/scripts/build-ubuntu', '.github/scripts/package-macos',
		'.github/scripts/package-ubuntu', 'build-aux/.run-format.zsh') {
		if ($stage.ContainsKey($f) -and $stage[$f] -ne '100755') { $bad += "$f ($($stage[$f]), debe ser 100755)" }
	}
	foreach ($f in 'build-aux/run-clang-format', 'build-aux/run-gersemi', 'build-aux/run-swift-format') {
		if ($stage.ContainsKey($f) -and $stage[$f] -ne '120000') { $bad += "$f ($($stage[$f]), debe ser symlink 120000)" }
	}
	if ($bad) { Write-Gate FALLA 'Permisos' ("CI saldría con exit 126: " + ($bad -join '; ')) }
	else { Write-Gate OK 'Permisos' 'scripts ejecutables y symlinks en el índice' }

	# buildspec
	try { $bs = $buildspec | ConvertFrom-Json } catch { $bs = $null }
	if (-not $bs) { Write-Gate FALLA 'buildspec' 'no es JSON válido' }
	else {
		if ([string]::IsNullOrWhiteSpace($bs.email)) { Write-Gate FALLA 'Correo' 'buildspec.json sin "email": el paquete .deb no se genera' }
		else { Write-Gate OK 'Correo' $bs.email }
		if ($bs.version -notmatch '^\d+\.\d+\.\d+(-(beta|rc)\d+)?$') { Write-Gate FALLA 'Versión' "'$($bs.version)' no es X.Y.Z" }
		else { Write-Gate OK 'Versión' $bs.version }
	}

	# etiquetas
	$foreign = @()
	foreach ($t in @(Invoke-Git tag)) {
		git -C $Repo merge-base --is-ancestor "$t^{commit}" HEAD 2>$null
		if ($LASTEXITCODE -ne 0) { $foreign += $t }
	}
	if ($foreign) { Write-Gate FALLA 'Etiquetas' "fuera de la historia de HEAD (¿heredadas?): $($foreign -join ', ')" }
	else { Write-Gate OK 'Etiquetas' 'todas en la historia de HEAD' }
	$here = @(Invoke-Git tag --points-at HEAD)
	if ($bs -and $here -and $bs.version -notin $here) { Write-Gate FALLA 'Etiqueta' "HEAD tiene $($here -join ',') pero buildspec dice $($bs.version)" }

	# imágenes del README en git
	$readme = Read-Text 'README.md'
	if ($readme) {
		$missing = @()
		foreach ($m in [regex]::Matches($readme, '!\[[^\]]*\]\(([^)\s]+)\)|<img[^>]+src="([^"]+)"')) {
			$f = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
			if ($f -match '^(https?:|#)') { continue }
			if ($f -notin $tracked) { $missing += $f }
		}
		if ($missing) { Write-Gate FALLA 'Imágenes' "el README usa archivos que no están en git (¿.gitignore?): $(($missing | Select-Object -Unique) -join ', ')" }
		else { Write-Gate OK 'Imágenes' 'las del README están en git' }
	}

	# .deps copiadas de otro repo
	$stale = @()
	foreach ($c in Get-ChildItem (Join-Path $Repo '.deps') -Filter CMakeCache.txt -Recurse -Depth 3 -ErrorAction SilentlyContinue) {
		$home_ = (Select-String -LiteralPath $c.FullName -Pattern '^CMAKE_HOME_DIRECTORY:INTERNAL=(.+)$' | Select-Object -First 1)
		if ($home_ -and -not ($home_.Matches[0].Groups[1].Value.Replace('/', '\') -like "$Repo*")) { $stale += $c.Directory.FullName.Replace("$Repo\", '') }
	}
	if ($stale) { Write-Gate AVISO '.deps' "cachés de otra carpeta (bórralas): $($stale -join ', ')" }
} else {
	Write-Gate '--' 'Plantilla' 'sin buildspec.json: solo shaders y reglas'
}

# ---------------------------------------------------------------- nivel 2
$shaders = @($tracked | Where-Object { $_ -match '\.(effect|shader)$' })
if (-not $shaders) { Write-Gate '--' 'Shaders' 'no hay' }
elseif ($SkipShaders) { Write-Gate AVISO 'Shaders' 'omitidos (-SkipShaders)' }
else {
	$checker = Join-Path $PSScriptRoot 'check-shader.ps1'
	foreach ($s in $shaders) {
		$full = Join-Path $Repo $s
		$out = & pwsh -NoProfile -File $checker $full $(if ($s -like '*.effect') { '-Raw' }) 2>&1 | Out-String
		$ok = $LASTEXITCODE -eq 0
		if ($ok) { Write-Gate OK "Compila $s" 'D3D y OpenGL' }
		else { Write-Gate FALLA "Compila $s" (($out -split "`r?`n" | Where-Object { $_ -match 'D3D|GL|error|línea|line' } | Select-Object -First 4) -join ' | ') }

		# reglas que la compilación no siempre ve
		$lines = [IO.File]::ReadAllLines($full)
		$probs = @()
		$depth = 0; $loopDepth = @()
		for ($i = 0; $i -lt $lines.Count; $i++) {
			$code = ($lines[$i] -split '//')[0]
			if ($code -match '\((float|int|uint|bool|half)[234]?\)\s*[\w(]') { $probs += "línea $($i + 1): cast estilo C; usa float(x)" }
			if ($code -match '\b(float[234]?|int[234]?|bool|half[234]?)\s+(sample|input|output|half|filter|texture|line)\b') { $probs += "línea $($i + 1): nombre reservado '$($Matches[2])'" }
			# Sample() solo es problema en bucles que el compilador no puede desenrollar: límite
			# que depende de una variable o uniform, o while. Con límites fijos (números o
			# constantes en MAYÚSCULAS de #define) se desenrolla y las derivadas son válidas.
			if ($code -match '\b(for|while)\s*\(') {
				$fixed = $code -cmatch '\bfor\s*\(\s*(int|uint)?\s*\w+\s*=\s*-?(\d+|[A-Z_][A-Z0-9_]*)\s*;\s*\w+\s*[<>]=?\s*-?(\d+|[A-Z_][A-Z0-9_]*)\s*;'
				$loopDepth += [pscustomobject]@{ Depth = $depth + 1; Dynamic = -not $fixed }
			}
			if (($loopDepth | Where-Object Dynamic) -and $code -match '\.Sample\s*\(') { $probs += "línea $($i + 1): Sample() en un bucle de límite variable; usa SampleLevel(..., 0.0) o un límite fijo" }
			$depth += ([regex]::Matches($code, '\{')).Count - ([regex]::Matches($code, '\}')).Count
			while ($loopDepth.Count -and $depth -lt $loopDepth[-1].Depth -and $code -match '\}') { $loopDepth = @($loopDepth | Select-Object -SkipLast 1) }
		}
		if ($s -like '*.effect' -and -not ($lines -match '^\s*technique\b')) { $probs += 'sin technique: no hay shaders que compilar, la revisión pasaría en blanco' }
		if ($probs) { Write-Gate FALLA "Reglas $s" ($probs -join '; ') }
	}
}

# ---------------------------------------------------------------- nivel 3
$rules = Read-Text '.gates.json'
if (-not $rules) { Write-Gate '--' 'Reglas' 'sin .gates.json' }
else {
	$cfg = $rules | ConvertFrom-Json
	foreach ($r in @($cfg.forbid)) {
		$paths = if ($r.paths) { @($r.paths) } else { @('') }
		$hits = @()
		foreach ($f in $tracked) {
			if ($f -eq '.gates.json') { continue }
			if (-not ($paths | Where-Object { $_ -eq '' -or $f -like "$_*" })) { continue }
			if ($f -notmatch '\.(c|cc|cpp|h|hpp|m|mm|effect|shader|cmake|txt|json|ya?ml)$') { continue }
			$n = 0
			foreach ($line in [IO.File]::ReadLines((Join-Path $Repo $f))) {
				$n++
				$m = [regex]::Match($line, $r.pattern)
				if ($m.Success -and $line.Substring(0, $m.Index) -notmatch '//') { $hits += "${f}:$n" }
			}
		}
		if ($hits) { Write-Gate FALLA "Regla /$($r.pattern)/" "$($r.why) — en $($hits -join ', ')" }
		else { Write-Gate OK "Regla /$($r.pattern)/" $r.why }
	}
}

Write-Host ("== {0}: {1} falla(s), {2} aviso(s)" -f (Split-Path $Repo -Leaf), $script:fails, $script:warns) -ForegroundColor $(if ($script:fails) { 'Red' } else { 'Green' })
exit $(if ($script:fails) { 1 } else { 0 })
