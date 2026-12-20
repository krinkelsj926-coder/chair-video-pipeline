param(
    [Parameter(Mandatory=$true)][string]$Dir,
    [string]$Video = '',
    [string]$Color = 'none',
    [string]$Denoise = 'none',
    [string]$Crt = 'none',
    [string]$Vhs = 'none',
    [string]$Suffix = '_post',
    [int]$Crf = 20,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'
$ChairRoot = Split-Path -Parent $PSCommandPath
$FFMPEG  = Join-Path $ChairRoot 'tools\ffmpeg\ffmpeg.exe'
$FFPROBE = Join-Path $ChairRoot 'tools\ffmpeg\ffprobe.exe'

function Say($m) { Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) }

if (-not (Test-Path -LiteralPath $Dir)) { Say "目录不存在: $Dir"; exit 1 }

# 找输入：优先 w\interp（补帧产物），其次 w\frames（原始帧）；
# 都没有时直接把成品视频当输入，让“给成品套滤镜”对普通用户也可用。
$interpDir = Join-Path $Dir 'w\interp'
$framesDir = Join-Path $Dir 'w\frames'
$isDirect = $false
$videoPath = ''
$srcDir = ''
$pat = ''
if (Test-Path -LiteralPath $interpDir) {
    $srcDir = $interpDir
    $pat = '%08d.jpg'
    Say "用补帧产物（w\interp）"
} elseif (Test-Path -LiteralPath $framesDir) {
    $srcDir = $framesDir
    $pat = 'f%06d.jpg'
    Say "用原始帧（w\frames）"
} else {
    if ($Video -and (Test-Path -LiteralPath $Video -PathType Leaf)) {
        $videoPath = $Video
    } else {
        $cand = Get-ChildItem -LiteralPath $Dir -File -EA SilentlyContinue |
            Where-Object { $_.Extension -match '^\.(mp4|mkv|mov|webm|m2ts)$' -and $_.Name -notmatch '_post' } |
            Sort-Object Length -Descending | Select-Object -First 1
        if ($cand) { $videoPath = $cand.FullName }
    }
    if (-not $videoPath) {
        Say "这个目录里没有 w\interp / w\frames，也没有可处理的成品视频，无法后处理: $Dir"
        exit 1
    }
    $isDirect = $true
    Say ("用成品视频直接后处理: {0}" -f $videoPath)
}

$audio = $null
$realFps = 120
$srcLabel = ''
if ($isDirect) {
    $pv = & $FFPROBE -v error -select_streams v:0 -show_entries 'stream=r_frame_rate,avg_frame_rate' -of default=nw=1 $videoPath 2>$null
    $fpsTxt = ''
    foreach ($line in $pv) {
        if ($line -match '^avg_frame_rate=(.+)$' -and $matches[1] -notmatch '^0/(0|1)$') { $fpsTxt = $matches[1] }
        elseif ($line -match '^r_frame_rate=(.+)$' -and -not $fpsTxt -and $matches[1] -notmatch '^0/(0|1)$') { $fpsTxt = $matches[1] }
    }
    if ($fpsTxt -match '^(\d+)/(\d+)$' -and [double]$matches[2] -gt 0) {
        $realFps = [math]::Round([double]$matches[1] / [double]$matches[2], 3)
    } elseif ($fpsTxt -match '^\d+(\.\d+)?$') {
        $realFps = [double]$fpsTxt
    }
    $srcLabel = "$videoPath（直接视频输入）"
    Say ("按 {0} fps 直接重编码成品" -f $realFps)
    Say "成品自带音轨时一并保留，无音轨则输出无声"
} else {
    $n = (Get-ChildItem -LiteralPath $srcDir -Filter '*.jpg' | Measure-Object).Count
    if ($n -le 0) { Say "帧目录是空的: $srcDir"; exit 1 }
    Say ("帧数: {0}" -f $n)

    # 取状态里的帧率与尺寸
    $stPath = Join-Path $Dir '.state.json'
    $fps = 120
    $srcFrames = $n
    if (Test-Path -LiteralPath $stPath) {
        $st = Get-Content -LiteralPath $stPath -Raw | ConvertFrom-Json
        if ($st.targetFps) { $fps = [int]$st.targetFps }
        if ($st.targetFrames) { $srcFrames = [int]$st.targetFrames }
    }
    # 中间帧数量就是输出帧数
    $outFrames = $n
    # 帧率固定用 state 里的 targetFps；帧数与预期不符时仍按该帧率编码（片段测试也正确）
    $realFps = $fps
    if ($srcFrames -gt 0 -and $outFrames -ne $srcFrames) {
        Say ("注意：帧目录有 {0} 帧，但 state 记录应为 {1} 帧（可能只拷了片段）" -f $outFrames, $srcFrames)
    }
    Say ("按 {0} fps 出 {1} 帧" -f $realFps, $outFrames)

    # 音频
    foreach ($cand in @('w\audio.m4a','w\audio.aac','w\audio.wav')) {
        $p = Join-Path $Dir $cand
        if (Test-Path -LiteralPath $p) { $audio = $p; break }
    }
    if ($audio) { Say ("音频: {0}" -f (Split-Path -Leaf $audio)) } else { Say "没找到音频，输出将无声音" }
    $srcLabel = "$srcDir（$n 帧）"
}

# 探测源色彩标记（用于输出容器）
$colorspace = 'bt709'; $colorprim = 'bt709'; $colortrc = 'bt709'
if ($isDirect) {
    $srcVideo = Get-Item -LiteralPath $videoPath
} else {
    $srcVideo = Get-ChildItem -LiteralPath $Dir -Filter '*.mp4' | Where-Object { $_.Name -notmatch '_post' } | Select-Object -First 1
}
if ($srcVideo) {
    $probe = & $FFPROBE -v error -select_streams v:0 -show_entries 'stream=color_space,color_primaries,color_transfer' -of default=nw=1 $srcVideo.FullName 2>$null
    foreach ($line in $probe) {
        $kv = $line -split '=', 2
        if ($kv.Count -eq 2) {
            switch ($kv[0].Trim()) {
                'color_space'     { if ($kv[1].Trim() -and $kv[1].Trim() -ne 'unknown') { $colorspace = $kv[1].Trim() } }
                'color_primaries' { if ($kv[1].Trim() -and $kv[1].Trim() -ne 'unknown') { $colorprim = $kv[1].Trim() } }
                'color_transfer'  { if ($kv[1].Trim() -and $kv[1].Trim() -ne 'unknown') { $colortrc  = $kv[1].Trim() } }
            }
        }
    }
}

# 滤镜链：与 ve.ps1 同序 —— 缩放/黑位 → 降噪 → 调色 → VHS → CRT → 色彩标记
$chain = @('scale=in_range=full:out_range=limited', 'format=yuv420p', "lutyuv=y='if(lt(val\,20)\,16\,val)'")

switch ($Denoise) {
    'light'  { $chain += 'hqdn3d=1.5:1.5:3:3' }
    'medium' { $chain += 'hqdn3d=3:3:6:6' }
    'heavy'  { $chain += 'hqdn3d=6:6:12:12'; $chain += 'deblock=filter=weak:block=8' }
}
switch ($Color) {
            's-curve'   { $chain += "curves=all='0/0 0.15/0.162 0.25/0.24 0.5/0.52 0.75/0.82 1/1'"; $chain += 'eq=saturation=1.05:contrast=1.04' }
    'warm-cool' { $chain += 'colorbalance=rs=0.06:gs=0.01:bs=-0.08:rm=0.04:gm=-0.01:bm=-0.05'; $chain += 'eq=contrast=1.10:saturation=1.12' }
    'soft'      { $chain += 'eq=contrast=1.06:brightness=0.01:saturation=1.10' }
}
if ($Vhs -eq 'heavy') {
    $chain += 'noise=alls=9:allf=t+u'
    $chain += 'chromashift=cbh=3:crh=-3'
    $chain += 'gblur=sigma=0.5'
    $chain += 'eq=contrast=1.08:saturation=0.82:brightness=0.02'
    $chain += 'vignette=PI/5'
}
if ($Crt -eq 'heavy') {
    $chain += 'lenscorrection=k1=-0.12:k2=-0.02'
    $chain += 'drawgrid=w=iw:h=3:t=1:c=black@0.28'
    $chain += 'vignette=PI/4.5'
    $chain += 'rgbashift=rh=1:bh=-1'
    $chain += 'eq=contrast=1.14:saturation=1.10'
}
$chain += "setparams=color_primaries=${colorprim}:color_trc=${colortrc}:colorspace=${colorspace}:range=tv"
$vf = ($chain -join ',')

if ($isDirect) {
    $outName = [System.IO.Path]::GetFileNameWithoutExtension($videoPath) + $Suffix + '.mp4'
} else {
    $outName = (Split-Path -Leaf $Dir) + $Suffix + '.mp4'
}
$outPath = Join-Path $Dir $outName
if ($isDirect -and $outPath -ieq $videoPath) {
    $outPath = Join-Path $Dir ([System.IO.Path]::GetFileNameWithoutExtension($videoPath) + $Suffix + '2.mp4')
}
if (Test-Path -LiteralPath $outPath) { Remove-Item -LiteralPath $outPath -Force }

Say ("滤镜: 降噪={0} 调色={1} VHS={2} CRT={3}" -f $Denoise, $Color, $Vhs, $Crt)
Say "---- vf ----"
Say $vf
Say "------------"

if ($DryRun) { Say "DryRun，不实际编码"; exit 0 }

$argList = @(
    '-y', '-hide_banner'
)
if ($isDirect) {
    $argList += @('-i', $videoPath)
} else {
    $argList += @('-framerate', "$realFps", '-i', (Join-Path $srcDir $pat))
    if ($audio) { $argList += @('-i', $audio) }
}
$argList += @(
    '-vf', $vf,
    '-c:v', 'libx265', '-crf', "$Crf", '-preset', 'medium', '-tag:v', 'hvc1',
    '-pix_fmt', 'yuv420p',
    '-color_primaries', $colorprim, '-color_trc', $colortrc, '-colorspace', $colorspace, '-color_range', 'tv',
    '-r', "$realFps"
)
if ($isDirect) {
    $argList += @('-c:a', 'aac', '-b:a', '192k')
} elseif ($audio) {
    $argList += @('-c:a', 'aac', '-b:a', '192k', '-shortest')
}
$argList += @('-movflags', '+faststart', $outPath)

Say "开始编码..."
$sw = [System.Diagnostics.Stopwatch]::StartNew()
& $FFMPEG @argList
$code = $LASTEXITCODE
$sw.Stop()
Say ("编码结束 exit={0}，耗时 {1:N0} 秒" -f $code, $sw.Elapsed.TotalSeconds)

if ($code -ne 0) { Say "失败"; exit $code }
if (-not (Test-Path -LiteralPath $outPath)) { Say "没生成文件"; exit 1 }

$sz = (Get-Item -LiteralPath $outPath).Length
Say ("输出: {0}  ({1:N1} MB)" -f $outPath, ($sz / 1MB))

# 验证
$v = & $FFPROBE -v error -select_streams v:0 -show_entries 'stream=codec_name,width,height,r_frame_rate,nb_frames,pix_fmt,color_range,color_space,color_transfer,color_primaries' -show_entries 'format=duration,bit_rate' -of default=nw=1 $outPath 2>$null
Say "---- 验证 ----"
$v | ForEach-Object { Say $_ }

$report = Join-Path $Dir ("报告_后处理_{0}.txt" -f (Get-Date -Format 'yyyyMMdd_HHmm'))
@(
    "后处理报告 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
    "源目录: $Dir",
    "帧源: $srcLabel",
    "滤镜: 降噪=$Denoise 调色=$Color VHS=$Vhs CRT=$Crt",
    "输出: $outPath",
    "大小: {0:N1} MB" -f ($sz / 1MB),
    "耗时: {0:N0} 秒" -f $sw.Elapsed.TotalSeconds,
    "CRF: $Crf",
    "",
    "验证:",
    ($v -join "`r`n")
) | Set-Content -LiteralPath $report -Encoding UTF8
Say ("报告: {0}" -f $report)
