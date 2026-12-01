// Where the iPhone app starts. Owner: Streaming and glasses lead (Aryan).
//
// In plain words: create the app's "brain" (RelayModel) once, show the screen, and stop
// sending when the app goes to the background (iOS switches the camera off there anyway;
// the server then shows viewers a blurred hold frame, so nothing raw can leak).

import SwiftUI

@main
struct GlassGuardApp: App {
    @StateObject private var model = RelayModel()
    @StateObject private var direct = DirectStreamer()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()   // mode switch: Through laptop (ContentView) or Direct (DirectView)
                .environmentObject(model)
                .environmentObject(model.finder)
                .environmentObject(direct)
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                if model.sending { model.stop() }
                Task { await direct.stop() }   // iOS stops the camera in the background anyway
            }
        }
    }
}
