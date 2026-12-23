param(
    [string]$SourceDir = 'E:\Video\Complete',
    [string]$OutDir = 'E:\Video\Mobile120',
    [ValidateSet('standard120','standard','lite','uhd')][string]$Tier = 'standard120',
    [switch]$WaitForQueue,
    [switch]$Force
)
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$root = $PSScriptRoot
$tool = Join-Path $root 'chair_mobile.ps1'
if (-not (Test-Path -LiteralPath $tool)) { throw ('找不到 chair_mobile.ps1: ' + $tool) }
if (-not (Test-Path -LiteralPath $SourceDir)) { throw ('找不到源目录: ' + $SourceDir) }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$suffix = switch ($Tier) { 'standard120' { '_mobile120.mp4' } 'lite' { '_mobile_lite.mp4' } 'uhd' { '_mobile_uhd.mp4' } default { '_mobile.mp4' } }
$logFile = Join-Path $OutDir '_mobile_batch.log'
$stateFile = Join-Path $OutDir '_mobile_batch_state.json'
$manifestFile = Join-Path $OutDir '_mobile_batch_manifest.json'
$doneFile = Join-Path $OutDir '_mobile_batch_done.txt'
function Write-Log([string]$m) { $line = ('[' + (Get-Date -Format 'HH:mm:ss') + '] ' + $m); Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8; Write-Output $line }
function Get-QueuePids {
    $list = @()
    $procs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -in @('powershell.exe','realesrgan-ncnn-vulkan.exe','rife-ncnn-vulkan.exe') }
    foreach ($p in $procs) {
        if ($p.ProcessId -eq $PID) { continue }
        $cmd = [string]$p.CommandLine
        if ($p.Name -ne 'powershell.exe') { $list += $p.ProcessId; continue }
        if ($cmd -match 'auto_shortest_first\.ps1' -or $cmd -match 've\.ps1' -or $cmd -match 'chair_mobile_batch\.ps1' ) { $list += $p.ProcessId }
    }
    return @($list | Select-Object -Unique)
}
function Wait-QueueIdle {
    if (-not $WaitForQueue) { return $true }
    while ($true) {
        $pids = @(Get-QueuePids)
        if ($pids.Count -eq 0) {
            Start-Sleep -Seconds 20
            $pids2 = @(Get-QueuePids)
            if ($pids2.Count -eq 0) { return $true }
            Write-Log ('队列重新活动: PID ' + ($pids2 -join ','))
        } else {
            Write-Log ('等待队列空闲: 活动 PID ' + ($pids -join ','))
        }
        Start-Sleep -Seconds 20
    }
}
if (Test-Path -LiteralPath $doneFile) { Remove-Item -LiteralPath $doneFile -Force }
Write-Log ('BATCH start tier=' + $Tier + ' src=' + $SourceDir + ' out=' + $OutDir + ' waitForQueue=' + [bool]$WaitForQueue)
Wait-QueueIdle | Out-Null
$files = @(Get-ChildItem -LiteralPath $SourceDir -Filter '*.mp4' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '(_BAD|_mobile(\d*|_lite|_uhd)?\.mp4$|\.remuxtest\.mp4$|\.partial\.mp4$)' } | Sort-Object Name)
Write-Log ('找到主成片 ' + $files.Count + ' 个')
$state = [ordered]@{ schema='chair.mobile_batch.v1'; tier=$Tier; sourceDir=$SourceDir; outDir=$OutDir; startedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); updatedAt=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); total=$files.Count; done=0; failed=0; skipped=0; active=''; entries=@() }
if (Test-Path -LiteralPath $stateFile) {
    try {
        $old = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($old -and $old.schema -eq 'chair.mobile_batch.v1' -and $old.tier -eq $Tier -and $old.sourceDir -eq $SourceDir) { $state.entries = @($old.entries) }
    } catch { }
}
$entries = @{}
foreach ($e in @($state.entries)) { if ($e -and $e.source) { $entries[[string]$e.source] = $e } }
function Save-State {
    $state.updatedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $state.entries = @($entries.Values | Sort-Object source)
    $state.done = @($entries.Values | Where-Object { $_.status -eq 'done' }).Count
    $state.failed = @($entries.Values | Where-Object { $_.status -eq 'failed' }).Count
    $state.skipped = @($entries.Values | Where-Object { $_.status -eq 'skipped' }).Count
    $tmp = $stateFile + '.tmp'
    ($state | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $stateFile -Force
    ($state | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $manifestFile -Encoding UTF8
}
$idx = 0
foreach ($f in $files) {
    $idx++
    $outFile = Join-Path $OutDir ($f.BaseName + $suffix)
    $state.active = $f.Name
    if ($WaitForQueue) { Wait-QueueIdle | Out-Null }
    $skip = $false
    if (-not $Force -and (Test-Path -LiteralPath $outFile)) {
        $oi = Get-Item -LiteralPath $outFile
        if ($oi.Length -gt 1000000 -and $oi.LastWriteTimeUtc -ge $f.LastWriteTimeUtc) { $skip = $true }
    }
    if ($skip) {
        Write-Log ('[' + $idx + '/' + $files.Count + '] SKIP ' + $f.Name + ' (已生成且比源新)')
        $entries[[string]$f.FullName] = [ordered]@{ source=$f.FullName; file=$f.Name; output=$outFile; status='skipped'; bytes=(Get-Item -LiteralPath $outFile).Length; at=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
        Save-State; continue
    }
    Write-Log ('[' + $idx + '/' + $files.Count + '] START ' + $f.Name + ' (' + [math]::Round($f.Length/1MB,1) + 'MB)')
    $t0 = Get-Date
    $errFile = Join-Path $OutDir ('_err_' + $PID + '.tmp')
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $tool -Video $f.FullName -Tier $Tier -OutDir $OutDir -Json 2>$errFile
    $rc = $LASTEXITCODE
    $errText = ''; if (Test-Path -LiteralPath $errFile) { $errText = (Get-Content -LiteralPath $errFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue); Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
    $sec = [int]((Get-Date) - $t0).TotalSeconds
    if ($rc -eq 0 -and (Test-Path -LiteralPath $outFile)) {
        $len = (Get-Item -LiteralPath $outFile).Length
        Write-Log ('[' + $idx + '/' + $files.Count + '] DONE ' + $f.Name + ' -> ' + [IO.Path]::GetFileName($outFile) + ' ' + [math]::Round($len/1MB,1) + 'MB ' + $sec + 's')
        $entries[[string]$f.FullName] = [ordered]@{ source=$f.FullName; file=$f.Name; output=$outFile; status='done'; bytes=$len; sec=$sec; at=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    } else {
        $msg = ([string]$errText + ' ' + [string]$out).Trim(); if ($msg.Length -gt 400) { $msg = $msg.Substring($msg.Length - 400) }
        Write-Log ('[' + $idx + '/' + $files.Count + '] FAIL ' + $f.Name + ' rc=' + $rc + ' sec=' + $sec + ' ' + $msg.Replace("`r",' ').Replace("`n",' '))
        $entries[[string]$f.FullName] = [ordered]@{ source=$f.FullName; file=$f.Name; output=$outFile; status='failed'; rc=$rc; sec=$sec; error=$msg; at=(Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    }
    Save-State
}
$state.active = ''; Save-State
$summary = ('BATCH FINISHED total=' + $files.Count + ' done=' + $state.done + ' skipped=' + $state.skipped + ' failed=' + $state.failed)
Write-Log $summary
($summary + ' at ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) | Set-Content -LiteralPath $doneFile -Encoding UTF8