import Foundation
import CoreMedia

/// 一条字幕。时间轴统一用「媒体秒数」，与 AVPlayer / CMTime 同源。
struct Cue: Identifiable, Equatable, Codable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String

    var displayText: String {
        text.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var duration: Double { max(0.001, end - start) }
}

/// 词级切片：由 SpeechTranscriber 的 AttributedString runs 里取出的 audioTimeRange。
struct WordSlice {
    let start: Double
    let end: Double
    let text: String
}

/// 把词级片段打包成一条条可播放的字幕：
/// 靠标点、停顿、字数、时长四个条件断句，避免一条字幕占满整屏。
enum CuePacker {
    private static let hardStops: Set<Character> = ["。", "！", "？", "…", ".", "!", "?"]
    private static let softStops: Set<Character> = ["，", "、", "；", "：", ",", ";", ":"]

    static func pack(_ words: [WordSlice],
                     maxChars: Int = 20,
                     maxDuration: Double = 6.0,
                     pauseBreak: Double = 0.35) -> [Cue] {
        var cues: [Cue] = []
        var buffer = ""
        var cueStart: Double = 0
        var cueEnd: Double = 0
        var open = false

        func flush() {
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, cueEnd > cueStart {
                cues.append(Cue(start: cueStart, end: max(cueEnd, cueStart + 0.25), text: trimmed))
            }
            buffer = ""
            open = false
        }

        for word in words {
            let piece = word.text
            guard !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            if open {
                let tooLong = buffer.count + piece.count > maxChars
                let tooSlow = word.end - cueStart > maxDuration
                let paused = word.start - cueEnd > pauseBreak
                if tooLong || tooSlow || paused { flush() }
            }

            // 断开后第一个词是标点：并回上一条，别让字幕以「，」「。」开头
            let stripped = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            let punctuationOnly = !stripped.isEmpty && stripped.allSatisfy { hardStops.contains($0) || softStops.contains($0) }
            if punctuationOnly, !open, !cues.isEmpty {
                cues[cues.count - 1].text += stripped
                cues[cues.count - 1].end = max(cues[cues.count - 1].end, word.end)
                cueEnd = word.end
                continue
            }

            if !open {
                cueStart = word.start
                open = true
            }
            buffer += piece
            cueEnd = word.end

            // 句末标点收尾，太短的不切（避免“。”单独成条）
            if let last = piece.last, hardStops.contains(last), buffer.count >= 4 {
                flush()
            } else if let last = piece.last, softStops.contains(last), buffer.count >= 12 {
                flush()
            }
        }
        flush()
        return cues
    }
}

/// SRT 序列化与落盘。
enum SRT {
    static func timecode(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalMS = Int((clamped * 1000).rounded())
        let h = totalMS / 3_600_000
        let m = (totalMS / 60_000) % 60
        let s = (totalMS / 1000) % 60
        let ms = totalMS % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    static func string(from cues: [Cue]) -> String {
        cues.enumerated().map { index, cue in
            """
            \(index + 1)
            \(timecode(cue.start)) --> \(timecode(cue.end))
            \(cue.displayText)

            """
        }.joined()
    }

    @discardableResult
    static func write(_ cues: [Cue], to url: URL) throws -> Int {
        try string(from: cues).write(to: url, atomically: true, encoding: .utf8)
        return cues.count
    }
}
