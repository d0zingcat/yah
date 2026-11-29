# 语音输入「跳转—返回」能力调研（2026-11-29）

> 目的：为 Yah iOS 键盘的语音输入找到「点麦克风 → 跳 Host 录音 → 自动回到原 App」或「完全免跳转」的可行路径，作为后续迭代方向。
> 资料来源以开源项目 PR、Apple Developer Forums、KeyboardKit 博客和国内评测为主，部分结论来自第三方转述，已在文中标注可信度。

## 1. 结论速览

| # | 方案 | 代表产品 | 是否仍可用（iOS 26.4+） | 依赖 | 审核风险 | 对 Yah 的建议 |
|---|---|---|---|---|---|---|
| A | 键盘读 `_hostBundleID`，Host 用 `LSApplicationWorkspace openApplicationWithBundleID:` 跳回 | 讯飞等老方案；Typeless、Blurt 据称仍在用 | **取宿主这一步已失效**（26.4 起 `_hostBundleID` 返回 `<null>`）；只要能拿到 bundle ID，`openApplicationWithBundleID:` 在 26.5/27.0 上仍能原样恢复宿主 | 私有 API | 高（KeyboardKit 因此被拒） | 打开这一步可作为实验档，见第 5 节 |
| B | Host 侧 KVO 监听 `_UIRemoteKeyboards.currentState.sourceBundleIdentifier` 得到宿主，再用 **URL Scheme 白名单**打开宿主 | OpenWhispr、MacParakeet、saykey、Typeless（推测） | 可用（iPhone 16 Pro / iOS 26.6.2 实测零点击返回） | 私有 ivar/KVO，无 swizzle | 中 | **P1，开关保护后试做** |
| C | 键盘侧 swizzle `_UIKeyboardArbiterClient +enabled`，建 pid→bundle 表，用 `_hostProcessIdentifier` 查表，经 URL 传给 Host | Dictus | 可用（iPhone 15 Pro Max / 26.6.1：12 次中 9 次返回、0 次回错 App） | 私有 API + swizzle | 中高 | 作为 B 的冷启动补充，可后做 |
| D | 键盘内隐藏 1×1 `WKWebView`，用 `getUserMedia` 采音（声音在 WebKit 进程里采集，不在扩展进程），**完全不跳转** | Raycast iOS 1.5.5（2026-11-19 上架）、KeyboardKit 11.3 `.inKeyboard`；豆包/微信输入法据传类似 | 可用（新方案，约 10 天） | 需完全访问；两个 target 都声明麦克风/语音识别权限；Host 首次申请授权 | 中（Apple 可能封堵或拒审） | **P0 实验，最大体验收益** |
| E | Host 常驻后台音频会话（待机/Flow Session），只需首次跳转一次，之后键盘直接用 | Wispr Flow、豆包「语音待机」、Yah 现有「十分钟连续听写」 | 可用 | 公开 API（`UIBackgroundModes: audio`） | 低 | 已有，延长时长、减少跳转次数 |
| F | 纯手动返回：引导用户点左上角「◀ 原 App」或底部横滑 | 所有 App 的兜底 | 可用 | 无 | 无 | 必须保留并打磨 |

**一句话**：自动返回在 iOS 26.4 之后已经没有公开 API。「隐藏自己回到上一个 App」的手段（suspend、面包屑 action）全部失效；唯一可行的是 **Host 用私有 KVO 拿到宿主，再主动打开它**（URL Scheme 白名单，或风险更高的 `LSApplicationWorkspace`）。D 可以彻底免跳转，E、F 作为兜底。按「接受跳一次」的前提，迭代路线见第 6 节。

## 2. 背景：为什么要跳转

- 键盘扩展不能直接用麦克风（QA1872）。即使开启完全访问，在扩展进程里用 `AVAudioEngine`/`AudioQueue` 采音也很不稳定，常被宿主终止或失效（justspeaktoit #991、KeyboardKit 均有记录）。
- 所以长期以来都是「键盘 → 打开 Host 录音 → 回到原 App」三段式。第三段在 iOS 26.4 被破坏：
  - Apple DTS 在 [Forums 826851](https://developer.apple.com/forums/thread/826851) 明确表示：**键盘和 Host 都没有公开 API 能拿到宿主身份，也没有 API 能回到发起的 App**。相关 Bug 是 FB22247647（未排期）。DTS 建议另提一个「往返（round-trip）」需求、不暴露宿主身份；已有开发者提了 FB24235692（建议 `UIApplication.returnToOpeningApplication`）。
  - 该帖逐项试过、全部失败的路径：`_hostBundleID`、`_hostApplicationBundleIdentifier`、`PKService` XPC、`NSXPCConnection.processBundleIdentifier`、`proc_pidpath`（EPERM）、`LSApplicationWorkspace.frontmostApplication`、`RBSProcessHandle`、`UIOpenURLContext.sourceApplication`（返回的是自己的扩展）。`UIApplication.suspend()` 只会回到主屏幕。
  - 用户侧感知：[V2EX 1201371](https://www.v2ex.com/t/1201371)，讯飞升级 26.4 后不再自动跳回，只能手动点左上角。
- App Review 4.4.1：键盘扩展必须在没有完全访问时也能打字，且**除「设置」外不应打开其他 App**。Wispr Flow 等产品一直在灰区上架。

## 3. 各方案细节

### B. Host 侧 KVO 拿宿主 + URL Scheme 返回

来源：[OpenWhispr #2365](https://github.com/OpenWhispr/openwhispr/pull/2365)、[MacParakeet #7](https://github.com/brokenalarms/macparakeet/pull/7)、[DEV: An iOS keyboard extension cannot learn the host app's bundle ID. The containing app can.](https://dev.to/nr666_dev/an-ios-keyboard-extension-cannot-learn-the-host-apps-bundle-id-the-containing-app-can-4o9a)

- 原理：iOS 会把「当前哪个 App 拥有键盘」广播给 keyboard arbiter 客户端。普通 App（包括 Host）在名单里，键盘扩展不在。所以要在 **Host** 里取值。
- 路径：`UIApplication.shared.windowScene → UIKeyboardSceneDelegate → … → _UIRemoteKeyboards`（也可直接 `_UIRemoteKeyboards.sharedRemoteKeyboards`），对 `currentState` 做 KVO（带 `.initial`），从 `_UIKeyboardChangedInformation.sourceBundleIdentifier` 读宿主 bundle ID。
- 时机：`currentState` 是瞬时值，**必须 KVO，不能轮询**。冷启动后约 650–750 ms 到达。OpenWhispr 在 `didFinishLaunching` 就开始观察，接受 5 s 内的旧值，或最多再等 2 s。
- 返回方式：不用 `LSApplicationWorkspace`，而是用 **bundle ID → URL Scheme 白名单**（约 25 个常用 App）加 `UIApplication.open`。测试设备上没有弹「是否打开」确认框。
- 防护：所有私有访问集中在一个文件，每一步都用 `NSClassFromString` / `responds(to:)` 检查，API 消失时静默失效；同一时刻只允许一次返回尝试（`ReturnAttemptGate`），超时 4.5 s；宿主不在白名单时直接显示「横滑返回」引导页，**绝不回到错误的 App**；设置里提供「自动返回」开关。

### C. 键盘侧 pid→bundle 表（Dictus）

来源：[dictus-ios #538](https://github.com/getdictus/dictus-ios/pull/538)

- 在键盘进程启动前用 `__attribute__((constructor))` swizzle `_UIKeyboardArbiterClient +enabled` 返回 true，让扩展也能收到 arbiter 广播。在 viewWillAppear 里装 swizzle 实测无效。
- 不直接信 `sourceBundleIdentifier`：实测 16 次出现中有 7 次是旧宿主。改为收集 `(processIdentifier, sourceBundleIdentifier)` 建表（只放内存、最多 64 条、只信当前这次出现期间记录的条目），再用 `_hostProcessIdentifier`（16/16 准确）查表。
- 宿主通过跳转 URL 传给 Host，用于解决 Host 冷启动或挂起时收不到 arbiter 事件的问题（saykey [#29](https://github.com/Yhaijiao/saykey-ios-keyboard/pull/29) 动机相同）。
- **Scheme 要能回到用户原来的位置，而不只是打开 App**（iOS 26.5 实测）：
  - 信息：`sms://` / `messages://` 会打开新建信息，`ichat://` 才能回到原对话。
  - Safari：没有可用的 Scheme（只会打开空白页或搜索），列入 `knownNoSchemeHosts`。
  - 已验证可回到原位：WhatsApp、信息、提醒事项、GitHub、Mail、ChatGPT、Claude。
- 先开始录音（等 `.recording`，最多 250 ms），再 `open()`，避免丢掉开头的话。
- 风险：swizzle 作用于整个扩展进程；PR 称有两款上架 App 在用同样的技巧，但未给出处。

### D. 键盘内 WKWebView 采音（免跳转）

来源：[KeyboardKit 11.3](https://keyboardkit.com/blog/2026/11/21/keyboardkit-11-3-improved-dictation-system-shortcuts-and-more)、[Daniel Saidi 2026-11-24](https://danielsaidi.com/blog/2026/11/24/some-thoughts-following-the-last-crazy-weekend-of-custom-keyboards)、[stephancill/ios-keyboard-dictation](https://github.com/stephancill/ios-keyboard-dictation)、[DEV: The Invisible Web View…](https://dev.to/dishant0406/the-invisible-web-view-that-broke-ios-keyboard-dictation-open-2pac)

- 键盘里放一个 1×1 pt、alpha 0.01 的 `WKWebView`。必须留在 window 里，不能 hidden 或移出，否则 WebKit 会节流。
- 用 `https://keyboard-dictation.invalid/` 作 baseURL 加载内联 HTML，让页面成为安全源。`WKUIDelegate.requestMediaCapturePermissionFor` 直接授权，跳过 WebKit 的逐站授权提示。
- JS 用 `getUserMedia` 采音，降采样到 16 kHz Int16 PCM，经 `postMessage` 以 base64 传给原生；原生喂给 `SFSpeechAudioBufferRecognitionRequest`，或缓存后发 ElevenLabs，再用 `textDocumentProxy` 上屏。同时回传音量电平。
- 心跳：原生每秒 ping 一次，JS 连续 3 s 没收到就自己关麦，处理键盘被收起或扩展崩溃。
- 要求：`RequestsOpenAccess = true`（Yah 已满足）；**Host 和键盘两个 Info.plist** 都要有 `NSMicrophoneUsageDescription` / `NSSpeechRecognitionUsageDescription`；系统授权由 Host 首次申请。
- 优点：无需后台音频、无橙点常驻、不与画中画冲突（国内评测提到豆包「一次跳转，随时畅说」也有这些特点）。
- 风险：KeyboardKit 作者预计 Apple 会在后续 iOS 中封堵，或拒审在扩展里声明麦克风的更新。所有采用者都保留了跳转方案作兜底。扩展内存上限约 60–70 MB，WebView 的额外开销需实测。

### E. 常驻会话（只跳一次）

- Wispr Flow「Flow Session」：会话时长可选 5 min / 15 min / 1 h / 永不。键盘点 Start Flow 跳到 App，开启会话后返回；会话内不再跳转（[9to5Mac](https://9to5mac.com/2025/06/30/wispr-flow-is-an-ai-that-transcribes-what-you-say-right-from-the-iphone-keyboard/)）。
- 豆包输入法：「设置 → 语音转文字 → 免跳转模式」可选「语音待机」或「悬浮窗」；1.3.0 声称支持 iOS 26.4 上点语音后自动跳回（[App Store](https://apps.apple.com/cn/app/id6752316550)）。机制未公开。用户反馈耗电明显（[V2EX 1201576](https://www.v2ex.com/t/1201576)）。
- 关键技巧（[justspeaktoit #1480](https://github.com/crmitchelmore/justspeaktoit/pull/1480)）：**iOS 允许后台继续录音，但不允许后台开始录音**。所以待机期间要让音频会话保持激活（mixable 选项不变），各段录音直接复用这个会话，不要重新配置。Yah 的十分钟连续听写本质相同。

### 国内输入法现状（可信度：中）

- **微信输入法**：在微信聊天框里长按空格，调用的是微信自带的语音转文字，不跳转，且只限微信内（[网易 2026-03](https://www.163.com/dy/article/KNET4MII0511E2VD.html)）。DTS 帖中有人观察到，微信输入法在 26.4 上仍能往返并显示「◀ 微信」，但方法不明。有传言称其测试版已改用 WKWebView 免跳转（[新浪 2026-11-28](https://www.sina.cn/weibo/detail/5370360763777316.html)）。
- **豆包输入法**：8–9 月把悬浮窗模式升级为「默认模式」，号称「一次跳转，随时畅说」，不占灵动岛；但视频播放时仍提示「音频被占用」，且需要完全访问（[什么值得买](https://post.smzdm.com/p/arz6x39z/)）。
- **讯飞**：26.4 后自动返回失效（V2EX）。B 站有评测称微信、豆包、百度、讯飞都已支持「首次唤起后免跳转」（[BV13EtZ6WEW9](https://www.bilibili.com/video/BV13EtZ6WEW9/)），具体机制未证实。

## 4. Yah 现状对照

- 键盘：要求完全访问（`Keyboard/Info.plist` 中 `RequestsOpenAccess = true`）。点麦克风时 `requestVoiceURL()` 生成 `local-yah-voice://standby/<launchID>/<ticket>`，若 2.5 s 内没被拉起则走 `showLaunchFallback()`（`Keyboard/Keyboard.swift:123-184`）。
- Host：接受链接后开启待机，界面提示「点左上角返回原输入框」（`Host/YahApp.swift:1024`），**没有自动返回**。
- 已有待机 / 十分钟连续听写（方案 E），以及 Live Activity。
- `WECHAT-STYLE-INTERACTION-DESIGN.md` 2.2 节计划在键盘内直接用 `AVAudioSession + AVAudioEngine` 采音。调研表明这条路在扩展进程里不可靠，**应改为方案 D 的 WKWebView 采音**。

## 5. 专题：接受跳一次，如何「自动回去」或「隐藏 Host」（2026-11-29 补充）

前提：首次点麦克风跳到 Yah 可以接受；要解决的是录音开始后，Host 怎么自己退场，让用户回到原输入框。

### 5.1 「隐藏 Host」类：自己退到后台，指望系统回到上一个 App —— 基本全死

| 手段 | 现状 | 来源 |
|---|---|---|
| `UIApplication.suspend()`（`perform(#selector(suspend))`） | 能退后台，但回到**主屏幕**，不是原 App | Forums 826851、local-flow #28 |
| `suspendReturningToLastApp:` | 同样回到主屏幕 | local-flow #28（iOS 26.5 / 27.0 模拟器） |
| 程序化点击左上角「◀ 原 App」面包屑：`object_getIvar(UIApplication, "_systemNavigationAction")` → `UISystemNavigationAction sendResponseForDestination:` | Gboard 旧方案；**iOS 17 起失效**，iOS 26.5/27.0 上该 ivar 为 nil | [KeyboardKit 2024-01](https://keyboardkit.com/blog/2024/01/31/how-to-not-navigate-back-to-the-keyboard-from-the-app)、[SO 42516357](https://stackfinder.jp.net/questions/42516357/how-does-googles-custom-ios-keyboard-gboard-programmatically-dismiss-the-fron)、local-flow #28 |
| `launchApplicationWithIdentifier:suspended:` | 返回 false | local-flow #28 |

结论：**「隐藏自己」这条路没有可用实现**。系统面包屑虽然显示「◀ 原 App」，但它的 action 已不再暴露给 App。只能主动**打开**宿主。

### 5.2 「主动打开宿主」类：唯一可行，关键是两步

**第一步：知道宿主是谁**（26.4 起键盘拿不到，只能曲线获取）

1. **Host 侧 KVO**（首选）：`_UIRemoteKeyboards.sharedRemoteKeyboards` 的 `currentState.sourceBundleIdentifier`。冷启动约 650–750 ms 后到达；只能 KVO，不能轮询。OpenWhispr 已在 iPhone 16 Pro / iOS 26.6.2 真机验证。
2. **键盘侧 pid 查表**（补充）：constructor 里 swizzle `_UIKeyboardArbiterClient +enabled`，用 `_hostProcessIdentifier`（实测 16/16 准确）查 pid→bundle 表，经跳转 URL 的 `host=` 参数传给 Host。用于覆盖 Host 冷启动或挂起时收不到广播的情况。
3. iOS ≤ 26.3：键盘直接读 `_hostBundleID`，作为兼容分支保留。

**第二步：打开宿主**

| 方式 | 效果 | 覆盖面 | 审核风险 |
|---|---|---|---|
| `LSApplicationWorkspace.defaultWorkspace openApplicationWithBundleID:` | **原样恢复**宿主（同一草稿、同一对话、键盘仍弹起），任何 App 都行；iOS 26.5 / 27.0 模拟器验证可用 | 全部 | **高**：KeyboardKit 因此被拒。Typeless、Blurt 据称在用（推测是字符串混淆后躲过静态扫描），属灰区 |
| bundle ID → URL Scheme 白名单 + `UIApplication.open` | 多数 App 回到上次界面；部分 Scheme 会跳到新页面（信息要用 `ichat://`；Safari 没有可用 Scheme） | 白名单内（25–50 个） | 中低：只是打开 URL；但获取宿主仍用了私有 API |
| 失败兜底：「◀ 返回」动画引导页 | 用户手动点一下 | 全部 | 无 |

**时序要点**（各项目共识）：先确认录音或待机已真正开始（`.recording`，或音频会话已激活），再打开宿主。Blurt 最多等 1.5 s，Dictus 最多等 250 ms，否则会丢掉开头的话或会话没起来。全程只允许一次返回尝试；用户在此期间自己离开了就取消；宁可不回，也不回错 App。

### 5.3 让「跳一次」真的只跳一次：Host 退到后台后保持「可在后台开始录音」

iOS 只允许后台 App **继续**录音，不允许后台**开始**录音。所以跳完之后的每一次按麦克风，都要靠 Host 保持某种存活状态：

- **常驻音频会话**（Yah 现有十分钟连续听写、Wispr Flow）：会话保持激活，有橙点；各段复用同一个会话（justspeaktoit #1480）。
- **Typeless 式保活**（[dictus #430](https://github.com/getdictus/dictus-ios/issues/430) 在 iOS 27.0.1 黑盒观测）：
  - 待机时音频类别为 `MediaPlayback`/`MoviePlayback`，会话**未激活、无橙点**；日志里出现 PiP scene，推测用隐藏的画中画或视频播放把 App 维持在 `running-active`。
  - 按麦克风后切到 `PlayAndRecord` 并激活，约 0.3 s 后在后台开始采音，**不跳转**；停止后约 180 ms 恢复 `MediaPlayback`，橙点立刻消失。
  - 豆包「悬浮窗模式」很可能是同一思路（首次跳转，悬浮窗在时后续免跳转）。
  - 风险：依赖 PiP 和未公开的后台策略；与视频画中画冲突（豆包提示「音频被占用」）；耗电。
- **App Intent 路线**（公开 API）：`AudioRecordingIntent` + `LiveActivityIntent` 可以由 Live Activity 按钮、操作按钮、控制中心在后台开始录音，但必须同时显示 Live Activity。键盘本身不能触发 Intent，所以这条路只能作为「灵动岛上点开始」的补充入口；冷启动时实测仍可能被系统拉到前台（saywick）。

## 6. 建议迭代路线（按「接受跳一次」重排）

### P0：录音开始后自动回到宿主
1. `Host/HostAppObserver.swift`：`didFinishLaunching` 起对 `_UIRemoteKeyboards.currentState` 做 KVO（`.initial` + `.new`），对观察对象持强引用。每一步都用 `NSClassFromString` / `responds(to:)` / `class_getInstanceVariable` 防护。过滤 `local.yah.*`、SpringBoard、截图等系统 bundle。只采信本次 `local-yah-voice://standby` 拉起前后约 5 s 窗口内的值。
2. `Keyboard`：iOS ≤ 26.3 时读 `_hostBundleID`，拼到 standby URL 的 `host=` 参数（`VoiceHandoff.acceptKeyboardLink` 需兼容新参数，仍校验 ticket）。
3. `Host/HostReturn.swift`：解析顺序为 URL `host=` → KVO 观测值。打开方式分两档，用编译期或远程开关切换：
   - 默认：`KnownAppSchemes` 白名单（微信、QQ、飞书、钉钉、信息 `ichat://`、备忘录、WhatsApp、Telegram、Slack、Notion、ChatGPT、Claude……逐个真机确认能回到原位）。
   - 实验（仅 TestFlight / 自用）：`LSApplicationWorkspace openApplicationWithBundleID:`，对比覆盖率和原位恢复效果，再决定是否冒险上架。
4. 时序：standby 会话激活成功后立刻返回，最多等 1.5 s；`ReturnAttemptGate` 只允许一次尝试，4.5 s 超时；`open` 失败或宿主未知时显示现有「点左上角返回」页，加面包屑指向动画。
5. 设置项「开始后自动返回原 App」，默认开。
6. 验收（真机，Yah 已退出和在后台两种状态）：
   - 白名单 App：微信聊天、信息对话、备忘录、Safari 地址栏、Spotlight。从键盘点麦克风后应自动回到**原输入框且键盘仍弹出**；记录耗时、是否弹出「打开」确认框。
   - 白名单外的 App：显示引导页，不回错 App。
   - 连续两次快速点击：只返回一次。

### P1：只跳一次（降低后续跳转）
1. 待机时长可配置（10 min / 30 min / 1 h / 手动结束），参考 Wispr Flow。
2. 研究 Typeless 式「无橙点保活」：待机时音频会话为 `MediaPlayback` 且不激活，必要时用隐藏 PiP；按键时切到 `PlayAndRecord`。先做真机 spike，记录 iOS 26.x / 27.x 上后台能否开始采音、耗电和与其他音频的冲突，再决定是否落地。
3. 灵动岛 / Live Activity 上加「开始说话」按钮（`AudioRecordingIntent` + `LiveActivityIntent`），作为不经过键盘的补充入口。

### P2：免跳转（可选、后置）
- 键盘内 WKWebView 采音（见 3.D）。它能彻底绕开跳转，但当前诉求是「跳一次可以接受」，所以放在 P0 / P1 之后，作为实验开关储备。
- 向 Apple 提 Feedback，描述往返需求，引用 FB22247647、FB24235692。

## 7. 风险与未知

- 5.2 / 5.3 和 3.D 都依赖未公开实现，任何 iOS 小版本都可能失效。必须做到：失效时静默降级、不崩溃、不回错 App。
- 审核：`LSApplicationWorkspace` 会被自动拒；KVO 读私有 ivar 与 WKWebView 采音目前未见拒审报告（Raycast 已上架），但没有保证。
- 本报告中 OpenWhispr、Dictus 的数据是作者自测；MacParakeet、saykey 只验证了编译；国内输入法的机制大多是推测。落地前需要在 Yah 真机上复测。

## 参考
- Apple Forums：[826851（26.4 回不去）](https://developer.apple.com/forums/thread/826851) · [811992](https://developer.apple.com/forums/thread/811992) · [800500（后台录音）](https://developer.apple.com/forums/thread/800500)
- 开源实现：[OpenWhispr #2365](https://github.com/OpenWhispr/openwhispr/pull/2365) · [dictus-ios #538](https://github.com/getdictus/dictus-ios/pull/538) · [MacParakeet #7](https://github.com/brokenalarms/macparakeet/pull/7) · [saykey #29](https://github.com/Yhaijiao/saykey-ios-keyboard/pull/29) · [saykey #9](https://github.com/Yhaijiao/saykey-ios-keyboard/pull/9) · [justspeaktoit #1480](https://github.com/crmitchelmore/justspeaktoit/pull/1480) · [stephancill/ios-keyboard-dictation](https://github.com/stephancill/ios-keyboard-dictation)
- 文章：[DEV（宿主 bundle ID）](https://dev.to/nr666_dev/an-ios-keyboard-extension-cannot-learn-the-host-apps-bundle-id-the-containing-app-can-4o9a) · [DEV（隐形 WebView）](https://dev.to/dishant0406/the-invisible-web-view-that-broke-ios-keyboard-dictation-open-2pac) · [KeyboardKit 11.3](https://keyboardkit.com/blog/2026/11/21/keyboardkit-11-3-improved-dictation-system-shortcuts-and-more) · [Daniel Saidi](https://danielsaidi.com/blog/2026/11/24/some-thoughts-following-the-last-crazy-weekend-of-custom-keyboards) · [9to5Mac Wispr Flow](https://9to5mac.com/2025/06/30/wispr-flow-is-an-ai-that-transcribes-what-you-say-right-from-the-iphone-keyboard/) · [transcribier：iPhone 听写键盘原理](https://transcribier.com/iphone-dictation-keyboard)
- 国内：[V2EX 1201371](https://www.v2ex.com/t/1201371) · [V2EX 1201576](https://www.v2ex.com/t/1201576) · [网易](https://www.163.com/dy/article/KNET4MII0511E2VD.html) · [什么值得买](https://post.smzdm.com/p/arz6x39z/) · [新浪](https://www.sina.cn/weibo/detail/5370360763777316.html) · [B 站](https://www.bilibili.com/video/BV13EtZ6WEW9/) · [豆包输入法 App Store](https://apps.apple.com/cn/app/id6752316550)
- 第 5 节补充：[local-flow #28（返回手段逐项实测）](https://github.com/jzone3/local-flow/pull/28) · [Blurt #315（LSApplicationWorkspace 返回、hopReturnCap）](https://github.com/AssemblyAI/blurt/pull/315) · [dictus #430（Typeless 保活观测）](https://github.com/getdictus/dictus-ios/issues/430) · [KeyboardKit：面包屑方案 iOS 17 失效](https://keyboardkit.com/blog/2024/01/31/how-to-not-navigate-back-to-the-keyboard-from-the-app) · [SO 42516357（Gboard `_systemNavigationAction`）](https://stackfinder.jp.net/questions/42516357/how-does-googles-custom-ios-keyboard-gboard-programmatically-dismiss-the-fron) · [saywick（AudioRecordingIntent）](https://github.com/jeffdeville/saywick) · [LocalFlow #115](https://github.com/ajbarryiii/LocalFlow/pull/115)
