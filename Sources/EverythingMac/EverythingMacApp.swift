import SwiftUI
import CoreIndex

@main
struct EverythingMacApp: App {
    @StateObject private var model = AppViewModel()

    var body: some Scene {
        WindowGroup("Everything for Mac") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 780, minHeight: 500)
        }
    }
}
