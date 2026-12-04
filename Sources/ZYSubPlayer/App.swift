import SwiftUI

@main
struct ZYSubPlayerApp: App {
    // 用 AppDelegate 顶掉「点 Dock 图标就把主窗口弹回来」这个系统默认行为：
    // 浮窗期间主窗口是 orderOut 隐藏的，App 重新激活时系统仍会想把它放回来。
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("ZYSubPlayer") {
            PlayerView()
                .onAppear { PlayerModel.shared.captureMainWindow() }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
