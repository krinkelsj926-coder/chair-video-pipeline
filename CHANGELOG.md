# 更新日志

本文件记录 Chair 面向用户的变更，格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [Semantic Versioning 2.0.0](https://semver.org/lang/zh-CN/)。
历史逐次开发记录（含详细修复过程）仍保存在 `修复与更新说明.txt`。

## [0.17.1] - 2027-01-02

### Fixed
- `chair_cover.ps1`：使用 `-Time <秒>` 强制指定封面帧时，不再被白底高调画面的平均亮度/对比度候选门槛拒绝，可用于白底 MMD 成片生成内嵌封面。

## [0.17.0] - 2027-01-02

### Added
- 源侧统一扫描缓存：`ve.ps1` 在 HoldSkip 预扫时单次解码同时完成保持帧 SSIM+帧差扫描与 CutFix 硬切 SSIM 扫描，结果缓存到 `w/source_scan.json`（schema `chair.source_scan.v1`，按源文件大小+mtime ticks+帧数签名与阈值校验）；HoldFix/CutFix 后续直接复用缓存，缺失或签名不符自动重算，并在日志中标明复用/重算。
- 流水线版本与扩展参数指纹：state/meta 新增 `pipelineVersion` 与 `featureKey`（paramsKey + holdfix/holdSkip/srDedup/hold 阈值/cutfix v3/deliveryQc/extraAudio）；续跑时若旧任务具有 featureKey 且不一致则拒绝混用旧中间帧；旧任务无 featureKey 时兼容沿用断点并补齐版本记录。
- 全片节奏审计：新增 `chair_cadence_audit.ps1` + `chair_cadence_audit.py`（schema `chair.cadence_audit.v1`，只读全片 160x90 亮度帧差 + 滚动中位数基线），自动标记 freeze-then-jump 事件与前后缓冲窗口（±max(12, round(3*ratio)) 帧）、长静止段与周期性估计，输出 `<base>_cadence_audit.json/.md`。`ve.ps1` 在元数据写入后以隐藏后台进程异步启动审计，不阻塞交付；完成后回写 `meta.quality.cadenceAudit`，可用 `-NoCadenceAudit` 关闭。
## [0.16.0] - 2027-01-02

### Changed
- 升级 `chair_shot_grade.ps1/.py` 的自动切镜检测：参考 PySceneDetect 的 ContentDetector / AdaptiveDetector / FlashFilter 思路，改为 HSV 三通道逐像素加权内容分（暗部低亮度像素的色相/饱和度噪声过滤）+ 可选边缘差特征（`-DetectEdges`）；邻域比值自适应阈值（`-CutRel` 默认 2.0，强绝对分 `-CutThresh` 默认 50，最小分 `-MinCutScore` 默认 15）+ 闪光双切点抑制与过近切点合并（保留强切点）；切点继续按源帧率局部细化。新增 `cut_detection.json` 逐样本分量指标档案和报告方法说明。

### Added
- 可选外部复核：`-CrossCheck pyscenedetect [-PySceneDetectPython <解释器>] [-ContentCrossCheck]` 在已安装 PySceneDetect 的解释器中运行独立切点检测并与 Chair 结果比对（±0.5s 匹配/差异写入报告与 JSON）；未安装时自动跳过，不阻断主流程。
- 解码优先级优化：硬件显存帧直接 `scale_cuda` 后下载为 160x90，实测 4K120 BLACK★ 102s 抽样解码约 19s（旧路径约 105s 以上），失败自动回退软件解码。

## [0.15.2] - 2027-01-02

### Added
- 新增 `chair_watermark_remove.ps1` 可选包装：调用外部 alpha-aware-watermark + ProPainter 镜像/视频修补环境擦除静态水印（需自备同尺寸掩码 PNG，只读输入，默认 NVENC 快速编码、支持帧段/缩放/CPU x264、输出 `.wm_result.json`）。

## [0.15.1] - 2027-01-02

### Added
- 新增 `chair_resolve.ps1` + `chair_resolve.py`（可选，需 Resolve Studio + 已配置脚本环境）：单文件/目录批量在 Resolve 中应用 LUT/CDL、音频响度归一化（ITU-R BS.1770-4 / True Peak）与人声分离，按 H.264/HEVC NVENC 或 ProRes 422 HQ 渲染，支持音频单独导出 WAV、保留/嵌回封面与 faststart；自动创建临时项目并在结束后切回原项目、删除临时项目、恢复 Deliver 视频主预设。
- 新增 `chair_shot_apply.ps1` + `chair_shot_apply.py`：把 `chair_shot_grade` 的镜头体检计划接入 Resolve——先按镜头体检（或传入已有 plan），合并同 LUT 相邻段后以帧精确分段搭建时间线，仅对判定为高光过载的镜头套对应高光肩部压缩 LUT，其余镜头保持原样；可选音频响度归一化、嵌回封面并渲染 HEVC/H.264；输出 `<base>_graded.mp4` 与 `.apply.json` 结果。
- 新增 `chair_trim_tail.ps1`：流复制无损裁掉片尾指定秒数之后的内容（用于片尾 credit/结束卡），保留全部流/封面与 faststart；默认另存 `<base>_trimmed.mp4`，`-Replace` 时先备份原成片与 meta 并记录 `trimTail` 信息。

## [0.15.0] - 2027-01-02

### Added
- 成片双检门禁接入 `ve.ps1`：verify 通过后自动调用 `chair_delivery_qc.py` 做源素材基线与成片对照（时长/帧数/画幅/音画漂移/亮度/高光剪切/饱和/清晰度/内容相关性/响度真峰），生成 `quality_gate/` 报告；FAIL 阻断交付并记录 Stage=qc，WARN/PASS 继续；新增 `-NoDeliveryQc` 关闭，meta/params 记录 `deliveryQc*`。
- 多音轨保留：`ve.ps1` 默认把源中除主轨外的额外音轨转 AAC（320k/48k，>2ch 用 384k）作为非默认轨与主轨一起封装，保留 language/title 标签，主轨保持默认；新增 `-NoExtraAudio` 关闭，meta.audio 记录 trackCount/extraPreserved/tracks。
- 新增独立工具 `chair_audio_tracks.ps1`（schema `chair.audio_tracks.v1`）：为已有成片从源视频补回额外音轨（主轨 AAC 流复制，额外轨 AAC 320k/48k 非默认，保留内嵌封面），默认输出 `<base>_multitrack.mp4`。

### Fixed
- 修复任务名含方括号 `[...]` 时 `Push-Location` 与短路径 junction 目标被 PowerShell 当作通配符导致 holdfix/superres 失败的问题：相关调用改用 `-LiteralPath`，junction 目标使用 `[WildcardPattern]::Escape`。

## [0.14.0] - 2027-01-02

### Added
- 阶段2省算力：补帧阶段新增 HoldSkip 前移。补帧前先预扫源侧保持帧（SSIM/YMAX/YAVG 双条件），保持区间直接复制前一源帧到输出，不再送 RIFE；其余连续区间分段调用 RIFE 并保持原有全局帧数/前瞻/黑帧重试逻辑，HoldFix 复用预扫结果。状态与 meta 记录 holdSkipSavedOut（跳过的 RIFE 生成帧数）；新增 `-NoHoldSkip` 关闭。合成 E2E（4 块、保持帧跨块）240 帧输出与旧路径逐帧像素 MAE≤0.21，保持帧 27 处/81 帧校验一致。
- 阶段2省算力：超分阶段新增重复帧复用（Superres dedup）。HoldFix/CutFix 复制得到的重复输出帧只对代表帧做一次 Real-ESRGAN 超分，再把结果复制回所有重复帧；重复输出逐字节一致。新增 `-NoSrDedup` 关闭复用；meta/state 记录 srDedupTotal/srDedupUnique/srDedupSkipped。去重复用启用时本次临时关闭 pipe-overlap，避免补齐前开始编码；无重复时零额外开销。

## [0.13.1] - 2027-01-02

### Changed
- 改进 `chair_shot_grade.ps1` 切镜检测：自适应帧差 + 局部滚动中位数判定，加入单采样闪光/闪白抑制，避免把一帧闪白误切成多段；对初筛切点再按源帧率（上限 120fps）在局部窗口内重新解码细化到具体镜头切换帧，镜头起止时间更贴近真实切点。新增 `--no-cut-refine` 与 `--cut-refine-fps` 可关闭或限制细化帧率。Silvia 回归由 4 镜头收敛为 3 镜头（1.25s / 9.75s 切点），其余参数与输出不变。
## [0.13.0] - 2027-01-02

### Added
- 新增源素材基线档案 + 成片对照双检工具 `chair_delivery_qc.ps1` + `chair_delivery_qc.py`：只填 `-Source` 时抽取均匀时间点生成源素材基线档案（规格、起始时间/帧数/画幅、画质抽样、响度真峰、`source_profile.json/.md`、原始抽样拼图）；同时填 `-Final` 时做前后对照：硬规格/时长/帧数比例/画幅/音画漂移、按相对时间对齐抽样画面的亮度/高光剪切/饱和/对比/清晰度/内容相关性、首条音轨 ebur128 响度与真峰对比，并按 PASS/WARN/FAIL 输出 `delivery_qc.json`、`delivery_report.md` 与左源右成片拼图 `compare_sheet.jpg`。支持 `-Samples`、`-OutDir`、`-Json`；全程只读不改任何视频。阈值偏低时只列 WARN/热样本提示人工看片，硬时长/帧数/画幅/缺失音轨才 FAIL。实测：同文件自比零差异 PASS；Supernatural 源 vs 成片 PASS（帧率 5 倍、音画同步、内容平均相关 0.958）；Soft and we 竖屏成片 WARN（响度 -5.5 LU、风格化偏色、高光剪切热样本）；合成过亮片 WARN（高光剪切 +33.6pp/中位亮度 +0.149 等 5 项）；截短片 FAIL（duration_mismatch）。新增静态契约测试。
## [0.12.0] - 2027-01-02

### Added
- 新增按镜头只读调色体检助手 `chair_shot_grade.ps1` + `chair_shot_grade.py`：先检测镜头切点，再逐镜头统计亮度分位、高光剪切比例、对比跨度、饱和度与近中性偏色；仅对确认过曝/泛白且非黑白风格化的镜头给出高光肩部压缩 3D LUT（33³ .cube，含 knee/ceil/饱和度参数），输出 `grade_plan.json`、`grade_report.md`、LUT 与前后对比预览图 `grade_sheet.jpg`；默认只读不改源视频，正常镜头保持不动，黑白高调风格镜头与 HDR 源自动跳过，不明确情况只列人工复核（低对比灰雾/偏色白平衡建议），支持 `-Start/-Duration/-AnalyzeFps/-CutThresh/-MinShotSec/-Samples/-MaxShots/-NoPreview`。实测：Silvia 4 镜头全保持、dexter 14 镜头全跳过（黑白）、调色前 BLACK★ 190–292s 49 镜头识别 27 个过曝高光压缩镜头/3 复核/19 保持，调色后 BLACK★ 同段 34 镜头全部保持；新增静态契约测试。

## [0.11.2] - 2027-01-02

### Fixed
- 收紧封面 Hi-Res Audio 金标判定：仅当音轨为真无损编码（FLAC/ALAC/PCM 等）且 PCM 采样率≥96 kHz、位深≥24 bit（或 DSD≥2.8 MHz），并实测 24 kHz 以上频带有真实能量时才显示；AAC 等有损编码、低采样源升频伪高解析、CD 级 48k/24bit 与 44.1k FLAC 不再误亮金标。`chair_cover.ps1` 同时修复 PowerShell 严格错误模式下读取 ffmpeg 日志被误抛异常的问题。审计发现并修正 4 张误标 Hi-Res 的既有内嵌封面（3 部 AAC 96 kHz、1 部 FLAC 48 kHz/24 bit），仅替换内嵌封面，视频/音频流逐项校验未变。新增静态契约。

## [0.11.1] - 2027-01-02

### Fixed
- 修正 `ve.ps1` 进度 ETA 文案：`Fmt-Sec` 先把秒数四舍五入到整秒再拆分，避免出现“8 分 60 秒”；超分启动提示改为“按经验速率预计约 …”，不再出现“33 分 22 秒/秒”。
- 修正硬切 CutFix 的时间线节拍：`ve.ps1` 对跨硬切区间不再按“最近源帧”替换，改为统一保持切点前一源帧（`Get-ChairTemporalReplacements -Pick "previous"`），避免下一镜头提前出现及源帧驻留 3/7 帧不均造成顿挫；完成标记升级为 `w\.cutfix_done_v3`（旧任务可重做 cutfix），HoldFix 同步改为前一源帧且 watchdog 清理 v3 标记；新增静态契约与 Pester 等时长回归测试。

## [0.11.0] - 2026-12-31

### Added
- 新增保持帧/重复帧保护（HoldFix，默认开启）：`lib/ChairTemporal.ps1` 提供 `Find-ChairHoldPairs` / `Get-ChairTemporalReplacements`；`ve.ps1` 在硬切修复后以 320 宽同时统计相邻源帧 SSIM 与帧差（YMAX/YAVG），把一拍二、一拍三、重复静帧区间的 RIFE 中间帧替换为最近源帧，减少线条抖动；静态背景上真实小运动（YMAX 大）不命中；对压缩噪声造成的近完全一致静帧放宽为 SSIM≥0.9999、YMAX≤32、YAvg≤0.05。新增 `ve.ps1` 参数 `-HoldSsim`（0.998）、`-HoldMaxDiff`（12）、`-HoldMaxAvgDiff`（2.0）、`-NoHoldFix`，状态与 meta 增加 `holdsDetected`/`holdsFixed`/`holdFix` 等字段并保留旧断点兼容；完成标记 `w\.holdfix_done_v1`。合成 48 帧 30→120fps 端到端验证：识别 31 处保持帧、替换 93 帧且与最近源帧逐字节一致，192 帧/1.6s 校验通过；`tests/ChairTemporal.Tests.ps1` 8 项通过。
- `chair_mobile.ps1` 支持非方形像素（SAR）源：按 SAR 换算显示宽高再等比缩放，把变形像素纠正为方形像素并输出对应比例（例如 Daisuke 3840x2160 SAR 3:4→1440x1080 正方形像素 120fps；5 秒片段与 14650 帧完整成片验证通过，H.264 High@L5.1，约 388.6MB）；`chair_mobile_parallel.py` 单文件超时由 14400s 调整为 28800s，避免 32 分钟长片（f_locker）再次超时。
- 新增“低占用模式”（`-LowImpact [-LowImpactDelayMs 2500]`）：worker 及子进程使用 BelowNormal 优先级，每个 RIFE 补帧块完成后让出 2.5 秒（可调）降低 GPU 占空比，适合边看视频边挂机；GUI 参数区新增“低占用”复选框，自动队列/手动处理均生效。实测沙盒 320x180 30→60：日志 `[lowimpact]`、块完成后约 2 s 间隔、72 帧校验通过；真实队列 07:36 以 `-LowImpact -LowImpactDelayMs 2500` 从 `c000–c031` 续跑《挣扎的内心》，worker 优先级确认 BelowNormal，Pester 25 passed。注意：只能降低优先级与平均 GPU 占空比，无法硬性限制 RIFE 瞬时 GPU 占用。
- `chair_mobile.ps1` 支持 HDR/10bit 主成片：PQ/HLG 先缩放到目标手机分辨率后在 linear 域 tonemap(hable, desat=0) 到 bt709 SDR 8bit；10bit SDR（如 bt709 yuv420p10le）仅降位深到 yuv420p；输出 JSON 增 `hdrTonemap`/`tenBitToEight` 与源 `colorTransfer/pixFmt`。实测 EXPO 16th PV、Miku HDR10+、[A]ddiction、鸟之诗 4 个此前失败的源 2–5 秒前缀均可生成 standard120（1920x1080 120fps H.264 High@L5.1）；Miku 5 秒片段 19.7s（先缩放后 tonemap 比先 tonemap 快约 2×）。
- 新增 `chair_overlay_precheck.ps1` + `chair_overlay_precheck.py` 开工前水印/台标抽帧预检：抽样片头 5 秒内帧 + 12 个均匀点共最多 16 帧，固定位置高对比细线跨帧持久性评分；仅对四角带（上/下 20% 高、左/右 30% 宽）达阈值给 `suspect/OVERLAY_SUSPECT` 提示并生成 `overlay_check.jpg` 抽帧拼图与 `overlay_precheck.json`；中带只记分数不自动报。`auto_shortest_first.ps1` 每个任务开工前自动运行（`[overlay]` 日志），只提示不自动跳过/擦除任务，`-NoOverlayCheck` 可关闭。
- 新增 `chair_mobile.ps1` 手机版适配工具：增加 `standard120` 档（1080p120 H.264 High@L5.1，20M target/28M max/CQ17，AAC-LC 160k，后缀 `_mobile120.mp4`；样张 1620x1080 120fps 27.9Mbps，对齐主档 SSIM 0.9925/PSNR 45.63dB）；standard（1080p60 H.264 High@L4.2，10Mbps，AAC-LC 48k stereo 160k）/ lite（1080p30 High@L4.0，4.5Mbps，AAC 128k）/ uhd（2160p60 HEVC Main@L5.1 hvc1，20Mbps，AAC 192k）；横竖屏按显示比例自适应且不放大、MP4 faststart、GOP 2s、强制输出规格校验；实测竖屏 2160x3840→1080x1920、3:2→1620x1080、3840x1728 uhd 通过。
- `ve.ps1` 的 `Test-JpegFile` 续跑/编码前校验提速：帧文件长度≥4096 时快速通过，长度<256 直接判坏，仅 256–4095 字节小文件再检查 SOI/EOI（一次性编译的 C# 助手 + 原 PowerShell 回退）；已完成块与 RIFE 输出直接用枚举得到的 `Length` 判断，不再为每张图额外发起文件元数据查询；仍由编码前检查与 verify 兜底，避免续跑跳过上百个已完成块时逐张打开 JPEG 被冷盘/杀毒拖慢。
- 输出交付目录分离：`ve.ps1`、`auto_shortest_first.ps1`、`gui.ps1` 新增 `-DeliverDir`（默认 `E:\Video\Complete`）、`-MetaDir`（默认 `<DeliverDir>\_meta`）、`-NoDeliver`。
- 成片交付采用暂存复制 + 大小校验 + 原子改名；写入 `state.deliveredOutput / metaOutput / workOutput`；交付失败记为 `Stage=deliver` 并保留工作目录成片，可 `-Resume` 重试；元数据 `output` 指向最终成片路径。
- GUI 顶栏改为 `FINAL -> E:\Video\Complete\`，队列列表优先显示交付成片大小，处理完成后打开成品库目录；自动队列 DONE 日志与状态记录带交付路径和 meta 路径，并增加成品库盘空间检查。

### Changed
- 主流水线成片不再留在 `F:\Chao Fen\Chair\输出\<任务>\`；中间帧/断点/报告/日志仍在工作目录。侧挂 `.srt/.vtt` 留在工作目录，不进入成品库顶层（成品库顶层只保留视频与 `_meta`）。
- 历史成品迁移：`【MMD】Gimme×Gimme_120fps.mp4` 移入 `E:\Video\Complete` 并更新元数据；补建 Electric Angel、Magnetic 缺失元数据（标记 `reconstructed`）。

### Fixed
- ve.ps1 起始时间戳保留改用 1/90000 细时基（`settb=1/90000,setpts=PTS+ticks`），修复 0.066s 在 1/60 时基下被截成 0.050s 的精度丢失；`Test-JpegFile` 及 C# 校验器移到顶层，修复 NoInterp 路径后段调用找不到函数的报错。真实 0.066s 偏移源回归：输出 video start_time=0.066016、764 帧、format 12.799349s；120fps 合成偏移源回归：输出 video start_time=0.066016、format 1.566016s，与源一致。
- `ve.ps1`：保留源视频首帧相对音轨的正向起始偏移（如 0.066–0.100s；此前拆帧重编后视频 start_time 归零，导致成片画面相对音轨提前约 69ms）。探测 video/audio `start_time`，编码滤镜追加 `setpts=PTS+offset/TB`，封装裁剪时长同步加上偏移；`meta.source.videoStartOffsetSec` 记录偏移。合成 0.1s 偏移样本回归：输出 video start_time=0.100000、30 帧、format 1.100s；零偏移样本保持 0.000/1.000s。
- `ve.ps1`：Real-ESRGAN（ncnn）在含 emoji/代理对或超长路径输出 jpg 时 0xC0000409 崩溃（初音未来的生日第二天任务 superres 0/1472 帧）；超分阶段改用 `%TEMP%` 短 ASCII junction 传递 `-i/-o`，结束后清理联接。隔离重跑生日任务成功：1472 帧 12.266s 2160x3840 120fps，exit 0（583s）。
- ve.ps1: 修复 `-NoDeliver` 分支给状态对象新增 `deliveredOutput` 属性时的 setter 异常（改用 Add-Member -Force）。
- `ve.ps1`：补帧分块/拼接/编码前校验 JPEG 真实有效性（SOI/EOI/大小），0 字节或截断坏帧不再被当作有效帧计数；损坏 `.done` 块自动重算、编码前坏帧删除并回退补帧阶段；顺带修正编码前校验中未定义的 `$targetFrames`（改为 `state.targetFrames`），已有残片帧数检查现在真正生效。
- `ve.ps1`：黑帧检测由“仅查单个映射源帧”改为预读源块亮度并接受 ±2 帧邻域内存在源黑帧的过渡暗帧，避免源本身黑闪导致补帧正常块被连续误判失败（合成 50fps 暗场黑闪测试：修复前判崩 4/73 连续5次失败，修复后判崩 0/73 一次通过，288/288 帧）。
- 修复 GUI 自动队列进度显示误导：无超分任务时补帧阶段按 83% 权重计入总进度（与实际阶段匹配），有超分仍按 58%；ETA 改为只在完成块数增加时更新速率、空闲不再衰减到 0，不再出现“剩约 674 小时”与长期停留在 38% 的假进度。
- 修复 GUI 长时间运行后自动队列日志越积越慢直至无响应：`Update-AutoLog`/`Update-LiveLog` 由尾 300 行滑窗比对改为按行号增量追加，并以 `FileShare.ReadWrite` 读取被 worker 占用的日志文件；日志框保留上限 16 万字符（超限裁剪到约 12 万），不再每 1.5 秒重复追加数百行。

- 修复队列恢复时可能误隔离有效断点的问题（2026-12-24 系统异常重启后 #35 在当前 `activeBases` 缺失时会被 `QUARANTINE_OLD_STATE_LIGHT` 清掉 66 个已完成补帧块；现若 `.state.json` 的源路径、源大小、参数尾缀一致且 `w/` 存在则记录 `RESUME_INCOMPLETE` 并从断点续跑；启动任务时将 base 加入 `activeBases`、完成/失败时移除，确保崩溃/重启后可恢复）。

## [0.10.0] - 2026-12-23

### Added
- 发布工具 `scripts/release.ps1`：校验 VERSION/CHANGELOG/自检后打包核心文件为 `dist/Chair-<version>.zip`，生成 `manifest.json`（逐文件 SHA-256 + 字节数 + 提交号）及 `.manifest.json.sha256` 旁路校验；不包含 `tools/`、`输出/`、`gui_settings.json` 等本机组件与用户数据。
- 更新/回滚工具 `scripts/chair_update.ps1`：校验 manifest 与旁路哈希、逐文件大小/SHA-256、版本 SemVer 递增；检测目标目录 Chair 进程占用（空闲门控），更新前备份并写 `journal.json`，应用后运行 `dev-check -Ci -SkipAnalyzer` 健康检查，失败自动回滚；支持 `-DryRun`、`-AllowSameVersion`、`-AllowRunning`、`-SkipHealthCheck` 及 `-Rollback <备份目录>`。
- Pester 回归测试：`tests/VeHelpers.Tests.ps1`（从 ve.ps1 AST 提取 `Test-JpegFile` 做行为测试）与 `tests/StaticContract.Tests.ps1`（起始时间精度、JPEG 校验、emoji 路径 junction、交付 Add-Member、GUI 日志增量/裁剪、进度权重/ETA、隔离区轻量回落等关键修复静态契约）。测试数 9 → 21。
- GitHub Actions CI 骨架 `.github/workflows/ci.yml`（windows-latest，安装 Pester/PSScriptAnalyzer 后跑 `scripts/dev-check.ps1 -Ci`）。
- 旧 `sm*` 成片起始偏移修补：对 11 个旧成片无损重封装，主视频流加回源偏移（0.066/0.069/0.100s），音轨/字幕/封面保持原时间戳，逐流包哈希与解码帧哈希一致；同步在 `_meta/*.meta.json` 的 `source.videoStartOffsetSec` 记录偏移。

### Fixed
- 补充修复 `ve.ps1` `-NoDeliver` 分支 `$state.deliveredOutput = $finalOut` 抛属性不存在错误（改用 `Add-Member -Force`）。

## [0.9.0] - 2026-12-20

首个带版本号的开发基线；之前的功能迭代（补帧/超分/编码主流水线、ASCII 终端风 GUI、自动队列、封面金标内嵌、字幕工具、查重/体检/修复/清理工具等）见 `修复与更新说明.txt`。

### Added
- 工程化基线：Git 忽略规则与字节保护属性、`VERSION`、`README.md`、`CHANGELOG.md`。
- `lib/ChairVersion.ps1`：完整 SemVer 2.0.0 解析/比较/新旧判断（支持预发布与构建元数据，不依赖 `[version]` 类型）。
- `tests/` 首批 Pester 测试与夹具：SemVer 优先级官方示例、非法版本、仓库基线（BOM/语法/VERSION 与 CHANGELOG 对应）。
- `scripts/dev-check.ps1`：一键自检 UTF-8 BOM、PowerShell 解析、版本一致性、PSScriptAnalyzer（可选）与 Pester 测试，`-Ci` 失败时返回非零退出码。
- 版本号可见性：GUI 启动日志与 `ve.ps1` 处理报告写入当前版本号。

### Changed
- 无运行流程变更；本版本只增加工程外壳与版本标识，不影响队列与成片格式。

### Changed
- 低占用模式（2026-12-26 续）：`ve.ps1` 在 `-LowImpact` 下自动让路——前台为全屏窗口或已知媒体播放器（mpv/mpv.net/VLC/PotPlayer/MPC 等）时在每个补帧块完成后暂停等待，切走/最小化后自动继续（`-NoAutoYield` 可关；普通浏览器前台不会误判）；`auto_shortest_first.ps1` 启动时若无活跃 worker 立即跳过 20 秒等待并清理陈旧 `activeBases`，状态 JSON 增 `pendingCount`；GUI 自动队列只显示当前任务、待跑数量与已处理/失败数，不再显示误导性的扫描位置 x/total；新增静态契约测试。
