import AVFoundation
import MediaToolbox
import CoreMedia

/// MTAudioProcessingTap 的上下文。回调是 C 函数指针，只能通过 clientInfo/storage 传状态。
private final class TapContext: @unchecked Sendable {
    let outputFormat: AVAudioFormat
    var bridge: PCMBridge?
    var onBuffer: ((AVAudioPCMBuffer, CMTime) -> Void)?
    /// 自维护的媒体时钟：按输出帧数严格累加，保证相邻 buffer 首尾相接。
    /// 不用 MTAudioProcessingTapGetSourceAudio 的 timeRange —— 实测它在起播瞬间
    /// 会给负值/跳变，SpeechAnalyzer 遇到「时间戳回退」会直接抛 -17 并终止结果流；
    /// 遇到「时间戳间隙」又会把一句话切碎成单字。
    var clock = CMTime(value: 0, timescale: 48_000)

    init(outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
    }
}

private func tapContext(_ tap: MTAudioProcessingTap) -> TapContext? {
    let storage = MTAudioProcessingTapGetStorage(tap)
    guard storage != UnsafeMutableRawPointer(bitPattern: 0x1) else { return nil }
    return Unmanaged<TapContext>.fromOpaque(storage).takeUnretainedValue()
}

private func tapInit(_ tap: MTAudioProcessingTap,
                     _ clientInfo: UnsafeMutableRawPointer?,
                     _ storageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>) {
    // 转移 passRetained 的所有权给 tap，由 finalize 负责 release
    storageOut.pointee = clientInfo
}

private func tapFinalize(_ tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    guard storage != UnsafeMutableRawPointer(bitPattern: 0x1) else { return }
    Unmanaged<TapContext>.fromOpaque(storage).release()
}

private func tapPrepare(_ tap: MTAudioProcessingTap,
                        _ maxFrames: CMItemCount,
                        _ processingFormat: UnsafePointer<AudioStreamBasicDescription>) {
    guard let context = tapContext(tap),
          let sourceFormat = AVAudioFormat(streamDescription: processingFormat) else { return }
    context.bridge = PCMBridge(inputFormat: sourceFormat, outputFormat: context.outputFormat)
    context.clock = CMTime(value: 0, timescale: 48_000)
}

private func tapUnprepare(_ tap: MTAudioProcessingTap) {
    tapContext(tap)?.bridge = nil
}

private func tapProcess(_ tap: MTAudioProcessingTap,
                        _ numberFrames: CMItemCount,
                        _ flags: MTAudioProcessingTapFlags,
                        _ bufferList: UnsafeMutablePointer<AudioBufferList>,
                        _ numberFramesOut: UnsafeMutablePointer<CMItemCount>,
                        _ flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
    guard let context = tapContext(tap), let bridge = context.bridge else {
        flagsOut.pointee = flags
        numberFramesOut.pointee = 0
        return
    }

    var timeRange = CMTimeRange.zero
    var outFlags = flags
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferList,
                                                    &outFlags, &timeRange, numberFramesOut)
    flagsOut.pointee = outFlags

    guard status == noErr, numberFramesOut.pointee > 0 else { return }

    let frameCount = AVAudioFrameCount(numberFramesOut.pointee)
    guard let source = AVAudioPCMBuffer(pcmFormat: bridge.inputFormat, frameCapacity: frameCount) else { return }
    source.frameLength = frameCount
    copyPCM(from: bufferList, to: source)

    guard let converted = bridge.convert(source) else { return }

    let start = context.clock
    let ticks = Int64(converted.frameLength) * Int64(context.clock.timescale) / Int64(context.outputFormat.sampleRate)
    context.clock = start + CMTime(value: ticks, timescale: context.clock.timescale)

    context.onBuffer?(converted, start)
}

private func copyPCM(from source: UnsafeMutablePointer<AudioBufferList>, to destination: AVAudioPCMBuffer) {
    let src = UnsafeMutableAudioBufferListPointer(source)
    let dst = UnsafeMutableAudioBufferListPointer(destination.mutableAudioBufferList)
    for index in 0..<min(src.count, dst.count) {
        guard let srcData = src[index].mData, let dstData = dst[index].mData else { continue }
        let bytes = Int(min(src[index].mDataByteSize, dst[index].mDataByteSize))
        if bytes > 0 { memcpy(dstData, srcData, bytes) }
    }
}

/// 给 AVPlayerItem 挂音频抽头：不解码额外文件、不改播放路径，
/// 直接在播放器自己的音频管线上拿到 PCM（与画面天然同步）。
final class PlayerAudioTap {
    private let context: TapContext
    private var installed = false

    init(outputFormat: AVAudioFormat, onBuffer: @escaping (AVAudioPCMBuffer, CMTime) -> Void) {
        self.context = TapContext(outputFormat: outputFormat)
        self.context.onBuffer = onBuffer
    }

    /// 把时钟对齐到播放位置（起播、跳转后必须调用，否则字幕整体偏移）
    func syncClock(to seconds: Double) {
        context.clock = CMTime(seconds: max(0, seconds), preferredTimescale: 48_000)
    }

    /// 生成可赋给 AVPlayerItem.audioMix 的混音参数（含 tap）
    func makeAudioMix(track: AVAssetTrack) -> AVAudioMix? {
        guard !installed else { return nil }

        let clientInfo = Unmanaged.passRetained(context).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: clientInfo,
            init: tapInit,
            finalize: tapFinalize,
            prepare: tapPrepare,
            unprepare: tapUnprepare,
            process: tapProcess
        )

        var tapOut: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                kMTAudioProcessingTapCreationFlag_PostEffects,
                                                &tapOut)
        guard status == noErr, let tap = tapOut else {
            // create 失败时 init 回调不会被调用，所有权还在我们手里
            Unmanaged<TapContext>.fromOpaque(clientInfo).release()
            return nil
        }

        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap

        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        installed = true
        return mix
    }
}
