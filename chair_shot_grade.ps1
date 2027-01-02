param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir = '',
    [double]$Start = 0,
    [double]$Duration = 0,
    [double]$AnalyzeFps = 4,
    [double]$CutThresh = 50,
    [double]$CutRel = 2.0,
    [double]$MinCutScore = 15,
    [switch]$DetectEdges,
    [ValidateSet('none','pyscenedetect')][string]$CrossCheck = 'none',
    [string]$PySceneDetectPython = '',
    [switch]$ContentCrossCheck,
    [double]$MinShotSec = 0.75,
    [int]$Samples = 4,
    [int]$MaxShots = 80,
    [switch]$NoPreview,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$root = $PSScriptRoot
if (-not (Test-Path -LiteralPath $Video)) { Write-Error ('找不到视频: ' + $Video); exit 2 }
if (-not $OutDir) { $OutDir = Join-Path $root 'cache\shot_grade' }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$py = Join-Path $root 'tools\asr\venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $py)) { $py = 'python' }
$ff = Join-Path $root 'tools\ffmpeg\ffmpeg.exe'
$fp = Join-Path $root 'tools\ffmpeg\ffprobe.exe'
$pyScript = Join-Path $root 'chair_shot_grade.py'
$base = [IO.Path]::GetFileNameWithoutExtension($Video)
$safe = ($base -replace '[^A-Za-z0-9._-]', '_'); if ($safe.Length -gt 60) { $safe = $safe.Substring(0,60) }
$sub = Join-Path $OutDir $safe
$argList = @($pyScript, '--video', $Video, '--ffmpeg', $ff, '--ffprobe', $fp, '--out-dir', $sub,
    '--start', [string]$Start, '--duration', [string]$Duration, '--analyze-fps', [string]$AnalyzeFps,
    '--cut-thresh', [string]$CutThresh, '--cut-rel', [string]$CutRel, '--min-cut-score', [string]$MinCutScore, '--min-shot-sec', [string]$MinShotSec,
    '--samples', [string]$Samples, '--max-shots', [string]$MaxShots)
if ($NoPreview) { $argList += '--no-preview' }
if ($DetectEdges) { $argList += '--detect-edges' }
if ($CrossCheck -ne 'none') { $argList += @('--cross-check', $CrossCheck) }
if ($PySceneDetectPython) { $argList += @('--pyscenedetect-python', $PySceneDetectPython) }
if ($ContentCrossCheck) { $argList += '--pyscenedetect-content' }
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try {
    $out = & $py @argList 2>$null | Out-String
    $code = $LASTEXITCODE
} finally { $ErrorActionPreference = $old }
if ($code -ne 0 -or -not $out) { Write-Error ('shot grade 失败，exit=' + $code); exit ($(if ($code -ne 0) { $code } else { 1 })) }
try { $obj = $out | ConvertFrom-Json } catch { Write-Error ('shot grade 输出不是合法 JSON: ' + $_.Exception.Message); exit 1 }
if ([string]$obj.schema -ne 'chair.shot_grade.plan.v1') { Write-Error ('shot grade schema 不符: ' + [string]$obj.schema); exit 1 }
if ($Json) { $out.Trim() } else {
    'SHOT_GRADE shots=' + $obj.summary.shots + ' auto_lut=' + $obj.summary.auto_lut + ' review=' + $obj.summary.review + ' keep=' + $obj.summary.keep
    'report=' + $obj.report
    if ($obj.sheet) { 'sheet=' + $obj.sheet }
}
exit 0
