# chair_trim_tail.ps1 - losslessly trim trailing seconds (e.g. end credits) with stream copy; optional replace with backup + meta update.
param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][double]$CutAt,
    [string]$OutDir = '',
    [string]$OutFile = '',
    [switch]$Replace,
    [string]$BackupDir = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$ff = Join-Path $root 'tools\ffmpeg\ffmpeg.exe'; $fp = Join-Path $root 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Video)) { Write-Error ('找不到输入: ' + $Video); exit 1 }
$vin = (Resolve-Path -LiteralPath $Video).Path
$base = [IO.Path]::GetFileNameWithoutExtension($vin); $ext = [IO.Path]::GetExtension($vin)
$outDirEff = if ($OutDir) { [IO.Path]::GetFullPath($OutDir) } else { Split-Path -Parent $vin }
if (-not (Test-Path -LiteralPath $outDirEff)) { New-Item -ItemType Directory -Force -Path $outDirEff | Out-Null }
$outPath = if ($OutFile) { [IO.Path]::GetFullPath($OutFile) } elseif ($Replace) { $vin } else { Join-Path $outDirEff ($base + '_trimmed' + $ext) }
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try { $pj = & $fp -v error -show_streams -show_format -of json $vin 2>$null | Out-String } finally { $ErrorActionPreference = $old }
if (-not $pj) { Write-Error 'ffprobe 失败'; exit 1 }
$info = $pj | ConvertFrom-Json
$vs = @($info.streams | Where-Object { $_.codec_type -eq 'video' -and -not ($_.disposition -and [int]$_.disposition.attached_pic -eq 1) }) | Select-Object -First 1
if (-not $vs) { Write-Error '未找到主视频流'; exit 1 }
$dur = [double]($vs.duration); if (-not $dur -or $dur -le 0) { $dur = [double]$info.format.duration }
if ($CutAt -le 0.05) { Write-Error 'CutAt 必须大于 0.05 秒'; exit 1 }
if ($CutAt -ge ($dur - 0.04)) { Write-Error ('CutAt=' + $CutAt + ' 不小于原视频时长 ' + [math]::Round($dur,3)); exit 1 }
$tmp = Join-Path $outDirEff ($base + '.trim_tmp_' + $PID + $ext)
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try { & $ff -y -hide_banner -v error -i $vin -map 0 -c copy -t ([string]$CutAt) -movflags +faststart $tmp 2>&1 | Out-Null; $rc = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
if ($rc -ne 0 -or -not (Test-Path -LiteralPath $tmp) -or ((Get-Item -LiteralPath $tmp).Length -lt 4096)) { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }; Write-Error ('流复制裁切失败 exit=' + $rc); exit 1 }
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try { $oj = & $fp -v error -show_streams -show_format -of json $tmp 2>$null | Out-String } finally { $ErrorActionPreference = $old }
$oinfo = $oj | ConvertFrom-Json
$ovs = @($oinfo.streams | Where-Object { $_.codec_type -eq 'video' -and -not ($_.disposition -and [int]$_.disposition.attached_pic -eq 1) }) | Select-Object -First 1
$newDur = [double]$ovs.duration; if (-not $newDur -or $newDur -le 0) { $newDur = [double]$oinfo.format.duration }
$newFrames = 0; try { $newFrames = [int]$ovs.nb_frames } catch { }
if ($newDur -lt 0.05 -or $newDur -gt ($dur + 0.05)) { Remove-Item -LiteralPath $tmp -Force; Write-Error ('裁切结果时长异常: ' + $newDur); exit 1 }
$backupMade = ''
if ($Replace) {
    $bdir = if ($BackupDir) { [IO.Path]::GetFullPath($BackupDir) } else { Join-Path $outDirEff ('_trim_backup_' + (Get-Date -Format 'yyyyMMdd_HHmmss')) }
    if (-not (Test-Path -LiteralPath $bdir)) { New-Item -ItemType Directory -Force -Path $bdir | Out-Null }
    Copy-Item -LiteralPath $vin -Destination (Join-Path $bdir ([IO.Path]::GetFileName($vin))) -Force
    $metaCands = @((Join-Path (Split-Path -Parent $vin) ('_meta\' + $base + '.meta.json')), (Join-Path (Split-Path -Parent $vin) ($base + '.meta.json')))
    foreach ($mc in $metaCands) { if (Test-Path -LiteralPath $mc) { Copy-Item -LiteralPath $mc -Destination (Join-Path $bdir ([IO.Path]::GetFileName($mc))) -Force } }
    Move-Item -LiteralPath $tmp -Destination $vin -Force
    $backupMade = $bdir
    $outPath = $vin
    foreach ($mc in $metaCands) {
        if (Test-Path -LiteralPath $mc) {
            try {
                $m = Get-Content -LiteralPath $mc -Raw -Encoding UTF8 | ConvertFrom-Json
                $trim = [ordered]@{ date=(Get-Date -Format 'yyyy-MM-dd'); cutAt=$CutAt; oldDuration=[math]::Round($dur,4); newDuration=[math]::Round($newDur,4); newFrames=$newFrames; method='ffmpeg stream copy -t'; backup=$bdir }
                $m | Add-Member -NotePropertyName trimTail -NotePropertyValue $trim -Force
                $tags = @(); if ($m.tags) { $tags = @($m.tags) }; if ($tags -notcontains 'tail-trimmed') { $tags += 'tail-trimmed' }; $m | Add-Member -NotePropertyName tags -NotePropertyValue $tags -Force
                $jsonOut = $m | ConvertTo-Json -Depth 20; [IO.File]::WriteAllText($mc, $jsonOut, (New-Object System.Text.UTF8Encoding($false)))
            } catch { Write-Warning ('meta 更新失败: ' + $_.Exception.Message) }
        }
    }
} else {
    if (Test-Path -LiteralPath $outPath) { Remove-Item -LiteralPath $outPath -Force }
    Move-Item -LiteralPath $tmp -Destination $outPath -Force
}
$r = [ordered]@{ schema='chair.trim_tail.v1'; input=$vin; output=$outPath; cutAt=$CutAt; oldDuration=[math]::Round($dur,4); newDuration=[math]::Round($newDur,4); newFrames=$newFrames; replaced=[bool]$Replace; backup=$backupMade; sizeBytes=(Get-Item -LiteralPath $outPath).Length }
$js = $r | ConvertTo-Json -Depth 6
if ($Json) { $js } else { 'TRIM_TAIL ok cutAt=' + $CutAt + ' newDuration=' + [math]::Round($newDur,4) + ' newFrames=' + $newFrames + ' out=' + $outPath }
exit 0