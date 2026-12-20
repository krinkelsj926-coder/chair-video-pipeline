param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][string]$Subtitle,
    [string]$Output = '',
    [string]$Language = 'und',
    [switch]$DefaultTrack,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$rootDir = $PSScriptRoot
$ffmpeg = Join-Path $rootDir 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $rootDir 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Video)) { throw ('找不到视频: ' + $Video) }
if (-not (Test-Path -LiteralPath $Subtitle)) { throw ('找不到字幕: ' + $Subtitle) }
$ext = [IO.Path]::GetExtension($Video).ToLower()
if ($ext -ne '.mp4' -and $ext -ne '.m4v' -and $ext -ne '.mov') { throw 'mov_text 字幕轨封装仅适用于 mp4/m4v/mov 容器' }
if (-not $Output) { $Output = Join-Path (Split-Path -Parent $Video) ([IO.Path]::GetFileNameWithoutExtension($Video) + '_sub.mp4') }
if ([IO.Path]::GetFullPath($Output) -eq [IO.Path]::GetFullPath($Video)) { throw '输出不能覆盖输入；请指定 -Output 或使用默认的 _sub.mp4 输出' }
$probe = & $ffprobe -v error -show_entries stream=index,codec_type,codec_name:stream_disposition=attached_pic -of json $Video 2>$null | Out-String | ConvertFrom-Json
$existingSub = 0; foreach ($st in @($probe.streams)) { if ($st.codec_type -eq 'subtitle') { $existingSub++ } }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('chair_emb_' + [Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    # 先统一转成 SRT，保证 VTT/ASS/TXT 都能被 mov_text 正确封装
    $srt = Join-Path $tmp 'in.srt'
    & $ffmpeg -y -v error -i $Subtitle -c:s srt $srt 2>$null | Out-Null
    if (-not (Test-Path -LiteralPath $srt)) { throw '字幕转 SRT 失败' }
    $subIdx = $existingSub
    $disp = if ($DefaultTrack) { 'default' } else { '0' }
    $args = @('-y','-v','error','-i',$Video,'-i',$srt,'-map','0:v','-map','0:a?','-map','0:s?','-map','1:0','-c','copy','-c:s','mov_text',('-metadata:s:s:' + $subIdx),('language=' + $Language),('-disposition:s:' + $subIdx),$disp,'-movflags','+faststart',$Output)
    & $ffmpeg @args 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Output)) { throw ('字幕封装失败 exit=' + $LASTEXITCODE) }
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
$p2 = & $ffprobe -v error -show_entries stream=index,codec_type,codec_name:stream_tags=language:format=duration,size -of json $Output 2>$null | Out-String | ConvertFrom-Json
$subStreams = @($p2.streams | Where-Object { $_.codec_type -eq 'subtitle' })
$res = [ordered]@{ schema='chair.embed_subs.v1'; video=$Video; subtitle=$Subtitle; output=$Output; outputSize=[long]$p2.format.size; duration=[double]$p2.format.duration; subtitleStreams=@($subStreams | ForEach-Object { [ordered]@{ index=$_.index; codec=$_.codec_name; language=$_.tags.language } }); defaultTrack=[bool]$DefaultTrack }
if ($Json) { $res | ConvertTo-Json -Depth 5 } else { 'EMBEDDED ' + $Output + ' subs=' + $subStreams.Count }