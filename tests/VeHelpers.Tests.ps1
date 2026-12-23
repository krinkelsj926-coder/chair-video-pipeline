BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $script:vePath = Join-Path $script:repoRoot 've.ps1'
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:vePath, [ref]$tokens, [ref]$errors)
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-JpegFile' }, $true)
    if (-not $fn) { throw 've.ps1 中找不到 Test-JpegFile' }
    . ([scriptblock]::Create($fn.Extent.Text))
    $script:ChairJpegReady = $false
    $script:tmp = Join-Path ([IO.Path]::GetTempPath()) ('chair-jpeg-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:tmp -Force | Out-Null
}
AfterAll {
    if ($script:tmp -and (Test-Path -LiteralPath $script:tmp)) { Remove-Item -LiteralPath $script:tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
Describe 've.ps1 Test-JpegFile (JPEG sanity check)' {
    It '空文件/过短文件/不存在文件判为无效' {
        $empty = Join-Path $script:tmp 'zero.jpg'; [IO.File]::WriteAllBytes($empty, [byte[]]@())
        $short = Join-Path $script:tmp 'short.jpg'; [IO.File]::WriteAllBytes($short, [byte[]](0xFF,0xD8,0xFF,0xD9))
        Test-JpegFile -Path $empty | Should -BeFalse
        Test-JpegFile -Path $short | Should -BeFalse
        Test-JpegFile -Path (Join-Path $script:tmp 'not-exist.jpg') | Should -BeFalse
    }
    It '256-4095 字节时校验 SOI/EOI 头尾' {
        $good = Join-Path $script:tmp 'good512.jpg'
        $bytes = New-Object byte[] 512; $bytes[0]=0xFF; $bytes[1]=0xD8; $bytes[510]=0xFF; $bytes[511]=0xD9
        [IO.File]::WriteAllBytes($good, $bytes)
        Test-JpegFile -Path $good | Should -BeTrue
        $badHead = Join-Path $script:tmp 'badhead.jpg'; $b2 = [byte[]]$bytes.Clone(); $b2[0]=0x00; [IO.File]::WriteAllBytes($badHead, $b2)
        Test-JpegFile -Path $badHead | Should -BeFalse
        $badTail = Join-Path $script:tmp 'badtail.jpg'; $b3 = [byte[]]$bytes.Clone(); $b3[511]=0x00; [IO.File]::WriteAllBytes($badTail, $b3)
        Test-JpegFile -Path $badTail | Should -BeFalse
    }
    It '>=4096 字节走快速路径（避免续跑时逐块重读大文件）' {
        $big = Join-Path $script:tmp 'big.bin'; [IO.File]::WriteAllBytes($big, (New-Object byte[] 4096))
        Test-JpegFile -Path $big | Should -BeTrue
    }
}