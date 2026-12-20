param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][string]$Cover,
    [string]$Output = '',
    [switch]$NoFaststart,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$rootDir = $PSScriptRoot
$ffmpeg = Join-Path $rootDir 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $rootDir 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Video)) { throw ('找不到视频: ' + $Video) }
if (-not (Test-Path -LiteralPath $Cover)) { throw ('找不到封面: ' + $Cover) }
$ext = [IO.Path]::GetExtension($Video).ToLower()
if ($ext -ne '.mp4' -and $ext -ne '.m4v' -and $ext -ne '.mov') { throw '内嵌封面封装仅适用于 mp4/m4v/mov 容器' }
if (-not $Output) { $Output = Join-Path (Split-Path -Parent $Video) ([IO.Path]::GetFileNameWithoutExtension($Video) + '_cover.mp4') }
if ([IO.Path]::GetFullPath($Output) -eq [IO.Path]::GetFullPath($Video)) { throw '输出不能覆盖输入；请指定 -Output 或使用默认的 _cover.mp4 输出' }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('chair_cov_' + [Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    $jpg = Join-Path $tmp 'cover.jpg'
    & $ffmpeg -y -v error -i $Cover -q:v 2 $jpg 2>$null | Out-Null
    if (-not (Test-Path -LiteralPath $jpg)) { throw '封面图不是有效图片' }
    $args = @('-y','-v','error','-i',$Video,'-i',$jpg,'-map','0:v:0','-map','0:a?','-map','0:s?','-map','1:0','-c','copy','-metadata:s:v:1','title=Cover','-metadata:s:v:1','comment=Cover (front)','-disposition:v:1','attached_pic')
    if (-not $NoFaststart) { $args += @('-movflags','+faststart') }
    $args += $Output
    & $ffmpeg @args 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Output)) { throw ('封面封装失败 exit=' + $LASTEXITCODE) }
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
$p2 = & $ffprobe -v error -show_entries stream=index,codec_type,codec_name:stream_disposition=attached_pic,default:format=duration,size -of json $Output 2>$null | Out-String | ConvertFrom-Json
$covers = @($p2.streams | Where-Object { $_.codec_type -eq 'video' -and $_.disposition -and $_.disposition.attached_pic -eq 1 })
$res = [ordered]@{ schema='chair.attach_cover.v1'; video=$Video; cover=$Cover; output=$Output; outputSize=[long]$p2.format.size; duration=[double]$p2.format.duration; attachedCovers=@($covers | ForEach-Object { [ordered]@{ index=$_.index; codec=$_.codec_name } }) }
if ($Json) { $res | ConvertTo-Json -Depth 5 } else { 'ATTACHED ' + $Output + ' covers=' + $covers.Count }