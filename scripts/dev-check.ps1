#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Root = '',
    [switch]$Ci,
    [switch]$SkipAnalyzer,
    [switch]$SkipTests
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$Root = (Resolve-Path -LiteralPath $Root).Path
$failures = New-Object System.Collections.Generic.List[string]
function Pass([string]$name) { Write-Host ("[PASS] " + $name) -ForegroundColor Green }
function Fail([string]$name, [string]$detail) { $failures.Add($name + ': ' + $detail) | Out-Null; Write-Host ("[FAIL] " + $name + " -> " + $detail) -ForegroundColor Red }
function Test-RootFile([string]$rel) {
    $p = Join-Path $Root $rel
    if (Test-Path -LiteralPath $p) { Pass ("file exists: " + $rel) } else { Fail ("file exists: " + $rel) "缺少文件" }
}

Write-Host "== Chair dev-check ==" -ForegroundColor Cyan
Write-Host ("root: " + $Root)
Write-Host ("powershell: " + $PSVersionTable.PSVersion.ToString())

# 1) 基线文件与版本号
foreach ($rel in 'VERSION', 'README.md', 'CHANGELOG.md', '.gitignore', '.gitattributes', 'lib\ChairVersion.ps1', 'scripts\dev-check.ps1') { Test-RootFile $rel }
$semverPath = Join-Path $Root 'lib\ChairVersion.ps1'
$versionText = ''
if (Test-Path -LiteralPath $semverPath) { . $semverPath }
if (Test-Path -LiteralPath (Join-Path $Root 'VERSION')) {
    $versionText = (Get-Content -LiteralPath (Join-Path $Root 'VERSION') -Raw -Encoding UTF8).Trim()
    try {
        $parsed = ConvertTo-ChairSemVer -Version $versionText
        Pass ("VERSION valid SemVer: " + $parsed.Normalized)
        $clPath = Join-Path $Root 'CHANGELOG.md'
        if (Test-Path -LiteralPath $clPath) {
            $cl = Get-Content -LiteralPath $clPath -Raw -Encoding UTF8
            if ($cl -match ("(?m)^## \[" + [regex]::Escape($versionText) + "\]")) { Pass ("CHANGELOG has section [" + $versionText + "]") }
            else { Fail 'CHANGELOG section' ("CHANGELOG.md 缺少 [" + $versionText + "] 小节") }
        }
    } catch { Fail 'VERSION valid SemVer' $_.Exception.Message }
}

# 2) 所有受检 PowerShell 脚本：UTF-8 BOM + Parser 0 错误
$psFiles = New-Object System.Collections.Generic.List[System.IO.FileInfo]
Get-ChildItem -LiteralPath $Root -Filter '*.ps1' -File -ErrorAction SilentlyContinue | ForEach-Object { $psFiles.Add($_) }
foreach ($sub in 'lib', 'scripts', 'tests') {
    $dir = Join-Path $Root $sub
    if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -Filter '*.ps1' -File -Recurse -ErrorAction SilentlyContinue | ForEach-Object { $psFiles.Add($_) } }
}
$bomBad = @(); $parseBad = @()
foreach ($f in $psFiles) {
    $bytes = [IO.File]::ReadAllBytes($f.FullName)
    if (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) { $bomBad += $f.FullName }
    $errs = $null; $toks = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$toks, [ref]$errs)
    if (@($errs).Count -gt 0) { $parseBad += ($f.FullName + ' :: ' + ([string]::Join('; ', @($errs | Select-Object -First 2 | ForEach-Object { $_.Message })))) }
}
if ($bomBad.Count -eq 0) { Pass ("UTF-8 BOM: " + $psFiles.Count + " scripts") } else { Fail 'UTF-8 BOM' ($bomBad -join '; ') }
if ($parseBad.Count -eq 0) { Pass ("PowerShell Parser: " + $psFiles.Count + " scripts, 0 errors") } else { Fail 'PowerShell Parser' ($parseBad -join '; ') }

# 3) PSScriptAnalyzer（可选；Error 级别阻断，Warning 只统计）
if (-not $SkipAnalyzer) {
    try {
        Import-Module PSScriptAnalyzer -ErrorAction Stop
        $anErrors = @(); $anWarnings = 0
        foreach ($f in $psFiles) {
            $res = @(Invoke-ScriptAnalyzer -Path $f.FullName -ErrorAction Stop)
            foreach ($r in $res) {
                if ($r.Severity -eq 'Error') { $anErrors += ($f.Name + ':' + $r.Line + ' ' + $r.RuleName + ' ' + $r.Message) }
                elseif ($r.Severity -eq 'Warning') { $anWarnings++ }
            }
        }
        if ($anErrors.Count -eq 0) { Pass ("PSScriptAnalyzer: 0 errors; warnings=" + $anWarnings + " (informational)") } else { Fail 'PSScriptAnalyzer errors' ($anErrors[0..([math]::Min($anErrors.Count - 1, 4))] -join '; ') }
    } catch {
        Fail 'PSScriptAnalyzer' ("未安装或运行失败: " + $_.Exception.Message + "；可执行 Install-Module PSScriptAnalyzer -Scope CurrentUser -Force 或加 -SkipAnalyzer")
    }
} else { Write-Host '[SKIP] PSScriptAnalyzer (-SkipAnalyzer)' -ForegroundColor Yellow }

# 4) Pester 测试
if (-not $SkipTests) {
    $testsDir = Join-Path $Root 'tests'
    try {
        Import-Module Pester -MinimumVersion 5.0 -ErrorAction Stop
        $result = Invoke-Pester -Path $testsDir -Output Detailed -PassThru
        if ($result.FailedCount -eq 0 -and $result.PassedCount -gt 0) { Pass ("Pester: passed=" + $result.PassedCount + " failed=0 skipped=" + $result.SkippedCount) }
        else { Fail 'Pester' ("passed=" + $result.PassedCount + " failed=" + $result.FailedCount + " skipped=" + $result.SkippedCount) }
    } catch { Fail 'Pester' ("运行失败（需要 Pester 5+）: " + $_.Exception.Message) }
} else { Write-Host '[SKIP] Pester (-SkipTests)' -ForegroundColor Yellow }

Write-Host ""
if ($failures.Count -eq 0) {
    Write-Host ("DEV-CHECK OK (version " + $versionText + ")") -ForegroundColor Green
    exit 0
} else {
    Write-Host ("DEV-CHECK FAILED (" + $failures.Count + "):") -ForegroundColor Red
    foreach ($x in $failures) { Write-Host (" - " + $x) -ForegroundColor Red }
    exit 1
}
