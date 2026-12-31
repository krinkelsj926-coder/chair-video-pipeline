#requires -Version 5.1
# ChairTemporal.ps1 - 纯函数：重复/保持帧判定与时间线替换映射
# 供 ve.ps1 的 cutfix/holdfix 阶段及 Pester 测试共用（不依赖外部模块）

function Find-ChairHoldPairs {
    param(
        [double[]]$Ssim = @(),
        [int[]]$YMax = @(),
        [double[]]$YAvg = @(),
        [double]$MinSsim = 0.998,
        [double]$MaxDiff = 12.0,
        [double]$MaxAvgDiff = 2.0
    )
    $pairs = New-Object System.Collections.Generic.List[int]
    $n = [math]::Min($Ssim.Count, $YMax.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $s = [double]$Ssim[$i]
        $ym = [double]$YMax[$i]
        $ya = 0.0
        if ($YAvg.Count -gt $i) { $ya = [double]$YAvg[$i] }
        # 常规保持帧：SSIM 高且最大帧差、平均帧差都小
        $regular = ($s -ge $MinSsim) -and ($ym -le $MaxDiff) -and ($ya -le $MaxAvgDiff)
        # 近完全一致：有损压缩会让同一静帧的 I/P 帧之间出现极少量边缘噪声
        # （实测 SSIM~0.99999、YMAX 16~25、YAVG<0.01）。只有 SSIM 极近 1、
        # 平均帧差 <0.05 且最大帧差 <=32 才放宽；有实际物体运动时 YMAX 通常 >100。
        $near = ($s -ge [math]::Max($MinSsim, 0.9999)) -and ($ym -le 32) -and ($ya -le 0.05)
        if (-not ($regular -or $near)) { continue }
        $pairs.Add($i + 1)
    }
    return @($pairs.ToArray())
}

function Get-ChairTemporalReplacements {
    param(
        [int[]]$PairIndices = @(),
        [int]$SrcFrames = 0,
        [int]$TargetFrames = 0,
        [double]$Ratio = 1.0,
        [ValidateSet('nearest','previous','next')][string]$Pick = 'nearest'
    )
    $list = New-Object System.Collections.Generic.List[object]
    if ($null -eq $PairIndices -or $PairIndices.Count -eq 0 -or $SrcFrames -lt 2 -or $TargetFrames -lt 1 -or $Ratio -le 0) {
        return @()
    }
    $uniq = @($PairIndices | Sort-Object -Unique)
    foreach ($idxRaw in $uniq) {
        $idx = [int]$idxRaw
        if ($idx -lt 1 -or $idx -ge $SrcFrames) { continue }
        $gStart = [int][math]::Floor(($idx - 1) * $Ratio) + 1
        $gEnd = [int][math]::Ceiling($idx * $Ratio)
        if ($gStart -lt 1) { $gStart = 1 }
        if ($gEnd -gt $TargetFrames) { $gEnd = $TargetFrames }
        for ($g = $gStart; $g -le $gEnd; $g++) {
            $x = ($g - 1) / $Ratio
            if ($x -le ($idx - 1) -or $x -ge $idx) { continue }
            $frac = $x - ($idx - 1)
            if ($frac -lt 0.001 -or $frac -gt 0.999) { continue }
            $pickIdx = $idx
            switch ($Pick) {
                'previous' { $pickIdx = $idx }
                'next' { $pickIdx = $idx + 1 }
                default { if ($frac -lt 0.5) { $pickIdx = $idx } else { $pickIdx = $idx + 1 } }
            }
            $list.Add([pscustomobject]@{ OutputIndex = [int]$g; SourceFrame = [int]$pickIdx })
        }
    }
    return @($list.ToArray())
}
