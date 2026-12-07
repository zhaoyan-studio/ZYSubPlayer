# ZYSubPlayer — 实时生成字幕的 macOS 播放器

中文 | [English](README.en.md)

[![Release](https://img.shields.io/github/v/release/zhaoyan-studio/ZYSubPlayer?label=release)](https://github.com/zhaoyan-studio/ZYSubPlayer/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/zhaoyan-studio/ZYSubPlayer/total)](https://github.com/zhaoyan-studio/ZYSubPlayer/releases)
![Platform](https://img.shields.io/badge/macOS-26%2B%20%C2%B7%20Apple%20Silicon-black)
[![License](https://img.shields.io/github/license/zhaoyan-studio/ZYSubPlayer)](LICENSE)

**[⬇ 下载最新版](https://github.com/zhaoyan-studio/ZYSubPlayer/releases/latest)** · 安装包 `ZYSubPlayer-0.1.0-macos26-arm64.zip`（2.5 MB）

![ZYSubPlayer：本地实时生成中文字幕](docs/screenshot.png)

AVPlayer 播放 → 从播放器音频管线取 PCM → `SpeechAnalyzer` 转写 → 字幕叠在画面上 → 导出 SRT。

两条取音频的路都做了，界面上可以切：

| 模式 | 音频来源 | 特点 | 适用 |
| --- | --- | --- | --- |
| **实时** | `MTAudioProcessingTap` 挂在 `AVPlayerItem.audioMix` 上 | 边播边转，延迟 1~3 秒（volatile 即时预览兜底） | 直播、流媒体、不想等的场景 |
| **预扫描**（默认） | `AVAssetReader` 以几十倍速解码整条音轨 | 字幕零延迟、词级时间戳完整、时间轴更准 | 本地文件 |

全部代码在 `Sources/ZYSubPlayer/`，已在本机（macOS 27.0.1 / Swift 6.4）编译通过、运行验证。

字幕落盘缓存 + 起播闸门都在：同一个视频第二次打开是**秒开、零转写**；只转了一半则从断点续扫。

---

## 下载安装

不想自己编译，直接用发布包：

1. 打开 [Releases](https://github.com/zhaoyan-studio/ZYSubPlayer/releases/latest)，下载 `ZYSubPlayer-<版本>-macos26-arm64.zip`
2. 解压，把 `ZYSubPlayer.app` 拖进「应用程序」
3. **首次打开请右键 →「打开」**：应用没有开发者签名与公证，双击会被 Gatekeeper 拦下（也可以先执行 `xattr -dr com.apple.quarantine /Applications/ZYSubPlayer.app`）

校验下载完整性：

```bash
shasum -a 256 -c ZYSubPlayer-0.1.0-macos26-arm64.zip.sha256
```

需要 macOS 26+ 与 Apple Silicon；Intel Mac 与 Windows 均不支持。

## 从源码构建

```bash
cd ZYSubPlayer
swift run                 # 调试直跑
./build.sh                # 打成 build/ZYSubPlayer.app（有 bundle id，权限记录更干净）
open build/ZYSubPlayer.app
```

⌘O 打开文件，空格暂停/播放，控制条右侧切换字幕策略「边播边转 / 转完再播」，旁边是实时字幕总开关。当前系统已装的模型是 `zh-CN` / `zh-TW`，代码会优先挑**已安装**的语言，避免首次跑去下载（本机实测下载会报 Network Error）。

---

## 数据流

```
                    ┌─ 实时模式：AVPlayer 音频渲染管线 → MTAudioProcessingTap
音频（媒体时间轴）──┤
                    └─ 预扫描模式：AVAssetReader 快速解码整条音轨
                                   │
                          PCMBridge（采样率/位深/声道 → Analyzer 格式）
                                   │
                      AsyncStream<AnalyzerInput>(bufferStartTime: t)
                                   │
                    SpeechAnalyzer + SpeechTranscriber
                                   │  final / volatile
                    ┌──────────────┴──────────────┐
                 volatile 文本               final + 词级 audioTimeRange
              （仅实时模式显示）                    │
                                        CuePacker 断句 → CueStore
                                                  │
                                    当前时间查表 → 字幕条 / 导出 SRT
```

核心设计：**时间轴由喂给 Analyzer 的 `bufferStartTime` 决定**，字幕时间天然就是播放器时间，查表用 `player.currentTime` 即可，不需要任何 offset 换算。预扫描模式下跳转连管线都不用动，纯查表。

---

## 播放器功能

| 功能 | 怎么用 |
| --- | --- |
| 当前文件名 | 控制条第二行左侧，长文件名中间省略 |
| 播放 / 暂停 | **空格键**（全局，焦点在滑块上也能用）或**点画面** |
| 播放列表 | 控制条最右 `list.bullet` 打开侧栏；⌘O 可**多选**一次加入多条；上一个 / 下一个按钮、播完整片自动播下一条 |
| 播放历史 | 侧栏切到「播放历史」，最近 40 条，显示时长 / 上次看到的位置 / 多久前看的，点一下接着播 |
| 浮窗播放 | `pip.enter` 按钮开无边框置顶小窗（可拖拽、可缩放、跨 Space 常驻、**点别的窗口也不消失**）；**开浮窗时主窗口真的不展示**（点 Dock 也不会弹回来），关浮窗自动恢复；鼠标移上去浮出时间轴（可拖） |
| 字幕开关 | `captions.bubble` 按钮：关掉后**完全不建转写管线**（不加载模型、不扫描、不占 CPU），就是个普通播放器 |
| 复制字幕 | ⌘C 复制当前这句；`doc.on.doc` 菜单可复制全部（纯文本 / SRT） |

播放列表和播放历史存在 `~/Library/Application Support/ZYSubPlayer/library.json`，退出再开还在，并且会记住每个文件**上次看到哪儿**，下次打开自动接上。

键盘：`空格` 播放/暂停、`←` / `→` 后退 / 前进 10 秒、`⌘O` 打开文件、`⌘C` 复制当前字幕。

## 起播闸门：起播即满字幕

打开文件后**不立刻播**，等字幕覆盖到位再起播，两种策略在控制条上切（预扫描起不来时会自动退回实时转写，这条不占选项）：

| 策略 | 条件 | 体验 |
| --- | --- | --- |
| **边播边转**（默认） | 字幕覆盖到「当前位置 + 20 秒」即起播；最多等 5 秒兜底 | 起播后前 20 秒字幕完整，之后边播边补 |
| **转完再播** | 整片转写完才起播，不设超时 | 真正的"满字幕"，代价是等扫描（实测 40–50× 实时，3 小时片约 4 分钟） |

等待期间字幕层显示"字幕准备中…"，用户随时可以点播放键跳过闸门（主动播放永远优先）。闸门实现在 `PlayerModel.beginGate / maybeOpenGate`，阈值是 `gateLead = 20`、`gateTimeout = 5`。

## 字幕缓存：不重复转写

缓存键 = 绝对路径 + 文件大小 + 修改时间 + 语言，SHA256 之后存 `~/Library/Caches/ZYSubPlayer/<hash>.json`，条目里带投影进度：

```swift
CueCacheEntry(coveredUntil: 312.5, completed: false, duration: 5400, locale: "zh-CN", cues: [...])
```

打开文件时按缓存状态分三路，**关键点是前两路都不去加载语音模型**：

1. `completed == true` → 直接把 cues 灌进 `CueStore`，跳过 `SpeechPipeline`，状态栏显示"已有字幕缓存，直接复用"，立即起播。
2. `completed == false` 且 `coveredUntil > 1` → 先灌已有 cues，再用 `AssetScanner(startAt: coveredUntil - 1)` 从断点往后续扫。回退 1 秒是为了接住断点处被截断的半句；重叠部分由 `CueStore` 的单调裁剪规则合并（新 cue 头部裁到上一条末尾，尾部保留，不丢内容）。
3. 无缓存 → 正常整片扫描。

落盘时机：每 3 秒节流的增量写（扫描中崩了最多丢 3 秒进度）、扫到结尾时写 `completed = true`、关闭文件/切文件/退出时再写一次。写盘用 `.atomic`，不会留半截 JSON。控制条右下角的垃圾桶按钮可以清掉当前视频的缓存，强制下次重转。

## 应用图标

`Assets/AppIcon-1024.png` 是图标源图（已去掉生成水印、只留 Z 标志，圆角外透明），README 顶部那张展示图由它加应用窗口截图合成。打包时 `build.sh` 用 `sips` 生成完整 iconset、`iconutil` 转 `AppIcon.icns`，并写入 `CFBundleIconFile`。

## 实测踩到的十个坑

1. **`MTAudioProcessingTapGetSourceAudio` 的 timeRange 不能直接用。** 起播头两帧会给 `nan` / 负值 / 回跳，而 SpeechAnalyzer 对时间戳严格单调，一回退就抛 `SFSpeechErrorDomain Code=17 "Audio input timestamp overlaps or precedes prior audio input"`，整条结果流当场结束（现象就是"永远没字幕"）。改成**按输出帧数自己累加时钟**，见 `PlayerAudioTap.swift`。
2. **时间戳留缝会把句子切碎。** 试过拿 tap 的 timeRange 做锚点（只取向前的那次），每帧多出 20ms 空隙，final 结果就变成 `0.00-0.26 你好`、`0.34-0.42 好` 这种单字碎片。相邻 buffer 必须严格首尾相接。
3. **游标精度会丢帧。** `CMTime(preferredTimescale: 600)` 累加 0.256s 被截断成 153/600，几帧后时间戳就开始重叠。时钟统一用 `timescale: 48000`。
4. **词级时间戳只在 final 结果里。** volatile 结果整段共享一个 range（实测 `30.00-36.98`），没有逐词拆分，断句只能基于 final。
5. **标点会跑到下一条字幕开头。** 因为断句发生在标点前，`，` `。` 就单起了一行。`CuePacker` 里加了一条：断开后第一个词若是纯标点，并回上一条。
6. **喂太快会爆内存。** 2 小时的片子一次性灌进 AsyncStream 就是几百 MB。预扫描里做了背压：喂到识别进度前 20 秒就 sleep，`SpeechPipeline.processedThrough` 提供游标。
7. **预扫描在 20 秒处会永久卡死（长片必然踩到）。** 早先预扫描为了不开 volatile 结果，只开 `.fastResults`，于是进度游标只在 final 结果里前进；连续几句话没有 final 时，背压 `while fed - processedThrough > 20` 就永远等不到，扫描停在第 20 秒、一条字幕都不出。修法是**预扫描也开 `.volatileResults`，只拿它的 `range.end` 当进度、从不显示它的文本**；再给背压加一个看门狗：识别 5 秒不吐进度就把窗口翻倍（上限 240 秒），彻底杜绝死锁。
8. **自己算 offset 拖窗口会抖。** 之前用 `DragGesture.translation` 改窗口原点：窗口一动，手势坐标系跟着动，反过来又改原点，形成正反馈抖动。换成交给 AppKit 的 `NSWindow.performDrag(with:)`（`WindowDragArea` 这个 NSViewRepresentable），窗口由系统接管拖动，丝滑无抖动。
9. **`NSPanel` 默认 `hidesOnDeactivate = true`。** 这就是浮窗「点了别的窗口就没了」的原因——App 一失活，面板自己就躲起来。显式设成 `false` 才是一个常驻浮窗。
10. **CLT 工具链没有 SwiftUI 宏插件。** 只装 Command Line Tools 时 `@State` / `@StateObject` 会报 `external macro implementation type 'SwiftUIMacros.StateMacro' could not be found`。这里用 `@ObservedObject` + 单例模型绕开，你在 Xcode 里可以换回 `@StateObject`。

---

## 能力边界（提前知道）

- **实时模式的延迟**：final 比音频晚 1~3 秒，界面用 volatile 做即时预览、播完保留 4 秒兜底。
- **预扫描模式的冷启动**：靠起播闸门挡住——默认等字幕领先 20 秒才起播；选「转完再播」则整片扫完才开播。有缓存时没有冷启动这回事。扫描速度实测 40–50 倍实时（10523 秒的片子 217 秒扫完，含模型加载）。
- **跳转**：实时模式倒退或前跳超过 3 秒要重建管线（约 0.3~1 秒）；预扫描模式跳转零成本。
- **倍速**：超过 1.5× 实时模式明显掉字，控制条里已标注。
- **纯音乐/强噪声**：SpeechTranscriber 不是音乐场景模型，会硬出字；必要时在 `CueStore` 加置信度阈值过滤（`result.text` 的 `transcriptionConfidence` 属性已可拿到）。
- **双语/翻译**：同一个 `SpeechAnalyzer` 可以挂多个 module，`SpeechTranscriber` 按 locale 各挂一个即可。

## 还能往上加

- **加载现成 SRT**：写个解析器灌进 `CueStore` 就完事，界面层不用动。
- **字幕样式面板**：`SubtitleBar` 的字号/背景/位置现在是常量，抽到 `UserDefaults` 即可。
- **导出台词稿**：`CueStore.cues` 直接拼纯文本，跳过时间码。
- **边扫边导**：扫描完成时自动把 SRT 写到视频同目录（现在需要手动点「导出 SRT」）。
- **缓存随片携带**：把缓存文件从 `~/Library/Caches` 改成视频同目录的 `.<name>.lscache`，换机器也不用重转。
- **外部 SRT 优先**：打开时若同目录已有同名 `.srt`，直接当"完整缓存"接管，彻底不转写。

---

## 文件清单

| 文件 | 作用 |
| --- | --- |
| `SpeechPipeline.swift` | SpeechAnalyzer 封装：建模型、喂音频、拆词、收结果、进度游标 |
| `PlayerAudioTap.swift` | MTAudioProcessingTap 安装 + 自维护媒体时钟（实时模式） |
| `AssetScanner.swift` | AVAssetReader 快速解码 + 背压（预扫描模式） |
| `PCMBridge.swift` | 采样率 / 位深 / 声道转换到 Analyzer 格式 |
| `Cue.swift` | Cue 模型、按标点与停顿断句、SRT 序列化 |
| `CueStore.swift` | 单调不重叠的字幕索引与按时间查询 |
| `CueCache.swift` | 字幕缓存键与读写（增量进度 + 完成标记） |
| `Assets/AppIcon-1024.png` | 应用图标源图（1024，圆角透明） |
| `Library.swift` | 播放列表 / 播放历史的数据模型与落盘 |
| `PlayerModel.swift` | 播放、跳转、双模式切换、缓存命中/续扫、起播闸门、导出 |
| `PlayerView.swift` | 画面 + 字幕层 + 控制条 + 侧栏 + 浮窗 |
| `App.swift` | 应用入口 |
| `build.sh` | 打包成 .app |

## 字幕时间轴校准（音频能量吸附）

**问题**：识别器给出的词级 `audioTimeRange` 会把「上一句说完 → 这一句开口」之间的停顿算进这一句，
字幕就会在静音里提前冒出来；而且每条提前量都不一样（实测 0.1–7 秒），所以「整体平移」救不了。

**做法**：扫描时顺手算一条 0.1 秒/帧的音频能量包络（`SpeechEnvelope`），
每写一条字幕前用 `CueAlign.snap` 把它钉到真实发声起点：起点落在静音里就后移到下一段持续 ≥0.3 秒的发声处，
终点落在静音里就回退到最后的发声结束点。包络跟字幕一起进缓存，下次打开直接复用；
老缓存没有包络时，后台跑一次「只解码不识别」的快速扫描（3 小时素材约 25 秒）补上并重排。

**实测（一段 10523 秒的中文演讲，3590 条字幕）**：

| 指标 | 校准前 | 校准后 |
| --- | --- | --- |
| 起点落在静音里的字幕 | 1033 条（28.8%） | 75 条（2.1%） |
| 单条位移 | — | 780 条被移动，中位 0.38 秒，最大 5.2 秒 |
| 典型例子 | `103.62`（该处 −60 dB 静音，真发声在 108.8） | `108.78`（钉在开口处） |

---

## 时间轴不漂移的两条硬约束（改代码前必读）

1. **不要把时钟建立在「转换后的帧数累加」上。** `AVAudioConverter` 在「同采样率、只换位深」时会悄悄丢帧（实测 10523 秒素材丢 256.7 秒 = 2.44%），帧累加当钟就会让字幕越播越早。现在 `AssetScanner` 让 reader 直出 Analyzer 需要的采样率 / 声道 / 位深 / 非交错标记，并用样本 PTS 兜底重锚（偏差 > 0.5 秒才修正）。
2. **能量包络和字幕必须同一时间基准。** `SpeechEnvelope` 通过 `appendAtTime` 按真实时间落帧，否则吸附会把字幕钉到错误位置。

扫描结束会自检：喂完秒数与素材时长偏差超过 `max(2 秒, 0.5%)` 就写「时间轴漂移警告」到 `~/Library/Logs/ZYSubPlayer/scan.log`。看到这条日志就说明时钟又坏了，不要忽略。

## 系统要求

- macOS 26 或更高（`SpeechAnalyzer` / `SpeechTranscriber` 只在 26+ 提供）
- Apple Silicon（当前构建 target 为 arm64）
- 只需 Command Line Tools，不需要 Xcode
- 需要系统已安装中文语音模型（本机 zh-CN / zh-TW 均可）
- Release 里下载的 `.app` 没有开发者签名与公证，首次打开请**右键 → 打开**（或 `xattr -dr com.apple.quarantine ZYSubPlayer.app`）

## 许可

[MIT](LICENSE)，版权归 赵岩 所有（2026）。图标与截图随仓库按同一许可使用。

## 参与

见 [CONTRIBUTING.md](CONTRIBUTING.md)。发现安全问题请走 [SECURITY.md](SECURITY.md)，不要开公开 issue。
