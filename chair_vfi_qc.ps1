param([Parameter(Mandatory=$true)][string]$Video,[string]$Out='',[int]$SampleWidth=160,[double]$Start=0,[double]$End=-1,[int]$Threads=4,[switch]$Json,[string]$Extra='')
$ErrorActionPreference='Stop'
$root=$PSScriptRoot
$py=Join-Path $root 'tools\asr\venv\Scripts\python.exe'
if(-not (Test-Path -LiteralPath $py)){ throw '缺少 numpy Python 环境: tools/asr/venv' }
$script=Join-Path $root 'chair_vfi_qc.py'
$ff=Join-Path $root 'tools\ffmpeg\ffmpeg.exe'
$ffp=Join-Path $root 'tools\ffmpeg\ffprobe.exe'
$a=@($script,'--video',$Video,'--ffmpeg',$ff,'--ffprobe',$ffp,'--sample-width',[string]$SampleWidth,'--start',[string]$Start,'--end',[string]$End,'--threads',[string]$Threads)
if($Out){ $a += @('--out',$Out) }
if($Json){ $a += '--json' }
if($Extra){ $a += ($Extra -split ' ') }
& $py @a
exit $LASTEXITCODE