import SwiftUI
import AVKit
import UniformTypeIdentifiers
import AppKit

// 空格键监听：用 AppKit 本地事件监听，比 keyboardShortcut 可靠 ——
// 焦点落在滑块/按钮上时也能收到，主流播放器都是这个行为。
enum KeyBridge {
    static var token: Any?
}

struct PlayerView: View {
    // CLT 工具链没有 SwiftUIMacros 插件，@State/@StateObject 用不了，
    // 这里改用普通属性包装（@ObservedObject）+ 单例模型；在 Xcode 里可换回 @StateObject。
    @ObservedObject private var model = PlayerModel.shared

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    if model.isFloating {
                        // 同一个 AVPlayer 不能同时渲染到两个图层，浮窗期间主窗口让出画面
                        VStack(spacing: 8) {
                            Image(systemName: "rectangle.on.rectangle")
                                .font(.system(size: 30))
                            Text("画面在浮窗里播放")
                                .font(.system(size: 12))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                    } else {
                        VideoSurface(player: model.player)
                            .background(Color.black)
                    }

                    // 点画面 = 播放 / 暂停（盖在视频上、字幕之下）
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { model.togglePlay() }

                    SubtitleBar(text: model.subtitle, waiting: model.waitingForSubtitles)
                        .padding(.horizontal, 28)
                        .padding(.bottom, 22)
                        .allowsHitTesting(false)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                TransportBar(model: model, openPanel: { model.showImporter = true })
            }

            if model.showLibrary {
                Divider()
                LibraryPanel(model: model)
                    .transition(.move(edge: .trailing))
            }
        }
        .frame(minWidth: 980, minHeight: 580)
        .background(Color(NSColor.windowBackgroundColor))
        .fileImporter(
            isPresented: $model.showImporter,
            allowedContentTypes: [.movie, .audio, .mpeg4Movie, .quickTimeMovie, .mp3, .mpeg2Video],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                urls.forEach { _ = $0.startAccessingSecurityScopedResource() }
                model.openFiles(urls)
            }
        }
        .onAppear {
            if KeyBridge.token == nil {
                KeyBridge.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    if event.keyCode == 49,                             // 空格 = 播放/暂停
                       !event.modifierFlags.contains(.command),
                       !event.modifierFlags.contains(.option) {
                        PlayerModel.shared.togglePlay()
                        return nil
                    }
                    // 方向键的 modifierFlags 会带 .function / .numericPad，先摘掉再判断
                    let plain = event.modifierFlags
                        .intersection(.deviceIndependentFlagsMask)
                        .subtracting([.function, .numericPad])
                    if plain.isEmpty {
                        if event.keyCode == 123 {                                // ← 后退 10 秒
                            PlayerModel.shared.logScanEvent("按键 ← 后退 10s")
                            PlayerModel.shared.skip(by: -10)
                            return nil
                        }
                        if event.keyCode == 124 {                                // → 前进 10 秒
                            PlayerModel.shared.logScanEvent("按键 → 前进 10s")
                            PlayerModel.shared.skip(by: 10)
                            return nil
                        }
                    }
                    if event.modifierFlags.contains(.command), (event.charactersIgnoringModifiers ?? "") == "c" {
                        PlayerModel.shared.copyCurrentSubtitle()        // ⌘C = 复制当前字幕
                        return nil
                    }
                    return event
                }
            }
        }
        .onDisappear { model.teardown() }
    }
}

// MARK: - 视频画面（AVPlayerView，关掉系统自带控件）

struct VideoSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player { nsView.player = player }
    }
}

// MARK: - 字幕层

struct SubtitleBar: View {
    let text: String
    let waiting: Bool
    var fontSize: Double = 27

    private var shown: String {
        if !text.isEmpty { return text }
        return waiting ? "字幕准备中…" : ""
    }

    var body: some View {
        Text(shown)
            .font(.system(size: fontSize, weight: .semibold, design: .rounded))
            .foregroundStyle(text.isEmpty ? Color.white.opacity(0.75) : .white)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .lineSpacing(4)
            .shadow(color: .black.opacity(0.85), radius: 3, x: 0, y: 1)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.62))
            )
            .opacity(shown.isEmpty ? 0 : 1)
            .animation(.easeInOut(duration: 0.12), value: shown.isEmpty)
            .allowsHitTesting(false)
    }
}

// MARK: - 控制条

struct TransportBar: View {
    @ObservedObject var model: PlayerModel
    let openPanel: () -> Void

    /// 倍速档位：0.5×–3×，每 0.25× 一档
    private static let rateSteps: [Float] = stride(from: 0.5, through: 3.0, by: 0.25).map { Float($0) }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button(action: openPanel) {
                    Image(systemName: "folder")
                }
                .help("打开文件（⌘O），可一次多选加入播放列表")

                Button {
                    model.playPrevious()
                } label: {
                    Image(systemName: "backward.end.fill")
                }
                .disabled(!model.hasPrevious)
                .help("上一个（播放列表）")

                Button {
                    model.togglePlay()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 22)
                }
                .help("播放 / 暂停（空格键或点画面）")

                Button {
                    model.playNext()
                } label: {
                    Image(systemName: "forward.end.fill")
                }
                .disabled(!model.hasNext)
                .help("下一个（播放列表）")

                Text(timecode(model.currentTime))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(width: 62, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { model.isScrubbing ? model.scrubTime : model.currentTime },
                        set: { value in
                            if !model.isScrubbing { model.beginScrub() }
                            model.updateScrub(value)
                        }
                    ),
                    in: 0...max(model.duration, 0.1),
                    onEditingChanged: { editing in
                        if editing { model.beginScrub() } else { model.commitScrub() }
                    }
                )

                Text(timecode(model.duration))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(width: 62, alignment: .trailing)

                Picker("", selection: Binding(
                    get: { model.rate },
                    set: { model.setRate($0) }
                )) {
                    ForEach(Self.rateSteps, id: \.self) { value in
                        Text(String(format: "%g×", value)).tag(value)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 78)
                .help("倍速：0.5×–3×，每 0.25× 一档；2× 以上识别会明显掉字")

                Toggle(isOn: Binding(
                    get: { model.subtitlesEnabled },
                    set: { model.setSubtitlesEnabled($0) }
                )) {
                    Image(systemName: "captions.bubble")
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(model.subtitlesEnabled ? "实时字幕：开（关掉后完全不转写，更省电）" : "实时字幕：关（打开后重新转写当前文件）")

                Picker("", selection: Binding(
                    get: { model.plan == .realtime ? .scanAndPlay : model.plan },
                    set: { model.setPlan($0) }
                )) {
                    ForEach(CaptionPlan.userFacing) { plan in
                        Text(plan.title).tag(plan)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .font(.system(size: 11))
                .frame(width: 150)
                .disabled(!model.subtitlesEnabled)
                .help("字幕策略：\n边播边转 —— 先快速扫音轨，字幕领先 20 秒就起播（最多等 5 秒），扫描在后台继续\n转完再播 —— 整片转写完才起播，字幕最全，片越大等越久\n（预扫描起不来时会自动退回实时转写）")

                Menu {
                    Button("复制当前字幕（⌘C）") { model.copyCurrentSubtitle() }
                    Divider()
                    Button("复制全部字幕（纯文本）") { model.copyAllSubtitles(asSRT: false) }
                    Button("复制全部字幕（SRT）") { model.copyAllSubtitles(asSRT: true) }
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 26)
                .disabled(model.cueCount == 0 && model.subtitle.isEmpty)
                .help("复制字幕文本")

                Button {
                    model.exportSRT()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .disabled(model.cueCount == 0)
                .help("导出 SRT 到视频同目录")

                Button {
                    model.clearCache()
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(model.cueCount == 0)
                .help("清除这个视频的字幕缓存（下次会重新转写）")

                Button {
                    model.toggleFloating()
                } label: {
                    Image(systemName: model.isFloating ? "pip.exit" : "pip.enter")
                }
                .help(model.isFloating ? "关闭浮窗，回到主窗口" : "浮窗播放（窗口置顶）")

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { model.showLibrary.toggle() }
                } label: {
                    Image(systemName: model.showLibrary ? "sidebar.right" : "list.bullet")
                }
                .help("播放列表 / 播放历史")
            }

            HStack(spacing: 8) {
                Text(model.displayName.isEmpty ? "未打开文件" : model.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(model.displayName.isEmpty ? .tertiary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)

                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)

                if model.busy || model.scanning {
                    ProgressView().controlSize(.small)
                }

                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                if model.cacheHit {
                    Label("缓存", systemImage: "bolt.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                if model.scanning {
                    Text("\(Int(model.scanProgress * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Text("\(model.cueCount) 条")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// 状态行：扫描中显示「进度 / 总长 / 速度 / 剩余」，其余时候用模型的状态文案
    private var statusText: String {
        if model.scanning {
            let cov = timecode(model.coveredSeconds)
            let dur = timecode(model.duration)
            var extra = ""
            if model.scanSpeed > 0.5 {
                extra = String(format: " · %.1f×", model.scanSpeed)
                let remain = (model.duration - model.coveredSeconds) / model.scanSpeed
                if remain.isFinite, remain > 0 {
                    extra += " · 约剩 \(timecode(remain))"
                }
            }
            return "转写字幕中 \(cov) / \(dur)\(extra)"
        }
        return model.status
    }

    private func timecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - 浮窗播放

struct FloatingPlayerView: View {
    @ObservedObject private var model = PlayerModel.shared

    var body: some View {
        ZStack(alignment: .bottom) {
            VideoSurface(player: model.player)
                .background(Color.black)

            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { model.togglePlay() }

            // 鼠标停在浮窗上才露出的时间轴
            if model.floatingHover {
                FloatingTimeline(model: model)
                    .padding(.horizontal, 10)
                    .padding(.bottom, model.subtitle.isEmpty ? 10 : 46)
                    .transition(.opacity)
                    .allowsHitTesting(true)
            }

            SubtitleBar(text: model.subtitle, waiting: model.waitingForSubtitles, fontSize: 17)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
                .allowsHitTesting(false)

            VStack {
                // 无边框窗口的自定义拖动条
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(model.displayName)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        model.togglePlay()
                    } label: {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                    Button {
                        model.toggleFloating()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    ZStack {
                        Rectangle().fill(.ultraThinMaterial)
                        WindowDragArea()
                    }
                )
                Spacer()
            }
        }
        .background(Color.black)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) { model.floatingHover = hovering }
        }
    }
}

/// 浮窗里的时间轴：当前时间 / 进度（可拖）/ 总时长
struct FloatingTimeline: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        HStack(spacing: 8) {
            Text(fmt(model.isScrubbing ? model.scrubTime : model.currentTime))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: 54, alignment: .leading)

            Slider(
                value: Binding(
                    get: { model.isScrubbing ? model.scrubTime : model.currentTime },
                    set: { value in
                        if !model.isScrubbing { model.beginScrub() }
                        model.updateScrub(value)
                    }
                ),
                in: 0...max(model.duration, 0.1),
                onEditingChanged: { editing in
                    if editing { model.beginScrub() } else { model.commitScrub() }
                }
            )
            .controlSize(.mini)
            .frame(minWidth: 60)

            Text(fmt(model.duration))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: 54, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(.black.opacity(0.55))
        )
    }

    private func fmt(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
            : String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// 无边框窗口的拖拽区：交给 AppKit 的 performDrag，
/// 拖动时窗口跟着鼠标走、不会像自己算 offset 那样抖动
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

// MARK: - 播放列表 / 播放历史面板

struct LibraryPanel: View {
    @ObservedObject var model: PlayerModel

    private var entries: [MediaEntry] {
        model.libraryTab == .playlist ? model.playlist : model.history
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $model.libraryTab) {
                    ForEach(LibraryTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button {
                    model.showImporter = true
                } label: {
                    Image(systemName: "plus")
                }
                .help("往播放列表里加文件")

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { model.showLibrary = false }
                } label: {
                    Image(systemName: "chevron.right")
                }
                .help("收起面板")
            }
            .padding(10)

            Divider()

            if entries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: model.libraryTab == .playlist ? "list.bullet.rectangle" : "clock")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text(model.libraryTab == .playlist
                         ? "播放列表是空的\n用 ⌘O 添加文件，可多选"
                         : "还没有播放记录")
                        .font(.system(size: 11))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(entries) { entry in
                            LibraryRow(
                                entry: entry,
                                isCurrent: model.displayName == entry.name,
                                tab: model.libraryTab,
                                onPlay: { model.playEntry(entry) },
                                onRemove: {
                                    if model.libraryTab == .playlist {
                                        model.removeFromPlaylist(entry)
                                    } else {
                                        model.removeFromHistory(entry)
                                    }
                                }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }

                if model.libraryTab == .history, !entries.isEmpty {
                    Divider()
                    Button("清空播放历史") { model.clearHistory() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 7)
                }
            }
        }
        .frame(width: 300)
        .background(Color(NSColor.underPageBackgroundColor))
    }
}

struct LibraryRow: View {
    let entry: MediaEntry
    let isCurrent: Bool
    let tab: LibraryTab
    let onPlay: () -> Void
    let onRemove: () -> Void

    private var subtitle: String {
        var parts: [String] = []
        if entry.duration > 0 { parts.append(fmt(entry.duration)) }
        if entry.resumablePosition > 0 { parts.append("看到 \(fmt(entry.resumablePosition))") }
        if tab == .history, let played = entry.lastPlayedAt { parts.append(relative(played)) }
        if !entry.exists { parts.append("文件已移动") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isCurrent ? "speaker.wave.2.fill" : "play.circle")
                .font(.system(size: 12))
                .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(entry.exists ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help(tab == .playlist ? "从播放列表移除" : "从历史里删掉")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isCurrent ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: onPlay)
        .contextMenu {
            Button("播放", action: onPlay).disabled(!entry.exists)
            Button(tab == .playlist ? "从播放列表移除" : "从历史里删掉", action: onRemove)
        }
    }

    private func fmt(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
            : String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh-Hans_Hans")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
