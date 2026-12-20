param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][string]$Subtitle,
    [string]$OutDir='',
    [string]$Python='',
    [string]$Model='small',
    [string]$Language='auto',
    [string]$Device='auto',
    [string]$ComputeType='auto',
    [string]$ShiftOut='',
    [switch]$Json
)
$ErrorActionPreference='Stop'
try { [Console]::OutputEncoding=[Text.Encoding]::UTF8 } catch {}
$root=$PSScriptRoot; $ffmpeg=Join-Path $root 'tools\ffmpeg\ffmpeg.exe'
if(-not (Test-Path -LiteralPath $Video)){ throw ('找不到视频: '+$Video) }
if(-not (Test-Path -LiteralPath $Subtitle)){ throw ('找不到字幕: '+$Subtitle) }
$full=(Resolve-Path -LiteralPath $Video).Path; $sub=(Resolve-Path -LiteralPath $Subtitle).Path
if(-not $OutDir){ $OutDir=Split-Path -Parent $sub }; if(-not (Test-Path -LiteralPath $OutDir)){ New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
if(-not $Python){ $Python=Join-Path $root 'tools\asr\venv\Scripts\python.exe' }
if(-not (Test-Path -LiteralPath $Python)){ throw ('找不到 ASR Python 环境（默认 '+$Python+'）') }
$modelsDir=Join-Path $root 'tools\asr\models'
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('chair_align_'+[Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$wav=Join-Path $tmp 'audio.wav'
try {
    & $ffmpeg -y -hide_banner -v error -i $full -vn -map 0:a:0 -ac 1 -ar 16000 -c:a pcm_s16le $wav 2>$null | Out-Null
    if($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $wav)){ throw '提取音轨失败（视频无音轨或无法解码）' }
    $args=@((Join-Path $root 'chair_subtitle_align.py'),'--wav',$wav,'--subtitle',$sub,'--model',$Model,'--language',$Language,'--device',$Device,'--compute-type',$ComputeType,'--download-root',$modelsDir,'--json')
    if($ShiftOut){ $args+=@('--write-shifted',$ShiftOut) }
    $raw=(& $Python @args 2>&1 | Out-String); $code=$LASTEXITCODE
    if($code -ne 0){ throw ('对齐检测失败 exit='+$code+' '+$raw.Substring(0,[math]::Min(600,$raw.Length))) }
    $obj=($raw.Trim() -split "`r?`n")[-1] | ConvertFrom-Json
    if($Json){ $obj | ConvertTo-Json -Depth 8 }
    else { 'SUB_ALIGN verdict=' + $obj.verdict + ' cues=' + $obj.cues + ' coverage=' + [math]::Round([double]$obj.coverage*100) + '% bestShift=' + $obj.bestShiftSec + 's' }
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }