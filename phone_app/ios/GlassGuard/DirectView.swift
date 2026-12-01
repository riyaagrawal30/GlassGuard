// The mode switch at the top of the app, and the "Direct" screen. Owner: Aryan.
//
// Through laptop: the phone sends frames to the GlassGuard server on the Mac, which blurs
//                 them and streams. (ContentView, unchanged.)
// Direct:         the phone streams its camera straight to Twitch or Kick. No laptop.
//                 NOTHING IS BLURRED in this mode yet: the detectors still run on the laptop.
//                 It exists to prove the phone can stream on its own; the blurring moves
//                 onto the phone later. Test mode is on by default so nothing goes public.

import SwiftUI

enum SendMode: String, CaseIterable, Identifiable {
    case laptop = "Through laptop"
    case direct = "Direct to Twitch/Kick"
    var id: String { rawValue }
}

struct RootView: View {
    @EnvironmentObject var model: RelayModel
    @EnvironmentObject var direct: DirectStreamer
    @AppStorage("sendMode") private var mode: SendMode = .laptop

    var body: some View {
        VStack(spacing: 0) {
            Picker("Mode", selection: $mode) {
                ForEach(SendMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.top, 8)
            if mode == .laptop { ContentView() } else { DirectView() }
        }
        .background(Color(red: 0.06, green: 0.07, blue: 0.08).ignoresSafeArea())
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-glassguard-direct-selftest"), args.count > i + 2 {
                mode = .direct
                handOverCamera(to: .direct)
                Task { await direct.attachCamera(); await direct.runSelfTest(url: args[i + 1], name: args[i + 2]) }
            } else if let i = args.firstIndex(of: "-glassguard-twitch-test") {
                // Developer check: Twitch TEST stream (nobody can watch) with the key saved on the phone.
                // An address may follow, e.g. rtmps://live.twitch.tv:443/app
                let url = args.count > i + 1 ? args[i + 1] : StreamPlatform.twitch.defaultURL
                mode = .direct
                handOverCamera(to: .direct)
                Task { await direct.attachCamera(); await direct.runTwitchTest(url: url) }
            } else {
                handOverCamera(to: mode)
            }
        }
        .onChange(of: mode) { _, newMode in handOverCamera(to: newMode) }
    }

    /// Only one part of the app can use the camera at a time.
    private func handOverCamera(to mode: SendMode) {
        if mode == .direct {
            if model.sending { model.stop() }
            model.camera.pause()
            Task { await direct.attachCamera() }
        } else {
            Task {
                await direct.stop()
                direct.detachCamera()
                model.camera.resume()
            }
        }
    }
}

struct DirectView: View {
    @EnvironmentObject var direct: DirectStreamer
    @State private var keyText = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Direct").font(.title2.bold())
                Spacer()
                Pill(text: direct.state.label, color: direct.state.color)
            }
            Text("Nothing is blurred in Direct mode yet. The face, plate and text detectors still run on the laptop.")
                .font(.footnote).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)

            DirectPreview(streamer: direct)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 14))

            settings.disabled(direct.state.isBusy)

            Text(direct.detail).font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                editing = false
                // A key typed but not saved yet counts: save it before starting.
                if !direct.state.isBusy && !keyText.isEmpty { direct.saveKey(keyText); keyText = "" }
                Task { direct.state.isBusy ? await direct.stop() : await direct.start() }
            } label: {
                Text(direct.state.isBusy ? "Stop" : (direct.testMode ? "Start test stream" : "Go live"))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(direct.state.isBusy ? Color.red.opacity(0.85) : Color(red: 0.31, green: 0.82, blue: 0.77))
                    .foregroundStyle(direct.state.isBusy ? .white : .black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding()
    }

    private var settings: some View {
        VStack(spacing: 8) {
            Picker("Platform", selection: $direct.platform) {
                ForEach(StreamPlatform.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            TextField(direct.platform.urlHint, text: $direct.serverURL)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($editing)
                .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))

            HStack {
                // The key is typed here once, saved to the Keychain, then cleared from the screen.
                SecureField(direct.keySet ? "Stream key saved ✓ (type to replace)" : "Stream key", text: $keyText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($editing)
                Button("Save") { direct.saveKey(keyText); keyText = ""; editing = false }
                    .disabled(keyText.isEmpty)
            }
            .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))

            Toggle(isOn: $direct.testMode) {
                Text(direct.platform == .twitch ? "Test mode (Twitch receives it, nobody can watch)"
                                                : "Test mode (Kick has none: use a test channel)")
                    .font(.footnote)
            }
            .disabled(direct.platform != .twitch)
        }
    }
}
