param(
    [Parameter(Mandatory=$true)][string]$Video,
    [int]$Period = 0,
    [double]$FreezeThreshold = 0.12,
    [int]$FreezeMinFrames = 4,
    [string]$OutFile = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$rootDir = $PSScriptRoot
$ffmpeg = Join-Path $rootDir 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $rootDir 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Video)) { throw ('找不到视频: ' + $Video) }
$meta = $null; $metaPath = [IO.Path]::ChangeExtension($Video, '.meta.json')
if (Test-Path -LiteralPath $metaPath) { try { $meta = Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { } }
if ($Period -le 0 -and $meta -and $meta.params -and $meta.params.chunkSize -and $meta.params.interpMult -and [double]$meta.params.interpMult -gt 1.0001) {
    $Period = [int][math]::Round([double]$meta.params.chunkSize * [double]$meta.params.interpMult)
}
$probe = & $ffprobe -v error -select_streams v:0 -show_entries stream=width,height,r_frame_rate,avg_frame_rate,nb_frames,duration -of json $Video 2>$null | Out-String | ConvertFrom-Json
$vs = $probe.streams[0]; $fpsTxt = [string]$vs.r_frame_rate; $fps = 30.0
if ($fpsTxt -match '^(\d+(?:\.\d+)?)/(\d+(?:\.\d+)?)$' -and [double]$Matches[2] -gt 0) { $fps = [double]$Matches[1] / [double]$Matches[2] }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('chair_qa_' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$yfile = 'yavg.txt'; $ok = $false
try {
    Push-Location -LiteralPath $tmp
    try {
        $vfc = 'scale=192:-2,format=yuv420p,tblend=all_mode=difference,signalstats,metadata=print:key=lavfi.signalstats.YAVG:file=' + $yfile
        & $ffmpeg -y -v error -hwaccel cuda -i $Video -an -vf $vfc -f null - 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $yfile)) { $ok = $true }
    } catch { }
    if (-not $ok) {
        $vfc2 = 'scale=192:-2,format=yuv420p,tblend=all_mode=difference,signalstats,metadata=print:key=lavfi.signalstats.YAVG:file=' + $yfile
        & $ffmpeg -y -v error -i $Video -an -vf $vfc2 -f null - 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $yfile)) { throw 'ffmpeg 节拍分析失败' }
    }
    $lines = @(Get-Content -LiteralPath $yfile -Encoding UTF8 -ErrorAction Stop)
    Pop-Location
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
$diffs = New-Object System.Collections.Generic.List[double]
foreach ($ln in $lines) { if ($ln -match '^lavfi\.signalstats\.YAVG=([-\d\.eE+]+)') { $diffs.Add([double]$Matches[1]) } }
$n = $diffs.Count
if ($n -eq 0) { throw '没有解析到帧间差异数据' }
$sum = 0.0; foreach ($d in $diffs) { $sum += $d }; $mean = $sum / $n
$sorted = @($diffs | Sort-Object)
$median = [double]$sorted[[int][math]::Floor($n / 2)]
$p10 = [double]$sorted[[int][math]::Floor($n * 0.10)]; $p90 = [double]$sorted[[int][math]::Floor([math]::Min($n - 1, $n * 0.90))]
# 连续低差异段（疑似冻结/重复帧）
$runs = @(); $i = 0
while ($i -lt $n) {
    if ($diffs[$i] -lt $FreezeThreshold) {
        $j = $i; while ($j + 1 -lt $n -and $diffs[$j + 1] -lt $FreezeThreshold) { $j++ }
        $frameSpan = ($j - $i + 1) + 1
        if ($frameSpan -ge $FreezeMinFrames) {
            $segSum = 0.0; for ($k = $i; $k -le $j; $k++) { $segSum += $diffs[$k] }
            $runs += [ordered]@{ startFrame=$i; endFrame=($j + 1); frames=$frameSpan; startSec=[math]::Round($i / $fps, 3); endSec=[math]::Round(($j + 1) / $fps, 3); meanDiff=[math]::Round($segSum / ($j - $i + 1), 4) }
        }
        $i = $j + 1
    } else { $i++ }
}
# 分块边界统计：transition index (k*Period - 1) 是第 k 块开头前的交界
$boundary = [ordered]@{ enabled=($Period -gt 0); period=$Period; boundaryCount=0; boundaryMean=0.0; interiorMean=0.0; ratio=1.0; anomalies=@() }
if ($Period -gt 0 -and $Period -lt $n) {
    $bsum = 0.0; $bc = 0; $isum = 0.0; $ic = 0; $an = @()
    for ($idx = 0; $idx -lt $n; $idx++) {
        if ((($idx + 1) % $Period) -eq 0) { $bsum += $diffs[$idx]; $bc++; if ($diffs[$idx] -lt $median * 0.45) { $an += [ordered]@{ frame=$idx; sec=[math]::Round($idx / $fps, 3); diff=[math]::Round($diffs[$idx], 4) } } }
        else { $isum += $diffs[$idx]; $ic++ }
    }
    $bmean = 0.0; $imean = 0.0; if ($bc -gt 0) { $bmean = $bsum / $bc }; if ($ic -gt 0) { $imean = $isum / $ic }
    $ratio = 1.0; if ($imean -gt 0.0001) { $ratio = $bmean / $imean }
    $boundary.boundaryCount = $bc; $boundary.boundaryMean = [math]::Round($bmean, 4); $boundary.interiorMean = [math]::Round($imean, 4); $boundary.ratio = [math]::Round($ratio, 3); $boundary.anomalies = @($an | Select-Object -First 30)
}
$warn = ($runs.Count -gt 0) -or ($boundary.enabled -and $boundary.boundaryCount -gt 0 -and $boundary.ratio -lt 0.55 -and @($boundary.anomalies).Count -gt [math]::Max(2, $boundary.boundaryCount * 0.08))
$res = [ordered]@{
    schema = 'chair.qa.v1'; video = $Video; analyzedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss');
    videoInfo = [ordered]@{ width=[int]$vs.width; height=[int]$vs.height; fps=$fpsTxt; frames=($n + 1) };
    diff = [ordered]@{ mean=[math]::Round($mean,4); median=[math]::Round($median,4); p10=[math]::Round($p10,4); p90=[math]::Round($p90,4) };
    freeze = [ordered]@{ threshold=$FreezeThreshold; minFrames=$FreezeMinFrames; runCount=$runs.Count; runs=@($runs | Select-Object -First 50) };
    boundary = $boundary; cadenceWarning = [bool]$warn; note = '节拍分析基于帧间亮度差；静止/黑场画面会产生合法的低差异段，静帧不等于坏帧'
}
$jsonText = $res | ConvertTo-Json -Depth 6
if ($OutFile) { [IO.File]::WriteAllText($OutFile, $jsonText, (New-Object System.Text.UTF8Encoding($false))) }
if ($Json) { $jsonText } else {
    'QA ' + ([IO.Path]::GetFileName($Video)) + '  帧=' + ($n + 1) + '  diff均值=' + $res.diff.mean + ' 中位=' + $res.diff.median
    '疑似冻结段(>= ' + $FreezeMinFrames + ' 帧, diff<' + $FreezeThreshold + '): ' + $runs.Count
    if ($boundary.enabled) { '分块边界: 周期=' + $Period + ' 边界均值=' + $boundary.boundaryMean + ' 内部均值=' + $boundary.interiorMean + ' 比值=' + $boundary.ratio + ' 异常点=' + @($boundary.anomalies).Count }
    '节拍警告: ' + $res.cadenceWarning
}