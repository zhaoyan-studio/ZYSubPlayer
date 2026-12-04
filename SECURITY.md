# 安全问题怎么报

**不要开公开 issue。** 请走 GitHub 仓库的 **Security → Report a vulnerability** 提交私有安全公告（只有维护者可见），这是唯一入口。仓库要在 Settings → Code security 里开启 Private vulnerability reporting，否则该入口不出现。

请带上：macOS 版本、芯片、ZYSubPlayer 版本（`Info.plist` 里的 `CFBundleVersion`）、复现步骤、崩溃日志或相关 `~/Library/Logs/ZYSubPlayer/scan.log` 片段。

## 本项目需要你知道的事实

- 应用**不主动联网**，没有下载器、没有遥测、没有自动更新。
- 中文转写依赖系统 `SpeechAnalyzer`，音频交给**系统语音框架**处理，是否上云由 macOS 与其模型决定，应用无法控制也无法阻止。涉及隐私敏感内容时请勿使用转写功能。
- 字幕缓存明文存在 `~/Library/Caches/ZYSubPlayer/`，内容是视频的转写文本。**缓存会泄露你在看什么**，共享机器上建议用完清掉。
- 播放列表 / 播放历史明文存在 `~/Library/Application Support/ZYSubPlayer/library.json`，包含文件绝对路径。
- 构建产物是 ad-hoc 签名，**没有公证**。请不要把它当作可信来源分发给别人，需要分发就自己重新签名。

## 我们不认为算漏洞的

- 没有公证导致 Gatekeeper 拦截（这是分发策略问题，不是安全缺陷）
- 系统语音模型未安装导致的识别失败
- 恶意视频文件导致 `AVFoundation` 崩溃（属于系统框架）

## 维护者怎么处理

收到公告后 7 天内确认收到，30 天内给出修复计划或说明不修的理由。修好后在 Release 说明里致谢（除非报告者要求匿名）。
