param(
    [string]$Directory = 'E:\Video\Complete',
    [string]$OutFile = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$root = $PSScriptRoot
$ffprobe = Join-Path $root 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Directory)) { throw ('目录不存在: ' + $Directory) }
$exts = @('.mp4','.mkv','.mov','.webm','.m4v','.avi','.ts','.m2ts')
$files = @(Get-ChildItem -LiteralPath $Directory -Recurse -File | Where-Object { $exts -contains $_.Extension.ToLower() } | Sort-Object Name)
$rows = @()
foreach ($f in $files) {
    $v = $null; $a = $null; $fmt = $null; $err = ''
    try {
        $p = (& $ffprobe -v error -show_entries 'format=duration,size,bit_rate:stream=index,codec_type,codec_name,width,height,r_frame_rate,avg_frame_rate,nb_frames,duration,bit_rate,pix_fmt:stream_tags=encoder:stream_disposition=attached_pic' -of json $f.FullName 2>$null | Out-String | ConvertFrom-Json)
        $fmt = $p.format
        $vs = @($p.streams | Where-Object { $_.codec_type -eq 'video' -and -not ($_.disposition -and $_.disposition.attached_pic -eq 1) })
        if ($vs.Count -gt 0) { $v = $vs[0] }
        $as = @($p.streams | Where-Object { $_.codec_type -eq 'audio' })
        if ($as.Count -gt 0) { $a = $as[0] }
    } catch { $err = $_.Exception.Message }
    if (-not $v) { $rows += [ordered]@{ name=$f.Name; path=$f.FullName; error=if ($err) { $err } else { 'no video stream' } }; continue }
    $fps = 0.0; $fpsTxt = [string]$v.r_frame_rate; if ($fpsTxt -match '^(\d+)/(\d+)$') { if ([double]$Matches[2] -gt 0) { $fps = [math]::Round([double]$Matches[1]/[double]$Matches[2],3) } }
    $vdur = if ($v.duration) { [double]$v.duration } else { [double]$fmt.duration }
    $adur = if ($a -and $a.duration) { [double]$a.duration } else { 0.0 }
    $audDelta = if ($a) { [math]::Round($adur - $vdur,3) } else { 0.0 }
    $frames = if ($v.nb_frames) { [long]$v.nb_frames } else { 0 }
    $enc = ''; if ($v.tags -and $v.tags.encoder) { $enc = [string]$v.tags.encoder }
    $metaPath = [IO.Path]::ChangeExtension($f.FullName, '.meta.json')
    $hasMeta = Test-Path -LiteralPath $metaPath
    $meta = $null; if ($hasMeta) { try { $meta = Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { } }
    $flags = @()
    if (-not $hasMeta) { $flags += 'no_meta' }
    if ($a -and [math]::Abs($audDelta) -gt 0.4) { if ($audDelta -gt 0) { $flags += 'audio_longer' } else { $flags += 'video_longer' } }
    if ($v.width -and $v.height -and $v.width -ne $v.height -and ($v.width -gt 4096 -or $v.height -gt 4096)) { $flags += 'over_4096' }
    if ($frames -gt 0 -and $vdur -gt 0.5) { $calc = [math]::Round($frames / $vdur, 2); if ([math]::Abs($calc - $fps) -gt 0.05 -and $fps -gt 0) { $flags += 'fps_duration_mismatch' } }
    if ($f.Name -match 'BAD|加速版|误按|待修|坏') { $flags += 'name_marked_bad' }
    $chunkNote = ''; if ($meta -and $meta.params -and $meta.params.chunkSize) { $chunkNote = ('chunk=' + $meta.params.chunkSize + ' interpMult=' + $meta.params.interpMult) }
    $qaNote = ''; if ($hasMeta -and $meta.qa -and $meta.qa.cadenceWarning -ne $null) { $qaNote = 'qa_attached=true' }
    $rows += [ordered]@{ name=$f.Name; path=$f.FullName; sizeMB=[math]::Round($f.Length/1MB,1); width=[int]$v.width; height=[int]$v.height; fps=$fps; frames=$frames; vdur=[math]::Round($vdur,3); adur=[math]::Round($adur,3); audioDelta=$audDelta; vcodec=[string]$v.codec_name; encoder=$enc; hasMeta=$hasMeta; metaParams=$chunkNote; flags=@($flags) }
}
$ok = @($rows | Where-Object { -not $_.error })
$errs = @($rows | Where-Object { $_.error })
$flagCounts = [ordered]@{}
foreach ($r in $ok) { foreach ($fl in @($r.flags)) { if ($flagCounts.Contains($fl)) { $flagCounts[$fl]++ } else { $flagCounts[$fl] = 1 } } }
$summary = [ordered]@{ schema='chair.legacy_scan.v1'; directory=$Directory; scannedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); total=$rows.Count; probed=$ok.Count; errors=$errs.Count; flagCounts=$flagCounts; items=$rows }
if ($OutFile) {
    $md = @(); $md += '# 旧成片补跑评估（chair_legacy_scan）'; $md += ''; $md += ('- 扫描目录：' + $Directory); $md += ('- 时间：' + $summary.scannedAt); $md += ('- 视频文件：' + $summary.total + '（探测成功 ' + $summary.probed + '，失败 ' + $summary.errors + '）'); $md += ('- 风险标记：' + (($flagCounts.Keys | ForEach-Object { $_ + '=' + $flagCounts[$_] }) -join '，')); $md += ''; $md += '## 需要人工关注的条目'; $md += ''; $md += '| 文件 | 时长(s) | 帧数 | 帧率 | 音轨差(s) | 标记 |'; $md += '|---|---|---|---|---|---|'
    $att = @($ok | Where-Object { @($_.flags | Where-Object { $_ -ne 'no_meta' }).Count -gt 0 })
    if ($att.Count -eq 0) { $md += '（无音画时长差、超 4096 或坏名标记）' }
    foreach ($r in $att) { $md += ('| ' + $r.name + ' | ' + $r.vdur + ' | ' + $r.frames + ' | ' + $r.fps + ' | ' + $r.audioDelta + ' | ' + (@($r.flags) -join ', ') + ' |') }
    $md += ''; $md += '## 全部文件'; $md += ''; $md += '| 文件 | 分辨率 | 帧率 | 帧数 | 时长(s) | 标记 |'; $md += '|---|---|---|---|---|---|'
    foreach ($r in $ok) { $md += ('| ' + $r.name + ' | ' + $r.width + 'x' + $r.height + ' | ' + $r.fps + ' | ' + $r.frames + ' | ' + $r.vdur + ' | ' + (@($r.flags) -join ', ') + ' |') }
    if ($errs.Count -gt 0) { $md += ''; $md += '## 探测失败'; foreach ($e in $errs) { $md += ('- ' + $e.name + ': ' + $e.error) } }
    $md -join "`r`n" | Out-File -FilePath $OutFile -Encoding UTF8
}
if ($Json) { $summary | ConvertTo-Json -Depth 6 } elseif ($OutFile) { 'SCANNED ' + $summary.total + ' tagged=' + (($flagCounts.Keys | ForEach-Object { $_ + '=' + $flagCounts[$_] }) -join ',') } else { 'SCANNED ' + $summary.total + ' errors=' + $summary.errors }