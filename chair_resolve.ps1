$ErrorActionPreference = 'Stop'
# Chair optional finishing wrapper: DaVinci Resolve Studio official scripting API (Python).
$chairRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$py = $env:RESOLVE_PYTHON
if (-not $py -or -not (Test-Path -LiteralPath $py)) {
    $cands = @(
        'F:\DaVinci Resolve Studio\ResolvePython\ResolvePython.exe',
        'C:\Program Files\Blackmagic Design\DaVinci Resolve\ResolvePython\ResolvePython.exe'
    )
    foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { $py = $c; break } }
}
if (-not $py -or -not (Test-Path -LiteralPath $py)) { Write-Error '未找到 ResolvePython.exe，请设置环境变量 RESOLVE_PYTHON 指向 Resolve 自带 Python。'; exit 2 }
if (-not $env:RESOLVE_SCRIPT_API -or -not (Test-Path -LiteralPath $env:RESOLVE_SCRIPT_API)) {
    $apiCands = @(
        'F:\DaVinci Resolve Studio\DaVinci Resolve\Support\Developer\Scripting',
        'C:\ProgramData\Blackmagic Design\DaVinci Resolve\Support\Developer\Scripting'
    )
    foreach ($c in $apiCands) { if (Test-Path -LiteralPath $c) { $env:RESOLVE_SCRIPT_API = $c; break } }
}
if (-not $env:RESOLVE_SCRIPT_LIB -or -not (Test-Path -LiteralPath $env:RESOLVE_SCRIPT_LIB)) {
    $libCands = @('F:\DaVinci Resolve Studio\fusionscript.dll','C:\Program Files\Blackmagic Design\DaVinci Resolve\fusionscript.dll')
    foreach ($c in $libCands) { if (Test-Path -LiteralPath $c) { $env:RESOLVE_SCRIPT_LIB = $c; break } }
}
if (-not $env:PYTHONPATH -or ($env:PYTHONPATH -notmatch 'Scripting\\Modules')) {
    $mods = Join-Path $env:RESOLVE_SCRIPT_API 'Modules'
    if ($env:PYTHONPATH) { $env:PYTHONPATH = $mods + ';' + $env:PYTHONPATH } else { $env:PYTHONPATH = $mods }
}
$ffDir = Join-Path $chairRoot 'tools\ffmpeg'
if (Test-Path -LiteralPath $ffDir) { $env:PATH = $ffDir + ';' + $env:PATH }
& $py (Join-Path $chairRoot 'chair_resolve.py') @args
exit $LASTEXITCODE