import Foundation
import CryptoKit

/// 字幕缓存：扫描到一半就先落盘，下次打开同一个文件直接从断点续扫；
/// 整片扫完就标记完成，再打开直接读缓存，完全不碰语音模型。
struct CueCacheEntry: Codable {
    var version: Int = 2
    var coveredUntil: Double
    var completed: Bool
    var duration: Double
    var locale: String
    var cues: [Cue]
    /// 0.1 秒一帧的音频能量包络（dB），用来把字幕吸附到真实发声点；老缓存没有这一段
    var envelope: [Float]? = nil
}

enum CueCache {
    static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let current = base.appendingPathComponent("ZYSubPlayer", isDirectory: true)
        // 兼容改名前的目录（ZYPlayer / 更早的 LiveSubPlayer）：一次性搬过来，
        // 别让用户已经扫好的几小时字幕作废。顺序从新到旧，只搬第一个存在的。
        // 「不存在」或「存在但仍空」都要搬：App 启动时先建了空目录也不能挡住迁移
        let currentEmpty = (try? FileManager.default.contentsOfDirectory(atPath: current.path))?.isEmpty ?? true
        if currentEmpty {
            for old in ["ZYPlayer", "LiveSubPlayer"] {
                let legacy = base.appendingPathComponent(old, isDirectory: true)
                if FileManager.default.fileExists(atPath: legacy.path) {
                    if (try? FileManager.default.contentsOfDirectory(atPath: legacy.path))?.isEmpty == false {
                        try? FileManager.default.removeItem(at: current)
                        try? FileManager.default.moveItem(at: legacy, to: current)
                        break
                    }
                }
            }
        }
        return current
    }

    /// 文件身份 = 绝对路径 + 大小 + 修改时间 + 语言，任一变化就换一份缓存，
    /// 避免换了内容/换了语言却读到旧字幕
    static func key(for url: URL, locale: Locale) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let raw = "\(url.standardizedFileURL.path)|\(size)|\(Int(mtime))|\(locale.identifier(.bcp47))"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func fileURL(for key: String) -> URL {
        directory.appendingPathComponent("\(key).json")
    }

    static func load(key: String) -> CueCacheEntry? {
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(CueCacheEntry.self, from: data),
              entry.version == 2 else {
            return nil
        }
        return entry
    }

    @discardableResult
    static func save(_ entry: CueCacheEntry, key: String) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entry)
            // 原子写：扫描中途被杀掉也不会留下半截 JSON
            try data.write(to: fileURL(for: key), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func remove(key: String) {
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }
}
