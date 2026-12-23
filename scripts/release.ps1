param(
    [string]$Root = '',
    [string]$OutDir = '',
    [switch]$SkipTests,
    [switch]$Force,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$Root = (Resolve-Path -LiteralPath $Root).Path
if (-not $OutDir) { $OutDir = Join-Path $Root 'dist' }
. (Join-Path $Root 'lib\ChairVersion.ps1')
$versionText = (Get-Content -LiteralPath (Join-Path $Root 'VERSION') -Raw -Encoding UTF8).Trim()
$v = ConvertTo-ChairSemVer -Version $versionText
$changelog = Get-Content -LiteralPath (Join-Path $Root 'CHANGELOG.md') -Raw -Encoding UTF8
if ($changelog -notmatch ('(?m)^## \[' + [regex]::Escape($versionText) + '\]')) { throw ('CHANGELOG.md 缺少当前版本 [' + $versionText + '] 小节') }
if (-not $SkipTests) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'scripts\dev-check.ps1') -Ci -SkipAnalyzer | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'dev-check 失败，拒绝打包发布' }
}
$artifact = 'Chair-' + $versionText + '.zip'
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$zipPath = Join-Path $OutDir $artifact
if ((Test-Path -LiteralPath $zipPath) -and -not $Force) { throw ('发布包已存在: ' + $zipPath + '（使用 -Force 覆盖）') }
$stage = Join-Path $env:TEMP ('chair_release_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage -Force | Out-Null
try {
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('VERSION','README.md','CHANGELOG.md','.gitattributes','.gitignore')) {
        $p = Join-Path $Root $name; if (Test-Path -LiteralPath $p -PathType Leaf) { $files.Add($name) }
    }
    Get-ChildItem -LiteralPath $Root -File | Where-Object { $_.Extension -in '.ps1','.py','.bat','.vbs' } | ForEach-Object { $files.Add($_.Name) }
    foreach ($dirName in @('lib','scripts','tests','assets')) {
        $d = Join-Path $Root $dirName; if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
        Get-ChildItem -LiteralPath $d -Recurse -File | Where-Object { $_.FullName -notmatch '__pycache__|\.pyc$|\.log$' } | ForEach-Object { $relPath = $_.FullName.Substring($Root.Length).TrimStart('\','/').Replace('\','/'); $files.Add($relPath) }
    }
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($rel in ($files | Sort-Object -Unique)) {
        $src = Join-Path $Root ($rel.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw ('缺少发布文件: ' + $rel) }
        $dst = Join-Path $stage ($rel.Replace('/', '\'))
        $parent = Split-Path -Parent $dst; if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $src -Destination $dst -Force
        $h = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash.ToLowerInvariant()
        $entries.Add([ordered]@{ path = $rel; sha256 = $h; bytes = (Get-Item -LiteralPath $dst).Length })
    }
    $gitExe = (Get-Command git -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source); if (-not $gitExe -and (Test-Path 'C:\Program Files\Git\cmd\git.exe')) { $gitExe = 'C:\Program Files\Git\cmd\git.exe' }; if (-not $gitExe -and (Test-Path 'C:\Program Files\Git\bin\git.exe')) { $gitExe = 'C:\Program Files\Git\bin\git.exe' }; $commit = ''; if ($gitExe) { $commit = ((& $gitExe -C $Root rev-parse HEAD 2>$null) | Out-String).Trim() }
    $manifest = [ordered]@{
        schema = 'chair.release.manifest.v1'
        name = 'Chair'
        version = $versionText
        generatedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        artifact = $artifact
        sourceCommit = $commit
        componentsNote = '核心脚本/文档/测试/素材包；tools、ascii、输出、gui_settings.json 等本机组件与用户数据不包含在包内，更新时保留目标机现有文件。'
        files = $entries
    }
    $manifestPath = Join-Path $stage 'manifest.json'
    $manifestText = ($manifest | ConvertTo-Json -Depth 8)
    [IO.File]::WriteAllText($manifestPath, $manifestText, (New-Object System.Text.UTF8Encoding($false)))
    $manifestHash = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($stage, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    $zipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $sidecar = Join-Path $OutDir ('Chair-' + $versionText + '.manifest.json')
    Copy-Item -LiteralPath $manifestPath -Destination $sidecar -Force
    [IO.File]::WriteAllText(($sidecar + '.sha256'), ($manifestHash + '  ' + [IO.Path]::GetFileName($sidecar) + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    $result = [ordered]@{ schema='chair.release.v1'; version=$versionText; artifact=$artifact; zip=$zipPath; zipSha256=$zipHash; zipBytes=(Get-Item -LiteralPath $zipPath).Length; manifest=$sidecar; manifestSha256=$manifestHash; fileCount=$entries.Count; commit=$commit }
    if ($Json) { $result | ConvertTo-Json -Depth 6 } else { 'RELEASE OK version=' + $versionText + ' files=' + $entries.Count + ' zip=' + $zipPath }
    exit 0
} finally {
    if ($stage -and (Test-Path -LiteralPath $stage)) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
}