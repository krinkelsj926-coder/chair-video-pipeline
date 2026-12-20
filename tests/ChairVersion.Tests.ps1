BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:repoRoot 'lib\ChairVersion.ps1')
    $script:fixture = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures\semver_cases.json') -Raw -Encoding UTF8 | ConvertFrom-Json
}

Describe 'ConvertTo-ChairSemVer' {
    It '解析合法版本号（含预发布/构建元数据）' {
        foreach ($case in $script:fixture.valid) {
            $v = ConvertTo-ChairSemVer -Version $case.version
            $v.Major | Should -Be ([long]$case.major) -Because $case.version
            $v.Minor | Should -Be ([long]$case.minor) -Because $case.version
            $v.Patch | Should -Be ([long]$case.patch) -Because $case.version
            ($v.Prerelease -join '.') | Should -Be (($case.prerelease -join '.')) -Because $case.version
            $v.BuildMetadata | Should -Be ([string]$case.build) -Because $case.version
        }
    }
    It '拒绝非法版本号' {
        foreach ($bad in $script:fixture.invalid) {
            { ConvertTo-ChairSemVer -Version $bad } | Should -Throw -Because ("bad=[" + $bad + "]")
        }
    }
}

Describe 'Compare-ChairSemVer' {
    It '按 SemVer 2.0.0 优先级排序' {
        $list = @($script:fixture.ordered)
        for ($i = 0; $i -lt $list.Count; $i++) {
            (Compare-ChairSemVer -Left $list[$i] -Right $list[$i]) | Should -Be 0
            for ($j = $i + 1; $j -lt $list.Count; $j++) {
                (Compare-ChairSemVer -Left $list[$i] -Right $list[$j]) | Should -Be -1 -Because ("$($list[$i]) < $($list[$j])")
                (Compare-ChairSemVer -Left $list[$j] -Right $list[$i]) | Should -Be 1 -Because ("$($list[$j]) > $($list[$i])")
            }
        }
    }
    It '构建元数据不参与优先级；相同优先级返回 0' {
        foreach ($pair in $script:fixture.equal) {
            (Compare-ChairSemVer -Left $pair[0] -Right $pair[1]) | Should -Be 0
            (Compare-ChairSemVer -Left $pair[1] -Right $pair[0]) | Should -Be 0
        }
    }
    It '数字标识按数值比较，且低于字母数字标识' {
        (Compare-ChairSemVer -Left '1.0.0-beta.2' -Right '1.0.0-beta.11') | Should -Be -1
        (Compare-ChairSemVer -Left '1.0.0-1' -Right '1.0.0-alpha') | Should -Be -1
        (Compare-ChairSemVer -Left '1.0.0-999999999999999999999999' -Right '1.0.0-1000000000000000000000000') | Should -Be -1
    }
}

Describe 'Test-ChairVersionNewer' {
    It '只在 Candidate 优先级更高时返回 True' {
        foreach ($pair in $script:fixture.newer) {
            (Test-ChairVersionNewer -Candidate $pair[0] -Current $pair[1]) | Should -BeTrue -Because ("$($pair[0]) > $($pair[1])")
            (Test-ChairVersionNewer -Candidate $pair[1] -Current $pair[0]) | Should -BeFalse -Because ("$($pair[1]) < $($pair[0])")
        }
        (Test-ChairVersionNewer -Candidate '1.0.0+b2' -Current '1.0.0+b1') | Should -BeFalse
    }
}
