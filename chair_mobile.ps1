param(
    [Parameter(Mandatory=$true)][string]$Video,
    [ValidateSet('standard','standard120','lite','uhd')][string]$Tier = 'standard',
    [string]$OutDir = '',
    [string]$Base = '',
    [double]$Duration = 0,
    [int]$GopSeconds = 2,
    [double]$VideoBitrateMbps = 0,
    [int]$AudioBitrateKbps = 0,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$rootDir = $PSScriptRoot
$ffmpeg = Join-Path $rootDir 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $rootDir 'tools\ffmpeg\ffprobe.exe'
$inv = [System.Globalization.CultureInfo]::InvariantCulture
function Invoke-Probe([string]$Path) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $raw = (& $ffprobe -v error -show_format -show_streams -of json $Path 2>$null | Out-String) } finally { $ErrorActionPreference = $old }
    if (-not $raw) { throw ('ffprobe 读不到文件: ' + $Path) }
    return ($raw | ConvertFrom-Json)
}
function Get-FpsNum([string]$s) {
    if (-not $s) { return 0.0 }
    $p = $s -split '/'; if ($p.Count -eq 2 -and [double]$p[1] -ne 0) { return ([double]$p[0] / [double]$p[1]) }
    $d = 0.0; if ([double]::TryParse($s, [ref]$d)) { return $d }; return 0.0
}
function Test-Faststart([string]$Path) {
    $fs = [IO.File]::OpenRead($Path)
    try {
        $br = New-Object IO.BinaryReader($fs)
        $pos = [long]0; $moov = -1; $mdat = -1; $n = 0
        while ($pos -lt $fs.Length -and $n -lt 12) {
            $fs.Position = $pos; if (($fs.Length - $pos) -lt 8) { break }
            $size = [System.Net.IPAddress]::NetworkToHostOrder($br.ReadInt32())
            $type = [Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
            if ($size -eq 1) { $size64 = [System.Net.IPAddress]::NetworkToHostOrder($br.ReadInt64()); if ($size64 -le 0) { break }; $size = $size64 }
            if ($size -lt 8) { break }
            if ($type -eq 'moov' -and $moov -lt 0) { $moov = $pos }
            if ($type -eq 'mdat' -and $mdat -lt 0) { $mdat = $pos }
            $pos += [long]$size; $n++
        }
        return ($moov -ge 0 -and ($mdat -lt 0 -or $moov -lt $mdat))
    } finally { $fs.Close() }
}
if (-not (Test-Path -LiteralPath $Video)) { throw ('找不到视频: ' + $Video) }
$videoPath = (Resolve-Path -LiteralPath $Video).Path
if (-not $OutDir) { $OutDir = Split-Path -Parent $videoPath }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
if (-not $Base) { $Base = [IO.Path]::GetFileNameWithoutExtension($videoPath) }
$src = Invoke-Probe $videoPath
$vs = @($src.streams | Where-Object { $_.codec_type -eq 'video' -and -not ($_.disposition -and [int]$_.disposition.attached_pic -eq 1) }) | Select-Object -First 1
if (-not $vs) { throw '没有可用视频流' }
$hasAudio = (@($src.streams | Where-Object { $_.codec_type -eq 'audio' }).Count -gt 0)
$as = @($src.streams | Where-Object { $_.codec_type -eq 'audio' }) | Select-Object -First 1
$transfer = [string]$vs.color_transfer; $pix = [string]$vs.pix_fmt
$isHdr = ($transfer -match 'smpte2084|arib-std-b67')
$is10bit = ($pix -match '10le|10be|p010|12le|12be|16le|16be')
# 2026-12-24: 不再拒绝 HDR/10bit 源：PQ/HLG 先 tonemap(hable) 到 SDR bt709；10bit SDR 仅降位深到 8bit yuv420p
$sar = [string]$vs.sample_aspect_ratio
if ($sar -and $sar -ne '1:1' -and $sar -ne '0:1' -and $sar -ne 'N/A') {
    $sp = $sar -split ':'; if ($sp.Count -eq 2 -and [double]$sp[1] -ne 0) { $snr = [double]$sp[0] / [double]$sp[1]; if ([math]::Abs($snr - 1.0) -gt 0.02) { throw ('暂不支持非方形像素（SAR ' + $sar + '）源；请先转为 1:1') } }
}
$rot = 0
if ($vs.tags -and $vs.tags.rotate) { [void][int]::TryParse([string]$vs.tags.rotate, [ref]$rot) }
if ($rot -eq 0 -and $vs.side_data_list) { foreach ($sd in @($vs.side_data_list)) { if ($sd.rotation) { [void][int]::TryParse([string]$sd.rotation, [ref]$rot) } } }
$dispW = [int]$vs.width; $dispH = [int]$vs.height
if (([math]::Abs($rot) % 180) -eq 90) { $tmp = $dispW; $dispW = $dispH; $dispH = $tmp }
$vdur = 0.0
if ($vs.duration) { $vdur = [double]$vs.duration } elseif ($src.format.duration) { $vdur = [double]$src.format.duration }
if ($vdur -le 0) { throw '无法读取视频时长' }
$outDur = $vdur; if ($Duration -gt 0 -and $Duration -lt $vdur) { $outDur = $Duration }
$portrait = ($dispH -gt $dispW)
$spec = switch ($Tier) {
    'standard120' { @{ fps=120; maxW=1080; maxH=1920; landW=1920; landH=1080; codec='h264'; codecName='h264_nvenc'; profile='high'; level='5.1'; expectLevel=51; br=20.0; maxr=28.0; bufsize=40; abr=160; cq=17; suffix='_mobile120.mp4' } }
    'lite'     { @{ fps=30; maxW=1080; maxH=1920; landW=1920; landH=1080; codec='h264'; codecName='h264_nvenc'; profile='high'; level='4.0'; expectLevel=40; br=4.5; maxr=6.0; bufsize=9; abr=128; suffix='_mobile_lite.mp4' } }
    'uhd'      { @{ fps=60; maxW=2160; maxH=3840; landW=3840; landH=2160; codec='hevc'; codecName='hevc_nvenc'; profile='main'; level='5.1'; expectLevel=153; br=20.0; maxr=26.0; bufsize=40; abr=192; suffix='_mobile_uhd.mp4' } }
    default    { @{ fps=60; maxW=1080; maxH=1920; landW=1920; landH=1080; codec='h264'; codecName='h264_nvenc'; profile='high'; level='4.2'; expectLevel=42; br=10.0; maxr=14.0; bufsize=20; abr=160; suffix='_mobile.mp4' } }
}
if ($VideoBitrateMbps -gt 0) { $spec.br = $VideoBitrateMbps; $spec.maxr = [math]::Round($VideoBitrateMbps * 1.4, 2); $spec.bufsize = [math]::Round($VideoBitrateMbps * 2.0, 2) }
if ($AudioBitrateKbps -gt 0) { $spec.abr = $AudioBitrateKbps }
$maxW = if ($portrait) { $spec.maxW } else { $spec.landW }
$maxH = if ($portrait) { $spec.maxH } else { $spec.landH }
$scale = [math]::Min([math]::Min($maxW / [double]$dispW, $maxH / [double]$dispH), 1.0)
$tw = [int]([math]::Round($dispW * $scale / 2.0) * 2); $th = [int]([math]::Round($dispH * $scale / 2.0) * 2)
if ($tw -lt 16 -or $th -lt 16) { throw ('目标尺寸过小: ' + $tw + 'x' + $th) }
$targetFps = [int]$spec.fps
$fpsFilter = if ($targetFps -eq 120) { 'fps=120' } elseif ($targetFps -eq 60) { 'fps=60' } else { 'fps=30' }
if ($isHdr) {
    # 先在 10bit 源上缩到目标尺寸再 linear/tonemap 到 bt709 SDR（先在源分辨率 tonemap 对 4K60/120 太慢）
    $vf = ('scale=w=' + $tw + ':h=' + $th + ':flags=lanczos,setsar=1,zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p,' + $fpsFilter + ',format=yuv420p')
} elseif ($is10bit) {
    $vf = ('scale=w=' + $tw + ':h=' + $th + ':flags=lanczos,setsar=1,' + $fpsFilter + ',format=yuv420p')
} else {
    $vf = ('scale=w=' + $tw + ':h=' + $th + ':flags=lanczos,setsar=1,' + $fpsFilter + ',format=yuv420p')
}
$outFile = Join-Path $OutDir ($Base + $spec.suffix)
$partial = $outFile + '.partial.mp4'
if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
$gop = $targetFps * [math]::Max(1, $GopSeconds)
$a = @('-y','-hide_banner','-v','error','-i',$videoPath,'-map','0:v:0','-map','0:a:0?','-sn','-dn','-map_metadata','-1','-vf',$vf)
$a += @('-c:v',$spec.codecName,'-preset','p5','-rc','vbr','-b:v',($spec.br.ToString('0.###',$inv) + 'M'),'-maxrate',($spec.maxr.ToString('0.###',$inv) + 'M'),'-bufsize',($spec.bufsize.ToString('0.###',$inv) + 'M'))
if ($spec.cq) { $a += @('-cq',[string]$spec.cq) }
$a += @('-profile:v',$spec.profile,'-level',$spec.level,'-bf','2','-g',[string]$gop,'-keyint_min',[string]$gop,'-sc_threshold','0','-forced-idr','1','-spatial-aq','1')
if ($spec.codec -eq 'h264') { $a += @('-tag:v','avc1') } else { $a += @('-tag:v','hvc1') }
$a += @('-pix_fmt','yuv420p','-color_primaries','bt709','-color_trc','bt709','-colorspace','bt709','-color_range','tv')
if ($hasAudio) { $a += @('-c:a','aac','-b:a',($spec.abr.ToString() + 'k'),'-ac','2','-ar','48000','-profile:a','aac_low') } else { $a += @('-an') }
if ($outDur -lt ($vdur - 0.001)) { $a += @('-t',$outDur.ToString('0.###',$inv)) }
$a += @('-max_muxing_queue_size','4096','-movflags','+faststart',$partial)
$errLog = Join-Path ([IO.Path]::GetTempPath()) ('chair_mobile_' + $PID + '_' + [guid]::NewGuid().ToString('N').Substring(0,6) + '.err')
$oldEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try { & $ffmpeg @a 2>$errLog | Out-Null; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $oldEap }
$errText = ''; if (Test-Path -LiteralPath $errLog) { $errText = [IO.File]::ReadAllText($errLog) }; Remove-Item -LiteralPath $errLog -Force -ErrorAction SilentlyContinue
if ($code -ne 0 -or -not (Test-Path -LiteralPath $partial)) { if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }; throw ('手机版编码失败 exit=' + $code + ' ' + $errText.Substring(0, [Math]::Min(300, $errText.Length))) }
$op = Invoke-Probe $partial
$ov = @($op.streams | Where-Object { $_.codec_type -eq 'video' -and -not ($_.disposition -and [int]$_.disposition.attached_pic -eq 1) }) | Select-Object -First 1
$oa = @($op.streams | Where-Object { $_.codec_type -eq 'audio' }) | Select-Object -First 1
$chk = @()
if ([string]$ov.codec_name -ne $spec.codec) { $chk += ('codec=' + $ov.codec_name + ' != ' + $spec.codec) }
if ([int]$ov.width -ne $tw -or [int]$ov.height -ne $th) { $chk += ('size=' + $ov.width + 'x' + $ov.height + ' != ' + $tw + 'x' + $th) }
$outFps = Get-FpsNum ([string]$ov.r_frame_rate)
if ([math]::Abs($outFps - $targetFps) -gt 0.01) { $chk += ('fps=' + $ov.r_frame_rate + ' != ' + $targetFps) }
if ([string]$ov.pix_fmt -ne 'yuv420p') { $chk += ('pix_fmt=' + $ov.pix_fmt) }
if ([int]$ov.level -ne [int]$spec.expectLevel) { $chk += ('level=' + $ov.level + ' != ' + $spec.expectLevel) }
if ($hasAudio) {
    if (-not $oa) { $chk += '缺少音轨' }
    else {
        if ([string]$oa.codec_name -ne 'aac') { $chk += ('audio codec=' + $oa.codec_name) }
        if ([int]$oa.sample_rate -ne 48000) { $chk += ('audio sample_rate=' + $oa.sample_rate) }
        if ([int]$oa.channels -ne 2) { $chk += ('audio channels=' + $oa.channels) }
    }
}
$fast = Test-Faststart $partial
if (-not $fast) { $chk += 'faststart=false' }
if ($chk.Count -gt 0) { Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue; throw ('手机版验收失败: ' + ($chk -join '; ')) }
Move-Item -LiteralPath $partial -Destination $outFile -Force
$opFinal = Invoke-Probe $outFile; $ovF = @($opFinal.streams | Where-Object { $_.codec_type -eq 'video' -and -not ($_.disposition -and [int]$_.disposition.attached_pic -eq 1) })[0]; $oaF = @($opFinal.streams | Where-Object { $_.codec_type -eq 'audio' })[0]
$sz = (Get-Item -LiteralPath $outFile).Length
$res = [ordered]@{ schema='chair.mobile.v1'; tier=$Tier; video=$videoPath; output=$outFile; videoSpec=[ordered]@{ codec=[string]$ovF.codec_name; profile=[string]$ovF.profile; level=[int]$ovF.level; width=[int]$ovF.width; height=[int]$ovF.height; fps=[string]$ovF.r_frame_rate; pix_fmt=[string]$ovF.pix_fmt; frames=[long]$ovF.nb_frames; duration=[math]::Round([double]$opFinal.format.duration,3); bitrateMbps=[math]::Round([double]$ovF.bit_rate/1000000.0,2); sizeMB=[math]::Round($sz/1MB,2) }; audio=if ($oaF) { [ordered]@{ codec=[string]$oaF.codec_name; sampleRate=[int]$oaF.sample_rate; channels=[int]$oaF.channels; bitrate=[string]$oaF.bit_rate } } else { $null }; faststart=[bool]$fast; gopSeconds=$GopSeconds; hdrTonemap=$(if ($isHdr) { 'hable' } else { $null }); tenBitToEight=[bool]$is10bit; source=@{ width=[int]$vs.width; height=[int]$vs.height; displayWidth=$dispW; displayHeight=$dispH; fps=[string]$vs.r_frame_rate; rotation=$rot; videoDuration=[math]::Round($vdur,3); colorTransfer=$transfer; pixFmt=$pix } }
if ($Json) { $res | ConvertTo-Json -Depth 6 } else { 'MOBILE ' + $Tier + ' ' + $res.videoSpec.width + 'x' + $res.videoSpec.height + ' ' + $res.videoSpec.fps + ' ' + $res.videoSpec.codec + ' ' + $res.videoSpec.profile + '@L' + ([math]::Round([int]$res.videoSpec.level/30.0,1)) + ' ' + $res.videoSpec.bitrateMbps + 'Mbps ' + $res.videoSpec.sizeMB + 'MB => ' + $outFile }