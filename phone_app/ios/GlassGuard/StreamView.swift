// The Stream tab: pick where the video comes from, preview it, go live on Twitch. Owner: Aryan.
//
// Stream from:
//   Phone          the iPhone's camera, straight to Twitch (no laptop). The round button on the
//                  preview flips between back and front camera, even mid-stream.
//                  Nothing is blurred yet in this mode.
//   Meta glasses   placeholder: needs the Meta Wearables Device Access Toolkit and the glasses.
//   Laptop webcam  the phone is a remote control: the laptop (GlassGuard server) streams its own
//                  webcam to Twitch, blurred first, using the key in the laptop's .env.
// "Test mode" (on by default) sends to Twitch without anyone being able to watch.
// "Save a copy" (off by default) also saves the stream as a video, deleted after 14 days.

import SwiftUI

enum StreamSource: String, CaseIterable, Identifiable {
    case phone = "Phone"
    case glasses = "Meta glasses"
    case laptop = "Laptop webcam"
    var id: String { rawValue }
}

struct StreamView: View {
    @EnvironmentObject var direct: DirectStreamer
    @EnvironmentObject var laptop: LaptopController
    @AppStorage("streamSource") private var source: StreamSource = .phone
    @State private var keyText = ""
    @FocusState private var editing: Bool

    private var busy: Bool { direct.state.isBusy || laptop.state.isBusy }
    private var state: DirectState { source == .laptop ? laptop.state : (source == .glasses ? .idle : direct.state) }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("GlassGuard").font(.title2.bold())
                Spacer()
                Pill(text: state.label, color: state.color)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Stream from").font(.caption).foregroundStyle(.secondary)
                Picker("Stream from", selection: $source) {
                    ForEach(StreamSource.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(busy)   // stop the stream before switching source
            }

            preview
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 14))

            if source != .glasses {
                Text(source == .phone ? "Nothing is blurred when streaming from the phone yet."
                                      : "The laptop blurs faces, plates and text before anything reaches Twitch.")
                    .font(.footnote).foregroundStyle(source == .phone ? .orange : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                settings.disabled(busy)
            }

            Text(source == .laptop ? laptop.detail : (source == .glasses ? "" : direct.detail))
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            startButton
        }
        .padding()
        .background(Color(red: 0.06, green: 0.07, blue: 0.08).ignoresSafeArea())
        .onAppear { switchTo(source); runDeveloperTestIfAsked() }
        .onChange(of: source) { _, new in switchTo(new) }
    }

    // MARK: - Preview

    @ViewBuilder private var preview: some View {
        switch source {
        case .phone:
            ZStack(alignment: .topTrailing) {
                if direct.cameraReady {
                    CameraPreview(session: direct.camera.session)
                } else {
                    Text("Waiting for camera access…").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                // Flip between back and front camera. Works while streaming.
                Button { direct.flipCamera() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(11)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                }
                .padding(10)
                .accessibilityLabel(direct.usingFrontCamera ? "Switch to back camera" : "Switch to front camera")
            }
        case .glasses:
            VStack(spacing: 12) {
                Image(systemName: "eyeglasses").font(.system(size: 54)).foregroundStyle(.secondary)
                Text("Ray-Ban Meta glasses").font(.headline)
                Text("Coming soon. Streaming from the glasses needs the Meta Wearables Device Access Toolkit and a pair "
                     + "of glasses. The phone will relay their video, and it will show up here.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
        case .laptop:
            if let image = laptop.preview {
                Image(uiImage: image).resizable().scaledToFit()
                    .overlay(alignment: .topTrailing) {
                        if let delay = laptop.previewDelayMs {
                            Pill(text: delay < 0 ? "Laptop camera off" : "Blurred · \(delay) ms behind",
                                 color: delay < 0 ? .orange : .green).padding(8)
                        }
                    }
            } else {
                Text(laptop.server == nil
                     ? "Looking for the laptop…\nStart it with: python -m server.app --lan\n(same Wi-Fi or your phone's hotspot)"
                     : "Connected to \(laptop.server!.name).\nPress Start to turn on its camera.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
            }
        }
    }

    // MARK: - Settings

    private var settings: some View {
        VStack(spacing: 8) {
            if source == .phone {
                HStack {
                    // Typed once, saved to the Keychain, then cleared from the screen.
                    SecureField(direct.keySet ? "Twitch stream key saved ✓ (type to replace)" : "Twitch stream key",
                                text: $keyText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($editing)
                    Button("Save") { direct.saveKey(keyText); keyText = ""; editing = false }
                        .disabled(keyText.isEmpty)
                }
                .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
            } else {
                HStack {
                    Text("Laptop").foregroundStyle(.secondary)
                    Spacer()
                    Text(laptop.server?.name ?? "Searching…").lineLimit(1)
                }
                HStack {
                    Text("Stream key").foregroundStyle(.secondary)
                    Spacer()
                    Text(laptop.keyOnLaptop == true ? "set on the laptop ✓"
                         : laptop.keyOnLaptop == false ? "missing in the laptop's .env" : "–")
                        .foregroundStyle(laptop.keyOnLaptop == false ? .orange : .primary)
                }
            }
            Toggle("Test mode (Twitch receives it, nobody can watch)", isOn: $direct.testMode).font(.footnote)
            Toggle(source == .laptop ? "Save a copy on the laptop (blurred + original, deleted after 14 days)"
                                     : "Save a copy on this phone (deleted after 14 days)",
                   isOn: $direct.saveCopy).font(.footnote)
        }
    }

    private var startButton: some View {
        Button {
            editing = false
            // A key typed but not saved yet counts: save it before starting.
            if source == .phone && !busy && !keyText.isEmpty { direct.saveKey(keyText); keyText = "" }
            Task { await toggleStream() }
        } label: {
            Text(source == .glasses ? "Not available yet" : busy ? "Stop" : (direct.testMode ? "Start test stream" : "Go live"))
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(busy ? Color.red.opacity(0.85) : Color(red: 0.31, green: 0.82, blue: 0.77))
                .foregroundStyle(busy ? .white : .black)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .disabled(source == .glasses)
        .opacity(source == .glasses ? 0.4 : 1)
    }

    private func toggleStream() async {
        switch source {
        case .phone: direct.state.isBusy ? await direct.stop() : await direct.start()
        case .laptop:
            laptop.state.isBusy ? await laptop.stop()
                : await laptop.start(testMode: direct.testMode, saveCopy: direct.saveCopy)
        case .glasses: break
        }
    }

    /// Only one source uses its camera at a time.
    private func switchTo(_ source: StreamSource) {
        switch source {
        case .phone: laptop.deactivate(); Task { await direct.attachCamera() }
        case .laptop: direct.detachCamera(); laptop.activate()
        case .glasses: direct.detachCamera(); laptop.deactivate()
        }
    }

    // MARK: - Developer tests (only when launched from Xcode/devicectl with these flags)
    //   -glassguard-direct-selftest <rtmp url> <name>   phone camera -> a test receiver on the Mac
    //   -glassguard-twitch-test [url]                   phone camera -> Twitch, Test mode, saved key
    //   -glassguard-laptop-test                         laptop's moving TEST picture -> Twitch, Test mode
    //   -glassguard-record   -glassguard-flip-after <s>   -glassguard-stop-after <s>

    private func runDeveloperTestIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.count > $0 + 1 ? args[$0 + 1] : nil }
        }
        let record = args.contains("-glassguard-record")
        let flipAfter = value("-glassguard-flip-after").flatMap(Double.init)
        let stopAfter = value("-glassguard-stop-after").flatMap(Double.init)

        var run: (() async -> Void)?
        if let i = args.firstIndex(of: "-glassguard-direct-selftest"), args.count > i + 2 {
            source = .phone
            run = { await direct.attachCamera(); await direct.runSelfTest(url: args[i + 1], name: args[i + 2]) }
        } else if args.contains("-glassguard-twitch-test") {
            source = .phone
            let url = value("-glassguard-twitch-test").flatMap { $0.hasPrefix("rtmp") ? $0 : nil } ?? twitchIngestURL
            run = { await direct.attachCamera(); await direct.runTwitchTest(url: url) }
        } else if args.contains("-glassguard-laptop-test") {
            source = .laptop
            laptop.useTestCamera = true
            run = {
                for _ in 0..<40 where laptop.server?.reachable != true { try? await Task.sleep(nanoseconds: 500_000_000) }
                print("[GlassGuard] laptop test: laptop \(laptop.server?.name ?? "NOT FOUND"), reachable \(laptop.server?.reachable ?? false)")
                await laptop.start(testMode: true, saveCopy: record)
            }
        }
        guard let run else { return }
        direct.saveCopy = record
        switchTo(source)
        Task {
            await run()
            if let flipAfter {
                try? await Task.sleep(nanoseconds: UInt64(flipAfter * 1e9))
                direct.flipCamera()
            }
            if let stopAfter {
                try? await Task.sleep(nanoseconds: UInt64(max(0, stopAfter - (flipAfter ?? 0)) * 1e9))
                await toggleStream()
            }
        }
    }
}
