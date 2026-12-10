# YaH 系统架构与设备验收

## 代码入口

| 模块 | 职责与入口 |
| --- | --- |
| iOS 主应用 | [YahApp.swift](Host/YahApp.swift) 负责键盘启用引导，以及输入、听写、键盘三个原生标签页的导航；听写页负责录音流程和结果发布。[VoiceRecorder.swift](Host/VoiceRecorder.swift) 管理麦克风、音频会话、分段录音和待机截止时间。[HostReturn.swift](Host/HostReturn.swift) 尝试从 YaH 返回支持的应用。 |
| iOS 键盘 | [Keyboard.swift](Keyboard/Keyboard.swift) 处理触点、方案切换和听写控制，经 `textDocumentProxy` 往当前输入框上屏。[CandidatePanel.swift](Keyboard/CandidatePanel.swift) 管理展开候选和字数筛选。 |
| macOS 输入法 | [main.swift](Mac/main.swift) 用 InputMethodKit 接收物理按键，显示组字和候选，将确认的文字交给客户端。数字键选候选，空格确认首选，回车提交原始按键或完成已选片段，Page Up / Page Down 翻页。 |
| 共享组字与词库 | [Composition.swift](Shared/Composition.swift) 管理拼音、已选片段及撤回。[RimeSession.swift](Shared/RimeSession.swift) 封装 librime 会话。[RimeData](Shared/RimeData) 提供预部署数据，词库在安装后下载。[SchemeImporter.swift](Host/SchemeImporter.swift) 在主应用部署导入的方案，键盘读取导入结果。更新词库时按 README 的部署步骤操作。 |
| 输入统计 | [InputDashboard.swift](Host/InputDashboard.swift) 展示日、周、月统计和输入等级。[InputStatistics.swift](Shared/InputStatistics.swift) 在 SQLite 中按设备本地日期存储手打与语音的提交字数。每个非空白 Swift `Character` 计一字，退格不扣减，听写在成功领取最终结果并上屏后计数。 |
| 界面语言 | [Localization.swift](Shared/Localization.swift) 解析跟随系统、简体中文和英文选项。主应用写入 App Group 偏好，键盘显示时读取最新选项。 |

## iOS 听写的进程与状态

1. **准备。** 键盘的麦克风入口需要「允许完全访问」和可编辑输入框。没有有效的待机会话时，键盘通过链接打开 YaH，由主应用在前台准备音频会话。返回原输入框后继续本次听写。自动返回取决于宿主，有需要可用系统返回入口或应用切换器。若链接被拦截，先打开 YaH，从设置手动准备单次听写或开启语音待机。
2. **采音。** 主应用持有音频会话。待机模式可选仅单次、3 分钟或 10 分钟。单次模式在一段录完后结束，连续模式在有效会话内可逐段录音。主应用默认通过 `AVAudioEngine` 和 `AVAudioApplication.setInputMuted` 在各段之间静音。各段音频保留在主应用侧，结束待机、会话到期或锁屏导致受保护数据不可用时释放音频资源。
3. **交接。** [VoiceHandoff.swift](Shared/VoiceHandoff.swift) 在 App Group `group.local.yah.voice` 内保存有时效的待机、录音、命令、结果和重试标识，并用 Darwin 通知传递状态变化及停止、取消信号。键盘记录发起录音的文档标识，自动回填前检查目标输入框并领取结果，防止同一结果重复上屏。录音波形属于进行中的反馈，最终文字由转写完成后交付。
4. **转写。** [VoiceConfiguration.swift](Shared/VoiceConfiguration.swift) 通过共享 Keychain 保存服务配置，[VoiceTranscription.swift](Shared/VoiceTranscription.swift) 使用配置的 ElevenLabs HTTPS 端点。转写失败时，若录音仍在有效期内，可重试同一段。用户也可以在主应用单独录音，编辑、复制或主动送到键盘。

主应用的「转写历史」支持复制、删除和设置保留天数。历史记录由主应用在本机保存，键盘通过 App Group 的短期交接结果回填。[VoiceHistory.swift](Shared/VoiceHistory.swift)

键盘可见时，刷新控制器收到 Darwin 状态通知便立即刷新。单次定时器提供兜底，空闲时每 1 秒检查，录音、转写或等待交接等活动期间每 100 毫秒检查。键盘离开屏幕后停止定时检查并注销通知。语音入口和录音反馈界面由独立文件实现。[刷新控制器](Keyboard/KeyboardVoiceRefresh.swift) · [语音反馈界面](Keyboard/KeyboardVoiceFeedback.swift)

### 首次打开 YaH 后返回原应用

Build 53–54 的 iOS 26.4+/27 真机记录显示，从键盘打开 YaH 时，键盘侧 `parent._hostBundleID`、主应用侧 `_UIRemoteKeyboards.currentState.sourceBundleIdentifier` 和公开的 `UIOpenURLContext.options.sourceApplication` 均返回 `nil`。Build 54 移除了等待来源标识的两秒延迟。启用自动返回且已有来源标识能匹配 `KnownAppSchemes` 时，YaH 才尝试通过 URL 打开原应用；找不到匹配时，待机就绪后立即展示手动返回引导。用户可以点左上角系统返回入口，或沿底部 Home 指示条右滑切回原应用。此后待机有效期间可逐段录音。

## 构建和验收

从待验收的 checkout 或 worktree 根目录构建 YaH 和 YaHMac。[仓库构建命令](AGENTS.md#build-and-verification)

使用专用 iPhone 模拟器跑键盘回归。改动涉及 macOS 时运行组字回归，再安装输入源到 TextEdit 实测。执行完清理本次构建产物。[iOS 键盘测试](Tests/KeyboardUI/README.md) · [macOS 组字测试](Tests/MacComposition/README.md) · [产物清理](AGENTS.md#build--artifact-cleanup)

在 macOS 仓库根目录可独立验证交接存取和日志锁。命令结束后会删除临时缓存与可执行文件。[验证源码](Tests/VoiceHandoffValidation.swift)

```sh
(work=$(mktemp -d) && trap 'rm -rf "$work"' EXIT && \
  swiftc -module-cache-path "$work/cache" -D VOICE_HANDOFF_VALIDATION \
  -import-objc-header Shared/VoiceNotifications.h Shared/VoiceHandoff.swift Shared/Localization.swift \
  Tests/VoiceHandoffValidation.swift -o "$work/validate" && "$work/validate")
```

| 场景 | 操作与通过条件 |
| --- | --- |
| 基础输入 | iPhone 断网后，在备忘录分别用全拼 `nihao`、九宫格 `64426`、小鹤 `hfkk`、自然码 `hfky` 选出「你好」「你好」「很快」「很快」。检查候选翻页、按字数筛选、分段选词后退格修改，以及深浅色下的按键落点。iPad 横屏复测九宫格、数字、Tab 和光标键。 |
| 词库、字形与统计 | 导入一个有独立编码的词条，在另一应用选出该词，重开键盘后确认仍可用。切换字形后确认输出。另比较统计增量，手打「你好」「Hi」再听写「明天见」，应分别增加手打 4 字和语音 3 字。退出重进后数据保留。 |
| 权限与跳转 | 关闭完全访问，点击麦克风应得到提示且仍能打字。开启后分别测试可跳转的应用和 Spotlight。自动返回受阻时，用系统方式返回，或先在 YaH 手动准备，再回输入框开始。拒绝麦克风权限后重新授权，验证能重新开始。 |
| 连续与单次听写 | iPhone 配置有效的 ElevenLabs API Key，在一次 3 分钟或 10 分钟待机内录两段不同短句，第二段前停几秒，检查各段只上屏一次。单次模式录完后确认待机结束。手动结束、自然到期和锁屏后分别确认麦克风释放。 |
| 焦点、重试与中断 | 在 A 框开始听写，转写期间切到 B，确认 B 不会收到 A 的结果，回到 A 检查结果。确认已插入的结果无法重复插入，取消后重录时没有上一段波形。切换蓝牙和内置麦克风，模拟来电等中断，验证能重新准备。断网触发转写失败后恢复网络，在提示期限内重试并核对目标输入框。 |
| macOS | 按 README 安装并启用 YaH 输入源。断网后在 TextEdit 打字、翻页、按数字选词和退格，确认组字变化和实际提交的文字。 |

记录设备和系统版本、构建来源、宿主应用、复现步骤与实际结果。听写问题同时记录从点麦克风到录音开始、从停止到文字出现的时间。

## 听写排障

- **点麦克风后留在原处。** 先检查完全访问，再按提示到 YaH 手动准备。若 YaH 正在转写上一段，等它完成后再试。
- **回到键盘后无法录第二段。** 确认所选模式、待机有效期，以及设备是否锁屏或音频被打断。若出现 CoreAudio `2003329396`，记录断开前的操作并回主应用重新准备，便于定位后台恢复音频的问题。
- **停录后无文字。** 回到发起录音的输入框，检查键盘或主应用的错误提示；若显示服务错误，检查网络、API Key 和 HTTPS 端点，再按提示重试。
- **收集主应用与键盘的时序。** 在 YaH「听写 → 诊断 → 语音调试日志」选择 Info，复现后刷新并复制日志。需要更细的记录时选 Debug。日志默认 Warning，主应用与键盘共用 App Group 内的滚动日志。交接故障使用固定的操作、存储对象和失败原因标签，如 `decode voice-session.json: invalidData`。同一进程内，相同操作、存储对象和失败原因的普通故障在 30 秒内只报告一次。共享容器不可访问时，每个进程只向 OSLog 的 `VoiceHandoff` 类别写入一次 Info 级 `containerUnavailable`。
- **日志为空或清空后仍有内容。** 跨进程日志锁持续争用 25 毫秒后，本次诊断日志写入或清空可被跳过，读取也可能显示为空。稍后刷新或再次清空。
