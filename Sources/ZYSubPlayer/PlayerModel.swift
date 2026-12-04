import Foundation
import AVFoundation
import CoreMedia
import AppKit
import SwiftUI
import Speech

enum CaptionMode: String, CaseIterable, Identifiable {
    case realtime
    case prefetch

    var id: String { rawValue }

    var title: String {
        switch self {
        case .realtime: return "实时"
        case .prefetch: return "预扫描"
        }
    }
}

/// 控制条上只暴露一个「字幕策略」选项，把「取音频路线」和「起播闸门」两层合成一个二选一：
/// 边播边转 / 转完再播 都是预扫描，差别只在起播闸门。
/// `.realtime` 不进 UI，只在预扫描起不来时自动兜底（网络盘、异常音轨等）。
enum CaptionPlan: String, CaseIterable, Identifiable {
    case realtime
    case scanAndPlay
    case scanThenPlay

    var id: String { rawValue }

    /// 控制条只露这两个；`.realtime` 是内部兜底，不给用户选
    static let userFacing: [CaptionPlan] = [.scanAndPlay, .scanThenPlay]

    var title: String {
        switch self {
        case .realtime: return "实时"
        case .scanAndPlay: return "边播边转"
        case .scanThenPlay: return "转完再播"
        }
    }
}

enum LibraryTab: String, CaseIterable, Identifiable {
    case playlist
    case history

    var id: String { rawValue }
    var title: String { self == .playlist ? "播放列表" : "播放历史" }
}

@MainActor
final class PlayerModel: ObservableObject {
    static let shared = PlayerModel()

    /// 起播闸门：字幕至少覆盖到「当前播放位置 + 这么多秒」才开播
    private let gateLead: Double = 20
    /// 闸门最长等待，等太久就直接播（宁可字幕追不上，也别让人干等）
    private let gateTimeout: Double = 5

    let player = AVPlayer()

    @Published var showImporter = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isPlaying = false
    @Published var isScrubbing = false
    @Published var scrubTime: Double = 0
    @Published var rate: Float = 1.0
    @Published var subtitle: String = ""
    @Published var status: String = "打开一个视频或音频文件（⌘O）"
    @Published var cueCount: Int = 0
    @Published var busy: Bool = false
    @Published var mode: CaptionMode = .prefetch
    @Published var scanProgress: Double = 0
    @Published var coveredSeconds: Double = 0
    @Published var scanSpeed: Double = 0
    @Published var scanning: Bool = false
    @Published var waitingForSubtitles = false
    @Published var cacheHit = false
    /// true = 必须整片扫完才起播（真正的「起播即满字幕」，代价是等扫描）
    @Published var waitFullScan = false

    // MARK: 播放列表 / 播放历史
    @Published var displayName: String = ""
    @Published var playlist: [MediaEntry] = []
    @Published var history: [MediaEntry] = []
    @Published var showLibrary: Bool = false
    @Published var libraryTab: LibraryTab = .playlist

    /// 实时字幕总开关：关掉就完全不建转写管线（不加载模型、不扫描、不占 CPU）
    @Published var subtitlesEnabled: Bool = true
    /// 浮窗播放
    @Published var isFloating: Bool = false
    /// 鼠标是否停在浮窗上（用来显示时间轴）
    @Published var floatingHover: Bool = false
    /// 字幕显示偏移（秒）。正数 = 字幕晚一点出现（识别时间戳普遍略早于真实发声）
    @Published var subtitleOffset: Double = UserDefaults.standard.double(forKey: "subtitleOffset") {
        didSet {
            UserDefaults.standard.set(subtitleOffset, forKey: "subtitleOffset")
            refreshSubtitle()
        }
    }

    private var store = CueStore()
    /// 音频能量包络：用来把字幕吸附到真实发声点
    private let envelope = SpeechEnvelope()
    private var aligning = false
    private var pipeline: SpeechPipeline?
    private var tap: PlayerAudioTap?
    private var audioTrack: AVAssetTrack?
    private var timeObserver: Any?
    private var currentURL: URL?
    private var scanTask: Task<Void, Never>?
    private var gateTask: Task<Void, Never>?
    private var locale = Locale(identifier: "zh-CN")

    private var pendingPlay = false
    private var scanCompleted = false
    private var coveredUntil: Double = 0
    private var cacheKey: String?
    private var lastCacheWrite = Date.distantPast
    private var lastProgressSample: (time: Date, covered: Double)?
    /// 自动重建分析器的次数（长静音 / 结果流中断时用来续命）
    private var scanRecoveries: Int = 0
    private var endObserver: NSObjectProtocol?
    private var floatingPanel: NSPanel?
    /// 主窗口引用（浮窗期间被 orderOut 隐藏，但对象还在）
    private(set) var hostWindow: NSWindow?
    private var lastPositionSave = Date.distantPast

    private var volatileText: String = "" {
        didSet { refreshSubtitle() }
    }

    init() {
        let snapshot = MediaLibrary.load()
        playlist = snapshot.playlist
        history = snapshot.history

        // 播完自动接下一个
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.currentURL != nil else { return }
                self.savePosition()
                if !self.playNext() {
                    self.isPlaying = false
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isFloating else { return }
                self.enforceFloatingOnly()
            }
        }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 20), queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                if !self.isScrubbing { self.currentTime = time.seconds }
                self.refreshSubtitle()
                if self.isPlaying, Date().timeIntervalSince(self.lastPositionSave) > 5 {
                    self.savePosition()
                }
            }
        }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    // MARK: - 打开文件

    func open(_ url: URL) {
        openFiles([url])
    }

    /// 文件选择器可能一次给多个文件：全部进播放列表，第一个开播
    func openFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task {
            for url in urls { _ = upsertPlaylistEntry(url) }
            persistLibrary()
            if let first = urls.first { await load(first) }
        }
    }

    // MARK: - 播放列表 / 历史

    @discardableResult
    private func upsertPlaylistEntry(_ url: URL) -> MediaEntry {
        if let index = playlist.firstIndex(where: { $0.path == url.path }) {
            return playlist[index]
        }
        let entry = MediaEntry(path: url.path, name: url.lastPathComponent)
        playlist.append(entry)
        return entry
    }

    private func entry(for url: URL) -> MediaEntry? {
        playlist.first(where: { $0.path == url.path && $0.duration > 0 })
            ?? history.first(where: { $0.path == url.path })
    }

    /// 播放某一条（列表里点一下就调这个）
    func playEntry(_ entry: MediaEntry) {
        guard entry.exists else {
            status = "文件不见了：\(entry.name)"
            return
        }
        Task { await load(entry.url) }
    }

    func removeFromPlaylist(_ entry: MediaEntry) {
        playlist.removeAll { $0.path == entry.path }
        persistLibrary()
        if currentURL?.path == entry.path {
            status = "已从播放列表移除（当前播放不受影响）"
        }
    }

    func removeFromHistory(_ entry: MediaEntry) {
        history.removeAll { $0.path == entry.path }
        persistLibrary()
    }

    func clearHistory() {
        history.removeAll()
        persistLibrary()
        status = "已清空播放历史"
    }

    /// 播放列表里的下一条；没有就返回 false（列表末尾不循环，符合主流习惯）
    @discardableResult
    func playNext() -> Bool {
        guard let current = currentURL,
              let index = playlist.firstIndex(where: { $0.path == current.path }),
              index + 1 < playlist.count else {
            return false
        }
        playEntry(playlist[index + 1])
        return true
    }

    @discardableResult
    func playPrevious() -> Bool {
        guard let current = currentURL,
              let index = playlist.firstIndex(where: { $0.path == current.path }),
              index > 0 else {
            return false
        }
        playEntry(playlist[index - 1])
        return true
    }

    /// 当前是否已经是列表末尾（界面用来禁用「下一个」）
    var hasNext: Bool {
        guard let current = currentURL,
              let index = playlist.firstIndex(where: { $0.path == current.path }) else { return false }
        return index + 1 < playlist.count
    }

    var hasPrevious: Bool {
        guard let current = currentURL,
              let index = playlist.firstIndex(where: { $0.path == current.path }) else { return false }
        return index > 0
    }

    private func persistLibrary() {
        MediaLibrary.save(LibrarySnapshot(playlist: playlist, history: history))
    }

    /// 记录这次播放：进/更新历史（最近在最前），并回填时长
    private func markPlayed(_ url: URL, duration: Double) {
        var entry = history.first(where: { $0.path == url.path })
            ?? playlist.first(where: { $0.path == url.path })
            ?? MediaEntry(path: url.path, name: url.lastPathComponent)
        entry.name = url.lastPathComponent
        entry.duration = duration
        entry.lastPlayedAt = Date()

        history.removeAll { $0.path == url.path }
        history.insert(entry, at: 0)
        if history.count > 40 { history.removeLast(history.count - 40) }

        if let index = playlist.firstIndex(where: { $0.path == url.path }) {
            playlist[index].duration = duration
        }
        persistLibrary()
    }

    /// 把当前位置写进历史，下次打开直接接着看
    private func savePosition() {
        guard let url = currentURL, currentTime > 0 else { return }
        lastPositionSave = Date()
        if let index = history.firstIndex(where: { $0.path == url.path }) {
            history[index].lastPosition = currentTime
            history[index].duration = duration
        }
        if let index = playlist.firstIndex(where: { $0.path == url.path }) {
            playlist[index].lastPosition = currentTime
            playlist[index].duration = duration
        }
        persistLibrary()
    }

    func setMode(_ newMode: CaptionMode) {
        guard newMode != mode else { return }
        mode = newMode
        guard let url = currentURL else { return }
        let resume = currentTime
        Task { await load(url, resumeAt: resume) }
    }

    /// 三合一的字幕策略（UI 只认这个，内部仍落到 mode + waitFullScan 两个原子上）
    var plan: CaptionPlan {
        guard mode == .prefetch else { return .realtime }
        return waitFullScan ? .scanThenPlay : .scanAndPlay
    }

    func setPlan(_ newPlan: CaptionPlan) {
        switch newPlan {
        case .realtime:
            setWaitFullScan(false)
            setMode(.realtime)
        case .scanAndPlay:
            setWaitFullScan(false)
            setMode(.prefetch)
        case .scanThenPlay:
            setWaitFullScan(true)
            setMode(.prefetch)
        }
    }

    private func load(_ url: URL, resumeAt: Double = 0) async {
        busy = true
        defer { busy = false }

        // 没有显式指定就从历史里恢复上次看到的位置
        var startAt = resumeAt
        if startAt <= 0 { startAt = entry(for: url)?.resumablePosition ?? 0 }

        player.pause()
        isPlaying = false
        pendingPlay = false
        waitingForSubtitles = false
        cacheHit = false
        gateTask?.cancel()
        gateTask = nil
        savePosition()
        if let prev = currentURL, prev != url { persistCache() }   // 换文件前先把上一个的进度落盘
        detachPipeline()
        resetStore()

        do {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                status = "这个文件没有音频轨道"
                return
            }
            let assetDuration = try await asset.load(.duration)
            duration = assetDuration.seconds.isFinite ? max(0, assetDuration.seconds) : 0
            currentURL = url
            displayName = url.lastPathComponent
            audioTrack = track
            locale = await Self.preferredLocale()
            markPlayed(url, duration: duration)
            _ = upsertPlaylistEntry(url)

            // 字幕总开关关掉 → 纯播放器，连模型都不加载
            if !subtitlesEnabled {
                present(asset, useTap: false)
                if startAt > 0 { await seekAsync(to: startAt) }
                status = "字幕已关闭（可随时打开）"
                startPlayback()
                return
            }

            let key = CueCache.key(for: url, locale: locale)
            cacheKey = key
            let cached = CueCache.load(key: key)
            let durationMatches = cached.map { abs($0.duration - duration) < 1.0 } ?? false

            // ① 整片字幕已有 → 什么都不用生成，连语音模型都不加载
            if let cached, cached.completed, durationMatches, !cached.cues.isEmpty {
                store.append(cached.cues)
                if let env = cached.envelope, !env.isEmpty {
                    envelope.restore(env)
                    realignCues()
                } else {
                    alignInBackground(url: url, key: key)
                }
                cueCount = store.count
                coveredUntil = cached.coveredUntil
                scanCompleted = true
                scanProgress = 1
                cacheHit = true
                present(asset, useTap: false)
                if startAt > 0 { await seekAsync(to: startAt) }
                status = startAt > 0
                    ? "已有字幕缓存（\(cueCount) 条），接着上次 \(timecode(startAt)) 继续"
                    : "已有字幕缓存（\(cueCount) 条），直接复用，未重新转写"
                startPlayback()
                return
            }

            // ② 只有半截 → 接着断点往后扫
            var resumeFrom: Double = 0
            // 防御：已经覆盖到片子结尾（差不到 2 秒）就当成完整缓存，
            // 否则会去扫最后几秒，产出一堆碎片还把好缓存覆盖掉
            if let cached, !cached.completed, durationMatches,
               cached.coveredUntil > 1, cached.coveredUntil < duration - 2 {
                store.append(cached.cues)
                if let env = cached.envelope, !env.isEmpty {
                    envelope.restore(env)
                    envelope.pad(to: max(0, cached.coveredUntil - 1))
                    realignCues()
                } else if mode == .prefetch {
                    // 老缓存没有包络：先快速解码一遍（只算能量，不识别），再接着扫
                    status = "校准字幕时间轴（分析音频能量，不重新识别）…"
                    if let env = try? await AssetScanner.speechEnvelope(url: url), !env.isEmpty {
                        envelope.restore(env)
                        envelope.pad(to: max(0, cached.coveredUntil - 1))
                        realignCues()
                    }
                }
                cueCount = store.count
                coveredUntil = cached.coveredUntil
                // 回退一秒接住断点处可能被截断的半句
                resumeFrom = max(0, cached.coveredUntil - 1)
                cacheHit = true
                status = "续接转写：已有 \(cueCount) 条，从 \(timecode(resumeFrom)) 继续"
            }

            status = "准备语音模型…"
            let newPipeline = try await SpeechPipeline.make(locale: locale, live: mode == .realtime)
            pipeline = newPipeline
            attachCallbacks(newPipeline)

            if mode == .realtime {
                present(asset, useTap: true, pipeline: newPipeline)
                newPipeline.start()
                status = "实时字幕就绪（\(Int(newPipeline.targetFormat.sampleRate)) Hz · \(locale.identifier(.bcp47))）"
                if startAt > 0 { await seekAsync(to: startAt) }
                startPlayback()
            } else {
                present(asset, useTap: false)
                newPipeline.start()
                startScan(url, pipeline: newPipeline, startAt: resumeFrom)
                if startAt > 0 { await seekAsync(to: startAt) }
                beginGate()
            }
        } catch {
            status = "加载失败：\(error.localizedDescription)"
        }
    }

    private static func preferredLocale() async -> Locale {
        let installed = await SpeechTranscriber.installedLocales
        if let hit = installed.first(where: { $0.identifier(.bcp47) == "zh-CN" }) { return hit }
        if let hit = installed.first(where: { $0.identifier(.bcp47).hasPrefix("zh") }) { return hit }
        if let hit = installed.first { return hit }
        return Locale(identifier: "zh-CN")
    }

    private func present(_ asset: AVAsset, useTap: Bool, pipeline: SpeechPipeline? = nil) {
        let item = AVPlayerItem(asset: asset)
        if useTap, let pipeline {
            let newTap = PlayerAudioTap(outputFormat: pipeline.targetFormat) { [envelope] buffer, time in
                // 实时模式也顺手攒包络：前缀用 -99 补齐到当前播放位置，保证帧对齐
                envelope.appendAtTime(buffer, seconds: max(0, time.seconds))
                pipeline.push(buffer, at: time)
            }
            if let mix = newTap.makeAudioMix(track: audioTrack!) {
                item.audioMix = mix
                newTap.syncClock(to: 0)
                tap = newTap
            } else {
                status = "音频抽头安装失败，无法实时转写"
            }
        }
        player.replaceCurrentItem(with: item)
    }

    private func seekAsync(to seconds: Double) async {
        await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
    }

    // MARK: - 起播闸门

    private func beginGate() {
        pendingPlay = true
        waitingForSubtitles = true
        isPlaying = false
        status = waitFullScan
            ? "字幕准备中，整片转写完自动起播（也可直接点播放）"
            : "字幕准备中，覆盖到位后自动起播（也可直接点播放）"
        gateTask?.cancel()
        gateTask = nil
        guard !waitFullScan else { return }   // 扫完再播：不设超时兜底
        gateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(self?.gateTimeout ?? 5) * 1_000_000_000)
            guard let self, self.pendingPlay else { return }
            self.startPlayback()
            self.status = "字幕还在追赶，已直接起播"
        }
    }

    private func maybeOpenGate() {
        guard pendingPlay else { return }
        if waitFullScan {
            guard scanCompleted else { return }
            startPlayback()
            status = "整片字幕就绪（\(cueCount) 条），开始播放"
            return
        }
        if scanCompleted || coveredUntil >= currentTime + gateLead || coveredUntil >= duration - 0.5 {
            startPlayback()
            // 状态行交给界面实时显示扫描进度，这里不写静态文案（否则会一直挂着不动）
            status = ""
        }
    }

    private func startPlayback() {
        pendingPlay = false
        waitingForSubtitles = false
        gateTask?.cancel()
        gateTask = nil
        if player.currentItem != nil { player.rate = rate }
        isPlaying = true
    }

    // MARK: - 预扫描

    func logScanEvent(_ message: String) {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        let dir = logs.appendingPathComponent("ZYSubPlayer", isDirectory: true)
        // 老日志（ZYPlayer 目录）并过来，保留历史记录
        if !FileManager.default.fileExists(atPath: dir.path) {
            let legacy = logs.appendingPathComponent("ZYPlayer", isDirectory: true)
            if FileManager.default.fileExists(atPath: legacy.path) {
                try? FileManager.default.moveItem(at: legacy, to: dir)
            }
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("scan.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }

    private func startScan(_ url: URL, pipeline: SpeechPipeline, startAt: Double) {
        // 只剩最后两秒以内的“尾巴”不值得再起一轮识别（还会覆盖掉可用缓存）
        if duration > 2, startAt >= duration - 2 {
            scanCompleted = true
            coveredUntil = max(coveredUntil, duration)
            scanProgress = 1
            persistCache(completed: true)
            logScanEvent("跳过尾部扫描：已覆盖到 \(timecode(coveredUntil))")
            return
        }
        scanning = true
        if startAt <= 0.5 { envelope.reset() }
        logScanEvent("开始扫描 \(url.lastPathComponent) 从 \(timecode(startAt))，时长 \(timecode(duration))")
        scanProgress = duration > 0 ? min(1, coveredUntil / duration) : 0
        let hint = duration
        scanTask = Task { [weak self] in
            guard let self else { return }
            do {
                let finished = try await AssetScanner.scan(url: url, pipeline: pipeline,
                                                           durationHint: hint, startAt: startAt,
                                                           onRecover: { stalledFrom, resumeAt in
                    self.scanRecoveries += 1
                    let message = String(format: "识别在 %@ 处停住（长时间无输出），已自动重建并跳到 %@ 继续（第 %d 次）",
                                         self.timecode(stalledFrom), self.timecode(resumeAt), self.scanRecoveries)
                    self.status = message
                    self.logScanEvent(message)
                }, onEvent: { message in
                    self.status = message
                    self.logScanEvent(message)
                }, envelope: self.envelope) { covered in
                    self.coveredUntil = max(self.coveredUntil, covered)
                    self.coveredSeconds = self.coveredUntil
                    self.scanProgress = self.duration > 0 ? min(1, self.coveredUntil / self.duration) : 0

                    let now = Date()
                    if let last = self.lastProgressSample {
                        let dt = now.timeIntervalSince(last.time)
                        if dt >= 1.0 {
                            let ds = self.coveredUntil - last.covered
                            self.scanSpeed = ds / dt
                            self.lastProgressSample = (now, self.coveredUntil)
                        }
                    } else {
                        self.lastProgressSample = (now, self.coveredUntil)
                    }

                    self.maybeOpenGate()
                }
                guard !Task.isCancelled else { return }
                self.logScanEvent("扫描结束 finished=\(finished) covered=\(self.timecode(self.coveredUntil)) cues=\(self.cueCount)")
                if finished {
                    self.scanCompleted = true
                    self.coveredUntil = max(self.coveredUntil, self.duration)
                    self.scanProgress = 1
                }
                await pipeline.finish()
                self.scanning = false
                self.scanSpeed = 0
                self.lastProgressSample = nil
                self.persistCache()
                self.maybeOpenGate()
                if self.scanCompleted {
                    self.status = "转写完成：\(self.cueCount) 条字幕"
                }
            } catch {
                self.scanning = false
                self.scanSpeed = 0
                self.lastProgressSample = nil
                self.status = "转写中断：\(error.localizedDescription)"
                // 预扫描一条字幕都没拿到就挂了（网络盘、异常音轨、读取权限）→ 退回实时转写，
                // 别把「打开就能播的播放器」交成一个没字幕的哑巴。
                if !Task.isCancelled, self.coveredUntil < 1, self.cueCount == 0 {
                    self.fallbackToRealtime(url: url)
                }
            }
        }
    }

    /// 预扫描不可用时退回实时转写。不暴露在控制条上，只作兜底。
    private func fallbackToRealtime(url: URL) {
        guard mode == .prefetch else { return }
        logScanEvent("预扫描不可用，自动退回实时转写")
        mode = .realtime
        waitFullScan = false
        let resume = currentTime
        Task { await load(url, resumeAt: resume) }
    }

    /// 用当前包络把已有字幕整体重钉一遍
    private func realignCues() {
        let env = envelope.snapshot()
        guard !env.isEmpty, !store.cues.isEmpty else { return }
        let before = store.cues.count
        let snapped = CueAlign.snap(store.cues, envelope: env)
        // 包络损坏时 snap 可能把字幕打散（曾经出现过 3692 条被写成 5 条的事故）
        guard snapped.count >= max(1, Int(Double(before) * 0.9)) else {
            logScanEvent("对齐结果异常（\(before) → \(snapped.count) 条），保留原字幕不写入")
            return
        }
        store.reset()
        store.append(snapped)
        cueCount = store.count
        refreshSubtitle()
        lastCacheWrite = Date.distantPast
        persistCacheIfDue()
        logScanEvent("字幕对齐完成：\(before) 条按音频能量重钉起点")
    }

    /// 老缓存没有包络：后台快速解码一遍补上
    private func alignInBackground(url: URL, key: String) {
        guard !aligning else { return }
        aligning = true
        let previous = status
        status = "校准字幕时间轴（分析音频能量，不重新识别）…"
        Task { [weak self] in
            guard let self else { return }
            defer { self.aligning = false }
            do {
                let env = try await AssetScanner.speechEnvelope(url: url)
                guard !env.isEmpty else { self.status = previous; return }
                self.envelope.restore(env)
                self.realignCues()
                self.status = "字幕时间轴已校准（\(self.store.count) 条）"
            } catch {
                self.status = "校准失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 缓存

    private func persistCache(completed: Bool? = nil) {
        guard let key = cacheKey, currentURL != nil, !store.cues.isEmpty else { return }
        let envSnapshot = envelope.snapshot()
        let entry = CueCacheEntry(coveredUntil: max(coveredUntil, store.cues.last?.end ?? 0),
                                  completed: completed ?? scanCompleted,
                                  duration: duration,
                                  locale: locale.identifier(.bcp47),
                                  cues: store.cues,
                                  envelope: envSnapshot.isEmpty ? nil : envSnapshot)
        CueCache.save(entry, key: key)
        lastCacheWrite = Date()
    }

    private func persistCacheIfDue() {
        guard Date().timeIntervalSince(lastCacheWrite) > 3 else { return }
        persistCache(completed: false)
    }

    // MARK: - 管线回调

    private func attachCallbacks(_ pipeline: SpeechPipeline) {
        pipeline.onCues = { [weak self] cues in
            guard let self else { return }
            let aligned = CueAlign.snap(cues, envelope: self.envelope.snapshot())
            self.store.append(aligned)
            self.cueCount = self.store.count
            self.refreshSubtitle()
            self.persistCacheIfDue()
        }
        pipeline.onVolatile = { [weak self] text in
            self?.volatileText = text
        }
        pipeline.onFailure = { [weak self] message in
            self?.status = "转写中断：\(message)"
        }
    }

    private func detachPipeline() {
        scanTask?.cancel()
        scanTask = nil
        gateTask?.cancel()
        gateTask = nil
        scanning = false
        if let old = pipeline {
            old.onCues = nil; old.onVolatile = nil; old.onFailure = nil
            Task { await old.finish() }
        }
        pipeline = nil
        tap = nil
    }

    private func resetStore() {
        store = CueStore()
        cueCount = 0
        subtitle = ""
        volatileText = ""
        scanProgress = 0
        scanning = false
        scanCompleted = false
        coveredUntil = 0
        coveredSeconds = 0
        scanSpeed = 0
        lastProgressSample = nil
        pendingPlay = false
        waitingForSubtitles = false
    }

    // MARK: - 传输控制

    func togglePlay() {
        isPlaying ? pause() : play()
    }

    func play() {
        // 用户主动点播放：不等闸门
        startPlayback()
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func setSubtitlesEnabled(_ on: Bool) {
        guard on != subtitlesEnabled else { return }
        subtitlesEnabled = on
        guard let url = currentURL else {
            status = on ? "字幕已开启，打开文件后生效" : "字幕已关闭"
            return
        }
        let resume = currentTime
        Task { await load(url, resumeAt: resume) }
    }

    func setWaitFullScan(_ value: Bool) {
        waitFullScan = value
        guard pendingPlay else { return }
        if value {
            gateTask?.cancel()
            gateTask = nil
            status = "字幕准备中，整片转写完自动起播"
        } else {
            maybeOpenGate()
            beginGate()   // 重新挂上超时兜底
            maybeOpenGate()
        }
    }

    func setSubtitleOffset(_ value: Double) {
        subtitleOffset = value
        status = value == 0
            ? "字幕时间偏移已关闭"
            : String(format: "字幕偏移 %+.1f 秒", value)
    }

    /// 键盘快进/快退（←→）
    func skip(by seconds: Double) {
        guard currentURL != nil else { return }
        seek(to: currentTime + seconds)
    }

    func setRate(_ value: Float) {
        rate = value
        if isPlaying { player.rate = value }
    }

    func beginScrub() {
        isScrubbing = true
        scrubTime = currentTime
    }

    func updateScrub(_ value: Double) {
        scrubTime = value
        subtitle = ""
    }

    func commitScrub() {
        isScrubbing = false
        seek(to: scrubTime)
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, max(duration - 0.05, 0)))
        let delta = clamped - currentTime
        currentTime = clamped
        subtitle = ""
        volatileText = ""
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)

        // 预扫描模式字幕已按整片建好，跳转只是查表，不用动管线
        guard mode == .realtime else { return }

        // 识别管线的音频下标必须连续；倒退或大跨度前跳会抛
        // "timestamp overlaps or precedes prior audio input"，必须重建
        if delta < -0.5 || delta > 3.0 {
            tap?.syncClock(to: clamped)
            restartPipeline(at: clamped)
        }
    }

    private func restartPipeline(at seconds: Double) {
        guard let track = audioTrack else { return }
        let wasPlaying = isPlaying
        if let old = pipeline {
            old.onCues = nil; old.onVolatile = nil; old.onFailure = nil
            Task { await old.cancel() }
        }
        pipeline = nil
        tap = nil

        Task {
            do {
                let newPipeline = try await SpeechPipeline.make(locale: locale, live: true)
                pipeline = newPipeline
                attachCallbacks(newPipeline)
                let newTap = PlayerAudioTap(outputFormat: newPipeline.targetFormat) { [envelope] buffer, time in
                    envelope.appendAtTime(buffer, seconds: max(0, time.seconds))
                    newPipeline.push(buffer, at: time)
                }
                if let mix = newTap.makeAudioMix(track: track) {
                    player.currentItem?.audioMix = mix
                    newTap.syncClock(to: seconds)
                    tap = newTap
                }
                newPipeline.start()
                if wasPlaying { player.rate = rate }
            } catch {
                status = "重建转写管线失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 字幕刷新

    private func refreshSubtitle() {
        // 字幕整体后移一点，让文字落在真正发声的时刻上
        let raw = isScrubbing ? scrubTime : currentTime
        let time = max(0, raw - subtitleOffset)
        var line = ""

        if let active = store.activeCue(at: time) {
            line = active.displayText
        } else if mode == .realtime, !volatileText.isEmpty {
            // 预扫描模式绝不能显示 volatile —— 那可能是还没播到的内容
            line = volatileText
        } else if let recent = store.recentCue(at: time, grace: 4.0) {
            line = recent.displayText
        }

        line = sanitize(line)
        if line != subtitle { subtitle = line }
    }

    private func sanitize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed.count > 90 ? String(trimmed.suffix(90)) : trimmed
    }

    // MARK: - 字幕偏移

    func adjustSubtitleOffset(_ delta: Double) {
        subtitleOffset = max(-5, min(5, subtitleOffset + delta))
        UserDefaults.standard.set(subtitleOffset, forKey: "subtitleOffset")
        refreshSubtitle()
        status = subtitleOffset == 0
            ? "字幕偏移已复位"
            : String(format: "字幕偏移 %+.1fs（正数=字幕延后显示）", subtitleOffset)
    }

    // MARK: - 复制字幕

    func copyCurrentSubtitle() {
        let text = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            status = "当前这一刻没有字幕可复制"
            return
        }
        writeToPasteboard(text)
        status = "已复制当前字幕"
    }

    func copyAllSubtitles(asSRT: Bool) {
        guard !store.cues.isEmpty else {
            status = "还没有字幕可复制"
            return
        }
        let text = asSRT
            ? SRT.string(from: store.cues)
            : store.cues.map { $0.displayText }.joined(separator: "\n")
        writeToPasteboard(text)
        status = "已复制 \(store.cues.count) 条字幕（\(asSRT ? "SRT" : "纯文本")）"
    }

    private func writeToPasteboard(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }

    // MARK: - 浮窗播放

    func toggleFloating() {
        isFloating ? closeFloating() : openFloating()
    }

    private func openFloating() {
        guard currentURL != nil else {
            status = "先打开一个文件再开浮窗"
            return
        }
        if floatingPanel == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 280),
                styleMask: [.borderless, .resizable],
                backing: .buffered,
                defer: false
            )
            panel.isFloatingPanel = true
            panel.level = .floating
            // NSPanel 默认 hidesOnDeactivate = true：一旦 App 失活（点了别的窗口）浮窗就会消失
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.backgroundColor = .black
            panel.hasShadow = true
            panel.isOpaque = true
            panel.minSize = NSSize(width: 280, height: 180)
            panel.contentView = NSHostingView(rootView: FloatingPlayerView())
            if let screen = NSScreen.main {
                let frame = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: frame.maxX - 480, y: frame.maxY - 300))
            }
            floatingPanel = panel
        }
        captureMainWindow()
        floatingPanel?.makeKeyAndOrderFront(nil)
        hostWindow?.orderOut(nil)
        isFloating = true
    }

    private func closeFloating() {
        guard isFloating || floatingPanel != nil else { return }
        floatingPanel?.orderOut(nil)
        isFloating = false
        floatingHover = false
        restoreMainWindow()
    }

    /// 记住主窗口对象（只在第一次拿到，之后一直复用）
    func captureMainWindow() {
        guard hostWindow == nil else { return }
        hostWindow = NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first { !($0 is NSPanel) && $0.isVisible }
        hostWindow?.isReleasedWhenClosed = false
    }

    /// 浮窗期间把主窗口彻底收起来，并把焦点交回浮窗
    func enforceFloatingOnly() {
        captureMainWindow()
        hostWindow?.orderOut(nil)
        floatingPanel?.orderFrontRegardless()
        floatingPanel?.makeKey()
    }

    func restoreMainWindow() {
        captureMainWindow()
        hostWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - 导出

    @discardableResult
    func exportSRT() -> URL? {
        guard let base = currentURL else { return nil }
        let name = base.deletingPathExtension().lastPathComponent
        let target = base.deletingLastPathComponent()
            .appendingPathComponent("\(name).\(locale.identifier(.bcp47)).srt")
        do {
            let count = try SRT.write(store.cues, to: target)
            status = "已导出 \(count) 条字幕：\(target.lastPathComponent)"
            return target
        } catch {
            status = "导出失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 丢掉该文件的缓存（想强制重新转写时用）
    func clearCache() {
        guard let key = cacheKey else { return }
        CueCache.remove(key: key)
        status = "已清除本地字幕缓存"
    }

    private func timecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d", total / 60 % 60, total % 60)
    }

    // MARK: - 收尾

    func teardown() {
        closeFloating()
        pause()
        savePosition()
        persistCache()
        detachPipeline()
        player.replaceCurrentItem(with: nil)
        currentTime = 0
        duration = 0
    }
}
