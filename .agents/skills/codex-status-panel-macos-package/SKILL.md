---
name: codex-status-panel-macos-package
description: 在 Codex 状态面板主工作区的 release 分支构建、签名打包和本机重装验收，检查辅助功能授权能否跨版本沿用。
---

# Codex 状态面板打包与安装

开发分支先合入本地 `release`。主工作区切到 `release` 并确认干净后才可构建、打包或安装，先运行 `zsh scripts/release-policy.zsh check`。从主工作区读取 AGENTS.md 和引用的共享规范。仅打包的请求到 ZIP 校验为止。

1. 用 Git 核实目标 worktree 和当前提交。用户指定新版本时同步 `Resources/Info.plist` 的版本与构建号和 `README.md` 当前版本，运行 `git diff --check` 和 `plutil -lint`。默认 build 加一，已有同一目标版本时沿用该构建号。只更新版本而未要求打包时按项目规则完成静态验证。
2. 在主工作区调用本 Skill 的 `scripts/package.zsh .`。仅从当前已提交的 Git 快照隔离构建，保留来源 SHA。签名身份使用本 Skill 的 `signing/local/identity.txt` 和登录钥匙串。首次配置、迁移及验收见[签名说明](references/signing.md)。
3. 包含 Orca 定位变更时，在同一来源运行 `/bin/zsh Research/orca-exact-tab-locator/verify-offline.sh`。其他功能验证按目标仓库规则执行。正式发布包运行仓库隐私审计。
4. 本机安装调用 `scripts/install.zsh <ZIP>`。脚本在卸载前检查新版是否满足现装版的签名要求，再备份旧安装和用户配置、依次运行包内卸载与安装、校验签名及 SHA-256、检查启动状态并生成安装预览。首次从临时签名迁移到固定签名时使用 `--migrate-signing`，安装后由用户在系统设置授权一次。用下一次不同构建重装，在实际启动的面板中点击 Orca 任务，确认授权是否沿用。

5. 未验收或验收失败时停留在本地 `release`。用户明确确认当前提交验收通过后才运行 `zsh scripts/release-policy.zsh accept <完整提交SHA>`。验收后按授权推送 `release`，用 `zsh scripts/release-policy.zsh merge-main` 快进合入 `main`。不得自动推送，提交变化须重新验收。

## 产物与清理

- 主工作区的 `dist/` 保存版本 ZIP，同版本已存在时停止。`build/package.*/` 保留来源提交。脚本退出时清理隔离快照和临时目录。
- 仅验包用 `install.zsh <ZIP> --verify-only`。重装保留校验记录、日志和预览，全部通过后才将安装前的 App、配置和启动项等轮换到 `~/Library/Application Support/CodexStatusPanelBackups/package-skill/previous.zip`。此私有备份含用户数据，不可分发。首次安装没有旧 App 时不轮换。
- 恢复失败时保留现场并报告备份位置。只清理本次新建且不再使用的副本，保留验收记录和回滚备份。

签名配置仅使用主工作区内的私有目录，不向其他工作区复制签名材料。
