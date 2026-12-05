# iOS 第三方输入法语音待机与自动返回原 App 调研报告

本报告整理了市面上主流 iOS 第三方语音输入法（Typeless 2.7.0、豆包输入法、微信输入法、网易叭哥说等）在 iOS 沙盒限制下实现「点击语音 → 首次跳转主 App → 自动切回原 App → 后续免跳转语音输入」的底层方案与权衡，供 YaH 后续迭代参考。

---

## 一、首次跳转主 App 后，如何自动返回任意原 App？

iOS 键盘扩展（Keyboard Extension）无法直接调用 `AVAudioSession` 录音，必须先通过 URL Scheme 跳到主 App 启动后台保活，再自动切回原 App。由于 iOS 没有公开 API 支持「返回任意上一个 App」，商业输入法采用 **「拿宿主 Bundle ID + 私有 Workspace 正向切回」** 闭环：

### 1. 键盘扩展侧：获取当前宿主 App 的 Bundle ID
- **iOS 26.3 及以下**：直接通过 KVC 读取 `parentViewController._hostBundleID`；若为空再通过 `PKService` 查宿主 PID 对应的 XPC 连接（`xpc_connection_copy_bundle_id`）。
- **iOS 26.4 及以上**（`_hostBundleID` 返回 `"<null>"`）：
  1. 在 ObjC `+load` 阶段（`NSExtensionMain` 启动之前）安装两个 Hook：
     - 将类方法 `+[_UIKeyboardArbiterClient enabled]` 强制返回 `YES`（键盘扩展默认返回 `NO`，不会连接仲裁器）。
     - Hook `-[_UIKeyboardArbiterClientInputDestination setCurrentClientState:]`，从状态对象中提取 `_processIdentifier`（PID）和 `_sourceBundleIdentifier`（Bundle ID），缓存 `PID → Bundle ID`。
  2. 在 `KeyboardViewController.viewWillAppear:` 中主动调用 `[_UIKeyboardArbiterClient automaticSharedArbiterClient]` → `-checkConnection` 触发状态回调。
  3. 点击语音时从 `parentViewController._hostPID` 查缓存，拿到宿主 Bundle ID 并随深链参数（如 `?host=<bundleID>`）传给主 App。

### 2. 主 App 侧：启动待机后切回原 App
- **iOS 17 及以上**：通过 `LSApplicationWorkspace.defaultWorkspace` 调用 `openApplicationWithBundleID:` 正向打开原 App（产生标准的右侧滑入切换动画，且原 App 左上角会出现 `◀ 输入法名` 面包屑）。
- **更旧系统 / 兜底**：尝试 `UIApplication._systemNavigationAction` 的 `sendResponseForDestination:`，再失败则查内置 `KnownAppSchemes` 映射表，最后降级为引导用户手动返回。

> YaH 已在 `0.2 (1)`（`Keyboard/ArbiterHook.m` + `Host/HostReturn.swift`）中完整落地该链路并在 iOS 26.4+ 真机验证通过。

---

## 二、后台语音待机的两种主流方案对比

首次切回原 App 后，主 App 需要在后台保持存活，才能在用户再次点击键盘麦克风时通过 Darwin 通知直接开始录音（无需二次跳转）。以 Typeless 2.7.0 为例，市面上主要有以下**两种待机保活方案**：

### 方案 A：画中画（Picture in Picture）待机模式
Typeless 2.7.0 默认/推荐的无感待机方案（`iosKeepActiveMode = pictureInPicture`）：

- **保活原理**：主 App 使用 `AVPictureInPictureController` + `AVSampleBufferDisplayLayer` 维持后台运行状态。
- **麦克风与音频会话**：
  - 待机期间**不启动 `AVAudioEngine` 录音节点**，也没有持续录音的 input tap。
  - `AVAudioSession` 配置为 `.playAndRecord`，`mode: .default`，`options: 0x29`（即 `[.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]`，**不包含 `.allowBluetoothHFP` 和 `.duckOthers`**）。
- **开始说话时**：键盘发送 Darwin 通知（如 `onStartVoiceRecording`），处于 PiP 保活状态的主 App 在后台启动 `AVAudioEngine` 采集 PCM；说完后停止 `AVAudioEngine`。
- **优点**：
  - 待机期间**不会持续显示系统橙色麦克风指示灯**，隐私观感更好。
  - 待机期间不占用硬件双工录音通路，**完全不影响其他 App 外放或蓝牙耳机播放音乐**。
- **缺点 / 权衡**：
  - 屏幕上会存在一个可收起/吸附到边缘的画中画小窗（用户划掉 PiP 窗口后会结束待机）。
  - 每次开始说话时需重新启动 `AVAudioEngine`，起录延迟略高于常驻引擎。

### 方案 B：灵动岛 / 音频会话常驻待机模式（YaH 当前方案）
Typeless 的 `dynamicIsland` 分支、豆包输入法及 YaH 当前采用的方案：

- **保活原理**：主 App 配合 `ActivityKit`（Live Activity / 灵动岛）显示待机与录音状态，并通过 `.playAndRecord` 音频会话 + 提前启动 `AVAudioEngine`（YaH 配合 `setInputMuted(true)` 与低音量静默保活）维持后台存活。
- **优点**：
  - 无画中画浮窗遮挡，灵动岛交互直观。
  - `AVAudioEngine` 已在后台就绪，点击麦克风几乎**零延迟**起录。
- **缺点 / 权衡**：
  - 待机期间状态栏/灵动岛会持续显示**橙色麦克风占用提示**。
  - 即使调用 `setInputMuted(true)`，硬件仍处于双工录音状态，在部分场景下仍可能影响其他 App 的音乐播放体验，且后台耗电略高。

---

## 三、补充：完全免跳转的 `WKWebView` 方案（非主流/高风险）

部分开源或海外小众语音键盘在键盘扩展内嵌一个 `1x1` 不可见的 `WKWebView`，利用 WebKit 独立媒体进程调用 `navigator.mediaDevices.getUserMedia({ audio: true })` 直接在键盘内采集音频，完全不需要跳主 App。
- **风险**：明显绕过苹果键盘扩展沙盒边界，内存开销高（键盘扩展内存上限极紧），且随时可能被系统更新封堵或 App Store 拒审，不建议作为 YaH 的主力方案。

---

## 四、给 YaH 的后续演进建议

1. **当前阶段（`0.2`）**：保持现有灵动岛常驻待机方案稳定运行，已对齐 `AVAudioSession` options 为 `[.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]`，并打通 iOS 26.4+ 任意原 App 自动返回。
2. **下一阶段可选增强**：参考 Typeless 的双模式设计，在设置中提供 **「灵动岛待机（极速起录）」** 与 **「画中画待机（待机不占麦克风、不干扰音乐）」** 两种模式供用户按需切换。
