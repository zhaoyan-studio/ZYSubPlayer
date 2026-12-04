import Foundation
import AVFoundation

/// 音频能量包络：扫描时顺手攒下来，用来做「字幕吸附到真实发声起点」。
///
/// 为什么要它：SpeechTranscriber 给出的词级 range 经常把「上一段说完了到这一句开口」
/// 之间的停顿也算进这一句，导致字幕提前 0.3–7 秒冒出来（实测一段 3 小时中文演讲里 28.8% 的
/// 字幕起点落在静音里）。字幕整体平移解决不了——每条的提前量都不一样，
/// 只能拿音频自己的能量曲线把起点重新钉回发声的那一刻。
///
/// 体量很小：0.1 秒一帧，3 小时也才 10.8 万个数（≈400 KB）。
final class SpeechEnvelope {
    /// 一帧 0.1 秒
    static let hop: Double = 0.1

    private let lock = NSLock()
    private var frames: [Float] = []
    private var acc: Double = 0
    private var accCount: Int = 0

    var hop: Double { Self.hop }

    func reset() {
        lock.lock()
        frames.removeAll(keepingCapacity: true)
        acc = 0
        accCount = 0
        lock.unlock()
    }

    /// 续扫/读缓存时灌回已有包络
    func restore(_ values: [Float]) {
        lock.lock()
        frames = values
        acc = 0
        accCount = 0
        lock.unlock()
    }

    /// 续扫：把包络补齐到指定秒数（中间用 -99 填），保证后续 append 落在正确位置
    func pad(to seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        let need = max(0, Int(seconds / Self.hop))
        if need > frames.count {
            frames.append(contentsOf: repeatElement(-99, count: need - frames.count))
        }
    }

    func snapshot() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return frames
    }

    var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return frames.isEmpty
    }

    /// 按媒体时间戳追加：包络还没到这个位置就先补静音帧
    func appendAtTime(_ buffer: AVAudioPCMBuffer, seconds: Double) {
        pad(to: seconds)
        append(buffer)
    }

    /// 从一块 PCM（Int16 或 Float32 单声道）里累加能量
    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let rate = buffer.format.sampleRate
        let framesPerHop = max(1, Int(rate * Self.hop))
        let count = Int(buffer.frameLength)

        var squares = [Double]()
        squares.reserveCapacity(count)
        if let f = buffer.floatChannelData {
            let p = f[0]
            for i in 0..<count { let v = Double(p[i]); squares.append(v * v) }
        } else if let s = buffer.int16ChannelData {
            let p = s[0]
            for i in 0..<count { let v = Double(p[i]) / 32768.0; squares.append(v * v) }
        } else {
            return
        }

        lock.lock()
        for v in squares {
            acc += v
            accCount += 1
            if accCount >= framesPerHop {
                let rms = (acc / Double(accCount)).squareRoot()
                frames.append(Float(20 * log10(max(rms, 1e-6))))
                acc = 0
                accCount = 0
            }
        }
        lock.unlock()
    }
}

/// 把识别出来的 cue 起点/终点吸附到音频里真正的发声时刻
enum CueAlign {

    /// - Parameters:
    ///   - cues: 原始 cue（时间轴来自识别器）
    ///   - envelope: 0.1 秒一帧的 dB 包络
    ///   - hop: 包络步长
    static func snap(_ cues: [Cue], envelope: [Float], hop: Double = SpeechEnvelope.hop) -> [Cue] {
        guard envelope.count > 20, !cues.isEmpty else { return cues }

        // 3 帧平滑，避免单个尖峰被当成语音
        let smooth = smoothed(envelope)
        let floorDb = percentile(smooth, 0.2)
        // 语音门限：比噪声底高 10 dB，且不低于 -45 dB
        let threshold = Float(max(floorDb + 10, -45))

        func isVoiced(_ t: Double, hold: Double) -> Bool {
            let start = Int(t / hop)
            let k = max(1, Int(hold / hop))
            guard start >= 0, start + k <= smooth.count else { return start >= 0 && start < smooth.count && smooth[start] >= threshold }
            for i in start..<(start + k) where smooth[i] < threshold { return false }
            return true
        }

        /// 从 t 之后找第一个持续 >=0.3s 的发声起点
        func onset(after t: Double, within maxAhead: Double) -> Double? {
            var i = Int(t / hop) + 1
            let end = min(smooth.count - 1, Int((t + maxAhead) / hop))
            var run = 0
            while i <= end {
                if smooth[i] >= threshold {
                    run += 1
                    if run >= 3 { return Double(i - 2) * hop }
                } else {
                    run = 0
                }
                i += 1
            }
            return nil
        }

        /// 从 t 往前找最后一个持续 >=0.2s 的发声结束点
        func trailing(_ t: Double, within maxBack: Double) -> Double? {
            var i = min(smooth.count - 1, Int(t / hop))
            let low = max(0, Int((t - maxBack) / hop))
            var run = 0
            while i >= low {
                if smooth[i] >= threshold {
                    run += 1
                    if run >= 2 { return Double(i + 1) * hop }
                } else {
                    run = 0
                }
                i -= 1
            }
            return nil
        }

        var result: [Cue] = []
        result.reserveCapacity(cues.count)
        for cue in cues {
            var start = cue.start
            var end = cue.end

            if !isVoiced(start, hold: 0.15) {
                let reach = min(8.0, max(0.3, end - start))
                if let o = onset(after: start, within: reach), o > start + 0.1 {
                    start = o - 0.02
                }
            }
            if !isVoiced(end, hold: 0.1), end - start > 0.6 {
                let reach = max(0.5, min(8.0, end - start))
                if let e = trailing(end, within: reach) {
                    end = max(start + 0.5, e + 0.1)
                }
            }
            result.append(Cue(id: cue.id, start: start, end: max(end, start + 0.2), text: cue.text))
        }
        return result
    }

    private static func smoothed(_ raw: [Float]) -> [Float] {
        guard raw.count > 2 else { return raw }
        var out = raw
        for i in 1..<(raw.count - 1) {
            out[i] = (raw[i - 1] + raw[i] + raw[i + 1]) / 3
        }
        return out
    }

    private static func percentile(_ values: [Float], _ p: Double) -> Double {
        guard !values.isEmpty else { return -60 }
        let sorted = values.sorted()
        let idx = max(0, min(sorted.count - 1, Int(Double(sorted.count) * p)))
        return Double(sorted[idx])
    }
}
