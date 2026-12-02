# YaH iOS 语音待机、后台保活与诊断日志设计

本文档记录 YaH iOS 键盘语音输入在真机上的调研、完整迭代实验（Build 38–48）以及当前保留的三模式对比方案，方便后续持续调优和排障。

## 1. 背景与 iOS 底层限制

- **键盘扩展不能直接访问麦克风**：iOS 沙盒限制 `UIInputViewController` 进程直接采集硬件麦克风，主流合规语音输入法（豆包输入法、微信输入法、Typeless、Wispr Flow 等）均采用 **「首次跳转主 App 激活后台音频会话 + 切回原输入框 + 后续通过 App Group / Darwin 通知免跳转控制录音」** 的架构。
- **返回原应用的限制**：iOS 无公开的「返回上一个 App」API。在新版 iOS 上，`_hostBundleID` 与 `_UIRemoteKeyboards.sourceBundleIdentifier` 均可能拿不到来源 Bundle ID，因此除常见 App URL Scheme 自动返回外，还提供完整的底部 Home Indicator 手势与左上角返回引导。
- **后台重启录音硬件的限制**：经真机日志证实，iOS 严格禁止 App 在后台对已停止/暂停的 `AVAudioEngine` 重新调用 `engine.start()`（无论销毁重建、复用 `pause()`、混音还是非混音 `.playAndRecord`，均触发 CoreAudio `2003329396 / AUIOClient_StartIO failed`），也禁止在后台对已 `stop()` 的 `AVAudioRecorder` 重新创建并调用 `record()`（返回 `false`）。

---

## 2. 真机迭代实验记录（Build 38 – Build 48）

| 版本 | PR / 提交 | 方案改动 | 真机实测结果与结论 |
| :--- | :--- | :--- | :--- |
| **Build 38** | PR #5 (`b6812e2`) | 优化待机跳转过渡态（`.returning`）、缩短自动返回延迟、新增 Spotlight/无 Scheme 手势返回引导。 | 待机期间 `AVAudioEngine` 一直运行 `inputNode`，免跳转稳定，但**停录后灵动岛橙点常亮**。 |
| **Build 40** | PR #6 (`ab93d3a`) | 前台 `enableStandby` 切 `.playback` + `volume = 0` 全零静音保活，录音时在后台切 `.playAndRecord`。 | **每次均跳回主 App**（后台从 `.playback` 切 `.playAndRecord` 新启录音被拒，触发 `endStandby`）。 |
| **Build 41** | PR #10 (`d6fb0ce`) | 前台直接激活 `.playAndRecord` + 静音保活 + 拉起 `AVAudioEngine`；`stop()` 停引擎但保持 `.playAndRecord`。 | 首段录音成功且**停录后橙点熄灭**；但第二段 6 秒超时（`player.volume = 0` 被系统挂起）。 |
| **Build 42** | `c2d5812` | 将静音播放器 `volume` 改为 `0.01`，去掉 `engine.reset()`。 | 第二段仍 6 秒超时（全零采样被系统优化，且缺乏端内日志）。 |
| **Build 43** | PR #11 (`bca86dd`) | 上线**分级诊断日志**（默认 `Warning`）+ **1 LSB（-90 dBFS）不可闻底噪保活**。 | **后台保活 100% 稳定**（`hbAge=0.68s`，34ms 唤醒）；日志精准暴露 `engine.start()` 报 `2003329396`。 |
| **Build 44** | `c35d581` | 停录改为复用前台 `AVAudioEngine` 并调用 `engine.pause()`。 | 后台复用 `engine.start()` 依然报 `2003329396`（15ms 唤醒确认保活稳定）。 |
| **Build 45** | `895ac03` | `.playAndRecord` 移除 `.mixWithOthers`（改为非混音会话）。 | 后台 `engine.start()` 依然报 `2003329396`，**彻底排除 `AVAudioEngine` 后台重启路线**。 |
| **Build 46** | `c85c8d2` | 待机录音从 `AVAudioEngine` 改为 `AVAudioRecorder`（`stop()` 后新建）。 | 后台 `AVAudioRecorder.record()` 返回 `false`（`prepared=true, inputAvail=true`）。 |
| **Build 47–48** | `bef31cb` / `5b9b814` | 在「设置 → 诊断」上线 **A / B / C 三模式实验切换**，并在 Build 48 修复模式 B 的 `start()` guard。 | **模式 A（`engineInputMute`）连续多段 100% 稳定免跳转（~30ms）且停录后灵动岛橙点立刻消失**；模式 B 短间隔可用但停顿 >4 秒后偶发 `record() == false`；模式 C 作为稳定基线。 |

---

## 3. 当前保留的三种待机模式（A / B / C）对比

当前在 `Host/VoiceRecorder.swift`（`StandbyAudioStrategy`）与 YaH 设置页「诊断 → 待机录音模式（实验）」中**同时保留三种模式**，默认使用 **模式 A**，便于后续继续对比和调优。

### 模式 A：`engineInputMute`（默认推荐 — `AVAudioEngine` 常开 + `AVAudioApplication.setInputMuted`）
- **实现原理**：前台激活 `.playAndRecord` + 1 LSB 不可闻底噪 `AVAudioPlayer` 保活 + 启动 `AVAudioEngine`；停录时**不停止引擎**，仅调用 iOS 17+ 官方 `AVAudioApplication.shared.setInputMuted(true)`；下次录音时调用 `setInputMuted(false)`。
- **优点**：
  - **停录即熄灭灵动岛橙点**：真机实测 `setInputMuted(true)` 后灵动岛橙色麦克风指示器立刻消失；
  - **后台免跳转 100% 稳定**：不涉及后台重新 `StartIO`，规避 CoreAudio `2003329396`，间隔 5 秒以上依然 ~30ms 秒开；
  - **音频与文件干净**：每段录音独立写入临时 WAV 并在转写后清理，同时原生支持实时 PCM 音量波形（`StandbyCapture`）；
  - **官方合规**：直接采用 Apple iOS 17+ 为后台语音静音/恢复设计的官方 API。

### 模式 B：`recorderPause`（`AVAudioRecorder.pause()` 复用同一实例）
- **实现原理**：前台创建并启动单个 `AVAudioRecorder`；停录时调用 `pause()` 并按字节偏移从底层 WAV 文件切片出本段 PCM；下次录音时对同一实例调用 `record()` 恢复。
- **优点**：停录后灵动岛橙点会消失，短间隔（~2 秒内）连续录音可免跳转恢复。
- **缺点**：
  - **停顿稍长易失败**：真机日志显示停顿约 4.4 秒后（`21:58:47 → 21:58:52`）再次 `record()` 返回 `false`，iOS 会回收暂停态 `AudioQueue` 的后台录音权，导致待机断开、退回跳转主 App；
  - **单文件持续膨胀**：整个待机周期内持续向同一个 WAV 文件追加数据，需要手动维护 `offset` 与切片封装。

### 模式 C：`engineAlwaysOn`（Build 38 稳定基线 — `AVAudioEngine` 常开不静音）
- **实现原理**：前台启动 `AVAudioEngine` 后全程保持运行，空闲时直接丢弃采集到的音频帧。
- **优点**：最简单、不依赖 iOS 17+ `setInputMuted`，后台免跳转稳定性极高，可作为随时回退的保底基线。
- **缺点**：
  - **灵动岛橙点全程常亮**：待机期间即使未说话，状态栏/灵动岛也会一直显示橙色麦克风标记，直到待机超时或手动结束，容易引起用户隐私顾虑。

---

## 4. 分级诊断日志系统

- **实现位置**：`Shared/VoiceHandoff.swift`（`VoiceDebugLog`）、`Host/YahApp.swift`（`VoiceDebugLogView`）、`Host/VoiceRecorder.swift`、`Keyboard/Keyboard.swift`。
- **分级采集**：支持 `Debug` / `Info` / `Warning` / `Error` 四级，**默认 `Warning`**；级别配置保存在 App Group（`group.local.yah.voice`），主 App 与键盘共享同一级别与滚动日志文件（`voice-debug.log`，上限 64 KB）。
- **端内入口**：YaH 设置页 → **诊断 → 语音调试日志**，支持实时切换采集级别、刷新、清空与一键复制。

## 5. 自动跳回原 App 调研结论（Build 53–54）

- **实测结果（iOS 26.4+/27 真机）**：从第三方键盘扩展通过 `openURL` 拉起宿主 App 时，三条获取来源 App 标识的路径均返回 `nil`：
  1. 键盘侧 `parent._hostBundleID` → `nil`
  2. 宿主侧 `_UIRemoteKeyboards.currentState.sourceBundleIdentifier` → `nil`
  3. 宿主侧公开 API `UIOpenURLContext.options.sourceApplication` → `nil`（Build 53 实测日志：`openURLContexts sourceApp=nil acceptable=false`）
- **决策（Build 54）**：
  - 不使用高拒审风险且在 iOS 17+ 趋于失效的私有 API（如 `UISystemNavigationAction`）。
  - 移除 `HostReturn` 中无意义的 2 秒阻塞等待（`waitForHost(timeout: 2)`）：仅在同步命中已知来源与 `KnownAppSchemes` 时尝试自动跳回；否则在待命就绪瞬间 **0 延迟**展示返回引导（左上角系统「返回」面包屑 + 底部小白条右滑切回），切回后整个待命窗口内不再跳转。
