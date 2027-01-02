# chair_cadence_audit.ps1 - async full-film cadence audit wrapper (read-only scan; optional meta update)
param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir = '',
    [string]$MetaFile = '',
    [string]$Ffmpeg = '',
    [string]$Ffprobe = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
if (-not $Ffmpeg) { $Ffmpeg = Join-Path $root 'tools\ffmpeg\ffmpeg.exe' }
if (-not $Ffprobe) { $Ffprobe = Join-Path $root 'tools\ffmpeg\ffprobe.exe' }
$py = Join-Path $root 'tools\asr\venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $py)) { $py = 'python' }
$script = Join-Path $root 'chair_cadence_audit.py'
if (-not (Test-Path -LiteralPath $Video)) { Write-Error ('视频不存在: ' + $Video); exit 1 }
if (-not (Test-Path -LiteralPath $script)) { Write-Error ('缺少脚本: ' + $script); exit 1 }
$argsList = @($script, '--video', $Video, '--ffmpeg', $Ffmpeg, '--ffprobe', $Ffprobe, '--json')
if ($OutDir) { $argsList += @('--out-dir', $OutDir) }
if ($MetaFile) { $argsList += @('--meta-file', $MetaFile) }
$oldEnc = [Console]::OutputEncoding; $oldEap = $ErrorActionPreference
$text = ''; $code = 1
try {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
    $ErrorActionPreference = 'Continue'
    $text = & $py @argsList 2>&1 | Out-String
    $code = $LASTEXITCODE
} finally {
    try { [Console]::OutputEncoding = $oldEnc } catch { }
    $ErrorActionPreference = $oldEap
}
$obj = $null
if ($text) { try { $obj = $text | ConvertFrom-Json } catch { $obj = $null } }
if ($obj -and $obj.schema -eq 'chair.cadence_audit.v1') {
    if ($obj.ok) {
        if (-not $Json) { Write-Output ('CADENCE_AUDIT risk={0} events={1} windows={2} report={3}' -f $obj.risk, $obj.events, $obj.windows, $obj.report) }
        if ($Json) { Write-Output ($obj | ConvertTo-Json -Depth 6 -Compress) }
        exit 0
    } else {
        Write-Error ('节奏审计失败: ' + [string]$obj.error)
        exit 1
    }
}
Write-Error ('节奏审计输出无法解析 (exit=' + $code + '): ' + [string]$text)
exit 1