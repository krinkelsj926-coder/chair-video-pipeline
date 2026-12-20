# 成片自检 v2（交付前必跑）
param(
    [Parameter(Mandatory=$true)][string]$Path,
    [int]$ExpectFrames = 0,
    [int]$ExpectFps = 0,
    [int]$Tolerance = 0,
    [string]$Src = '',
    [string]$ShotDir = ''
)
$ErrorActionPreference = 'Continue'
$chair = Split-Path -Parent $PSCommandPath
$ff = Join-Path $chair 'tools\ffmpeg\ffmpeg.exe'
$fp = Join-Path $chair 'tools\ffmpeg\ffprobe.exe'
if (-not (Test-Path -LiteralPath $Path)) { Write-Output "FAIL 文件不存在: $Path"; exit 2 }
if (-not $ShotDir) { $ShotDir = Join-Path $chair '_selfcheck' }
New-Item -ItemType Directory -Path $ShotDir -Force | Out-Null
$fail = @(); $warn = @()

function Num([string]$s) { if ($null -eq $s) { return 0 }; $t = ($s -replace '[^\d]', ''); if ($t -eq '') { return 0 } return [int]$t }

# ---- 1) 规格 ----
$j = & $fp -v error -show_entries stream=codec_type,codec_name,width,height,nb_frames,r_frame_rate,pix_fmt -show_entries format=duration,size,bit_rate -of json $Path 2>$null | Out-String | ConvertFrom-Json
$v = $j.streams | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1
$a = $j.streams | Where-Object { $_.codec_type -eq 'audio' } | Select-Object -First 1
if (-not $v) { Write-Output "FAIL 无视频流"; exit 2 }
$dur = [double]$j.format.duration
$szMB = [math]::Round([double]$j.format.size / 1MB, 1)
Write-Output ("文件      " + (Split-Path $Path -Leaf))
Write-Output ("  容器    {0:N3} s / {1} MB / {2:N2} Mbps" -f $dur, $szMB, ([double]$j.format.bit_rate / 1e6))
Write-Output ("  视频    {0} {1}x{2} {3} {4}" -f $v.codec_name, $v.width, $v.height, $v.pix_fmt, $v.r_frame_rate)
if ($a) { Write-Output ("  音频    {0}" -f $a.codec_name) } else { Write-Output "  音频    缺失"; $fail += '无音轨' }

# ---- 2) 帧数（包计数，不解码）----
$pkt = & $fp -v error -select_streams v:0 -show_entries packet=pts_time -of csv=p=0 $Path 2>$null | Out-String
$n = ($pkt -split "`n" | Where-Object { $_.Trim() -ne '' }).Count
if ($n -le 0) {
    $raw = & $fp -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of csv=p=0 $Path 2>$null | Out-String
    $n = Num $raw
}
Write-Output ("  帧数    " + $n)
if ($ExpectFrames -gt 0) {
    $diff = [math]::Abs($n - $ExpectFrames)
    if ($diff -gt $Tolerance) { $fail += ("帧数不符：实际 $n / 期望 $ExpectFrames（容差 $Tolerance）") }
    elseif ($diff -gt 0) { $warn += ("帧数差 $diff 帧（容差内）") }
}

# ---- 3) 帧率 ----
$fr = $v.r_frame_rate -split '/'
if ($fr.Count -eq 2 -and [int]$fr[1] -ne 0) {
    $fps = [double]$fr[0] / [double]$fr[1]
    Write-Output ("  帧率    {0:N3}" -f $fps)
    if ($ExpectFps -gt 0 -and [math]::Abs($fps - $ExpectFps) -gt 0.01) { $fail += ("帧率不符：$fps / 期望 $ExpectFps") }
}

# ---- 4) 黑边（三处采样，stderr 落盘再读）----
$tmpErr = Join-Path $env:TEMP ("cd_{0}.txt" -f [guid]::NewGuid().ToString('N'))
$limits = @()
foreach ($sp in @(0.15, 0.5, 0.85)) {
    $ss = [math]::Round($dur * $sp, 2)
    & $ff -hide_banner -nostats -ss $ss -t 1 -i $Path -vf cropdetect=24:2:0 -an -f null NUL 2> $tmpErr | Out-Null
    $txt = ''
    if (Test-Path -LiteralPath $tmpErr) { $txt = [System.IO.File]::ReadAllText($tmpErr, [System.Text.Encoding]::UTF8) }
    $m = [regex]::Matches($txt, 'crop=(\d+):(\d+):(\d+):(\d+)')
    if ($m.Count -gt 0) { $limits += $m[$m.Count - 1].Groups[0].Value }
}
Remove-Item -LiteralPath $tmpErr -Force -EA SilentlyContinue
Write-Output ("  黑边    " + $(if ($limits.Count) { ($limits | Select-Object -Unique) -join ' | ' } else { '未能检测' }))
$w0 = [int]$v.width; $h0 = [int]$v.height
foreach ($c in ($limits | Select-Object -Unique)) {
    if ($c -match 'crop=(\d+):(\d+):(\d+):(\d+)') {
        $cw = [int]$Matches[1]; $ch = [int]$Matches[2]
        $lost = 1.0 - ([double]$cw * $ch) / ([double]$w0 * $h0)
        if ($lost -gt 0.03) { $warn += ("残留黑边：裁后 {0}x{1}，损失 {2:P1} 画面" -f $cw, $ch, $lost) }
    }
}

# ---- 5) 抽 3 帧 ----
$stamp = Get-Date -Format 'HHmmss'
$shots = @()
foreach ($sp in @(0.12, 0.5, 0.88)) {
    $ss = [math]::Round($dur * $sp, 2)
    $o = Join-Path $ShotDir ("{0}_{1}.png" -f $stamp, [int]($sp * 100))
    & $ff -y -v error -ss $ss -i $Path -frames:v 1 -vf "scale=960:-2" $o 2>$null
    if (Test-Path -LiteralPath $o) { $shots += $o }
}
Write-Output ("  抽帧    " + $shots.Count + " 张 → " + $ShotDir)
if ($shots.Count -lt 3) { $warn += ("抽帧只成功 {0}/3" -f $shots.Count) }

# ---- 6) 源对比 ----
if ($Src -and (Test-Path -LiteralPath $Src)) {
    $sj = & $fp -v error -select_streams v:0 -show_entries stream=width,height -show_entries format=duration -of json $Src 2>$null | Out-String | ConvertFrom-Json
    $sw = [int]$sj.streams[0].width; $sh = [int]$sj.streams[0].height
    Write-Output ("  源      {0}x{1} {2:N3}s" -f $sw, $sh, [double]$sj.format.duration)
    if ($sw -gt 0) { Write-Output ("  放大    {0:N2}x" -f ([double]$v.width / [double]$sw)) }
}

# ---- 汇总 ----
Write-Output ""
foreach ($x in $fail) { Write-Output ("FAIL  " + $x) }
foreach ($x in $warn) { Write-Output ("WARN  " + $x) }
if ($fail.Count -eq 0 -and $warn.Count -eq 0) { Write-Output "RESULT: PASS" }
elseif ($fail.Count -eq 0) { Write-Output "RESULT: PASS_WITH_WARN" }
else { Write-Output "RESULT: FAIL" }
if ($fail.Count) { exit 1 }