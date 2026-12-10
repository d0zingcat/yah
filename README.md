# YaH

YaH 是 iOS 中文键盘和 macOS 输入法。两端在安装后下载 Rime 雾凇拼音词库，下载完成即可离线输入中文。iOS 版还支持语音听写。

## 界面预览

<p>
  <img src="docs/screenshots/ios-keyboard.png" alt="YaH iOS 全拼键盘和候选栏" width="240">
  <img src="docs/screenshots/ios-candidates.png" alt="YaH iOS 展开候选，可按字数筛选" width="240">
  <img src="docs/screenshots/ios-home.png" alt="YaH iOS 主应用的输入统计与设置入口" width="240">
</p>

## 安装与启用

<p>
  <a href="https://testflight.apple.com/join/wU1RSDJ6"><img src="docs/downloads/testflight.png" alt="通过 TestFlight 安装 YaH（iPhone 和 iPad）" width="164" height="48"></a>
  <a href="https://github.com/d0zingcat/yah/releases/latest/download/YaH-macOS.pkg"><img src="docs/downloads/macos.png" alt="下载 YaH macOS 安装包" width="164" height="48"></a>
</p>

### iPhone 和 iPad

1. 在设备上点击上方 TestFlight 图标打开公测邀请。测试版本通过 Apple 审核后，即可通过 TestFlight 安装。
2. 打开 YaH，等待雾凇拼音词库下载。前往「设置 → 通用 → 键盘 → 键盘 → 添加新键盘」，选择 YaH。
3. 打开任意输入框，长按地球键切换到 YaH。输入 `nihao`，点候选词「你好」。

### macOS

需要 macOS 13 或更新版本。

1. 点击上方 macOS 图标，下载并打开最新版本的 `.pkg` 安装包。
2. 安装完成后，在「系统设置 → 键盘 → 文字输入 → 编辑」添加 YaH 输入源。如果列表中还没显示 YaH，注销并重新登录后再试。

首次切换到 YaH 后会自动下载雾凇拼音词库。下载中断时，可在输入法菜单中选择「下载雾凇拼音词库」。

YaH 会在后台检查并下载更新，在输入法退出时安装。切换至 YaH 后，也可以在菜单栏的输入法菜单中选择「检查更新…」。

查看 [macOS 发布记录](https://github.com/d0zingcat/yah/releases)。

## iOS 功能

- **拼音输入**支持全拼、九宫格、小鹤双拼和自然码双拼，可切换简体及不同地区的繁体字形。
- **候选栏**支持横向滚动，展开后可按字数筛选，也可逐段选词。
- **语音听写**支持从键盘发起单次听写、开启连续听写，也可用 Siri 或快捷指令开始录音。
- **词库和输入方案**支持导入社区 Rime 方案、添加个人词条和导出个人词库。

查看 [iOS 使用指南](docs/ios-guide.md)，了解输入示例、词库导入及语音权限与转写设置。每个 TestFlight 构建的改动见 [更新日志](CHANGELOG.md)。

## 开发与维护

用 Xcode 打开 `YaH.xcodeproj`，选择 `YaH` 构建 iOS 主应用与扩展，或选择 `YaHMac` 构建 macOS 输入法。

从源码安装 macOS 输入法时，在仓库根目录运行 `Tools/install-mac.sh`，将 YaH 安装到当前用户的输入法目录。

- [系统架构与设备验收](DESIGN-AND-EXECUTION.md)
- [iOS 键盘回归测试](Tests/KeyboardUI/README.md)
- [TestFlight 发布流程](TESTFLIGHT.md)
- [macOS 发布流程](docs/macos-release.md)

## 雾凇拼音数据

[`Shared/RimeData`](Shared/RimeData) 内的雾凇拼音数据来自 [iDvel/rime-ice@927e1cf](https://github.com/iDvel/rime-ice/tree/927e1cf1d3eeb9bf4be85e3f684dba4dd485b6f6)，按 [GPL-3.0](Shared/RimeData/LICENSE) 分发。保留了全拼、英文混输、部件反查、Lua 和表情所需的文件。YaH 调整了 `default.yaml`，列出全拼、九宫格、小鹤双拼和自然码双拼方案，每页四个候选。简繁转换的配置和词典来自 [librime-xcframework 1.17.0-pack.10.0.0](https://github.com/ghostflyby/librime-xcframework/tree/1.17.0-pack.10.0.0/Sources/RimeOpenCCData)，许可见 [OpenCC copyright](Shared/RimeData/opencc/copyright)。

`Shared/RimeData/build` 是用 librime 1.17.0 预部署的配置和词库。更新上游数据后，用同版本的 `rime_deployer` 在空目录里重新部署，再替换 `build` 中的文件。预部署使键盘可以直接读取下载后的词库。应用内保留配置、Lua、OpenCC 和中英混输资源，词库文件按 [下载清单](Shared/RimeData/download.json) 中固定的 YaH GitHub 提交下载。更新词库或方案配置后，先将对应的 RimeData 提交发布到公开仓库，再执行 `python3 Tools/rime-download-manifest.py <commit>` 更新清单。

```sh
data="$PWD/Shared/RimeData"
work="$(mktemp -d)"
# 使用临时副本，避免部署器复用仓库里的预编译数据。
mkdir "$work/source" "$work/user"
cp -R "$data/." "$work/source/"
mv "$work/source/build" "$work/previous-build"
rime_deployer --build "$work/user" "$work/source" "$work/build"
```
