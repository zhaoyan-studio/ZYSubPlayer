# 参与开发

先读 [README](README.md) 的「时间轴不漂移的两条硬约束」一节，那是这个项目唯一不能碰坏的东西。

## 环境

- macOS 26 或更高（`SpeechAnalyzer` 只在 26+ 有）
- Apple Silicon
- Command Line Tools 即可，不需要装 Xcode：

```bash
xcode-select --install
swift --version     # 应为 Apple Swift 6.x
```

## 构建与运行

```bash
git clone https://github.com/zhaoyan-studio/ZYSubPlayer.git
cd ZYSubPlayer
swift build                 # 编译
swift run                   # 直接跑（无 bundle id，权限会记在终端头上）
./build.sh release          # 打成 build/ZYSubPlayer.app
open build/ZYSubPlayer.app
```

`build.sh` 会顺带做图标（`sips` + `iconutil`）、写 `Info.plist` 和 ad-hoc 签名。首次启动会请求语音识别权限。

## 代码地图

| 文件 | 职责 | 改动风险 |
| --- | --- | --- |
| `SpeechPipeline.swift` | `SpeechAnalyzer` 封装、喂音频、拆词、进度游标 | 中 |
| `AssetScanner.swift` | `AVAssetReader` 预扫描、背压、时钟、卡死自愈 | **高（时间轴相关）** |
| `CueAlign.swift` | 音频能量包络 + 字幕吸附 | **高（时间轴相关）** |
| `PCMBridge.swift` | 格式转换（正常情况下不该被触发） | 中 |
| `PlayerAudioTap.swift` | 实时模式 `MTAudioProcessingTap` | 高 |
| `Cue.swift` / `CueStore.swift` | 断句、SRT、索引 | 低 |
| `CueCache.swift` | 缓存键、增量落盘、版本号 | 低（改结构记得提 version） |
| `PlayerModel.swift` | 播放状态机、闸门、缓存命中、扫描调度 | 中 |
| `PlayerView.swift` | 界面、快捷键、浮窗 | 低 |

## 提交前自查

1. `swift build` 通过，没有新增 warning（尤其是并发相关的）。
2. 拿一段 **3 分钟以上、含较长停顿** 的中文音频，走一遍整片预扫描，确认 `~/Library/Logs/ZYSubPlayer/scan.log` 里**没有**「时间轴漂移警告」。
3. 改了 `CueCacheEntry` 的字段就把它 `version` 加一，否则老缓存会被解成脏数据。
4. 改了缓存格式/键，需要在加载时做一次迁移或明确丢弃，不要静默返回 nil 让用户重扫 3 小时。
5. 不要在仓库里提交测试视频、字幕缓存、`.build/`、`.app`。测试素材请用自制 30–60 秒片段或 CC0 素材。
6. 新增用户可见文案（提示、错误）时保留中文，界面是中文的。

## PR

- 一个 PR 只做一件事，标题写清「修了什么 / 加了什么」。
- 涉及时间轴、音频格式、缓存结构的改动，请在 PR 描述里贴**改前 / 改后的实测数字**（例如喂入秒数、包络帧数、最大漂移），本项目的每次回归都是靠这个抓出来的。
- 大改动先开 issue 讨论，别一次甩 800 行。

## 行为准则

见 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。技术争论可以尖锐，对人不行。
