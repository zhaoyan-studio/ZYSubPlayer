import AppKit

/// 浮窗期间，主窗口必须是「真的不存在」而不是「被藏起来」：
/// macOS 在 App 重新激活时会按默认规则把隐藏窗口放回来（点 Dock 图标、⌘Tab、Mission Control 都算），
/// 所以这里把那条默认规则挡掉。
final class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated {
            let model = PlayerModel.shared

            // 浮窗播放中：主窗口坚决不弹出来，激活焦点留给浮窗
            if model.isFloating {
                model.enforceFloatingOnly()
                return false
            }

            // 正常状态但窗口被关掉了（⌘W）：把主窗口拿回来
            if !flag {
                model.restoreMainWindow()
                return false
            }
            return true
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 从 Finder / `open -a` 传进来的视频文件，直接开播
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.isFileURL }) else { return }
        MainActor.assumeIsolated {
            PlayerModel.shared.open(url)
        }
    }
}
