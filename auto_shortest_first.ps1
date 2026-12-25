param(
    [string]$Root = 'E:\Video\Change',
    [string]$OutRoot = '',
    [string]$DeliverDir = 'E:\Video\Complete',
    [string]$MetaDir = '',
    [switch]$NoDeliver,
    [string]$StatusDir = '',
    [int]$TargetFps = 120,
    [int]$Scale = 2,
    [string]$SuperRes = '2x',
    [string]$Denoise = 'none',
    [string]$Color = 'none',
    [string]$Vhs = 'none',
    [string]$Crt = 'none',
    [string]$EncMode = 'preview',
    [int]$TemporalDenoise = 0,
    [string]$Cas = '0',
    [int]$Dither = 0,
    [ValidateSet('balanced','legacy','custom')][string]$Profile = 'balanced',
    [string]$StopAt = '',
    [switch]$PlanOnly,
    [switch]$RetryFailed,
    [switch]$NoWait,
    [int]$MinFreeGB = 40,
    [switch]$NoOverlayCheck,
    [switch]$LowImpact,
    [int]$LowImpactDelayMs = 2500
)
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(936) } catch { }
$ChairDir = $PSScriptRoot
$VE = Join-Path $ChairDir 've.ps1'
$OverlayScript = Join-Path $ChairDir 'chair_overlay_precheck.ps1'
if (-not (Test-Path -LiteralPath $VE)) { Write-Host 've.ps1 not found'; exit 9 }
if (-not $OutRoot) { $OutRoot = Join-Path $ChairDir '输出' }
if (-not (Test-Path -LiteralPath $OutRoot)) { New-Item -ItemType Directory -Path $OutRoot -Force | Out-Null }
if ($NoDeliver) { $DeliverDir = ''; $MetaDir = '' }
if ($DeliverDir -and -not $MetaDir) { $MetaDir = Join-Path $DeliverDir '_meta' }
if ($DeliverDir -and -not (Test-Path -LiteralPath $DeliverDir)) { New-Item -ItemType Directory -Path $DeliverDir -Force -ErrorAction SilentlyContinue | Out-Null }
if ($MetaDir -and -not (Test-Path -LiteralPath $MetaDir)) { New-Item -ItemType Directory -Path $MetaDir -Force -ErrorAction SilentlyContinue | Out-Null }
if (-not $StatusDir) { $StatusDir = Join-Path $OutRoot '_auto_shortest' }
$LogDir = Join-Path $StatusDir 'logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$MasterLog = Join-Path $StatusDir 'auto.log'
$StateFile = Join-Path $StatusDir 'auto_state.json'
$QueueFile = Join-Path $StatusDir 'queue.json'
$StatusFile = Join-Path $StatusDir 'status.json'
$PidFile = Join-Path $StatusDir 'runner.pid'
$RunStartedAt = Get-Date
# balanced = 默认准线：4K120 + 4K级源不超分 + 不做重滤镜；legacy = 旧批处理重滤镜链；custom = 按显式参数
if ($Profile -eq 'legacy') {
    if (-not $PSBoundParameters.ContainsKey('Denoise')) { $Denoise = 'heavy' }
    if (-not $PSBoundParameters.ContainsKey('Color')) { $Color = 's-curve' }
    if (-not $PSBoundParameters.ContainsKey('TemporalDenoise')) { $TemporalDenoise = 6 }
    if (-not $PSBoundParameters.ContainsKey('Cas')) { $Cas = '0.15' }
    if (-not $PSBoundParameters.ContainsKey('Dither')) { $Dither = 3 }
}

function Now { Get-Date -Format 'yyyy-MM-dd HH:mm:ss' }
function Log([string]$m) { $line = '[' + (Now) + '] ' + $m; try { Add-Content -LiteralPath $MasterLog -Value $line -Encoding UTF8 } catch { }; }
function Read-JsonFile([string]$p) { if (Test-Path -LiteralPath $p) { try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null } } return $null }
function Save-Json([string]$p, $obj) { $tmp = $p + '.tmp'; $obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $tmp -Encoding UTF8; Move-Item -LiteralPath $tmp -Destination $p -Force }
function Quote-Arg([string]$s) { if ($s -match '[\s"]') { return '"' + ($s -replace '"','\"') + '"' } else { return $s } }

if (-not $PlanOnly) {
    if (Test-Path -LiteralPath $PidFile) {
        $oldPid = 0; try { $oldPid = [int](Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue) } catch { }
        if ($oldPid -gt 0) {
            $p = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -match 'powershell') { Write-Host ('already running pid=' + $oldPid); exit 0 }
        }
    }
    Set-Content -LiteralPath $PidFile -Value $PID -Encoding ASCII
}

$st = Read-JsonFile $StateFile
if (-not $st) { $st = [pscustomobject]@{ done=@(); failed=@(); skipped=@(); activeBases=@() } }
$doneList = @(); if ($st.done) { $doneList = @($st.done) }
$failList = @(); if ($st.failed) { $failList = @($st.failed) }
$skipList = @(); if ($st.skipped) { $skipList = @($st.skipped) }
$activeBases = @()
$gs = Join-Path $OutRoot '_gui_sources.txt'
if (Test-Path -LiteralPath $gs) {
    foreach ($ln in @(Get-Content -LiteralPath $gs -Encoding UTF8)) { $t = ([string]$ln).Trim(); if ($t) { $activeBases += [IO.Path]::GetFileNameWithoutExtension($t) } }
}
if ($st.activeBases) { foreach ($ab in @($st.activeBases)) { if ($activeBases -notcontains [string]$ab) { $activeBases += [string]$ab } } }
$doneSet = @{}; foreach ($d in $doneList) { $doneSet[[string]$d.rel] = $true }
$failSet = @{}; foreach ($f in $failList) { $failSet[[string]$f.rel] = $true }
$skipSet = @{}; foreach ($sk in $skipList) { $skipSet[[string]$sk.rel] = $true }

function Save-State { $o = [pscustomobject]@{ done=$doneList; failed=$failList; skipped=$skipList; activeBases=$activeBases }; Save-Json $StateFile $o }
function Write-Status([string]$state, [hashtable]$extra) {
    $ob = [ordered]@{ state=$state; updatedAt=(Now); startedAt=$RunStartedAt.ToString('yyyy-MM-dd HH:mm:ss'); total=$total; doneCount=$doneList.Count; failedCount=$failList.Count; params=[ordered]@{Profile=$Profile;TargetFps=$TargetFps;Scale=$Scale;SuperRes=$SuperRes;Denoise=$Denoise;Color=$Color;Vhs=$Vhs;Crt=$Crt;EncMode=$EncMode;TemporalDenoise=$TemporalDenoise;Cas=$Cas;Dither=$Dither;DeliverDir=$DeliverDir;MetaDir=$MetaDir}; stopAt=$StopAt }
    if ($extra) { foreach ($k in $extra.Keys) { $ob[$k] = $extra[$k] } }
    Save-Json $StatusFile ([pscustomobject]$ob)
}

# ---- scan source directory (sorted shortest first) ----
$ffprobe = Join-Path $ChairDir 'tools\ffmpeg\ffprobe.exe'
$extRe = '^\.(mp4|mkv|mov|webm|m2ts|avi|ts|flv|m4v|wmv)$'
$Root = (Get-Item -LiteralPath $Root).FullName.TrimEnd('\')
Log ('SCAN start root=' + $Root)
$rawFiles = @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match $extRe -and ($_.FullName.Substring($Root.Length) -notmatch '^\\换源\\') })
$videos = @()
foreach ($f in $rawFiles) {
    $dur = 0.0; $res = ''; $fpsTxt = ''; $vc = ''
    try {
        $j = & $ffprobe -v error -show_entries format=duration:stream=codec_type,codec_name,width,height,r_frame_rate -of json $f.FullName 2>$null | Out-String | ConvertFrom-Json
        if ($j.format.duration) { $dur = [double]$j.format.duration }
        $vv = @($j.streams | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1)
        if ($vv.Count -gt 0 -and $vv[0]) { $v0 = $vv[0]; $res = ([string]$v0.width + 'x' + [string]$v0.height); $fpsTxt = [string]$v0.r_frame_rate; $vc = [string]$v0.codec_name }
    } catch { }
    $rel = $f.FullName.Substring($Root.Length).TrimStart('\')
    $videos += [pscustomobject]@{ rel=$rel; full=$f.FullName; dur=[math]::Round($dur,2); sizeMB=[math]::Round($f.Length/1MB,2); res=$res; fps=$fpsTxt; vcodec=$vc }
}
$videos = @($videos | Sort-Object @{Expression={[double]$_.dur}; Ascending=$true}, @{Expression={[string]$_.rel}; Ascending=$true})
$total = $videos.Count
$videos | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $QueueFile -Encoding UTF8
Log ('SCAN done count=' + $total + ' totalHours=' + [math]::Round((@($videos | Measure-Object -Property dur -Sum).Sum)/3600.0,2))
Log ('PROFILE ' + $Profile + ' denoise=' + $Denoise + ' color=' + $Color + ' tdn=' + $TemporalDenoise + ' cas=' + $Cas + ' dither=' + $Dither + ' lowImpact=' + [bool]$LowImpact + ' lowImpactDelayMs=' + $LowImpactDelayMs + ' targetFps=' + $TargetFps + ' superRes=' + $SuperRes)

# ---- wait for currently running Chair worker (do not touch user GUI) ----
$waiting = $true
if (-not $PlanOnly -and -not $NoWait) {
    $quiet = 0; $ticks = 0; $first = $true
    while ($true) {
        $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and ($_.CommandLine -match 'Chao Fen\Chair\(ve|pipe_enc)\.ps1' -or $_.CommandLine -match 'Chao Fen\Chair\tools\(ffmpeg|rife|realesrgan)') })
        if ($procs.Count -eq 0) { $quiet++ } else { $quiet = 0 }
        if ($procs.Count -gt 0) { $names = @($procs | ForEach-Object { $_.Name + ':' + $_.ProcessId }) -join ',' } else { $names = '' }
        if ($first) {
            $first = $false
            if ($procs.Count -eq 0) {
                Log 'WAIT skipped: no active Chair worker'
                if ($activeBases.Count -gt 0) { $activeBases = @(); Save-State; Log 'PRUNE stale activeBases (no active worker)' }
                break
            } else { Log ('WAIT for current Chair worker; workers=' + $names) }
        }
        if ($ticks % 6 -eq 0) { Log ('WAITING quiet=' + $quiet + ' workers=' + $names); Write-Status 'waiting' @{ waitingForChair=$true; workers=$names; quietPolls=$quiet } }
        if ($quiet -ge 2) { break }
        Start-Sleep -Seconds 20; $ticks++
    }
    Log 'WAIT finished: Chair worker no longer running'
}
$waiting = $false

$reason = 'queue_finished'; $curIdx = 0; $curRel = ''; $curLog = ''
if (-not $PlanOnly) { Write-Status 'running' @{ currentIndex=0; currentRel=''; currentLog='' } }
try {
foreach ($v in $videos) {
    $idx = [array]::IndexOf($videos, $v) + 1
    $rel = [string]$v.rel; $full = [string]$v.full; $base = [IO.Path]::GetFileNameWithoutExtension($full)
    if (-not (Test-Path -LiteralPath $full)) { Log ('MISSING ' + $rel); continue }
    if ($doneSet.ContainsKey($rel)) { continue }
    if ($skipSet.ContainsKey($rel)) { Log ('SKIP ' + $rel); continue }
    if ($failSet.ContainsKey($rel) -and -not $RetryFailed) { continue }
    $dir = Join-Path $OutRoot $base
    $statePath = Join-Path $dir '.state.json'
    $existing = Read-JsonFile $statePath
    if ($existing -and [string]$existing.stage -eq 'done') {
        Log ('ALREADY_DONE ' + $rel + ' (existing state=done)')
        $doneList += [pscustomobject]@{ rel=$rel; base=$base; at=(Now); note='existing_state_done' }
        $doneSet[$rel] = $true; Save-State; continue
    }
    $resume = $false
    if ($existing) {
        $exStage = [string]$existing.stage
        if ($activeBases -contains $base) { $resume = $true; Log ('RESUME_ACTIVE ' + $rel + ' stage=' + $exStage) }
        else {
            # 2026-12-24: 防止恢复暂停/重启后 activeBases 缺失把当前有效断点当旧状态隔离（#34 曾被误归档重跑）
            $autoResume = $false
            try {
                $srcSame = $false
                if ($existing.source) { $srcSame = [string]::Equals([string]$existing.source, $full, [System.StringComparison]::OrdinalIgnoreCase) }
                $sizeSame = $true; if ($null -ne $existing.srcSize) { try { $sizeSame = ([long]$existing.srcSize -eq (Get-Item -LiteralPath $full).Length) } catch { $sizeSame = $false } }
                $pk = [string]$existing.paramsKey
                $expectedTail = '|' + $Denoise + '|' + $Color + '|' + $Vhs + '|' + $Crt + '|' + $EncMode + '|' + $TemporalDenoise + '|' + $Cas + '|' + $Dither + '|limit'
                $pkOk = [string]::IsNullOrEmpty($pk) -or ($pk.StartsWith([string]$TargetFps + '|') -and $pk.EndsWith($expectedTail))
                $hasW = Test-Path -LiteralPath (Join-Path $dir 'w')
                if ($srcSame -and $sizeSame -and $hasW -and $pkOk) { $autoResume = $true }
            } catch { $autoResume = $false }
            if ($autoResume) {
                $resume = $true
                if ($activeBases -notcontains $base) { $activeBases += $base }
                Log ('RESUME_INCOMPLETE ' + $rel + ' stage=' + $exStage + ' (same source/size/params)')
            }
            if (-not $autoResume) {
            $qdir = Join-Path $StatusDir 'quarantine'; New-Item -ItemType Directory -Path $qdir -Force | Out-Null
            $dest = Join-Path $qdir ($base + '__' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
            # 2026-12-20 瘦身：隔离旧状态时只保留轻量记录（状态/报告/元数据/字幕/封面），删掉巨量 w 分块缓存与半成品，避免 quarantine 再堆积几十 GB
            try {
                New-Item -ItemType Directory -Path $dest -Force -ErrorAction Stop | Out-Null
                $copied = 0
                foreach ($pat in @('.state.json','*.meta.json','*.txt','*.log','*.srt','*.vtt','*_cover.jpg')) {
                    foreach ($lf in @(Get-ChildItem -LiteralPath $dir -File -Filter $pat -Force -ErrorAction SilentlyContinue)) {
                        try { Copy-Item -LiteralPath $lf.FullName -Destination (Join-Path $dest $lf.Name) -Force -ErrorAction Stop; $copied++ } catch { }
                    }
                }
                Set-Content -LiteralPath (Join-Path $dest '_quarantine_note.txt') -Value @('source_dir: ' + $dir, 'stage: ' + $exStage, 'time: ' + (Now), 'policy: keep lightweight files only; heavy w/partials deleted') -Encoding UTF8
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop
                Log ('QUARANTINE_OLD_STATE_LIGHT ' + $rel + ' stage=' + $exStage + ' archived=' + $copied)
            } catch { Log ('QUARANTINE_FAIL ' + $rel + ' : ' + $_.Exception.Message) }
            }
        }
    }
    if ($PlanOnly) {
        $tag = ''; if ($resume) { $tag = ' [resume]' }
        Log ('PLAN ' + $idx + '/' + $total + ' ' + ('{0:N2}' -f [double]$v.dur) + 's ' + $rel + $tag)
        if ($idx -le 15) { Write-Host ('PLAN ' + $idx + '/' + $total + ' ' + ('{0:N2}' -f [double]$v.dur) + 's ' + $rel + $tag) }
        continue
    }
    if ($StopAt) {
        try { $stopDt = [datetime]::ParseExact($StopAt, 'yyyy-MM-dd HH:mm:ss', $null); if ((Get-Date) -ge $stopDt) { $reason = 'stop_at_reached'; Log ('STOP_AT ' + $StopAt + ' next=' + $rel); break } } catch { Log ('BAD_STOP_AT ' + $StopAt) }
    }
    try { $drv = (Get-Item -LiteralPath $OutRoot).PSDrive.Name; $freeGB = [math]::Round((Get-PSDrive $drv).Free / 1GB, 1); if ($freeGB -lt $MinFreeGB) { $reason = 'low_disk'; Log ('LOW_DISK freeGB=' + $freeGB + ' < ' + $MinFreeGB + ' next=' + $rel); break } } catch { }
    if ($DeliverDir) { try { $ddrv = (Get-Item -LiteralPath $DeliverDir).PSDrive.Name; $dfree = [math]::Round((Get-PSDrive $ddrv).Free / 1GB, 1); if ($dfree -lt $MinFreeGB) { $reason = 'low_disk_deliver'; Log ('LOW_DISK_DELIVER freeGB=' + $dfree + ' < ' + $MinFreeGB + ' next=' + $rel); break } } catch { } }
    $safe = ($base -replace '[^\w\-\.]', '_'); if ($safe.Length -gt 48) { $safe = $safe.Substring(0,48) }
    $logFile = Join-Path $LogDir (('{0:0000}' -f $idx) + '_' + $safe + '.log')
    $curIdx = $idx; $curRel = $rel; $curLog = $logFile
    $pendingLeft = @($videos | Where-Object { $rr=[string]$_.rel; (-not $doneSet.ContainsKey($rr)) -and (-not $skipSet.ContainsKey($rr)) -and (-not ($failSet.ContainsKey($rr) -and -not $RetryFailed)) }).Count
    Write-Status 'running' @{ currentIndex=$idx; currentRel=$rel; currentBase=$base; currentLog=$logFile; waitingForChair=$false; pendingCount=$pendingLeft }
    Log ('START ' + $idx + '/' + $total + ' ' + ('{0:N2}' -f [double]$v.dur) + 's ' + $v.res + ' ' + $v.fps + 'fps ' + $rel)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    # 4K 级源（宽/高任一 >= 3840，或短边 >= 2160 的 4K DCI/方形）目标就是原生 4K 120fps：不再 2x 超分放大成 8K；1080p 源照旧 2x 超分出 4K
    $vSr = $SuperRes
    $vw = 0; $vh = 0
    if ([string]$v.res -match '^(\d+)x(\d+)$') { $vw = [int]$Matches[1]; $vh = [int]$Matches[2] }
    $isFourK = $false
    if ($vw -gt 0 -and $vh -gt 0) {
        if ($vw -ge 3840 -or $vh -ge 3840) { $isFourK = $true }
        elseif ([math]::Min($vw, $vh) -ge 2160) { $isFourK = $true }
    }
    if ($isFourK -and $SuperRes -ne 'none') { $vSr = 'none' }
    Log ('PLAN_SR ' + $rel + ' width=' + $vw + ' height=' + $vh + ' superres=' + $vSr)
    # 2026-12-24 开工前水印/叠加物抽帧预检：同步运行但只提示、不自动擦除/跳过/失败任务；-NoOverlayCheck 可关
    if (-not $NoOverlayCheck -and (Test-Path -LiteralPath $OverlayScript)) {
        try {
            $odir = Join-Path $StatusDir 'overlay'
            if (-not (Test-Path -LiteralPath $odir)) { New-Item -ItemType Directory -Path $odir -Force | Out-Null }
            $oldEnc = [Console]::OutputEncoding
            try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
            $opOut = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $OverlayScript -Video $full -OutDir $odir -Samples 12 -Json 2>$null | Out-String
            try { [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(936) } catch { }
            $oj = $null; try { $oj = $opOut | ConvertFrom-Json } catch { }
            if ($oj -and [string]$oj.schema -eq 'chair.overlay_precheck.v1') {
                $candTxt = @($oj.candidates | ForEach-Object { [string]$_.window + ':' + [string]$_.zone + '(' + [string]$_.persistent_pixels + 'px/' + [string]$_.ratio + ')' }) -join ', '
                Log ('[overlay] ' + $rel + ' suspect=' + [string]$oj.suspect + ' ' + $candTxt + ' sheet=' + [string]$oj.sheet)
                if ($oj.suspect) { Log ('OVERLAY_SUSPECT ' + $rel + ' candidates=' + $candTxt + ' sheet=' + [string]$oj.sheet + ' (仅提示，需看抽帧图人工确认)') }
            } else { Log ('[overlay] 预检未返回有效结果，不阻塞任务: ' + $rel) }
        } catch { Log ('[overlay] 预检失败(不阻塞任务): ' + $_.Exception.Message) }
    }
    if ($activeBases -notcontains $base) { $activeBases += $base }
    Save-State
    $childArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$VE,'-Source',$full,'-OutRoot',$OutRoot,'-TargetFps',$TargetFps,'-Scale',$Scale,'-SuperRes',$vSr,'-Denoise',$Denoise,'-Color',$Color,'-Vhs',$Vhs,'-Crt',$Crt,'-EncMode',$EncMode,'-TemporalDenoise',$TemporalDenoise,'-Cas',$Cas,'-Dither',$Dither,'-NoPopup')
    if ($DeliverDir) { $childArgs += @('-DeliverDir',$DeliverDir,'-MetaDir',$MetaDir) } else { $childArgs += '-NoDeliver' }
    if ($LowImpact) { $childArgs += @('-LowImpact','-LowImpactDelayMs',[string]$LowImpactDelayMs) }
    if ($resume) { $childArgs += '-Resume' }
    try {
        try { [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(936) } catch { }
        & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" @childArgs 2>&1 | ForEach-Object { [string]$_ } | Out-File -LiteralPath $logFile -Encoding UTF8
        $code = $LASTEXITCODE
    } catch { $code = 99; ('RUNNER_EXCEPTION: ' + $_.Exception.Message) | Out-File -LiteralPath $logFile -Append -Encoding UTF8 }
    $sw.Stop()
    $stAfter = Read-JsonFile $statePath
    $outMp4 = if ($DeliverDir) { Join-Path $DeliverDir ($base + '_' + $TargetFps + 'fps.mp4') } else { Join-Path $dir ($base + '_' + $TargetFps + 'fps.mp4') }
    $outMeta = if ($DeliverDir) { Join-Path $MetaDir ($base + '_' + $TargetFps + 'fps.meta.json') } else { Join-Path $dir ($base + '_' + $TargetFps + 'fps.meta.json') }
    $outOk = $false
    try { $outOk = (Test-Path -LiteralPath $outMp4) -and ((Get-Item -LiteralPath $outMp4).Length -gt 0) } catch { }
    $stageAfter = ''; if ($stAfter) { $stageAfter = [string]$stAfter.stage }
    if ($code -eq 0 -and $stageAfter -eq 'done' -and $outOk) {
        $sec = [int]$sw.Elapsed.TotalSeconds
        $doneList += [pscustomobject]@{ rel=$rel; base=$base; at=(Now); sec=$sec; output=$outMp4 }
        $activeBases = @($activeBases | Where-Object { [string]$_ -ne [string]$base })
        $doneSet[$rel] = $true; Save-State
        Log ('DONE ' + $idx + '/' + $total + ' ' + $sec + 's ' + $rel + ' -> ' + $outMp4 + ' | meta=' + $outMeta)
    } else {
        $note = 'exit=' + $code + ' stage=' + $stageAfter + ' out=' + $outOk
        $failList += [pscustomobject]@{ rel=$rel; base=$base; at=(Now); code=$code; stage=$stageAfter; note=$note; sec=[int]$sw.Elapsed.TotalSeconds }
        $activeBases = @($activeBases | Where-Object { [string]$_ -ne [string]$base })
        $failSet[$rel] = $true; Save-State
        Log ('FAIL ' + $idx + '/' + $total + ' ' + $note + ' ' + $rel)
        try { $tl = @(Get-Content -LiteralPath $logFile -Tail 6 -ErrorAction SilentlyContinue) -join ' || '; Log ('FAIL_TAIL ' + $tl) } catch { }
    }
    $pendingAfter = @($videos | Where-Object { $rr=[string]$_.rel; (-not $doneSet.ContainsKey($rr)) -and (-not $skipSet.ContainsKey($rr)) -and (-not ($failSet.ContainsKey($rr) -and -not $RetryFailed)) }).Count
    Write-Status 'running' @{ currentIndex=$idx; currentRel=''; currentBase=''; currentLog=''; lastFinishedAt=(Now); pendingCount=$pendingAfter }
    Start-Sleep -Seconds 2
}
} finally {
    if (-not $PlanOnly) {
        Write-Status 'finished' @{ reason=$reason; currentIndex=$curIdx; currentRel=$curRel; currentLog=$curLog; nextRemaining = ($total - $doneList.Count - $failList.Count); waitingForChair=$false }
        Log ('END reason=' + $reason + ' done=' + $doneList.Count + ' failed=' + $failList.Count + ' total=' + $total)
        Save-State
        try { if (Test-Path -LiteralPath $PidFile) { $pp = [int](Get-Content -LiteralPath $PidFile -ErrorAction SilentlyContinue); if ($pp -eq $PID) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue } } } catch { }
    } else { Log 'PLAN_DONE' }
}
