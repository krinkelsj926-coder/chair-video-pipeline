param(
    [Parameter(Mandatory=$true)][string]$Paths,
    [switch]$Recurse,
    [string]$OutDir = '',
    [double]$DurationTol = 1.2,
    [double]$Threshold = 0.80,
    [double]$SearchWindow = 0.5,
    [double]$CoarseThreshold = 0.45,
    [string]$CacheFile = '',
    [switch]$NoCache
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$rootDir = $PSScriptRoot
$ffmpeg = Join-Path $rootDir 'tools\ffmpeg\ffmpeg.exe'
$ffprobe = Join-Path $rootDir 'tools\ffmpeg\ffprobe.exe'
$inv = [System.Globalization.CultureInfo]::InvariantCulture
if (-not $OutDir) { $OutDir = Join-Path ([IO.Path]::GetTempPath()) ('chair_dupe_' + [Guid]::NewGuid().ToString('N')) }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
if (-not $CacheFile) { $CacheFile = Join-Path $rootDir 'cache\dupe_frames.json' }
$cacheOn = -not $NoCache
$script:cache = $null
if ($cacheOn -and (Test-Path -LiteralPath $CacheFile)) {
    try { $script:cache = Get-Content -LiteralPath $CacheFile -Raw -Encoding UTF8 | ConvertFrom-Json; if (-not $script:cache.files) { $script:cache = $null } } catch { $script:cache = $null }
}
if ($cacheOn -and -not $script:cache) { $script:cache = [pscustomobject]@{ schema='chair.dupe_cache.v1'; files=[pscustomobject]@{} } }
$script:fileCacheKey = @{}
$script:cacheOn = $cacheOn
$script:inv = $inv
$cacheDir = Split-Path -Parent $CacheFile
if ($cacheOn -and $cacheDir -and -not (Test-Path -LiteralPath $cacheDir)) { New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null }
$workDir = Join-Path $OutDir '_frames'
if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force }
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
$extRe = '\.(mp4|mkv|mov|webm|m4v|avi|flv|wmv|m2ts|ts|rmvb)$'
$dirs = @($Paths -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$files = @()
foreach ($d in $dirs) {
    if (-not (Test-Path -LiteralPath $d)) { Write-Warning ('路径不存在: ' + $d); continue }
    $item = Get-Item -LiteralPath $d
    if ($item.PSIsContainer) {
        $opts = @{ LiteralPath = $item.FullName; File = $true }
        if ($Recurse) { $opts.Recurse = $true }
        $files += @(Get-ChildItem @opts | Where-Object { $_.Extension -match $extRe })
    } elseif ($item.Extension -match $extRe) { $files += $item }
}
$files = @($files | Sort-Object FullName -Unique)
Write-Output ('SCAN files=' + $files.Count)
$meta = @()
foreach ($f in $files) {
    try {
        $raw = & $ffprobe -v error -show_entries 'format=duration,size,bit_rate:stream=index,codec_type,codec_name,width,height,r_frame_rate,avg_frame_rate,bit_rate,pix_fmt' -of json $f.FullName 2>$null | Out-String
        $j = $raw | ConvertFrom-Json
        $v = @($j.streams | Where-Object { $_.codec_type -eq 'video' })[0]
        $a = @($j.streams | Where-Object { $_.codec_type -eq 'audio' })[0]
        if (-not $v) { continue }
        $fps = 0.0; $fr = [string]$v.r_frame_rate; if ($fr -match '^(\d+)/(\d+)$') { if ([double]$Matches[2] -gt 0) { $fps = [double]$Matches[1] / [double]$Matches[2] } }
        $ab = 0.0; if ($j.format.bit_rate) { [void][double]::TryParse([string]$j.format.bit_rate, [ref]$ab) }
        $mtimeTicks = $f.LastWriteTimeUtc.Ticks
        $script:fileCacheKey[$f.FullName] = ($f.FullName.ToLowerInvariant() + '|' + [long]$j.format.size + '|' + $mtimeTicks)
        $meta += [ordered]@{ full=$f.FullName; name=$f.Name; dir=$f.DirectoryName; ext=$f.Extension.ToLower(); duration=[double]$j.format.duration; size=[long]$j.format.size; bitrate=$ab; width=[int]$v.width; height=[int]$v.height; fps=[math]::Round($fps,3); vcodec=[string]$v.codec_name; acodec=if($a){[string]$a.codec_name}else{''}; aspect=([double]$v.width/[double]$v.height) }
    } catch { Write-Warning ('probe fail: ' + $f.FullName) }
}
$meta = @($meta | Where-Object { $_.duration -gt 1.0 })
Write-Output ('PROBED files=' + $meta.Count)
$frameCache = @{}; $bframeCache = @{}
function Get-Frame([string]$path, [double]$time, [string]$tag) {
    $key = $path + '|' + [math]::Round($time, 3).ToString($inv)
    if ($script:frameCache.ContainsKey($key)) { return $script:frameCache[$key] }
    $timeKey = [math]::Round($time, 3).ToString($inv)
    $fkey = $script:fileCacheKey[$path]
    $ent = $null
    if ($script:cacheOn -and $fkey) {
        $ep = $script:cache.files.PSObject.Properties[$fkey]
        if ($ep) {
            $ent = $ep.Value
            $fp = $ent.frames.PSObject.Properties[$timeKey]
            if ($fp -and $fp.Value) { try { $cb = [Convert]::FromBase64String([string]$fp.Value); if ($cb.Length -eq 1024) { $script:frameCache[$key] = $cb; return $cb } } catch { } }
        }
    }
    $hf = [BitConverter]::ToString([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($key))).Replace('-','')
    $out = Join-Path $script:workDir ($hf + '.gray')
    if ($time -lt 0) { $time = 0 }
    & $script:ffmpeg -y -v error -ss ([math]::Round($time, 3).ToString($inv)) -i $path -frames:v 1 -vf 'scale=32:32:flags=bilinear,format=gray' -f rawvideo -pix_fmt gray $out 2>$null | Out-Null
    $bytes = $null
    if (Test-Path -LiteralPath $out) { try { $bytes = [IO.File]::ReadAllBytes($out) } catch { $bytes = $null } }
    if ($bytes -and $bytes.Length -ne 1024) { $bytes = $null }
    if ($bytes -and $script:cacheOn -and $fkey) {
        if (-not $ent) { $ent = [pscustomobject]@{ frames=[pscustomobject]@{} }; $script:cache.files | Add-Member -NotePropertyName $fkey -NotePropertyValue $ent -Force }
        $ent.frames | Add-Member -NotePropertyName $timeKey -NotePropertyValue ([Convert]::ToBase64String($bytes)) -Force
    }
    $script:frameCache[$key] = $bytes
    return $bytes
}
function Get-Corr([byte[]]$a, [byte[]]$b) {
    if (-not $a -or -not $b -or $a.Length -ne $b.Length) { return -1.0 }
    $n = $a.Length; $sa = 0.0; $sb = 0.0
    for ($i=0; $i -lt $n; $i++) { $sa += $a[$i]; $sb += $b[$i] }
    $ma = $sa / $n; $mb = $sb / $n
    $num = 0.0; $da = 0.0; $db = 0.0
    for ($i=0; $i -lt $n; $i++) { $xa = $a[$i] - $ma; $xb = $b[$i] - $mb; $num += $xa * $xb; $da += $xa * $xa; $db += $xb * $xb }
    if ($da -le 1e-9 -or $db -le 1e-9) { return 0.0 }
    return $num / [math]::Sqrt($da * $db)
}
$pairs = @()
$posList = @(0.25, 0.5, 0.75)
$offList = @(0.0, -0.5, 0.5, -0.25, 0.25)
for ($i=0; $i -lt $meta.Count; $i++) {
    for ($j=$i+1; $j -lt $meta.Count; $j++) {
        $a = $meta[$i]; $b = $meta[$j]
        if ([math]::Abs($a.duration - $b.duration) -gt $DurationTol) { continue }
        if ([math]::Abs($a.aspect - $b.aspect) -gt ([math]::Max(0.04, 0.03 * $a.aspect))) { continue }
        # 粗筛：只看中点帧，廉价过滤掉绝大部分同长度但无关的视频（缓存复用，每个文件只需抽一次中点帧）
        if ($CoarseThreshold -gt 0) {
            $ca = Get-Frame $a.full ($a.duration * 0.5) $a.full
            $cb = Get-Frame $b.full ($b.duration * 0.5) $b.full
            if (-not $ca -or -not $cb) { continue }
            if ((Get-Corr $ca $cb) -lt $CoarseThreshold) { continue }
        }
        $scores = @()
        foreach ($pos in $posList) {
            $fa = Get-Frame $a.full ($a.duration * $pos) $a.full
            if (-not $fa) { continue }
            $best = -1.0
            $w = [math]::Min($SearchWindow, [math]::Max(0.0, $a.duration * 0.01))
            foreach ($k in $offList) {
                $t = $b.duration * $pos + $k * $w
                $fb = Get-Frame $b.full $t $b.full
                if ($fb) { $c = Get-Corr $fa $fb; if ($c -gt $best) { $best = $c } }
            }
            if ($best -ge 0) { $scores += $best }
        }
        if ($scores.Count -eq 0) { continue }
        $avg = ($scores | Measure-Object -Average).Average
        if ($avg -ge $Threshold) {
            $pairs += [ordered]@{ a=$i; b=$j; score=[math]::Round($avg,4); frames=@($scores | ForEach-Object { [math]::Round($_,3) }) }
            Write-Output ('DUP? ' + [math]::Round($avg,3) + '  ' + $a.name + '  <=>  ' + $b.name)
        }
    }
}
# union-find groups
$parent = @{}; for ($i=0; $i -lt $meta.Count; $i++) { $parent[$i] = $i }
function Find-Parent([int]$x) { while ($script:parent[$x] -ne $x) { $script:parent[$x] = $script:parent[$script:parent[$x]]; $x = $script:parent[$x] }; return $x }
foreach ($p in $pairs) { $ra = Find-Parent $p.a; $rb = Find-Parent $p.b; if ($ra -ne $rb) { $script:parent[$rb] = $ra } }
$groupsMap = @{}
foreach ($p in $pairs) { $r = Find-Parent $p.a; if (-not $groupsMap.ContainsKey($r)) { $groupsMap[$r] = New-Object System.Collections.ArrayList }; foreach ($x in @($p.a,$p.b)) { if (-not $groupsMap[$r].Contains($x)) { [void]$groupsMap[$r].Add($x) } } }
function Get-CodecRank([string]$c) { switch ($c.ToLower()) { 'av1' { return 5 } 'hevc' { return 4 } 'vp9' { return 3 } 'h264' { return 2 } 'mpeg4' { return 1 } default { return 0 } } }
$groups = @(); $gi = 0
foreach ($kv in ($groupsMap.GetEnumerator() | Sort-Object { $_.Value[0] })) {
    $gi++
    $members = @($kv.Value | ForEach-Object { $meta[$_] })
    $keep = $members | Sort-Object @{Expression={ $_.width * $_.height }; Descending=$true}, @{Expression={ $_.fps }; Descending=$true}, @{Expression={ Get-CodecRank $_.vcodec }; Descending=$true}, @{Expression={ $_.bitrate }; Descending=$true}, @{Expression={ $_.size }; Descending=$true} | Select-Object -First 1
    $groups += [ordered]@{ group=('G' + $gi); keep=$keep.full; members=@($members | ForEach-Object { [ordered]@{ full=$_.full; name=$_.name; dir=$_.dir; duration=$_.duration; size=$_.size; bitrate=$_.bitrate; width=$_.width; height=$_.height; fps=$_.fps; vcodec=$_.vcodec; acodec=$_.acodec } }) }
}
$res = [ordered]@{ schema='chair.dupe_scan.v1'; generatedAt=(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); paths=$dirs; files=$meta.Count; pairs=$pairs; groups=$groups }
$jsonPath = Join-Path $OutDir 'dupe_scan.json'
[IO.File]::WriteAllText($jsonPath, ($res | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
$md = @('# 重复视频自动核对报告','',('扫描文件: ' + $meta.Count + '，疑似同内容组: ' + $groups.Count),'')
foreach ($g in $groups) { $md += ('## ' + $g.group); foreach ($m in $g.members) { $mark = if ($m.full -eq $g.keep) { '[保留]' } else { '[重复]' }; $md += ('- ' + $mark + ' ' + $m.full + '  (' + $m.width + 'x' + $m.height + ' ' + $m.fps + 'fps ' + $m.vcodec + ' ' + [math]::Round($m.bitrate/1000,0) + 'k)') }; $md += '' }
$mdPath = Join-Path $OutDir 'dupe_scan.md'
[IO.File]::WriteAllText($mdPath, ($md -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
if ($script:cacheOn) { try { [IO.File]::WriteAllText($CacheFile, ($script:cache | ConvertTo-Json -Depth 8 -Compress), (New-Object System.Text.UTF8Encoding($false))); Write-Output ('CACHE=' + $CacheFile) } catch { Write-Warning ('缓存写入失败: ' + $_.Exception.Message) } }
Write-Output ('GROUPS=' + $groups.Count + ' JSON=' + $jsonPath)