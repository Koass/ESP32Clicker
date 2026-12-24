import SwiftUI

@main
struct ESP32ClickerApp: App {
    @StateObject private var controller = BLEController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
        }
    }
}
