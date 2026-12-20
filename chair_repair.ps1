param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][double]$Start,
    [Parameter(Mandatory=$true)][double]$End,
    [ValidateSet('deblur','deblock','denoise','sharpen','deband','light-restore')][string]$Fix='light-restore',
    [string]$OutDir='',
    [string]$OutFile='',
    [int]$Cq=20,
    [switch]$Json
)
$ErrorActionPreference='Continue'
try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}
$root=$PSScriptRoot; $ffmpeg=Join-Path $root 'tools\ffmpeg\ffmpeg.exe'; $ffprobe=Join-Path $root 'tools\ffmpeg\ffprobe.exe'; $inv=[Globalization.CultureInfo]::InvariantCulture
function Fmt([double]$v,[string]$f='0.######'){ return $v.ToString($f,$inv) }
if(-not (Test-Path -LiteralPath $Video)){ throw ('找不到视频: '+$Video) }
$full=(Resolve-Path -LiteralPath $Video).Path; $vdir=Split-Path -Parent $full; $base=[IO.Path]::GetFileNameWithoutExtension($full)
if(-not $OutDir){ $OutDir=$vdir }; if(-not (Test-Path -LiteralPath $OutDir)){ New-Item -ItemType Directory -Path $OutDir -Force|Out-Null }
$OutDir=(Resolve-Path -LiteralPath $OutDir).Path; if(-not $OutFile){ $OutFile=Join-Path $OutDir ($base+'_repaired.mp4') }
if($End -le $Start){ throw 'End 必须大于 Start' }
$probe=& $ffprobe -v error -print_format json -show_format -show_streams $full 2>$null | Out-String | ConvertFrom-Json
$vs=@($probe.streams | Where-Object { $_.codec_type -eq 'video' })[0]; if(-not $vs){ throw '无视频流' }
$fpsStr=[string]$vs.r_frame_rate; if(-not $fpsStr -or $fpsStr -eq '0/0'){ $fpsStr='30/1' }
$fps=30.0; if($fpsStr -match '^(\d+(?:\.\d+)?)/(\d+(?:\.\d+)?)$' -and [double]$Matches[2] -gt 0){ $fps=[double]$Matches[1]/[double]$Matches[2] }
$vdur=0.0; if($vs.duration){ $vdur=[double]$vs.duration } elseif($vs.nb_frames){ $vdur=[double]$vs.nb_frames/$fps } else { $vdur=[double]$probe.format.duration }
if($Start -lt 0){ $Start=0 }; if($End -gt $vdur){ $End=$vdur }; if($End -le $Start){ throw '修复区间超出视频时长' }
$pix=[string]$vs.pix_fmt; if($pix -notmatch '^yuv420p$' -and $pix -notmatch '^yuvj420p$'){ throw ('暂只支持 8bit yuv420p 视频，当前 pix_fmt='+$pix) }
$codec=[string]$vs.codec_name; $enc='hevc_nvenc'; $tag='hvc1'
if($codec -eq 'av1'){ $enc='av1_nvenc'; $tag='av01' } elseif($codec -eq 'h264'){ $enc='h264_nvenc'; $tag='avc1' } elseif($codec -eq 'hevc'){ $enc='hevc_nvenc'; $tag='hvc1' } else { throw ('暂不支持原编码器 '+$codec+' 的局部重编（支持 av1/hevc/h264）') }
$fixes=@{
  'deblur'='unsharp=7:7:1.0:5:5:0.0';
  'deblock'='deblock=filter=strong:block=8';
  'denoise'='hqdn3d=2:1.5:3:3';
  'sharpen'='cas=strength=0.45';
  'deband'='gradfun=strength=0.6:radius=16';
  'light-restore'='deblock=filter=weak:block=8,hqdn3d=1.5:1.0:2:2,unsharp=5:5:0.6:5:5:0.0'
}
$vfBad=$fixes[$Fix]
# enumerate keyframes
$pk=& $ffprobe -v error -select_streams v:0 -show_entries packet=pts_time,flags -of csv=p=0 $full 2>$null | Out-String
$keys=New-Object 'System.Collections.Generic.List[double]'
foreach($ln in ($pk -split "`r?`n")){ if($ln -match '^([\-\d\.]+),.*K'){ $k=[double]::Parse($Matches[1],$inv); if($k -ge 0){ $keys.Add($k) } } }
if($keys.Count -eq 0){ $keys.Add(0.0) }
$keys=$keys.ToArray(); [Array]::Sort($keys)
$a=0.0; foreach($k in $keys){ if($k -le $Start+0.001){ $a=$k } else { break } }
$b=$vdur; foreach($k in $keys){ if($k -ge $End-0.001){ $b=$k; break } }
if($b -le $a){ throw '无法定位修复区间关键帧' }
$segLen=$b-$a; $rs=[math]::Max(0.0,[math]::Min($segLen,$Start-$a)); $re=[math]::Max(0.0,[math]::Min($segLen,$End-$a))
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('chair_repair_'+[Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $tmp -Force|Out-Null
$seg=Join-Path $tmp 'seg.mp4'
$f0=[int][math]::Round($rs*$fps); $f1=[int][math]::Round($re*$fps); $segFrames=[int][math]::Round($segLen*$fps)
if($f0 -lt 0){$f0=0}; if($f1 -gt $segFrames){$f1=$segFrames}; if($f1 -lt $f0){$f1=$f0}
$pre=($f0 -gt 0); $post=($f1 -lt $segFrames)
$f1m=$f1-1
if($pre -and $post){ $fc="[0:v]split=3[s0][s1][s2];[s0]select='lt(n,$f0)',setpts=N/FRAME_RATE/TB[v0];[s1]select='between(n,$f0,$f1m)',setpts=N/FRAME_RATE/TB,"+$vfBad+"[v1];[s2]select='gte(n,$f1)',setpts=N/FRAME_RATE/TB[v2];[v0][v1][v2]concat=n=3:v=1:a=0[v]" }
elseif($pre){ $fc="[0:v]split=2[s0][s1];[s0]select='lt(n,$f0)',setpts=N/FRAME_RATE/TB[v0];[s1]select='gte(n,$f0)',setpts=N/FRAME_RATE/TB,"+$vfBad+"[v1];[v0][v1]concat=n=2:v=1:a=0[v]" }
elseif($post){ $fc="[0:v]split=2[s0][s1];[s0]select='lt(n,$f1)',setpts=N/FRAME_RATE/TB,"+$vfBad+"[v0];[s1]select='gte(n,$f1)',setpts=N/FRAME_RATE/TB[v1];[v0][v1]concat=n=2:v=1:a=0[v]" }
else{ $fc="[0:v]"+$vfBad+"[v]" }
$ea=@('-y','-hide_banner','-nostats','-v','error','-ss',(Fmt $a),'-t',(Fmt $segLen),'-i',$full,'-filter_complex',$fc,'-map','[v]','-an','-c:v',$enc,'-preset','p5','-rc','vbr','-cq',[string]$Cq,'-b:v','0','-tag:v',$tag,'-pix_fmt','yuv420p','-color_primaries','bt709','-color_trc','bt709','-colorspace','bt709','-color_range','tv','-r',$fpsStr,'-movflags','+faststart',$seg)
$ffLog=Join-Path $tmp 'ff.log'; & $ffmpeg @ea 2>&1 | Out-File -FilePath $ffLog -Encoding utf8; $ec=$LASTEXITCODE; if($ec -ne 0 -or -not (Test-Path -LiteralPath $seg)){ $tail=((Get-Content -LiteralPath $ffLog -Tail 4 -ErrorAction SilentlyContinue) -join ' | '); Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue; throw ('修复区间编码失败 exit='+$ec+' '+$tail) }
$parts=@()
if($a -gt 0.002){ $pa=Join-Path $tmp 'partA.mp4'; $preTotal=[int][math]::Round($a*$fps); & $ffmpeg -y -hide_banner -v error -i $full -frames:v $preTotal -map 0:v:0 -c copy -an $pa 2>$null | Out-Null; if($LASTEXITCODE -ne 0){ throw '前段流拷贝失败' }; $parts+=$pa }
$parts+=$seg
if($b -lt ($vdur-0.01)){ $pc=Join-Path $tmp 'partC.mp4'; & $ffmpeg -y -hide_banner -v error -ss (Fmt $b) -i $full -map 0:v:0 -c copy -an $pc 2>$null | Out-Null; if($LASTEXITCODE -ne 0){ throw '后段流拷贝失败' }; $parts+=$pc }
$list=Join-Path $tmp 'list.txt'; $lines=@(); foreach($p in $parts){ $lines+=("file '"+($p -replace '\\','/')+"'") }; [IO.File]::WriteAllLines($list,$lines,(New-Object Text.UTF8Encoding($false)))
$qa=@('-y','-hide_banner','-nostats','-v','error','-f','concat','-safe','0','-i',$list,'-i',$full,'-map','0:v:0','-map','1:a?','-map','1:s?','-c','copy','-movflags','+faststart',$OutFile)
& $ffmpeg @qa 2>$null | Out-Null; if($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $OutFile)){ Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue; throw ('拼接封装失败 exit='+$LASTEXITCODE) }
$op=& $ffprobe -v error -show_entries 'format=duration,size:stream=codec_type,codec_name,width,height,r_frame_rate,nb_frames,duration' -of json $OutFile 2>$null | Out-String | ConvertFrom-Json
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
$res=[ordered]@{ schema='chair.repair.v1'; video=$full; output=$OutFile; fix=$Fix; requestedStart=[math]::Round($Start,3); requestedEnd=[math]::Round($End,3); keyframeStart=[math]::Round($a,3); keyframeEnd=[math]::Round($b,3); encodedSpanSec=[math]::Round($segLen,3); untouchedBeforeSec=[math]::Round($a,3); untouchedAfterFromSec=[math]::Round($b,3); codec=$codec; encoder=$enc; audio='copy'; bytes=(Get-Item -LiteralPath $OutFile).Length; outStreams=@($op.streams | ForEach-Object { [ordered]@{ type=$_.codec_type; codec=$_.codec_name; frames=$_.nb_frames; duration=$_.duration } }) }
if($Json){ $res|ConvertTo-Json -Depth 6 } else { 'REPAIRED '+$base+' fix='+$Fix+' span='+(Fmt $a '0.00')+'..'+(Fmt $b '0.00')+'s out='+$OutFile }