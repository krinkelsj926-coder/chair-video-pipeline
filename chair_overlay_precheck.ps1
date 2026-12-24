param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir = '',
    [int]$Samples = 12,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$root = $PSScriptRoot
if (-not (Test-Path -LiteralPath $Video)) { Write-Error ('找不到视频: ' + $Video); exit 2 }
if (-not $OutDir) { $OutDir = Join-Path $root 'cache\overlay_precheck' }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$py = Join-Path $root 'tools\asr\venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $py)) { $py = 'python' }
$ff = Join-Path $root 'tools\ffmpeg\ffmpeg.exe'
$fp = Join-Path $root 'tools\ffmpeg\ffprobe.exe'
$pyScript = Join-Path $root 'chair_overlay_precheck.py'
$base = [IO.Path]::GetFileNameWithoutExtension($Video)
$safe = ($base -replace '[^A-Za-z0-9._-]', '_'); if ($safe.Length -gt 60) { $safe = $safe.Substring(0,60) }
$sub = Join-Path $OutDir $safe
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try {
    $out = & $py $pyScript --video $Video --ffmpeg $ff --ffprobe $fp --out-dir $sub --samples $Samples --json 2>$null | Out-String
    $code = $LASTEXITCODE
} finally { $ErrorActionPreference = $old }
if ($code -ne 0 -or -not $out) { Write-Error ('overlay precheck 失败，exit=' + $code); exit ($(if ($code -ne 0) { $code } else { 1 })) }
try { $obj = $out | ConvertFrom-Json } catch { Write-Error ('overlay precheck 输出不是合法 JSON: ' + $_.Exception.Message); exit 1 }
if ([string]$obj.schema -ne 'chair.overlay_precheck.v1') { Write-Error ('overlay precheck schema 不符: ' + [string]$obj.schema); exit 1 }
if ($Json) { $out.Trim() } else { 'OVERLAY_PRE suspect=' + $obj.suspect + ' candidates=' + (($obj.candidates | ForEach-Object { $_.window + ':' + $_.zone + '(' + $_.persistent_pixels + 'px/' + $_.ratio + ')' }) -join ', ') + ' sheet=' + $obj.sheet }
exit 0