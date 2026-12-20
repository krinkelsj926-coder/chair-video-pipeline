# 更新日志

本文件记录 Chair 面向用户的变更，格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [Semantic Versioning 2.0.0](https://semver.org/lang/zh-CN/)。
历史逐次开发记录（含详细修复过程）仍保存在 `修复与更新说明.txt`。

## [Unreleased]

### Added
- 待后续迭代补充。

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
