#requires -Version 5.1
# Chair SemVer 2.0.0 解析与优先级比较（P0 基线，供后续更新器使用）
# 规范：https://semver.org/spec/v2.0.0.html
function ConvertTo-ChairSemVer {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Version)
    if ($null -eq $Version) { throw "版本号不能为空" }
    if ($Version -cne $Version.Trim()) { throw "无效的 SemVer 版本号: 前后不能带空白" }
    $pattern = '^(?<major>0|[1-9][0-9]*)\.(?<minor>0|[1-9][0-9]*)\.(?<patch>0|[1-9][0-9]*)(?:-(?<pre>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+(?<build>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$'
    $m = [regex]::Match($Version, $pattern)
    if (-not $m.Success) { throw "无效的 SemVer 版本号: '$Version'（需要 MAJOR.MINOR.PATCH，可带 -预发布 和 +构建元数据）" }
    $pre = @()
    if ($m.Groups['pre'].Success) {
        foreach ($id in $m.Groups['pre'].Value.Split('.')) {
            if ($id -match '^[0-9]+$' -and $id.Length -gt 1 -and $id.StartsWith('0')) { throw "无效的 SemVer 版本号: 预发布数字标识不能有前导零 ('$Version')" }
            $pre += $id
        }
    }
    $major = 0L; $minor = 0L; $patch = 0L
    try {
        $major = [long]::Parse($m.Groups['major'].Value)
        $minor = [long]::Parse($m.Groups['minor'].Value)
        $patch = [long]::Parse($m.Groups['patch'].Value)
    } catch { throw "无效的 SemVer 版本号: 数字超出 Int64 范围 ('$Version')" }
    [pscustomobject]@{
        Major = $major; Minor = $minor; Patch = $patch
        Prerelease = [string[]]$pre
        BuildMetadata = $(if ($m.Groups['build'].Success) { $m.Groups['build'].Value } else { '' })
        Normalized = $Version
    }
}
function Compare-ChairSemVer {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Left, [Parameter(Mandatory = $true)][string]$Right)
    $a = ConvertTo-ChairSemVer -Version $Left
    $b = ConvertTo-ChairSemVer -Version $Right
    foreach ($k in 'Major', 'Minor', 'Patch') {
        if ($a.$k -lt $b.$k) { return -1 }
        if ($a.$k -gt $b.$k) { return 1 }
    }
    $la = @($a.Prerelease); $lb = @($b.Prerelease)
    if ($la.Count -eq 0 -and $lb.Count -eq 0) { return 0 }
    if ($la.Count -eq 0) { return 1 }
    if ($lb.Count -eq 0) { return -1 }
    $n = [math]::Max($la.Count, $lb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        if ($i -ge $la.Count) { return -1 }
        if ($i -ge $lb.Count) { return 1 }
        $x = [string]$la[$i]; $y = [string]$lb[$i]
        if ($x -ceq $y) { continue }
        $xn = $x -match '^[0-9]+$'; $yn = $y -match '^[0-9]+$'
        if ($xn -and $yn) {
            $bx = [System.Numerics.BigInteger]::Parse($x); $by = [System.Numerics.BigInteger]::Parse($y)
            if ($bx -lt $by) { return -1 } else { return 1 }
        }
        if ($xn) { return -1 }
        if ($yn) { return 1 }
        return [math]::Sign([string]::CompareOrdinal($x, $y))
    }
    return 0
}
function Test-ChairVersionNewer {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Candidate, [Parameter(Mandatory = $true)][string]$Current)
    return ((Compare-ChairSemVer -Left $Candidate -Right $Current) -gt 0)
}
