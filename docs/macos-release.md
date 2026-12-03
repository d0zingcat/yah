# YaH macOS 发布

发往 `main` 的 PR 和 `main` 的更新会构建 Apple Silicon 与 Intel 通用版 `YaHMac`，检查 `.pkg` 载荷和签名，并运行输入法回归测试。推送指向 `main` 的 `macos-vX.Y.Z` 标签会启动签名和发布。两个流程都使用 [macOS workflow](../.github/workflows/macos.yml)。

## 配置 GitHub Actions

准备 Apple Developer 团队 `8ZT5SZDD42` 的 Developer ID Application 和 Developer ID Installer 证书及各自的私钥。从「钥匙串访问」将两套身份一起导出成有密码的 `.p12`。另准备可以使用 Apple 公证服务的 App Store Connect 团队 API 密钥。

在 `Settings → Secrets and variables → Actions` 配置以下仓库 Secrets。文件用 `base64 < 文件路径` 编码后填入对应字段。

| Secret | 值 |
| --- | --- |
| `YAH_MAC_SIGNING_P12_BASE64` | 含两套 Developer ID 身份的 `.p12`，base64 编码 |
| `YAH_MAC_SIGNING_P12_PASSWORD` | `.p12` 的导出密码 |
| `YAH_MAC_NOTARY_KEY_BASE64` | App Store Connect 团队 API 密钥 `.p8`，base64 编码 |
| `YAH_MAC_NOTARY_KEY_ID` | App Store Connect API Key ID |
| `YAH_MAC_NOTARY_ISSUER_ID` | App Store Connect API Issuer ID |
| `YAH_SPARKLE_PRIVATE_KEY` | Sparkle `generate_keys -x` 导出的密钥文件原文 |

从项目使用的 Sparkle 版本获取 `bin/generate_keys`。运行 `generate_keys --account yah-macos` 创建密钥对，将输出的公钥填入同一页面下的仓库变量 `YAH_SPARKLE_PUBLIC_KEY`。用 `generate_keys --account yah-macos -x <安全目录中的私钥路径>` 导出私钥，并将文件内容填入对应 Secret。之后的发布沿用同一密钥对。

## 发布新版本

把用户可见的改动写入 [更新日志](../CHANGELOG.md)，再从已合入 `main` 的提交创建一个递增的标签，例如 `macos-v0.1.0`。标签版本用作显示版本，构建号的首段加一（例如 `1.1.0`），以符合 macOS 构建号格式。

```sh
git switch main
git pull --ff-only origin main
git tag -a macos-v0.1.0 -m 'YaH macOS 0.1.0'
git push origin refs/tags/macos-v0.1.0
```

CI 生成公证后的 `YaH-macOS.pkg`，以及 Sparkle 使用的 `YaH-macOS.zip` 和 `appcast.xml`。核对签名后，CI 将三个文件上传到同一个 Release 草稿，再发布并标记为 Latest。若任务在上传阶段中断，可以重跑以继续填充同一草稿。

README 下载图标和应用的更新源都依赖 GitHub 的 Latest 指向 macOS Release。发布其他平台的 GitHub Release 时，请保留 macOS Release 为 Latest。若已发布版本需要修复，请创建下一个 macOS 版本。

首次发布后，下载 `.pkg`，确认安装在 `~/Library/Input Methods/YaHMac.app`，再从「系统设置 → 键盘 → 文字输入」添加并试用 YaH。第二次发布后，从旧版 YaH 的输入菜单检查更新，完成更新后确认仍能正常输入。
