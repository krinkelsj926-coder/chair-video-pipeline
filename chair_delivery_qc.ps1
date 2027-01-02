param(
    [Parameter(Mandatory=$true)][string]$Source,
    [string]$Final = '',
    [string]$OutDir = '',
    [int]$Samples = 12,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$root = $PSScriptRoot
if (-not (Test-Path -LiteralPath $Source)) { Write-Error ('找不到源视频: ' + $Source); exit 2 }
if ($Final -and -not (Test-Path -LiteralPath $Final)) { Write-Error ('找不到成片: ' + $Final); exit 2 }
if (-not $OutDir) { $OutDir = Join-Path $root 'cache\delivery_qc' }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$py = Join-Path $root 'tools\asr\venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $py)) { $py = 'python' }
$ff = Join-Path $root 'tools\ffmpeg\ffmpeg.exe'
$fp = Join-Path $root 'tools\ffmpeg\ffprobe.exe'
$pyScript = Join-Path $root 'chair_delivery_qc.py'
$nameSrc = if ($Final) { $Final } else { $Source }
$base = [IO.Path]::GetFileNameWithoutExtension($nameSrc)
$safe = ($base -replace '[^A-Za-z0-9._-]', '_'); if ($safe.Length -gt 60) { $safe = $safe.Substring(0,60) }
$sub = Join-Path $OutDir $safe
$argsList = @($pyScript, '--source', $Source, '--out-dir', $sub, '--ffmpeg', $ff, '--ffprobe', $fp, '--samples', [string]$Samples, '--json')
if ($Final) { $argsList += @('--final', $Final) }
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try {
    $out = & $py @argsList 2>$null | Out-String
    $code = $LASTEXITCODE
} finally { $ErrorActionPreference = $old }
if ($code -ne 0 -or -not $out) { Write-Error ('delivery qc 失败，exit=' + $code); exit ($(if ($code -ne 0) { $code } else { 1 })) }
try { $obj = $out | ConvertFrom-Json } catch { Write-Error ('delivery qc 输出不是合法 JSON: ' + $_.Exception.Message); exit 1 }
if ($Final) {
    if ([string]$obj.schema -ne 'chair.delivery_qc.v1') { Write-Error ('delivery qc schema 不符: ' + [string]$obj.schema); exit 1 }
    if ($Json) { $out.Trim() } else {
        'DELIVERY_QC verdict=' + $obj.verdict + ' flags=' + @($obj.flags).Count + ' hot=' + @($obj.hot_samples).Count + ' report=' + $obj.report
        foreach ($f in @($obj.flags)) { '  [WARN] ' + $f.code + ': ' + $f.message }
        foreach ($h in @($obj.hot_samples)) { '  [HOT] t=' + $h.t_rel + 's: ' + ($h.reasons -join '; ') }
        foreach ($h in @($obj.hard_failures)) { '  [FAIL] ' + $h.code + ': ' + $h.message }
    }
} else {
    if ([string]$obj.schema -ne 'chair.source_profile.v1') { Write-Error ('source profile schema 不符: ' + [string]$obj.schema); exit 1 }
    if ($Json) { $out.Trim() } else { 'SOURCE_PROFILE samples=' + @($obj.samples).Count + ' flags=' + @($obj.flags).Count + ' json=' + (Join-Path $sub 'source_profile.json') }
}
exit 0
