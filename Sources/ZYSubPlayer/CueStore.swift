import Foundation

/// 时间轴索引的字幕仓库：负责「单调不重叠」的落盘规则和按时间查询。
final class CueStore {
    private(set) var cues: [Cue] = []
    private var lastEnd: Double = 0

    var count: Int { cues.count }

    func reset() {
        cues.removeAll()
        lastEnd = 0
    }

    func append(_ incoming: [Cue]) {
        for var cue in incoming {
            guard !cue.displayText.isEmpty else { continue }
            if cue.end <= cue.start { cue.end = cue.start + 0.5 }

            // 与已有字幕重叠时保留新的（识别结果会自我修正），但头部裁剪到单调
            if cue.start < lastEnd - 0.05 {
                if cue.end - lastEnd < 0.3 { continue }
                cue.start = lastEnd + 0.02
            }

            // 同一句话重复上报时丢掉
            if let last = cues.last,
               last.displayText == cue.displayText,
               cue.start - last.start < 1.5 {
                continue
            }

            cues.append(cue)
            lastEnd = cue.end
            if cues.count > 4000 { cues.removeFirst(500) }
        }
        cues.sort { $0.start < $1.start }
    }

    /// 当前时间点正在播的那一条
    func activeCue(at time: Double) -> Cue? {
        var low = 0, high = cues.count - 1, found = -1
        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].start <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard found >= 0, cues[found].end > time else { return nil }
        return cues[found]
    }

    /// 刚刚播完的一条：用于实时识别有 1~3s 延迟时「字幕追不上」的兜底显示
    func recentCue(at time: Double, grace: Double) -> Cue? {
        guard let last = cues.last else { return nil }
        guard last.end <= time else { return activeCue(at: time) }
        return time - last.end <= grace ? last : nil
    }
}
