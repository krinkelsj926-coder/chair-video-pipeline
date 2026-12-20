param(
    [Parameter(Mandatory=$true)][string]$Video,
    [ValidateSet('clean','soft-glow','crt-lite','film-grain','sharp','deband')][string]$Look='crt-lite',
    [string]$OutDir='',
    [double]$Start=-1,
    [double]$Seconds=8,
    [int]$MaxW=1920,
    [int]$MaxH=1080,
    [switch]$Json
)
$ErrorActionPreference='Stop'; try{[Console]::OutputEncoding=[Text.Encoding]::UTF8}catch{}
$root=$PSScriptRoot; $ffmpeg=Join-Path $root 'tools\ffmpeg\ffmpeg.exe'; $ffprobe=Join-Path $root 'tools\ffmpeg\ffprobe.exe'
if(-not (Test-Path -LiteralPath $Video)){throw ('video not found: '+$Video)}
$di=Split-Path -Parent (Resolve-Path -LiteralPath $Video).Path; if(-not $OutDir){$OutDir=Join-Path $di '观感预览'}; if(-not (Test-Path -LiteralPath $OutDir)){New-Item -ItemType Directory -Path $OutDir -Force|Out-Null}
$base=[IO.Path]::GetFileNameWithoutExtension($Video)
$pr=& $ffprobe -v error -show_entries 'format=duration:stream=codec_type' -of json $Video | Out-String | ConvertFrom-Json
$dur=[double]$pr.format.duration; if($dur -le 0){$dur=0}; $hasAudio=@($pr.streams | Where-Object { $_.codec_type -eq 'audio' }).Count -gt 0
if($Start -lt 0){ $Start=[math]::Max(0.0, [math]::Min($dur*0.25, [math]::Max(0.0,$dur-1.0))) }; if($Seconds -le 0 -or ($dur -gt 0 -and $Start+$Seconds -gt $dur)){ $Seconds=[math]::Max(0.1, $dur-$Start) }
$looks=@{
  'clean'='null';
  'soft-glow'='format=gbrp,split[a][b];[b]gblur=sigma=12[bl];[a][bl]blend=all_mode=screen:all_opacity=0.12';
  'crt-lite'='format=gbrp,split[a][b];[b]gblur=sigma=8[bl];[a][bl]blend=all_mode=screen:all_opacity=0.08,format=yuv420p,drawgrid=w=iw:h=4:t=1:c=black@0.08,vignette=angle=PI/8';
  'film-grain'='noise=alls=6:allf=t+u';
  'sharp'='cas=strength=0.25';
  'deband'='gradfun=strength=0.6:radius=16'
}
$desc=@{ clean='不做处理（对照）'; 'soft-glow'='柔光/晕光：低对比或压缩素材显得更柔和'; 'crt-lite'='轻扫描线(4px 间 8% 黑线)+轻微暗角+晕光（模拟 CRT 观感，亮度和细节会略损失）'; 'film-grain'='轻微动态颗粒：掩盖色带但牺牲纯净度'; 'sharp'='CAS 锐化 0.25：提升主观锐度，过度会放大噪点'; 'deband'='gradfun 去色带：适合暗场景渐变' }
$out=Join-Path $OutDir ($base+'_look_'+$Look+'_preview.mp4')
$vf=('scale='+$MaxW+':'+$MaxH+':force_original_aspect_ratio=decrease:force_divisible_by=2:flags=lanczos,'+$looks[$Look]+',format=yuv420p')
$a=@('-y','-v','error','-ss',[string]$Start,'-t',[string]$Seconds,'-i',$Video,'-vf',$vf,'-map','0:v:0'); if($hasAudio){ $a+=@('-map','0:a:0?','-c:a','aac','-b:a','160k') } else { $a+=@('-an') }; $a+=@('-c:v','hevc_nvenc','-preset','p5','-rc','vbr','-cq','22','-b:v','0','-tag:v','hvc1','-pix_fmt','yuv420p','-color_primaries','bt709','-color_trc','bt709','-colorspace','bt709','-color_range','tv','-movflags','+faststart',$out)
$t0=Get-Date; & $ffmpeg @a; $code=$LASTEXITCODE; if($code -ne 0){ throw ('ffmpeg failed '+$code) }
$res=[ordered]@{ schema='chair.look.preview.v1'; video=$Video; look=$Look; description=$desc[$Look]; preview=$out; start=[math]::Round($Start,2); seconds=[math]::Round($Seconds,2); bytes=(Get-Item -LiteralPath $out).Length; elapsedSec=[math]::Round(((Get-Date)-$t0).TotalSeconds,1); note='仅生成可选观感预览文件，不改动原成片，不作为默认交付' }
if($Json){ $res|ConvertTo-Json -Depth 4 } else { 'LOOK_PREVIEW ' + $Look + ' -> ' + $out + ' (' + $res.elapsedSec + 's)' }