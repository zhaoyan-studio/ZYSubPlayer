import AVFoundation

/// 把播放器/解码出来的音频统一转成 Analyzer 期望的格式。
/// 播放路径在音频线程偶尔调用，转换器本身是状态化的，只能串行使用。
final class PCMBridge {
    let inputFormat: AVAudioFormat
    let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    var needsConversion: Bool { converter != nil }

    init?(inputFormat: AVAudioFormat, outputFormat: AVAudioFormat) {
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat

        if inputFormat.sampleRate == outputFormat.sampleRate,
           inputFormat.channelCount == outputFormat.channelCount,
           inputFormat.commonFormat == outputFormat.commonFormat,
           inputFormat.isInterleaved == outputFormat.isInterleaved {
            self.converter = nil
            return
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            return nil
        }
        converter.sampleRateConverterQuality = AVAudioQuality.min.rawValue
        converter.primeMethod = .none
        self.converter = converter
    }

    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return input }

        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 64
        guard capacity > 0,
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }

        var error: NSError?
        var supplied = false
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return input
        }

        guard error == nil, status == .haveData || status == .inputRanDry || status == .endOfStream else {
            return nil
        }
        return output.frameLength > 0 ? output : nil
    }
}
