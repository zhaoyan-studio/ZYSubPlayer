import Foundation
import AVFoundation
import CoreMedia

/// 预扫描：用 AVAssetReader 以远高于实时的速度把整条音轨解码出来，
/// 喂进同一套 SpeechPipeline，把整个文件先转成字幕。
///
/// 好处是字幕零延迟、词级时间戳更完整；代价是要等扫描进度追上播放位置。
/// 这里做了背压：喂到识别进度之前 20 秒就停一下，避免整片音频堆在内存里。
@available(macOS 26.0, *)
enum AssetScanner {

    /// - Parameters:
    ///   - startAt: 从第几秒开始扫（续扫时传上次扫到的位置）
    ///   - onProgress: 已扫到的媒体秒数
    /// - Returns: 是否正常扫到结尾（false = 中途取消/失败）
    @discardableResult
    static func scan(url: URL,
                     pipeline: SpeechPipeline,
                     durationHint: Double,
                     startAt: Double = 0,
                     onRecover: (@MainActor (Double, Double) -> Void)? = nil,
                     onEvent: (@MainActor (String) -> Void)? = nil,
                     envelope: SpeechEnvelope? = nil,
                     onProgress: @escaping @MainActor (Double) -> Void) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ScanError.noAudioTrack
        }

        let reader = try AVAssetReader(asset: asset)

        // 直接让 reader 输出成 Analyzer 需要的采样率/声道，减少转换成本
        let target = pipeline.targetFormat
        // 直接让 reader 输出成 Analyzer 要的采样率/声道/**位深**，
        // 这样后面不用再过 AVAudioConverter：转换器在 16k float32 → 16k int16 这种
        // 「同采样率、只换位深」的场景里会悄悄丢帧（实测 10523 秒素材丢了 319 秒 = 3%），
        // 而我们的时间轴是按转换后的帧数累加的，丢帧就等于字幕越往后跑得越早。
        let isFloat = target.commonFormat == .pcmFormatFloat32
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: target.sampleRate,
            AVNumberOfChannelsKey: Int(target.channelCount),
            AVLinearPCMBitDepthKey: isFloat ? 32 : 16,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: true
        ]
        // 续扫：直接从断点往后读，不用从头再来
        if startAt > 0.5 {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: startAt, preferredTimescale: 1000),
                                           duration: .positiveInfinity)
        }

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ScanError.readerSetupFailed }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? ScanError.readerSetupFailed
        }

        let decodeFormat = AVAudioFormat(commonFormat: target.commonFormat,
                                         sampleRate: target.sampleRate,
                                         channels: target.channelCount,
                                         interleaved: false)!
        guard let bridge = PCMBridge(inputFormat: decodeFormat, outputFormat: target) else {
            throw ScanError.readerSetupFailed
        }

        var clock = CMTime(seconds: max(0, startAt), preferredTimescale: 48_000)
        var started = startAt > 0.5
        var fedSeconds: Double = max(0, startAt)

        // 背压窗口。识别长时间不给进度时逐步放宽，最多 4 分钟（16k 单声道 ≈ 8 MB），
        // 避免死等到卡住（曾经在 20 秒窗口处永久停住）
        var lead: Double = 20
        var lastSeenProcessed = pipeline.processedThrough
        var lastAdvanceAt = Date()
        var lastRelaxAt = Date()
        var skippedBuffers = 0
        var skippedSeconds: Double = 0

        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return false }

            guard let pcm = pcm(from: sample, format: decodeFormat) else {
                // 取不出 PCM（格式异常/坏帧）：不能 continue 了事，
                // 否则这里既不推音频也不推进时钟，界面就永久停在当前秒数。
                let frames = CMSampleBufferGetNumSamples(sample)
                let dur = frames > 0 ? Double(frames) / target.sampleRate : 0
                clock = clock + CMTime(value: Int64(dur * 48_000), timescale: 48_000)
                fedSeconds = CMTimeGetSeconds(clock)
                skippedBuffers += 1
                skippedSeconds += dur
                if skippedBuffers % 50 == 1 {
                    await onEvent?("解码异常：已跳过 \(skippedBuffers) 段 / \(String(format: "%.1f", skippedSeconds))s（位置 \(String(format: "%.1f", fedSeconds))s）")
                }
                continue
            }

            if !started {
                // 以第一帧的呈现时间为原点，避免带 edit list 的素材整体偏移
                let origin = CMSampleBufferGetPresentationTimeStamp(sample)
                if origin.isValid, origin.seconds > 0 {
                    clock = CMTime(seconds: origin.seconds, preferredTimescale: 48_000)
                }
                started = true
            }

            guard let converted = bridge.convert(pcm) else {
                let dur = pcm.frameLength > 0 ? Double(pcm.frameLength) / target.sampleRate : 0
                clock = clock + CMTime(value: Int64(dur * 48_000), timescale: 48_000)
                fedSeconds = CMTimeGetSeconds(clock)
                skippedBuffers += 1
                skippedSeconds += dur
                continue
            }
            // 时间轴权威来源：样本自带的 PTS。
            // 曾经用「帧数累加」当时钟，遇到解码/转换丢帧就会整体压缩，
            // 表现为越播字幕越早（实测 3 小时素材被压缩 3%）。用 PTS 兜底后
            // 每个缓冲区都重新锚到真实时间，任何丢帧都不会累积成漂移。
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if pts.isValid, pts.seconds.isFinite, pts.seconds >= 0 {
                let delta = pts.seconds - CMTimeGetSeconds(clock)
                // 只在大偏差时重锚；PTS 与帧累加的微小差（几百毫秒级）忽略，
                // 否则反复回退起点会让 Analyzer 拒收音频、看起来像卡住
                if delta > 0.5 || delta < -1.0 {
                    clock = CMTime(seconds: pts.seconds, preferredTimescale: 48_000)
                }
            }
            let start = clock
            clock = clock + CMTime(value: Int64(converted.frameLength) * 48_000 / Int64(target.sampleRate),
                                   timescale: 48_000)
            envelope?.appendAtTime(converted, seconds: CMTimeGetSeconds(start))
            pipeline.push(converted, at: start)

            fedSeconds = CMTimeGetSeconds(clock)
            await onProgress(fedSeconds)

            // 背压：识别没跟上就先别喂
            while fedSeconds - pipeline.processedThrough > lead {
                if Task.isCancelled { reader.cancelReading(); return false }

                let nowProcessed = pipeline.processedThrough
                if nowProcessed > lastSeenProcessed + 0.01 {
                    lastSeenProcessed = nowProcessed
                    lastAdvanceAt = Date()
                    lastRelaxAt = Date()
                } else {
                    let frozen = Date().timeIntervalSince(lastAdvanceAt)

                    if frozen > 5, Date().timeIntervalSince(lastRelaxAt) > 4 {
                        // 先放宽窗口：可能只是识别比解码慢
                        lead = min(lead * 2, 240)
                        lastRelaxAt = Date()
                    }

                    if frozen > 25 {
                        // 25 秒一点结果都没有 = 不是慢，是停了。
                        // 常见于超长静音段（转写器不吐任何结果），或内部结果流提前结束。
                        // 处理办法：重建分析器并直接把进度认领到当前喂到的位置，接着往下扫。
                        let stalledFrom = lastSeenProcessed
                        let resumeAt = fedSeconds
                        await onRecover?(stalledFrom, resumeAt)
                        await pipeline.restart(at: resumeAt)
                        lastSeenProcessed = pipeline.processedThrough
                        lastAdvanceAt = Date()
                        lastRelaxAt = Date()
                        lead = 20
                        break
                    }
                }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }

        // 时间轴自检：喂完的秒数应该和素材时长基本一致。
        // 差得多说明解码/转换中丢帧了，这时候字幕时间轴是错的，必须报警。
        if durationHint > 10 {
            let drift = fedSeconds - durationHint
            if abs(drift) > max(2.0, durationHint * 0.005) {
                await onEvent?(String(format: "时间轴漂移警告：喂到 %.1fs，素材 %.1fs，差 %+.1fs（%.2f%%）",
                                      fedSeconds, durationHint, drift, 100 * drift / max(durationHint, 1)))
            }
        }
        if skippedBuffers > 0 {
            await onEvent?("本次扫描共跳过 \(skippedBuffers) 段无法解码的音频（累计 \(String(format: "%.1f", skippedSeconds))s）")
        }
        if reader.status == .failed, let error = reader.error { throw error }
        return reader.status == .completed && !Task.isCancelled
    }

    /// 只解码、不识别：快速扫一遍音轨攒出能量包络。
    /// 3 小时素材大约几十秒，用来给老缓存（没有包络）补一次对齐。
    static func speechEnvelope(url: URL, sampleRate: Double = 16000) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ScanError.noAudioTrack
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ScanError.readerSetupFailed }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ScanError.readerSetupFailed }

        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                                      channels: 1, interleaved: false) else {
            throw ScanError.readerSetupFailed
        }
        let env = SpeechEnvelope()
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return env.snapshot() }
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0,
                  let block = CMSampleBufferGetDataBuffer(sample),
                  let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)) else { continue }
            buf.frameLength = AVAudioFrameCount(frames)
            let length = CMBlockBufferGetDataLength(block)
            let planes = UnsafeMutableAudioBufferListPointer(buf.mutableAudioBufferList)
            guard planes.count == 1, let dst = planes[0].mData, length <= Int(planes[0].mDataByteSize) else { continue }
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: dst) == kCMBlockBufferNoErr
            else { continue }
            env.append(buf)
            count += 1
        }
        if reader.status == .failed, let error = reader.error { throw error }
        return env.snapshot()
    }

    /// CMSampleBuffer → AVAudioPCMBuffer（要求 reader 输出的是单声道 Float32 紧凑布局）
    private static func pcm(from sample: CMSampleBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0,
              let block = CMSampleBufferGetDataBuffer(sample),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frames)

        let length = CMBlockBufferGetDataLength(block)
        let planes = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard planes.count == 1, let destination = planes[0].mData else { return nil }
        let capacity = Int(planes[0].mDataByteSize)
        guard length <= capacity else { return nil }

        let status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: destination)
        guard status == kCMBlockBufferNoErr else { return nil }
        return buffer
    }

    enum ScanError: LocalizedError {
        case noAudioTrack
        case readerSetupFailed

        var errorDescription: String? {
            switch self {
            case .noAudioTrack: return "没有音频轨道"
            case .readerSetupFailed: return "AVAssetReader 初始化失败"
            }
        }
    }
}
