param(
    [string]$OutRoot = '',
    [double]$QuarantineOlderThanHours = 24,
    [switch]$IncludeTaskSizes,
    [switch]$Apply,
    [string]$ReportPath = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$chairRoot = $PSScriptRoot
if (-not $OutRoot) { $OutRoot = Join-Path $chairRoot '输出' }
if (-not (Test-Path -LiteralPath $OutRoot)) { throw ('找不到输出目录: ' + $OutRoot) }
$OutRoot = (Resolve-Path -LiteralPath $OutRoot).Path
$statusDir = Join-Path $OutRoot '_auto_shortest'
$quarantineDir = Join-Path $statusDir 'quarantine'
$archiveDir = Join-Path $statusDir 'quarantine_states'
$statusPath = Join-Path $statusDir 'status.json'
$active = @()
if (Test-Path -LiteralPath $statusPath) {
    try { $st = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json; if ($st.currentBase) { $active += [string]$st.currentBase } } catch { }
}
$runnerPidPath = Join-Path $statusDir 'runner.pid'
$runnerAlive = $false; if (Test-Path -LiteralPath $runnerPidPath) { $rpid = 0; if ([int]::TryParse((Get-Content -LiteralPath $runnerPidPath -Raw).Trim(), [ref]$rpid)) { $runnerAlive = [bool](Get-Process -Id $rpid -ErrorAction SilentlyContinue) } }
function Get-DirSizeBytes([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return [int64]0 }
    $item = Get-Item -LiteralPath $path -Force
    if (-not $item.PSIsContainer) { return [int64]$item.Length }
    $sum = [int64]0
    try { Get-ChildItem -LiteralPath $path -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { $sum += [int64]$_.Length } } catch { }
    return $sum
}
$candidates = New-Object System.Collections.ArrayList
$now = Get-Date
# 1) old quarantine payloads (never active bases, older than threshold)
if (Test-Path -LiteralPath $quarantineDir) {
    foreach ($q in @(Get-ChildItem -LiteralPath $quarantineDir -Force -ErrorAction SilentlyContinue)) {
        $isActive = $false; foreach ($a in $active) { if ($q.Name -eq $a -or $q.Name.StartsWith($a + '__')) { $isActive = $true } }
        $ageH = ($now - $q.LastWriteTime).TotalHours
        $reason = ''
        if ($isActive) { $reason = 'active_base_skip' } elseif ($ageH -lt $QuarantineOlderThanHours) { $reason = 'younger_than_threshold' }
        if (-not $reason) {
            $bytes = Get-DirSizeBytes $q.FullName
            [void]$candidates.Add([pscustomobject]@{ kind='quarantine'; path=$q.FullName; bytes=$bytes; ageHours=[math]::Round($ageH,1); action='delete'; archiveState=(Test-Path -LiteralPath (Join-Path $q.FullName '.state.json')) })
        }
    }
}
# 2) root __pycache__ and temp leftovers (older than threshold)
$pycache = Join-Path $chairRoot '__pycache__'
if (Test-Path -LiteralPath $pycache) { [void]$candidates.Add([pscustomobject]@{ kind='pycache'; path=$pycache; bytes=(Get-DirSizeBytes $pycache); ageHours=0; action='delete'; archiveState=$false }) }
foreach ($tmpDir in @($statusDir, $OutRoot)) {
    if (-not (Test-Path -LiteralPath $tmpDir)) { continue }
    foreach ($pat in @('*.embedtmp.mp4','*.tmp.mp4','*.partial.mp4')) {
        foreach ($f in @(Get-ChildItem -LiteralPath $tmpDir -Filter $pat -File -Force -ErrorAction SilentlyContinue)) {
            $ageH = ($now - $f.LastWriteTime).TotalHours
            if ($ageH -ge $QuarantineOlderThanHours) { [void]$candidates.Add([pscustomobject]@{ kind='temp'; path=$f.FullName; bytes=[int64]$f.Length; ageHours=[math]::Round($ageH,1); action='delete'; archiveState=$false }) }
        }
    }
}
# 3) informational scan of task work dirs (never deleted by this tool; avoids active/incomplete work)
$taskDirs = @()
foreach ($d in @(Get-ChildItem -LiteralPath $OutRoot -Directory -Force -ErrorAction SilentlyContinue)) {
    if ($d.Name -eq '_auto_shortest') { continue }
    $stFile = Join-Path $d.FullName '.state.json'; if (-not (Test-Path -LiteralPath $stFile)) { continue }
    $stage = ''; try { $stage = [string](Get-Content -LiteralPath $stFile -Raw -Encoding UTF8 | ConvertFrom-Json).stage } catch { }
    $wDir = Join-Path $d.FullName 'w'
    $wb = [int64]0; $tb = [int64]0
    if ($IncludeTaskSizes) { $wb = Get-DirSizeBytes $wDir; $tb = Get-DirSizeBytes $d.FullName }
    $taskDirs += [pscustomobject]@{ name=$d.Name; stage=$stage; active=($active -contains $d.Name); wBytes=$wb; totalBytes=$tb }
}
$freed = [int64]0; $deleted = @(); $wouldDelete = @(); $errors = @()
foreach ($c in $candidates) {
    if ($Apply) {
        try {
            if ($c.archiveState) {
                if (-not (Test-Path -LiteralPath $archiveDir)) { New-Item -ItemType Directory -Path $archiveDir -Force | Out-Null }
                $stSrc = Join-Path $c.path '.state.json'; if (Test-Path -LiteralPath $stSrc) { Copy-Item -LiteralPath $stSrc -Destination (Join-Path $archiveDir ((Split-Path -Leaf $c.path) + '.state.json')) -Force }
            }
            Remove-Item -LiteralPath $c.path -Recurse -Force -ErrorAction Stop
            $freed += [int64]$c.bytes; $deleted += $c.path
        } catch { $errors += ($c.path + ' : ' + $_.Exception.Message) }
    } else { $freed += [int64]$c.bytes; $wouldDelete += $c.path }
}
$totalCandidate = [int64]0; foreach ($c in $candidates) { $totalCandidate += [int64]$c.bytes }
$report = [ordered]@{
    schema = 'chair.cleanup.v1'
    time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    outRoot = $OutRoot
    applied = [bool]$Apply
    runnerAlive = $runnerAlive
    activeBases = $active
    quarantineOlderThanHours = $QuarantineOlderThanHours
    totalCandidateBytes = $totalCandidate
    totalCandidateMB = [math]::Round($totalCandidate / 1MB, 1)
    freedBytes = $freed
    freedMB = [math]::Round($freed / 1MB, 1)
    candidates = @($candidates)
    deleted = @($deleted)
    wouldDelete = @($wouldDelete)
    errors = @($errors)
    taskDirs = @($taskDirs)
    note = '工具只清理隔离区旧产物、根 __pycache__、旧临时文件；不会删除当前任务目录、w 分块缓存或未完成的断点；失败/中断任务请用完成后的正常清理或手动确认。'
}
if ($ReportPath) { $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ReportPath -Encoding UTF8 }
if ($Json) { $report | ConvertTo-Json -Depth 8 }
else {
    'Chair 安全清理 ' + $(if ($Apply) { '[执行]' } else { '[演练/未删除，加 -Apply 执行]' })
    '可清理项: ' + $candidates.Count + ' 个，共 ' + $report.totalCandidateMB + ' MB（本次' + $(if ($Apply) { '释放 ' + $report.freedMB + ' MB' } else { '未执行删除' }) + '）'
    foreach ($c in $candidates) { '  [' + $c.kind + '] ' + [math]::Round([double]$c.bytes / 1MB, 1) + ' MB  ' + $c.path }
    if ($errors.Count) { '错误: '; $errors | ForEach-Object { '  ' + $_ } }
    '保留中的任务目录（不会被本工具删除）:'; foreach ($t in $taskDirs) { '  ' + $(if ($t.active) { '[活动] ' } else { '       ' }) + $t.stage + '  w=' + [math]::Round([double]$t.wBytes / 1MB, 1) + ' MB  ' + $t.name }
}