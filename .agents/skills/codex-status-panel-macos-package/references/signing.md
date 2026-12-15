# macOS 签名与迁移

## 日常打包使用登录钥匙串

`codesign` 根据 `signing/local/identity.txt` 中的证书指纹，从 macOS 的钥匙串搜索列表找到证书和对应私钥。按此项目的日常配置，证书和私钥存放在用户的登录钥匙串中。`panel-signing.cer` 是该证书的公钥证书副本，`panel-signing.p12` 是证书和私钥的加密备份，供换 Mac 或恢复钥匙串时导入。

## 让辅助功能授权跨版本沿用

macOS 通过代码签名里的指定要求（Designated Requirement）识别应用。临时签名的要求绑定当次构建的代码哈希。用固定证书签名后，日常更新应保持 Bundle ID `io.github.mayday-materials.codex-status-panel`、安装路径 `~/Applications/Codex 状态面板.app` 及兼容的签名要求。面板自带的 Orca 定位命令会检查辅助功能授权。 [Apple TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)

## 固定签名身份

1. 准备证书和对应私钥。已有 Apple 的 `Developer ID Application` 证书时可直接使用。本机验收也可在「钥匙串访问 → 证书助理 → 创建证书」中创建自签名根证书，将证书类型选为「代码签名」，并在本机配置代码签名信任。使用该证书的辅助功能授权是否能跨版本沿用，按下方流程实测。 [Apple TN2206](https://developer.apple.com/library/archive/technotes/tn2206/_index.html)
2. 将证书和私钥存入登录钥匙串，然后用 `security find-identity -v -p codesigning` 确认该身份可用。
3. 将所选证书指纹单独写入 `signing/local/identity.txt` 一行。配置目录归调用的 Skill 所有。以下命令从存放 Skill 的仓库根目录运行，可将同一签名身份用于其他工作区。

```zsh
PANEL_SKILL="$PWD/.agents/skills/codex-status-panel-macos-package"
"$PANEL_SKILL/scripts/package.zsh" "$TARGET_WORKTREE"
```

将 `TARGET_WORKTREE` 设为目标工作区的路径。环境变量 `CODEX_STATUS_PANEL_SIGNING_IDENTITY` 优先于文件配置。打包缺少签名配置或签名失败时会停止。仅验证 ZIP 构建时可显式设为 `-`，生成的临时签名包可用 `install.zsh <ZIP> --verify-only` 做完整性检查。

如已有专用钥匙串，可放在此 Skill 的 `signing/local/signing.keychain-db` 并在构建前解锁。该文件存在时，脚本会将它通过 `--keychain` 交给 `codesign`。

## 首次迁移与验收

1. 用固定身份签出首个验收包。从临时签名迁移时运行 `scripts/install.zsh <ZIP> --migrate-signing`。安装后在「系统设置 → 隐私与安全性 → 辅助功能」开启「Codex 状态面板」。若旧条目已显示开启但仍提示授权，移除旧条目，再加入当前安装路径的 App 并开启。点一次面板里的 Orca 任务，确认授权已生效。
2. 用同一身份打包另一次有实际代码或构建号变化的构建。直接运行 `scripts/install.zsh <ZIP>`。脚本在卸载之前用新版检查现装版的签名要求。检查失败时核对证书和 Bundle ID。只有计划迁移签名身份时才使用 `--migrate-signing`。
3. 重装后在实际运行的面板里再点一次 Orca 任务，确认没有出现辅助功能提示，且 Orca 打开了对应会话。签名检查记录的是新版是否保持签名身份，授权是否沿用由这一步确认。换 Mac、换 macOS 用户或系统权限被重置时，从系统设置重新授权。

## 迁移与归档

- 若配置时已将 `.p12` 备份口令存入登录钥匙串，可在「钥匙串访问」中按服务名 `io.github.mayday-materials.codex-status-panel.signing-backup` 和证书指纹查找对应条目。
- `signing/local/` 已加入 Git 忽略规则。换 Mac 时，通过受保护的渠道转移 `identity.txt` 和加密的专用钥匙串或加密的 `.p12`。使用 `.p12` 时，在目标 Mac 将它导入钥匙串。密码、Apple API Key 和公证凭证交由钥匙串或秘密管理系统保管。迁移后用 `security find-identity` 确认证书指纹及对应私钥可用，再运行同一打包命令。
- 每次构建由 `codesign` 根据 App 内容重新生成 `Contents/_CodeSignature/CodeResources`。历史版本的文件可留档。新版签名复用证书和私钥。
- 外部分发通常还需要 Hardened Runtime、可信时间戳与 Apple 公证。项目工具完成代码签名。正式分发按仓库发布流程操作，公证使用本机钥匙串中的 `notarytool` 凭证配置名。
