param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir = '',
    [int]$MaxWidth = 320,
    [double]$Start = 0,
    [double]$Seconds = 0,
    [double]$BlackY = 18,
    [double]$FreezeDiff = 0.12,
    [int]$FreezeFrames = 4,
    [double]$SceneThreshold = 18,
    [int]$MaxSuspects = 12,
    [switch]$NoContactSheet,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$root = $PSScriptRoot
$ffmpeg = Join-Path $root 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $root 'tools\ffmpeg\ffprobe.exe'
$inv = [System.Globalization.CultureInfo]::InvariantCulture
function Fmt([double]$v,[string]$f='0.###') { return $v.ToString($f, $inv) }
function Median([double[]]$a) { if ($a.Count -eq 0) { return 0.0 }; $s = @($a | Sort-Object); $n = $s.Count; if ($n % 2 -eq 1) { return [double]$s[[int][math]::Floor($n/2)] }; return ([double]$s[$n/2 - 1] + [double]$s[$n/2]) / 2.0 }
function Stats([double[]]$a) {
    if ($a.Count -eq 0) { return @{ min=0.0; max=0.0; mean=0.0; median=0.0; p10=0.0; p90=0.0; mad=0.0 } }
    $n = $a.Count; $sum = 0.0; foreach ($x in $a) { $sum += $x }; $mean = $sum / $n
    $s = @($a | Sort-Object); $med = Median $a; $dev = New-Object double[] $n; for ($i=0; $i -lt $n; $i++) { $dev[$i] = [math]::Abs($a[$i] - $med) }
    return @{ min=[double]$s[0]; max=[double]$s[$n-1]; mean=$mean; median=$med; p10=[double]$s[[int][math]::Floor($n*0.10)]; p90=[double]$s[[int][math]::Floor([math]::Min($n-1,[math]::Ceiling($n*0.90)-1))]; mad=(Median $dev) }
}
function Pct([double[]]$a,[double]$p) { if ($a.Count -eq 0) { return 0.0 }; $s = @($a | Sort-Object); $i = [int][math]::Floor(($s.Count - 1) * $p); if ($i -lt 0) { $i = 0 }; return [double]$s[$i] }
if (-not (Test-Path -LiteralPath $Video)) { throw ('找不到视频: ' + $Video) }
$full = (Resolve-Path -LiteralPath $Video).Path
$vdir = Split-Path -Parent $full; if (-not $OutDir) { $OutDir = Join-Path $vdir '体检报告' }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
$base = [IO.Path]::GetFileNameWithoutExtension($full)
$pj = & $ffprobe -v error -print_format json -show_format -show_streams $full 2>$null | Out-String | ConvertFrom-Json
if (-not $pj -or -not $pj.streams) { throw 'ffprobe 读取失败' }
$vs = @($pj.streams | Where-Object { $_.codec_type -eq 'video' })[0]; if (-not $vs) { throw '没有视频流' }
$audStreams = @($pj.streams | Where-Object { $_.codec_type -eq 'audio' })
$dur = 0.0; if ($pj.format.duration) { $dur = [double]$pj.format.duration }; if ($dur -le 0 -and $vs.duration) { $dur = [double]$vs.duration }
$fps = 30.0; $ft = [string]$vs.avg_frame_rate; if ($ft -match '^(\d+(?:\.\d+)?)/(\d+(?:\.\d+)?)$' -and [double]$Matches[2] -gt 0) { $fps = [double]$Matches[1] / [double]$Matches[2] } elseif ($ft) { $d=0.0; if ([double]::TryParse($ft,[ref]$d)) { $fps = $d } }
$scanDur = if ($Seconds -gt 0) { $Seconds } elseif ($dur -gt $Start) { $dur - $Start } else { $dur }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('chair_inspect_' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$metaFile = 'metas.txt'
$vfc = ('scale=' + $MaxWidth + ':-2:flags=fast_bilinear,format=yuv420p,blurdetect,blockdetect=period_min=4:period_max=32,scdet=threshold=' + (Fmt $SceneThreshold) + ',signalstats,metadata=mode=print:file=' + $metaFile)
$decOk = $false
Push-Location -LiteralPath $tmp
try {
    foreach ($useHw in @($true,$false)) {
        $a = @('-y','-hide_banner','-nostats','-v','error')
        if ($Start -gt 0) { $a += @('-ss',(Fmt $Start '0.###')) }
        if ($Seconds -gt 0) { $a += @('-t',(Fmt $Seconds '0.###')) }
        if ($useHw) { $a += @('-hwaccel','cuda') }
        $a += @('-i',$full,'-an','-vf',$vfc,'-f','null','-')
        if (Test-Path -LiteralPath $metaFile) { Remove-Item -LiteralPath $metaFile -Force -ErrorAction SilentlyContinue }
        & $ffmpeg @a 2>$null | Out-Null; $code = $LASTEXITCODE
        if ($code -eq 0 -and (Test-Path -LiteralPath $metaFile) -and ((Get-Item -LiteralPath $metaFile).Length -gt 0)) { $decOk = $true; break }
    }
} finally { Pop-Location }
if (-not $decOk) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue; throw '画面分析失败（ffmpeg 无输出）' }
$times = New-Object 'System.Collections.Generic.List[double]'
$yavgL = New-Object 'System.Collections.Generic.List[double]'
$yminL = New-Object 'System.Collections.Generic.List[double]'
$ymaxL = New-Object 'System.Collections.Generic.List[double]'
$ydifL = New-Object 'System.Collections.Generic.List[double]'
$blurL = New-Object 'System.Collections.Generic.List[double]'
$blockL = New-Object 'System.Collections.Generic.List[double]'
$scdL = New-Object 'System.Collections.Generic.List[double]'
$curT = 0.0; $curY = 0.0; $curMin = 0.0; $curMax = 0.0; $curD = 0.0; $curB = 0.0; $curK = 0.0; $curS = 0.0; $has = $false
function Flush-Frame {
    if ($script:has) { $times.Add($script:curT); $yavgL.Add($script:curY); $yminL.Add($script:curMin); $ymaxL.Add($script:curMax); $ydifL.Add($script:curD); $blurL.Add($script:curB); $blockL.Add($script:curK); $scdL.Add($script:curS) }
}
foreach ($ln in [IO.File]::ReadLines((Join-Path $tmp $metaFile))) {
    if ($ln -match '^frame:\d+\s+pts:\d+\s+pts_time:([\-\d\.eE+]+)') { Flush-Frame; $script:curT = [double]::Parse($Matches[1], $inv); $script:curY=0; $script:curMin=0; $script:curMax=0; $script:curD=0; $script:curB=0; $script:curK=0; $script:curS=0; $script:has = $true }
    elseif ($ln -match '^lavfi\.blur=([\-\d\.eE+]+)') { $script:curB = [double]::Parse($Matches[1], $inv) }
    elseif ($ln -match '^lavfi\.block=([\-\d\.eE+]+)') { $script:curK = [double]::Parse($Matches[1], $inv) }
    elseif ($ln -match '^lavfi\.scd\.score=([\-\d\.eE+]+)') { $script:curS = [double]::Parse($Matches[1], $inv) }
    elseif ($ln -match '^lavfi\.signalstats\.YAVG=([\-\d\.eE+]+)') { $script:curY = [double]::Parse($Matches[1], $inv) }
    elseif ($ln -match '^lavfi\.signalstats\.YMIN=([\-\d\.eE+]+)') { $script:curMin = [double]::Parse($Matches[1], $inv) }
    elseif ($ln -match '^lavfi\.signalstats\.YMAX=([\-\d\.eE+]+)') { $script:curMax = [double]::Parse($Matches[1], $inv) }
    elseif ($ln -match '^lavfi\.signalstats\.YDIF=([\-\d\.eE+]+)') { $script:curD = [double]::Parse($Matches[1], $inv) }
}
Flush-Frame
$n = $times.Count; if ($n -eq 0) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue; throw '未解析到帧数据' }
$times = $times.ToArray(); $yavg = $yavgL.ToArray(); $ymin = $yminL.ToArray(); $ymax = $ymaxL.ToArray(); $ydif = $ydifL.ToArray(); $blur = $blurL.ToArray(); $block = $blockL.ToArray(); $scd = $scdL.ToArray()
$stY = Stats $yavg; $stD = Stats $ydif; $stB = Stats $blur; $stK = Stats $block
$flags = New-Object 'System.Collections.Generic.List[object]'
function AddFlag([string]$type,[string]$sev,[double]$t0,[double]$t1,[string]$note) { $flags.Add([pscustomobject]@{ type=$type; severity=$sev; start=[math]::Round($t0,3); end=[math]::Round($t1,3); duration=[math]::Round(($t1-$t0),3); note=$note }) }
function Runs-FromMask([bool[]]$mask,[int]$minFrames) { $out = @(); $i=0; while ($i -lt $mask.Length) { if ($mask[$i]) { $j=$i; while ($j+1 -lt $mask.Length -and $mask[$j+1]) { $j++ }; if (($j-$i+1) -ge $minFrames) { $out += @{ i0=$i; i1=$j } }; $i=$j+1 } else { $i++ } }; return $out }
# black spans
$mask = New-Object bool[] $n; for ($i=0;$i -lt $n;$i++) { if ($yavg[$i] -le $BlackY) { $mask[$i]=$true } }
$minBlack = [math]::Max(2,[int][math]::Round($fps*0.15))
foreach ($r in (Runs-FromMask $mask $minBlack)) { AddFlag 'black' 'warn' $times[$r.i0] ($times[$r.i1] + 1.0/$fps) ('平均亮度<= ' + (Fmt $BlackY)) }
# freeze spans (YDIF below threshold)
$mask = New-Object bool[] $n; for ($i=1;$i -lt $n;$i++) { if ($ydif[$i] -lt $FreezeDiff) { $mask[$i]=$true } }
foreach ($r in (Runs-FromMask $mask ([math]::Max(2,$FreezeFrames)))) { AddFlag 'freeze' 'warn' $times[[math]::Max(0,$r.i0-1)] ($times[$r.i1] + 1.0/$fps) ('帧差< ' + (Fmt $FreezeDiff) + '，' + ($r.i1-$r.i0+1) + ' 帧') }
# blur suspect spans (higher = blurrier)
$blurHi = [math]::Max([math]::Max($stB.median * 1.8, $stB.median + 5.0 * 1.4826 * $stB.mad), 6.0)
$mask = New-Object bool[] $n; for ($i=0;$i -lt $n;$i++) { if ($blur[$i] -gt $blurHi) { $mask[$i]=$true } }
foreach ($r in (Runs-FromMask $mask ([math]::Max(2,[int][math]::Round($fps*0.2))))) { $vals = @(); for ($k=$r.i0;$k -le $r.i1;$k++) { $vals += $blur[$k] }; AddFlag 'blur_suspect' 'warn' $times[$r.i0] ($times[$r.i1] + 1.0/$fps) ('blur 均值 ' + (Fmt (($vals | Measure-Object -Average).Average) '0.0') + '，基线 ' + (Fmt $stB.median '0.0')) }
# blockiness spikes
$kMed = $stK.median; $kMad = [math]::Max(0.05, 1.4826 * $stK.mad); $kHi = $kMed + 5.0 * $kMad
$mask = New-Object bool[] $n; for ($i=0;$i -lt $n;$i++) { if ($block[$i] -gt $kHi -and $block[$i] -gt $kMed * 1.4) { $mask[$i]=$true } }
foreach ($r in (Runs-FromMask $mask ([math]::Max(2,[int][math]::Round($fps*0.2))))) { AddFlag 'block_spike' 'info' $times[$r.i0] ($times[$r.i1] + 1.0/$fps) ('block 分值均值 ' + (Fmt (($block[$r.i0..$r.i1] | Measure-Object -Average).Average) '0.0') + '，基线 ' + (Fmt $kMed '0.0')) }
# scene cuts
$cuts = @(); for ($i=1;$i -lt $n;$i++) { if ($scd[$i] -ge $SceneThreshold) { $cuts += [pscustomobject]@{ time=[math]::Round($times[$i],3); score=[math]::Round($scd[$i],2) } } }
# brightness jumps
$flashMask = New-Object bool[] $n; for ($i=1;$i -lt $n;$i++) { if ([math]::Abs($yavg[$i]-$yavg[$i-1]) -ge 40.0) { $flashMask[$i]=$true } }
foreach ($r in (Runs-FromMask $flashMask 1)) { if ($r.i0 -lt 200) { AddFlag 'brightness_jump' 'info' $times[$r.i0] ($times[$r.i0] + 1.0/$fps) ('平均亮度 ' + (Fmt $yavg[$r.i0-1] '0') + ' -> ' + (Fmt $yavg[$r.i0] '0')) } }
# clipping ratios
$hiClip = 0; $loClip = 0; for ($i=0;$i -lt $n;$i++) { if ($ymax[$i] -ge 250) { $hiClip++ }; if ($ymin[$i] -le 5) { $loClip++ } }
$hiPct = 100.0 * $hiClip / $n; $loPct = 100.0 * $loClip / $n
# audio pass
$audio = [ordered]@{ hasAudio = ($audStreams.Count -gt 0); codec = ''; integratedLufs = $null; lra = $null; truePeakDbfs = $null; peakDbfs = $null; silences = @() }
if ($audStreams.Count -gt 0) {
    $audio.codec = [string]$audStreams[0].codec_name
    $a = @('-hide_banner','-nostats','-nostdin','-i',$full,'-vn')
    if ($Start -gt 0) { $a += @('-ss',(Fmt $Start '0.###')) }
    if ($Seconds -gt 0) { $a += @('-t',(Fmt $Seconds '0.###')) }
    $a += @('-af','silencedetect=noise=-45dB:d=0.4,ebur128=peak=true,astats=metadata=0','-f','null','-')
    $oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'; $alog = (& $ffmpeg @a 2>&1 | Out-String); $ErrorActionPreference = $oldEap
    $sumIdx = $alog.LastIndexOf('Summary:'); $asum = if ($sumIdx -ge 0) { $alog.Substring($sumIdx) } else { $alog }
    $m = [regex]::Match($asum, '(?m)^\s*I:\s*(-?[\d\.]+)\s*LUFS'); if ($m.Success) { $audio.integratedLufs = [double]::Parse($m.Groups[1].Value,$inv) }
    $m = [regex]::Match($asum, '(?m)^\s*LRA:\s*([\d\.]+)\s*LU'); if ($m.Success) { $audio.lra = [double]::Parse($m.Groups[1].Value,$inv) }
    $m = [regex]::Match($asum, 'True peak:[\s\S]*?Peak:\s*(-?[\d\.]+)\s*dBFS'); if ($m.Success) { $audio.truePeakDbfs = [double]::Parse($m.Groups[1].Value,$inv) }
    $apk = [regex]::Matches($alog, 'Peak level dB:\s*(-?[\d\.]+)'); if ($apk.Count -gt 0) { $audio.peakDbfs = [double]::Parse($apk[$apk.Count-1].Groups[1].Value,$inv) }
    $sils = @(); $ss = [regex]::Matches($alog, 'silence_start:\s*(-?[\d\.]+)'); $se = [regex]::Matches($alog, 'silence_end:\s*(-?[\d\.]+)'); for ($k=0;$k -lt $ss.Count;$k++) { $s0=[double]::Parse($ss[$k].Groups[1].Value,$inv); $s1= if ($k -lt $se.Count) { [double]::Parse($se[$k].Groups[1].Value,$inv) } else { $scanDur }; $sils += [pscustomobject]@{ start=[math]::Round($s0,3); end=[math]::Round($s1,3); duration=[math]::Round(($s1-$s0),3) }; AddFlag 'silence' 'info' $s0 $s1 '音频静音（<-45dB）' }; $audio.silences = $sils
    if ($audio.integratedLufs -ne $null -and $audio.integratedLufs -lt -26) { AddFlag 'audio_quiet' 'info' 0 $scanDur ('整体响度 ' + (Fmt $audio.integratedLufs '0.0') + ' LUFS') }
    if ($audio.truePeakDbfs -ne $null -and $audio.truePeakDbfs -gt -0.1) { AddFlag 'audio_hot' 'warn' 0 $scanDur ('真峰值 ' + (Fmt $audio.truePeakDbfs '0.0') + ' dBFS，可能削波') }
}
$warnCount = @($flags | Where-Object { $_.severity -eq 'warn' }).Count
$report = [ordered]@{
    schema='chair.inspect.v1'; video=$full; generatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss');
    specs=[ordered]@{ width=$vs.width; height=$vs.height; fps=[math]::Round($fps,3); duration=[math]::Round($dur,3); videoCodec=$vs.codec_name; pixFmt=$vs.pix_fmt; audioStreams=$audStreams.Count; subtitleStreams=@($pj.streams | Where-Object { $_.codec_type -eq 'subtitle' }).Count; sizeBytes=[int64]$pj.format.size };
    scan=[ordered]@{ maxWidth=$MaxWidth; start=$Start; seconds=$scanDur; analyzedFrames=$n; firstPts=$times[0]; lastPts=$times[$n-1] };
    metrics=[ordered]@{ lumaAvg=[ordered]@{ mean=[math]::Round($stY.mean,2); min=[math]::Round($stY.min,2); max=[math]::Round($stY.max,2); p10=[math]::Round($stY.p10,2); p90=[math]::Round($stY.p90,2) }; frameDiff=[ordered]@{ mean=[math]::Round($stD.mean,3); median=[math]::Round($stD.median,3); p90=[math]::Round($stD.p90,3) }; blur=[ordered]@{ median=[math]::Round($stB.median,2); p10=[math]::Round($stB.p10,2); p90=[math]::Round($stB.p90,2); suspectAbove=[math]::Round($blurHi,2) }; block=[ordered]@{ median=[math]::Round($stK.median,2); p10=[math]::Round($stK.p10,2); p90=[math]::Round($stK.p90,2); spikeAbove=[math]::Round($kHi,2) }; whiteClipPct=[math]::Round($hiPct,2); blackClipPct=[math]::Round($loPct,2) };
    audio=$audio; sceneCuts=$cuts; flags=$flags.ToArray(); warnCount=$warnCount; flagCount=$flags.Count;
    note='自动指标只给线索：黑场/冻结/模糊/块效应阈值均为相对片内基线的启发式判断，需结合可疑帧拼图或时间线目检；本工具不修改视频。'
}
$jsonPath = Join-Path $OutDir ($base + '_inspect.json'); $htmlPath = Join-Path $OutDir ($base + '_inspect.html'); $sheetPath = Join-Path $OutDir ($base + '_inspect_contact.jpg')
# contact sheet
$sheetOk = $false
if (-not $NoContactSheet) {
    $picks = New-Object 'System.Collections.Generic.List[object]'
    foreach ($f in $flags) { if ($f.type -in @('black','freeze','blur_suspect','block_spike')) { $t = $f.start + [math]::Min(0.2, ($f.end-$f.start)/2.0); $picks.Add([pscustomobject]@{ t=$t; label=($f.type + ' @ ' + (Fmt $f.start '0.00') + 's') }) } }
    if ($cuts.Count -gt 0) { $cc=0; foreach ($c in $cuts) { if ($cc -ge 3) { break }; $picks.Add([pscustomobject]@{ t=$c.time; label=('scene_cut @ ' + (Fmt $c.time '0.00') + 's') }); $cc++ } }
    $need = 6; if ($picks.Count -lt $need -and $scanDur -gt 0) { for ($k=0;$k -lt $need;$k++) { $t = [math]::Min([math]::Max(0.0,$scanDur-0.05), $scanDur * (0.08 + 0.84 * $k / [math]::Max(1,$need-1))); if (-not ($picks | Where-Object { [math]::Abs($_.t - $t) -lt 0.15 })) { $picks.Add([pscustomobject]@{ t=$t; label=('sample @ ' + (Fmt $t '0.00') + 's') }) } } }
    $picks = @($picks | Sort-Object t | Select-Object -First $MaxSuspects)
    if ($picks.Count -gt 0) {
        $imgs = @()
        for ($k=0;$k -lt $picks.Count;$k++) {
            $pk = $picks[$k]; $outJpg = Join-Path $tmp ('shot_' + $k + '.jpg'); $tAbs = $Start + $pk.t
            $ja = @('-y','-hide_banner','-nostats','-v','error','-ss',(Fmt $tAbs '0.###'),'-i',$full,'-frames:v','1','-vf','scale=480:-2:flags=lanczos','-q:v','3',$outJpg)
            & $ffmpeg @ja 2>$null | Out-Null; if (Test-Path -LiteralPath $outJpg) { $imgs += [pscustomobject]@{ path=$outJpg; label=$pk.label; t=$tAbs } }
        }
        if ($imgs.Count -gt 0) {
            Add-Type -AssemblyName System.Drawing
            $cw=480; $ch=270; $cols=[math]::Min(4,$imgs.Count); $rows=[int][math]::Ceiling($imgs.Count/$cols)
            $sheet = New-Object System.Drawing.Bitmap ($cols*$cw), ($rows*($ch+24)); $g=[System.Drawing.Graphics]::FromImage($sheet); $g.Clear([System.Drawing.Color]::FromArgb(16,16,18)); $g.InterpolationMode=[System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic; $font=New-Object System.Drawing.Font('Consolas',10)
            for ($i=0;$i -lt $imgs.Count;$i++) { $im=[System.Drawing.Image]::FromFile($imgs[$i].path); $x=($i % $cols)*$cw; $y=[int][math]::Floor($i/$cols)*($ch+24); $g.DrawImage($im,$x,$y,$cw,$ch); $im.Dispose(); $g.DrawString([string]$imgs[$i].label,$font,[System.Drawing.Brushes]::White,$x+4,$y+$ch+2) }
            $sheet.Save($sheetPath, [System.Drawing.Imaging.ImageFormat]::Jpeg); $g.Dispose(); $sheet.Dispose(); $font.Dispose(); $sheetOk = $true
        }
    }
}
# HTML timeline (inline SVG, no external deps)
$sb = New-Object System.Text.StringBuilder
function W([string]$s) { [void]$sb.AppendLine($s) }
$titleHtml = [System.Net.WebUtility]::HtmlEncode($base)
W '<!doctype html><html><head><meta charset="utf-8"><title>Chair 体检 - '; W ($titleHtml + '</title>')
W '<style>body{background:#0b0f0d;color:#d7e8dc;font-family:Consolas,Microsoft YaHei,monospace;margin:24px;line-height:1.5}h1{color:#7dffb0;font-size:20px}h2{color:#9fe3b8;font-size:15px;margin-top:22px}table{border-collapse:collapse;font-size:13px;margin:8px 0}td,th{border:1px solid #24402c;padding:4px 10px;text-align:left}th{background:#122018}.warn{color:#ffbf69}.info{color:#a1c7ad}.muted{color:#729886}svg{background:#07100b;border:1px solid #1c3d26}</style></head><body>'
W ('<h1>Chair 视频体检报告 // ' + $titleHtml + '</h1>')
W ('<p class="muted">文件：' + [System.Net.WebUtility]::HtmlEncode($full) + ' · 规格 ' + $vs.width + 'x' + $vs.height + ' @ ' + (Fmt $fps '0.###') + 'fps · ' + (Fmt $dur '0.000') + 's · 分析 ' + $n + ' 帧（宽≤' + $MaxWidth + '）</p>')
W ('<p>自动提示：<span class="warn">' + $warnCount + ' 条 warn</span>，' + ($flags.Count - $warnCount) + ' 条 info；场景切换 ' + $cuts.Count + ' 处。指标只是线索，请结合下方拼图与时间线目检。</p>')
if ($sheetOk) { W ('<p><img src="' + [System.Net.WebUtility]::HtmlEncode((Split-Path -Leaf $sheetPath)) + '" style="max-width:100%;border:1px solid #1c3d26"></p>') }
# timeline SVG, 4 panels: luma, frameDiff(log), blur, block + flag markers
function Svg-Panel([double[]]$vals,[int]$y0,[int]$h,[string]$color,[string]$label,[bool]$logScale=$false,[double[]]$marks=@()) {
    $w=1040; $left=56; $pw=$w-$left-18; $n2=$vals.Count; $mn=[double]::PositiveInfinity; $mx=[double]::NegativeInfinity
    for ($i=0;$i -lt $n2;$i++) { $v=$vals[$i]; if ($v -lt $mn) { $mn=$v }; if ($v -gt $mx) { $mx=$v } }
    if ($logScale) { $mn=[math]::Log10([math]::Max(0.001,$mn+0.01))+0.01; $mx=[math]::Log10([math]::Max(0.01,$mx+0.01)) }
    if ($mx -le $mn) { $mx=$mn+1 }
    $step=[math]::Max(1,[int][math]::Floor($n2/900.0)); $pts=New-Object System.Text.StringBuilder; for ($i=0;$i -lt $n2;$i+=$step) { $v=$vals[$i]; if ($logScale) { $v=[math]::Log10([math]::Max(0.001,$v+0.01))+0.01 }; $x=$left + $pw * $i / [math]::Max(1,$n2-1); $y=$y0 + $h - $h * ($v-$mn)/($mx-$mn); [void]$pts.Append(($x.ToString('0.#',$inv) + ',' + $y.ToString('0.#',$inv) + ' ')) }
    W ('<text x="4" y="' + ($y0+12) + '" fill="#9fe3b8" font-size="11">' + $label + '</text>')
    W ('<line x1="' + $left + '" y1="' + ($y0+$h) + '" x2="' + ($w-18) + '" y2="' + ($y0+$h) + '" stroke="#24402c"/>')
    foreach ($t in $marks) { $x=$left + $pw * ($t-$times[0]) / [math]::Max(0.001,($times[$n2-1]-$times[0])); if ($x -ge $left -and $x -le ($w-18)) { W ('<line x1="' + $x.ToString('0.#',$inv) + '" y1="' + $y0 + '" x2="' + $x.ToString('0.#',$inv) + '" y2="' + ($y0+$h) + '" stroke="#ffbf69" stroke-opacity="0.35"/>') } }
    W ('<polyline fill="none" stroke="' + $color + '" stroke-width="1.2" points="' + $pts.ToString() + '"/>')
    W ('<text x="' + $left + '" y="' + ($y0+$h+12) + '" fill="#729886" font-size="10">' + (Fmt $mn '0.##') + ' .. ' + (Fmt $mx '0.##') + '</text>')
}
$flagMarks = @($flags | Where-Object { $_.severity -eq 'warn' } | ForEach-Object { $_.start })
W '<h2>指标时间线</h2><svg width="1040" height="520" viewBox="0 0 1040 520">'
Svg-Panel $yavg 18 90 '#7dffb0' 'YAVG (luma mean)' $false $flagMarks
Svg-Panel $ydif 132 90 '#60c8ff' 'YDIF (frame diff, log)' $true $flagMarks
Svg-Panel $blur 246 90 '#ffbf69' 'blurdetect (higher=blurrier)' $false $flagMarks
Svg-Panel $block 360 90 '#d8a6ff' 'blockdetect score' $false $flagMarks
W ('<text x="' + (1040-18) + '" y="' + 510 + '" fill="#729886" font-size="10" text-anchor="end">橙色竖线 = warn 区间起点</text>')
W '</svg>'
W '<h2>提示汇总</h2>'
W ('<table><tr><th>类型</th><th>级别</th><th>开始(s)</th><th>结束(s)</th><th>时长(s)</th><th>说明</th></tr>')
if ($flags.Count -eq 0) { W '<tr><td colspan="6">无自动可疑项（仍建议抽看拼图确认）</td></tr>' }
foreach ($f in $flags) { W ('<tr class="' + $f.severity + '"><td>' + $f.type + '</td><td>' + $f.severity + '</td><td>' + (Fmt $f.start '0.000') + '</td><td>' + (Fmt $f.end '0.000') + '</td><td>' + (Fmt $f.duration '0.000') + '</td><td>' + [System.Net.WebUtility]::HtmlEncode($f.note) + '</td></tr>') }
W '</table>'
W '<h2>指标基线</h2><table><tr><th>指标</th><th>min</th><th>median/p50</th><th>mean</th><th>p90</th><th>max</th></tr>'
function StatRow([string]$name,$st){ $s=@($st.min,$st.p10,$st.mean,$st.p90,$st.max); return ('<tr><td>'+$name+'</td><td>'+(Fmt $st.min '0.##')+'</td><td>'+(Fmt $st.median '0.##')+'</td><td>'+(Fmt $st.mean '0.##')+'</td><td>'+(Fmt $st.p90 '0.##')+'</td><td>'+(Fmt $st.max '0.##')+'</td></tr>') }
W (StatRow 'YAVG' $stY); W (StatRow 'YDIF' $stD); W (StatRow 'blur' $stB); W (StatRow 'block' $stK)
W '</table>'
W ('<p class="muted">白位≥250 帧占比 ' + (Fmt $hiPct '0.00') + '%，黑位≤5 帧占比 ' + (Fmt $loPct '0.00') + '%；音频：' + $(if($audio.hasAudio){ ('响度 ' + (Fmt $audio.integratedLufs '0.0') + ' LUFS，LRA ' + (Fmt $audio.lra '0.0') + ' LU，真峰值 ' + (Fmt $audio.truePeakDbfs '0.0') + ' dBFS') } else { '无音轨' }) + '</p>')
W ('<p class="muted">场景切换：' + $(if($cuts.Count -gt 0){ (($cuts | Select-Object -First 40 | ForEach-Object { (Fmt $_.time '0.00') + 's' }) -join ', ') } else { '未检出' }) + '</p>')
W '</body></html>'
[IO.File]::WriteAllText($htmlPath, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
$report.outputs = [ordered]@{ json=$jsonPath; html=$htmlPath; contactSheet=$(if($sheetOk){$sheetPath}else{$null}) }
$report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $jsonPath -Encoding UTF8
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($Json) { $report | ConvertTo-Json -Depth 8 } else { 'INSPECT ' + $base + ' frames=' + $n + ' warn=' + $warnCount + ' flags=' + $flags.Count; foreach ($f in $flags) { '  [' + $f.severity + '] ' + $f.type + ' ' + (Fmt $f.start '0.00') + 's-' + (Fmt $f.end '0.00') + 's ' + $f.note }; 'JSON: ' + $jsonPath; 'HTML: ' + $htmlPath; if ($sheetOk) { 'SHEET: ' + $sheetPath } }