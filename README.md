# Chair

> **Chair = 把「轮椅子 (Wheelchair)」的 Wheel 拆掉，只剩 Chair。**
> 名字取自「轮椅上的人」——一个**自用、半自动**的视频后期处理流水线：4K / 120fps 补帧、超分、降噪、调色、编码，以及自动队列、封面、字幕、体检、修复和手机版副档。
>
> **这是个人自用项目，不是开箱即用的通用软件。** 脚本里保留着本机路径（如 `F:\Chao Fen\Chair`、`E:\Video\...`），运行依赖本地 `tools/`（FFmpeg、RIFE、Real-ESRGAN、ASR 模型，约 5GB）与 `ascii/`（MSYS2）；**这些第三方组件不在本仓库里**。本项目不做通用配置适配，不保证在其他机器/其他片源上直接可运行，也不提供安装器或技术支持；公开仓库仅用于分享源码与实现思路，按现状（AS IS）提供，使用前请自行修改路径、准备工具与模型。

当前版本：见 [`VERSION`](VERSION)（SemVer 2.0.0）。用户手册见 [`使用说明.txt`](使用说明.txt)，逐次改动见 [`CHANGELOG.md`](CHANGELOG.md)，详细开发记录见 [`修复与更新说明.txt`](修复与更新说明.txt)。


## 这是什么？

**Chair 是一个跑在 Windows 上的自用、半自动视频后期处理流水线。** 它面向一个很具体的目标：把一整库存放的动画 / MMD / MV 视频源，按统一规格自动加工成 **4K、120fps 的高码率收藏成品**，并自动交付到成品片库。

它不是播放器、不是剪辑软件，也不是面向所有人的通用转码工具。它更像一张固定的「加工单」：你往源目录里丢视频，Chair 负责识别规格、补帧、超分、可选降噪调色、编码、生成封面、写入元数据、校验和交付；中途可以停、可以断电续跑，也可以挂后台按源时长自动排队。

### 一条视频在 Chair 里会经历什么？

1. **入队与前检**：扫描源目录（作者环境为 `E:\Video\Change`），读取分辨率、帧率、时长、HDR/10-bit、SAR、音轨等；队列按源时长从短到长处理。开工前可跑水印可疑角标预检，抽 16 帧拼图提示可疑角标（只提示、需人工看拼图确认，不自动擦除）。
2. **拆帧与补帧**：用 FFmpeg 拆成图像序列，再用 **RIFE v4.26** 分块插帧；支持非整数倍率（如 24/25/29.97/30/50fps → 120fps，29.97fps→120fps 按帧时间统一）。每块都有帧数、坏帧、黑帧检查；遇到显卡驱动瞬态错误（nvlddmkm 153）会冷却并自动重试。块级断点保存在任务目录，失败或中断后可以从断点续跑。 补帧后默认启用**保持帧/重复帧保护（HoldFix）**：以 320 宽快速统计相邻源帧的 SSIM 与最大/平均帧差，把一拍二、一拍三和重复静帧区间的 RIFE 中间帧直接替换为最近源帧，减少线条抖动与变形；硬切仍由 cutfix 处理。可用 `ve.ps1 -NoHoldFix` 关闭，阈值由 `-HoldSsim`（默认 0.998）、`-HoldMaxDiff`（默认 12）、`-HoldMaxAvgDiff`（默认 2.0）调整；有损压缩造成的近完全一致静帧（SSIM≥0.9999 且 YMAX≤32、YAvg≤0.05）也会判为保持帧。
3. **超分与画质处理**：按片源规则决定是否超分（例如 1080p 源用 **Real-ESRGAN animevideov3 2x** 放大到 4K，原生 4K 源不超分）；可选降噪、时域降噪、s-curve/CAS/dither 等后期处理，`legacy` / `balanced` / `custom` 预设可切换。
4. **编码与强校验**：用 **NVENC** 编码（HEVC / AV1 / H.264，preview / archive 等档位），交付前严格校验帧数、时长、音画对齐、SAR、黑场等；不合格不交付。
5. **自动收尾交付**：生成带金标（4K120 / 4K UHD / HDR / Hi-Res 等）的封面并内嵌为 `attached_pic`；按需生成/内嵌软字幕或 ASR 字幕；写 `.meta.json` 元数据和处理报告；通过「暂存复制 + 大小校验 + 原子改名」交付到成品库（默认 `E:\Video\Complete`，元数据在 `_meta\`）。
6. **手机版副档**：从成品生成适合手机相册/播放器的副档。常用 `standard120` 档 = 1080p 120fps H.264 High@L5.1 高码率 + AAC 48kHz，保留 120 帧；HDR 源先 tonemap 到 SDR；支持竖屏、非方形 SAR 纠正，不放大、faststart。

### 它现在能做什么？

- **整库挂机**：`auto_shortest_first.ps1` 独立于 GUI 按源时长从短到长处理，维护状态、日志、断点，失败自动重试；配合 queue watchdog 可在任务失败后冷却、缩小补帧块或重启，继续从断点跑。
- **低占用 / 自动让路**：`-LowImpact` 降低 worker 优先级并在每块补帧后让出；检测到前台全屏或常见媒体播放器时自动暂停补帧，切走后继续，适合边看视频边后台跑。
- **保持帧 / 硬切保护**：HoldFix 识别重复/一拍二/一拍三静帧并用前一源帧保持等时长节拍；CutFix 识别硬切并硬切区间统一保持切点前一源帧、避免跨切点补帧；处理后仍由完整帧数、时长、黑场校验把关。
- **保持帧跳过补帧（HoldSkip 前移，阶段2）**：补帧前先预扫源侧重复/保持帧（SSIM≥0.998 且 YMAX/YAVG 双条件，避免静止背景上小物体运动误判），保持区间直接复制前一源帧、跳过对应 RIFE 生成，其余连续区间分段补帧；HoldFix 复用预扫结果再兜底。支持 `-NoHoldSkip` 关闭；meta/state 记录 `holdSkipSavedOut`。
- **超分重复帧复用（阶段2）**：HoldFix/CutFix 复制出的重复输出帧只对代表帧做一次 Real-ESRGAN 超分，再复制到重复位置；E2E 合成测试 192 帧中仅 126 唯一帧需要超分（省 66 帧）。可用 `-NoSrDedup` 关闭；去重复用启用时本次自动关闭 pipe-overlap。
- **按镜头 LUT 应用（Resolve 可选）**：`chair_shot_apply.ps1 -Video <文件> -OutDir <目录>` 先调用镜头体检生成计划（或 `-PlanJson` 复用），切段后用 Resolve Studio 仅对高光过载镜头套用对应 `.cube` 高光压缩 LUT，其余镜头保持原样，可选响度归一化和封面保留，输出 `<base>_graded.mp4`。需本机 Resolve Studio 正在运行；不用 Resolve 的纯分析仍用 `chair_shot_grade.ps1`。
- **源侧统一扫描缓存 / 流水线指纹（阶段2）**：HoldSkip 预扫在补帧前单次解码同时产出保持帧与硬切 SSIM 缓存（`w/source_scan.json`，schema `chair.source_scan.v1`），HoldFix/CutFix 复用；state/meta 记录 `pipelineVersion` 与 `featureKey`，扩展参数变化时续跑不混用旧中间帧。
- **异步全片节奏审计（阶段2）**：交付后后台运行 `chair_cadence_audit.ps1/.py`，全片逐帧帧差 + 滚动中位数找出 freeze-then-jump 疑似卡顿及前后缓冲窗口、周期性与长静止，结果写 `quality_gate/` 与 `meta.quality.cadenceAudit`（`-NoCadenceAudit` 关闭，不阻塞交付）。
- **交付自动双检门禁**：`ve.ps1` 在 verify 后自动运行源素材基线 vs 成片对照（`quality_gate/`），硬失败（时长/帧数/画幅/缺音轨）不交付；WARN 记录 flags/hot 样本供人工复核，可用 `-NoDeliveryQc` 关闭。
- **多音轨音频**：源视频有多条音轨时，成片默认保留所有音轨——主轨沿用处理后的 AAC 256k 并设为默认，额外轨转 AAC 320k/48k（>2ch 384k）非默认并保留 language/title；可用 `-NoExtraAudio` 关闭。已有成片可用 `chair_audio_tracks.ps1 -Video <成片> -Source <源视频>` 只重封装补回额外轨（主轨/视频流复制、保留内嵌封面）。
- **画质与故障工具链**：体检（黑场、冻结、模糊、块效应、响度）、VFI 伪影雷达、自动局部修复（关键帧对齐局部重编码 deblur/deblock/denoise 等）、字幕检查/对齐、重复视频指纹扫描、1080p60/4K60 兼容副档、观感预览、封面更换与内嵌等。
- **手机版批量**：`chair_mobile_parallel.py` 多 worker 从成品库批量生成手机版；`chair_mobile.ps1` 支持 HDR/HLG/10-bit 转 SDR、SAR 纠正和 `standard` / `lite` / `uhd` / `standard120` 四个档位。

### 适合谁 / 不适合谁

- **适合**：想在 Windows + NVIDIA 电脑上把一批动画 / MMD 源**半自动**加工成 4K 120fps 收藏、并愿意按本机路径改脚本的人。
- **不适合**：想用它剪视频、直播/录屏、做通用转码站、或给不懂脚本的人当成品软件分发。它没有安装器、没有统一配置界面、没有跨平台支持，路径和工具目录按作者本机环境写死。

### 入口速查

| 想做什么 | 用哪个 |
|---|---|
| 图形界面单文件/批量处理、查看队列 | `Chair.vbs` / `Chair.bat`（`gui.ps1`） |
| 单条主流水线（可脚本调用） | `ve.ps1`（参数见 `使用说明.txt`） |
| 源目录自动排队挂机 | `auto_shortest_first.ps1` |
| 成片生成手机版 | `chair_mobile.ps1 -Video <成品> -Tier standard120 -OutDir <目录>` |
| 手机版并发批量 | `chair_mobile_parallel.py` |
| 开工前水印角标预检 | `chair_overlay_precheck.ps1 -Video <源>` |
| 按镜头调色体检（只读，LUT建议） | `chair_shot_grade.ps1 -Video <成片/源> [-Start 秒 -Duration 秒] [-CutRel 2.0 -CutThresh 50 -DetectEdges] [-CrossCheck pyscenedetect]` |
| 源素材基线 + 成片对照双检（只读） | `chair_delivery_qc.ps1 -Source <源视频> [-Final <成片>] |
| 已有成片补回额外音轨（非默认轨） | `chair_audio_tracks.ps1 -Video <成片> -Source <源视频> [-OutDir <目录>]` |
| 可选高质去水印（alpha-aware + ProPainter，慢） | `chair_watermark_remove.ps1 -Video <视频> -Mask <同尺寸掩码PNG> -OutDir <目录>` |
| 无损裁片尾/结束卡（流复制，可备份替换） | `chair_trim_tail.ps1 -Video <成片> -CutAt <秒> [-Replace]` |
| 全片节奏审计（只读，可异步） | `chair_cadence_audit.ps1 -Video <成片> [-OutDir <目录>] [-MetaFile <meta>]` |
| 成品体检 / 修复 / 查重 / 字幕 | `chair_inspect.ps1`、`chair_repair_auto.ps1`、`chair_dupe_scan.ps1`、`chair_subtitles*.ps1` |

> 仓库只包含脚本与文档；`tools/` 中的 FFmpeg、RIFE、Real-ESRGAN、ASR 模型与 `ascii/` 的 MSYS2 需要按本机环境准备（约 5GB）。示例路径和部分硬编码规则需要按你的目录修改。


## 运行要求

- Windows 10/11 64 位，系统自带 Windows PowerShell 5.1；无需安装 Python/ffmpeg。
- 补帧/超分/编码依赖 NVIDIA 显卡（RIFE、Real-ESRGAN、NVENC）。
- `tools/`（FFmpeg、RIFE、Real-ESRGAN、ASR venv/模型）与 `ascii/`（MSYS2）约 5GB，属于本地打包的第三方组件，**不纳入 Git**；发布时作为独立组件随包提供并在 P1 阶段建立组件清单与校验。

## 快速开始

1. 双击 `Chair.vbs`（无黑窗口，推荐）或 `Chair.bat`。若 Windows 弹出「打开文件 - 安全警告」，选择「运行」。
2. 拖入视频/文件夹，或用「选择文件」「选择文件夹」；按需勾选补帧/超分/降噪/调色等参数，点击「开始」。
3. 主流水线成片自动交付到 `E:\Video\Complete\<成片名>.mp4`，元数据统一写到 `E:\Video\Complete\_meta\<成片名>.meta.json`（`-DeliverDir` / `-MetaDir` 可改，`-NoDeliver` 退回旧行为）。中间帧、断点、日志与报告仍留在 `输出\`；成功后中间帧 `w\` 自动清理，失败/中断任务的断点保留，可续跑。

完整操作见 [`使用说明.txt`](使用说明.txt)。

## 主要能力（细节）
- **源素材基线 + 成片对照双检**：`chair_delivery_qc.ps1 -Source <源视频>` 只读生成源基线档案；加 `-Final <成片>` 做前后对照——核对时长/帧数比例/画幅/音画漂移、按相对时间对齐抽样的亮度/高光剪切/饱和/对比/清晰度/内容相关性与 ebur128 响度/真峰值，输出 PASS/WARN/FAIL、`delivery_report.md`、`delivery_qc.json` 和左源右成片的 `compare_sheet.jpg`。WARN/热样本用于人工看片定位，硬时长/帧数/画幅/缺失音轨才 FAIL。
- **按镜头调色体检**：`chair_shot_grade.ps1 -Video <成片/源> [-Start 190 -Duration 102]` 按镜头抽样体检（PySceneDetect 思路的 HSV 三通道加权内容分 + 邻域自适应比值 + FlashFilter 闪光抑制/近切点合并；`-DetectEdges` 可加边缘差特征，`-CutRel`/`-CutThresh`/`-MinCutScore` 可调阈值；源帧率局部窗口把切点细化到具体切换帧），只读不改源；对过曝/泛白镜头给出高光肩部压缩 `.cube` LUT 与前后预览图，正常镜头保持不动，黑白高调风格镜头与 HDR 源自动跳过；输出 `grade_plan.json`、`grade_report.md`、`cut_detection.json`（逐样本 HSV/边缘分量档案）、`previews/`，确认后再用 Resolve 按镜头套 LUT。可选 `-CrossCheck pyscenedetect [-PySceneDetectPython <解释器>]` 用外部 PySceneDetect 复核切点（未安装不影响主检测，仅记录差异）。
- **开工前水印预检**：`chair_overlay_precheck.ps1 -Video <成片/源>` 抽帧生成 `overlay_check.jpg` 并提示四角带固定水印/台标可疑区（仅提示，需人工确认，不自动擦除）；队列脚本每个任务开工前自动跑一次，日志看 `[overlay]`/`OVERLAY_SUSPECT`，`-NoOverlayCheck` 可关闭。

- **主流水线 `ve.ps1`**：拆帧 → RIFE 分块补帧 → Real-ESRGAN 超分 → 可选降噪/调色 → NVENC 编码 → 严格帧数校验；失败保留断点，自动重试 GPU 异常。
- **GUI `gui.ps1`**：ASCII 终端风 WPF 界面，单实例锁；拖拽、参数下拉、处理队列、自动队列监控；「工具箱」提供清理、查重、体检、VFI 伪影雷达、字幕质检/对齐、兼容副档、观感预览。
- **自动队列 `auto_shortest_first.ps1`**：按源时长从短到长批量处理，独立于 GUI 运行；状态写入 `输出\_auto_shortest\`，隔离区只保留轻量状态/报告。
  - **低占用模式**：`ve.ps1` / `auto_shortest_first.ps1` 支持 `-LowImpact -LowImpactDelayMs 2500`（GUI 勾选“低占用”）：worker 低于正常优先级，并在每块 RIFE 补帧后让出 2.5 秒；前台全屏或媒体播放器运行时自动在块间等待空闲（`-NoAutoYield` 关闭），适合一边看视频一边后台跑；不能硬性限 GPU 瞬时占用。
- **成片收尾**：自动生成金标封面并内嵌为 `attached_pic`、导出/内嵌软字幕（可选 ASR）、写入 `_meta\*.meta.json`、生成处理报告；成片采用暂存复制 + 大小校验 + 原子改名交付到成品库，交付失败保留工作目录成片可 `-Resume` 重试。
- **配套工具**：`chair_dupe_scan.ps1` 查重、`chair_inspect.ps1` 体检、`chair_vfi_qc.ps1` 伪影雷达、`chair_repair.ps1` 局部修复、`chair_subtitles*.ps1` 字幕、`chair_compat.ps1` 兼容副档、`chair_cleanup.ps1` 安全清理、`chair_cover.ps1` 封面、`chair_finalize.ps1` 一步收尾等。
- **手机版副档 `chair_mobile.ps1`**：`standard`（1080p60 H.264 High@L4.2 + AAC-LC 48k stereo 160k）、`lite`（1080p30 High@L4.0 + AAC 128k）、`uhd`（2160p60 HEVC Main@L5.1 hvc1 + AAC 192k）、`standard120`（1080p120 H.264 High@L5.1，20M target/28M max/CQ17 + AAC 160k，保留 120 帧高画质）；横竖屏与 SAR 非方形像素按显示比例自适应（自动纠正为方形像素）、不放大、faststart、GOP 2s、输出规格强校验。示例：`powershell -File chair_mobile.ps1 -Video "E:\Video\Complete\xxx_120fps.mp4" -Tier standard -OutDir "E:\Video\Mobile"`。
  - HDR10/HLG/10bit 主成片也可生成：先缩到目标手机分辨率，再在 linear 域 hable 色调映射到 bt709 SDR 8bit（10bit SDR 仅降位深）；输出仍校验 H.264/HEVC 规格与 faststart。

## 目录结构

```text
Chair/
├─ VERSION / README.md / CHANGELOG.md    版本与文档
├─ 使用说明.txt / 修复与更新说明.txt      用户手册与历史开发记录
├─ Chair.bat / Chair.vbs                  启动入口
├─ gui.ps1 / ve.ps1 / postproc.ps1        主程序
├─ auto_shortest_first.ps1                自动队列
├─ chair_*.ps1 / chair_*.py               配套工具
├─ lib/                                   可测试的纯函数库（目前 ChairVersion）
├─ scripts/dev-check.ps1                  本地/CI 自检入口
├─ tests/                                 Pester 测试与夹具
├─ assets/                                封面金标透明素材
├─ tools/ (忽略)                          FFmpeg / RIFE / Real-ESRGAN / ASR 运行时与模型
├─ ascii/ (忽略)                          MSYS2 ASCII 字符画环境
├─ output/ 即 输出/ (忽略)                任务目录、w 断点、报告、日志与成片
└─ cache/ (忽略)                          查重帧缓存等
```

（注：上图中 `output/` 仅示意，实际目录名为 `输出/`。）

## 开发与自检

```powershell
# 本地自检：BOM + PowerShell 语法解析 + VERSION/CHANGELOG 一致性 + PSScriptAnalyzer + Pester
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\dev-check.ps1

# 只跑测试
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\dev-check.ps1 -SkipAnalyzer
```

依赖开发模块（首次安装）：

```powershell
Install-Module Pester -Scope CurrentUser -Force -SkipPublisherCheck -MinimumVersion 5.0
Install-Module PSScriptAnalyzer -Scope CurrentUser -Force
```

- 所有 `.ps1` 必须为 **UTF-8 with BOM**；`.gitattributes` 已设置 `*.ps1 -text` 防止 Git 改写字节。
- 当前根目录脚本使用 Windows PowerShell 5.1，请勿引入 PowerShell 7 专属语法。
- 新逻辑优先放进 `lib/` 纯函数并配套 `tests/`；改完运行 `dev-check.ps1`。
- 不要提交 `输出/`、`tools/`、`ascii/`、`gui_settings.json` 或任何运行日志/缓存。

## 发布与更新

- 打发布包：`powershell -NoProfile -ExecutionPolicy Bypass -File scripts\release.ps1 -Force`（会先跑 `dev-check -Ci -SkipAnalyzer`）→ `dist\Chair-<version>.zip`、`dist\Chair-<version>.manifest.json` 与 `.sha256`。发布包只含核心脚本/文档/测试/素材，不含 `tools\`、`输出\`、`gui_settings.json`。
- 先演练：`... -File scripts\chair_update.ps1 -Package dist\Chair-<version>.zip -Target <Chair目录> -DryRun -Json`。
- 正式更新：`... -File scripts\chair_update.ps1 -Package dist\Chair-<version>.zip -Target <Chair目录> -Json`；检测到目标目录的 runner/ve/gui 进程会拒绝，真正更新前先停止队列；更新自动备份到 `<Chair目录>\_backup\update_<时间>\`，健康检查失败自动回滚。
- 回滚：`... -File scripts\chair_update.ps1 -Target <Chair目录> -Rollback <_backup\update_时间> -Json`。
- CI：`.github\workflows\ci.yml` 在 windows-latest 跑 `dev-check -Ci`；无签名/托管发布通道前，发布包仅做本地 SHA-256 完整性校验，不等价于代码签名。

## 版本与变更记录

- 版本遵循 SemVer 2.0.0：`MAJOR.MINOR.PATCH[-预发布][+构建]`；解析与比较在 [`lib/ChairVersion.ps1`](lib/ChairVersion.ps1)，有完整单元测试覆盖官方优先级规则。
- 发版时：更新 `VERSION` → 在 `CHANGELOG.md` 增加同版本小节 → 运行 `scripts\dev-check.ps1` → 打标签。
- `CHANGELOG.md` 面向用户与集成方；`修复与更新说明.txt` 为历史开发流水记录，保留不删。

## 许可证

本项目采用 MIT License，详见 [`LICENSE`](LICENSE)。

本项目为个人自用工具，公开源码不构成对通用适配、任何特定片源处理效果或第三方组件授权的保证；`tools/`、`ascii/` 中的第三方软件/模型遵循各自许可证，不包含在本仓库中。
