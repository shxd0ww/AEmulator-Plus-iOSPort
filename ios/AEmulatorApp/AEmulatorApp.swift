import SwiftUI

@main
struct AEmulatorApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        TabView {
            LibraryView()
                .tabItem { Label("Library", systemImage: "square.stack.3d.up") }
            ThemeEditorView()
                .tabItem { Label("Theme", systemImage: "paintpalette") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .fullScreenCover(item: $model.activeRom) { rom in
            VmSessionView(rom: rom)
                .environmentObject(model)
        }
    }
}
