import SwiftUI

@main
@MainActor
struct XiaoAiJukeboxApp: App {
    @StateObject private var sources: SourceStore
    @StateObject private var settings: SettingsStore
    @StateObject private var player: PlayerService
    @StateObject private var cast: DLNACastController

    init() {
        let sourceStore = SourceStore()
        let settingsStore = SettingsStore()
        _sources = StateObject(wrappedValue: sourceStore)
        _settings = StateObject(wrappedValue: settingsStore)
        _player = StateObject(wrappedValue: PlayerService(sources: sourceStore, settings: settingsStore))
        _cast = StateObject(wrappedValue: DLNACastController.shared)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(sources)
                .environmentObject(settings)
                .environmentObject(player)
                .environmentObject(cast)
        }
    }
}
