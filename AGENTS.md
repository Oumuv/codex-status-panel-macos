# Repository Guidelines

## 项目结构与模块组织

`Sources/CodexStatusPanel/` 存放 Swift/AppKit 产品代码：`main.swift` 负责 CLI 分发和应用启动，`AppDelegate.swift` 管理生命周期，视图、配置、服务客户端与任务状态分别放在同名职责文件中。`Resources/` 保存 `Info.plist`、默认 JSON 配置和图片资源；`scripts/` 提供构建、测试、发布及隐私审计脚本；`package/` 保存面向用户的安装、检查和卸载命令。`build/` 与 `dist/` 是生成目录，不应提交。

## 构建、测试与开发命令

项目要求 macOS 12.3+ 和 Xcode Command Line Tools。

```bash
./scripts/build.sh
zsh scripts/tests/test-regression.sh
zsh scripts/tests/test-visual.sh
zsh scripts/tests/test-release.sh
./build/Codex\ 状态面板.app/Contents/MacOS/CodexStatusPanel --self-test-placement
./scripts/privacy-audit.sh
```

`build.sh` 调用项目打包 Skill 构建 `arm64` 与 `x86_64` 通用 App。准备 ZIP 时使用 `.agents/skills/codex-status-panel-macos-package/scripts/package.zsh .`。功能修改后运行 `test-regression.sh`，它会重新构建 App，包含离线配置、Pi 桥接和视觉回归。定位逻辑变更时补跑 placement 自测，发布前必须运行隐私审计。仅更新版本号时，Codex 不执行构建或回归测试，只做版本一致性和配置格式的静态检查，由用户重新安装后人工验证。

`test-release.sh` 默认用临时 Git 仓库检查发布策略。加 `--package` 时改为构建和打包测试 App，并在临时目录验证安装回滚。所有含构建的命令只能从干净的主工作区 `release` 执行。

## 编码风格与命名约定

Swift 使用 4 空格缩进，类型采用 `UpperCamelCase`，函数、属性和局部变量采用 `lowerCamelCase`。优先保持每个文件职责单一；不参与继承的类声明为 `final`，实现细节使用 `private`。AppKit 回调中明确处理对象生命周期，异步闭包优先使用 `[weak self]`。错误信息应包含上下文并写入标准错误，不要静默忽略失败。Zsh 脚本保留 `set -euo pipefail`，常量和路径变量使用大写蛇形命名。

## 测试指南

仓库目前没有 XCTest 或覆盖率门槛，回归测试以内置 CLI 自测和 Zsh 集成脚本为主。新增可独立验证的逻辑时，在 `CommandLineTools.swift` 增加确定性自测，并在 `main.swift` 注册 `--self-test-<area>` 参数。优先扩展已有测试，新增 Zsh 测试按 `scripts/tests/test-<主题>.sh` 命名。涉及界面时使用 `--render-preview <输出.png>` 生成预览并实际检查图片。

## UI 动效交付与视觉验收

动效实现前必须明确触发条件、循环方式、停止条件、减少动态效果行为，以及不同状态和同状态多任务的聚合规则。任务行消失、面板隐藏、窗口被遮挡或视图销毁时必须停止并移除对应动画。

素材视觉中心不得默认使用 `NSImageView` 或素材画布中心；应通过 Alpha 边界或可复现的主体分割得到视觉中心。光环、粒子和其他同源效果必须共享一个几何中心，禁止分别手调补偿值。

涉及光环或粒子位置时，最终验收必须基于 `--render-preview` 生成的 PNG，并运行 `zsh scripts/tests/test-visual.sh`。绿球与外环中心误差不得超过 `0.5pt`，外环横纵直径差不得超过 `0.5pt`，且不得接触预览边界。静态像素检查不能替代对动画节奏和生命周期的实际运行检查。

会重写 `build/` App 的构建和集成测试必须串行执行，不能与读取同一 App 的自测、签名检查或预览命令并发。安装验证需比较用户配置安装前后 SHA-256、安装二进制与 release 二进制 SHA-256，并使用已安装二进制重新生成关键预览。

用户明确要求重装或本机安装验证时，必须先备份当前安装并记录用户配置 SHA-256，再依次执行卸载脚本和 release 包中的安装脚本；禁止用直接覆盖 App 代替卸载重装。安装后必须确认用户配置未变化、安装二进制与 release 二进制一致，并使用已安装二进制生成关键预览。安装失败时应使用安装前备份恢复。

完整流程见 `.docs/superpowers/specs/2026-09-20-macos-panel-animation-delivery-workflow.md`，多任务动画目标规则见 `.docs/superpowers/specs/2026-09-20-task-animation-concurrency-design.md`。历史规范里的集成测试、视觉测试和像素校验器分别对应 `scripts/tests/` 下的 `test-regression.sh`、`test-visual.sh` 和 `verify-visual.swift`。

## 开发与发布流程

- `main` 保留已验收的版本，`release` 用于本地集成和验收。每个开发任务使用独立 worktree 和开发分支，日常修改、静态检查和不含构建的测试在开发工作区进行。主工作区指原始克隆所在目录，和当前检出的分支无关。禁止另建工作区占用 `release`。
- 每次为新任务创建独立工作区或开发分支前，必须成功 fetch 仓库配置中的目标远端，并确认该远端 `release` 的准确 SHA；只能从本次 fetch 得到的远端跟踪 `release` 或其对应准确 SHA 创建。禁止将本地 `release`、本地 `main`、旧缓存引用或其他开发分支作为新任务基线。fetch 失败或无法确认远端引用新鲜度时，停止创建并报告，不自动降级到其他基线。
- 开发分支经复核、静态检查并提交后，先在干净的主工作区切换至本地 `release`，合入开发分支。已有待验收内容必须保留，禁止直接合入 `main`。冲突应无损解决，语义不清时询问用户。
- 每轮 `release` 集成新可交付内容后、打包前，统一递增 `Resources/Info.plist` 中的版本号并同步 README 当前版本：默认 patch 与 `CFBundleVersion` 各加 1，用户指定 minor 或 major 时遵循指定。同一交付批次可包含多次合并及辅助修复，但只统一递增一次；纯版本号或规则同步不再触发递增，避免递归。不得重复覆盖同版本已交付包。源版本变更不代表已安装 App 已更新，安装状态须单独验证。
- 所有 App 构建、包含构建的测试、打包、本机安装和重装只能在主工作区检出 `release` 且工作区干净时串行执行。禁止跨工作区调用、带入未提交改动或在开发分支构建。安装沿用备份、卸载重装、SHA-256 校验及失败恢复规则。
- 未验收或验收失败的 `release` 仅保留在本地，禁止推送远端或合入 `main`。按任务完成回归、隐私审计、安装检查和实际使用验收后，用户明确确认该版本通过，才可执行 `zsh scripts/release-policy.zsh accept <完整提交SHA>`。构建或安装成功不自动算通过。提交变化后须重新验收。
- 本仓库使用 `zsh scripts/release-policy.zsh enable-hooks` 启用本地推送和主分支保护。验收后，按授权推送该提交到远端 `release`，通过 `zsh scripts/release-policy.zsh merge-main` 将同一提交快进合入 `main`。主线分叉时先在 `release` 集成并重新验收。验收记录不授予推送权限，禁止绕过钩子。
- worktree 中引用的共享规范即使被 Git 忽略，也必须通过明确路径读取；无法读取时说明缺失，不得默默跳过。不提交敏感本地配置。
- 任务或发布完成后，先确认审查和必要测试通过、成果已提交、没有未保留的改动，且相关工作区和分支没有仍在运行的任务或其他依赖。获得用户对当前任务及目标远端的明确授权后，才可推送相应成果；未获授权，不推送或进行远端发布。
- 收尾清理前核对目标远端的准确提交 SHA，确认成果已完整保存在远端，并保留必要备份和验收材料。仅清理已结束、无依赖且无未保留改动的临时工作区和已合并开发分支，不得影响已安装 App、用户配置或其他任务。
- `main` 和 `release` 是长期分支，必须保留。删除远端开发分支仍需针对性授权。

## 提交与 Pull Request

现有历史使用 `类型:版本 简要说明`，例如 `feat:v1.2.1 main职责拆分`。提交应聚焦一个逻辑变更，避免混入生成物或个人配置。Pull Request 需说明动机、影响范围、验证命令与结果；关联相关 Issue。界面或素材变更须附前后截图，并说明 macOS 版本及显示器场景。

## 安全与配置

不要提交 API Key、个人绝对路径、日志、运行状态或用户的 `panel-config.json`。默认配置只在 `Resources/default-panel-config.json` 中维护，新增字段需提供安全默认值并验证旧配置兼容性。发布前检查压缩包不包含 `.env`、日志或健康状态文件。
