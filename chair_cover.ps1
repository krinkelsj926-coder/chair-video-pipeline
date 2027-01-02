param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir = '',
    [string]$Base = '',
    [string]$Title = '',
    [string]$Badge = '',
    [double]$Time = -1,
    [int]$MaxWidth = 1600,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
Add-Type -AssemblyName System.Drawing
$rootDir = $PSScriptRoot
$ffmpeg = Join-Path $rootDir 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $rootDir 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Video)) { throw ('找不到视频: ' + $Video) }
if (-not $OutDir) { $OutDir = Split-Path -Parent $Video }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
if (-not $Base) { $Base = [IO.Path]::GetFileNameWithoutExtension($Video) }
$probe = & $ffprobe -v error -select_streams v:0 -show_entries stream=width,height,r_frame_rate,duration,color_transfer,color_space,pix_fmt -show_entries format=duration -of json $Video 2>$null | Out-String | ConvertFrom-Json
if (-not $probe -or -not $probe.streams -or $probe.streams.Count -lt 1) { throw 'ffprobe 读不到视频流' }
$vs = $probe.streams[0]; $vw = [int]$vs.width; $vh = [int]$vs.height; $vfr = [string]$vs.r_frame_rate
$vdur = 0.0; if ($vs.duration) { $vdur = [double]$vs.duration } elseif ($probe.format.duration) { $vdur = [double]$probe.format.duration }
if ($vdur -le 0) { throw '视频时长无效' }
# 严格 Hi-Res 判定：真无损 + PCM≥96k/24bit 或 DSD + 实测 >24k 频段有真实内容（拒绝低采样源升频/AAC 假冒）
$isHiRes = $false
$aprobeAll = & $ffprobe -v error -select_streams a -show_entries stream=index,codec_name,sample_rate,bits_per_raw_sample,bits_per_sample,channels -of json $Video 2>$null | Out-String | ConvertFrom-Json
if ($aprobeAll -and $aprobeAll.streams) {
    $ai = 0
    foreach ($as in $aprobeAll.streams) {
        $acodec = ([string]$as.codec_name).ToLowerInvariant(); $asr = 0; $abits = 0
        try { $asr = [int]$as.sample_rate } catch {}
        try { $abits = [int]$as.bits_per_raw_sample } catch {}
        if ($abits -le 0) { try { $abits = [int]$as.bits_per_sample } catch {} }
        $isDsd = ($acodec -match '^dsd_')
        $isLossless = ($acodec -match '^(flac|alac|pcm_|wv|wavpack|ape|tta|tak|truehd|dts)') -or $isDsd
        $fmtOk = (($isDsd -and $asr -ge 2822400) -or ($isLossless -and -not $isDsd -and $asr -ge 96000 -and $abits -ge 24))
        if ($fmtOk) {
            $hfMean = $null; $fullMean = $null
            $eapPrev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try {
                $vdAll = & $ffmpeg -hide_banner -nostats -i $Video -vn -map ('0:a:' + [string]$ai) -af 'volumedetect' -f null - 2>&1
                foreach ($ln in $vdAll) { if ("$ln" -match 'mean_volume:\s+(-?[\d.]+)\s+dB') { $fullMean = [double]$matches[1] } }
                $vdHf = & $ffmpeg -hide_banner -nostats -i $Video -vn -map ('0:a:' + [string]$ai) -af 'aresample=192000,highpass=f=24000:poles=2,highpass=f=24000:poles=2,volumedetect' -f null - 2>&1
                foreach ($ln in $vdHf) { if ("$ln" -match 'mean_volume:\s+(-?[\d.]+)\s+dB') { $hfMean = [double]$matches[1] } }
            } catch {} finally { $ErrorActionPreference = $eapPrev }
            if ($null -ne $hfMean -and $null -ne $fullMean -and $hfMean -gt -85.0 -and (($hfMean - $fullMean) -gt -60.0)) { $isHiRes = $true; break }
        }
        $ai++
    }
}
$isHdr = ([string]$vs.color_transfer -match 'smpte2084|arib-std-b67')
$fpsNum = 0; if ($vfr -match '^(\d+(?:\.\d+)?)') { $fpsNum = [int][math]::Round([double]$Matches[1]) }
$longSide = [math]::Max($vw, $vh); $shortSide = [math]::Min($vw, $vh)
$is4k = ($longSide -ge 3800 -or $shortSide -ge 2000)
$resTag = if ($longSide -ge 7000) { '8K' } elseif ($longSide -ge 5000) { '6K' } elseif ($is4k) { '4K' } elseif ($longSide -ge 2500) { '2K' } else { 'FHD' }
$autoBadge = (-not $Badge)
if (-not $Title) {
    $Title = ($Base -replace '_(120fps|60fps|30fps|post|4k120fps|4k60fps|4k)$','') -replace '[_-]+',' ' -replace '\s+',' '
    $Title = $Title.Trim(); if ($Title.Length -gt 40) { $Title = $Title.Substring(0,40) + '...' }
}
if ($autoBadge) { $Badge = ($resTag + ' ' + [string]$fpsNum + 'FPS') }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('chair_cover_' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
function Get-Sharpness([string]$jpg) {
    $bmp = New-Object System.Drawing.Bitmap $jpg
    try {
        $step = [math]::Max(2, [int]([math]::Sqrt($bmp.Width * $bmp.Height / 9000.0)))
        $w = $bmp.Width; $h = $bmp.Height
        $sum = 0.0; $cnt = 0; $sumSq = 0.0; $edge = 0.0; $ec = 0; $bottomCnt = 0; $textCnt = 0; $bottomY = $h * 0.68
        $tlEdge = 0.0; $tlCnt = 0; $blEdge = 0.0; $blCnt = 0; $tlX = $w * 0.38; $tlY = $h * 0.34; $blX = $w * 0.58; $blY = $h * 0.70
        for ($y = $step; $y -lt ($h - $step); $y += $step) {
            for ($x = $step; $x -lt ($w - $step); $x += $step) {
                $c = $bmp.GetPixel($x, $y); $l = 0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B
                $l1 = $bmp.GetPixel($x - $step, $y); $l2 = $bmp.GetPixel($x + $step, $y); $l3 = $bmp.GetPixel($x, $y - $step); $l4 = $bmp.GetPixel($x, $y + $step)
                $a = 0.299 * $l1.R + 0.587 * $l1.G + 0.114 * $l1.B; $b = 0.299 * $l2.R + 0.587 * $l2.G + 0.114 * $l2.B; $d = 0.299 * $l3.R + 0.587 * $l3.G + 0.114 * $l3.B; $e = 0.299 * $l4.R + 0.587 * $l4.G + 0.114 * $l4.B
                $eVal = [math]::Abs(4.0 * $l - $a - $b - $d - $e); $edge += $eVal; $ec++
                if ($x -lt $tlX -and $y -lt $tlY) { $tlEdge += $eVal; $tlCnt++ }
                if ($x -lt $blX -and $y -gt $blY) { $blEdge += $eVal; $blCnt++ }
                if ($y -gt $bottomY) { $bottomCnt++; $mn = [math]::Min([math]::Min($a,$b),[math]::Min($d,$e)); if ($l -gt 200 -and $mn -lt 95) { $textCnt++ } }
                $sum += $l; $sumSq += $l * $l; $cnt++
            }
        }
        $mean = $sum / [math]::Max($cnt, 1); $var = [math]::Max(0.0, $sumSq / [math]::Max($cnt, 1) - $mean * $mean)
        $textRatio = $textCnt / [double][math]::Max($bottomCnt, 1)
        return @{ Mean=$mean; Std=[math]::Sqrt($var); Edge=($edge / [math]::Max($ec, 1)); TextRatio=$textRatio; TopLeft=($tlEdge / [math]::Max($tlCnt, 1)); BottomLeft=($blEdge / [math]::Max($blCnt, 1)) }
    } finally { $bmp.Dispose() }
}
$best = $null; $bestScore = -1.0
if ($Time -ge 0) { $times = @($Time) } else { $times = @(($vdur * 0.08), ($vdur * 0.18), ($vdur * 0.30), ($vdur * 0.42), ($vdur * 0.54), ($vdur * 0.66), ($vdur * 0.78), ($vdur * 0.88)) | ForEach-Object { [math]::Round($_, 3) }; if ($vdur -lt 2.0) { $times = @(0.0) + $times } }
$idx = 0
foreach ($t in $times) {
    $idx++; $thumb = Join-Path $tmp ('cand_' + $idx + '.jpg')
    $args = @('-y','-v','error','-strict','unofficial','-ss',([string]$t),'-i',$Video,'-frames:v','1','-vf','scale=480:-2','-q:v','3',$thumb)
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'; try { & $ffmpeg @args 2>$null | Out-Null } catch { } finally { $ErrorActionPreference = $oldEap }
    if (-not (Test-Path -LiteralPath $thumb)) { continue }
    try { $m = Get-Sharpness $thumb } catch { continue }
    if ($Time -lt 0 -and ($m.Mean -lt 6 -or $m.Mean -gt 238 -or $m.Std -lt 8)) { continue }
    $exposureFactor = 1.0 - ([math]::Abs($m.Mean - 128.0) / 300.0)
    $subPenalty = [math]::Min(0.92, [double]$m.TextRatio * 9.0)
    $quietPenalty = 1.0 - [math]::Min(0.35, ([double]$m.TopLeft / 18.0) * 0.35) - [math]::Min(0.30, ([double]$m.BottomLeft / 18.0) * 0.30)
    $score = $m.Edge * $exposureFactor * (1.0 - $subPenalty) * $quietPenalty
    if ($Time -ge 0) { $score = 999999.0 }
    if ($score -gt $bestScore) { $bestScore = $score; $best = @{ Time=$t; Score=$score; Mean=$m.Mean; Std=$m.Std; Edge=$m.Edge; TextRatio=$m.TextRatio; TopLeft=$m.TopLeft; BottomLeft=$m.BottomLeft } }
}
if (-not $best) { throw '没有找到合适的封面帧（可能全是黑屏/过暗）' }
$frameJpg = Join-Path $tmp 'chosen.jpg'
$oldEap2 = $ErrorActionPreference; $ErrorActionPreference = 'Continue'; try { & $ffmpeg -y -v error -strict unofficial -ss ([string]$best.Time) -i $Video -frames:v 1 -vf ("scale='min(" + $MaxWidth + ",iw)':-2") -q:v 2 $frameJpg 2>$null | Out-Null } catch { } finally { $ErrorActionPreference = $oldEap2 }
if (-not (Test-Path -LiteralPath $frameJpg)) { throw '抽封面帧失败' }
# ---- GDI+ helpers: gold gradient badges ----
function New-RRPath([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [float]($r * 2); if ($d -gt $w) { $d = $w }; if ($d -gt $h) { $d = $h }
    $p.AddArc($x, $y, $d, $d, 180, 90)
    $p.AddArc([float]($x + $w - $d), $y, $d, $d, 270, 90)
    $p.AddArc([float]($x + $w - $d), [float]($y + $h - $d), $d, $d, 0, 90)
    $p.AddArc($x, [float]($y + $h - $d), $d, $d, 90, 90)
    $p.CloseFigure(); return $p
}
function Draw-OutlinedText($gfx, [string]$text, [System.Drawing.Font]$font, [float]$x, [float]$y, [float]$sc, [int]$rf=250, [int]$gf=250, [int]$bf=250) {
    $fmt = New-Object System.Drawing.StringFormat
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddString($text, $font.FontFamily, [int]$font.Style, $font.Size, (New-Object System.Drawing.PointF 0, 0), $fmt)
    $m = New-Object System.Drawing.Drawing2D.Matrix
    $m.Translate([float]$x, [float]$y)
    $path.Transform($m)
    $penW = [float][math]::Max(2.0, 4.5 * $sc)
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(235, 0, 0, 0), $penW)
    $pen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
    $gfx.DrawPath($pen, $path); $pen.Dispose()
    $br = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(252, $rf, $gf, $bf))
    $gfx.FillPath($br, $path); $br.Dispose(); $path.Dispose()
}
function Get-TitleLines($gfx, [string]$text, [System.Drawing.Font]$font, [float]$maxWidth, [int]$maxLines=2) {
    $lines = New-Object System.Collections.ArrayList; $cur = ''
    foreach ($ch in $text.ToCharArray()) {
        $test = $cur + [string]$ch
        if ($cur.Length -gt 0 -and $gfx.MeasureString($test, $font).Width -gt $maxWidth) {
            [void]$lines.Add($cur.TrimEnd()); $cur = [string]$ch
        } else { $cur = $test }
    }
    if ($cur.Trim().Length -gt 0) { [void]$lines.Add($cur.TrimEnd()) }
    if ($lines.Count -le $maxLines) { return @($lines) }
    $kept = @($lines[0..($maxLines - 1)]); $last = [string]$kept[$maxLines - 1]
    while ($last.Length -gt 2 -and $gfx.MeasureString(($last + '…'), $font).Width -gt $maxWidth) { $last = $last.Substring(0, $last.Length - 1) }
    $kept[$maxLines - 1] = $last.TrimEnd() + '…'
    return @($kept)
}
function Draw-GoldText($gfx, [string]$text, [System.Drawing.Font]$font, [float]$x, [float]$y, [float]$sc) {
    $fmt = New-Object System.Drawing.StringFormat
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddString($text, $font.FontFamily, [int]$font.Style, $font.Size, (New-Object System.Drawing.PointF 0, 0), $fmt)
    $b = $path.GetBounds()
    $m = New-Object System.Drawing.Drawing2D.Matrix; $m.Translate([float]($x - $b.X), [float]($y - $b.Y)); $path.Transform($m)
    $b2 = $path.GetBounds()
    $sh = New-Object System.Drawing.Drawing2D.Matrix; $sh.Translate([float](3 * $sc), [float](4 * $sc)); $shPath = $path.Clone(); $shPath.Transform($sh)
    $sb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(200, 0, 0, 0)); $gfx.FillPath($sb, $shPath); $sb.Dispose(); $shPath.Dispose()
    $gr = New-Object System.Drawing.Drawing2D.LinearGradientBrush $b2, ([System.Drawing.Color]::FromArgb(255, 255, 250, 205)), ([System.Drawing.Color]::FromArgb(255, 196, 128, 8)), ([System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
    $cb = New-Object System.Drawing.Drawing2D.ColorBlend 3; $cb.Colors = @([System.Drawing.Color]::FromArgb(255, 255, 248, 190), [System.Drawing.Color]::FromArgb(255, 255, 214, 70), [System.Drawing.Color]::FromArgb(255, 190, 120, 8)); $cb.Positions = @(0.0, 0.48, 1.0); $gr.InterpolationColors = $cb
    $gfx.FillPath($gr, $path); $gr.Dispose()
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 105, 65, 0)), ([float]([math]::Max(1.2, 2.0 * $sc)))
    $gfx.DrawPath($pen, $path); $pen.Dispose()
    $res = @{ W = [float]$b2.Width; H = [float]$b2.Height }
    $path.Dispose(); return $res
}
function Draw-GoldLockup($gfx, [string]$resText, [string]$fpsText, [float]$x, [float]$y, [float]$sc) {
    $bigPx = [float]([math]::Max(24.0, 64.0 * $sc))
    $fontBig = New-Object System.Drawing.Font('Arial', $bigPx, ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel))
    $r = Draw-GoldText $gfx $resText $fontBig $x $y $sc
    $fontFps = New-Object System.Drawing.Font('Arial', [float]([math]::Max(15.0, 33.0 * $sc)), ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel))
    $fsz = $gfx.MeasureString($fpsText, $fontFps)
    $boxW = [math]::Max([float]$r.W, [float]($fsz.Width + 26 * $sc)); $boxH = [float]([math]::Max(34.0, $fsz.Height + 12 * $sc))
    $boxX = [float]$x; $boxY = [float]($y + $r.H + 6 * $sc)
    $rp = New-RRPath $boxX $boxY $boxW $boxH ([float](6 * $sc))
    $gr = New-Object System.Drawing.Drawing2D.LinearGradientBrush (New-Object System.Drawing.RectangleF $boxX, $boxY, $boxW, $boxH), ([System.Drawing.Color]::FromArgb(255, 255, 235, 120)), ([System.Drawing.Color]::FromArgb(255, 242, 178, 10)), ([System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
    $gfx.FillPath($gr, $rp); $gr.Dispose()
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 120, 80, 0)), ([float]([math]::Max(1.0, 1.8 * $sc))); $gfx.DrawPath($pen, $rp); $pen.Dispose()
    $tb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 16, 12, 4))
    $tx = [float]($boxX + ($boxW - $fsz.Width) / 2.0); $ty = [float]($boxY + ($boxH - $fsz.Height) / 2.0)
    $gfx.DrawString($fpsText, $fontFps, $tb, $tx, $ty)
    $tb.Dispose(); $rp.Dispose(); $fontBig.Dispose(); $fontFps.Dispose()
    return @{ W = $boxW; H = [float]($r.H + 6 * $sc + $boxH) }
}
$img = [System.Drawing.Image]::FromFile($frameJpg)
try {
    $cw = $img.Width; $ch = $img.Height
    $bmp = New-Object System.Drawing.Bitmap $cw, $ch, ([System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $g.DrawImage($img, 0, 0, $cw, $ch)
    $scale = $cw / 1280.0
    $pad = [int](26 * $scale)
    $badgeDir = Join-Path $rootDir 'assets\badges'
    $badgeH = [int]([math]::Min($ch * 0.23, 176.0)); if ($badgeH -lt 52) { $badgeH = 52 }
    $assetFile = ''; $assetOnLight = $false; $extraFpsText = ''; $drawLockup = $false
    if ($autoBadge) {
        if ($is4k -and $fpsNum -eq 120 -and -not $isHdr) { $assetFile = '4k_120_gold_t.png' }
        elseif ($is4k -and $isHdr) { $assetFile = '4k_hdr_ultrahd_t.png'; $assetOnLight = $true; if ($fpsNum -eq 120) { $extraFpsText = '120 FPS' } }
        elseif ($is4k) { $assetFile = '4k_uhd_gold_t.png'; if ($fpsNum -gt 0 -and $fpsNum -ne 120) { $extraFpsText = ([string]$fpsNum + ' FPS') } }
        else { $drawLockup = $true }
    } else { $drawLockup = $true }
    $badgeAssetPath = if ($assetFile) { Join-Path $badgeDir $assetFile } else { '' }
    if ($assetFile -and -not (Test-Path -LiteralPath $badgeAssetPath)) { $assetFile = ''; $drawLockup = $true }
    if ($drawLockup) {
        $plateTmpX = [float]$pad; $plateTmpY = [float]$pad
    }
    if ($assetFile) {
        $aimg = [System.Drawing.Image]::FromFile($badgeAssetPath)
        try {
            $aw = [int]($badgeH * $aimg.Width / $aimg.Height); $ax = $pad; $ay = $pad
            $pp = [int](10 * $scale)
            $rp = New-RRPath ([float]($ax - $pp)) ([float]($ay - $pp)) ([float]($aw + 2 * $pp)) ([float]($badgeH + 2 * $pp)) ([float](10 * $scale))
            if ($assetOnLight) { $pb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(215, 246, 243, 232)) } else { $pb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(130, 0, 0, 0)) }
            $g.FillPath($pb, $rp); $pb.Dispose(); $rp.Dispose()
            $g.DrawImage($aimg, $ax, $ay, $aw, $badgeH)
            $nextY = $ay + $badgeH + [int](14 * $scale)
        } finally { $aimg.Dispose() }
        if ($extraFpsText) {
            $fpsFont = New-Object System.Drawing.Font('Arial', [float]([math]::Max(15.0, 30.0 * $scale)), ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel))
            $fsz = $g.MeasureString($extraFpsText, $fpsFont)
            $fw = [int]($fsz.Width + 26 * $scale); $fh = [int]($fsz.Height + 10 * $scale); $fx = $pad; $fy = [int]$nextY
            $rp = New-RRPath ([float]$fx) ([float]$fy) ([float]$fw) ([float]$fh) ([float](6 * $scale))
            $gr = New-Object System.Drawing.Drawing2D.LinearGradientBrush (New-Object System.Drawing.RectangleF $fx, $fy, $fw, $fh), ([System.Drawing.Color]::FromArgb(255,255,235,120)), ([System.Drawing.Color]::FromArgb(255,242,178,10)), ([System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
            $g.FillPath($gr, $rp); $gr.Dispose()
            $tb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255,16,12,4)); $g.DrawString($extraFpsText, $fpsFont, $tb, [float]($fx + 13 * $scale), [float]($fy + 4 * $scale)); $tb.Dispose(); $rp.Dispose(); $fpsFont.Dispose()
        }
    } else {
        $resText = $resTag; $fpsText = ''
        if ($autoBadge) { $fpsText = ([string]$fpsNum + ' FPS') } else { $fpsText = $Badge }
        $probeFont = New-Object System.Drawing.Font('Arial', [float]([math]::Max(24.0, 64.0 * $scale)), ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel))
        $mw = $g.MeasureString($resText, $probeFont).Width; $probeFont.Dispose()
        $fontFpsProbe = New-Object System.Drawing.Font('Arial', [float]([math]::Max(15.0, 33.0 * $scale)), ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel))
        $fw2 = $g.MeasureString($fpsText, $fontFpsProbe).Width; $fontFpsProbe.Dispose()
        $plateW = [int]([math]::Max($mw + 14 * $scale, $fw2 + 44 * $scale) + 2 * 10 * $scale)
        $plateH = [int](([math]::Max(24.0, 64.0 * $scale)) + 6 * $scale + ([math]::Max(34.0, 33.0 * $scale + 12 * $scale)) + 2 * 10 * $scale)
        $rp = New-RRPath ([float]($pad - 10 * $scale)) ([float]($pad - 10 * $scale)) ([float]$plateW) ([float]$plateH) ([float](10 * $scale))
        $pb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(130, 0, 0, 0)); $g.FillPath($pb, $rp); $pb.Dispose(); $rp.Dispose()
        $null = Draw-GoldLockup $g $resText $fpsText ([float]$pad) ([float]$pad) ([float]$scale)
    }
    # 高解析度音频金标（仅当音轨本身满足条件时显示，避免 AAC 误标）
    if ($isHiRes) {
        $hrPath = Join-Path $badgeDir 'hires_audio_t.png'
        if (Test-Path -LiteralPath $hrPath) {
            $himg = [System.Drawing.Image]::FromFile($hrPath)
            try { $hh = [int]($badgeH * 0.78); $hw = [int]($hh * $himg.Width / $himg.Height); $hx = $cw - $pad - $hw; $hy = $pad; $g.DrawImage($himg, $hx, $hy, $hw, $hh) } finally { $himg.Dispose() }
        }
    }
    # 封面只保留画面与左上角金标（右下角留空给播放器时长角标）
    $outPath = Join-Path $OutDir ($Base + '_cover.jpg')
    $encJpg = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
    $ep = New-Object System.Drawing.Imaging.EncoderParameters 1
    $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter ([System.Drawing.Imaging.Encoder]::Quality, [long]94)
    $bmp.Save($outPath, $encJpg, $ep)
    $g.Dispose(); $bmp.Dispose()
} finally { $img.Dispose(); Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
$res = [ordered]@{ schema='chair.cover.v1'; video=$Video; cover=$outPath; time=[math]::Round($best.Time,3); textRatio=[math]::Round([double]$best.TextRatio,4); score=[math]::Round($best.Score,2); width=$cw; height=$ch; title=''; badge=$Badge }
if ($Json) { $res | ConvertTo-Json -Depth 4 } else { 'COVER ' + $outPath + ' t=' + $best.Time }