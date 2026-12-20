param(
    [Parameter(Mandatory=$true)][string]$Path,
    [switch]$Json,
    [string]$OutFile = ''
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
if (-not (Test-Path -LiteralPath $Path)) { Write-Error ("文件不存在: " + $Path); exit 2 }
$full = (Get-Item -LiteralPath $Path).FullName
$ffprobe = Join-Path $PSScriptRoot 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $ffprobe)) { Write-Error ("缺少 ffprobe: " + $ffprobe); exit 3 }
function To-Rate([string]$s) {
    if ($s -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0) { return [double]$Matches[1] / [double]$Matches[2] }
    $d = 0.0; if ([double]::TryParse($s, [ref]$d)) { return $d }
    return 0.0
}
function Num([object]$v) { if ($null -eq $v) { return 0.0 }; $d = 0.0; if ([double]::TryParse([string]$v, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }; return 0.0 }
$pj = & $ffprobe -v error -print_format json -show_format -show_streams $full 2>$null | Out-String | ConvertFrom-Json
if (-not $pj -or -not $pj.streams) { Write-Error 'ffprobe 读取失败'; exit 4 }
$all = @($pj.streams)
$v0 = @($all | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1)
if ($v0.Count -eq 0) { Write-Error '没有视频流'; exit 5 }
$v = $v0[0]
$audios = @($all | Where-Object { $_.codec_type -eq 'audio' })
$subs = @($all | Where-Object { $_.codec_type -eq 'subtitle' })
$w = [int]$v.width; $h = [int]$v.height
$fpsR = To-Rate ([string]$v.r_frame_rate); $fpsAvg = To-Rate ([string]$v.avg_frame_rate)
$fps = if ($fpsAvg -gt 0) { $fpsAvg } else { $fpsR }
$formatDur = Num $pj.format.duration
$videoDur = Num $v.duration
$frames = [int](Num $v.nb_frames)
$warnings = @()
$durEstimated = $false
if ($videoDur -le 0 -and $frames -gt 0 -and $fps -gt 0) { $videoDur = [double]$frames / $fps; $durEstimated = $true }
if ($videoDur -le 0) {
    # 与 ve.ps1 一致：视频流/帧数都缺失时，按视频包 PTS 求真实跨度
    try {
        $pkLines = @(& $ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,duration_time -of csv=p=0 $full 2>$null)
        $pkMin = [double]::PositiveInfinity; $pkMaxEnd = [double]::NegativeInfinity; $cnt = 0
        foreach ($ln in $pkLines) {
            $parts = ([string]$ln).Split(',')
            if ($parts.Length -lt 1 -or $parts[0] -notmatch '^-?\d') { continue }
            $pt = [double]$parts[0]; $pd = 0.0
            if ($parts.Length -ge 2 -and $parts[1] -match '^-?\d') { $pd = [double]$parts[1] }
            if ($pd -lt 0) { $pd = 0.0 }
            if ($pt -lt $pkMin) { $pkMin = $pt }
            if (($pt + $pd) -gt $pkMaxEnd) { $pkMaxEnd = $pt + $pd }
            $cnt++
        }
        if ($cnt -gt 0 -and $pkMaxEnd -gt $pkMin) { $videoDur = $pkMaxEnd - $pkMin; if ($frames -le 0) { $frames = $cnt } }
    } catch { }
}
if ($videoDur -le 0) { $videoDur = $formatDur }
$effFps = if ($videoDur -gt 0 -and $frames -gt 0) { [double]$frames / [double]$videoDur } else { $fps }
$isFourK = (($w -ge 3840 -or $h -ge 3840) -or ([math]::Min($w, $h) -ge 2160))
$longSide = [math]::Max($w, $h)
$sar = [string]$v.sample_aspect_ratio
if (-not $sar -or $sar -eq '0:1') { $sar = '1:1' }
$pix = [string]$v.pix_fmt
$bitDepth = 8
if ($pix -match '10') { $bitDepth = 10 } elseif ($pix -match '12') { $bitDepth = 12 }
$transfer = [string]$v.color_transfer
$isHdr = ($transfer -eq 'smpte2084' -or $transfer -eq 'arib-std-b67')
$formatBitrate = Num $pj.format.bit_rate
$videoBitrate = Num $v.bit_rate
$bitrate = if ($videoBitrate -gt 0) { $videoBitrate } else { $formatBitrate }
$bpp = 0.0; if ($bitrate -gt 0 -and $w -gt 0 -and $h -gt 0 -and $fps -gt 0) { $bpp = [double]$bitrate / ([double]$w * [double]$h * [double]$fps) }
$audioTracks = @()
foreach ($a in $audios) {
    $disp = $a.disposition
    $isDef = $false; if ($disp -and [int]$disp.default -eq 1) { $isDef = $true }
    $audioTracks += [ordered]@{ index=[int]$a.index; codec=[string]$a.codec_name; channels=[int]$a.channels; language=[string]$a.tags.language; title=[string]$a.tags.title; default=$isDef }
}
# ---- warnings ----
if ($formatDur -gt 0 -and $videoDur -gt 0 -and [math]::Abs($formatDur - $videoDur) -gt 0.15) { $warnings += ("容器时长 {0:F2}s 与视频流时长 {1:F2}s 相差 {2:F2}s（字幕/多轨可能拉长容器；本流程按视频流计时）" -f $formatDur, $videoDur, [math]::Abs($formatDur - $videoDur)) }
if ($fpsR -gt 0 -and $fpsAvg -gt 0 -and [math]::Abs($fpsR - $fpsAvg) / [math]::Max($fpsR, $fpsAvg) -gt 0.005) { $warnings += ("r_frame_rate {0:F3} 与 avg_frame_rate {1:F3} 不一致（VFR/容器元数据异常；本流程按有效帧率计算，输出可能变速，请先确认）" -f $fpsR, $fpsAvg) }
if ($fps -gt 120.01) { $warnings += ("源帧率 {0:F2}fps 高于常用目标 120fps，补帧逻辑不会降帧，建议先确认目标帧率" -f $fps) }
if ([math]::Abs($fps - [math]::Round($fps)) -gt 0.001 -and $fps -gt 0) { $warnings += ("源帧率非整数（{0:F3}fps）：24/30/50/60 常见源可正常处理，23.976 等分数帧率也按实际比例补帧" -f $fps) }
if ($longSide -gt 4096) { $warnings += ("分辨率 {0}x{1} 长边超过 4096：补帧前会自动预缩到 3840 级（成片分辨率会降低）" -f $w, $h) }
if ($sar -ne '1:1' -and $sar -ne '1/1') { $warnings += ("非方形像素 SAR={0}：流程会保留 SAR 写入成片，播放器不识别时可能变形" -f $sar) }
if ($isHdr) { $warnings += ("HDR 源（color_transfer={0}）：当前流程会色调映射并烘焙为 SDR bt709，HDR 高光会被压成 SDR 观感" -f $transfer) }
if ($bitDepth -gt 8) { $warnings += ("源为 {0}-bit（{1}）：当前编码输出为 8-bit，10-bit 色阶会被压到 8-bit" -f $bitDepth, $pix) }
if ($audios.Count -eq 0) { $warnings += '源没有音轨：成片将无人声/背景声' }
elseif ($audios.Count -gt 1) {
    $firstDef = if ($audioTracks.Count -gt 0 -and $audioTracks[0].default) { '第一条是默认轨' } else { '第一条不是默认轨' }
    $warnings += ("源含 {0} 条音轨（{1}）：当前只选默认音轨（无默认标记时取第一条），其余音轨不会进入成片；多音轨保留待后续升级" -f $audios.Count, $firstDef)
}
if ($subs.Count -gt 0) { $warnings += ("源含 {0} 条内嵌字幕轨：当前流程不会把字幕写入成片（软字幕/提取待后续升级）" -f $subs.Count) }
if ($isFourK -and $longSide -gt 4096) { }
if ($bpp -gt 0 -and $bpp -lt 0.030) { $warnings += ("码率偏低（约 {0:F2} Mbps，{1:F3} bit/像素）：源可能已有明显压缩损伤，建议只做轻量/中档降噪与轻度调色，超分无法凭空恢复细节" -f ($bitrate/1000000.0), $bpp) }
elseif ($bpp -gt 0 -and $bpp -lt 0.045) { $warnings += ("码率中等（约 {0:F2} Mbps，{1:F3} bit/像素）：可考虑轻档降噪；先对比关闭降噪的细节" -f ($bitrate/1000000.0), $bpp) }
# ---- recommendations ----
$targetFps = 120
if ($fps -gt 120.01) { $targetFps = [int][math]::Round($fps) }
$superRes = if ($isFourK) { 'none' } else { '2x' }
$denoise = if ($bpp -gt 0 -and $bpp -lt 0.030) { 'light' } elseif ($bpp -gt 0 -and $bpp -lt 0.045) { 'light' } else { 'none' }
$outW = if ($superRes -eq '2x') { $w * 2 } else { $w }; $outH = if ($superRes -eq '2x') { $h * 2 } else { $h }
if ($superRes -eq 'none' -and $longSide -gt 4096) { $outW = [int]([math]::Round($w * 3840.0 / $longSide)); $outH = [int]([math]::Round($h * 3840.0 / $longSide)) }
$reco = [ordered]@{
    targetFps = $targetFps
    superRes = $superRes
    denoise = $denoise
    color = 'none|soft|s-curve 按源观感三选一（默认不调色；偏灰/偏暗可试 soft，想要胶片感再选 s-curve）'
    encMode = 'preview'
    outputEstimate = ("{0}x{1} @ {2}fps" -f $outW, $outH, $targetFps)
    note = if ($isFourK) { '4K 级源不超分，保持原生分辨率，避免 8K 级无效放大' } else { '非 4K 源默认 2x 超分到 4K 档；素材特别差时可降档' }
}
$report = [ordered]@{
    schema = 'chair.preflight.v1'
    generatedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    path = $full
    sizeMB = [math]::Round((Get-Item -LiteralPath $full).Length / 1MB, 2)
    container = [ordered]@{ format=[string]$pj.format.format_name; duration=[math]::Round($formatDur, 3); bitrateMbps=[math]::Round($formatBitrate/1000000.0, 2) }
    video = [ordered]@{ codec=[string]$v.codec_name; width=$w; height=$h; fpsR=[math]::Round($fpsR, 3); fpsAvg=[math]::Round($fpsAvg, 3); fpsEffective=[math]::Round($effFps, 3); frames=$frames; duration=[math]::Round($videoDur, 3); durationEstimated=$durEstimated; pixFmt=$pix; bitDepth=$bitDepth; hdr=$isHdr; colorTransfer=$transfer; sar=$sar; bitrateMbps=[math]::Round($bitrate/1000000.0, 2); bitsPerPixel=[math]::Round($bpp, 4) }
    audio = [ordered]@{ count=$audios.Count; tracks=$audioTracks }
    subtitles = $subs.Count
    isFourK = $isFourK
    recommended = $reco
    warnings = $warnings
}
$jsonText = ($report | ConvertTo-Json -Depth 8)
if ($OutFile) { [IO.File]::WriteAllText($OutFile, $jsonText, (New-Object System.Text.UTF8Encoding($false))) }
if ($Json) { $jsonText; exit 0 }
$nl = [string][char]10
$lines = @()
$lines += ("[PREFLIGHT] {0}" -f $full)
$lines += ("  容器: {0}  {1:F2}s  {2:F2} Mbps" -f $pj.format.format_name, $formatDur, ($formatBitrate/1000000.0))
$lines += ("  视频: {0}x{1} @ {2:F3}fps（avg {3:F3} / r {4:F3}）{5} 帧  {6:F2}s  {7}  {8}-bit  {9:F2} Mbps  {10:F4} bpp" -f $w, $h, $effFps, $fpsAvg, $fpsR, $frames, $videoDur, $pix, $bitDepth, ($bitrate/1000000.0), $bpp)
$lines += ("  音频: {0} 条  字幕: {1} 条" -f $audios.Count, $subs.Count)
$lines += ("  建议: {0}  SuperRes={1}  Denoise={2}  EncMode={3}" -f $reco.outputEstimate, $reco.superRes, $reco.denoise, $reco.encMode)
$lines += ("        {0}" -f $reco.note)
$lines += ("        调色: {0}" -f $reco.color)
if ($warnings.Count -gt 0) { $lines += '  警告:'; foreach ($wn in $warnings) { $lines += ('   [!] ' + $wn) } } else { $lines += '  警告: 无' }
$outText = $lines -join $nl
if ($OutFile -and $Json) { }
$outText
