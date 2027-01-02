BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    function Get-Source([string]$rel) { Get-Content -LiteralPath (Join-Path $script:repoRoot $rel) -Raw -Encoding UTF8 }
    $script:ve = Get-Source 've.ps1'
    $script:gui = Get-Source 'gui.ps1'
    $script:auto = Get-Source 'auto_shortest_first.ps1'
}
Describe '关键修复静态契约（回归护栏）' {
    It 've.ps1 起始偏移使用 1/90000 整数 ticks，而非会被 1/60 时基截断的写法' {
        $script:ve | Should -Match 'settb=1/90000'
        $script:ve | Should -Match '\$offTicks\s*=\s*\[long\]\[math\]::Round\(\$videoStartOffset \* 90000\.0\)'
        $script:ve | Should -Not -Match 'setpts=PTS\+\$offStr/TB'
    }
    It 've.ps1 在顶层定义 Test-JpegFile 且编码前做坏帧回退校验' {
        $tokens=$null; $errors=$null
        $ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:repoRoot 've.ps1'),[ref]$tokens,[ref]$errors)
        $top=$ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Test-JpegFile' }
        $top | Should -Not -BeNullOrEmpty
        $script:ve | Should -Match '损坏/空帧'
    }
    It 've.ps1 超分阶段通过短 ASCII junction 规避 emoji/长路径崩溃并清理联接' {
        $script:ve | Should -Match 'chair_sr_'
        $script:ve | Should -Match 'ItemType Junction'
        $script:ve | Should -Match '\[System\.IO\.Directory\]::Delete'
    }
    It 've.ps1 交付模式把 meta 写入 _meta 并把 output 指向 Complete；-NoDeliver 分支使用 Add-Member' {
        $script:ve | Should -Match 'MetaDir'
        $script:ve | Should -Match 'deliveredOutput'
        $script:ve | Should -Not -Match '\$state\.deliveredOutput\s*=\s*\$finalOut'
    }
    It 'gui.ps1 日志读取使用共享读、增量追加与长度裁剪，避免假死' {
        $script:gui | Should -Match 'function Read-LinesShared'
        $script:gui | Should -Match 'function Add-LogBoxText'
        $script:gui | Should -Match 'AutoLogFirst'
        $script:gui | Should -Match '160000'
    }
    It 'gui.ps1 自动队列进度在无超分任务时给补帧较大权重，且 ETA 不因停顿衰减' {
        $script:gui | Should -Match '0\.83|0\.85'
        $script:gui | Should -Not -Match '\*\s*0\.7\b'
    }
    It 'auto_shortest_first.ps1 隔离区回落只留轻量状态，不搬走大量 w 中间文件' {
        $script:auto | Should -Match 'QUARANTINE_OLD_STATE_LIGHT'
        $script:auto | Should -Match 'DeliverDir'
    }
}

Describe '发布/更新脚本静态契约' {
    BeforeAll {
        $script:release = Get-Content -LiteralPath (Join-Path $script:repoRoot 'scripts\release.ps1') -Raw -Encoding UTF8
        $script:update = Get-Content -LiteralPath (Join-Path $script:repoRoot 'scripts\chair_update.ps1') -Raw -Encoding UTF8
    }
    It 'release.ps1 生成带逐文件 SHA-256 的 manifest 与侧车哈希，默认不打包 tools/输出' {
        $script:release | Should -Match 'chair\.release\.manifest\.v1'
        $script:release | Should -Match 'Get-FileHash'
        $script:release | Should -Match 'manifest\.json'
        $script:release | Should -Match "tools、ascii、输出、gui_settings\.json"
    }
    It 'chair_update.ps1 具备校验、空闲门控、备份、健康检查与回滚' {
        $script:update | Should -Match 'chair\.release\.manifest\.v1'
        $script:update | Should -Match 'function Assert-Idle'
        $script:update | Should -Match 'function Restore-Backup'
        $script:update | Should -Match 'health_check_failed'
        $script:update | Should -Match 'chair\.update\.journal\.v1'
        $script:update | Should -Match 'Expand-Archive'
    }
    It 'auto_shortest_first.ps1 对同源同参数断点自动续跑并维护 activeBases' {
        $script:auto | Should -Match 'RESUME_INCOMPLETE'
        $script:auto | Should -Match '\$autoResume\s*=\s*\$true'
        $script:auto | Should -Match 'srcSame -and \$sizeSame -and \$hasW -and \$pkOk'
        $script:auto | Should -Match 'if \(\$activeBases -notcontains \$base\) \{ \$activeBases \+= \$base \}'
        $script:auto | Should -Match 'Where-Object \{ \[string\]\$_ -ne \[string\]\$base \}'
    }
}

Describe '开工前水印预检静态契约' {
    It 'chair_overlay_precheck 包装与 Python 脚本存在且使用持久性四角带提示' {
        $ps1 = Get-Source 'chair_overlay_precheck.ps1'
        $py = Get-Source 'chair_overlay_precheck.py'
        $ps1 | Should -Match 'chair\.overlay_precheck\.v1'
        $ps1 | Should -Match 'chair_overlay_precheck\.py'
        $py | Should -Match 'chair\.overlay_precheck\.v1'
        $py | Should -Match 'score_persistence'
        $py | Should -Match 'top_left'
        $py | Should -Match 'overlay_check\.jpg'
        $py | Should -Match '不自动擦除、不自动跳过'
    }
    It 'auto_shortest_first.ps1 开工前运行预检、只提示不阻塞任务且可关闭' {
        $script:auto | Should -Match 'chair_overlay_precheck\.ps1'
        $script:auto | Should -Match 'OVERLAY_SUSPECT'
        $script:auto | Should -Match 'NoOverlayCheck'
        $script:auto | Should -Match '预检失败\(不阻塞任务\)'
    }
}

Describe '手机版工具 HDR/10bit 支持静态契约' {
    It 'chair_mobile.ps1 不再拒绝 HDR/10bit 且按先缩放后 tonemap 顺序转换' {
        $m = Get-Source 'chair_mobile.ps1'
        $m | Should -Not -Match '暂不支持 HDR/10bit'
        $m | Should -Match 'isHdr\s*='
        $m | Should -Match 'tonemap=tonemap=hable:desat=0'
        $m | Should -Match 'format=gbrpf32le'
        $m | Should -Match 'hdrTonemap='
    }
}

Describe '低占用模式与自动让路静态契约' {
    It 've.ps1 支持 LowImpact 优先级/块间让出与前台媒体/全屏自动让路' {
        $script:ve | Should -Match '\[switch\]\$LowImpact'
        $script:ve | Should -Match 'PriorityClass = \[System.Diagnostics.ProcessPriorityClass\]::BelowNormal'
        $script:ve | Should -Match 'Start-Sleep -Milliseconds \$LowImpactDelayMs'
        $script:ve | Should -Match 'ChairViewerGuard'
        $script:ve | Should -Match 'Wait-ChairViewerYield'
        $script:ve | Should -Match '\[yield\]'
    }
    It 'auto_shortest_first.ps1 传递 LowImpact 参数、无活跃 worker 时不等 20 秒并清理陈旧 activeBases' {
        $script:auto | Should -Match '\[switch\]\$LowImpact'
        $script:auto | Should -Match "'-LowImpact'"
        $script:auto | Should -Match 'WAIT skipped: no active Chair worker'
        $script:auto | Should -Match 'PRUNE stale activeBases'
        $script:auto | Should -Match 'pendingCount='
    }
    It 'GUI 提供低占用复选框且自动队列显示待跑数而非扫描位置 x/total' {
        $script:gui | Should -Match 'x:Name="CkLowImpact"'
        $script:gui | Should -Match "'-LowImpact','-LowImpactDelayMs','2500'"
        $script:gui | Should -Match '待跑 \{0\} 个'
        $script:gui | Should -Not -Match "\[自动队列 \{0\}/\{1\}\]"
    }
}

Describe '保持帧 HoldFix 静态契约' {
    It 've.ps1 引入 ChairTemporal 并提供 HoldFix 参数/完成标记/状态与 meta 字段' {
        $script:ve | Should -Match 'ChairTemporal'
        $script:ve | Should -Match 'HoldSsim'
        $script:ve | Should -Match 'NoHoldFix'
        $script:ve | Should -Match 'holdfix_done_v1'
        $script:ve | Should -Match 'holdsDetected'
        $script:ve | Should -Match 'Get-ChairTemporalReplacements'
        $script:ve | Should -Match 'Find-ChairHoldPairs'
        $script:ve | Should -Match 'ChairTemporal'
        (Get-Source 'lib\ChairTemporal.ps1') | Should -Match '0\.9999'
    }
    It '统计解析保留科学计数法与尾帧上限截断' {
        $script:ve | Should -Match '0-9\.eE'
        $script:ve | Should -Match 'holdPairLimit'
        $script:ve | Should -Match 'RemoveAt'
    }
}


Describe '硬切 CutFix 等时长契约（回归护栏）' {
    It 'cutfix v3 对跨切点插值帧统一取切点前一源帧，不按最近源帧提前显示下一镜头' {
        $script:ve | Should -Match 'cutfix_done_v3'
        $script:ve | Should -Not -Match '\$pickIdx\s*=\s*if \(\$frac -lt 0\.5\)'
        $script:ve | Should -Match 'Get-ChairTemporalReplacements -PairIndices \$cutIdxList'
        $script:ve | Should -Match '-Pick "previous"'
        $script:ve | Should -Match '保持切点前一源帧'
    }
    It 'HoldFix 同样取前一源帧以维持每源帧固定显示时长' {
        $script:ve | Should -Match '-PairIndices @\(\$holdPairsValid\)[^\r\n]*-Pick "previous"'
    }
}
Describe 'Hi-Res 封面徽章严格判定契约' {
    BeforeAll { $script:cover = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_cover.ps1') -Raw -Encoding UTF8 }
    It '仅真无损 96k/24bit 或 DSD 且 >24k 实测有内容才显示 Hi-Res 金标' {
        $script:cover | Should -Match '-ge 96000'
        $script:cover | Should -Match '-ge 24'
        $script:cover | Should -Match 'highpass=f=24000'
        $script:cover | Should -Match 'mean_volume'
        $script:cover | Should -Not -Match '\$asr -ge 88200'
    }
}

Describe '按镜头调色体检工具契约' {
    BeforeAll {
        $script:sgp = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_shot_grade.ps1') -Raw -Encoding UTF8
        $script:sgpy = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_shot_grade.py') -Raw -Encoding UTF8
    }
    It '包装脚本调用 Python 引擎并校验 plan schema' {
        $script:sgp | Should -Match 'chair_shot_grade\.py'
        $script:sgp | Should -Match 'chair\.shot_grade\.plan\.v1'
    }
    It '引擎只读且含高光肩部 LUT、黑白风格跳过与人工复核分支' {
        $script:sgpy | Should -Match 'chair\.shot_grade\.plan\.v1'
        $script:sgpy | Should -Match 'stylized_bw_skip_auto'
        $script:sgpy | Should -Match 'highlight_overload'
        $script:sgpy | Should -Match 'write_cube'
        $script:sgpy | Should -Match 'low_contrast_haze'
        $script:sgpy | Should -Match 'color_cast'
        $script:sgpy | Should -Match 'refine_cut_times'
        $script:sgpy | Should -Match '--no-cut-refine'
        $script:sgpy | Should -Match '--cut-refine-fps'
        $script:sgpy | Should -Match 'rgb_to_hsv_units'
        $script:sgpy | Should -Match 'compute_content_metrics'
        $script:sgpy | Should -Match 'delta_edges'
        $script:sgpy | Should -Match '_filter_cuts_flash_merge'
        $script:sgpy | Should -Match 'chair\.cut_detection\.v1'
        $script:sgpy | Should -Match 'run_pyscenedetect_crosscheck'
        $script:sgp | Should -Match '\$CutRel'
        $script:sgp | Should -Match '\$DetectEdges'
        $script:sgp | Should -Match '\$CrossCheck'
    }
}

Describe '源素材基线与成片双检工具契约' {
    BeforeAll {
        $script:dqp = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_delivery_qc.ps1') -Raw -Encoding UTF8
        $script:dqpy = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_delivery_qc.py') -Raw -Encoding UTF8
    }
    It '包装脚本调用 Python 引擎并校验 profile / delivery schema' {
        $script:dqp | Should -Match 'chair_delivery_qc\.py'
        $script:dqp | Should -Match 'chair\.source_profile\.v1'
        $script:dqp | Should -Match 'chair\.delivery_qc\.v1'
        $script:dqp | Should -Match '-Final'
    }
    It '引擎含抽样对齐、画面指标、音频响度真峰与告警/硬失败分支' {
        $script:dqpy | Should -Match 'chair\.source_profile\.v1'
        $script:dqpy | Should -Match 'chair\.delivery_qc\.v1'
        $script:dqpy | Should -Match 'ebur128=peak=true'
        $script:dqpy | Should -Match 'highlight_clipping_up'
        $script:dqpy | Should -Match 'loudness_changed'
        $script:dqpy | Should -Match 'duration_mismatch'
        $script:dqpy | Should -Match 'frame_count_mismatch'
        $script:dqpy | Should -Match 'compare_sheet\.jpg'
    }
}

Describe '超分重复帧复用（阶段2）契约' {
    BeforeAll {
        $script:srd = Get-Content -LiteralPath (Join-Path $script:repoRoot 'lib\ChairSrDedup.ps1') -Raw -Encoding UTF8
        $script:ve2 = Get-Content -LiteralPath (Join-Path $script:repoRoot 've.ps1') -Raw -Encoding UTF8
    }
    It '去重复用库含 manifest schema 与硬链接/复制/补齐函数' {
        $script:srd | Should -Match 'chair\.sr_dedup\.v1'
        $script:srd | Should -Match 'Get-ChairFileMd5'
        $script:srd | Should -Match 'Prepare-ChairSrDedup'
        $script:srd | Should -Match 'Complete-ChairSrDedup'
        $script:srd | Should -Match 'New-Item -ItemType HardLink'
    }
    It 've.ps1 超分阶段接入去重复用并避免未补齐前开启 pipe-overlap' {
        $script:ve2 | Should -Match 'ChairSrDedup\.ps1'
        $script:ve2 | Should -Match '\[switch\]\$NoSrDedup'
        $script:ve2 | Should -Match 'Prepare-ChairSrDedup'
        $script:ve2 | Should -Match 'Complete-ChairSrDedup'
        $script:ve2 | Should -Match '重复帧复用启用'
    }
}

Describe 'HoldSkip 前移（阶段2）契约' {
    BeforeAll {
        $script:ve3 = Get-Content -LiteralPath (Join-Path $script:repoRoot 've.ps1') -Raw -Encoding UTF8
    }
    It '补帧前预扫并分段跳过保持帧 RIFE 生成，且提供 NoHoldSkip 开关' {
        $script:ve3 | Should -Match '\[switch\]\$NoHoldSkip'
        $script:ve3 | Should -Match 'Get-ChairSourceHoldPairs'
        $script:ve3 | Should -Match '\$preHoldScanned'
        $script:ve3 | Should -Match '\$holdPairSet'
        $script:ve3 | Should -Match 'kind=''hold'''
        $script:ve3 | Should -Match 'holdSkipSavedOut'
        $script:ve3 | Should -Match '复用 HoldSkip 预扫结果'
    }
}

Describe '多音轨、双检门禁与方括号路径契约' {
    BeforeAll {
        $script:ve4 = Get-Content -LiteralPath (Join-Path $script:repoRoot 've.ps1') -Raw -Encoding UTF8
        $script:at = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_audio_tracks.ps1') -Raw -Encoding UTF8
    }
    It '方括号任务路径使用 LiteralPath 与通配符转义' {
        $script:ve4 | Should -Match 'Push-Location -LiteralPath \(Join-Path'
        $script:ve4 | Should -Match 'New-Item -ItemType Junction -Path \$srLinkIn -Target \(\[WildcardPattern\]::Escape'
        $script:ve4 | Should -Match 'New-Item -ItemType Junction -Path \$srLinkOut -Target \(\[WildcardPattern\]::Escape'
    }
    It '交付双检门禁与跳过开关契约' {
        $script:ve4 | Should -Match '\[switch\]\$NoDeliveryQc'
        $script:ve4 | Should -Match 'chair_delivery_qc\.py'
        $script:ve4 | Should -Match "quality_gate"
        $script:ve4 | Should -Match 'deliveryQcFlags'
        $script:ve4 | Should -Match "Stage='qc'"
    }
    It '多音轨保留与独立工具契约' {
        $script:ve4 | Should -Match '\[switch\]\$NoExtraAudio'
        $script:ve4 | Should -Match 'mux_audio_tracks\.mp4'
        $script:ve4 | Should -Match 'extraPreserved'
        $script:ve4 | Should -Match '多音轨封装：主轨 AAC'
        $script:at | Should -Match 'chair\.audio_tracks\.v1'
        $script:at | Should -Match 'chair_attach_cover\.ps1'
    }
}

Describe 'Resolve 可选自动化与按镜头 LUT 应用契约' {
    BeforeAll {
        $script:rs = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_resolve.py') -Raw -Encoding UTF8
        $script:rps = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_resolve.ps1') -Raw -Encoding UTF8
        $script:sa = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_shot_apply.py') -Raw -Encoding UTF8
        $script:saps = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_shot_apply.ps1') -Raw -Encoding UTF8
    }
    It 'chair_resolve 脚本契约' {
        $script:rs | Should -Match 'Chair_4K120_HEVC_NVENC'
        $script:rs | Should -Match 'Audio Only'
        $script:rs | Should -Match 'LoadProject'
        $script:rps | Should -Match 'ResolvePython\.exe'
    }
    It 'chair_shot_apply 仅对 grade_lut 镜头套 LUT 且按帧切段' {
        $script:sa | Should -Match 'grade_lut'
        $script:sa | Should -Match 'chair\.shot_apply\.result\.v1'
        $script:sa | Should -Match 'AppendToTimeline'
        $script:sa | Should -Match 'NormalizeAudioLevel'
        $script:saps | Should -Match 'chair_shot_grade\.ps1'
        $script:saps | Should -Match 'chair_shot_apply\.py'
    }
}

Describe '片尾无损裁切工具契约' {
    It 'chair_trim_tail.ps1 存在并声明 schema/备份' {
        $p = Join-Path $script:repoRoot 'chair_trim_tail.ps1'
        (Test-Path -LiteralPath $p) | Should -BeTrue
        $s = Get-Content -LiteralPath $p -Raw -Encoding UTF8
        $s | Should -Match "chair\.trim_tail\.v1"
        $s | Should -Match 'trimTail'
        $s | Should -Match 'BackupDir'
    }
}

Describe '可选去水印包装工具契约' {
    It 'chair_watermark_remove 包装契约齐全' {
        $wm = Join-Path $PSScriptRoot '..\chair_watermark_remove.ps1'
        Test-Path $wm | Should -BeTrue
        $s = Get-Content -LiteralPath $wm -Raw -Encoding UTF8
        $s | Should -Match 'chair\.watermark_remove\.v1'
        $s | Should -Match 'watermark_remover\.cli'
        $s | Should -Match '--key-mask'
        $s | Should -Match '--propainter'
        $s | Should -Match 'AWM_FAST_NVENC'
        $s | Should -Match 'Push-Location -LiteralPath \$AlphaDir'
    }
}

Describe '封面工具 -Time 强制帧契约' {
    It 'chair_cover 在 -Time>=0 时绕过白底亮度/对比度候选拒绝' {
        $coverSrc = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_cover.ps1') -Raw -Encoding UTF8
        $coverSrc | Should -Match '\$Time -lt 0 -and \(\$m\.Mean -lt 6'
    }
}

Describe '阶段2源侧扫描缓存、异步节奏审计契约' {
    BeforeAll {
        $script:veStage2 = Get-Content -LiteralPath (Join-Path $script:repoRoot 've.ps1') -Raw -Encoding UTF8
        $script:cadPy = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_cadence_audit.py') -Raw -Encoding UTF8
        $script:cadPs = Get-Content -LiteralPath (Join-Path $script:repoRoot 'chair_cadence_audit.ps1') -Raw -Encoding UTF8
    }
    It 've.ps1 统一源侧扫描缓存、featureKey 与异步节奏审计挂接' {
        $script:veStage2 | Should -Match 'chair\.source_scan\.v1'
        $script:veStage2 | Should -Match 'source_scan\.json'
        $script:veStage2 | Should -Match 'Get-ChairSourceScanSignature'
        $script:veStage2 | Should -Match 'Invoke-ChairSourceScan'
        $script:veStage2 | Should -Match 'featureKey'
        $script:veStage2 | Should -Match 'pipelineVersion'
        $script:veStage2 | Should -Match '\[switch\]\$NoCadenceAudit'
        $script:veStage2 | Should -Match 'chair_cadence_audit\.ps1'
        $script:veStage2 | Should -Match 'cadenceAudit'
    }
    It '全片节奏审计 Python/PS 工具契约' {
        $script:cadPy | Should -Match 'chair\.cadence_audit\.v1'
        $script:cadPy | Should -Match 'freeze_then_jump'
        $script:cadPy | Should -Match 'cadenceAudit'
        $script:cadPy | Should -Match 'rolling_median'
        $script:cadPs | Should -Match 'chair\.cadence_audit\.v1'
        $script:cadPs | Should -Match 'chair_cadence_audit\.py'
        $script:cadPs | Should -Match 'MetaFile'
    }
}
