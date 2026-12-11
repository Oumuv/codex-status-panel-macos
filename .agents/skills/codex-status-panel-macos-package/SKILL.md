---
name: codex-status-panel-macos-package
description: 为 Codex 状态面板 macOS 项目更新版本、签名打包或在本机重装验收，并检查辅助功能授权能否跨版本沿用。适用于该项目任意 Git worktree 或克隆。
---

# Codex 状态面板打包与安装

用户明确要求打包、安装或重装时，直接执行请求覆盖的本地操作。仅打包的请求到 ZIP 校验为止。构建前读取目标工作区的 AGENTS.md 及它引用的适用规范。按当前验收来源构建私有验收包，正式产物取该仓库规定的干净 release 提交。提交、远端推送、发布和公证上传遵循各自的授权边界。

1. 用 Git 核实目标 worktree 和当前提交。用户指定新版本时同步 `Resources/Info.plist` 的版本与构建号和 `README.md` 当前版本，运行 `git diff --check` 和 `plutil -lint`。默认 build 加一，已有同一目标版本时沿用该构建号。只更新版本而未要求打包时按项目规则完成静态验证。
2. 调用 `scripts/package.zsh <repo>`。要包含当前工作区已跟踪的未提交改动时传 `--working-tree`，并先核对 diff 的范围。脚本从 Git 快照隔离构建，保留来源提交及补丁。日常打包读取 `signing/local/identity.txt` 的证书指纹，由 `codesign` 使用登录钥匙串里对应的证书和私钥签名。`panel-signing.cer` 和 `panel-signing.p12` 用于备份恢复。跨工作区时调用同一份已配置的 Skill，并传入目标仓库路径。首次配置证书、迁移签名和验证授权的操作见[签名说明](references/signing.md)。
3. 包含 Orca 定位变更时，在同一来源运行 `/bin/zsh Research/orca-exact-tab-locator/verify-offline.sh`。其他功能验证按目标仓库规则执行。正式发布包运行仓库隐私审计。
4. 本机安装调用 `scripts/install.zsh <ZIP>`。脚本在卸载前检查新版是否满足现装版的签名要求，再备份旧安装和用户配置、依次运行包内卸载与安装、校验签名及 SHA-256、检查启动状态并生成安装预览。首次从临时签名迁移到固定签名时使用 `--migrate-signing`，安装后由用户在系统设置授权一次。用下一次不同构建重装，在实际启动的面板中点击 Orca 任务，确认授权是否沿用。

本 Skill 随 Git 提交进入其他 worktree 或克隆。可从任意目录传入仓库路径，签名工具从当前 Skill 的 `signing/local/` 读取本机配置。手动迁移 Skill 时复制版本控制中的文件，签名材料按[签名说明](references/signing.md)单独迁移。安装备份保存在各次运行创建的私有目录。
