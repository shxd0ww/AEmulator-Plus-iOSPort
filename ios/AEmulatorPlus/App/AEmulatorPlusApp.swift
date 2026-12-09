// Entry point. The Android app's Application/MainActivity pair: the theme wraps every screen and the
// language chosen in settings is applied to the bundle before the first view is built.
import SwiftUI
import AVFAudio

@main
struct AEmulatorPlusApp: App {
    @StateObject private var prefs = AppPrefs.shared
    @StateObject private var model = LibraryModel()

    init() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(prefs)
                .environmentObject(model)
                .aemuTheme(prefs)
        }
    }
}
