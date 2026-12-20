param([Parameter(Mandatory=$true)][string]$Subtitle,[string]$Video='',[string]$Out='',[switch]$Json)
$ErrorActionPreference='Stop'
try { [Console]::OutputEncoding=[Text.Encoding]::UTF8 } catch { }
$root=$PSScriptRoot
$py=Join-Path $root 'tools\asr\venv\Scripts\python.exe'
if(-not (Test-Path -LiteralPath $py)){ throw '缺少 Python 环境: tools/asr/venv' }
$a=@((Join-Path $root 'chair_subtitle_qc.py'),'--subtitle',$Subtitle,'--ffprobe',(Join-Path $root 'tools\ffmpeg\ffprobe.exe'))
if($Video){ $a += @('--video',$Video) }
if($Out){ $a += @('--out',$Out) }
if($Json){ $a += '--json' }
& $py @a
exit $LASTEXITCODE