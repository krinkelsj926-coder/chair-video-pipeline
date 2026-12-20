BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:repoRoot 'lib\ChairVersion.ps1')
    $script:versionText = (Get-Content -LiteralPath (Join-Path $script:repoRoot 'VERSION') -Raw -Encoding UTF8).Trim()
}

Describe '仓库基线' {
    It 'VERSION 是合法 SemVer 且 CHANGELOG 有对应小节' {
        $v = ConvertTo-ChairSemVer -Version $script:versionText
        $v.Normalized | Should -Be $script:versionText
        $log = Get-Content -LiteralPath (Join-Path $script:repoRoot 'CHANGELOG.md') -Raw -Encoding UTF8
        $log | Should -Match ("(?m)^## \[" + [regex]::Escape($script:versionText) + "\]")
    }
    It '必要工程文件存在' {
        foreach ($rel in 'VERSION', 'README.md', 'CHANGELOG.md', '.gitignore', '.gitattributes', 'scripts\dev-check.ps1', 'lib\ChairVersion.ps1') {
            (Test-Path -LiteralPath (Join-Path $script:repoRoot $rel)) | Should -BeTrue -Because $rel
        }
    }
    It '根目录 PowerShell 脚本全部带 UTF-8 BOM 且语法解析 0 错误' {
        $files = @(Get-ChildItem -LiteralPath $script:repoRoot -Filter '*.ps1' -File)
        $files.Count | Should -BeGreaterThan 20
        foreach ($f in $files) {
            $bytes = [IO.File]::ReadAllBytes($f.FullName)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeTrue -Because ("BOM: " + $f.Name)
            $errs = $null; $toks = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$toks, [ref]$errs)
            @($errs).Count | Should -Be 0 -Because ("Parser: " + $f.Name)
        }
    }
}
