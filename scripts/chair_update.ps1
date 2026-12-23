param(
    [string]$Package = '',
    [string]$Manifest = '',
    [string]$Target = '',
    [string]$Rollback = '',
    [switch]$AllowRunning,
    [switch]$AllowSameVersion,
    [switch]$DryRun,
    [switch]$SkipHealthCheck,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
function Write-Out($obj) { if ($Json) { $obj | ConvertTo-Json -Depth 8 } else { ($obj | ConvertTo-Json -Depth 8) } }
function Assert-Idle([string]$t, [bool]$allow) {
    if ($allow) { return }
    $tl = $t.ToLowerInvariant().Replace('/', '\')
    $procs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'"
    foreach ($p in $procs) {
        if ($p.ProcessId -eq $PID) { continue }
        $cl = [string]$p.CommandLine; if (-not $cl) { continue }
        $cln = $cl.ToLowerInvariant().Replace('/', '\')
        if ($cln.Contains($tl) -and $cl -match '(?i)(auto_shortest_first|ve|gui)\.ps1') { throw ('检测到目标目录的 Chair 进程正在运行（PID ' + $p.ProcessId + '），已拒绝更新: ' + $cl) }
    }
}
function Invoke-Health([string]$t) {
    $dc = Join-Path $t 'scripts\dev-check.ps1'
    if (-not (Test-Path -LiteralPath $dc)) { throw ('健康检查脚本不存在: ' + $dc) }
    $o = Join-Path $env:TEMP ('chair_health_' + [guid]::NewGuid().ToString('N') + '.out.log')
    $e = Join-Path $env:TEMP ('chair_health_' + [guid]::NewGuid().ToString('N') + '.err.log')
    try {
        $argline = '-NoProfile -ExecutionPolicy Bypass -File "' + $dc + '" -Ci -SkipAnalyzer'
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argline -WindowStyle Hidden -PassThru -Wait -RedirectStandardOutput $o -RedirectStandardError $e
        $tail = ''
        foreach ($f in @($o, $e)) { if ((Test-Path -LiteralPath $f) -and (Get-Item -LiteralPath $f).Length -gt 0) { $tail += [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8) } }
        return [pscustomobject]@{ ExitCode = $p.ExitCode; Tail = $tail }
    } finally { Remove-Item -LiteralPath $o, $e -Force -ErrorAction SilentlyContinue }
}
function Restore-Backup([string]$t, [string]$backupDir) {
    $journalPath = Join-Path $backupDir 'journal.json'
    if (-not (Test-Path -LiteralPath $journalPath -PathType Leaf)) { throw ('备份缺少 journal.json: ' + $backupDir) }
    $journal = Get-Content -LiteralPath $journalPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($f in @($journal.files)) {
        $rel = ([string]$f.path) -replace '/', '\'
        $tp = Join-Path $t $rel
        if ($f.existedBefore) {
            $bp = Join-Path (Join-Path $backupDir 'files') $rel
            if (-not (Test-Path -LiteralPath $bp -PathType Leaf)) { throw ('备份文件缺失: ' + $bp) }
            $bh = (Get-FileHash -LiteralPath $bp -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($bh -ne ([string]$f.sha256).ToLowerInvariant()) { throw ('备份文件哈希校验失败: ' + $rel) }
            $par = Split-Path -Parent $tp; if (-not (Test-Path -LiteralPath $par)) { New-Item -ItemType Directory -Path $par -Force | Out-Null }
            Copy-Item -LiteralPath $bp -Destination $tp -Force
        } else {
            if (Test-Path -LiteralPath $tp -PathType Leaf) { Remove-Item -LiteralPath $tp -Force }
        }
    }
}
function Test-SafeRel([string]$rel) {
    if (-not $rel) { return $false }
    if ($rel -match '^[A-Za-z]:' -or $rel.StartsWith('/') -or $rel.StartsWith('\')) { return $false }
    if ($rel.Contains(':')) { return $false }
    if ($rel -match '(^|[\\/])\.\.([\\/]|$)') { return $false }
    return $true
}
$stage = $null
try {
    if (-not $Target) { $Target = Split-Path -Parent $PSScriptRoot }
    $Target = (Resolve-Path -LiteralPath $Target).Path
    $versionFile = Join-Path $Target 'VERSION'
    if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { throw ('目标目录不像 Chair 安装: 缺少 VERSION -> ' + $Target) }
    . (Join-Path $Target 'lib\ChairVersion.ps1')
    $fromVersion = (Get-Content -LiteralPath $versionFile -Raw -Encoding UTF8).Trim()
    # ---------- 回滚模式 ----------
    if ($Rollback) {
        $bk = (Resolve-Path -LiteralPath $Rollback).Path
        Assert-Idle $Target ([bool]$AllowRunning)
        if ($DryRun) { $out = [ordered]@{ schema='chair.update.v1'; status='dry_run_rollback'; target=$Target; fromVersion=$fromVersion; backup=$bk }; Write-Out $out; exit 0 }
        Restore-Backup $Target $bk
        $restoredVersion = (Get-Content -LiteralPath $versionFile -Raw -Encoding UTF8).Trim()
        $healthOk = $null; if (-not $SkipHealthCheck) { $h = Invoke-Health $Target; $healthOk = ($h.ExitCode -eq 0); if (-not $healthOk) { throw '回滚后健康检查失败: ' + $h.Tail.Substring([Math]::Max(0, $h.Tail.Length - 600)) } }
        $out = [ordered]@{ schema='chair.update.v1'; status='rolled_back'; target=$Target; restoredVersion=$restoredVersion; backup=$bk; healthCheck=$healthOk }; Write-Out $out; exit 0
    }
    # ---------- 更新模式 ----------
    if (-not $Package) { throw '需要 -Package <zip> 或 -Rollback <备份目录>' }
    $Package = (Resolve-Path -LiteralPath $Package).Path
    if (-not $Manifest) { $Manifest = [IO.Path]::ChangeExtension($Package, '.manifest.json') }
    if (-not (Test-Path -LiteralPath $Manifest -PathType Leaf)) { throw ('找不到 manifest: ' + $Manifest) }
    $Manifest = (Resolve-Path -LiteralPath $Manifest).Path
    $manifestShaActual = (Get-FileHash -LiteralPath $Manifest -Algorithm SHA256).Hash.ToLowerInvariant()
    $sidecarHashOk = $null
    if (Test-Path -LiteralPath ($Manifest + '.sha256') -PathType Leaf) {
        $expect = ([IO.File]::ReadAllText($Manifest + '.sha256') -split '\s+')[0].Trim().ToLowerInvariant()
        if ($expect -ne $manifestShaActual) { throw 'manifest 的 SHA-256 与 .sha256 旁路文件不符' }
        $sidecarHashOk = $true
    }
    $mf = Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($mf.schema -ne 'chair.release.manifest.v1') { throw ('不支持的 manifest schema: ' + $mf.schema) }
    $toVersion = [string]$mf.version
    $vNew = ConvertTo-ChairSemVer -Version $toVersion; $vOld = ConvertTo-ChairSemVer -Version $fromVersion
    $isNewer = Test-ChairVersionNewer -Current $fromVersion -Candidate $toVersion
    if (-not $isNewer -and -not $AllowSameVersion) { throw ('发布包版本 ' + $toVersion + ' 不高于当前版本 ' + $fromVersion + '（如确需重装同版本请加 -AllowSameVersion）') }
    if (-not $mf.files -or @($mf.files).Count -eq 0) { throw 'manifest.files 为空' }
    $stage = Join-Path $env:TEMP ('chair_update_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    Expand-Archive -LiteralPath $Package -DestinationPath $stage -Force
    $planned = @()
    foreach ($f in @($mf.files)) {
        $rel = ([string]$f.path)
        if (-not (Test-SafeRel $rel)) { throw ('manifest 含不安全路径: ' + $rel) }
        $sp = Join-Path $stage -ChildPath ($rel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $sp -PathType Leaf)) { throw ('发布包缺少文件: ' + $rel) }
        $len = (Get-Item -LiteralPath $sp).Length; if ([long]$f.bytes -ne $len) { throw ('文件大小不符: ' + $rel) }
        $h = (Get-FileHash -LiteralPath $sp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($h -ne ([string]$f.sha256).ToLowerInvariant()) { throw ('文件哈希不符: ' + $rel) }
        $planned += [pscustomobject]@{ path=$rel; sha256=$h; bytes=$len }
    }
    $allowed = @('manifest.json') + @($planned | ForEach-Object { $_.path })
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Package)
    try {
        foreach ($e in $zip.Entries) {
            if ($e.FullName.EndsWith('/')) { continue }
            $en = $e.FullName.Replace('\', '/')
            if ($en -eq 'manifest.json') { continue }
            if ($allowed -notcontains $en) { throw ('发布包包含 manifest 未登记的文件: ' + $en) }
        }
    } finally { $zip.Dispose() }
    Assert-Idle $Target ([bool]$AllowRunning)
    if ($DryRun) { $out = [ordered]@{ schema='chair.update.v1'; status='dry_run'; target=$Target; fromVersion=$fromVersion; toVersion=$toVersion; fileCount=$planned.Count; manifestSidecarVerified=$sidecarHashOk }; Write-Out $out; exit 0 }
    $backupRoot = Join-Path $Target '_backup'
    $backupDir = Join-Path $backupRoot ('update_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
    if (Test-Path -LiteralPath $backupDir) { $backupDir += '_' + [guid]::NewGuid().ToString('N').Substring(0,6) }
    New-Item -ItemType Directory -Path (Join-Path $backupDir 'files') -Force | Out-Null
    $journalFiles = @()
    foreach ($f in $planned) {
        $tp = Join-Path $Target ($f.path -replace '/', '\')
        $existed = Test-Path -LiteralPath $tp -PathType Leaf
        $j = [ordered]@{ path=$f.path; existedBefore=$existed; sha256='' }
        if ($existed) {
            $bp = Join-Path (Join-Path $backupDir 'files') ($f.path -replace '/', '\')
            $par = Split-Path -Parent $bp; if (-not (Test-Path -LiteralPath $par)) { New-Item -ItemType Directory -Path $par -Force | Out-Null }
            Copy-Item -LiteralPath $tp -Destination $bp -Force
            $j.sha256 = (Get-FileHash -LiteralPath $bp -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        $journalFiles += $j
    }
    $journal = [ordered]@{ schema='chair.update.journal.v1'; createdAt=(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); target=$Target; fromVersion=$fromVersion; toVersion=$toVersion; package=$Package; packageSha256=(Get-FileHash -LiteralPath $Package -Algorithm SHA256).Hash.ToLowerInvariant(); files=$journalFiles }
    [IO.File]::WriteAllText((Join-Path $backupDir 'journal.json'), ($journal | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
    $applied = $false
    try {
        foreach ($f in $planned) {
            $sp = Join-Path $stage ($f.path -replace '/', '\')
            $tp = Join-Path $Target ($f.path -replace '/', '\')
            $par = Split-Path -Parent $tp; if (-not (Test-Path -LiteralPath $par)) { New-Item -ItemType Directory -Path $par -Force | Out-Null }
            $tmpNew = $tp + '.chairnew'
            Copy-Item -LiteralPath $sp -Destination $tmpNew -Force
            Move-Item -LiteralPath $tmpNew -Destination $tp -Force
        }
        $applied = $true
        $healthOk = $true; $healthTail = ''
        if (-not $SkipHealthCheck) { $h = Invoke-Health $Target; $healthOk = ($h.ExitCode -eq 0); $healthTail = $h.Tail }
        if (-not $healthOk) {
            Restore-Backup $Target $backupDir
            $out = [ordered]@{ schema='chair.update.v1'; status='rolled_back'; reason='health_check_failed'; target=$Target; fromVersion=$fromVersion; toVersion=$toVersion; backup=$backupDir; healthTail=$healthTail.Substring([Math]::Max(0, $healthTail.Length - 800)) }
            Write-Out $out; exit 1
        }
        $result = [ordered]@{ schema='chair.update.v1'; status='updated'; target=$Target; fromVersion=$fromVersion; toVersion=$toVersion; fileCount=$planned.Count; backup=$backupDir; healthCheck=$healthOk; manifestSidecarVerified=$sidecarHashOk }
        [IO.File]::WriteAllText((Join-Path $backupDir 'result.json'), ($result | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        Write-Out $result; exit 0
    } catch {
        if ($applied) {
            try { Restore-Backup $Target $backupDir; $rb = $true } catch { $rb = $false }
            $out = [ordered]@{ schema='chair.update.v1'; status='rolled_back'; reason=('apply_failed: ' + $_.Exception.Message); rollbackOk=$rb; target=$Target; backup=$backupDir }
            Write-Out $out; exit 1
        }
        throw
    }
} catch {
    if ($Json) { [ordered]@{ schema='chair.update.v1'; status='error'; error=$_.Exception.Message } | ConvertTo-Json -Depth 6 } else { Write-Output ('UPDATE ERROR: ' + $_.Exception.Message) }
    exit 1
} finally {
    if ($stage -and (Test-Path -LiteralPath $stage)) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
}