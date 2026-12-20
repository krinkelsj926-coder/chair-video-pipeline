param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir = '',
    [string]$Base = '',
    [string]$Profiles = '1080p60,4k60',
    [ValidateSet('hevc','h264')][string]$Codec = 'hevc',
    [int]$Cq = 24,
    [double]$Duration = 0,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$rootDir = $PSScriptRoot
$ffmpeg = Join-Path $rootDir 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $rootDir 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Video)) { throw ('找不到视频: ' + $Video) }
if (-not $OutDir) { $OutDir = Split-Path -Parent (Resolve-Path -LiteralPath $Video).Path }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
if (-not $Base) { $Base = [IO.Path]::GetFileNameWithoutExtension($Video) }
$pj = (& $ffprobe -v error -select_streams v:0 -show_entries 'stream=width,height,r_frame_rate,duration:format=duration' -of json $Video 2>$null | Out-String | ConvertFrom-Json)
if (-not $pj -or -not $pj.streams -or $pj.streams.Count -lt 1) { throw 'ffprobe 读不到视频流' }
$vs = $pj.streams[0]; $vdur = 0.0; if ($vs.duration) { $vdur = [double]$vs.duration } elseif ($pj.format.duration) { $vdur = [double]$pj.format.duration }
$outDur = if ($Duration -gt 0 -and $Duration -lt $vdur) { $Duration } else { $vdur }
$results = @()
$profileList = @($Profiles -split '[,;\s]+' | Where-Object { $_ })
foreach ($pr in $profileList) {
    $key = $pr.ToLower(); $w = 0; $h = 0; $tag = ''
    if ($key -eq '1080p60') { $w = 1920; $h = 1080; $tag = '1080p60' }
    elseif ($key -eq '4k60' -or $key -eq '2160p60') { $w = 3840; $h = 2160; $tag = '4k60' }
    else { throw ('未知副档规格: ' + $pr + '（支持 1080p60 / 4k60）') }
    $suffix = if ($Codec -eq 'h264') { '_h264' } else { '' }
    $outFile = Join-Path $OutDir ($Base + '_' + $tag + $suffix + '.mp4')
    $vf = ('scale=w=' + $w + ':h=' + $h + ':force_original_aspect_ratio=decrease:force_divisible_by=2:flags=lanczos,fps=60,format=yuv420p')
    $a = @('-y','-v','error','-i',$Video,'-map','0:v:0','-map','0:a:0?','-sn','-vf',$vf)
    if ($Codec -eq 'h264') { $a += @('-c:v','h264_nvenc','-preset','p5','-rc','vbr','-cq',[string]$Cq,'-b:v','0','-profile:v','high','-tag:v','avc1') }
    else { $a += @('-c:v','hevc_nvenc','-preset','p5','-rc','vbr','-cq',[string]$Cq,'-b:v','0','-tag:v','hvc1') }
    $a += @('-pix_fmt','yuv420p','-color_primaries','bt709','-color_trc','bt709','-colorspace','bt709','-color_range','tv')
    $a += @('-c:a','copy')
    if ($outDur -gt 0 -and $outDur -lt $vdur) { $a += @('-t',[string]$outDur) }
    $a += @('-movflags','+faststart',$outFile)
    & $ffmpeg @a 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $outFile)) { throw ('兼容副档生成失败: ' + $outFile + ' exit=' + $LASTEXITCODE) }
    $pp = (& $ffprobe -v error -show_entries 'stream=codec_type,codec_name,width,height,r_frame_rate,nb_frames:format=duration,size' -of json $outFile 2>$null | Out-String | ConvertFrom-Json)
    $ov = @($pp.streams | Where-Object { $_.codec_type -eq 'video' })[0]
    $results += [ordered]@{ profile=$tag; codec=$Codec; path=$outFile; width=[int]$ov.width; height=[int]$ov.height; fps=[string]$ov.r_frame_rate; frames=[long]$ov.nb_frames; duration=[math]::Round([double]$pp.format.duration,3); sizeMB=[math]::Round((Get-Item -LiteralPath $outFile).Length/1MB,1) }
}
# share sidecar cover/subtitles by copying to matching basename when present
$srcDir = Split-Path -Parent (Resolve-Path -LiteralPath $Video).Path
$shared = @()
foreach ($r in $results) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($r.path)
    foreach ($ext in @('_cover.jpg','.srt','.vtt')) {
        $src = Join-Path $srcDir ($Base + $ext); if (Test-Path -LiteralPath $src) { $dst = Join-Path $OutDir ($stem + $ext); Copy-Item -LiteralPath $src -Destination $dst -Force; $shared += $dst }
    }
}
$res = [ordered]@{ schema='chair.compat.v1'; video=$Video; outDir=$OutDir; outputs=@($results); sharedSidecars=@($shared) }
if ($Json) { $res | ConvertTo-Json -Depth 6 } else { foreach ($r in $results) { 'COMPAT ' + $r.profile + ' ' + $r.codec + ' ' + $r.width + 'x' + $r.height + ' ' + $r.frames + 'f => ' + $r.path } }