# chair_shot_apply.ps1 - analyze shots, apply per-shot highlight rolloff LUTs in Resolve Studio and render (opt-in).
param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][string]$OutDir,
    [string]$PlanJson = '',
    [ValidateSet('h264','h265')][string]$Codec = 'h265',
    [string]$Suffix = '_graded',
    [double]$Loudness = -14.0,
    [switch]$NoLoudness,
    [switch]$NoCover,
    [switch]$Force,
    [switch]$KeepProject,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not (Test-Path -LiteralPath (Join-Path $root 'chair_resolve.py'))) { Write-Error '缺少 chair_resolve.py'; exit 1 }
$resolvePy = Join-Path $root '..\..\DaVinci Resolve Studio\ResolvePython\ResolvePython.exe'
$resolvePy = 'F:\DaVinci Resolve Studio\ResolvePython\ResolvePython.exe'
if (-not (Test-Path -LiteralPath $resolvePy)) { Write-Error ('找不到 ResolvePython.exe: ' + $resolvePy); exit 1 }
$env:RESOLVE_SCRIPT_API = 'F:\DaVinci Resolve Studio\DaVinci Resolve\Support\Developer\Scripting'
$env:RESOLVE_SCRIPT_LIB = 'F:\DaVinci Resolve Studio\fusionscript.dll'
$modules = 'F:\DaVinci Resolve Studio\DaVinci Resolve\Support\Developer\Scripting\Modules'
$env:PYTHONPATH = $modules; if ($env:PYTHONPATH) { $env:PYTHONPATH = $modules + ';' + $env:PYTHONPATH }
$env:PYTHONIOENCODING = 'utf-8'; $env:PYTHONUTF8 = '1'
$ffdir = Join-Path $root 'tools\ffmpeg'
$env:CHAIR_FFMPEG = Join-Path $ffdir 'ffmpeg.exe'; $env:CHAIR_FFPROBE = Join-Path $ffdir 'ffprobe.exe'
if ($env:USERNAME -eq $null) { $env:USERNAME = [Environment]::UserName }
if (-not $env:USERPROFILE) { $env:USERPROFILE = [Environment]::GetFolderPath('UserProfile') }
$plan = $PlanJson
if (-not $plan) {
    $base = [IO.Path]::GetFileNameWithoutExtension($Video)
    $safe = ($base -replace '[^A-Za-z0-9._-]', '_'); if ($safe.Length -gt 60) { $safe = $safe.Substring(0,60) }
    $outAbs = [IO.Path]::GetFullPath($OutDir)
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $sgOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'chair_shot_grade.ps1') -Video $Video -OutDir (Join-Path $outAbs 'analysis') -NoPreview -Json 2>$null | Out-String } finally { $ErrorActionPreference = $old }
    if (-not $sgOut) { Write-Error '镜头体检失败'; exit 1 }
    $plan = Join-Path (Join-Path $outAbs 'analysis') (Join-Path $safe 'grade_plan.json')
}
if (-not (Test-Path -LiteralPath $plan)) { Write-Error ('找不到 plan: ' + $plan); exit 1 }
$argList = @((Join-Path $root 'chair_shot_apply.py'), '--video', ([IO.Path]::GetFullPath($Video)), '--plan', $plan, '--out-dir', ([IO.Path]::GetFullPath($OutDir)), '--codec', $Codec, '--suffix', $Suffix)
if ($NoLoudness) { $argList += '--no-loudness' } else { $argList += @('--loudness', [string]$Loudness) }
if (-not $NoCover) { $argList += '--attach-cover' }
if ($Force) { $argList += '--force' }
if ($KeepProject) { $argList += '--keep-project' }
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try { & $resolvePy @argList; $rc = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
if ($rc -ne 0) { Write-Error ('shot apply 失败 exit=' + $rc); exit $rc }
$outName = ([IO.Path]::GetFileNameWithoutExtension($Video)) + $Suffix + '.apply.json'
$resPath = Join-Path $OutDir $outName
if ($Json -and (Test-Path -LiteralPath $resPath)) { Get-Content -LiteralPath $resPath -Raw -Encoding UTF8 }
exit 0