# Chair

> **Chair = 把「轮椅子 (Wheelchair)」的 Wheel 拆掉，只剩 Chair。**
> 名字取自「轮椅上的人」——一个**自用、半自动**的视频后期处理流水线：4K / 120fps 补帧、超分、降噪、调色、编码，以及自动队列、封面、字幕、体检、修复和手机版副档。
>
> **这是个人自用项目，不是开箱即用的通用软件。** 脚本里保留着本机路径（如 `F:\Chao Fen\Chair`、`E:\Video\...`），运行依赖本地 `tools/`（FFmpeg、RIFE、Real-ESRGAN、ASR 模型，约 5GB）与 `ascii/`（MSYS2）；**这些第三方组件不在本仓库里**。本项目不做通用配置适配，不保证在其他机器/其他片源上直接可运行，也不提供安装器或技术支持；公开仓库仅用于分享源码与实现思路，按现状（AS IS）提供，使用前请自行修改路径、准备工具与模型。

当前版本：见 [`VERSION`](VERSION)（SemVer 2.0.0）。用户手册见 [`使用说明.txt`](使用说明.txt)，逐次改动见 [`CHANGELOG.md`](CHANGELOG.md)，详细开发记录见 [`修复与更新说明.txt`](修复与更新说明.txt)。


## 运行要求

- Windows 10/11 64 位，系统自带 Windows PowerShell 5.1；无需安装 Python/ffmpeg。
- 补帧/超分/编码依赖 NVIDIA 显卡（RIFE、Real-ESRGAN、NVENC）。
- `tools/`（FFmpeg、RIFE、Real-ESRGAN、ASR venv/模型）与 `ascii/`（MSYS2）约 5GB，属于本地打包的第三方组件，**不纳入 Git**；发布时作为独立组件随包提供并在 P1 阶段建立组件清单与校验。

## 快速开始

1. 双击 `Chair.vbs`（无黑窗口，推荐）或 `Chair.bat`。若 Windows 弹出「打开文件 - 安全警告」，选择「运行」。
2. 拖入视频/文件夹，或用「选择文件」「选择文件夹」；按需勾选补帧/超分/降噪/调色等参数，点击「开始」。
3. 主流水线成片自动交付到 `E:\Video\Complete\<成片名>.mp4`，元数据统一写到 `E:\Video\Complete\_meta\<成片名>.meta.json`（`-DeliverDir` / `-MetaDir` 可改，`-NoDeliver` 退回旧行为）。中间帧、断点、日志与报告仍留在 `输出\`；成功后中间帧 `w\` 自动清理，失败/中断任务的断点保留，可续跑。

完整操作见 [`使用说明.txt`](使用说明.txt)。

## 主要能力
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
