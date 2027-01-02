#requires -Version 5.1
<#
.SYNOPSIS
  Chair 可选工具：调用外部 alpha-aware-watermark + ProPainter 擦除静态水印/角标（慢速，高质量）。
.DESCRIPTION
  只读输入视频；需要用户提供与视频同尺寸的掩码 PNG（白色=要修补的水印像素）。
  依赖独立隔离目录（默认 D:/dsh/work/video/_aw_removal）：alpha 源码、propainter 权重、venv CUDA 环境。
  默认使用 NVENC 快速编码（AWM_FAST_NVENC=1），失败可加 -SlowX264。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][string]$Mask,
    [Parameter(Mandatory=$true)][string]$OutDir,
    [string]$Name = '',
    [string]$AlphaDir = 'D:/dsh/work/video/_aw_removal/alpha',
    [string]$PropainterDir = 'D:/dsh/work/video/_aw_removal/propainter',
    [string]$Python = 'D:/dsh/work/video/_aw_removal/venv/Scripts/python.exe',
    [string]$FfmpegDir = '',
    [int]$StartFrame = -1,
    [int]$EndFrame = -1,
    [switch]$SlowX264,
    [double]$ResizeRatio = 0,
    [switch]$SkipDiskCheck,
    [switch]$NoDetailRecovery,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Video -PathType Leaf)) { throw "找不到输入视频：$Video" }
if (-not (Test-Path -LiteralPath $Mask -PathType Leaf)) { throw "找不到掩码 PNG：$Mask" }
if (-not (Test-Path -LiteralPath $Python -PathType Leaf)) { throw "找不到 alpha-aware 的 Python：$Python（可用 -Python 指定）" }
if (-not (Test-Path -LiteralPath (Join-Path $AlphaDir 'watermark_remover'))) { throw "找不到 alpha-aware 源码目录：$AlphaDir（可用 -AlphaDir 指定）" }
if (-not (Test-Path -LiteralPath $PropainterDir)) { throw "找不到 ProPainter 目录：$PropainterDir（可用 -PropainterDir 指定）" }
if (-not $FfmpegDir) { $FfmpegDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'Chair/tools/ffmpeg' }
$ffmpeg = Join-Path $FfmpegDir 'ffmpeg.exe'
$ffprobe = Join-Path $FfmpegDir 'ffprobe.exe'
if (-not (Test-Path -LiteralPath $ffmpeg)) { $ffmpeg = 'ffmpeg' }
if (-not (Test-Path -LiteralPath $ffprobe)) { $ffprobe = 'ffprobe' }
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$inFull = (Resolve-Path -LiteralPath $Video).Path
$maskFull = (Resolve-Path -LiteralPath $Mask).Path
if (-not $Name) { $Name = [IO.Path]::GetFileNameWithoutExtension($inFull) + '_nowm.mp4' }
if ([IO.Path]::GetExtension($Name) -eq '') { $Name += '.mp4' }
$outFile = Join-Path $OutDir $Name
$tmpDir = Join-Path $OutDir '_alpha_tmp'
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
$argsList = @('-u','-m','watermark_remover.cli',$inFull,'--propainter',$PropainterDir,'--key-mask',$maskFull,'--fp16','-o',$outFile)
if ($NoDetailRecovery) { $argsList += '--no-detail-recovery' }
if ($ResizeRatio -gt 0) { $argsList += @('--resize-ratio', [string]$ResizeRatio) }
if ($StartFrame -ge 0 -and $EndFrame -gt $StartFrame) { $argsList += @('--frames', [string]$StartFrame, [string]$EndFrame) }
elseif ($StartFrame -ge 0) { throw '指定 -StartFrame 时必须同时给 -EndFrame（且 EndFrame > StartFrame）' }
$sw = [Diagnostics.Stopwatch]::StartNew()
$old = @{ EAP=$ErrorActionPreference; USERNAME=$env:USERNAME; USERPROFILE=$env:USERPROFILE; HOME=$env:HOME; TEMP=$env:TEMP; TMP=$env:TMP; TMPDIR=$env:TMPDIR; PATH=$env:PATH; PYTHONIOENCODING=$env:PYTHONIOENCODING; AWM_FAST_NVENC=$env:AWM_FAST_NVENC; AWM_SKIP_DISK_CHECK=$env:AWM_SKIP_DISK_CHECK; PYTHONUTF8=$env:PYTHONUTF8 }
$rc = 1; $errText = ''
try {
    if (-not $env:USERNAME) { $env:USERNAME = 'Administrator' }
    if (-not $env:USERPROFILE) { $env:USERPROFILE = 'C:\Users\Administrator' }
    if (-not $env:HOME) { $env:HOME = $env:USERPROFILE }
    $env:TEMP = $tmpDir; $env:TMP = $tmpDir; $env:TMPDIR = $tmpDir
    $env:PYTHONIOENCODING = 'utf-8'; $env:PYTHONUTF8 = '1'
    $env:PATH = ((Split-Path -Parent $Python) + ';' + (Split-Path -Parent $ffmpeg) + ';' + $env:PATH)
    if (-not $SlowX264) { $env:AWM_FAST_NVENC = '1' } else { Remove-Item Env:AWM_FAST_NVENC -ErrorAction SilentlyContinue }
    if ($SkipDiskCheck) { $env:AWM_SKIP_DISK_CHECK = '1' }
    Push-Location -LiteralPath $AlphaDir
    try {
        $ErrorActionPreference = 'Continue'
        & $Python @argsList 2>&1 | ForEach-Object { Write-Host ([string]$_) }
        $rc = $LASTEXITCODE
    } finally { Pop-Location; $ErrorActionPreference = $old.EAP }
    if ($rc -ne 0) { throw "alpha-aware 处理失败（exit=$rc）" }
    if (-not (Test-Path -LiteralPath $outFile -PathType Leaf)) { throw 'alpha-aware 结束但未找到输出文件' }
    $pr = & $ffprobe -v error -show_entries 'format=duration,size:stream=index,codec_type,codec_name,width,height,r_frame_rate,nb_frames' -of json $outFile | Out-String | ConvertFrom-Json
    $result = [ordered]@{ schema='chair.watermark_remove.v1'; ok=$true; method='alpha-aware-watermark 2.2.1 + ProPainter (external env)'; input=$inFull; mask=$maskFull; output=$outFile; elapsedSec=[math]::Round($sw.Elapsed.TotalSeconds,1); fastNvenc=(-not $SlowX264); probe=$pr }
    $jsonPath = [IO.Path]::ChangeExtension($outFile, '.wm_result.json')
    [IO.File]::WriteAllText($jsonPath, ($result | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
    if ($Json) { $result | ConvertTo-Json -Depth 8 } else { Write-Host ("WATERMARK_REMOVE ok exit=0 elapsed={0}s out={1}" -f $result.elapsedSec, $outFile) }
} catch {
    $errText = $_.Exception.Message
    $result = [ordered]@{ schema='chair.watermark_remove.v1'; ok=$false; input=$inFull; mask=$maskFull; output=$outFile; elapsedSec=[math]::Round($sw.Elapsed.TotalSeconds,1); error=$errText }
    if ($Json) { $result | ConvertTo-Json -Depth 4 } else { Write-Error $errText }
    exit 1
} finally {
    $env:USERNAME=$old.USERNAME; $env:USERPROFILE=$old.USERPROFILE; $env:HOME=$old.HOME; $env:TEMP=$old.TEMP; $env:TMP=$old.TMP; $env:TMPDIR=$old.TMPDIR; $env:PATH=$old.PATH; $env:PYTHONIOENCODING=$old.PYTHONIOENCODING; $env:PYTHONUTF8=$old.PYTHONUTF8; if ($null -ne $old.AWM_FAST_NVENC) { $env:AWM_FAST_NVENC=$old.AWM_FAST_NVENC } else { Remove-Item Env:AWM_FAST_NVENC -ErrorAction SilentlyContinue }; if ($null -ne $old.AWM_SKIP_DISK_CHECK) { $env:AWM_SKIP_DISK_CHECK=$old.AWM_SKIP_DISK_CHECK } else { Remove-Item Env:AWM_SKIP_DISK_CHECK -ErrorAction SilentlyContinue } }
