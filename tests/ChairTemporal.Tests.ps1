BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    . (Join-Path $script:repoRoot 'lib\ChairTemporal.ps1')
}
Describe 'ChairTemporal 重复/保持帧判定' {
    It '只把高 SSIM 且帧差极小的相邻帧判为保持帧' {
        $ssim = @(1.0, 0.9981, 0.9978, 0.9995, 0.9999)
        $ymax = @(0, 127, 3, 0, 40)
        $yavg = @(0.0, 0.2, 0.1, 0.0, 0.5)
        $pairs = @(Find-ChairHoldPairs -Ssim $ssim -YMax $ymax -YAvg $yavg -MinSsim 0.998 -MaxDiff 12 -MaxAvgDiff 2.0)
        $pairs.Count | Should -Be 2
        $pairs[0] | Should -Be 1
        $pairs[1] | Should -Be 4
    }
    It '阈值边界包含在命中内，且长度不一致时按较短数组截断' {
        $pairs = @(Find-ChairHoldPairs -Ssim @(0.998, 0.5) -YMax @(12) -YAvg @(0.0, 9.9) -MinSsim 0.998 -MaxDiff 12 -MaxAvgDiff 2.0)
        $pairs.Count | Should -Be 1
        $pairs[0] | Should -Be 1
    }
    It '平均帧差超过上限或 SSIM 低于阈值时不命中' {
        $pairs = @(Find-ChairHoldPairs -Ssim @(0.9999, 0.9979) -YMax @(2, 0) -YAvg @(2.01, 0.0) -MinSsim 0.998 -MaxDiff 12 -MaxAvgDiff 2.0)
        $pairs.Count | Should -Be 0
    }
    It '有损压缩造成的近完全一致静帧（SSIM~0.99999、小边缘噪声）判为保持帧，超过放宽边界仍拒绝' {
        $pairs = @(Find-ChairHoldPairs -Ssim @(0.999995, 0.99999, 0.9999, 0.9999) -YMax @(16, 25, 30, 33) -YAvg @(0.004, 0.009, 0.06, 0.01) -MinSsim 0.998 -MaxDiff 12 -MaxAvgDiff 2.0)
        $pairs.Count | Should -Be 2
        $pairs[0] | Should -Be 1
        $pairs[1] | Should -Be 2
    }
}
Describe 'ChairTemporal 输出帧替换映射' {
    It '30→120（x4）：保持帧区间只替换中间 3 帧并取最近源帧' {
        $repl = @(Get-ChairTemporalReplacements -PairIndices @(2) -SrcFrames 5 -TargetFrames 20 -Ratio 4.0 -Pick nearest)
        $repl.Count | Should -Be 3
        ($repl | ForEach-Object { "$($_.OutputIndex)->$($_.SourceFrame)" }) -join ',' | Should -Be '6->2,7->3,8->3'
    }
    It '50→120（x2.4）非整数倍率：区间边界与 tie 取后一源帧' {
        $repl = @(Get-ChairTemporalReplacements -PairIndices @(3) -SrcFrames 25 -TargetFrames 60 -Ratio 2.4 -Pick nearest)
        $repl.Count | Should -Be 3
        ($repl | ForEach-Object { "$($_.OutputIndex)->$($_.SourceFrame)" }) -join ',' | Should -Be '6->3,7->4,8->4'
    }
    It '支持 previous/next 策略，越界索引跳过且重复索引只处理一次' {
        $prev = @(Get-ChairTemporalReplacements -PairIndices @(2, 2, 0, 9) -SrcFrames 5 -TargetFrames 20 -Ratio 4.0 -Pick previous)
        ($prev | ForEach-Object { "$($_.OutputIndex)->$($_.SourceFrame)" }) -join ',' | Should -Be '6->2,7->2,8->2'
        $next = @(Get-ChairTemporalReplacements -PairIndices @(2) -SrcFrames 5 -TargetFrames 20 -Ratio 4.0 -Pick next)
        ($next | ForEach-Object { "$($_.OutputIndex)->$($_.SourceFrame)" }) -join ',' | Should -Be '6->3,7->3,8->3'
    }
    It '无命中或 Ratio=1 时返回空集' {
        @(Get-ChairTemporalReplacements -PairIndices @() -SrcFrames 5 -TargetFrames 5 -Ratio 1.0).Count | Should -Be 0
        @(Get-ChairTemporalReplacements -PairIndices @(2) -SrcFrames 5 -TargetFrames 5 -Ratio 1.0).Count | Should -Be 0
    }
}

Describe '硬切 CutFix 等时长映射（回归）' {
    It '24→120fps 硬切 idx=114：跨切点 4 个插值帧全取前一源帧 114，不提前显示 115' {
        $r = @(Get-ChairTemporalReplacements -PairIndices @(114) -SrcFrames 200 -TargetFrames 1000 -Ratio 5.0 -Pick previous)
        ($r | ForEach-Object { "$($_.OutputIndex)->$($_.SourceFrame)" }) -join ',' | Should -Be '567->114,568->114,569->114,570->114'
    }
    It '30→120fps 硬切 idx=3：跨切点 3 个插值帧全取前一源帧 3' {
        $r = @(Get-ChairTemporalReplacements -PairIndices @(3) -SrcFrames 5 -TargetFrames 20 -Ratio 4.0 -Pick previous)
        ($r | ForEach-Object { "$($_.OutputIndex)->$($_.SourceFrame)" }) -join ',' | Should -Be '10->3,11->3,12->3'
    }
}