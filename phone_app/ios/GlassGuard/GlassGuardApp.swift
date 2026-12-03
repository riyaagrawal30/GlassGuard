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
    @StateObject private var hide = HideSettings()
    @StateObject private var guests = GuestsStore()   // guest faces: memory only, gone when the app closes
    @State private var selectedTab: Screen = .stream
    @Environment(\.scenePhase) private var scenePhase

    init() {
        RecordingFiles.deleteOld()   // the 14-day clean-up runs every time the app opens
        DataSessions.deleteOld()
    }

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 0) {
                TabView(selection: $selectedTab) {
                    StreamView()
                        .toolbar(.hidden, for: .tabBar)
                        .tag(Screen.stream)
                    RecordingsView()
                        .toolbar(.hidden, for: .tabBar)
                        .tag(Screen.recordings)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(-1)

                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 0) {
                        tabButton(.stream, title: "Stream", icon: "dot.radiowaves.left.and.right")
                        tabButton(.recordings, title: "Recordings", icon: "film.stack")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .background(GlassGuardPalette.background.ignoresSafeArea())
            .tint(GlassGuardPalette.purple)
            .environmentObject(direct)
            .environmentObject(laptop)
            .environmentObject(recordings)
            .environmentObject(hide)
            .environmentObject(guests)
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

    private enum Screen: Hashable {
        case stream, recordings
    }

    private func tabButton(_ screen: Screen, title: String, icon: String) -> some View {
        let selected = selectedTab == screen
        return Button {
            selectedTab = screen
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.headline)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
            .foregroundStyle(selected ? GlassGuardPalette.purple : Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
