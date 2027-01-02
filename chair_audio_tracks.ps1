param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][string]$Source,
    [string]$OutDir = '',
    [string]$Name = '',
    [string]$ExtraBitrate = '320k',
    [switch]$Force,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$root = $PSScriptRoot
$ff = Join-Path $root 'tools\ffmpeg\ffmpeg.exe'
$fp = Join-Path $root 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Video)) { Write-Error ('找不到成片: ' + $Video); exit 2 }
if (-not (Test-Path -LiteralPath $Source)) { Write-Error ('找不到源文件: ' + $Source); exit 2 }
if (-not $OutDir) { $OutDir = Split-Path -Parent $Video }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$vExt = [IO.Path]::GetExtension($Video); if (-not $vExt) { $vExt = '.mp4' }
$vBase = [IO.Path]::GetFileNameWithoutExtension($Video)
if (-not $Name) { $Name = $vBase + '_multitrack' + $vExt }
$outPath = Join-Path $OutDir $Name
if ([IO.Path]::GetFullPath($outPath).ToLowerInvariant() -eq [IO.Path]::GetFullPath($Video).ToLowerInvariant()) { Write-Error '输出不能覆盖输入成片；请用 -OutDir/-Name'; exit 2 }
if ((Test-Path -LiteralPath $outPath) -and -not $Force) { Write-Error ('输出已存在: ' + $outPath + '（加 -Force 覆盖）'); exit 2 }
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try {
    $vj = & $fp -v error -show_entries 'stream=index,codec_type,codec_name,channels:stream_tags=language,title:stream_disposition=default,attached_pic' -of json $Video 2>$null | ConvertFrom-Json
    $sj = & $fp -v error -select_streams a -show_entries 'stream=index,codec_name,channels,sample_rate:stream_tags=language,title:stream_disposition=default' -of json $Source 2>$null | ConvertFrom-Json
} finally { $ErrorActionPreference = $old }
$srcAudio = @($sj.streams)
if ($srcAudio.Count -lt 2) { Write-Error ('源文件只有 ' + $srcAudio.Count + ' 条音轨，无需多音轨封装'); exit 2 }
$primary = 0
for ($i = 0; $i -lt $srcAudio.Count; $i++) { if ($srcAudio[$i].disposition -and [int]$srcAudio[$i].disposition.default -eq 1) { $primary = $i; break } }
$extras = @(); for ($i = 0; $i -lt $srcAudio.Count; $i++) { if ($i -ne $primary) { $extras += $i } }
$finalHasAudio = (@($vj.streams | Where-Object { $_.codec_type -eq 'audio' }).Count -gt 0)
# 保留原内嵌封面：先抽出，完成多音轨封装后再用 chair_attach_cover 嵌回
$coverTmp = ''
$coverStream = @($vj.streams | Where-Object { $_.codec_type -eq 'video' -and $_.disposition -and [int]$_.disposition.attached_pic -eq 1 }) | Select-Object -First 1
if ($coverStream) {
    $coverTmp = Join-Path $OutDir ($vBase + '_multitrack_cover_' + $PID + '.jpg')
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $ff -y -v error -i $Video -map ('0:' + [int]$coverStream.index) -frames:v 1 -c copy $coverTmp 2>$null | Out-Null } finally { $ErrorActionPreference = $old }
    if (-not (Test-Path -LiteralPath $coverTmp) -or ((Get-Item -LiteralPath $coverTmp).Length -lt 1000)) { $coverTmp = '' }
}
$argsList = @('-y','-v','error','-i',$Video,'-i',$Source,'-map','0:v:0','-map','0:s?')
$tracks = @()
$p = $srcAudio[$primary]
$plang = ''; $ptitle = ''
try { if ($p.tags -and $p.tags.language) { $plang = [string]$p.tags.language } } catch { }
try { if ($p.tags -and $p.tags.title) { $ptitle = [string]$p.tags.title } } catch { }
$argsList += @('-c:v','copy','-c:s','copy')
if ($finalHasAudio) { $argsList += @('-map','0:a:0?','-c:a:0','copy') } else { $argsList += @('-map',('1:a:' + $primary),'-c:a:0','aac','-b:a:0','256k','-ar:a:0','48000') }
if ($plang) { $argsList += @('-metadata:s:a:0',('language=' + $plang)) }
if ($ptitle) { $argsList += @('-metadata:s:a:0',('title=' + $ptitle)) }
$argsList += @('-disposition:a:0','default')
$tracks += [pscustomobject]@{ index=0; role='primary'; sourceStreamId=[int]$primary; codec='aac'; bitrate='copy/256k'; language=$plang; title=$ptitle }
$oa = 1
foreach ($ei in $extras) {
    $e = $srcAudio[$ei]
    $ech = 2; try { $ech = [int]$e.channels } catch { }
    $ebr = $ExtraBitrate; if ($ech -gt 2 -and $ExtraBitrate -eq '320k') { $ebr = '384k' }
    $lang = ''; $title = ''
    try { if ($e.tags -and $e.tags.language) { $lang = [string]$e.tags.language } } catch { }
    try { if ($e.tags -and $e.tags.title) { $title = [string]$e.tags.title } } catch { }
    $argsList += @('-map',('1:a:' + $ei),('-c:a:' + $oa),'aac',('-b:a:' + $oa),$ebr,('-ar:a:' + $oa),'48000',('-disposition:a:' + $oa),'0')
    if ($lang) { $argsList += @(('-metadata:s:a:' + $oa),('language=' + $lang)) }
    if ($title) { $argsList += @(('-metadata:s:a:' + $oa),('title=' + $title)) }
    $tracks += [pscustomobject]@{ index=$oa; role='extra'; sourceStreamId=[int]$ei; codec='aac'; bitrate=$ebr; language=$lang; title=$title }
    $oa++
}
$argsList += @('-shortest','-movflags','+faststart',$outPath)
$old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try { $ffOut = & $ff @argsList 2>&1 | Out-String; $rc = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
if ($rc -eq 0 -and $coverTmp -and (Test-Path -LiteralPath $outPath)) {
    $attachScript = Join-Path $root 'chair_attach_cover.ps1'
    if (Test-Path -LiteralPath $attachScript) {
        $embedTmp = $outPath + '.embedtmp.mp4'
        $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $attachScript -Video $outPath -Cover $coverTmp -Output $embedTmp -Json 2>$null | Out-Null } finally { $ErrorActionPreference = $old }
        if ((Test-Path -LiteralPath $embedTmp) -and ((Get-Item -LiteralPath $embedTmp).Length -gt 1024)) { Move-Item -LiteralPath $embedTmp -Destination $outPath -Force } else { Remove-Item -LiteralPath $embedTmp -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $coverTmp -Force -ErrorAction SilentlyContinue
}
if ($rc -ne 0 -or -not (Test-Path -LiteralPath $outPath) -or ((Get-Item -LiteralPath $outPath).Length -lt 1024)) { Write-Error ('多音轨封装失败 exit=' + $rc + ' ' + $ffOut.Trim()); exit 1 }
$result = [ordered]@{ schema='chair.audio_tracks.v1'; video=$Video; source=$Source; output=$outPath; trackCount=$tracks.Count; extrasPreserved=$extras.Count; tracks=$tracks }
if ($Json) { $result | ConvertTo-Json -Depth 6 } else { 'AUDIO_TRACKS ok tracks=' + $tracks.Count + ' extras=' + $extras.Count + ' out=' + $outPath }
exit 0