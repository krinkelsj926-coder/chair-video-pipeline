param(
    [Parameter(Mandatory=$true)][string]$Source,
    [string]$OutDir = '',
    [string]$Base = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$rootDir = $PSScriptRoot
$ffmpeg = Join-Path $rootDir 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $rootDir 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Source)) { throw ('找不到源视频: ' + $Source) }
if (-not $OutDir) { $OutDir = Split-Path -Parent $Source }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
if (-not $Base) { $Base = [IO.Path]::GetFileNameWithoutExtension($Source) }
$textCodecs = @('subrip','ass','ssa','webvtt','mov_text','text','utf8')
function Convert-SrtToVtt([string]$srtPath, [string]$vttPath) {
    $lines = @(Get-Content -LiteralPath $srtPath -Encoding UTF8 -ErrorAction Stop)
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('WEBVTT'); $out.Add('')
    foreach ($ln in $lines) {
        if ($ln -match '^\s*\d+\s*$') { continue }
        if ($ln -match '^(\d{2}:\d{2}:\d{2}),(\d{3})\s*-->\s*(\d{2}:\d{2}:\d{2}),(\d{3})') {
            $out.Add((($ln -replace ',', '.') -replace '\s+$','')); continue
        }
        $out.Add($ln)
    }
    [IO.File]::WriteAllText($vttPath, (($out -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}
function Count-Cues([string]$srtPath) { if (Test-Path -LiteralPath $srtPath) { return @(Select-String -LiteralPath $srtPath -Pattern '^\s*\d{2}:\d{2}:\d{2},\d{3}\s*-->').Count } else { return 0 } }
$origin = 'none'; $srtOut = ''; $vttOut = ''; $lang = ''; $srcPath = ''
$probe = & $ffprobe -v error -show_entries stream=index,codec_type,codec_name:stream_tags=language,title -of json $Source 2>$null | Out-String | ConvertFrom-Json
$subIdx = -1; $subCodec = ''; $subLang = ''
if ($probe -and $probe.streams) {
    foreach ($st in @($probe.streams)) {
        if ($st.codec_type -eq 'subtitle' -and ($textCodecs -contains [string]$st.codec_name)) { $subIdx = [int]$st.index; $subCodec = [string]$st.codec_name; if ($st.tags -and $st.tags.language) { $subLang = [string]$st.tags.language }; break }
    }
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('chair_subs_' + [Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    if ($subIdx -ge 0) {
        $srtOut = Join-Path $OutDir ($Base + '.srt'); $vttOut = Join-Path $OutDir ($Base + '.vtt')
        $tmpSrt = Join-Path $tmp 'sub.srt'
        & $ffmpeg -y -v error -i $Source -map ('0:' + $subIdx) -c:s srt $tmpSrt 2>$null | Out-Null
        if (-not (Test-Path -LiteralPath $tmpSrt)) { throw ('字幕轨提取失败: ' + $subCodec) }
        Copy-Item -LiteralPath $tmpSrt -Destination $srtOut -Force
        Convert-SrtToVtt $srtOut $vttOut
        $origin = 'embedded'; $lang = $subLang; $srcPath = $Source
    } else {
        $dir = Split-Path -Parent $Source; $stem = [IO.Path]::GetFileNameWithoutExtension($Source)
        $cand = $null; foreach ($ext in @('.srt','.vtt','.ass','.ssa')) { $q = Join-Path $dir ($stem + $ext); if (Test-Path -LiteralPath $q) { $cand = $q; break } }
        if ($cand) {
            $srtOut = Join-Path $OutDir ($Base + '.srt'); $vttOut = Join-Path $OutDir ($Base + '.vtt')
            $tmpSrt = Join-Path $tmp 'sub.srt'
            if ([IO.Path]::GetExtension($cand).ToLower() -eq '.srt') { Copy-Item -LiteralPath $cand -Destination $tmpSrt -Force } else { & $ffmpeg -y -v error -i $cand $tmpSrt 2>$null | Out-Null }
            if (Test-Path -LiteralPath $tmpSrt) { Copy-Item -LiteralPath $tmpSrt -Destination $srtOut -Force; Convert-SrtToVtt $srtOut $vttOut; $origin = 'sidecar'; $srcPath = $cand } else { $srtOut = ''; $vttOut = ''; $origin = 'none' }
        }
    }
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
$cues = 0; if ($srtOut) { $cues = Count-Cues $srtOut }
$res = [ordered]@{ schema='chair.subtitles.v1'; video=$Source; present=($origin -ne 'none' -and $cues -gt 0); origin=$origin; language=$lang; sourceSubtitle=$srcPath; srt=$srtOut; vtt=$vttOut; cues=$cues }
if ($Json) { $res | ConvertTo-Json -Depth 4 } elseif ($res.present) { 'SUBTITLES ' + $srtOut + ' / ' + $vttOut + ' cues=' + $cues + ' origin=' + $origin } else { 'NO_SUBTITLES' }