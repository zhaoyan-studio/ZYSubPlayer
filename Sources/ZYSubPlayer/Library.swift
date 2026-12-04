import Foundation

/// 播放列表 / 播放历史里的一条记录。
/// 只存路径不存 bookmark：本 App 没有开沙盒，普通路径重启后照样能读。
struct MediaEntry: Codable, Identifiable, Equatable {
    var path: String
    var name: String
    var duration: Double = 0
    var lastPosition: Double = 0
    var addedAt: Date = Date()
    var lastPlayedAt: Date?

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }

    var exists: Bool { FileManager.default.fileExists(atPath: path) }

    /// 上次看到哪了（超过 3 秒且没到结尾才算有效）
    var resumablePosition: Double {
        guard duration > 0, lastPosition > 3, lastPosition < duration - 5 else { return 0 }
        return lastPosition
    }
}

struct LibrarySnapshot: Codable {
    var playlist: [MediaEntry] = []
    var history: [MediaEntry] = []
}

/// 播放列表与播放历史的落盘（~/Library/Application Support/ZYSubPlayer/library.json）
enum MediaLibrary {
    static var directory: URL {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let base = support.appendingPathComponent("ZYSubPlayer", isDirectory: true)
        // 改名前的播放列表 / 历史：搬过来，别让用户丢记录
        if !FileManager.default.fileExists(atPath: base.path) {
            let legacy = support.appendingPathComponent("ZYPlayer", isDirectory: true)
            if FileManager.default.fileExists(atPath: legacy.path) {
                try? FileManager.default.moveItem(at: legacy, to: base)
            }
        }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static var fileURL: URL { directory.appendingPathComponent("library.json") }

    static func load() -> LibrarySnapshot {
        guard let data = try? Data(contentsOf: fileURL) else { return LibrarySnapshot() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(LibrarySnapshot.self, from: data)) ?? LibrarySnapshot()
    }

    static func save(_ snapshot: LibrarySnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
