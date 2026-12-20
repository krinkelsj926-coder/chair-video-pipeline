param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir='',
    [string]$Base='',
    [string]$Python='',
    [string]$Model='large-v3-turbo',
    [string]$Language='auto',
    [ValidateSet('transcribe','translate')][string]$Task='transcribe',
    [string]$Device='auto',
    [string]$ComputeType='auto',
    [int]$BeamSize=5,
    [switch]$NoVad,
    [string]$InitialPrompt='',
    [string]$OutSrt='',
    [string]$OutVtt='',
    [int]$TimeoutSec=0,
    [switch]$Json
)
$ErrorActionPreference='Continue'
try { [Console]::OutputEncoding=[Text.Encoding]::UTF8 } catch {}
$root=$PSScriptRoot; $ffmpeg=Join-Path $root 'tools\ffmpeg\ffmpeg.exe'
if(-not (Test-Path -LiteralPath $Video)){ throw ('找不到视频: '+$Video) }
$full=(Resolve-Path -LiteralPath $Video).Path; $vdir=Split-Path -Parent $full; if(-not $Base){ $Base=[IO.Path]::GetFileNameWithoutExtension($full) }
if(-not $OutDir){ $OutDir=$vdir }; if(-not (Test-Path -LiteralPath $OutDir)){ New-Item -ItemType Directory -Path $OutDir -Force|Out-Null }; $OutDir=(Resolve-Path -LiteralPath $OutDir).Path
if(-not $Python){ $Python=Join-Path $root 'tools\asr\venv\Scripts\python.exe' }
if(-not (Test-Path -LiteralPath $Python)){ $Python=$env:CHAIR_ASR_PYTHON }; if(-not $Python -or -not (Test-Path -LiteralPath $Python)){ throw ('找不到 ASR Python 环境，请先安装 faster-whisper 或传 -Python（默认期望 '+$root+'\tools\asr\venv\Scripts\python.exe）') }
$modelsDir=Join-Path $root 'tools\asr\models'; if(-not (Test-Path -LiteralPath $modelsDir)){ New-Item -ItemType Directory -Path $modelsDir -Force|Out-Null }
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('chair_asr_'+[Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $tmp -Force|Out-Null
$wav=Join-Path $tmp 'audio.wav'; $tsrt=Join-Path $tmp 'raw.srt'; $tvtt=Join-Path $tmp 'raw.vtt'
& $ffmpeg -y -hide_banner -v error -i $full -vn -map 0:a:0 -ac 1 -ar 16000 -c:a pcm_s16le $wav 2>$null | Out-Null; if($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $wav)){ Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue; throw '提取音轨失败（源无音轨或音频无法解码）' }
$args=@((Join-Path $root 'chair_asr.py'),'--input',$wav,'--out-srt',$tsrt,'--out-vtt',$tvtt,'--model',$Model,'--language',$Language,'--task',$Task,'--device',$Device,'--compute-type',$ComputeType,'--beam-size',[string]$BeamSize,'--download-root',$modelsDir,'--json'); if($NoVad){ $args+='--no-vad' }; if($InitialPrompt){ $args+=@('--initial-prompt',$InitialPrompt) }
$raw=(& $Python @args 2>&1 | Out-String); $code=$LASTEXITCODE; if($code -ne 0){ Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue; throw ('ASR 失败 exit='+$code+' '+$raw.Substring(0,[math]::Min(600,$raw.Length))) }
$info=$null; try{ $info=($raw.Trim() -split "`r?`n")[-1] | ConvertFrom-Json }catch{ Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue; throw ('ASR 输出解析失败: '+$raw.Substring(0,[math]::Min(300,$raw.Length))) }
$lang=[string]$info.language; if(-not $lang){ $lang='und' }; $lmap=@{ 'zh'='zh'; 'en'='en'; 'ja'='ja'; 'ko'='ko'; 'ru'='ru'; 'fr'='fr'; 'de'='de'; 'es'='es'; 'it'='it'; 'pt'='pt'; 'yue'='yue' }; if($lmap.ContainsKey($lang)){ $lang=$lmap[$lang] }
if(-not $OutSrt){ $OutSrt=Join-Path $OutDir ($Base+'.'+$lang+'.srt') }; if(-not $OutVtt){ $OutVtt=Join-Path $OutDir ($Base+'.'+$lang+'.vtt') }
Copy-Item -LiteralPath $tsrt -Destination $OutSrt -Force; Copy-Item -LiteralPath $tvtt -Destination $OutVtt -Force
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
$res=[ordered]@{ schema='chair.asr.v1'; video=$full; srt=$OutSrt; vtt=$OutVtt; language=$lang; languageProbability=$info.languageProbability; cues=$info.cues; model=$info.model; device=$info.device; computeType=$info.compute_type; duration=$info.duration; elapsedSec=$info.elapsedSec; task=$info.task }
if($Json){ $res|ConvertTo-Json -Depth 5 } else { 'ASR '+$Base+' lang='+$lang+' cues='+$info.cues+' device='+$info.device+' sec='+$info.elapsedSec+' srt='+$OutSrt }