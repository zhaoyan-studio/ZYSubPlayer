# ZYSubPlayer — a macOS player that generates subtitles in real time

English | [中文](README.md)

[![Release](https://img.shields.io/github/v/release/zhaoyan-studio/ZYSubPlayer?label=release)](https://github.com/zhaoyan-studio/ZYSubPlayer/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/zhaoyan-studio/ZYSubPlayer/total)](https://github.com/zhaoyan-studio/ZYSubPlayer/releases)
![Platform](https://img.shields.io/badge/macOS-26%2B%20%C2%B7%20Apple%20Silicon-black)
[![License](https://img.shields.io/github/license/zhaoyan-studio/ZYSubPlayer)](LICENSE)

**[⬇ Download the latest release](https://github.com/zhaoyan-studio/ZYSubPlayer/releases/latest)** · asset `ZYSubPlayer-0.1.0-macos26-arm64.zip` (2.5 MB)

![ZYSubPlayer generating Chinese subtitles locally](docs/screenshot.png)

Plays with `AVPlayer`, taps the player's own audio pipeline for PCM, transcribes with `SpeechAnalyzer`, overlays subtitles, exports SRT. **Fully local, no telemetry, no network access.**

<!-- 待补：10 秒 GIF（字幕跟着语音滚 + 浮窗） -->

> A 10-second GIF of subtitles scrolling in sync is worth more than any paragraph here.

## Why this one

Most "subtitle player" projects just run a streaming ASR model and stamp the current clock on a sentence. That drifts. This project treats the timeline as the hard problem:

- **Pre-scan mode** decodes the whole audio track at ~40–50× realtime, so subtitles are complete before you press play ("满字幕 at start").
- **Energy-envelope snapping** pins each cue to the real speech onset instead of the ASR-reported range. On a 3-hour Chinese talk, cues starting inside silence dropped from 28.8% to 2.1% (median shift 0.38 s).
- **PTS-anchored clock** — because `AVAudioConverter` silently drops frames when only the bit depth changes (10523 s in → 10266 s out, −2.44%), and a frame-accumulated clock makes subtitles progressively earlier (≈4 s off by minute 3).

## Two audio paths

| Mode | Audio source | Behaviour |
| --- | --- | --- |
| Real-time | `MTAudioProcessingTap` on `AVPlayerItem.audioMix` | 1–3 s latency, volatile preview covers the gap |
| Pre-scan (default) | `AVAssetReader`, whole track at 40–50× realtime | zero-latency subtitles, word-level timing |

## Features

- Start-gate: waits until subtitles are 20 s ahead (max 5 s), or "scan fully then play"
- Cache keyed by path + size + mtime + locale: reopen is instant, half-scanned files resume from the breakpoint
- Playlist and history, remembering the last position per file
- Floating always-on-top panel; the main window is genuinely hidden while floating; click another app and the panel stays
- Subtitles can be toggled off — then no speech pipeline is created at all
- Copy current / all subtitles (⌘C), export SRT
- Space or click the picture to play/pause, `←` / `→` seek ±10 s

## Install

Grab the prebuilt app instead of compiling:

1. Open [Releases](https://github.com/zhaoyan-studio/ZYSubPlayer/releases/latest) and download `ZYSubPlayer-<version>-macos26-arm64.zip`
2. Unzip and drag `ZYSubPlayer.app` into `/Applications`
3. **First launch: right-click → Open.** The app is neither code-signed nor notarized, so a plain double-click is blocked by Gatekeeper. Alternatively run `xattr -dr com.apple.quarantine /Applications/ZYSubPlayer.app`

Verify the download:

```bash
shasum -a 256 -c ZYSubPlayer-0.1.0-macos26-arm64.zip.sha256
```

## Requirements

- macOS 26 or newer (`SpeechAnalyzer` / `SpeechTranscriber` exist only from 26)
- Apple Silicon (current build target is arm64)
- Command Line Tools only — **no Xcode needed**
- A Chinese speech model installed in the system (zh-CN / zh-TW)

## Build

```bash
git clone https://github.com/zhaoyan-studio/ZYSubPlayer.git
cd ZYSubPlayer
swift build
./build.sh release
open build/ZYSubPlayer.app
```

The build is ad-hoc signed. On first launch macOS will ask for Speech Recognition permission. Because it is not notarized, downloaded copies are blocked by Gatekeeper — right-click → Open, or `xattr -dr com.apple.quarantine ZYSubPlayer.app`.

## Data flow

```
audio ──┬─ realtime: AVPlayer render pipeline → MTAudioProcessingTap
        └─ pre-scan: AVAssetReader (fast decode)
                       │
              AsyncStream<AnalyzerInput>(bufferStartTime: t)
                       │
              SpeechAnalyzer + SpeechTranscriber
                       │  final + word-level audioTimeRange
              CuePacker → CueAlign.snap(envelope) → CueStore
                       │
              lookup at player.currentTime → subtitle bar / SRT
```

## Known limitations

- macOS 26+ / Apple Silicon only; no Windows or Intel build.
- Cache and history are stored in plain text under `~/Library/`; the cache reveals what you watched.
- Real-time mode drops words above 1.5× playback rate.
- DRM-protected content is not supported.
- First scan of a long video takes minutes (≈ 20× realtime on a 3-hour file).

## License

[MIT](LICENSE). Copyright © 2026 赵岩.
