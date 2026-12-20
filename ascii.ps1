param(
    [Parameter(Mandatory=$true)][string]$Source,
    [string]$Output = '',
    [int]$Cols = 320,
    [string]$Res = '2560x1440',
    [int]$Fps = 30
)

$ErrorActionPreference = 'Continue'
$ChairRoot = Split-Path -Parent $PSCommandPath
$AsciiDir = Join-Path $ChairRoot 'ascii'
$Bash = Join-Path $AsciiDir 'msys64\usr\bin\bash.exe'

function Say($m) {
    Write-Host ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m)
}

if (-not (Test-Path -LiteralPath $Bash)) {
    Say "找不到 bash.exe: $Bash"
    exit 1
}
if (-not (Test-Path -LiteralPath $Source)) {
    Say "找不到输入: $Source"
    exit 1
}

if ([string]::IsNullOrWhiteSpace($Output)) {
    $dir = Split-Path -Parent $Source
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Source)
    $Output = Join-Path $dir ($base + '_ascii.mp4')
}

$spec = "$Res@$Fps"
Say "源: $Source"
Say "输出: $Output"
Say "参数: $Cols 列 / $spec"

# 动态生成 sh 脚本（参数化，参照 convert.sh 但接受位置参数）
$shPath = Join-Path $ChairRoot '_ascii_run.sh'
# 便携 ffmpeg 路径转成 MSYS 风格（如 D:\X Y -> /d/X Y）
$rootPosix = '/' + $ChairRoot.Substring(0,1).ToLower() + (($ChairRoot.Substring(2) -replace '\\','/'))
$ffPosix = $rootPosix + '/tools/ffmpeg'
$shBody = @'
#!/bin/bash
# 由 ascii.ps1 调用：$1=输入 $2=输出 $3=列数 $4=分辨率@帧率
set -u
export PATH="__FFDIR__:/usr/bin:/bin:$PATH"
src=$(cygpath -u "$1") || exit 1
dst=$(cygpath -u "$2") || exit 1
exec miku "$src" "$dst" "$3" "$4"
'@
$shBody = $shBody.Replace('__FFDIR__', $ffPosix)
[System.IO.File]::WriteAllText($shPath, ($shBody -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))

# 关键：必须用 bash -l（登录 shell），非登录 shell 下 miku 探测 ffprobe 会失败
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $Bash
$psi.Arguments = '-l "{0}" "{1}" "{2}" {3} {4}' -f $shPath, $Source, $Output, $Cols, $spec
$psi.WorkingDirectory = $AsciiDir
$psi.UseShellExecute = $false
# 清理调用方继承的环境变量：某些宿主变量会让 miku 的探测失败（Invalid argument）
$psi.EnvironmentVariables.Clear()
foreach ($k in @('SystemRoot','windir','ComSpec','TEMP','TMP','USERPROFILE','APPDATA','LOCALAPPDATA','SystemDrive','ProgramFiles','ProgramFiles(x86)','CommonProgramFiles','NUMBER_OF_PROCESSORS','PROCESSOR_ARCHITECTURE','OS','PATHEXT')) {
    $v = [Environment]::GetEnvironmentVariable($k)
    if ($v) { $psi.EnvironmentVariables[$k] = $v }
}
$psi.EnvironmentVariables['PATH'] = "$env:SystemRoot\System32;$env:SystemRoot"
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.CreateNoWindow = $true
$psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
$psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

$p = [System.Diagnostics.Process]::Start($psi)
$start = Get-Date
while (-not $p.HasExited) {
    $line = $p.StandardOutput.ReadLine()
    if ($null -ne $line) {
        if ($line.Trim()) { Say ('  ' + $line.Trim()) }
    } else {
        Start-Sleep -Milliseconds 200
    }
    if (((Get-Date) - $start).TotalSeconds -gt 7200) {
        Say '超时（2 小时），强制结束'
        try { $p.Kill() } catch {}
        break
    }
}
$p.WaitForExit()
$err = $p.StandardError.ReadToEnd()
$elapsed = ((Get-Date) - $start).TotalSeconds

Say ('完成，exit={0}，耗时 {1:N0} 秒' -f $p.ExitCode, $elapsed)
if ($err) { $et = ([string]$err).Trim(); if ($et) { Say ('stderr: ' + $et) } }
if (Test-Path -LiteralPath $Output) {
    $sz = (Get-Item -LiteralPath $Output).Length
    Say ('产物: {0:N1} MB' -f ($sz / 1MB))
    try { Start-Process explorer.exe "/select,`"$Output`"" } catch {}
} else {
    Say '产物未生成'
    exit 1
}
