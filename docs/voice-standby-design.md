# YaH iOS 语音待机、后台保活与诊断日志设计

本文档记录 YaH iOS 键盘语音输入在真机上的调研、迭代实验与当前架构方案，方便后续排障和持续演进。

## 1. 背景与 iOS 底层限制

- **键盘扩展不能直接访问麦克风**：iOS 沙盒限制 `UIInputViewController` 进程直接采集硬件麦克风，主流合规语音输入法（豆包输入法、微信输入法、Typeless、Wispr Flow 等）均采用 **「首次跳转主 App 激活后台音频会话 + 切回原输入框 + 后续通过 App Group / Darwin 通知免跳转控制录音」** 的架构。
- **返回原应用的限制**：iOS 无公开的「返回上一个 App」API。若来源界面无公开 URL Scheme（如 Spotlight）或新版 iOS 无法获取来源 Bundle ID，需要提供清晰的手动返回引导（左上角返回胶囊、底部 Home Indicator 右滑/上滑）。
- **灵动岛橙点机制**：iOS 的橙色麦克风隐私指示器绑定硬件麦克风输入总线（`AVAudioEngine` `inputNode` / `AVAudioRecorder`）。只要硬件麦克风 IO 活跃，橙点强制常亮；释放硬件输入后橙点熄灭。

---

## 2. 迭代实验记录（Build 38 – Build 42）

| 版本 | PR / 提交 | 方案改动 | 真机实测结果与结论 |
| :--- | :--- | :--- | :--- |
| **Build 38** | PR #5 (`b6812e2`) | 优化待机跳转过渡态（`.returning`）、缩短自动返回延迟（120ms/150ms）、为无 URL Scheme 场景新增底部指示条手势动画引导。 | 1. 待机期间 `AVAudioEngine` 持续开启 `inputNode`，**停录后灵动岛橙点一直常亮**。<br>2. 新版 iOS 上 `_hostBundleID` 与 `_UIRemoteKeyboards.sourceBundleIdentifier` 拿不到来源 Bundle ID，微信等应用降级为手动返回引导。 |
| **Build 40** | PR #6 (`ab93d3a`) | 前台 `enableStandby` 改用 `.playback` + `volume = 0` 全零静音 `AVAudioPlayer` 保活，录音时在后台切 `.playAndRecord` 启动 `AVAudioEngine`。 | **每次点麦克风均跳回主 App**。原因：前台未建立 `.playAndRecord` 录音会话，后台从 `.playback` 切到 `.playAndRecord` 新启录音被 iOS 拦截（`CannotStartRecording`），触发 `endStandby()` 清掉待机。 |
| **Build 41** | PR #10 (`d6fb0ce`) | 对照豆包输入法录屏调整：前台直接激活 `.playAndRecord`（`[.mixWithOthers, .allowBluetoothHFP]`）+ 静音 `AVAudioPlayer` + 先拉起 `AVAudioEngine`；`stop()` 时仅停 `AVAudioEngine` 释放麦克风，保持 `.playAndRecord` 不断开。 | 1. **首段录音成功上屏，且停录后灵动岛橙点成功熄灭**。<br>2. **第二段点麦克风 6 秒超时**（「YaH 未确认启动，请再点麦克风重试」），主 App 在停录后被系统挂起（`player.volume = 0` 被 `mediaserverd` 优化）。 |
| **Build 42** | `c2d5812` | 将静音 `AVAudioPlayer` 音量调整为 `0.01`，移除 `engine.reset()`，并在 `stop()` 中先确保保活播放器在播再停 `AVAudioEngine`。 | **第二段仍 6 秒超时**。说明全零采样或 `engine.stop()` 后的保活状态仍需观测，缺乏端内日志导致排障效率低。 |

---

## 3. 当前方案（Build 43，PR #11）

### 3.1 后台音频状态机（`Host/VoiceRecorder.swift`）

1. **进入待机（前台 `enableStandby`）**
   - 激活 `AVAudioSession` 为 `.playAndRecord`（`mode: .default`, `options: [.mixWithOthers, .allowBluetoothHFP]`）。
   - 启动内存生成的 1 秒 **1 LSB（-90 dBFS）不可闻交替底噪 WAV** 在 `AVAudioPlayer` 中循环播放（`volume = 0.01`），避免全零数字静音被系统优化掉。
   - 前台拉起 `AVAudioEngine`，确保首段录音零延迟启动。
2. **停止 / 取消录音（`stop()` / `cancel()`）**
   - 结束并落盘当前音频段，确认 `keepAlivePlayer` 处于播放状态。
   - 调用 `stopStandbyCaptureEngine()` 停止 `AVAudioEngine` 并移除 `inputNode` tap，**立即释放麦克风硬件并熄灭灵动岛橙点**。
   - 停引擎后再次核对 `keepAlivePlayer.isPlaying`，若被带停则立即恢复；**保持 `.playAndRecord` 会话活跃**。
3. **二次免跳转录音（后台 `start()`）**
   - 键盘通过 App Group 写入启动请求并发 `notify_post` 唤醒后台主 App。
   - 主 App 在已激活的 `.playAndRecord` 会话下直接重启 `AVAudioEngine` 录音（橙点重新亮起），无需跳转回主 App。

### 3.2 分级诊断日志系统（`Shared/VoiceHandoff.swift` / `Host/YahApp.swift` / `Keyboard/Keyboard.swift`）

- **四级采集**：`VoiceDebugLog` 支持 `Debug` / `Info` / `Warning` / `Error`，**默认级别为 `Warning`**。
- **跨进程共享**：日志级别存于 App Group `UserDefaults`（`group.local.yah.voice`），日志滚动写入 `voice-debug.log`（上限 64 KB），主 App 与键盘共用同一套采集级别与日志文件。
- **关键链路埋点**：
  - `Recorder`：`keepAlivePlayer` 播放状态与音量、`engine.start()` 成功与精确 `NSError`（domain / code）、`stopStandbyCaptureEngine()` 后保活状态；
  - `Host`：`scenePhase` 切换、`AVAudioSession.interruptionNotification`、`protectedDataWillBecomeUnavailable`、`standby onStart`、`HostReturn.returnToHost` 的 `hint` 与 `outcome`；
  - `KB`：点击麦克风时的 `standby` 心跳延迟（`hbAge`）与跳转来源 `hint`。
- **端内排障入口**：YaH 设置页 → **诊断 → 语音调试日志**，支持实时切换采集级别、刷新、清空与一键复制。
