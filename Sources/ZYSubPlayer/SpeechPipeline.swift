import Foundation
import Speech
import AVFoundation
import CoreMedia

enum SpeechPipelineError: LocalizedError {
    case unavailable
    case unsupportedLocale(String)
    case noAudioFormat
    case modelDownloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "本机不支持 SpeechTranscriber（需要 macOS 26 及以上，且 Apple Silicon）"
        case .unsupportedLocale(let l): return "该语言没有可用的识别模型：\(l)"
        case .noAudioFormat: return "拿不到 Analyzer 支持的音频格式"
        case .modelDownloadFailed(let m): return "识别模型下载失败：\(m)"
        }
    }
}

/// SpeechAnalyzer 的薄封装：喂音频 → 收结果 → 产出 Cue。
///
/// 关键点：`AnalyzerInput(buffer:bufferStartTime:)` 把每一帧的下标钉在「媒体时间轴」上，
/// 所以结果的 range 天生就是播放器时间，不需要再自己维护 offset，
/// 拖进度条、跳播都不会让字幕整体错位。
@available(macOS 26.0, *)
final class SpeechPipeline {
    let targetFormat: AVAudioFormat
    let locale: Locale

    private var transcriber: SpeechTranscriber
    private var analyzer: SpeechAnalyzer
    private var input: AsyncStream<AnalyzerInput>.Continuation
    private var resultTask: Task<Void, Never>?

    // MARK: 回调（都在主线程触发）
    var onCues: (([Cue]) -> Void)?
    var onVolatile: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    var onDownloadProgress: ((Double) -> Void)?

    /// 是否开启实时预览（volatile）。预扫描模式下必须关掉，否则会把「还没播到的内容」显示出来
    let live: Bool

    private let progressLock = NSLock()
    private var _processedThrough: Double = 0
    /// 已经被识别消化到的媒体秒数，预扫描用它做背压（喂太快会撑爆内存）
    var processedThrough: Double {
        progressLock.lock(); defer { progressLock.unlock() }
        return _processedThrough
    }

    static func supportedLocales() async -> [Locale] {
        await SpeechTranscriber.supportedLocales
    }

    static func make(locale: Locale = Locale(identifier: "zh-CN"),
                     live: Bool = true) async throws -> SpeechPipeline {
        guard SpeechTranscriber.isAvailable else { throw SpeechPipelineError.unavailable }

        let supported = await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
        guard supported.contains(locale.identifier(.bcp47)) else {
            throw SpeechPipelineError.unsupportedLocale(locale.identifier(.bcp47))
        }

        // 首次运行会下载模型（几百 MB），之后走本地缓存
        let probe = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
            do { try await request.downloadAndInstall() }
            catch { throw SpeechPipelineError.modelDownloadFailed(error.localizedDescription) }
        }

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe]) else {
            throw SpeechPipelineError.noAudioFormat
        }
        return try SpeechPipeline(locale: locale, format: format, transcriber: probe, live: live)
    }

    private init(locale: Locale, format: AVAudioFormat, transcriber: SpeechTranscriber, live: Bool) throws {
        self.live = live
        self.locale = locale
        self.targetFormat = format
        self.transcriber = transcriber
        self.analyzer = SpeechAnalyzer(modules: [transcriber])

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.input = continuation

        let analyzer = self.analyzer
        Task { try? await analyzer.start(inputSequence: stream) }
    }

    func start() {
        resultTask?.cancel()
        resultTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await result in self.transcriber.results {
                    self.markProcessed(CMTimeGetSeconds(result.range.end))
                    let words = Self.wordSlices(from: result.text, fallback: result.range)
                    if result.isFinal {
                        let cues = CuePacker.pack(words)
                        await MainActor.run {
                            if !cues.isEmpty { self.onCues?(cues) }
                            self.onVolatile?("")
                        }
                    } else if self.live {
                        let preview = String(result.text.characters)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        await MainActor.run { self.onVolatile?(preview) }
                    }
                }
            } catch {
                await MainActor.run { self.onFailure?(error.localizedDescription) }
            }
        }
    }

    /// 认领一段「已放弃」的时间：重建分析器后，把进度直接推到当前喂到的位置，
    /// 免得背压一直拿旧进度比对、再次卡死。
    func jumpProgress(to seconds: Double) {
        guard seconds.isFinite else { return }
        progressLock.lock()
        _processedThrough = max(_processedThrough, seconds)
        progressLock.unlock()
    }

    /// 重建分析器：识别长时间不吐结果（长静音、或内部流提前结束）时用来保命。
    /// 回调、locale、目标格式都不变，调用方无感。
    func restart(at seconds: Double) async {
        resultTask?.cancel()
        resultTask = nil
        input.finish()
        await analyzer.cancelAndFinishNow()

        let fresh = SpeechTranscriber(locale: locale,
                                      transcriptionOptions: [],
                                      reportingOptions: [.volatileResults, .fastResults],
                                      attributeOptions: [.audioTimeRange])
        let freshAnalyzer = SpeechAnalyzer(modules: [fresh])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()

        transcriber = fresh
        analyzer = freshAnalyzer
        input = continuation
        jumpProgress(to: seconds)

        Task { try? await freshAnalyzer.start(inputSequence: stream) }
        start()
    }

    private func markProcessed(_ seconds: Double) {
        guard seconds.isFinite else { return }
        progressLock.lock()
        _processedThrough = max(_processedThrough, seconds)
        progressLock.unlock()
    }

    /// 从音频线程调用：只做一次 AsyncStream yield，不加锁、不 await。
    func push(_ buffer: AVAudioPCMBuffer, at time: CMTime) {
        input.yield(AnalyzerInput(buffer: buffer, bufferStartTime: time))
    }

    /// 正常收尾：把最后一点音频算完，否则会吞掉最后半句
    func finish() async {
        input.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        resultTask?.cancel()
        resultTask = nil
    }

    /// 立即丢弃（切片、拖进度条时用）
    func cancel() async {
        resultTask?.cancel()
        resultTask = nil
        input.finish()
        await analyzer.cancelAndFinishNow()
    }

    // MARK: - 结果拆词
    private static func wordSlices(from text: AttributedString, fallback: CMTimeRange) -> [WordSlice] {
        var slices: [WordSlice] = []
        for run in text.runs {
            guard let range = run.audioTimeRange else { continue }
            let piece = String(text[run.range].characters)
            guard !piece.isEmpty else { continue }
            slices.append(WordSlice(start: CMTimeGetSeconds(range.start),
                                    end: CMTimeGetSeconds(range.end),
                                    text: piece))
        }
        if slices.isEmpty {
            let start = CMTimeGetSeconds(fallback.start)
            let end = CMTimeGetSeconds(fallback.end)
            let whole = String(text.characters)
            if !whole.isEmpty {
                slices = [WordSlice(start: start, end: max(end, start + 0.4), text: whole)]
            }
        }
        return slices
    }
}
