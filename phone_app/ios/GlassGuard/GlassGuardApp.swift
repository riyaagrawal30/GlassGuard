// Where the iPhone app starts. Owner: Streaming and glasses lead (Aryan).
//
// In plain words: two tabs, Stream (go live on Twitch) and Recordings (saved copies to
// download for editing). Streaming stops when the app goes to the background: iOS switches
// the camera off there anyway. A saved copy is finished properly at that point.

import SwiftUI

@main
struct GlassGuardApp: App {
    @StateObject private var direct = DirectStreamer()
    @StateObject private var laptop = LaptopController()
    @StateObject private var recordings = RecordingsStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        RecordingFiles.deleteOld()   // the 14-day clean-up runs every time the app opens
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                StreamView()
                    .tabItem { Label("Stream", systemImage: "dot.radiowaves.left.and.right") }
                RecordingsView()
                    .tabItem { Label("Recordings", systemImage: "film.stack") }
            }
            .environmentObject(direct)
            .environmentObject(laptop)
            .environmentObject(recordings)
            .preferredColorScheme(.dark)
            .onAppear { direct.onRecordingSaved = { recordings.refresh() } }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                Task { await direct.stop() }
                // A laptop stream keeps going on the laptop; the phone is only the remote control.
            }
        }
    }
}
