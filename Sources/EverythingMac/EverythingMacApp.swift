import SwiftUI
import CoreIndex

@main
struct EverythingMacApp: App {
    @StateObject private var model = AppViewModel()
    @StateObject private var appSettings = AppSettings.shared

    var body: some Scene {
        WindowGroup("Everything for Mac") {
            ContentView()
                .environmentObject(model)
                .environmentObject(appSettings)
                .preferredColorScheme(appSettings.colorScheme)
                .frame(minWidth: 780, minHeight: 500)
        }

        // 设置窗口 (⌘, / 工具栏齿轮)
        Settings {
            SettingsRootView(model: model)
        }
    }
}

/// 打开 Settings 场景窗口 (跨版本: Ventura 用 showSettingsWindow:, 更早 showPreferencesWindow:)
@MainActor
func openSettingsWindow() {
    if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
        NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
    }
}
