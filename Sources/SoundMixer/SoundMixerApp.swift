import AppKit
import SwiftUI

@main
struct SoundMixerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Sound Mixer", systemImage: "slider.vertical.3") {
            MixerView(model: appDelegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = MixerModel()

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }
}
