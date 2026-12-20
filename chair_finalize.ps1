param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$OutDir = '',
    [string]$Base = '',
    [string]$Title = '',
    [string]$Badge = '',
    [double]$Time = -1,
    [string]$Language = 'und',
    [switch]$DefaultSubtitle,
    [switch]$EmbedSubtitle,
    [switch]$EmbedCover,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
if (-not (Test-Path -LiteralPath $Video)) { throw ('找不到视频: ' + $Video) }
if (-not $OutDir) { $OutDir = Split-Path -Parent (Resolve-Path -LiteralPath $Video).Path }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
if (-not $Base) { $Base = [IO.Path]::GetFileNameWithoutExtension($Video) }
if (-not $Title) { $Title = [IO.Path]::GetFileNameWithoutExtension($Video) }
$root = $PSScriptRoot
$res = [ordered]@{ schema='chair.finalize.v1'; video=$Video; outDir=$OutDir; base=$Base }
# 1) cover
$covArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'chair_cover.ps1'),'-Video',$Video,'-OutDir',$OutDir,'-Base',$Base,'-Title',$Title,'-MaxWidth','1600','-Json')
if ($Badge) { $covArgs += @('-Badge',$Badge) }
if ($Time -ge 0) { $covArgs += @('-Time',[string]$Time) }
$cover = (& powershell.exe @covArgs | Out-String | ConvertFrom-Json); $res.cover = $cover.cover
# 2) subtitles (sidecar export from source)
$subArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'chair_subtitles.ps1'),'-Source',$Video,'-OutDir',$OutDir,'-Base',$Base,'-Json')
$subs = (& powershell.exe @subArgs | Out-String | ConvertFrom-Json); $res.subtitlesPresent = [bool]$subs.present; $res.srt = $subs.srt; $res.vtt = $subs.vtt
# 3) optional stream-copy remuxes
$cur = $Video
if ($EmbedSubtitle -and $subs.present -and $subs.srt) {
    $outSub = Join-Path $OutDir ($Base + '_sub.mp4')
    $a = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'chair_embed_subs.ps1'),'-Video',$cur,'-Subtitle',$subs.srt,'-Output',$outSub,'-Language',$Language,'-Json')
    if ($DefaultSubtitle) { $a += '-DefaultTrack' }
    $emb = (& powershell.exe @a | Out-String | ConvertFrom-Json); $cur = $emb.output; $res.subtitledVideo = $cur
}
if ($EmbedCover -and $res.cover) {
    $outCov = Join-Path $OutDir ($Base + '_final.mp4')
    $a = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $root 'chair_attach_cover.ps1'),'-Video',$cur,'-Cover',$res.cover,'-Output',$outCov,'-Json')
    $att = (& powershell.exe @a | Out-String | ConvertFrom-Json); $cur = $att.output; $res.attachedCoverVideo = $cur
}
$res.finalVideo = $cur
if ($Json) { $res | ConvertTo-Json -Depth 6 } else { 'FINALIZED cover=' + $res.cover + ' subtitles=' + $res.subtitlesPresent + ' final=' + $cur }