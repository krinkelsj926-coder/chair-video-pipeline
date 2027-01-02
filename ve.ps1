# ve.ps1 - resumable video interpolate/upscale pipeline (PowerShell 5.1 compatible)
# usage: powershell -NoProfile -ExecutionPolicy Bypass -File ve.ps1 -Source <file|dir> [-Resume]
param(
    [string]$Source = '',
    [string]$ListFile = '',
    [string]$OutRoot = '',
    [string]$DeliverDir = 'E:\Video\Complete',
    [string]$MetaDir = '',
    [switch]$NoDeliver,
    [int]$TargetFps = 120,
    [int]$Scale = 4,
    [int]$ChunkFrames = 600,
    [ValidateSet('none','2x','3x','4x')][string]$SuperRes = 'none',
    [double]$CutSsim = 0.45,
    [ValidateRange(0,1)][double]$HoldSsim = 0.998,
    [ValidateRange(0,255)][double]$HoldMaxDiff = 12,
    [ValidateRange(0,255)][double]$HoldMaxAvgDiff = 2.0,
    [switch]$NoHoldFix,
    [switch]$NoHoldSkip,
    [switch]$NoSrDedup,
    [switch]$NoDeliveryQc,
    [switch]$NoCadenceAudit,
    [switch]$NoExtraAudio,
    [switch]$Resume,
    [switch]$Allow4KInterpolate,
    [int]$PreWidth = 0,
    [ValidateSet('copy','limit','norm')][string]$AudioMode = 'limit',
    [ValidateSet('preview','archive','custom')][string]$EncMode = 'preview',
    [ValidateSet('medium','fast','ultrafast','slow')][string]$Preset = 'fast',
    [ValidateSet('x265','nvenc','av1')][string]$Encoder = 'x265',
    [ValidateSet('p1','p2','p3','p4','p5','p6','p7')][string]$NvencPreset = 'p4',
    [int]$NvencCq = 20,
    [int]$Crf = 20,
    [switch]$Deblock,
    [double]$Deband = 0,
    [int]$DebandRange = 20,
    [ValidateSet('none','s-curve','warm-cool','soft')][string]$Color = 'none',
    [ValidateSet('none','heavy')][string]$Crt = 'none',
    [ValidateSet('none','heavy')][string]$Vhs = 'none',
    [ValidateSet('none','light','medium','heavy')][string]$Denoise = 'none',
    [switch]$NoInterp,
    [bool]$AutoCrop = $true,
    [double]$AutoCropMin = 3.0,
    [string]$CropOverride = '',
    [double]$BlackTol = 2.0,
    [int]$TemporalDenoise = 4,
    [double]$Cas = 0.0,
    [int]$Dither = 2,
    [switch]$MotionBlur,
    [switch]$TwoPass,
    [switch]$KeepFrames,
    [switch]$PipeOverlap,
    [switch]$AudioSeparate,
    [int]$PipeChunk = 3000,
    [int]$MinFreeGB = 30,
    [switch]$AsrSubs,
    [string]$AsrModel = 'large-v3-turbo',
    [switch]$NoPopup,
    [switch]$LowImpact,
    [int]$LowImpactDelayMs = 2500,
    [switch]$NoAutoYield
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
# 保持与 auto_shortest_first 的管道解码一致（GBK 936）；子脚本改控制台代码页后每次启动/下次任务会复位
try { [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(936) } catch { }
$script:LowImpactActive = [bool]$LowImpact
if ($script:LowImpactActive) { try { [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch { } }

# 全部工具随 chair 文件夹走：脚本在哪，工具就在哪
$ChairRoot = Split-Path -Parent $PSCommandPath
$ChairVersion = 'dev'
try { $vTxt = Get-Content -LiteralPath (Join-Path $ChairRoot 'VERSION') -Raw -Encoding UTF8 -ErrorAction Stop; if ($vTxt -and $vTxt.Trim()) { $ChairVersion = $vTxt.Trim() } } catch { }
if (-not $OutRoot) { $OutRoot = Join-Path $ChairRoot '输出' }
if ($NoDeliver) { $DeliverDir = ''; $MetaDir = '' }
if ($DeliverDir -and -not $MetaDir) { $MetaDir = Join-Path $DeliverDir '_meta' }
$FFMPEG  = Join-Path $ChairRoot "tools\ffmpeg\ffmpeg.exe"
$FFPROBE = Join-Path $ChairRoot "tools\ffmpeg\ffprobe.exe"
$RIFE    = Join-Path $ChairRoot "tools\rife\rife-ncnn-vulkan.exe"
$RIFEM   = Join-Path $ChairRoot "tools\rife\rife-v4.26"
$ESR     = Join-Path $ChairRoot "tools\realesrgan-ncnn\realesrgan-ncnn-vulkan.exe"
$ESRM    = Join-Path $ChairRoot "tools\realesrgan-ncnn\models"
. (Join-Path $ChairRoot "lib\ChairTemporal.ps1")
. (Join-Path $ChairRoot "lib\ChairSrDedup.ps1")

if ($null -eq $script:ChairJpegReady) {
    $script:ChairJpegReady = $false
    try {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
public static class ChairJpegCheck {
public static bool Valid(string p) {
    try {
        var fi = new FileInfo(p);
        if (!fi.Exists || fi.Length < 256) return false;
        using (var fs = new FileStream(p, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) {
            int b1 = fs.ReadByte(), b2 = fs.ReadByte();
            if (b1 != 0xFF || b2 != 0xD8) return false;
            fs.Seek(-2, SeekOrigin.End);
            int e1 = fs.ReadByte(), e2 = fs.ReadByte();
            return (e1 == 0xFF && e2 == 0xD9);
        }
    } catch { return false; }
}
}
'@ -ErrorAction Stop | Out-Null
        $script:ChairJpegReady = $true
    } catch { $script:ChairJpegReady = $false }
}
function Test-JpegFile {
    param([string]$Path)
    try {
        $fi = New-Object System.IO.FileInfo($Path)
        if (-not $fi.Exists -or $fi.Length -lt 256) { return $false }
        if ($fi.Length -ge 4096) { return $true }
    } catch { return $false }
    if ($script:ChairJpegReady) { return [ChairJpegCheck]::Valid($Path) }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $b1 = $fs.ReadByte(); $b2 = $fs.ReadByte()
            if ($b1 -ne 0xFF -or $b2 -ne 0xD8) { return $false }
            [void]$fs.Seek(-2, [System.IO.SeekOrigin]::End)
            $e1 = $fs.ReadByte(); $e2 = $fs.ReadByte()
            return ($e1 -eq 0xFF -and $e2 -eq 0xD9)
        } finally { $fs.Close() }
    } catch { return $false }
}

function Now { Get-Date -Format 'yyyy-MM-dd HH:mm:ss' }
function Fmt-Sec([double]$s) {
    if ($s -lt 0 -or [double]::IsNaN($s) -or [double]::IsInfinity($s)) { return '?' }
    # 先四舍五入到整秒再拆分，避免 59.6 秒显示成 “0 分 60 秒”
    $total = [int64][math]::Round($s)
    if ($total -lt 60) { return ('{0} 秒' -f $total) }
    $h = [int][math]::Floor($total / 3600)
    $m = [int][math]::Floor(($total % 3600) / 60)
    $sec = [int]($total % 60)
    if ($h -gt 0) { return ('{0} 小时 {1} 分' -f $h, $m) }
    return ('{0} 分 {1} 秒' -f $m, $sec)
}
function Say($m) { Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $m) }
if ($script:LowImpactActive) { Say ("  [lowimpact] 低占用模式：进程优先级 BelowNormal，补帧块间让出 {0} ms，自动让路={1}" -f $LowImpactDelayMs, (-not $NoAutoYield)) }
$script:AutoYieldWasBusy = $false
if ($script:LowImpactActive -and -not $NoAutoYield) {
    try {
        Add-Type @"
using System; using System.Runtime.InteropServices; using System.Diagnostics;
public class ChairViewerGuard {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr hMon, ref MONITORINFO mi);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
    static readonly string[] Players = new string[] { "mpv", "mpvnet", "vlc", "PotPlayerMini", "PotPlayerMini64", "PotPlayer", "mpc-hc", "mpc-hc64", "mpc-be", "mpc-be64", "wmplayer", "QQPlayer", "bilibili", "KMPlayer", "GOM", "mpv64" };
    public static string BusyReason() {
        try {
            // 仅在前台判断媒体播放器（后台开着的播放器不阻塞队列）
            IntPtr fg = GetForegroundWindow();
            if (fg == IntPtr.Zero) return null;
            uint pid; GetWindowThreadProcessId(fg, out pid);
            if (pid == (uint)Process.GetCurrentProcess().Id) return null;
            Process fp = Process.GetProcessById((int)pid); string name = fp.ProcessName;
            if (name.Equals("explorer", StringComparison.OrdinalIgnoreCase) || name.Equals("ShellExperienceHost", StringComparison.OrdinalIgnoreCase) || name.Equals("LockApp", StringComparison.OrdinalIgnoreCase) || name.Equals("SearchHost", StringComparison.OrdinalIgnoreCase) || name.Equals("TextInputHost", StringComparison.OrdinalIgnoreCase)) return null;
            RECT wr; if (!GetWindowRect(fg, out wr)) return null;
            IntPtr mon = MonitorFromWindow(fg, 2); MONITORINFO mi = new MONITORINFO(); mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
            int ml = 0, mt = 0, mr = 0, mb = 0;
            if (GetMonitorInfo(mon, ref mi)) { ml = mi.rcMonitor.Left; mt = mi.rcMonitor.Top; mr = mi.rcMonitor.Right; mb = mi.rcMonitor.Bottom; }
            if (wr.Left <= ml + 2 && wr.Top <= mt + 2 && wr.Right >= mr - 2 && wr.Bottom >= mb - 2) return "fullscreen " + name;
            foreach (string pn in Players) { if (name.Equals(pn, StringComparison.OrdinalIgnoreCase)) return "media player " + name; }
        } catch { }
        return null;
    }
}
"@
    } catch { }
}
function Wait-ChairViewerYield {
    if (-not $script:LowImpactActive -or $NoAutoYield) { return }
    try { $yr = [ChairViewerGuard]::BusyReason() } catch { $yr = $null }
    if ($yr -and -not $script:AutoYieldWasBusy) { $script:AutoYieldWasBusy = $true; Say ("  [yield] 检测到 " + $yr + "，补帧暂停等待空闲（切走/最小化播放器后自动继续）") }
    while ($yr) {
        Start-Sleep -Seconds 3
        try { $yr = [ChairViewerGuard]::BusyReason() } catch { $yr = $null }
    }
    if ($script:AutoYieldWasBusy) { $script:AutoYieldWasBusy = $false; Say "  [yield] 播放器/全屏已退出，继续补帧" }
}

# Start-Process 用空格拼接参数数组，路径里带空格/中文时必须自己补引号
function Quote-Arg([string]$s) {
    if ($null -eq $s -or $s -eq '') { return '""' }
    if ($s -match '[\s"]') { return '"' + ($s -replace '"', '\"') + '"' }
    return $s
}

function Invoke-Native {
    param([string]$Exe, [string[]]$ArgList, [string]$Label)
    $out = & $Exe @ArgList 2>&1
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out; Label = $Label }
}

function Get-State($path) {
    if (Test-Path -LiteralPath $path) {
        try { return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { return $null }
    }
    return $null
}
function Save-State($path, $obj) {
    $obj | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding utf8
}

# ---------- discover inputs（-Source 单文件/目录，-ListFile 为 UTF-8 路径清单，一行一个） ----------
$srcList = @()
if ($ListFile -and (Test-Path -LiteralPath $ListFile)) {
    $srcList = @(Get-Content -LiteralPath $ListFile -Encoding UTF8 | Where-Object { $_ -and $_.Trim() -ne '' } | ForEach-Object { $_.Trim() })
} elseif ($Source) {
    $srcList = @($Source)
}
$inputs = @()
$missing = @()
foreach ($srcPath in $srcList) {
    if (Test-Path -LiteralPath $srcPath -PathType Container) {
        $inputs += @(Get-ChildItem -LiteralPath $srcPath -File |
                    Where-Object { $_.Extension -match '^\.(mp4|mkv|mov|webm|m2ts)$' })
    } elseif (Test-Path -LiteralPath $srcPath -PathType Leaf) {
        $inputs += @(Get-Item -LiteralPath $srcPath)
    } else {
        $missing += $srcPath
    }
}
Say ("开始处理 {0} 个文件" -f $inputs.Count)
foreach ($ms in $missing) { Say ("  [warn] 找不到输入：{0}" -f $ms) }

$report = @()
$interpMult = 1
foreach ($ms in $missing) {
    $report += [pscustomobject]@{ File=$ms; Status='FAIL'; Stage='input'; Note='not found' }
}
foreach ($file in $inputs) {
    $base = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
    $dir  = Join-Path $OutRoot $base
    $dirExisted = Test-Path -LiteralPath $dir
    $statePath = Join-Path $dir ".state.json"
    $framesDir = Join-Path $dir "w\frames"
    $outDir    = Join-Path $dir "w\interp"
    $srDir     = Join-Path $dir "w\sr"
    $audioPath = Join-Path $dir "w\audio.mka"
    $finalOut  = Join-Path $dir ("{0}_{1}fps.mp4" -f $base, $TargetFps)

    $fileFail = $false
    Say ("=== [{0}] ===" -f $base)
    # ---- 空间守门：开始前检查目标盘剩余，避免中途写满 ----
    if (-not (Test-Path -LiteralPath $OutRoot)) { New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null }
    try {
        $tgtDrive = (Get-Item -LiteralPath $OutRoot).PSDrive.Name
        $freeGB = [math]::Round((Get-PSDrive $tgtDrive).Free / 1GB, 1)
        Say ("  [space] {0} 盘剩余 {1} GB（MinFreeGB={2}）" -f $tgtDrive, $freeGB, $MinFreeGB)
        if ($freeGB -lt $MinFreeGB) {
            Say ("  [space] 剩余空间不足（{0} GB < {1} GB），跳过该文件" -f $freeGB, $MinFreeGB)
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='space'; Note=("free {0}GB < {1}GB" -f $freeGB, $MinFreeGB) }
            continue
        }
    } catch { }
    $tFile = Get-Date
    $secInterp = 0.0
    $secSr = 0.0
    $secEncode = 0.0
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    New-Item -ItemType Directory -Path $framesDir -Force | Out-Null
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null

    # ---- probe ----
    $pj = & $FFPROBE -v error -select_streams v:0 -show_entries stream=width,height,r_frame_rate,avg_frame_rate,nb_frames,duration,sample_aspect_ratio,start_time -show_entries format=duration,start_time -of json $file.FullName 2>$null | ConvertFrom-Json
    $vs = $pj.streams[0]
    if ($null -eq $vs -or -not $vs.width -or -not $vs.height) {
        Say ("  [skip] 无视频流或探测失败：{0}" -f $file.Name)
        $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='probe'; Note='no video stream' }
        if (-not $dirExisted) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        continue
    }
    if ([int]$vs.width -lt 144 -or [int]$vs.height -lt 144) {
        Say ("  [skip] 源分辨率 {0}x{1} 过小：NVENC HEVC 编码器最低约 144x144，无法处理；请换正常分辨率素材" -f $vs.width, $vs.height)
        $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='probe'; Note=('resolution too small: ' + $vs.width + 'x' + $vs.height) }
        if (-not $dirExisted) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        continue
    }
    $srcFpsR = 30.0
    if ($vs.r_frame_rate -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0) { $srcFpsR = [double]$Matches[1] / [double]$Matches[2] }
    $srcFpsAvg = 0.0
    if ($vs.avg_frame_rate -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0) { $srcFpsAvg = [double]$Matches[1] / [double]$Matches[2] }
    $srcFps = if ($srcFpsAvg -gt 0) { $srcFpsAvg } else { $srcFpsR }
    $srcDur = 0.0
    if ($pj.format.duration) { $srcDur = [double]$pj.format.duration }
    # 容器总时长可能被字幕/其他轨拉长（如 MKV 视频18.2s、字幕20.16s）：优先用视频流自身时长；缺失时按视频包 PTS 求真实跨度
    $srcVideoDur = 0.0
    if ($vs.duration -and [double]$vs.duration -gt 0) { $srcVideoDur = [double]$vs.duration }
    if ($srcVideoDur -le 0) {
        try {
            $pkLines = @(& $FFPROBE -v error -select_streams v:0 -show_entries packet=pts_time,duration_time -of csv=p=0 $file.FullName 2>$null)
            $pkMin = [double]::PositiveInfinity; $pkMaxEnd = [double]::NegativeInfinity
            foreach ($ln in $pkLines) {
                $parts = ([string]$ln).Split(',')
                if ($parts.Length -lt 1 -or $parts[0] -notmatch '^-?\d') { continue }
                $pt = [double]$parts[0]
                $pd = 0.0
                if ($parts.Length -ge 2 -and $parts[1] -match '^-?\d') { $pd = [double]$parts[1] }
                if ($pd -lt 0) { $pd = 0.0 }
                if ($pt -lt $pkMin) { $pkMin = $pt }
                if (($pt + $pd) -gt $pkMaxEnd) { $pkMaxEnd = $pt + $pd }
            }
            if (($pkMaxEnd -gt $pkMin) -and (-not [double]::IsInfinity($pkMin))) { $srcVideoDur = $pkMaxEnd - $pkMin }
        } catch { }
    }
    if ($srcVideoDur -le 0) { $srcVideoDur = $srcDur }
    $srcSar = '1/1'
    if ([string]$vs.sample_aspect_ratio -match '^(\d+):(\d+)$' -and [int]$Matches[1] -gt 0 -and [int]$Matches[2] -gt 0) { $srcSar = ("{0}/{1}" -f [int]$Matches[1], [int]$Matches[2]) }
    $srcHasAudio = $false; $srcAudioSel = 0; $srcAudioCount = 0
    try {
        $pa = & $FFPROBE -v error -select_streams a -show_entries stream=index,codec_name,duration,start_time,channels,sample_rate:stream_tags=language,title:stream_disposition=default -of json $file.FullName 2>$null | ConvertFrom-Json
        $aStreams = @($pa.streams)
        $srcAudioCount = $aStreams.Count
        if ($srcAudioCount -gt 0) {
            $srcHasAudio = $true
            for ($ai = 0; $ai -lt $srcAudioCount; $ai++) {
                if ($aStreams[$ai].disposition -and [int]$aStreams[$ai].disposition.default -eq 1) { $srcAudioSel = $ai; break }
            }
        }
    } catch { }

    # ---- 源起始时间戳偏移：保留源视频首帧相对音轨的起始差（避免成片 A/V 提前/错位）----
    $srcVideoStart = 0.0
    if ($null -ne $vs.start_time -and ([string]$vs.start_time) -match '^-?\d+(\.\d+)?$') {
        try { $srcVideoStart = [double]::Parse([string]$vs.start_time, [System.Globalization.CultureInfo]::InvariantCulture) } catch { }
    }
    $srcFmtStart = 0.0
    if ($null -ne $pj.format.start_time -and ([string]$pj.format.start_time) -match '^-?\d+(\.\d+)?$') {
        try { $srcFmtStart = [double]::Parse([string]$pj.format.start_time, [System.Globalization.CultureInfo]::InvariantCulture) } catch { }
    }
    $srcAudioStart = $srcFmtStart
    if ($srcHasAudio -and $aStreams -and $aStreams.Count -gt $srcAudioSel) {
        $ast = $aStreams[$srcAudioSel].start_time
        if ($null -ne $ast -and ([string]$ast) -match '^-?\d+(\.\d+)?$') {
            try { $srcAudioStart = [double]::Parse([string]$ast, [System.Globalization.CultureInfo]::InvariantCulture) } catch { }
        }
    }
    $videoStartRaw = $srcVideoStart - $(if ($srcHasAudio) { $srcAudioStart } else { $srcFmtStart })
    $videoStartOffset = 0.0
    if ($videoStartRaw -gt 0.004) {
        $videoStartOffset = [math]::Round($videoStartRaw, 6)
        Say ("  [probe] 源视频首帧晚于音轨 {0:N3}s；成片将保留该起始偏移（维持 A/V 同步）" -f $videoStartOffset)
    } elseif ($videoStartRaw -lt -0.004) {
        Say ("  [probe] 源视频首帧早于音轨 {0:N3}s；当前仅保留正向视频延迟，保持旧行为" -f ([math]::Abs($videoStartRaw)))
    }

    # ---- state ----
    $srcSize = [long]$file.Length
    $srcMtime = [long]$file.LastWriteTimeUtc.Ticks
    $paramsKey = ('{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}|{9}|{10}' -f $TargetFps,$SuperRes,$Denoise,$Color,$Vhs,$Crt,$EncMode,$TemporalDenoise,$Cas,$Dither,$AudioMode)
    $pipelineVersion = [string]$ChairVersion
    $featureKey = ('{0}|holdfix={1};holdSkip={2};srDedup={3};holdSsim={4};holdMaxDiff={5};holdMaxAvgDiff={6};cutfix=v3;deliveryQc={7};extraAudio={8}' -f $paramsKey,(-not $NoHoldFix),(-not $NoHoldSkip),(-not $NoSrDedup),$HoldSsim,$HoldMaxDiff,$HoldMaxAvgDiff,(-not $NoDeliveryQc),(-not $NoExtraAudio))
    $state = Get-State $statePath
    if (-not $state -or -not $Resume) {
        $state = [pscustomobject]@{
            source       = $file.FullName
            srcFrames    = 0
            interpMult   = 1
            targetFrames = 0
            chunkSize    = $ChunkFrames
            scale        = $Scale
            stage        = 'extract'
            cropDone     = $false
            cropFilter   = ''
            startedAt    = (Now)
            lastUpdate   = (Now)
            failures     = @()
            srcSize      = $srcSize
            srcMtime     = $srcMtime
            paramsKey    = $paramsKey
            featureKey   = $featureKey
            pipelineVersion = $pipelineVersion
            srcSar       = $srcSar
            srcHasAudio  = $srcHasAudio
            holdsDetected = 0
            holdsFixed   = 0
            holdsMissing = 0
        }
    } else {
        $stParams = ''
        if ($state.paramsKey) { $stParams = [string]$state.paramsKey }
        if ($stParams -and $stParams -ne $paramsKey) {
            Say "  [state] 续跑参数与上次不一致，拒绝混用旧中间帧"
            Say ("    old: " + $stParams)
            Say ("    new: " + $paramsKey)
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='input'; Note='resume params changed' }
            continue
        }
        $stSize = 0; if ($state.srcSize) { $stSize = [long]$state.srcSize }
        $stMtime = 0.0; if ($state.srcMtime) { $stMtime = [double]$state.srcMtime }
        $mtimeDiff = 0.0
        if ($stMtime -gt 0) { $mtimeDiff = [math]::Abs($stMtime - [double]$srcMtime) }
        if (($stSize -gt 0 -and $stSize -ne $srcSize) -or ($stMtime -gt 0 -and $mtimeDiff -gt 20000)) {
            Say "  [state] 续跑源文件已变化（大小/修改时间不同），拒绝混用旧中间帧"
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='input'; Note='source changed since last run' }
            continue
        }
        $stFeature = ''; if ($state.featureKey) { $stFeature = [string]$state.featureKey }
        if ($stFeature -and $stFeature -ne $featureKey) {
            Say "  [state] 续跑扩展参数/实现版本与上次不一致，拒绝混用旧中间帧"
            Say ("    old: " + $stFeature)
            Say ("    new: " + $featureKey)
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='input'; Note='resume feature key changed' }
            continue
        }
        if (-not $stFeature) { Say '  [state] 旧任务无 featureKey：沿用现有断点并补充版本记录'; $state | Add-Member -NotePropertyName featureKey -NotePropertyValue $featureKey -Force }
        if (-not $state.pipelineVersion) { $state | Add-Member -NotePropertyName pipelineVersion -NotePropertyValue $pipelineVersion -Force }
        if (-not $state.paramsKey) { $state | Add-Member -NotePropertyName paramsKey -NotePropertyValue $paramsKey -Force }
        if (-not $state.srcSize) { $state | Add-Member -NotePropertyName srcSize -NotePropertyValue $srcSize -Force }
        if (-not $state.srcMtime) { $state | Add-Member -NotePropertyName srcMtime -NotePropertyValue $srcMtime -Force }
        if (-not $state.srcSar) { $state | Add-Member -NotePropertyName srcSar -NotePropertyValue $srcSar -Force }
        if ($null -eq $state.srcHasAudio) { $state | Add-Member -NotePropertyName srcHasAudio -NotePropertyValue $srcHasAudio -Force }
        foreach ($hpName in @('holdsDetected','holdsFixed','holdsMissing')) {
            if ($null -eq $state.$hpName) { $state | Add-Member -NotePropertyName $hpName -NotePropertyValue 0 -Force }
        }
        Say ("  [state] 续跑：阶段={0} 已完成块={1}" -f $state.stage, @($state.failures).Count)
    }
    $pxTotal = 0
    if ($vs.width -and $vs.height) { $pxTotal = [int]$vs.width * [int]$vs.height }
    Say ("  源: {0}x{1} {2}fps 视频{3:N1}s 容器{4:N1}s" -f $vs.width, $vs.height, [math]::Round($srcFps,2), $srcVideoDur, $srcDur)
    # 实际超分倍数（$Scale 是独立参数、默认 4，不代表本轮超分倍数）
    $srFactor = 0
    if ($SuperRes -eq '2x') { $srFactor = 2 } elseif ($SuperRes -eq '3x') { $srFactor = 3 } elseif ($SuperRes -eq '4x') { $srFactor = 4 }
    # RIFE 上限：宽/高都不能超过 4096。超 4K 源按长边缩到 3840 级再补帧（显式 -PreWidth 优先）
    $effPreWidth = $PreWidth
    $longSide = [math]::Max([int]$vs.width, [int]$vs.height)
    if ($effPreWidth -le 0 -and $longSide -gt 4096) {
        $capLong = 3840
        $scalePre = [double]$capLong / [double]$longSide
        $effPreWidth = [int]([math]::Floor([double]$vs.width * $scalePre / 2.0 + 1e-6) * 2)
        if ($effPreWidth -lt 2) { $effPreWidth = 2 }
        if ($SuperRes -eq 'none') {
            Say ("  [policy] 源 {0}x{1} 长边超过 RIFE 的 4096 上限，缩到 {2} 宽补帧，输出保持 4K 级分辨率" -f $vs.width, $vs.height, $effPreWidth)
        } else {
            Say ("  [policy] 源 {0}x{1} 长边超过 RIFE 的 4096 上限，缩到 {2} 宽补帧，超分阶段再放大 {3}" -f $vs.width, $vs.height, $effPreWidth, $SuperRes)
        }
    }
    if ($effPreWidth -gt 0) {
        Say ("  [policy] 按宽度 {0} 拆帧补帧（源 {1}x{2}）" -f $effPreWidth, $vs.width, $vs.height)
    } elseif ($pxTotal -gt 4000000 -and $SuperRes -ne 'none' -and $srFactor -ge 4 -and -not $Allow4KInterpolate) {
        Say "  [policy] 4K 源 + 4 倍超分直接补帧在这台机器上会崩（实测黑帧 27~39% 且重试无效），先降到 1920 宽补帧，超分阶段再放大回去"
    }

    # ---- auto crop：先探黑边，能裁就在拆帧时裁掉，后续全程省像素 ----
    $cropFilter = [string]$state.cropFilter
    if ($CropOverride -and -not $state.cropDone) {
        $cropFilter = "crop=$CropOverride"
        $cw = 0; $ch = 0
        if ($CropOverride -match '^(\d+):(\d+)') { $cw = [int]$Matches[1]; $ch = [int]$Matches[2] }
        Say ("  [crop] 使用指定裁切：{0}" -f $cropFilter)
        $state.cropDone = $true
        Save-State $statePath $state
    } elseif ($AutoCrop -and -not $state.cropDone) {
        $votes = @{}
        foreach ($sp in @(0.12, 0.42, 0.72)) {
            $ss = [math]::Round($srcVideoDur * $sp, 1)
            if ($ss -ge $srcVideoDur -or $ss -lt 0) { continue }
            $rc = Invoke-Native -Exe $FFMPEG -ArgList @('-hide_banner','-nostats','-ss',"$ss",'-t','4','-i',$file.FullName,'-vf','cropdetect=24:2:0','-an','-f','null','-') -Label 'cropdetect'
            foreach ($ln in $rc.Output) {
                if ("$ln" -match 'crop=(\d+):(\d+):(\d+):(\d+)') {
                    $k = $Matches[1] + ':' + $Matches[2] + ':' + $Matches[3] + ':' + $Matches[4]
                    if ($votes.ContainsKey($k)) { $votes[$k] = $votes[$k] + 1 } else { $votes[$k] = 1 }
                }
            }
        }
        if ($votes.Count -gt 0) {
            $best = ($votes.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1)
            $pp = $best.Key -split ':'
            $cw = [int]$pp[0]; $ch = [int]$pp[1]; $cx = [int]$pp[2]; $cy = [int]$pp[3]
            if ($cw -gt 0 -and $ch -gt 0 -and $vs.width -gt 0 -and $vs.height -gt 0) {
                $keep = ([double]$cw * $ch) / ([double]$vs.width * $vs.height)
                $cutPct = [math]::Round((1.0 - $keep) * 100.0, 1)
                if ($cutPct -ge $AutoCropMin) {
                    $cropFilter = "crop=" + $cw + ":" + $ch + ":" + $cx + ":" + $cy
                    Say ("  [crop] 检出黑边 {0}x{1} → {2}x{3}（裁掉 {4}%，比值 {5:N2}:1）" -f $vs.width, $vs.height, $cw, $ch, $cutPct, [math]::Round($cw / $ch, 2))
                } else {
                    Say ("  [crop] 黑边仅 {0}%（低于 {1}%），不裁" -f $cutPct, $AutoCropMin)
                }
            }
        } else {
            Say "  [crop] 未检出有效黑边，按原尺寸处理"
        }
        $state.cropDone = $true
        $state.cropFilter = $cropFilter
        Save-State $statePath $state
    } elseif ($cropFilter) {
        Say ("  [crop] 沿用上次裁切：{0}" -f $cropFilter)
    }

    # ---- stage: extract ----
    $frameCount = 0
    $extractFlag = Join-Path $dir 'w\.extract_done'
    if (Test-Path -LiteralPath $framesDir) {
        $frameCount = @(Get-ChildItem -LiteralPath $framesDir -Filter *.jpg).Count
    }
    $trustedFrames = $false
    if ($frameCount -gt 0) {
        if (Test-Path -LiteralPath $extractFlag) { $trustedFrames = $true }
        elseif ($Resume -and [string]$state.stage -ne 'extract') {
            $trustedFrames = $true
            Set-Content -LiteralPath $extractFlag -Value ([string]$frameCount) -Encoding ASCII
            Say ("  [extract] 沿用已有 {0} 帧（旧版本无完成标记，按已完成阶段视为完整）" -f $frameCount)
        }
    }
    if ($trustedFrames) {
        Say "  [extract] 已有 $frameCount 帧，跳过"
    } else {
        if ($frameCount -gt 0) { Say ("  [extract] 发现未完成的旧拆帧 {0} 帧，清理后重拆" -f $frameCount) }
        if (Test-Path -LiteralPath $framesDir) { Get-ChildItem -LiteralPath $framesDir -Filter *.jpg -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $extractFlag) { Remove-Item -LiteralPath $extractFlag -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $framesDir -Force | Out-Null
        Say "  [extract] 拆帧中..."
        $imgOut = Join-Path ($framesDir.Replace('%','%%')) 'f%06d.jpg'   # ffmpeg image2：路径里的 % 必须写成 %%
        $eargs = @('-y','-v','error','-i',$file.FullName,'-vsync','0','-q:v','2','-start_number','1')
        $vfParts = @()
        # HDR 源（PQ/HLG）必须先色调映射，否则 10bit -> 8bit JPEG 会严重褪色
        $tfProbe = & $FFPROBE -v error -select_streams v:0 -show_entries "stream=color_transfer" -of default=nw=1 $file.FullName 2>$null
        $srcTransfer = (($tfProbe | Where-Object { $_ -match "color_transfer=" }) -replace ".*color_transfer=","").Trim()
        if ($srcTransfer -in @("smpte2084","arib-std-b67")) {
            $vfParts += "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p"
            Say ("  [extract] 源为 HDR（{0}），已启用 HDR->SDR 色调映射（hable）" -f $srcTransfer)
        }
        if ($cropFilter) {
            $vfParts += $cropFilter
            Say ("  [extract] 先裁黑边：{0}" -f $cropFilter)
        }
        if ($effPreWidth -gt 0 -and $vs.width -gt $effPreWidth) {
            $vfParts += ("scale=" + $effPreWidth + ":-2")
            Say ("  [extract] 已缩到 {0} 宽再补帧（源 {1}）" -f $effPreWidth, $vs.width)
        } elseif ($pxTotal -gt 4000000 -and $SuperRes -ne 'none' -and $srFactor -ge 4 -and -not $Allow4KInterpolate) {
            $vfParts += 'scale=1920:-2'
            Say "  [extract] 已降到 1920 宽再补帧"
        }
        if ($Deblock) {
            $vfParts += 'deblock=filter=weak:block=8'
            Say "  [extract] 去块 deblock=weak:block=8（在补帧之前）"
        }
        if ($Deband -gt 0) {
            $vfParts += ("deband=1thr={0}:2thr={0}:3thr={0}:range={1}:blur=0" -f $Deband, $DebandRange)
            Say ("  [extract] 去带 thr={0} range={1}（在补帧之前）" -f $Deband, $DebandRange)
        }
        if ($vfParts.Count -gt 0) {
            $eargs += @('-vf', ($vfParts -join ','))
        }
        $eargs += $imgOut
        $r = Invoke-Native -Exe $FFMPEG -ArgList $eargs -Label 'extract'
        $frameCount = @(Get-ChildItem -LiteralPath $framesDir -Filter *.jpg).Count
        Say "  [extract] $frameCount 帧  (exit=$($r.Code))"
        if ($frameCount -lt 1) {
            $r.Output | Select-Object -Last 5 | ForEach-Object { Say ("    " + $_) }
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='extract'; Note='no frames' }
            continue
        }
        Set-Content -LiteralPath $extractFlag -Value ([string]$frameCount) -Encoding ASCII
        Say "  [extract] 拆帧完成（完成标记已写入）"
    }

    # 音频提取独立于拆帧：即使帧已存在/续跑也能补提音轨；按 default 选音轨
    if ($srcAudioCount -gt 1) { Say ("  [audio] 源含 {0} 条音轨，选用第 {1} 条（a:{2}）" -f $srcAudioCount, ($srcAudioSel + 1), $srcAudioSel) }
    if ($srcHasAudio) {
        $audioOk = (Test-Path -LiteralPath $audioPath) -and ((Get-Item -LiteralPath $audioPath).Length -gt 1024)
        if (-not $audioOk) {
            Remove-Item -LiteralPath $audioPath -Force -ErrorAction SilentlyContinue
            Say ("  [audio] 提取音轨 a:{0}..." -f $srcAudioSel)
            $ra = Invoke-Native -Exe $FFMPEG -ArgList @('-y','-v','error','-i',$file.FullName,'-vn','-map',("0:a:" + $srcAudioSel),'-c:a','copy',$audioPath) -Label 'audio'
            $audioOk = (Test-Path -LiteralPath $audioPath) -and ((Get-Item -LiteralPath $audioPath).Length -gt 1024)
            if (-not $audioOk) {
                Say ("  [audio] 音轨提取失败 exit={0}" -f $ra.Code)
                $ra.Output | Select-Object -Last 5 | ForEach-Object { Say ("    " + $_) }
                $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='audio'; Note=("extract exit=" + $ra.Code) }
                continue
            }
        } else {
            Say "  [audio] 已有提取音轨，跳过提取"
        }
    } else {
        Say "  [audio] 源无音轨"
    }

    # 有效帧率 = 实际帧数 / 视频流时长；VFR/封装 r_frame_rate 与 avg 不一致时按有效帧率算倍率
    $durForRate = if ($srcVideoDur -gt 0) { $srcVideoDur } else { $srcDur }
    $effSrcFps = $srcFps
    if ($frameCount -gt 0 -and $durForRate -gt 0) { $effSrcFps = [double]$frameCount / [double]$durForRate }
    if ($effSrcFps -le 0) { $effSrcFps = 30.0 }
    if ([math]::Abs($effSrcFps - $srcFps) -gt 0.05 -or [math]::Abs($srcFpsR - $srcFpsAvg) -gt 0.05) {
        Say ("  [fps] r={0:N3} avg={1:N3}，按 {2} 帧 / {3:N3}s 得有效 {4:N3}fps" -f $srcFpsR, $srcFpsAvg, $frameCount, $durForRate, $effSrcFps)
    }
    $srcFps = $effSrcFps
    $state.srcSar = $srcSar
    $state.srcHasAudio = $srcHasAudio

    $oldSrcFrames = 0; if ($state.srcFrames) { $oldSrcFrames = [int]$state.srcFrames }
    $reuseRatio = ($Resume -and $oldSrcFrames -eq $frameCount -and [double]$state.interpMult -gt 0 -and [int]$state.targetFrames -gt 0)
    $state.srcFrames = $frameCount
    # 补帧倍数由目标帧率 ÷ 源有效帧率决定（$Scale 只用于超分，不能混用）
    # 允许非整数倍（50fps -> 120fps = x2.4）
    if ($reuseRatio) {
        $interpMult = [double]$state.interpMult
        Say ("  [interp] 续跑沿用已保存倍率 x{0}，目标 {1} 帧" -f [math]::Round($interpMult,4), $state.targetFrames)
    } else {
        if (-not $NoInterp -and $srcFps -gt ($TargetFps + 0.01)) {
            Say ("  [input] 源有效帧率 {0:N2}fps 高于目标 {1}fps，不能直接补帧（请降低 -TargetFps 或先重采样）" -f $srcFps, $TargetFps)
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='input'; Note=("src fps {0:N2} > target {1}" -f $srcFps,$TargetFps) }
            continue
        }
        $ratioTmp = [double]$TargetFps / [double]$srcFps
        if ($ratioTmp -lt 1) { $ratioTmp = 1.0 }
        $interpMult = $ratioTmp
        $state.interpMult = $interpMult
        $state.targetFrames = [int][math]::Floor($frameCount * $interpMult + 0.5)
    }
    if ($state.stage -eq 'extract') { $state.stage = 'interpolate' }
    Save-State $statePath $state
    Say ("  [interp] 补帧倍数 x{0}（{1}fps -> {2}fps）" -f $interpMult, [math]::Round($srcFps,2), $TargetFps)
    if ($NoInterp) {
        $TargetFps = [int][math]::Round($srcFps)
        $state.targetFrames = $frameCount
        $state.stage = 'encode'
        Save-State $statePath $state
        Say ("  [interp] 未勾选补帧，跳过（保持 {0}fps 原帧率）" -f $TargetFps)
    }
    if (-not $NoInterp) {
    function Get-ChairSourceScanSignature {
        param([string]$SrcFile,[int]$SrcFrames)
        $fi = Get-Item -LiteralPath $SrcFile
        return ('{0}|{1}|{2}' -f [long]$fi.Length, [long]$fi.LastWriteTimeUtc.Ticks, $SrcFrames)
    }
    function Read-ChairSourceScanCache {
        param([string]$WorkDir)
        $p = Join-Path (Join-Path $WorkDir 'w') 'source_scan.json'
        if (-not (Test-Path -LiteralPath $p)) { return $null }
        try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
    }
    function Save-ChairSourceScanCache {
        param([string]$WorkDir,[string]$Section,[System.Collections.IDictionary]$Value)
        $wdir = Join-Path $WorkDir 'w'
        if (-not (Test-Path -LiteralPath $wdir)) { New-Item -ItemType Directory -Path $wdir -Force | Out-Null }
        $p = Join-Path $wdir 'source_scan.json'
        $doc = [ordered]@{ schema='chair.source_scan.v1'; version=1; updatedAt=(Now); hold=$null; cut=$null }
        if (Test-Path -LiteralPath $p) {
            try {
                $old = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($old.hold) { $doc.hold = $old.hold }
                if ($old.cut) { $doc.cut = $old.cut }
            } catch { }
        }
        $doc[$Section] = $Value
        $tmp = $p + '.tmp'
        [IO.File]::WriteAllText($tmp, ($doc | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $p -Force -ErrorAction SilentlyContinue
    }
    function Invoke-ChairSourceScan {
        param([string]$WorkDir,[string]$SrcFile,[int]$SrcFrames,[double]$MinSsim,[int]$MaxDiff,[double]$MaxAvgDiff,[double]$CutSsim,[switch]$Force)
        $sig = Get-ChairSourceScanSignature -SrcFile $SrcFile -SrcFrames $SrcFrames
        $doc = Read-ChairSourceScanCache -WorkDir $WorkDir
        if (-not $Force -and $doc -and $doc.hold -and $doc.cut -and ([string]$doc.hold.sig -eq $sig) -and ([string]$doc.cut.sig -eq $sig) -and ([double]$doc.hold.minSsim -eq $MinSsim) -and ([int]$doc.hold.maxDiff -eq $MaxDiff) -and ([double]$doc.hold.maxAvgDiff -eq $MaxAvgDiff) -and ([double]$doc.cut.cutSsim -eq $CutSsim)) {
            $hp = @($doc.hold.pairs | ForEach-Object { [int]$_ })
            $ch = @($doc.cut.hits | ForEach-Object { [pscustomobject]@{ Idx=[int]$_.idx; Score=[double]$_.score } })
            Say ('  [scan] 复用源侧扫描缓存：保持帧 {0} 处 / 硬切 {1} 处' -f $hp.Count, $ch.Count)
            return [pscustomobject]@{ HoldPairs=$hp; CutHits=$ch; HoldFromCache=$true; CutFromCache=$true }
        }
        Say ('  [scan] 源侧统一扫描（单次解码）：保持帧 + 硬切...')
        $wdir = Join-Path $WorkDir 'w'
        foreach ($f in @('hold.ssim.log','hold.diff.log','cut.ssim.log')) { Remove-Item -LiteralPath (Join-Path $wdir $f) -Force -ErrorAction SilentlyContinue }
        $hs = 320
        $gpuChain = '[0:v]hwdownload,format=nv12,split=2[u][v];[u]scale=' + $hs + ':-2,split=4[a][b][c][d];[a]trim=start_frame=1,setpts=PTS-STARTPTS[x];[b]setpts=PTS-STARTPTS[y];[c]trim=start_frame=1,setpts=PTS-STARTPTS,format=gray[gx];[d]setpts=PTS-STARTPTS,format=gray[gy];[x][y]ssim=stats_file=hold.ssim.log[s];[gx][gy]blend=all_mode=difference,signalstats,metadata=print:file=hold.diff.log[dout];[v]scale=480:-2,split[a2][b2];[a2]trim=start_frame=1,setpts=PTS-STARTPTS[x2];[b2]setpts=PTS-STARTPTS[y2];[x2][y2]ssim=stats_file=cut.ssim.log[cs]'
        $gpuArgs = @('-y','-v','error','-hwaccel','cuda','-hwaccel_output_format','cuda','-i',$SrcFile,'-filter_complex',$gpuChain,'-map','[s]','-map','[dout]','-map','[cs]','-f','null','-')
        Push-Location -LiteralPath $wdir
        try { $null = Invoke-Native -Exe $FFMPEG -ArgList $gpuArgs -Label 'sourcescan' } catch { } finally { Pop-Location }
        $holdSsimPath = Join-Path $wdir 'hold.ssim.log'; $holdDiffPath = Join-Path $wdir 'hold.diff.log'; $cutSsimPath = Join-Path $wdir 'cut.ssim.log'
        $ok = (Test-Path -LiteralPath $holdSsimPath) -and ((Get-Item -LiteralPath $holdSsimPath).Length -gt 16) -and (Test-Path -LiteralPath $cutSsimPath) -and ((Get-Item -LiteralPath $cutSsimPath).Length -gt 16)
        if (-not $ok) {
            Say '  [scan] GPU 解码统计不可用，回退 CPU...'
            foreach ($f in @('hold.ssim.log','hold.diff.log','cut.ssim.log')) { Remove-Item -LiteralPath (Join-Path $wdir $f) -Force -ErrorAction SilentlyContinue }
            $cpuChain = '[0:v]split=2[u][v];[u]scale=' + $hs + ':-2,split=4[a][b][c][d];[a]trim=start_frame=1,setpts=PTS-STARTPTS[x];[b]setpts=PTS-STARTPTS[y];[c]trim=start_frame=1,setpts=PTS-STARTPTS,format=gray[gx];[d]setpts=PTS-STARTPTS,format=gray[gy];[x][y]ssim=stats_file=hold.ssim.log[s];[gx][gy]blend=all_mode=difference,signalstats,metadata=print:file=hold.diff.log[dout];[v]scale=480:-2,split[a2][b2];[a2]trim=start_frame=1,setpts=PTS-STARTPTS[x2];[b2]setpts=PTS-STARTPTS[y2];[x2][y2]ssim=stats_file=cut.ssim.log[cs]'
            $cpuArgs = @('-y','-v','error','-i',$SrcFile,'-filter_complex',$cpuChain,'-map','[s]','-map','[dout]','-map','[cs]','-f','null','-')
            Push-Location -LiteralPath $wdir
            try { $null = Invoke-Native -Exe $FFMPEG -ArgList $cpuArgs -Label 'sourcescancpu' } catch { } finally { Pop-Location }
            $ok = (Test-Path -LiteralPath $holdSsimPath) -and ((Get-Item -LiteralPath $holdSsimPath).Length -gt 16) -and (Test-Path -LiteralPath $cutSsimPath) -and ((Get-Item -LiteralPath $cutSsimPath).Length -gt 16)
        }
        $pairs = @()
        if ($ok) {
            $sv = New-Object System.Collections.Generic.List[double]
            foreach ($ln in [System.IO.File]::ReadLines($holdSsimPath)) { if ($ln -match 'All:([0-9.eE+\-]+)') { [void]$sv.Add([double]$Matches[1]) } }
            $ymax = New-Object System.Collections.Generic.List[int]
            $yavg = New-Object System.Collections.Generic.List[double]
            if (Test-Path -LiteralPath $holdDiffPath) {
                foreach ($ln in [System.IO.File]::ReadLines($holdDiffPath)) {
                    if ($ln -match 'YMAX=([0-9.eE+\-]+)') { [void]$ymax.Add([int][math]::Round([double]$Matches[1])) }
                    elseif ($ln -match 'YAVG=([0-9.eE+\-]+)') { [void]$yavg.Add([double]$Matches[1]) }
                }
            }
            $holdPairLimit = [int]$SrcFrames - 1
            if ($holdPairLimit -gt 0) {
                while ($sv.Count -gt $holdPairLimit) { $sv.RemoveAt($sv.Count - 1) }
                while ($ymax.Count -gt $holdPairLimit) { $ymax.RemoveAt($ymax.Count - 1) }
                while ($yavg.Count -gt $holdPairLimit) { $yavg.RemoveAt($yavg.Count - 1) }
            }
            if ($sv.Count -gt 0 -and $ymax.Count -gt 0) { $pairs = @(Find-ChairHoldPairs -Ssim $sv.ToArray() -YMax $ymax.ToArray() -YAvg $yavg.ToArray() -MinSsim $MinSsim -MaxDiff $MaxDiff -MaxAvgDiff $MaxAvgDiff) }
        }
        $cuts = @()
        if (Test-Path -LiteralPath $cutSsimPath) {
            $ln = 0
            foreach ($line in [System.IO.File]::ReadLines($cutSsimPath)) {
                $ln++
                if ($line -match 'All:([0-9.eE+\-]+)') {
                    $cv = [double]$Matches[1]
                    if ($cv -lt $CutSsim) { $cuts += [pscustomobject]@{ Idx=$ln; Score=[math]::Round($cv,4) } }
                }
            }
        }
        if ($ok) {
            Save-ChairSourceScanCache -WorkDir $WorkDir -Section 'hold' -Value ([ordered]@{ sig=$sig; minSsim=$MinSsim; maxDiff=$MaxDiff; maxAvgDiff=$MaxAvgDiff; width=$hs; pairs=@($pairs); scannedAt=(Now) })
            Save-ChairSourceScanCache -WorkDir $WorkDir -Section 'cut' -Value ([ordered]@{ sig=$sig; cutSsim=$CutSsim; width=480; hits=@($cuts | ForEach-Object { [ordered]@{ idx=[int]$_.Idx; score=[double]$_.Score } }); scannedAt=(Now) })
            Say ('  [scan] 源侧扫描完成并写入缓存：保持帧 {0} 处 / 硬切候选 {1} 处' -f @($pairs).Count, @($cuts).Count)
        } else { Say '  [scan] 源侧统计日志缺失，跳过缓存写入' }
        foreach ($f in @('hold.ssim.log','hold.diff.log','cut.ssim.log')) { Remove-Item -LiteralPath (Join-Path $wdir $f) -Force -ErrorAction SilentlyContinue }
        return [pscustomobject]@{ HoldPairs=@($pairs); CutHits=@($cuts); HoldFromCache=$false; CutFromCache=$false }
    }
    function Get-ChairSourceHoldPairs {
        param([string]$WorkDir,[string]$SrcFile,[int]$SrcFrames,[double]$MinSsim,[int]$MaxDiff,[double]$MaxAvgDiff)
        $sig = Get-ChairSourceScanSignature -SrcFile $SrcFile -SrcFrames $SrcFrames
        $doc = Read-ChairSourceScanCache -WorkDir $WorkDir
        if ($doc -and $doc.hold -and ([string]$doc.hold.sig -eq $sig) -and ([double]$doc.hold.minSsim -eq $MinSsim) -and ([int]$doc.hold.maxDiff -eq $MaxDiff) -and ([double]$doc.hold.maxAvgDiff -eq $MaxAvgDiff)) {
            Say ('  [holdfix] 复用源侧扫描缓存：保持帧 {0} 处' -f @($doc.hold.pairs).Count)
            return @($doc.hold.pairs | ForEach-Object { [int]$_ })
        }
        $ssimLog = 'hold.ssim.log'; $diffLog = 'hold.diff.log'
        $ssimPath = Join-Path (Join-Path $WorkDir 'w') $ssimLog
        $diffPath = Join-Path (Join-Path $WorkDir 'w') $diffLog
        foreach ($hp in @($ssimPath,$diffPath)) { Remove-Item -LiteralPath $hp -Force -ErrorAction SilentlyContinue }
        $hs = 320
        $chainGpu = '[0:v]hwdownload,format=nv12,scale=' + $hs + ':-2,split=4[a][b][c][d];[a]trim=start_frame=1,setpts=PTS-STARTPTS[x];[b]setpts=PTS-STARTPTS[y];[c]trim=start_frame=1,setpts=PTS-STARTPTS,format=gray[gx];[d]setpts=PTS-STARTPTS,format=gray[gy];[x][y]ssim=stats_file=' + $ssimLog + '[s];[gx][gy]blend=all_mode=difference,signalstats,metadata=print:file=' + $diffLog + '[dout]'
        $argsGpu = @('-y','-v','error','-hwaccel','cuda','-hwaccel_output_format','cuda','-i',$SrcFile,'-filter_complex',$chainGpu,'-map','[s]','-map','[dout]','-f','null','-')
        Push-Location -LiteralPath (Join-Path $WorkDir 'w')
        try { $null = Invoke-Native -Exe $FFMPEG -ArgList $argsGpu -Label 'holdseq' } catch { } finally { Pop-Location }
        $ok = (Test-Path -LiteralPath $ssimPath) -and (Test-Path -LiteralPath $diffPath) -and ((Get-Item -LiteralPath $ssimPath).Length -gt 16) -and ((Get-Item -LiteralPath $diffPath).Length -gt 16)
        if (-not $ok) {
            Say '  [holdfix] GPU 解码统计不可用，回退 CPU...'
            foreach ($hp in @($ssimPath,$diffPath)) { Remove-Item -LiteralPath $hp -Force -ErrorAction SilentlyContinue }
            $chainCpu = '[0:v]scale=' + $hs + ':-2,split=4[a][b][c][d];[a]trim=start_frame=1,setpts=PTS-STARTPTS[x];[b]setpts=PTS-STARTPTS[y];[c]trim=start_frame=1,setpts=PTS-STARTPTS,format=gray[gx];[d]setpts=PTS-STARTPTS,format=gray[gy];[x][y]ssim=stats_file=' + $ssimLog + '[s];[gx][gy]blend=all_mode=difference,signalstats,metadata=print:file=' + $diffLog + '[dout]'
            $argsCpu = @('-y','-v','error','-i',$SrcFile,'-filter_complex',$chainCpu,'-map','[s]','-map','[dout]','-f','null','-')
            Push-Location -LiteralPath (Join-Path $WorkDir 'w')
            try { $null = Invoke-Native -Exe $FFMPEG -ArgList $argsCpu -Label 'holdseqcpu' } catch { } finally { Pop-Location }
            $ok = (Test-Path -LiteralPath $ssimPath) -and (Test-Path -LiteralPath $diffPath) -and ((Get-Item -LiteralPath $ssimPath).Length -gt 16) -and ((Get-Item -LiteralPath $diffPath).Length -gt 16)
        }
        $pairs = @()
        if ($ok) {
            $sv = New-Object System.Collections.Generic.List[double]
            foreach ($ln in [System.IO.File]::ReadLines($ssimPath)) { if ($ln -match 'All:([0-9.eE+\-]+)') { [void]$sv.Add([double]$Matches[1]) } }
            $ymax = New-Object System.Collections.Generic.List[int]
            $yavg = New-Object System.Collections.Generic.List[double]
            foreach ($ln in [System.IO.File]::ReadLines($diffPath)) {
                if ($ln -match 'YMAX=([0-9.eE+\-]+)') { [void]$ymax.Add([int][math]::Round([double]$Matches[1])) }
                elseif ($ln -match 'YAVG=([0-9.eE+\-]+)') { [void]$yavg.Add([double]$Matches[1]) }
            }
            $holdPairLimit = [int]$SrcFrames - 1
            if ($holdPairLimit -gt 0) {
                while ($sv.Count -gt $holdPairLimit) { $sv.RemoveAt($sv.Count - 1) }
                while ($ymax.Count -gt $holdPairLimit) { $ymax.RemoveAt($ymax.Count - 1) }
                while ($yavg.Count -gt $holdPairLimit) { $yavg.RemoveAt($yavg.Count - 1) }
            }
            if ($sv.Count -gt 0 -and $ymax.Count -gt 0) { $pairs = @(Find-ChairHoldPairs -Ssim $sv.ToArray() -YMax $ymax.ToArray() -YAvg $yavg.ToArray() -MinSsim $MinSsim -MaxDiff $MaxDiff -MaxAvgDiff $MaxAvgDiff) }
            Remove-Item -LiteralPath $ssimPath,$diffPath -Force -ErrorAction SilentlyContinue
            Save-ChairSourceScanCache -WorkDir $WorkDir -Section 'hold' -Value ([ordered]@{ sig=$sig; minSsim=$MinSsim; maxDiff=$MaxDiff; maxAvgDiff=$MaxAvgDiff; width=$hs; pairs=@($pairs); scannedAt=(Now) })
        } else { Say '  [holdfix] 统计日志缺失，跳过保持帧修复（不影响成片）' }
        return $pairs
    }
    # ---- stage: interpolate (chunked, resumable, self-healing) ----
    # 实测：4K 源用 60 帧做大块，RIFE 会大面积输出纯黑帧（1200 帧里 387 帧全黑），
    # 30 帧块则 0 黑帧。所以按分辨率收紧块大小，并在每块后抽检黑帧，超标就降块重跑。
    if (-not ('System.Drawing.Bitmap' -as [type])) { Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue }
    $pxTotal = 0
    if ($vs.width -and $vs.height) { $pxTotal = [int]$vs.width * [int]$vs.height }
    $autoChunk = 300
    if ($pxTotal -gt 4000000) { $autoChunk = 15 }
    elseif ($pxTotal -gt 1500000) { $autoChunk = 120 }
    # 已有分块目录的续跑任务必须沿用原 chunkSize，否则块边界全部失配、旧 .done 块会错位
    $hasChunkDirs = @(Get-ChildItem -LiteralPath (Join-Path $dir 'w') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^c\d{3}$' }).Count -gt 0
    if ($hasChunkDirs) { $autoChunk = [int]$state.chunkSize }
    if ($state.chunkSize -gt $autoChunk) {
        Say ("  [interp] {0}x{1} 源，块大小 {2} -> {3}（大块会吐黑帧）" -f $vs.width, $vs.height, $state.chunkSize, $autoChunk)
        $state.chunkSize = $autoChunk
        Save-State $statePath $state
    }

    $target = [int]$state.targetFrames
    if ($target -le 0) { $target = [int][math]::Floor($frameCount * $interpMult + 0.5); $state.targetFrames = $target }
    $ratioEff = [double]$target / [double]$frameCount
    Say ("  [interp] 全局采样 ratio={0:F6}（源 {1} 帧 -> 目标 {2} 帧）" -f $ratioEff, $frameCount, $target)

    # v2 分块缓存：旧版块边界会冻结重复帧；旧 c000.. 块全部作废重算（保留 w\frames 不重抽）
    if ($state.stage -eq 'interpolate') {
        $chunkV2 = Join-Path $dir 'w\.rife_chunk_v2'
        if (-not (Test-Path -LiteralPath $chunkV2)) {
            $oldChunks = @(Get-ChildItem -LiteralPath (Join-Path $dir 'w') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^c\d{3}$' })
            if ($oldChunks.Count -gt 0) {
                Say ("  [interp] 检测到旧版分块缓存 {0} 个（含边界停顿），作废并清空 w\interp 后按新算法重算" -f $oldChunks.Count)
                foreach ($oc in $oldChunks) { Remove-Item -LiteralPath $oc.FullName -Recurse -Force -ErrorAction SilentlyContinue }
            }
            if (Test-Path -LiteralPath $outDir) { Get-ChildItem -LiteralPath $outDir -Filter *.jpg -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
            New-Item -ItemType File -Path $chunkV2 -Force | Out-Null
        }
    }

    function Get-GpuFaultEvents {
        param([datetime]$Since)
        $list = @()
        try {
            $evs = Get-WinEvent -FilterHashtable @{ LogName='System'; Id=153; StartTime=$Since } -ErrorAction SilentlyContinue
            foreach ($ev in @($evs)) { if ($ev.ProviderName -eq 'nvlddmkm') { $list += $ev } }
        } catch { }
        return $list
    }
    function Wait-GpuCooldown {
        param([int]$Seconds, [string]$Reason)
        if ($Seconds -le 0) { return }
        Say ("  [gpu] {0}；冷却 {1} 秒后再试" -f $Reason, $Seconds)
        Start-Sleep -Seconds $Seconds
    }

    $outCount = 0
    if (Test-Path -LiteralPath $outDir) { $outCount = @(Get-ChildItem -LiteralPath $outDir -Filter *.jpg).Count }
    $interpRound = 0
    $t0 = Get-Date
    $preHoldScanned = $false
    $preHoldPairs = @()
    $holdPairSet = @{}
    $holdSkipSavedOut = 0
    $holdFlagPre = Join-Path $dir 'w\.holdfix_done_v1'
    if (-not $NoHoldFix -and -not $NoHoldSkip -and -not (Test-Path -LiteralPath $holdFlagPre) -and $outCount -lt $target) {
        Say ('  [holdskip] 源侧预扫重复/保持帧（SSIM>={0}, YMAX<={1}, YAVG<={2}）...' -f $HoldSsim, $HoldMaxDiff, $HoldMaxAvgDiff)
        $scanPre = Invoke-ChairSourceScan -WorkDir $dir -SrcFile $file.FullName -SrcFrames $frameCount -MinSsim $HoldSsim -MaxDiff $HoldMaxDiff -MaxAvgDiff $HoldMaxAvgDiff -CutSsim $CutSsim
        $preHoldPairs = @($scanPre.HoldPairs)
        $preCutScanned = [bool]$scanPre.CutFromCache
        $state | Add-Member -NotePropertyName sourceScan -NotePropertyValue ($(if ($scanPre.HoldFromCache -and $scanPre.CutFromCache) { 'cache_hit' } else { 'computed' })) -Force
        Save-State $statePath $state
        $preHoldScanned = $true
        foreach ($hp in $preHoldPairs) { $holdPairSet[[int]$hp] = $true }
        Say ('  [holdskip] 命中保持帧 {0} 处；补帧阶段直接复制源帧、跳过对应 RIFE 生成' -f $preHoldPairs.Count)
    }
    while (($outCount -lt $target) -and ($interpRound -lt 4)) {
        $chunk = [int]$state.chunkSize
        if ($chunk -le 0) { $chunk = 30 }
        $totalChunks = [int][math]::Ceiling($frameCount / [double]$chunk)
        $allFrames = @(Get-ChildItem -LiteralPath $framesDir -Filter *.jpg | Sort-Object Name)
        if ($allFrames.Count -lt $frameCount) {
            Say ("  [interp] 源帧不足（{0}/{1}），判本文件失败" -f $allFrames.Count, $frameCount)
            $state.failures += ("missingframes " + $allFrames.Count + "/" + $frameCount)
            Save-State $statePath $state
            $fileFail = $true
            break
        }
        $abort = $false
        $chunkTries = @{}
        for ($ci = 0; $ci -lt $totalChunks; $ci++) {
            $chunkDir = Join-Path $dir ("w\c{0:D3}" -f $ci)
            $doneFlag = Join-Path $chunkDir ".done"
            if (Test-Path -LiteralPath $doneFlag) {
                $odCheck = Join-Path $chunkDir "out"
                $ofCheck = @(Get-ChildItem -LiteralPath $odCheck -Filter *.jpg -ErrorAction SilentlyContinue)
                $badDone = 0
                foreach ($bf in $ofCheck) { if ($bf.Length -lt 256 -or ($bf.Length -lt 4096 -and -not (Test-JpegFile $bf.FullName))) { $badDone++ } }
                if ($ofCheck.Count -lt 1 -or $badDone -gt 0) {
                    Say ("  [interp] 已完成块 {0}/{1} 含损坏/空 JPEG {2} 张（共 {3} 张），移除 .done 后重算" -f ($ci+1), $totalChunks, $badDone, $ofCheck.Count)
                    Remove-Item -LiteralPath $chunkDir -Recurse -Force -ErrorAction SilentlyContinue
                } else {
                    Say ("  [interp] 块 {0}/{1} 已完成，跳过" -f ($ci+1), $totalChunks)
                    continue
                }
            }
            # 每块处理源帧 s..e（take 帧）；非末块额外带下一源帧 e+1 作为前瞻，RIFE 才能插出 s..e 末尾的过渡帧
            $s = $ci * $chunk
            $e = [math]::Min($s + $chunk, $frameCount) - 1
            $isTail = ($e -ge ($frameCount - 1))
            $inEnd = $e
            if (-not $isTail) { $inEnd = $e + 1 }
            $inCount = $inEnd - $s + 1
            # 输出帧边界按「全局累计取整」K(s)=round(s*ratioEff) 划分，保证各块拼起来刚好等于 target
            $kStart = [int][math]::Floor($s * $ratioEff + 0.5)
            if ($isTail) { $kEnd = $target } else { $kEnd = [int][math]::Floor(($e + 1) * $ratioEff + 0.5) }
            $keep = $kEnd - $kStart
            if ($keep -lt 1) { $keep = 1 }
            if ($isTail) {
                $rifeN = $keep
            } else {
                $rifeN = [int][math]::Floor($inCount * $ratioEff + 0.5)
                if ($rifeN -lt $keep) { $rifeN = $keep }
            }
            if (Test-Path -LiteralPath $chunkDir) { Remove-Item -LiteralPath $chunkDir -Recurse -Force -ErrorAction SilentlyContinue }
            New-Item -ItemType Directory -Path $chunkDir -Force | Out-Null
            $inDir = Join-Path $chunkDir "in"
            $oDir  = Join-Path $chunkDir "out"
            New-Item -ItemType Directory -Path $inDir -Force | Out-Null
            New-Item -ItemType Directory -Path $oDir -Force | Out-Null
            for ($i = $s; $i -le $inEnd; $i++) {
                Copy-Item -LiteralPath $allFrames[$i].FullName -Destination (Join-Path $inDir ("{0:D6}.jpg" -f ($i - $s + 1))) -Force
            }
            Say ("  [interp] 块 {0}/{1}  frames {2}..{3} 输入{4}帧 -> 生成{5}帧 保留{6}帧" -f ($ci+1), $totalChunks, ($s+1), ($inEnd+1), $inCount, $rifeN, $keep)
            $attemptStart = (Get-Date).AddSeconds(-2)
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $rifeNOrig = $rifeN
            $useHoldPlan = ($preHoldScanned -and ($preHoldPairs.Count -gt 0))
            if ($useHoldPlan) {
                $rCode = 0
                $segments = @()
                $curA = -1; $curB = -1
                $pStart = $s + 1; $pEnd = if ($isTail) { $frameCount - 1 } else { $e + 1 }
                for ($pp = $pStart; $pp -le $pEnd; $pp++) {
                    if ($holdPairSet.ContainsKey($pp)) {
                        if ($curA -ge 0) { $segments += @{ kind='rife'; a=$curA; b=$curB }; $curA = -1 }
                        $cK = [int][math]::Floor($pp * $ratioEff + 0.5)
                        $pK = [int][math]::Floor(($pp - 1) * $ratioEff + 0.5)
                        $segments += @{ kind='hold'; frame=$pp; count=($cK - $pK) }
                    } else {
                        if ($curA -lt 0) { $curA = $pp }
                        $curB = $pp
                    }
                }
                if ($curA -ge 0) { $segments += @{ kind='rife'; a=$curA; b=$curB } }
                if ($isTail) {
                    $lastPK = [int][math]::Floor(($frameCount - 1) * $ratioEff + 0.5)
                    if ($kEnd -gt $lastPK) { $segments += @{ kind='hold'; frame=$frameCount; count=($kEnd - $lastPK) } }
                }
                $outCursor = 0; $holdSegs = 0; $holdFramesChunk = 0; $rifeFramesChunk = 0; $subIdx = 0; $subFail = $false
                foreach ($seg in $segments) {
                    if ($seg.kind -eq 'hold') {
                        $cnt = [int]$seg.count
                        if ($cnt -le 0) { continue }
                        $srcJ = Join-Path $framesDir ("f{0:D6}.jpg" -f [int]$seg.frame)
                        if (-not (Test-JpegFile $srcJ)) { $subFail = $true; $rCode = 1; break }
                        for ($h=0; $h -lt $cnt; $h++) {
                            $outCursor++
                            Copy-Item -LiteralPath $srcJ -Destination (Join-Path $oDir ("{0:D8}.jpg" -f $outCursor)) -Force
                        }
                        $holdSegs++; $holdFramesChunk += $cnt
                    } else {
                        $a = [int]$seg.a; $b = [int]$seg.b
                        $subIdx++
                        $subRoot = Join-Path $chunkDir ("sub{0:D2}" -f $subIdx)
                        $subIn = Join-Path $subRoot 'in'; $subOut = Join-Path $subRoot 'out'
                        New-Item -ItemType Directory -Path $subIn -Force | Out-Null
                        New-Item -ItemType Directory -Path $subOut -Force | Out-Null
                        $srcStart0 = $a - 1
                        $isLastPairRun = ($b -ge ($frameCount - 1))
                        $srcEnd0 = if ($isLastPairRun) { $frameCount - 1 } else { $b }
                        $subInCount = $srcEnd0 - $srcStart0 + 1
                        $kA0 = [int][math]::Floor(($a - 1) * $ratioEff + 0.5)
                        $kB = [int][math]::Floor($b * $ratioEff + 0.5)
                        $subKeep = $kB - $kA0
                        if ($subKeep -lt 1) { $subKeep = 1 }
                        if ($isLastPairRun) { $subRifeN = $subKeep } else { $subRifeN = [int][math]::Floor($subInCount * $ratioEff + 0.5); if ($subRifeN -lt $subKeep) { $subRifeN = $subKeep } }
                        for ($ii = $srcStart0; $ii -le $srcEnd0; $ii++) {
                            Copy-Item -LiteralPath $allFrames[$ii].FullName -Destination (Join-Path $subIn ("{0:D6}.jpg" -f ($ii - $srcStart0 + 1))) -Force
                        }
                        $rs = Invoke-Native -Exe $RIFE -ArgList @('-i',$subIn,'-o',$subOut,'-n',"$subRifeN",'-f','%08d.jpg','-q','95','-m',$RIFEM,'-g','0') -Label 'rife'
                        if ($rs.Code -ne 0) { $subFail = $true; $rCode = $rs.Code; break }
                        $subFiles = @(Get-ChildItem -LiteralPath $subOut -Filter *.jpg -ErrorAction SilentlyContinue | Sort-Object Name)
                        if ($subFiles.Count -lt $subKeep) { $subFail = $true; $rCode = 1; Say ("  [holdskip] 子段 {0} 输出不足 {1}/{2}" -f $subIdx, $subFiles.Count, $subKeep); break }
                        for ($cj = 0; $cj -lt $subKeep; $cj++) {
                            $sf = $subFiles[$cj]
                            if ($sf.Length -lt 256 -or ($sf.Length -lt 4096 -and -not (Test-JpegFile $sf.FullName))) { $subFail = $true; break }
                            $outCursor++
                            Copy-Item -LiteralPath $sf.FullName -Destination (Join-Path $oDir ("{0:D8}.jpg" -f $outCursor)) -Force
                            $rifeFramesChunk++
                        }
                        if ($subFail) { $rCode = 1; break }
                        Remove-Item -LiteralPath $subRoot -Recurse -Force -ErrorAction SilentlyContinue
                    }
                }
                $r = [pscustomobject]@{ Code = [int]$rCode }
                $holdSkipSavedOut += $holdFramesChunk
                $rifeN = $keep
                Say ("  [holdskip] 块 {0}：保持 {1} 段/{2} 帧直接复制跳过 RIFE（原需生成 {3} 帧，保留 {4} 帧）" -f ($ci+1), $holdSegs, $holdFramesChunk, $rifeNOrig, $keep)
            } else {
                $r = Invoke-Native -Exe $RIFE -ArgList @('-i',$inDir,'-o',$oDir,'-n',"$rifeN",'-f','%08d.jpg','-q','95','-m',$RIFEM,'-g','0') -Label 'rife'
            }
            $sw.Stop()
            $oFilesGot = @(Get-ChildItem -LiteralPath $oDir -Filter *.jpg -ErrorAction SilentlyContinue)
            $badGot = 0
            foreach ($gf in $oFilesGot) { if ($gf.Length -lt 256 -or ($gf.Length -lt 4096 -and -not (Test-JpegFile $gf.FullName))) { $badGot++ } }
            $got = $oFilesGot.Count - $badGot
            Say ("  [interp] 块 {0} 完成 {1}/{2} 帧（保留 {3}）{4:N0}s exit={5} 坏帧={6}" -f $ci, $got, $rifeN, $keep, $sw.Elapsed.TotalSeconds, $r.Code, $badGot)
            $doneChunks = 0
            for ($xi = 0; $xi -lt $totalChunks; $xi++) {
                if (Test-Path -LiteralPath (Join-Path $dir ("w\c{0:D3}\.done" -f $xi))) { $doneChunks++ }
            }
            $elapsedI = ((Get-Date) - $t0).TotalSeconds
            $rateI = 0.0
            if ($elapsedI -gt 0 -and $doneChunks -gt 0) { $rateI = $doneChunks / $elapsedI }
            $etaI = -1.0
            if ($rateI -gt 0) { $etaI = ($totalChunks - $doneChunks) / $rateI }
            $pctI = $doneChunks / [double]$totalChunks
            Say ("  [interp] 进度 {0}/{1} 块（{2:P0}） 已用 {3} 剩余约 {4} 预计 {5} 完成" -f $doneChunks, $totalChunks, $pctI, (Fmt-Sec $elapsedI), (Fmt-Sec $etaI), (Get-Date).AddSeconds([math]::Max(0,$etaI)).ToString('HH:mm'))
            if ($got -ne $rifeN -or $r.Code -ne 0 -or $badGot -gt 0) {
                $try = 0
                if ($chunkTries.ContainsKey($ci)) { $try = $chunkTries[$ci] }
                $try++
                $chunkTries[$ci] = $try
                $gpuEv = @(Get-GpuFaultEvents -Since $attemptStart)
                Say ("  [interp] 块 {0} 不完整（有效 {1}/{2} 帧，坏帧 {5}，exit={3}，第 {4} 次），清理后重跑本块" -f ($ci+1), $got, $rifeN, $r.Code, $try, $badGot)
                if ($gpuEv.Count -gt 0) { Say ("  [gpu] 块 {0} 期间新增 nvlddmkm 153 共 {1} 条，最近 {2}" -f ($ci+1), $gpuEv.Count, $gpuEv[-1].TimeCreated.ToString('HH:mm:ss')); Wait-GpuCooldown 60 ("GPU 驱动瞬态错误（nvlddmkm 153）") }
                Remove-Item -LiteralPath $chunkDir -Recurse -Force -ErrorAction SilentlyContinue
                if ($try -ge 4) {
                    $state.failures += ("chunk$ci only $got/$rifeN")
                    Save-State $statePath $state
                    Say ("  [interp] 块 {0} 连续 4 次不完整，判停" -f ($ci+1))
                    $abort = $true
                    break
                }
                $ci--
                continue
            }

            # 黑帧检测：只检查本块会保留的前 keep 帧；源黑闪/其邻域过渡帧算合法暗帧，不算崩坏
            $yout = & $FFMPEG -v error -framerate 1 -i (Join-Path ($oDir.Replace('%','%%')) "%08d.jpg") -frames:v $keep -vf "signalstats,metadata=print:file=-" -f null - 2>&1
            $yvals = @($yout | Select-String "YAVG" | ForEach-Object { [double](($_.Line -split "=")[1]) })
            $scan = $yvals.Count
            $blacks = 0
            $srcDark = 0
            $badOut = @()
            $srcLum = @()
            if ($scan -gt 0) {
                $inPat = Join-Path ($inDir.Replace('%','%%')) "%06d.jpg"
                $sin = & $FFMPEG -v error -framerate 1 -start_number 1 -i $inPat -vf "signalstats,metadata=print:file=-" -f null - 2>&1
                $srcLum = @($sin | Select-String "YAVG" | ForEach-Object { [double](($_.Line -split "=")[1]) })
            }
            if ($scan -gt 0 -and $srcLum.Count -gt 0) {
                $nearRadius = 2
                for ($j = 0; $j -lt $yvals.Count; $j++) {
                    if ($yvals[$j] -ge 5.0) { continue }
                    $blacks++
                    $srcPos = $s + ($j / [double]$ratioEff)
                    $c0 = [int][math]::Floor($srcPos) - $s
                    $nearDark = $false
                    for ($k = $c0 - $nearRadius; $k -le $c0 + $nearRadius + 1; $k++) {
                        if ($k -ge 0 -and $k -lt $srcLum.Count -and $srcLum[$k] -lt 5.0) { $nearDark = $true; break }
                    }
                    if ($nearDark) { $srcDark++ } else { $badOut += $j }
                }
            } elseif ($scan -gt 0) {
                # 无法读取源亮度时保守处理：不把黑帧当崩坏，避免误杀
                $srcDark = $blacks
            }
            $realBlacks = $badOut.Count
            $blackRate = 0.0
            if ($scan -gt 0) { $blackRate = $realBlacks / [double]$scan }
            if ($scan -gt 0) { Say ("  [interp] 块 {0} 黑帧 {1}（其中 {2} 帧邻域源黑合法，判崩 {3}，{4:P1}）" -f ($ci+1), $blacks, $srcDark, $realBlacks, $blackRate) }
            if ($badOut.Count -gt 0 -and $blackRate -le ($BlackTol / 100.0)) {
                $patched = 0
                foreach ($j in $badOut) {
                    $dstImg = Join-Path $oDir ("{0:D8}.jpg" -f ($j + 1))
                    $preIdx = $j
                    if ($preIdx -lt 1) { $preIdx = 1 }
                    $srcImg2 = Join-Path $oDir ("{0:D8}.jpg" -f $preIdx)
                    if ((Test-JpegFile $srcImg2) -and (Test-Path -LiteralPath $dstImg)) {
                        Copy-Item -LiteralPath $srcImg2 -Destination $dstImg -Force
                        $patched++
                    }
                }
                if ($patched -gt 0) { Say ("  [interp] 块 {0} 零星黑帧用前一帧覆盖 {1} 帧" -f ($ci+1), $patched) }
            }
            if ($scan -gt 0) { Say ("  [interp] 块 {0} 黑帧 {1}/{2} ({3:P1})" -f ($ci+1), $blacks, $scan, $blackRate) }
            # 尾块特判：最后一块输入不足时 RIFE 偶发整块黑帧；源本来就不是黑时用有效帧补齐
            if ($isTail -and $blackRate -gt ($BlackTol / 100.0) -and $scan -gt 0) {
                $oFiles = @(Get-ChildItem -LiteralPath $oDir -Filter *.jpg -ErrorAction SilentlyContinue | Sort-Object Name)
                $good = $null
                foreach ($f in $oFiles) {
                    $sN = & $FFMPEG -v error -i $f.FullName -vf "signalstats,metadata=print:file=-" -f null - 2>&1
                    $vN = @($sN | Select-String "YAVG" | ForEach-Object { [double](($_.Line -split "=")[1]) })
                    if ($vN.Count -gt 0 -and $vN[0] -ge 5.0) { $good = $f; break }
                }
                if (-not $good -and $ci -gt 0) {
                    $prevOut = Join-Path (Join-Path $dir ("w\c{0:D3}" -f ($ci - 1))) "out"
                    if (Test-Path -LiteralPath $prevOut) {
                        $pLast = @(Get-ChildItem -LiteralPath $prevOut -Filter *.jpg -ErrorAction SilentlyContinue | Sort-Object Name) | Select-Object -Last 1
                        if ($pLast) { $good = $pLast }
                    }
                }
                if (-not $good -and $oFiles.Count -gt 0) { $good = $oFiles[0] }
                if ($good) {
                    $padded = 0
                    foreach ($f in $oFiles) { if ($f.FullName -ne $good.FullName) { Copy-Item -LiteralPath $good.FullName -Destination $f.FullName -Force; $padded++ } }
                    Say ("  [interp] 尾块黑帧（抽样 {0}，黑 {1}），用有效帧补齐 {2} 张后继续" -f $scan, $blacks, $padded)
                }
                $blackRate = 0.0
            }
            if ($blackRate -gt ($BlackTol / 100.0)) {
                $try = 0
                if ($chunkTries.ContainsKey($ci)) { $try = $chunkTries[$ci] }
                $try++
                $chunkTries[$ci] = $try
                $gpuEv = @(Get-GpuFaultEvents -Since $attemptStart)
                Say ("  [interp] 块 {0} 黑帧率 {1:P0}（{2}/{3} 抽样，第 {4} 次），单块重跑" -f ($ci+1), $blackRate, $blacks, $scan, $try)
                if ($gpuEv.Count -gt 0) { Say ("  [gpu] 块 {0} 期间新增 nvlddmkm 153 共 {1} 条，最近 {2}" -f ($ci+1), $gpuEv.Count, $gpuEv[-1].TimeCreated.ToString('HH:mm:ss')); Wait-GpuCooldown 60 ("GPU 驱动瞬态错误导致黑帧（nvlddmkm 153）") }
                Remove-Item -LiteralPath $chunkDir -Recurse -Force -ErrorAction SilentlyContinue
                if ($try -ge 5) {
                    $state.failures += ("chunk$ci black " + $blacks + '/' + $scan)
                    Save-State $statePath $state
                    Say ("  [interp] 块 {0} 连续 5 次黑帧，停" -f ($ci+1))
                    $abort = $true
                    break
                }
                $ci--
                continue
            }
            # 只保留本块归属的前 keep 帧（前瞻插出的尾部过渡帧丢弃，由下一块从 e+1 继续）
            if ($got -gt $keep) {
                $extraFiles = @(Get-ChildItem -LiteralPath $oDir -Filter *.jpg -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Skip $keep)
                foreach ($xf in $extraFiles) { Remove-Item -LiteralPath $xf.FullName -Force -ErrorAction SilentlyContinue }
                Say ("  [interp] 块 {0} 丢弃前瞻输出 {1} 帧，保留 {2} 帧" -f ($ci+1), $extraFiles.Count, $keep)
            }
            $left = @(Get-ChildItem -LiteralPath $oDir -Filter *.jpg -ErrorAction SilentlyContinue).Count
            if ($left -ne $keep) {
                $try = 0
                if ($chunkTries.ContainsKey($ci)) { $try = $chunkTries[$ci] }
                $try++
                $chunkTries[$ci] = $try
                Say ("  [interp] 块 {0} 保留帧数异常（{1}/{2}，第 {3} 次），清理后重跑本块" -f ($ci+1), $left, $keep, $try)
                Remove-Item -LiteralPath $chunkDir -Recurse -Force -ErrorAction SilentlyContinue
                if ($try -ge 4) { $state.failures += "chunk$ci keep $left/$keep"; Save-State $statePath $state; Say ("  [interp] 块 {0} 连续 4 次保留帧数异常，判停" -f ($ci+1)); $abort = $true; break }
                $ci--
                continue
            }
            New-Item -ItemType File -Path $doneFlag -Force | Out-Null
            Remove-Item -LiteralPath $inDir -Recurse -Force -ErrorAction SilentlyContinue
            $state.lastUpdate = (Now)
            Save-State $statePath $state
            if ($script:LowImpactActive) {
                if ($LowImpactDelayMs -gt 0) { Start-Sleep -Milliseconds $LowImpactDelayMs }
                Wait-ChairViewerYield
            }
        }

        $interpRound++
        if ($abort) { break }

        # ---- assemble chunks: oDir 内已是各块归属帧，直接顺序拼接（不再丢头部）----
        $missingChunks = @()
        for ($mc = 0; $mc -lt $totalChunks; $mc++) {
            if (-not (Test-Path -LiteralPath (Join-Path $dir ("w\c{0:D3}\.done" -f $mc)))) { $missingChunks += ($mc + 1) }
        }
        if ($missingChunks.Count -gt 0) {
            $state.failures += ("missingchunks " + ($missingChunks -join ','))
            Save-State $statePath $state
            Say ("  [interp] 拼接前检查：未完成块 {0} 个（{1}），不拼接、判本文件失败" -f $missingChunks.Count, ($missingChunks -join ','))
            $fileFail = $true
            break
        }
        Say "  [interp] 拼接分块..."
        Get-ChildItem -LiteralPath $outDir -Filter *.jpg -ErrorAction SilentlyContinue | Remove-Item -Force
        $global = 0
        for ($ci = 0; $ci -lt $totalChunks; $ci++) {
            $chunkDir = Join-Path $dir ("w\c{0:D3}" -f $ci)
            if (-not (Test-Path -LiteralPath (Join-Path $chunkDir ".done"))) { continue }
            $oDir = Join-Path $chunkDir "out"
            $files = @(Get-ChildItem -LiteralPath $oDir -Filter *.jpg | Sort-Object Name)
            for ($i = 0; $i -lt $files.Count; $i++) {
                $global++
                Copy-Item -LiteralPath $files[$i].FullName -Destination (Join-Path $outDir ("{0:D8}.jpg" -f $global)) -Force
            }
        }
        $outCount = @(Get-ChildItem -LiteralPath $outDir -Filter *.jpg).Count
        $badAsm = 0
        foreach ($af in @(Get-ChildItem -LiteralPath $outDir -Filter *.jpg -ErrorAction SilentlyContinue)) { if (-not (Test-JpegFile $af.FullName)) { $badAsm++ } }
        if ($badAsm -gt 0) {
            $state.failures += "badassemble $badAsm"
            Save-State $statePath $state
            Say ("  [interp] 拼出的帧中有损坏/空 JPEG {0} 张，拒绝进入编码" -f $badAsm)
            $fileFail = $true
            break
        }
        Say "  [interp] 拼出 $outCount 帧"
        $secInterp = ((Get-Date) - $tFile).TotalSeconds
        if ($outCount -gt 0 -and $outCount -ne $target -and [math]::Abs($outCount - $target) -le $totalChunks) {
            Say ("  [interp] 全部块已完成；分块取整累计差 {0} 帧（实际 {1}/目标 {2}），按实际帧数继续" -f ($target - $outCount), $outCount, $target)
            $target = $outCount
            $state.targetFrames = $outCount
            Save-State $statePath $state
        }
        if ($outCount -lt $target) {
            $state.failures += "assemble $outCount/$target"
            Save-State $statePath $state
            Say ("  [interp] 拼接只得到 {0}/{1} 帧（有块没完成），判本文件失败" -f $outCount, $target)
            $fileFail = $true
            break
        }
        $freedBlocks = [long]0
        for ($ci2 = 0; $ci2 -lt $totalChunks; $ci2++) {
            $chunkDir2 = Join-Path $dir ("w\c{0:D3}" -f $ci2)
            if (Test-Path -LiteralPath $chunkDir2) {
                $sz2 = (Get-ChildItem -LiteralPath $chunkDir2 -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
                if ($sz2) { $freedBlocks += [long]$sz2 }
                Remove-Item -LiteralPath $chunkDir2 -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        if ($freedBlocks -gt 0) { Say ("  [interp] 清理 {0} 个块目录，释放 {1:N2} GB" -f $totalChunks, ($freedBlocks/1GB)) }
        $state.stage = 'encode'
        Save-State $statePath $state
    }
    if ($abort) {
        $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='interpolate'; Note='chunk failed' }
        continue
    }
    if ($fileFail) { continue }
    if ($outCount -ge $target) {
        Say "  [interp] 已完成 $outCount 帧，跳过"
        if ($state.stage -eq 'interpolate') { $state.stage = 'encode'; Save-State $statePath $state }
    }
    if ($holdSkipSavedOut -gt 0) {
        $state | Add-Member -NotePropertyName holdSkipSavedOut -NotePropertyValue ([int]$holdSkipSavedOut) -Force
        Say ("  [holdskip] 补帧阶段直接跳过 RIFE 生成 {0} 帧" -f $holdSkipSavedOut)
        Save-State $statePath $state
    }

    # ---- stage: cutfix (hard cut ghosting removal) ----
    # 判据：SSIM（结构相似度）。PSNR 对整体亮度变化极度敏感 —— 11月20日 舞台灯光变强被误判 10 处，
    # 抽 f1177/f1178 对比确认两帧结构完全相同、只是变亮。SSIM 实测：真硬切 0.32 / 剧烈运动 0.58~0.62 /
    # 纯亮度变化 0.9998，用 0.55 分界能干净区分。
    # 实现：GPU 解码 + ffmpeg 一次算完整相邻帧 SSIM 序列，替代原来的 PowerShell 双重循环（2.3 亿次数组访问）。
    $cutFlag = Join-Path $dir "w\.cutfix_done"
    $cutFlagV2 = Join-Path $dir "w\.cutfix_done_v2"
        $cutFlagV3 = Join-Path $dir "w\.cutfix_done_v3"
    if (-not (Test-Path -LiteralPath $cutFlagV3)) {
        $cuts = @()
        $cacheDoc = Read-ChairSourceScanCache -WorkDir $dir
        $scanSig = Get-ChairSourceScanSignature -SrcFile $file.FullName -SrcFrames ([int]$state.srcFrames)
        if ($cacheDoc -and $cacheDoc.cut -and ([string]$cacheDoc.cut.sig -eq $scanSig) -and ([double]$cacheDoc.cut.cutSsim -eq $CutSsim)) {
            $cuts = @($cacheDoc.cut.hits | ForEach-Object { [pscustomobject]@{ Idx=[int]$_.idx; Score=[math]::Round([double]$_.score,4) } })
            Say ('  [cutfix] 复用源侧扫描缓存：命中 {0} 处 (SSIM<{1})' -f $cuts.Count, $CutSsim)
        } else {
            Say "  [cutfix] 检测硬切（SSIM 序列）..."
            $ssimLog = Join-Path $dir "w\ssim.log"
            Remove-Item -LiteralPath $ssimLog -Force -ErrorAction SilentlyContinue
            $ssimChain = '[0:v]hwdownload,format=nv12,scale=480:-2,split[a][b];[a]trim=start_frame=1,setpts=PTS-STARTPTS[x];[b]setpts=PTS-STARTPTS[y];[x][y]ssim=stats_file=ssim.log'
            $ssimArgs = @('-y','-v','error','-hwaccel','cuda','-hwaccel_output_format','cuda','-i',$file.FullName,'-filter_complex',$ssimChain,'-f','null','-')
            Push-Location -LiteralPath (Join-Path $dir "w")
            try {
                $null = Invoke-Native -Exe $FFMPEG -ArgList $ssimArgs -Label 'ssimseq'
            } finally {
                Pop-Location
            }
            if (-not (Test-Path -LiteralPath $ssimLog)) {
                Say "  [cutfix] GPU 解码不可用，回退 CPU..."
                $ssimChainCpu = '[0:v]scale=480:-2,split[a][b];[a]trim=start_frame=1,setpts=PTS-STARTPTS[x];[b]setpts=PTS-STARTPTS[y];[x][y]ssim=stats_file=ssim.log'
                $ssimArgsCpu = @('-y','-v','error','-i',$file.FullName,'-filter_complex',$ssimChainCpu,'-f','null','-')
                Push-Location -LiteralPath (Join-Path $dir "w")
                try {
                    $null = Invoke-Native -Exe $FFMPEG -ArgList $ssimArgsCpu -Label 'ssimseqcpu'
                } finally {
                    Pop-Location
                }
            }
            if (Test-Path -LiteralPath $ssimLog) {
                $ln = 0
                foreach ($line in [System.IO.File]::ReadLines($ssimLog)) {
                    $ln++
                    if ($line -match 'All:([\d.]+)') {
                        $sv = [double]$Matches[1]
                        if ($sv -lt $CutSsim) {
                            $cuts += [pscustomobject]@{ Idx = $ln; Score = [math]::Round($sv, 4) }
                        }
                    }
                }
                Remove-Item -LiteralPath $ssimLog -Force -ErrorAction SilentlyContinue
                Save-ChairSourceScanCache -WorkDir $dir -Section 'cut' -Value ([ordered]@{ sig=$scanSig; cutSsim=$CutSsim; width=480; hits=@($cuts | ForEach-Object { [ordered]@{ idx=[int]$_.Idx; score=[double]$_.Score } }); scannedAt=(Now) })
            }
            Say ('  [cutfix] 命中 {0} 处 (SSIM<{1})' -f $cuts.Count, $CutSsim)
            if ($cuts.Count -gt 0) {
                $first3 = ($cuts | Select-Object -First 3 | ForEach-Object { "f$($_.Idx)(ssim=$($_.Score))" }) -join ' '
                Say ("  [cutfix] 前几处: $first3")
            }
        }
        # 快剪素材可能有几十处切点；只修差异最极端的那一批，避免整片被冻结变卡
        $limit = [math]::Max(3, [int]($state.srcFrames * 0.05))
        if ($cuts.Count -gt $limit) {
            Say ("  [cutfix] 命中超过上限 {0}（源帧 5%），只修差异最大的 {0} 处" -f $limit)
            $cuts = @($cuts | Sort-Object Score | Select-Object -First $limit)
        }
        # 切点感知插帧（v3）：硬切区间 (idx-1, idx) 内、idx+1 帧时间戳尚未到达；
        # 所有中间输出帧统一保持切点前一源帧 idx，不能按“最近源帧”提前显示下一镜头。
        # 这样每个源帧仍占据固定输出帧数（例如 24→120 每源帧 5 帧），避免切点处 3/7 帧驻留不均。
        $fixedTotal = 0; $fixedMissing = 0
        $ratioFix = [double]$state.interpMult
        if ($ratioFix -le 0) { $ratioFix = 1.0 }
        $srcTotalFix = [int]$state.srcFrames
        $targetFix = [int]$state.targetFrames
        $cutIdxList = @($cuts | ForEach-Object { [int]$_.Idx })
        $cutRepl = @(Get-ChairTemporalReplacements -PairIndices $cutIdxList -SrcFrames $srcTotalFix -TargetFrames $targetFix -Ratio $ratioFix -Pick "previous")
        foreach ($rp in $cutRepl) {
            $g = [int]$rp.OutputIndex; $pickIdx = [int]$rp.SourceFrame
            $srcFrame = Join-Path $framesDir ("f{0:D6}.jpg" -f $pickIdx)
            $dstFrame = Join-Path $outDir ("{0:D8}.jpg" -f $g)
            if ((Test-Path -LiteralPath $srcFrame) -and (Test-Path -LiteralPath $dstFrame)) {
                try { [System.IO.File]::Copy($srcFrame, $dstFrame, $true); $fixedTotal++ } catch { $fixedMissing++ }
            } else { $fixedMissing++ }
        }
        Say ("  [cutfix] 切点感知插帧：跨切点输出帧保持切点前一源帧 {0} 帧（缺失/跳过 {1}）" -f $fixedTotal, $fixedMissing)
        New-Item -ItemType File -Path $cutFlag -Force | Out-Null
        New-Item -ItemType File -Path $cutFlagV2 -Force | Out-Null
        New-Item -ItemType File -Path $cutFlagV3 -Force | Out-Null
        $state.lastUpdate = (Now)
        Save-State $statePath $state
    } else {
        Say "  [cutfix] 切点修复已完成，跳过"
    }

    # ---- stage: holdfix (duplicate/hold frame aware interpolation) ----
    # 动漫常见一拍二/一拍三与重复帧：相邻源帧几乎相同（SSIM 高且帧差极小）时，
    # RIFE 在这些区间生成的中间帧只会带来抖动/线条变形；直接替换为前一源帧保持稳定并维持等时长节拍。
    # 必须同时看 SSIM 与 YMAX：静态背景上只有小物体运动时 SSIM 也会很高，但 YMAX 很大，
    # 这类不能判为保持帧（实测 30fps 样本 SSIM 0.9978 但 YMAX=120）。
    $holdFlagV1 = Join-Path $dir "w\.holdfix_done_v1"
    if (-not $NoHoldFix) {
        if (-not (Test-Path -LiteralPath $holdFlagV1)) {
            if ($preHoldScanned) {
                $holdPairs = @($preHoldPairs)
                Say ("  [holdfix] 复用 HoldSkip 预扫结果：保持帧 {0} 处" -f $holdPairs.Count)
            } else {
                Say ("  [holdfix] 扫描重复/保持帧（SSIM>={0}, YMAX<={1}）..." -f $HoldSsim, $HoldMaxDiff)
                $holdPairs = @(Get-ChairSourceHoldPairs -WorkDir $dir -SrcFile $file.FullName -SrcFrames ([int]$state.srcFrames) -MinSsim $HoldSsim -MaxDiff $HoldMaxDiff -MaxAvgDiff $HoldMaxAvgDiff)
            }
            $holdDetected = $holdPairs.Count
            Say ("  [holdfix] 命中保持帧 {0} 处 (SSIM>={1}, YMAX<={2})" -f $holdDetected, $HoldSsim, $HoldMaxDiff)
            if ($holdDetected -gt 0) {
                $first3h = ($holdPairs | Select-Object -First 3 | ForEach-Object { "f$_" }) -join " "
                Say ("  [holdfix] 前几处: $first3h")
                $srcHold = [int]$state.srcFrames; if ($srcHold -le 0) { $srcHold = $frameCount }
                $targetHold = [int]$state.targetFrames; if ($targetHold -le 0) { $targetHold = $outCount }
                $ratioHold = 1.0
                if ($srcHold -gt 0 -and $targetHold -gt 0) { $ratioHold = [double]$targetHold / [double]$srcHold }
                $holdPairsValid = @($holdPairs | Where-Object { [int]$_ -ge 1 -and [int]$_ -lt $srcHold })
                $holdRepl = @(Get-ChairTemporalReplacements -PairIndices @($holdPairsValid) -SrcFrames $srcHold -TargetFrames $targetHold -Ratio $ratioHold -Pick "previous")
                foreach ($rp in $holdRepl) {
                    $g = [int]$rp.OutputIndex; $pickIdx = [int]$rp.SourceFrame
                    $srcFrame = Join-Path $framesDir ("f{0:D6}.jpg" -f $pickIdx)
                    $dstFrame = Join-Path $outDir ("{0:D8}.jpg" -f $g)
                    if ((Test-Path -LiteralPath $srcFrame) -and (Test-Path -LiteralPath $dstFrame)) {
                        try { [System.IO.File]::Copy($srcFrame, $dstFrame, $true); $holdsFixed++ } catch { $holdsMissing++ }
                    } else { $holdsMissing++ }
                }
            }
            $state | Add-Member -NotePropertyName holdsDetected -NotePropertyValue ([int]$holdDetected) -Force
            $state | Add-Member -NotePropertyName holdsFixed -NotePropertyValue ([int]$holdsFixed) -Force
            $state | Add-Member -NotePropertyName holdsMissing -NotePropertyValue ([int]$holdsMissing) -Force
            $state.lastUpdate = (Now)
            Save-State $statePath $state
            Say ("  [holdfix] 保持帧感知插帧：输出帧替换为源帧 {0} 帧（缺失/跳过 {1}）" -f $holdsFixed, $holdsMissing)
            New-Item -ItemType File -Path $holdFlagV1 -Force | Out-Null
        } else {
            Say "  [holdfix] 保持帧修复已完成，跳过"
        }
    }
    }

    # ---- 预计算编码滤镜/色彩参数（-PipeOverlap 分段编码要用）----
    $vfColor = ''
    $colorArgs = @()
    $cs = 'bt709'; $cp = 'bt709'; $ct = 'bt709'
    try {
        $cprobe0 = & $FFPROBE -v error -select_streams v:0 -show_entries "stream=color_space,color_primaries,color_transfer" -of default=nw=1 $file.FullName 2>$null
        $cmap0 = @{}
        foreach ($cl0 in $cprobe0) { $kv0 = "$cl0" -split "=",2; if ($kv0.Count -eq 2) { $cmap0[$kv0[0].Trim()] = $kv0[1].Trim() } }
        if ($cmap0["color_space"] -and $cmap0["color_space"] -ne "unknown") { $colorArgs += @("-colorspace", $cmap0["color_space"]) }
        if ($cmap0["color_primaries"] -and $cmap0["color_primaries"] -ne "unknown") { $colorArgs += @("-color_primaries", $cmap0["color_primaries"]) }
        if ($cmap0["color_transfer"] -and $cmap0["color_transfer"] -ne "unknown") { $colorArgs += @("-color_trc", $cmap0["color_transfer"]) }
        $colorArgs += @("-color_range","tv")
        if ($cmap0["color_space"]) { $cs = $cmap0["color_space"] }
        if ($cmap0["color_primaries"]) { $cp = $cmap0["color_primaries"] }
        if ($cmap0["color_transfer"]) { $ct = $cmap0["color_transfer"] }
        if ($cmap0["color_transfer"] -in @("smpte2084","arib-std-b67")) {
            $colorArgs = @("-colorspace","bt709","-color_primaries","bt709","-color_trc","bt709","-color_range","tv")
            $cs = "bt709"; $cp = "bt709"; $ct = "bt709"
        }
        $vfPre = "scale=in_range=full:out_range=limited,format=yuv420p,lutyuv=y='if(lt(val\,20)\,16\,val)'"
        if ($TemporalDenoise -gt 0) { $vfPre = $vfPre + ",hqdn3d=0:0:${TemporalDenoise}:${TemporalDenoise}" }
        $fxPre = @()
        switch ($Denoise) {
            'light'  { $fxPre += 'hqdn3d=1.5:1.5:3:3' }
            'medium' { $fxPre += 'hqdn3d=3:3:6:6' }
            'heavy'  { $fxPre += 'hqdn3d=6:6:12:12'; $fxPre += 'deblock=filter=weak:block=8' }
        }
        switch ($Color) {
            's-curve'   { $fxPre += "curves=all='0/0 0.15/0.162 0.25/0.24 0.5/0.52 0.75/0.82 1/1'"; $fxPre += 'eq=saturation=1.05:contrast=1.04' }
            'warm-cool' { $fxPre += 'colorbalance=rs=0.06:gs=0.01:bs=-0.08:rm=0.04:gm=-0.01:bm=-0.05'; $fxPre += 'eq=contrast=1.10:saturation=1.12' }
            'soft'      { $fxPre += 'eq=contrast=1.05:brightness=0.0:saturation=1.06:gamma=0.985,colorbalance=rm=0.015:bm=-0.015:rs=0.01:bs=-0.01' }
        }
        switch ($Vhs) { 'heavy' { $fxPre += 'noise=alls=40:allf=t+u'; $fxPre += 'chromashift=cbh=5:crh=-5'; $fxPre += 'gblur=sigma=1.2'; $fxPre += 'eq=contrast=0.92:saturation=0.72:brightness=0.03' } }
        switch ($Crt) { 'heavy' { $fxPre += 'lenscorrection=k1=-0.13:k2=0.04'; $fxPre += 'drawgrid=w=iw:h=2:t=1:c=black@0.22'; $fxPre += 'vignette=PI/3.5'; $fxPre += 'rgbashift=rh=2:bh=-2'; $fxPre += 'gblur=sigma=0.8'; $fxPre += 'eq=contrast=1.06:saturation=1.05:brightness=-0.02' } }
        if ($fxPre.Count -gt 0) { $vfPre = $vfPre + ',' + ($fxPre -join ',') }
        if ($MotionBlur) { $vfPre = $vfPre + ",tmix=frames=2:weights='1 1'" }
        if ($Cas -gt 0) { $vfPre = $vfPre + (",cas=strength=" + $Cas.ToString([System.Globalization.CultureInfo]::InvariantCulture)) }
        if ($Dither -gt 0) { $vfPre = $vfPre + (",noise=alls=" + $Dither + ":allf=t+u") }
        $vfColor = $vfPre + ",setsar=" + $srcSar + ",setparams=color_primaries=${cp}:color_trc=${ct}:colorspace=${cs}:range=tv"
    } catch {
        $vfColor = ''
    }

    # ---- stage: superres (optional) ----
    $videoSource = if ($NoInterp) { $framesDir } else { $outDir }
    $srDedupInfo = $null
    if ($SuperRes -ne 'none') {
        $srFrameCount = 0
        if (Test-Path -LiteralPath $srDir) {
            $srFrameCount = @(Get-ChildItem -LiteralPath $srDir -Filter *.jpg).Count
        }
        $srInDir = if ($NoInterp) { $framesDir } else { $outDir }
        $interpCount = @(Get-ChildItem -LiteralPath $srInDir -Filter *.jpg).Count
        if ($srFrameCount -lt $interpCount) {
            New-Item -ItemType Directory -Path $srDir -Force | Out-Null
            $state.stage = 'superres'
            $state.lastUpdate = (Now)
            Save-State $statePath $state
            $s = 2
            if ($SuperRes -eq '4x') { $s = 4 }
            elseif ($SuperRes -eq '3x') { $s = 3 }
            $srDedup = $null
            $srRunInput = $srInDir
            if (-not $NoSrDedup) {
                try {
                    $srDedup = Prepare-ChairSrDedup -InDir $srInDir -OutDir $srDir -StageDir (Join-Path $dir 'w\sr_unique_in') -Manifest (Join-Path $dir 'w\sr_dedup.json')
                    if ($srDedup) {
                        $srDedupInfo = $srDedup
                        if (-not $srDedup.useOriginalInput -and -not $srDedup.nothingToDo) { $srRunInput = $srDedup.stageDir }
                        Say ("  [superres] 重复帧复用：输入 {0} 帧，唯一 {1} 帧，重复 {2} 帧；需超分 {3} 帧" -f $srDedup.total, $srDedup.unique, $srDedup.duplicate, $srDedup.need)
                    }
                } catch {
                    Say ("  [superres] 重复帧复用准备失败，回退全量超分：" + $_.Exception.Message)
                    $srDedup = $null; $srDedupInfo = $null; $srRunInput = $srInDir
                }
            }
            Say ("  [superres] $SuperRes 超分中（$interpCount 帧，按经验速率预计约 {0}）... " -f (Fmt-Sec ($interpCount * 0.156)))
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $esrErr = Join-Path $OutRoot 'esrgan.err.log'
            $esrOut = Join-Path $OutRoot 'esrgan.out.log'
            # Real-ESRGAN (ncnn) 在含 emoji/代理对或超长路径下保存 jpg 会 0xC0000409 崩溃且 0 帧；
            # 统一通过 TEMP 下的短 ASCII 目录联接（junction）传入/传出，避开其 Windows 路径缺陷。
            $srLinkRoot = Join-Path $env:TEMP ("chair_sr_{0}_{1}" -f $PID,([guid]::NewGuid().ToString('N').Substring(0,8)))
            $srLinkIn = Join-Path $srLinkRoot 'in'
            $srLinkOut = Join-Path $srLinkRoot 'out'
            $srEsrIn = $srInDir
            $srEsrOut = $srDir
            $srLinkOk = $false
            try {
                New-Item -ItemType Directory -Path $srLinkRoot -Force -ErrorAction Stop | Out-Null
                New-Item -ItemType Junction -Path $srLinkIn -Target ([WildcardPattern]::Escape([string]$srRunInput)) -ErrorAction Stop | Out-Null
                New-Item -ItemType Junction -Path $srLinkOut -Target ([WildcardPattern]::Escape([string]$srDir)) -ErrorAction Stop | Out-Null
                $srEsrIn = $srLinkIn; $srEsrOut = $srLinkOut; $srLinkOk = $true
                Say '  [superres] 使用短 ASCII 路径联接调用 Real-ESRGAN（规避 emoji/超长路径写入崩溃）'
            } catch {
                Say ('  [superres] 短路径联接创建失败，回退原路径: ' + $_.Exception.Message)
            }
            $skipSrRun = [bool]($srDedup -and $srDedup.nothingToDo)
            $esrProc = $null
            if (-not $skipSrRun) {
                $esrProc = Start-Process -FilePath $ESR `
                    -ArgumentList @('-i',(Quote-Arg $srEsrIn),'-o',(Quote-Arg $srEsrOut),'-s',"$s",'-n','realesr-animevideov3','-m',(Quote-Arg $ESRM),'-g','0','-f','jpg') `
                    -PassThru -WindowStyle Hidden `
                    -RedirectStandardError $esrErr -RedirectStandardOutput $esrOut
                $null = $esrProc.Handle
            } else {
                Say ("  [superres] 唯一帧均已有输出，跳过 Real-ESRGAN 调用，直接补齐 {0} 帧重复输出" -f $srDedup.duplicate)
            }
            # ---- 流水重叠：超分还在跑时，另起一个进程边产出边分段编码 ----
            $pipeProc = $null
            $srDedupStaged = [bool]($srDedup -and -not $srDedup.useOriginalInput -and -not $srDedup.nothingToDo)
            if ($srDedupStaged -and $PipeOverlap) { Say '  [pipe] 重复帧复用启用（输入已去重），本次不启用流水重叠编码，避免重复帧未补齐时开始编码' }
            if ($PipeOverlap -and $vfColor -and -not $srDedupStaged) {
                try {
                    $vfFile = Join-Path $dir 'w\vf_pipe.txt'
                    [System.IO.File]::WriteAllText($vfFile, $vfColor, (New-Object System.Text.UTF8Encoding($false)))
                    $peEnc = 'av1'; $pePre = 'p5'; $peCq = 34
                    if ($EncMode -eq 'preview') { $peEnc = 'nvenc'; $pePre = 'p7'; $peCq = 20 }
                    elseif ($EncMode -eq 'custom') { $peEnc = $Encoder; $pePre = $NvencPreset; $peCq = $NvencCq }
                    $cfgObj = [ordered]@{
                        SrDir = $srDir; Out = $finalOut; TotalFrames = $interpCount; Fps = $TargetFps
                        VfFile = $vfFile; Encoder = $peEnc; Preset = $pePre; Cq = $peCq
                        Audio = $audioPath; Ffmpeg = $FFMPEG; Ffprobe = $FFPROBE
                        Chunk = $PipeChunk; EsrPid = $esrProc.Id; ColorArgs = @($colorArgs)
                    }
                    $cfgPath = Join-Path $env:TEMP ("chair_pipe_{0}.json" -f $PID)
                    [System.IO.File]::WriteAllText($cfgPath, ($cfgObj | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
                    $pipeProc = Start-Process -FilePath "powershell.exe" `
                        -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',("`"" + (Join-Path $ChairRoot 'pipe_enc.ps1') + "`""),'-Config',("`"" + $cfgPath + "`"")) `
                        -PassThru -WindowStyle Hidden `
                        -RedirectStandardOutput (Join-Path $dir 'pipe.log') -RedirectStandardError (Join-Path $dir 'pipe.err')
                    Say ("  [pipe] 分段编码已启动（每 {0} 帧一段，边超分边编码）" -f $PipeChunk)
                } catch {
                    Say ("  [pipe] 启动失败，回退串行编码：" + $_.Exception.Message)
                    $pipeProc = $null
                }
            }
            $lastSay = 0.0
            while ($esrProc -and -not $esrProc.HasExited) {
                Start-Sleep -Seconds 10
                $esrProc.Refresh()
                if ($esrProc.HasExited) { break }
                $el = $sw.Elapsed.TotalSeconds
                if (($el - $lastSay) -ge 30) {
                    $lastSay = $el
                    $n = 0
                    try { $n = @(Get-ChildItem -LiteralPath $srDir -Filter *.jpg -ErrorAction SilentlyContinue).Count } catch { }
                    $rate = 0.0
                    if ($el -gt 0 -and $n -gt 0) { $rate = $n / $el }
                    $eta = -1.0
                    if ($rate -gt 0) { $eta = ($interpCount - $n) / $rate }
                    $pct = 0.0
                    if ($interpCount -gt 0) { $pct = $n / [double]$interpCount }
                    Say ("  [superres] 进度 {0}/{1}（{2:P0}） 已用 {3} 剩余约 {4} 预计 {5} 完成" -f $n, $interpCount, $pct, (Fmt-Sec $el), (Fmt-Sec $eta), (Get-Date).AddSeconds([math]::Max(0,$eta)).ToString('HH:mm'))
                }
            }
            $sw.Stop()
            if ($srLinkOk -and $srLinkRoot -and (Test-Path -LiteralPath $srLinkRoot)) {
                try {
                    foreach ($lk in @($srLinkIn,$srLinkOut)) { try { if (Test-Path -LiteralPath $lk) { [System.IO.Directory]::Delete($lk) } } catch { } }
                    try { [System.IO.Directory]::Delete($srLinkRoot) } catch { Remove-Item -LiteralPath $srLinkRoot -Force -Recurse -ErrorAction SilentlyContinue }
                } catch { }
            }
            $srFrameCount = @(Get-ChildItem -LiteralPath $srDir -Filter *.jpg).Count
            $srEsrExit = 0
            if ($esrProc) { $srEsrExit = $esrProc.ExitCode }
            $srDedupCopied = 0; $srDedupFailed = 0
            if ($srDedup) {
                try {
                    $srFin = Complete-ChairSrDedup -Manifest $srDedup.manifest
                    if ($srFin) {
                        $srDedupCopied = [int]$srFin.copied; $srDedupFailed = [int]$srFin.failed
                        Say ("  [superres] 重复帧复用完成：补齐复制 {0} 帧，失败 {1}，输出 {2}/{3} 帧" -f $srFin.copied, $srFin.failed, $srFin.present, $srFin.total)
                        $state | Add-Member -NotePropertyName srDedupTotal -NotePropertyValue ([int]$srFin.total) -Force
                        $state | Add-Member -NotePropertyName srDedupUnique -NotePropertyValue ([int]$srFin.unique) -Force
                        $state | Add-Member -NotePropertyName srDedupSkipped -NotePropertyValue ([int]$srFin.duplicate) -Force
                    }
                } catch { Say ("  [superres] 重复帧复用补齐失败：" + $_.Exception.Message); $srDedupFailed++ }
                $stageClean = Join-Path $dir 'w\sr_unique_in'
                if (Test-Path -LiteralPath $stageClean) { Remove-Item -LiteralPath $stageClean -Recurse -Force -ErrorAction SilentlyContinue }
                $state.lastUpdate = (Now)
                Save-State $statePath $state
            }
            $srFrameCount = @(Get-ChildItem -LiteralPath $srDir -Filter *.jpg).Count
            Say ("  [superres] 完成 {0}/{1} 帧 {2:N0}s exit={3}" -f $srFrameCount, $interpCount, $sw.Elapsed.TotalSeconds, $srEsrExit)
            $secSr = $sw.Elapsed.TotalSeconds
            if ($srFrameCount -lt $interpCount) {
                Say ("  [superres] 超分失败：只产出 {0}/{1} 帧，判为失败（中间帧保留，可直接重跑）" -f $srFrameCount, $interpCount)
                if ($pipeProc -and -not $pipeProc.HasExited) { Stop-Process -Id $pipeProc.Id -Force -ErrorAction SilentlyContinue }
                $state.stage = 'superres'
                $state.lastUpdate = (Now)
                Save-State $statePath $state
                $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='superres'; Note=("frames {0}/{1}" -f $srFrameCount, $interpCount) }
                continue
            }
            $state.stage = 'encode'
            Save-State $statePath $state
            # ---- 等分段编码收尾并校验；成片达标就跳过串行编码 ----
            if ($pipeProc) {
                Say "  [pipe] 等待分段编码收尾..."
                $pipeProc.WaitForExit()
                try { $pipeProc.Refresh() } catch { }
                $pipeLog = Join-Path $dir 'pipe.log'
                if (Test-Path -LiteralPath $pipeLog) { Get-Content -LiteralPath $pipeLog -Tail 3 | ForEach-Object { Say ("  " + $_) } }
                if (Test-Path -LiteralPath $finalOut) {
                    $pf = & $FFPROBE -v error -count_frames -select_streams v:0 -show_entries stream=nb_read_frames -of csv=p=0 $finalOut 2>$null
                    $pfN = 0 + ("$pf".Trim())
                    if ($pfN -ge $targetFrames) {
                        Say ("  [pipe] 重叠编码完成 {0} 帧，跳过串行编码" -f $pfN)
                        $pipeDone = $true
                    } else {
                        Say ("  [pipe] 重叠编码只有 {0}/{1} 帧，回退串行编码" -f $pfN, $targetFrames)
                        Remove-Item -LiteralPath $finalOut -Force -EA SilentlyContinue
                    }
                }
                Remove-Item -LiteralPath (Join-Path $env:TEMP ("chair_pipe_{0}.json" -f $PID)) -Force -EA SilentlyContinue
            }
        } else {
            Say "  [superres] 已完成 $srFrameCount 帧，跳过"
        }
        $videoSource = $srDir
    }

    $targetFrames = [int]$state.targetFrames
    # 成片若存在但读不出流（上次编码被中断留下的残片），先删掉重编
    if (Test-Path -LiteralPath $finalOut) {
        $chk = & $FFPROBE -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 $finalOut 2>$null
        if (-not $chk) {
            Say "  [encode] 已存在成片但读不出视频流（上次中断的残片），删除重编"
            Remove-Item -LiteralPath $finalOut -Force -EA SilentlyContinue
        }
    }
    # 已有成片帧数不足（上次编码中途失败留下的残片）则删除重编
    if (Test-Path -LiteralPath $finalOut) {
        $exFrames = & $FFPROBE -v error -select_streams v:0 -show_entries stream=nb_frames -of csv=p=0 $finalOut 2>$null | Select-Object -First 1
        if ($exFrames -and [int]$exFrames -lt ($targetFrames - 2)) {
            Say ("  [encode] 已有成片只有 {0}/{1} 帧（上次残片），删除重编" -f [int]$exFrames, $targetFrames)
            Remove-Item -LiteralPath $finalOut -Force -EA SilentlyContinue
        }
    }
    # 编码前确认中间帧数量够，否则回到拼接阶段重来，避免编出缺帧的成片
    $encFps = if ($NoInterp) { $srcFps.ToString('0.######',[System.Globalization.CultureInfo]::InvariantCulture) } else { [string]$TargetFps }
    if (-not (Test-Path -LiteralPath $finalOut)) {
        $frameFiles = @(Get-ChildItem -LiteralPath $videoSource -Filter *.jpg -EA SilentlyContinue)
        $haveFrames = $frameFiles.Count
        $badEnc = 0
        $isInterpSource = $false
        try { $isInterpSource = ([IO.Path]::GetFullPath($videoSource).TrimEnd('\') -eq [IO.Path]::GetFullPath($outDir).TrimEnd('\')) } catch { }
        foreach ($ef in $frameFiles) {
            if (-not (Test-JpegFile $ef.FullName)) {
                $badEnc++
                if ($isInterpSource) { Remove-Item -LiteralPath $ef.FullName -Force -ErrorAction SilentlyContinue }
            }
        }
        if ($haveFrames -lt $targetFrames -or $badEnc -gt 0) {
            Say ("  [encode] 中间帧 {0}/{1}，损坏/空帧 {2}，无法安全编码，回到补帧阶段（坏帧将从分块重算）" -f $haveFrames, $targetFrames, $badEnc)
            $state.stage = 'interpolate'
            Save-State $statePath $state
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='encode'; Note=("frames {0}/{1} bad {2}" -f $haveFrames, $targetFrames, $badEnc) }
            $fileFail = $true
        }
    }
    if ($fileFail) { continue }
    # ---- stage: encode ----
    $needEncode = -not (Test-Path -LiteralPath $finalOut)
    if (-not $needEncode) {
        $newest = Get-ChildItem -LiteralPath $videoSource -Filter *.jpg -ErrorAction SilentlyContinue |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($newest -and ($newest.LastWriteTime -gt (Get-Item -LiteralPath $finalOut).LastWriteTime)) {
            $needEncode = $true
            Say "  [encode] 帧比成片新（前序阶段改过画面），重新编码"
        }
    }
    if ($needEncode) {
        # 探测源色彩标记：JPEG 中间帧无标记，ffmpeg 会按 JPEG 默认标成 bt470bg，播放器按错误矩阵解码会偏色
        $colorArgs = @()
        $cprobe = & $FFPROBE -v error -select_streams v:0 -show_entries "stream=color_space,color_primaries,color_transfer" -of default=nw=1 $file.FullName 2>$null
        $cmap = @{}
        foreach ($cl in $cprobe) { $kv = "$cl" -split "=",2; if ($kv.Count -eq 2) { $cmap[$kv[0].Trim()] = $kv[1].Trim() } }
        if ($cmap["color_space"] -and $cmap["color_space"] -ne "unknown") { $colorArgs += @("-colorspace", $cmap["color_space"]) }
        if ($cmap["color_primaries"] -and $cmap["color_primaries"] -ne "unknown") { $colorArgs += @("-color_primaries", $cmap["color_primaries"]) }
        if ($cmap["color_transfer"] -and $cmap["color_transfer"] -ne "unknown") { $colorArgs += @("-color_trc", $cmap["color_transfer"]) }
        $colorArgs += @("-color_range","tv")
        $cs = if ($cmap["color_space"]) { $cmap["color_space"] } else { "bt709" }
        $cp = if ($cmap["color_primaries"]) { $cmap["color_primaries"] } else { "bt709" }
        $ct = if ($cmap["color_transfer"]) { $cmap["color_transfer"] } else { "bt709" }
        # HDR 源已在上游做色调映射，成片即 SDR：强制 bt709，否则播放器按 PQ 解码会二次发灰
        $srcHdrOut = ($cmap["color_transfer"] -in @("smpte2084","arib-std-b67"))
        if ($srcHdrOut) {
            $colorArgs = @("-colorspace","bt709","-color_primaries","bt709","-color_trc","bt709","-color_range","tv")
            $cs = "bt709"; $cp = "bt709"; $ct = "bt709"
            Say "  [encode] 源为 HDR，成片按 SDR 标记（bt709）"
        }
        # JPEG 输入无色彩标记，单靠 -color_* 选项写不进 VUI；必须用 setparams 直接改写帧标签
        $vfColor = "scale=in_range=full:out_range=limited,format=yuv420p,lutyuv=y='if(lt(val\,20)\,16\,val)'"
        if ($TemporalDenoise -gt 0) { $vfColor = $vfColor + ",hqdn3d=0:0:${TemporalDenoise}:${TemporalDenoise}" }
        # ---- 可选滤镜（顺序：降噪 -> 调色 -> VHS -> CRT）----
        $fxList = @()
        switch ($Denoise) {
            'light'  { $fxList += 'hqdn3d=1.5:1.5:3:3' }
            'medium' { $fxList += 'hqdn3d=3:3:6:6' }
            'heavy'  { $fxList += 'hqdn3d=6:6:12:12'; $fxList += 'deblock=filter=weak:block=8' }
        }
        switch ($Color) {
            's-curve'   { $fxList += "curves=all='0/0 0.15/0.162 0.25/0.24 0.5/0.52 0.75/0.82 1/1'"; $fxList += 'eq=saturation=1.05:contrast=1.04' }
            'warm-cool' { $fxList += 'colorbalance=rs=0.06:gs=0.01:bs=-0.08:rm=0.04:gm=-0.01:bm=-0.05'; $fxList += 'eq=contrast=1.10:saturation=1.12' }
            'soft'      { $fxList += 'eq=contrast=1.05:brightness=0.0:saturation=1.06:gamma=0.985,colorbalance=rm=0.015:bm=-0.015:rs=0.01:bs=-0.01' }
        }
        switch ($Vhs) {
            'heavy' { $fxList += 'noise=alls=40:allf=t+u'; $fxList += 'chromashift=cbh=5:crh=-5'; $fxList += 'gblur=sigma=1.2'; $fxList += 'eq=contrast=0.92:saturation=0.72:brightness=0.03' }
        }
        switch ($Crt) {
            'heavy' { $fxList += 'lenscorrection=k1=-0.13:k2=0.04'; $fxList += 'drawgrid=w=iw:h=2:t=1:c=black@0.22'; $fxList += 'vignette=PI/3.5'; $fxList += 'rgbashift=rh=2:bh=-2'; $fxList += 'gblur=sigma=0.8'; $fxList += 'eq=contrast=1.06:saturation=1.05:brightness=-0.02' }
        }
        if ($fxList.Count -gt 0) {
            $vfColor = $vfColor + ',' + ($fxList -join ',')
            Say ("  [encode] 滤镜: " + $Color + ' / CRT=' + $Crt + ' / VHS=' + $Vhs + ' / 降噪=' + $Denoise)
        }
        if ($MotionBlur) { $vfColor = $vfColor + ",tmix=frames=2:weights='1 1'" }
        if ($Cas -gt 0) { $vfColor = $vfColor + (",cas=strength=" + $Cas.ToString([System.Globalization.CultureInfo]::InvariantCulture)) }
        if ($Dither -gt 0) { $vfColor = $vfColor + (",noise=alls=" + $Dither + ":allf=t+u") }
        $vfColor = $vfColor + ",setsar=" + $srcSar + ",setparams=color_primaries=${cp}:color_trc=${ct}:colorspace=${cs}:range=tv"
        if ($videoStartOffset -gt 0) {
            # 用 1/90000 的细时基再偏移，避免在图像序列 1/60 时基下截断（如 0.066s 被截成 0.050s）
            $offTicks = [long][math]::Round($videoStartOffset * 90000.0)
            $vfColor = $vfColor + (",settb=1/90000,setpts=PTS+" + $offTicks.ToString([System.Globalization.CultureInfo]::InvariantCulture))
        }
        Say ("  [encode] 色彩标记: " + ($colorArgs -join ' '))
        $progFile = Join-Path $outDir '.encode_progress.txt'
        if (Test-Path -LiteralPath $progFile) { Remove-Item $progFile -Force -EA SilentlyContinue }
        Say ("  [encode] 编码 {0} fps..." -f $encFps)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $patDir = $videoSource.Replace('%','%%')
        $imgIn = if ($NoInterp) { Join-Path $patDir 'f%06d.jpg' } else { Join-Path $patDir '%08d.jpg' }
        # ---- 音频处理（压峰值 / 响度标准化）----
    $audioArgs = @('-c:a','copy')
    $audioPathUsed = $audioPath
    if ($AudioMode -ne 'copy' -and (Test-Path -LiteralPath $audioPath)) {
        $aDst = Join-Path $dir 'w\audio_proc.m4a'
        $aOk = $false
        if ($AudioMode -eq 'limit') {
            # 纯线性增益：把真峰整体压到 -4.0 dBFS（AAC 编码后过冲到约 -2.8，安全），动态零损失
            $vd = & $FFMPEG -hide_banner -nostats -i $audioPath -af "ebur128=peak=true" -f null - 2>&1
            $pk = $null
            foreach ($ln in $vd) {
                if ("$ln" -match 'Peak:\s+(-?[\d.]+) dBFS') { $pk = [double]$matches[1] }
            }
            if ($null -eq $pk) { $pk = 0.0 }
            $targetPk = -4.0
            $gain = $targetPk - $pk
            Say ("  [encode] 源真峰 {0:N2} dBFS → 整体增益 {1:N2} dB（目标 {2:N1}，AAC 后约 -2.8，动态不变）" -f $pk, $gain, $targetPk)
            $afArg = "volume=" + $gain + "dB"
        } else {
            Say "  [encode] 音频目标 -14 LUFS / TP -1.5 / LRA 11（投稿标准）"
            $afArg = "loudnorm=I=-14:TP=-4.0:LRA=11:linear=true"
        }
        & $FFMPEG -y -v error -i $audioPath -af $afArg -c:a aac -b:a 256k $aDst 2>&1 | Out-Null
        if ((Test-Path -LiteralPath $aDst) -and ((Get-Item -LiteralPath $aDst).Length -gt 1024)) {
            $audioPathUsed = $aDst
            $audioArgs = @('-c:a','aac','-b:a','256k')
            Say "  [encode] 音频处理完成（AAC 256k）"
        } else {
            Say "  [encode] 警告: 音频处理失败，回退原样复制"
        }
    } elseif ($AudioMode -eq 'copy') {
        Say "  [encode] 音频: 原样复制"
    }

    $hasAudio = (Test-Path -LiteralPath $audioPath) -and ((Get-Item -LiteralPath $audioPath).Length -gt 0)
        # 目标时长 = 目标帧数 / 输出帧率；音轨比画面长时在封装处按目标时长截断，避免尾部画面定格只剩音频
        $targetDurSec = 0.0
        if ($NoInterp) { if ($srcFps -gt 0) { $targetDurSec = [double]$state.targetFrames / [double]$srcFps } }
        elseif ($TargetFps -gt 0) { $targetDurSec = [double]$state.targetFrames / [double]$TargetFps }
        $trimArg = @()
        if ($hasAudio -and $targetDurSec -gt 0) {
            $trimStr = ($targetDurSec + $videoStartOffset + 0.0005).ToString('0.######',[System.Globalization.CultureInfo]::InvariantCulture)
            $trimArg = @('-t', $trimStr)
        }
        # 编码档位：preview=NVEnc HEVC p7 cq20（快，约 8 分钟/片）；archive=AV1 NVEnc p7 cq34（快且体积小 23%，画质略优）
        if ($EncMode -eq 'preview') {
            $Encoder = 'nvenc'; $NvencPreset = 'p7'; $NvencCq = 20
        } elseif ($EncMode -eq 'archive') {
            $Encoder = 'av1'; $NvencPreset = 'p5'; $NvencCq = 34
        }
        # 编码器参数
        if ($Encoder -eq 'av1') {
            $encArgs = @('-c:v','av1_nvenc','-preset',$NvencPreset,'-rc','vbr','-cq',"$NvencCq",'-b:v','0','-tag:v','av01')
            Say ("  [encode] 编码器: AV1 NVEnc  preset={0}  cq={1}" -f $NvencPreset, $NvencCq)
        } elseif ($Encoder -eq 'nvenc') {
            $encArgs = @('-c:v','hevc_nvenc','-preset',$NvencPreset,'-rc','vbr','-cq',"$NvencCq",'-b:v','0',
                         '-spatial_aq','1','-temporal_aq','1','-rc-lookahead','8','-tag:v','hvc1')
            Say ("  [encode] 编码器: NVEnc HEVC  preset={0}  cq={1}" -f $NvencPreset, $NvencCq)
        } else {
            if ($TwoPass) {
                # 两遍编码：第 1 遍只做分析，第 2 遍复用分析结果（同画质约省 10~15% 体积）
                $statsRaw = Join-Path $dir 'w\x265_2pass.log'
                # x265 的 x265-params 以冒号分隔，路径里的 ":" 和 "\" 必须转义，否则会报 Invalid argument
                $statsFile = $statsRaw.Replace('\', '\\').Replace(':', '\:')
                $encArgs = @('-c:v','libx265','-crf',"$Crf",'-preset',$Preset,'-tag:v','hvc1','-x265-params',("pass=1:stats=" + $statsFile))
                Say ("  [encode] 编码器: x265  preset={0}  crf={1}  两遍(第1遍分析)" -f $Preset, $Crf)
            } else {
                $encArgs = @('-c:v','libx265','-crf',"$Crf",'-preset',$Preset,'-tag:v','hvc1')
                Say ("  [encode] 编码器: x265  preset={0}  crf={1}" -f $Preset, $Crf)
            }
        }
        if ($TwoPass -and $Encoder -eq 'x265') {
            Say "  [encode] 两遍编码第 1 遍（只分析，不落盘）..."
            $pass1 = @('-y','-v','error','-nostats','-framerate',"$encFps",'-start_number','1','-i',$imgIn,
                        '-vf',$vfColor,'-pix_fmt','yuv420p') + $encArgs + @('-f','null','NUL')
            $r1 = Invoke-Native -Exe $FFMPEG -ArgList $pass1 -Label 'encode-pass1'
            Say ("  [encode] 第 1 遍 exit={0}" -f $r1.Code)
            if ($r1.Code -eq 0) {
                $encArgs = @('-c:v','libx265','-crf',"$Crf",'-preset',$Preset,'-tag:v','hvc1','-x265-params',("pass=2:stats=" + $statsFile))
                Say "  [encode] 两遍编码第 2 遍（正式输出）..."
            } else {
                Say "  [encode] 第 1 遍失败，回退单遍"
                $encArgs = @('-c:v','libx265','-crf',"$Crf",'-preset',$Preset,'-tag:v','hvc1')
            }
        }
        if ($hasAudio -and -not $AudioSeparate) {
              $aCodec = (& $FFPROBE -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 $audioPathUsed 2>$null | Select-Object -First 1)
              if ($aCodec) { $aCodec = "$aCodec".Trim().ToLower() }
              if ($aCodec -and $aCodec -notmatch '^(aac|mp3|ac3|eac3)$') {
                  Say ("  [encode] 源音频为 {0}，mp4 不支持该编码，转为 AAC 256k" -f $aCodec)
                  $audioArgs = @('-c:a','aac','-b:a','256k')
              }
            $eargs = @('-y','-v','error','-progress',$progFile,'-nostats','-filter_threads','2','-framerate',"$encFps",'-start_number','1','-i',$imgIn,'-i',$audioPathUsed,
                       '-map','0:v:0','-map','1:a:0') + $encArgs + @('-vf',$vfColor,'-pix_fmt','yuv420p') + $colorArgs + @(
                       ) + $trimArg + $audioArgs + @('-movflags','+faststart',$finalOut)
        } else {
            Say "  [encode] 源无音轨，仅编码画面"
            $eargs = @('-y','-v','error','-progress',$progFile,'-nostats','-filter_threads','2','-framerate',"$encFps",'-start_number','1','-i',$imgIn) + $encArgs + @('-vf',$vfColor,'-pix_fmt','yuv420p') + $colorArgs + @(
                       '-movflags','+faststart',$finalOut)
        }
        $r = Invoke-Native -Exe $FFMPEG -ArgList $eargs -Label 'encode'
        $sw.Stop()
        Say ("  [encode] {0:N0}s exit={1}" -f $sw.Elapsed.TotalSeconds, $r.Code)
        $secEncode = $sw.Elapsed.TotalSeconds
        if ($r.Code -ne 0) {
            $r.Output | Select-Object -Last 6 | ForEach-Object { Say ("    " + $_) }
            Say ("  [encode] 编码失败 exit={0}：中间帧保留，成片残片已删除，可续跑重编" -f $r.Code)
            if (Test-Path -LiteralPath $finalOut) { Remove-Item -LiteralPath $finalOut -Force -EA SilentlyContinue }
            $state.stage = 'encode'
            $state.lastUpdate = (Now)
            Save-State $statePath $state
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='encode'; Note=("exit=" + $r.Code); Output=$finalOut }
            continue
        }
    } else {
        Say "  [encode] 已存在，跳过"
    }

    if ($AudioSeparate -and $hasAudio -and $audioPathUsed -and (Test-Path -LiteralPath $finalOut)) {
        $muxTmp = Join-Path $dir 'w\mux_tmp.mp4'
        Say "  [encode] 视频已编码，二次封装音频（AAC 256k）..."
        $muxArgs = @('-y','-v','error','-i',$finalOut,'-i',$audioPathUsed,'-map','0:v:0','-map','1:a:0','-c:v','copy','-c:a','aac','-b:a','256k') + $trimArg + @('-movflags','+faststart',$muxTmp)
        & $FFMPEG @muxArgs 2>&1 | Out-Null
        if ((Test-Path -LiteralPath $muxTmp) -and ((Get-Item -LiteralPath $muxTmp).Length -gt 1024)) {
            Move-Item -LiteralPath $muxTmp -Destination $finalOut -Force
            Say "  [encode] 音频已二次封装（AAC 256k）"
        } else { Say "  [encode] 警告: 二次封装失败，成片无音轨" }
    }

    # ---- 多音轨：主音轨沿用已处理 AAC；源中其余音轨以 AAC 320k 保留为额外轨道（默认仅第一轨为默认轨） ----
    $extraAudioIndices = @()
    $extraAudioPreserved = $false
    $audioTrackSummary = @()
    if ($srcHasAudio) {
        $priStream = $aStreams[$srcAudioSel]
        $priLang = ''; $priTitle = ''
        try { if ($priStream.tags -and $priStream.tags.language) { $priLang = [string]$priStream.tags.language } } catch { }
        try { if ($priStream.tags -and $priStream.tags.title) { $priTitle = [string]$priStream.tags.title } } catch { }
        $audioTrackSummary += [pscustomobject]@{ index=0; role='primary'; sourceStreamId=[int]$srcAudioSel; codec='aac'; bitrate='256k'; channels=([int]$priStream.channels); language=$priLang; title=$priTitle }
    }
    if (-not $NoExtraAudio -and $srcAudioCount -gt 1) {
        for ($ai = 0; $ai -lt $srcAudioCount; $ai++) { if ($ai -ne $srcAudioSel) { $extraAudioIndices += $ai } }
    }
    if ($extraAudioIndices.Count -gt 0 -and $hasAudio -and (Test-Path -LiteralPath $finalOut)) {
        $tracksTmp = Join-Path $dir 'w\mux_audio_tracks.mp4'
        $tArgs = @('-y','-v','error','-i',$finalOut,'-i',$file.FullName,'-map','0:v:0','-map','0:a:0')
        $pri = $audioTrackSummary[0]
        if ($pri.language) { $tArgs += @('-metadata:s:a:0',('language=' + $pri.language)) }
        if ($pri.title) { $tArgs += @('-metadata:s:a:0',('title=' + $pri.title)) }
        $tArgs += @('-disposition:a:0','default','-c:v','copy','-c:a:0','copy')
        $outA = 1
        foreach ($ai in $extraAudioIndices) {
            $xs = $aStreams[$ai]
            $xch = 2; try { $xch = [int]$xs.channels } catch { }
            $xbr = if ($xch -gt 2) { '384k' } else { '320k' }
            $tArgs += @('-map',('1:a:' + $ai),('-c:a:' + $outA),'aac',('-b:a:' + $outA),$xbr,('-ar:a:' + $outA),'48000',('-disposition:a:' + $outA),'0')
            $xlang = ''; $xtitle = ''
            try { if ($xs.tags -and $xs.tags.language) { $xlang = [string]$xs.tags.language } } catch { }
            try { if ($xs.tags -and $xs.tags.title) { $xtitle = [string]$xs.tags.title } } catch { }
            if ($xlang) { $tArgs += @(('-metadata:s:a:' + $outA),('language=' + $xlang)) }
            if ($xtitle) { $tArgs += @(('-metadata:s:a:' + $outA),('title=' + $xtitle)) }
            $audioTrackSummary += [pscustomobject]@{ index=$outA; role='extra'; sourceStreamId=[int]$ai; codec='aac'; bitrate=$xbr; channels=$xch; language=$xlang; title=$xtitle }
            $outA++
        }
        $tArgs += $trimArg + @('-movflags','+faststart',$tracksTmp)
        & $FFMPEG @tArgs 2>$null | Out-Null
        $tChk = $null
        try { $tChk = & $FFPROBE -v error -select_streams a -show_entries stream=index -of json $tracksTmp 2>$null | ConvertFrom-Json } catch { }
        $tCnt = 0; if ($tChk -and $tChk.streams) { $tCnt = @($tChk.streams).Count }
        if ((Test-Path -LiteralPath $tracksTmp) -and ((Get-Item -LiteralPath $tracksTmp).Length -gt 1024) -and $tCnt -ge (1 + $extraAudioIndices.Count)) {
            Move-Item -LiteralPath $tracksTmp -Destination $finalOut -Force
            $extraAudioPreserved = $true
            Say ("  [audio] 多音轨封装：主轨 AAC + 额外保留 {0} 轨（AAC 320k/384k，非默认轨）" -f $extraAudioIndices.Count)
        } else {
            Remove-Item -LiteralPath $tracksTmp -Force -ErrorAction SilentlyContinue
            Say '  [audio] 警告: 额外音轨封装失败，保留单主音轨成片'
        }
    }

    # ---- stage: verify ----
    $vf = 0; $vr = '?'; $vrAvg = ''; $vd = 0.0; $ad = 0.0; $black = 0; $formatDur = 0.0; $vSarOut = ''; $outW = 0; $outH = 0; $outCodec = ''
    if (Test-Path -LiteralPath $finalOut) {
        $vj = & $FFPROBE -v error -select_streams v:0 -show_entries stream=codec_name,width,height,nb_frames,r_frame_rate,avg_frame_rate,duration,sample_aspect_ratio -show_entries format=duration -of json $finalOut 2>$null | ConvertFrom-Json
        if ($vj -and $vj.streams -and $vj.streams.Count -gt 0) {
            $vf = [int]$vj.streams[0].nb_frames
            $outW = [int]$vj.streams[0].width; $outH = [int]$vj.streams[0].height; $outCodec = [string]$vj.streams[0].codec_name
            $vr = [string]$vj.streams[0].r_frame_rate
            $vrAvg = [string]$vj.streams[0].avg_frame_rate
            if ($vj.streams[0].duration -and [double]$vj.streams[0].duration -gt 0) { $vd = [double]$vj.streams[0].duration }
            if ($vj.format.duration) { $formatDur = [double]$vj.format.duration }
            if ($vd -le 0 -and $formatDur -gt 0) { $vd = $formatDur }
            $vSarOut = [string]$vj.streams[0].sample_aspect_ratio
            # 包数交叉验证（不解码，秒级完成）
            $pk = & $FFPROBE -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of csv=p=0 $finalOut 2>$null
            if ($pk -and [int]$pk -gt 0 -and [int]$pk -ne $vf) {
                Say ("  [verify] 警告: nb_frames={0} 与 nb_read_packets={1} 不一致" -f $vf, [int]$pk)
            }
        }
        $aj = & $FFPROBE -v error -select_streams a:0 -show_entries stream=duration:format=duration -of json $finalOut 2>$null | ConvertFrom-Json
        if ($aj -and $aj.streams -and $aj.streams.Count -gt 0) {
            if ($aj.streams[0].duration -and [double]$aj.streams[0].duration -gt 0) { $ad = [double]$aj.streams[0].duration }
            elseif ($aj.format.duration) { $ad = [double]$aj.format.duration }
        }
        # 黑帧抽样：头/中/尾 各 5 秒（整片解码 4K 太慢）
        $bdTotal = 0
        $durSec = if ($vd -gt 0) { $vd } else { 60 }
        foreach ($bss in @(0, [math]::Round($durSec / 2, 1), [math]::Round($durSec - 5.5, 1))) {
            if ($bss -lt 0) { continue }
            $bdOut = & $FFMPEG -v info -ss $bss -t 5 -i $finalOut -vf "blackdetect=d=0.008:pix_th=0.10" -an -f null - 2>&1 | Select-String "black_start"
            if ($bdOut) { $bdTotal += @($bdOut).Count }
        }
        $black = $bdTotal
    }
    Say ("  [verify] {0} 帧 @ {1}, 视频 {2:N3}s, 音频 {3:N3}s, 黑帧段 {4}" -f $vf, $vr, $vd, $ad, $black)
    if ($vf -le 0) {
        Say "  [verify] 成片 0 帧，判为失败（编码阶段没有拿到帧）"
        $state.stage = 'encode'
        Save-State $statePath $state
        $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='verify'; Note='0 frames'; Frames=0; Fps='?'; VideoDur=0; AudioDur=0; BlackSeg=0; Output=$finalOut }
        continue
    }
    # 成片视频帧数必须等于目标帧数（允许 ±2 帧）；不能用成片音频长度反推预期，否则编码中途失败留下的残片会被误判通过
    $expOut = [int]$state.targetFrames
    if ($expOut -gt 0 -and [math]::Abs($vf - $expOut) -gt 2) {
        Say ("  [verify] 成片帧数 {0} 与预期 {1} 相差超过 2 帧，判为失败（中间帧保留，残片已删除，可重跑）" -f $vf, $expOut)
        if (Test-Path -LiteralPath $finalOut) { Remove-Item -LiteralPath $finalOut -Force -EA SilentlyContinue }
        $state.stage = 'encode'
        $state.lastUpdate = (Now)
        Save-State $statePath $state
        $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='verify'; Note=("frames {0}/{1}" -f $vf, $expOut); Frames=$vf; Fps=$vr; VideoDur=[math]::Round($vd,3); AudioDur=[math]::Round($ad,3); BlackSeg=$black; Output=$finalOut }
        continue
    }
    $outFpsExp = if ($NoInterp) { [double]$srcFps } else { [double]$TargetFps }
    $vrRate = 0.0
    if ([string]$vr -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0) { $vrRate = [double]$Matches[1] / [double]$Matches[2] }
    $vrAvgRate = 0.0
    if ([string]$vrAvg -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0) { $vrAvgRate = [double]$Matches[1] / [double]$Matches[2] }
    $verr = ''
    if ($vrRate -gt 0 -and $outFpsExp -gt 0 -and [math]::Abs($vrRate - $outFpsExp) -gt 0.05) {
        $verr = ("fps {0:N3}/{1:N3} != {2:N3}" -f $vrRate, $vrAvgRate, $outFpsExp)
    }
    $expDur = 0.0
    if ($expOut -gt 0 -and $outFpsExp -gt 0) { $expDur = [double]$expOut / [double]$outFpsExp }
    if (-not $verr -and $expDur -gt 0 -and $vd -gt 0) {
        $durTol = [math]::Max(0.12, 3.0 / [math]::Max(1.0, $outFpsExp))
        if ([math]::Abs($vd - $expDur) -gt $durTol) { $verr = ("duration {0:N3}s != {1:N3}s" -f $vd, $expDur) }
    }
    if (-not $verr -and $srcHasAudio) {
        if ($ad -le 0) { $verr = 'audio missing' }
        elseif ($ad -gt ($vd + 0.15)) { $verr = ("audio {0:N3}s > video {1:N3}s" -f $ad, $vd) }
    }
    if (-not $verr -and $srcSar -ne '1/1') {
        $okSar = $false
        if ($vSarOut -match '^(\d+):(\d+)$' -and [int]$Matches[2] -gt 0) {
            $sp = $srcSar -split '/'
            $sarExpVal = [double]$sp[0] / [double]$sp[1]
            $sarGotVal = [double]$Matches[1] / [double]$Matches[2]
            if ([math]::Abs($sarGotVal - $sarExpVal) -le 0.01) { $okSar = $true }
        }
        if (-not $okSar) { $verr = ("sar {0} != {1}" -f $vSarOut, $srcSar) }
    }
    if ($verr) {
        Say ("  [verify] 校验失败：{0}（中间帧保留，残片已删除，可重跑）" -f $verr)
        if (Test-Path -LiteralPath $finalOut) { Remove-Item -LiteralPath $finalOut -Force -EA SilentlyContinue }
        $state.stage = 'encode'
        $state.lastUpdate = (Now)
        Save-State $statePath $state
        $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='verify'; Note=$verr; Frames=$vf; Fps=$vr; VideoDur=[math]::Round($vd,3); AudioDur=[math]::Round($ad,3); BlackSeg=$black; Output=$finalOut }
        continue
    }
    # ---- 成片双检门禁（源素材基线 vs 成片，仅硬失败阻断；-NoDeliveryQc 可关闭） ----
    $qcVerdict = ''; $qcFlags = 0; $qcHot = 0; $qcReportPath = ''
    if (-not $NoDeliveryQc) {
        try {
            $qcScript = Join-Path $PSScriptRoot 'chair_delivery_qc.py'
            $qcPy = Join-Path $ChairRoot 'tools\asr\venv\Scripts\python.exe'
            if (-not (Test-Path -LiteralPath $qcPy)) { $qcPy = 'python' }
            if (Test-Path -LiteralPath $qcScript) {
                $qcDir = Join-Path $dir 'quality_gate'
                $qcArgs = @($qcScript,'--source',$file.FullName,'--final',$finalOut,'--out-dir',$qcDir,'--ffmpeg',$FFMPEG,'--ffprobe',$FFPROBE,'--samples','12','--json')
                $oldEnc = [Console]::OutputEncoding
                $oldEap = $ErrorActionPreference
                $qcText = ''; $qcCode = 1
                try {
                    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
                    $ErrorActionPreference = 'Continue'
                    $qcText = & $qcPy @qcArgs 2>$null | Out-String
                    $qcCode = $LASTEXITCODE
                } finally {
                    try { [Console]::OutputEncoding = $oldEnc } catch { }
                    $ErrorActionPreference = $oldEap
                }
                $qcObj = $null
                if ($qcCode -eq 0 -and $qcText) { try { $qcObj = $qcText | ConvertFrom-Json } catch { $qcObj = $null } }
                if ($qcObj -and [string]$qcObj.schema -eq 'chair.delivery_qc.v1') {
                    $qcVerdict = [string]$qcObj.verdict; $qcFlags = @($qcObj.flags).Count; $qcHot = @($qcObj.hot_samples).Count; $qcReportPath = [string]$qcObj.report
                    Say ("  [delivery-qc] {0}: flags={1}, hot={2}, report={3}" -f $qcVerdict, $qcFlags, $qcHot, $qcReportPath)
                    if ($qcVerdict -eq 'FAIL') {
                        foreach ($hf in @($qcObj.hard_failures)) { Say ("  [delivery-qc] FAIL " + [string]$hf.code + ': ' + [string]$hf.message) }
                        if (Test-Path -LiteralPath $finalOut) { Remove-Item -LiteralPath $finalOut -Force -EA SilentlyContinue }
                        $state.stage = 'encode'; $state.lastUpdate = (Now); Save-State $statePath $state
                        $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='qc'; Note=('delivery_qc FAIL flags=' + $qcFlags); Frames=$vf; Fps=$vr; VideoDur=[math]::Round($vd,3); AudioDur=[math]::Round($ad,3); BlackSeg=$black; Output=$finalOut; WorkDir=$dir }
                        continue
                    }
                } else { $qcVerdict = 'ERROR'; Say '  [delivery-qc] 双检执行失败或输出无法解析（不阻断交付，报告见工作目录）' }
            }
        } catch { $qcVerdict = 'ERROR'; Say ('  [delivery-qc] 异常（不阻断）: ' + $_.Exception.Message) }
    }

    # ---- 自动封面 / 软字幕导出（失败不影响成片；先在工作目录完成，再统一交付） ----
    try {
        $coverScript = Join-Path $PSScriptRoot 'chair_cover.ps1'
        if (Test-Path -LiteralPath $coverScript) {
            $coverOut = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $coverScript -Video $finalOut -OutDir (Split-Path -Parent $finalOut) -Base ([IO.Path]::GetFileNameWithoutExtension($finalOut)) 2>$null
            if ($coverOut) { Say ('  [cover] ' + ($coverOut -join ' ')) }
        }
    } catch { Say ('  [cover] 生成失败: ' + $_.Exception.Message) }
    # ---- 封面生成后自动内嵌为 attached_pic（失败保留 sidecar，不影响成片） ----
    try {
        $coverPath = Join-Path (Split-Path -Parent $finalOut) ([IO.Path]::GetFileNameWithoutExtension($finalOut) + '_cover.jpg')
        $attachScript = Join-Path $PSScriptRoot 'chair_attach_cover.ps1'
        if ((Test-Path -LiteralPath $coverPath) -and (Test-Path -LiteralPath $attachScript) -and ([IO.Path]::GetExtension($finalOut).ToLower() -eq '.mp4')) {
            $embedTmp = $finalOut + '.embedtmp.mp4'
            $attOut = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $attachScript -Video $finalOut -Cover $coverPath -Output $embedTmp -Json 2>$null
            if ((Test-Path -LiteralPath $embedTmp) -and ((Get-Item -LiteralPath $embedTmp).Length -gt 10000)) {
                Move-Item -LiteralPath $embedTmp -Destination $finalOut -Force
                Remove-Item -LiteralPath $coverPath -Force -ErrorAction SilentlyContinue
                Say ('  [cover] EMBEDDED attached_pic -> ' + (Split-Path -Parent $finalOut))
            } else {
                Remove-Item -LiteralPath $embedTmp -Force -ErrorAction SilentlyContinue
                Say ('  [cover] 内嵌失败，保留封面 sidecar: ' + $coverPath)
            }
        }
    } catch { Say ('  [cover] 内嵌失败(保留sidecar): ' + $_.Exception.Message) }
    try {
        if ($AsrSubs) {
            $subsScript = Join-Path $PSScriptRoot 'chair_subtitles_multi.ps1'
            $subsRaw = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $subsScript -Source $file.FullName -OutDir (Split-Path -Parent $finalOut) -Base ([IO.Path]::GetFileNameWithoutExtension($finalOut)) -Asr -AsrModel $AsrModel -Json 2>$null
            if ($subsRaw) { Say ('  [subs] ' + (($subsRaw -join ' ') -replace '\s+',' ').Substring(0,[math]::Min(300,(($subsRaw -join ' ') -replace '\s+',' ').Length))) }
        } else {
            $subsScript = Join-Path $PSScriptRoot 'chair_subtitles.ps1'
            if (Test-Path -LiteralPath $subsScript) {
                $subsOut = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $subsScript -Source $file.FullName -OutDir (Split-Path -Parent $finalOut) -Base ([IO.Path]::GetFileNameWithoutExtension($finalOut)) 2>$null
                if ($subsOut) { Say ('  [subs] ' + ($subsOut -join ' ')) }
            }
        }
    } catch { Say ('  [subs] 导出失败: ' + $_.Exception.Message) }
    # ---- 交付：成片 -> DeliverDir；元数据 -> MetaDir（默认 E:\Video\Complete 与 _meta） ----
    $deliverName = [IO.Path]::GetFileName($finalOut)
    $metaName = [IO.Path]::GetFileName([IO.Path]::ChangeExtension($finalOut, '.meta.json'))
    $deliverPath = $finalOut
    $metaTarget = [IO.Path]::ChangeExtension($finalOut, '.meta.json')
    if ($DeliverDir) { $deliverPath = Join-Path $DeliverDir $deliverName; $metaTarget = Join-Path $MetaDir $metaName }
    if ($DeliverDir) {
        $stageTmp = ''
        try {
            if (-not (Test-Path -LiteralPath $DeliverDir)) { New-Item -ItemType Directory -Path $DeliverDir -Force -ErrorAction Stop | Out-Null }
            if (-not (Test-Path -LiteralPath $MetaDir)) { New-Item -ItemType Directory -Path $MetaDir -Force -ErrorAction Stop | Out-Null }
            $srcLen = (Get-Item -LiteralPath $finalOut).Length
            $dDrive = (Get-Item -LiteralPath $DeliverDir).PSDrive.Name
            $dFreeGB = (Get-PSDrive $dDrive).Free / 1GB
            $needGB = $srcLen / 1GB
            if ($dFreeGB -lt ($needGB + 0.5)) { throw ('目标盘 {0} 空间不足: 剩余 {1:N1} GB，需要 {2:N1} GB' -f $dDrive, $dFreeGB, $needGB) }
            $stageTmp = $deliverPath + '.delivering.' + $PID + '.tmp'
            Copy-Item -LiteralPath $finalOut -Destination $stageTmp -Force -ErrorAction Stop
            $tmpLen = (Get-Item -LiteralPath $stageTmp).Length
            if ($tmpLen -ne $srcLen) { throw ('暂存文件大小不一致: {0} != {1}' -f $tmpLen, $srcLen) }
            Move-Item -LiteralPath $stageTmp -Destination $deliverPath -Force -ErrorAction Stop
            Remove-Item -LiteralPath $finalOut -Force -ErrorAction SilentlyContinue
            Say ('  [deliver] 成片 -> ' + $deliverPath)
            # 侧挂字幕(.srt/.vtt)保留在工作目录，不进入成品库顶层
            $state | Add-Member -NotePropertyName deliveredOutput -NotePropertyValue $deliverPath -Force
            $state | Add-Member -NotePropertyName metaOutput -NotePropertyValue $metaTarget -Force
            $state | Add-Member -NotePropertyName workOutput -NotePropertyValue $finalOut -Force
        } catch {
            $delivErr = $_.Exception.Message
            Say ('  [deliver] 交付失败: ' + $delivErr + '（成片保留在工作目录，可 -Resume 重试交付）')
            try { if ($stageTmp -and (Test-Path -LiteralPath $stageTmp)) { Remove-Item -LiteralPath $stageTmp -Force -ErrorAction SilentlyContinue } } catch { }
            $state.stage = 'encode'
            $state.lastUpdate = (Now)
            Save-State $statePath $state
            $report += [pscustomobject]@{ File=$base; Status='FAIL'; Stage='deliver'; Note=$delivErr; Output=$finalOut; WorkDir=$dir; LocalOutput=$finalOut }
            continue
        }
    } else {
        $state | Add-Member -NotePropertyName deliveredOutput -NotePropertyValue $finalOut -Force
        $state | Add-Member -NotePropertyName metaOutput -NotePropertyValue $metaTarget -Force
        $state | Add-Member -NotePropertyName workOutput -NotePropertyValue $finalOut -Force
    }
    # ---- 元数据 sidecar 写到交付目录 _meta（失败不影响成片） ----
    try {
        $outLen = (Get-Item -LiteralPath $deliverPath).Length
        $outMbps = 0.0; if ($vd -gt 0) { $outMbps = [math]::Round(($outLen * 8.0 / $vd) / 1000000.0, 2) }
        $metaObj = [ordered]@{
            schema = 'chair.meta.v1'
            generatedAt = (Now)
            pipelineVersion = $pipelineVersion
            featureKey = $featureKey
            output = $deliverPath
            outputFile = [IO.Path]::GetFileName($deliverPath)
            video = [ordered]@{ codec=$outCodec; width=$outW; height=$outH; fps=$vr; frames=$vf; duration=[math]::Round($vd,3); sizeMB=[math]::Round($outLen/1MB,2); bitrateMbps=$outMbps; sar=$vSarOut }
            audio = [ordered]@{ present=($ad -gt 0); duration=[math]::Round($ad,3); codec='AAC'; bitrate='256k'; trackCount=@($audioTrackSummary).Count; extraPreserved=$extraAudioPreserved; tracks=@($audioTrackSummary) }
            quality = [ordered]@{ blackSegments=$black; verify='passed'; holdsDetected=([int]$state.holdsDetected); holdsFixed=([int]$state.holdsFixed); srDedupTotal=([int]$state.srDedupTotal); srDedupUnique=([int]$state.srDedupUnique); srDedupSkipped=([int]$state.srDedupSkipped); holdSkipSavedOut=([int]$state.holdSkipSavedOut); deliveryQc=$qcVerdict; deliveryQcFlags=$qcFlags; deliveryQcHot=$qcHot; deliveryQcReport=$qcReportPath; sourceScan=$([string]$state.sourceScan); cadenceAudit=$(if ($NoCadenceAudit) { 'disabled' } else { 'pending' }) }
            source = [ordered]@{ path=$file.FullName; sizeMB=[math]::Round($srcSize/1MB,2); frames=$frameCount; srcFps=$srcFps; srcVideoDur=[math]::Round($srcVideoDur,3); videoStartOffsetSec=[math]::Round([double]$videoStartOffset,6) }
            params = [ordered]@{ targetFps=$TargetFps; interpMult=[math]::Round($interpMult,6); superRes=$SuperRes; denoise=$Denoise; color=$Color; vhs=$Vhs; crt=$Crt; encMode=$EncMode; temporalDenoise=$TemporalDenoise; cas=$Cas; dither=$Dither; volumeMode=$AudioMode; paramsKey=$paramsKey; chunkSize=[int]$state.chunkSize; holdFix=(-not $NoHoldFix); holdSsim=$HoldSsim; holdMaxDiff=$HoldMaxDiff; holdMaxAvgDiff=$HoldMaxAvgDiff; holdSkip=(-not $NoHoldSkip); srDedup=(-not $NoSrDedup); deliveryQc=(-not $NoDeliveryQc); cadenceAudit=(-not $NoCadenceAudit); extraAudio=(-not $NoExtraAudio) }
            timing = [ordered]@{ totalSec=[int]((Get-Date) - $tFile).TotalSeconds; interpSec=[int]$secInterp; superresSec=[int]$secSr; encodeSec=[int]$secEncode }
            tags = @('chair','video','4k120')
        }
        $metaDirParent = Split-Path -Parent $metaTarget
        if ($metaDirParent -and -not (Test-Path -LiteralPath $metaDirParent)) { New-Item -ItemType Directory -Path $metaDirParent -Force -ErrorAction Stop | Out-Null }
        $metaTmp = $metaTarget + '.tmp'
        [IO.File]::WriteAllText($metaTmp, ($metaObj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $metaTmp -Destination $metaTarget -Force -ErrorAction Stop
        Say ('  [meta] 元数据已写入 ' + $metaTarget)
        if (-not $NoCadenceAudit) {
            try {
                $cadScript = Join-Path $PSScriptRoot 'chair_cadence_audit.ps1'
                if (Test-Path -LiteralPath $cadScript) {
                    $cadDir = Join-Path $dir 'quality_gate'
                    if (-not (Test-Path -LiteralPath $cadDir)) { New-Item -ItemType Directory -Path $cadDir -Force | Out-Null }
                    $cadArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',(Quote-Arg $cadScript),'-Video',(Quote-Arg $deliverPath),'-OutDir',(Quote-Arg $cadDir),'-MetaFile',(Quote-Arg $metaTarget))
                    Start-Process -FilePath 'powershell.exe' -ArgumentList $cadArgs -WindowStyle Hidden | Out-Null
                    Say '  [cadence] 全片节奏审计已在后台异步启动（不阻塞交付；结果写回 meta quality.cadenceAudit）'
                }
            } catch { Say ('  [cadence] 后台审计启动失败(不影响成片): ' + $_.Exception.Message) }
        }
    } catch { Say ('  [meta] 写元数据失败: ' + $_.Exception.Message) }
    $state.stage = 'done'
    $state.lastUpdate = (Now)
    Save-State $statePath $state
    $report += [pscustomobject]@{
        File = $base; Status = 'OK'; Stage = 'done'
        Frames = $vf; Fps = $vr; VideoDur = [math]::Round($vd,3); AudioDur = [math]::Round($ad,3); BlackSeg = $black
        SecTotal = [int]((Get-Date) - $tFile).TotalSeconds
        SecInterp = [int]$secInterp; SecSr = [int]$secSr; SecEncode = [int]$secEncode
        Speed = [math]::Round($vf / [math]::Max(1.0, ((Get-Date) - $tFile).TotalSeconds), 1)
        Output = $deliverPath; LocalOutput = $finalOut; WorkDir = $dir
    }
}

# ---------- report ----------
if (-not (Test-Path -LiteralPath $OutRoot)) { New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null }
$repPath = Join-Path $OutRoot ("报告_{0}.txt" -f (Get-Date -Format 'yyyyMMdd_HHmm'))
$okList = @($report | Where-Object { $_.Status -eq 'OK' })
$failList = @($report | Where-Object { $_.Status -ne 'OK' })
$srcFirst = if ($srcList.Count -gt 0) { [string]$srcList[0] } else { '' }
$lines = @()
$lines += "批量处理报告"
$lines += "生成时间: $(Now)"
$lines += "Chair 版本: v$ChairVersion"
$lines += "目标: ${TargetFps}fps  补帧倍数 x$interpMult  超分: $SuperRes"
$lines += ("成片目录: " + $(if ($DeliverDir) { $DeliverDir } else { '(沿用 OutRoot)' }))
$lines += ("元数据目录: " + $(if ($DeliverDir) { $MetaDir } else { '(与成片同目录)' }))
$lines += ""
$lines += ("完成 {0} 个，失败 {1} 个" -f $okList.Count, $failList.Count)
$lines += ""
foreach ($r in $report) {
    if ($r.Status -eq 'OK') {
        $lines += ("[OK]   {0}" -f $r.File)
        $lines += ("        {0} 帧 @ {1}  视频 {2}s / 音频 {3}s  黑帧段 {4}" -f $r.Frames, $r.Fps, $r.VideoDur, $r.AudioDur, $r.BlackSeg)
        $lines += ("        耗时 {0}（补帧 {1}s / 超分 {2}s / 编码 {3}s）  速度 {4} 帧/秒" -f (Fmt-Sec $r.SecTotal), $r.SecInterp, $r.SecSr, $r.SecEncode, $r.Speed)
        $lines += ("        输出 {0}" -f $r.Output)
    } else {
        $lines += ("[FAIL] {0}  卡在 {1}: {2}" -f $r.File, $r.Stage, $r.Note)
    }
}
$lines | Set-Content -LiteralPath $repPath -Encoding utf8
if ($failList.Count -gt 0) {
    $lines += ""
    $lines += "===== 失败明细与建议 ====="
    foreach ($f in $failList) {
        $lines += ("{0}  卡在 {1} 阶段：{2}" -f $f.File, $f.Stage, $f.Note)
        if ($f.Stage -eq 'interp') { $lines += "  建议：加 -Resume 重跑，脚本会自动跳过已完成块；若反复失败，加 -Allow4KInterpolate 或先降分辨率。" }
        elseif ($f.Stage -eq 'superres') { $lines += "  建议：显存不足，改用 -SuperRes none 先出 1080p 成片，或关闭其他占显存程序后 -Resume。" }
        elseif ($f.Stage -eq 'encode') { $lines += "  建议：检查磁盘空间；编码失败不影响中间帧，-Resume 会直接重编码。" }
        elseif ($f.Stage -eq 'space') { $lines += "  建议：清理目标盘空间，或用 -OutRoot 换到空间更大的盘。" }
        elseif ($f.Stage -eq 'input') { $lines += "  建议：检查输入路径是否存在。" }
        elseif ($f.Stage -eq 'verify') { $lines += "  建议：成片已保留但帧数不符；中间帧也保留，可重跑或检查编码日志。" }
        elseif ($f.Stage -eq 'qc') { $lines += "  建议：查看工作目录 quality_gate 下的 delivery_report.md，修正源/成片不一致后重跑。" }
        elseif ($f.Stage -eq 'deliver') { $lines += "  建议：检查交付目录（成片目录/元数据目录）空间与写权限；成片仍保留在工作目录，-Resume 可直接重试交付。" }
        else { $lines += "  建议：加 -Resume 重跑。" }
    }
    $lines += ""
    $lines += "续跑命令示例："
    $lines += ('  powershell -NoProfile -ExecutionPolicy Bypass -File "{0}" -Source "{1}" -OutRoot "{2}" -Scale {3} -TargetFps {4} -SuperRes {5} -Resume' -f $PSCommandPath, $srcFirst, $OutRoot, $Scale, $TargetFps, $SuperRes)
}
$lines | Set-Content -LiteralPath $repPath -Encoding utf8
Say "报告: $repPath"

# ---- 收尾清理：只删除已通过校验的成片的中间目录（-KeepFrames 可保留） ----
$okN = $okList.Count
$badN = $failList.Count
if (-not $KeepFrames) {
    foreach ($row in $okList) {
        if (-not $row.Output) { continue }
        $od = if ($row.PSObject.Properties['WorkDir'] -and $row.WorkDir) { [string]$row.WorkDir } else { Split-Path -Parent ([string]$row.Output) }
        $wdir = Join-Path $od 'w'
        if (-not (Test-Path -LiteralPath $wdir)) { continue }
        $stx = Get-State (Join-Path $od '.state.json')
        if ($stx -and $stx.stage -eq 'done') {
            $szw = (Get-ChildItem -LiteralPath $wdir -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
            Remove-Item -LiteralPath $wdir -Recurse -Force -ErrorAction SilentlyContinue
            Say ("  [cleanup] 已删除中间帧 {0} GB（-KeepFrames 可保留）" -f [math]::Round($szw / 1GB, 2))
        }
    }
}

# ---- 完成弹窗（长任务结束后用户能直接看到结果；GUI 调用时传 -NoPopup，避免阻塞退出）----
if (-not $NoPopup) {
    try {
        $ws = New-Object -ComObject WScript.Shell
        if ($badN -gt 0 -or $okN -eq 0) {
            $ws.Popup(("处理结束：成功 {0} 个，失败 {1} 个{2}报告: {3}" -f $okN, $badN, [char]10, $repPath), 60, "Chair 视频流水线", 48) | Out-Null
        } else {
            $ws.Popup(("全部完成：{0} 个文件{1}报告: {2}" -f $okN, [char]10, $repPath), 60, "Chair 视频流水线", 64) | Out-Null
        }
    } catch { }
}

# 有失败或一个文件都没处理：退出码 1，GUI 会显示失败而不是“完成”
if ($badN -gt 0 -or $okN -eq 0) { exit 1 }
