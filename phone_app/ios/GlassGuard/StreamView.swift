// The Stream tab: pick the source, set what to hide and who not to blur, go live on Twitch.
// Owner: Aryan.
//
// Stream from:
//   Phone          the iPhone's camera, straight to Twitch (no laptop). The round button on the
//                  preview flips between back and front camera, even mid-stream.
//                  Nothing is blurred yet in this mode.
//   Meta glasses   placeholder: needs the Meta Wearables Device Access Toolkit and the glasses.
//   Laptop webcam  the phone is a remote control: the laptop (GlassGuard server) streams its own
//                  webcam to Twitch, blurred first, using the key in the laptop's .env.
// Hide:     People / License plates / Text & screens / Location (sent to the laptop's pipeline).
// Guests:   faces scanned before going live are not blurred (kept in memory only).
// Twitch:   Live (default; asks to confirm) or Private test (Twitch receives it, nobody can watch).
// The ⚙︎ sheet holds the Twitch stream key and "Save a copy".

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
    @EnvironmentObject var hide: HideSettings
    @EnvironmentObject var guests: GuestsStore
    @AppStorage("streamSource") private var source: StreamSource = .phone
    @State private var showSettings = false
    /// Scanning a guest: the preview shows the phone camera with a face guide, and the scan
    /// controls replace the usual ones. (One camera view only: see GuestScanPanel.)
    @State private var scanning = false
    @State private var confirmLive = false

    private var busy: Bool { direct.state.isBusy || laptop.state.isBusy }
    private var state: DirectState { source == .laptop ? laptop.state : (source == .glasses ? .idle : direct.state) }

    var body: some View {
        VStack(spacing: 10) {
            header
            Picker("Stream from", selection: $source) {
                ForEach(StreamSource.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(busy || scanning)   // stop the stream before switching source

            preview
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 14))

            if scanning {
                GuestScanPanel { endScan() }
            } else {
                if source != .glasses {
                    HideChips { if source == .laptop { Task { await laptop.applyHide(hide.laptopCategories) } } }
                    GuestsRow(canScan: !busy) { beginScan() }
                    Picker("Twitch", selection: $direct.testMode) {
                        Text("Live on Twitch").tag(false)
                        Text("Private test").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(busy)
                }

                let detail = source == .laptop ? laptop.detail : (source == .glasses ? "" : direct.detail)
                if !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).lineLimit(3)
                }

                startButton
            }
        }
        .padding(.horizontal).padding(.top, 6).padding(.bottom, 8)
        .background(Color(red: 0.06, green: 0.07, blue: 0.08).ignoresSafeArea())
        .onAppear { switchTo(source); runDeveloperTestIfAsked() }
        .onChange(of: source) { _, new in switchTo(new) }
        .sheet(isPresented: $showSettings) { StreamSettingsSheet(source: source) }
        .alert("Go live on Twitch?", isPresented: $confirmLive) {
            Button("Go live") { Task { await startStream() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(source == .phone
                 ? "Anyone can watch your channel. Nothing is blurred when streaming from the phone yet."
                 : "Anyone can watch your channel. The laptop blurs what you chose to hide.")
        }
    }

    // MARK: - Header and preview

    private var header: some View {
        HStack {
            Text("GlassGuard").font(.title2.bold())
            Spacer()
            if state == .live && !direct.testMode {
                Pill(text: "● LIVE", color: .red)
            } else {
                Pill(text: state == .live ? "Private test" : state.label, color: state.color)
            }
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill").font(.title3).foregroundStyle(.secondary)
            }
            .accessibilityLabel("Stream settings")
        }
    }

    @ViewBuilder private var preview: some View {
        if source == .phone || scanning {
            phonePreview
        } else if source == .glasses {
            glassesPreview
        } else {
            laptopPreview
        }
    }

    private var phonePreview: some View {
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
            .overlay {
                if scanning {   // face guide
                    Circle().strokeBorder(Color.white.opacity(0.75), style: StrokeStyle(lineWidth: 3, dash: [10]))
                        .padding(50).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text(scanning ? "Scanning a guest" : "Not blurred in Phone mode yet").font(.caption2.weight(.semibold))
                    .foregroundStyle(scanning ? .white : .orange)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.black.opacity(0.6))).padding(8)
            }
    }

    private var glassesPreview: some View {
            VStack(spacing: 12) {
                Image(systemName: "eyeglasses").font(.system(size: 54)).foregroundStyle(.secondary)
                Text("Ray-Ban Meta glasses").font(.headline)
                Text("Coming soon. Streaming from the glasses needs the Meta Wearables Device Access Toolkit and a pair "
                     + "of glasses. The phone will relay their video, and it will show up here.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
    }

    @ViewBuilder private var laptopPreview: some View {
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
                     : "Connected to \(laptop.server!.name).\nPress the button below to turn on its camera.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
            }
    }

    // MARK: - Guest scan

    private func beginScan() {
        scanning = true
        Task { await direct.attachCamera() }   // the phone camera, also when streaming from the laptop
        print("[GlassGuard] guests: scan started")
    }

    private func endScan() {
        scanning = false
        switchTo(source)   // e.g. turn the phone camera off again for Laptop webcam / Meta glasses
        print("[GlassGuard] guests: scan closed")
    }

    // MARK: - Start / stop

    private var startButton: some View {
        Button {
            if busy {
                Task { await stopStream() }
            } else if source == .phone && !direct.keySet {
                showSettings = true   // no key yet: ask for it first
            } else if !direct.testMode {
                confirmLive = true    // going public: confirm first
            } else {
                Task { await startStream() }
            }
        } label: {
            Text(source == .glasses ? "Not available yet"
                 : busy ? (direct.testMode ? "Stop test" : "End stream")
                 : (direct.testMode ? "Start private test" : "Go live on Twitch"))
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(busy ? Color.red.opacity(0.85)
                            : direct.testMode ? Color(red: 0.31, green: 0.82, blue: 0.77) : Color(red: 0.57, green: 0.27, blue: 1.0))
                .foregroundStyle(busy || !direct.testMode ? .white : .black)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .disabled(source == .glasses)
        .opacity(source == .glasses ? 0.4 : 1)
    }

    private func startStream() async {
        print("[GlassGuard] stream: starting \(direct.testMode ? "PRIVATE TEST" : "LIVE") from \(source.rawValue), "
              + "hide \(hide.hidden.map(\.rawValue).sorted()), \(guests.guests.count) guest(s)")
        switch source {
        case .phone: await direct.start()
        case .laptop: await laptop.start(testMode: direct.testMode, saveCopy: direct.saveCopy, hide: hide.laptopCategories)
        case .glasses: break
        }
    }

    private func stopStream() async {
        let wasLive = !direct.testMode
        switch source {
        case .phone: await direct.stop()
        case .laptop: await laptop.stop()
        case .glasses: break
        }
        if wasLive { guests.clear() }   // guest faces are only kept for one live stream
    }

    private func toggleStream() async { busy ? await stopStream() : await startStream() }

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
    //   -glassguard-twitch-test [url]                   phone camera -> Twitch, PRIVATE test, saved key
    //   -glassguard-laptop-test                         laptop's moving TEST picture -> Twitch, private test
    //   -glassguard-record   -glassguard-flip-after <s>   -glassguard-stop-after <s>

    private func runDeveloperTestIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.count > $0 + 1 ? args[$0 + 1] : nil }
        }
        let record = args.contains("-glassguard-record")
        let flipAfter = value("-glassguard-flip-after").flatMap(Double.init)
        let stopAfter = value("-glassguard-stop-after").flatMap(Double.init)

        if args.contains("-glassguard-scan-check") {
            // Open the guest scan screen, close it, then report the main preview's camera connection.
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                CameraPreview.report("before scan")
                beginScan()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                CameraPreview.report("scanning")
                endScan()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                CameraPreview.report("after scan closed")
            }
            return
        }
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
                direct.testMode = true   // developer tests never go public
                for _ in 0..<40 where laptop.server?.reachable != true { try? await Task.sleep(nanoseconds: 500_000_000) }
                print("[GlassGuard] laptop test: laptop \(laptop.server?.name ?? "NOT FOUND"), reachable \(laptop.server?.reachable ?? false)")
                await laptop.start(testMode: true, saveCopy: record, hide: hide.laptopCategories)
            }
        }
        guard let run else { return }
        direct.developerRun = true   // don't save the test's settings over the user's own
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

/// ⚙︎ sheet: Twitch stream key and "Save a copy".
struct StreamSettingsSheet: View {
    @EnvironmentObject var direct: DirectStreamer
    @EnvironmentObject var laptop: LaptopController
    @Environment(\.dismiss) private var dismiss
    let source: StreamSource
    @State private var keyText = ""

    var body: some View {
        NavigationStack {
            Form {
                if source == .laptop {
                    Section {
                        LabeledContent("Laptop", value: laptop.server?.name ?? "Searching…")
                        LabeledContent("Twitch key", value: laptop.keyOnLaptop == true ? "set in the laptop's .env ✓"
                                       : laptop.keyOnLaptop == false ? "missing in the laptop's .env" : "–")
                    } header: { Text("Laptop webcam") } footer: {
                        Text("The laptop streams with the key in its own .env, so the key never travels from the phone.")
                    }
                } else {
                    Section {
                        // Typed once, saved to the Keychain, then cleared from the screen.
                        SecureField(direct.keySet ? "Saved ✓ (type to replace)" : "Paste your Twitch stream key", text: $keyText)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Save key") { direct.saveKey(keyText); keyText = "" }.disabled(keyText.isEmpty)
                    } header: { Text("Twitch stream key") } footer: {
                        Text("Find it at dashboard.twitch.tv → Settings → Stream. It's kept in this iPhone's Keychain, never "
                             + "shown or logged, and only sent to Twitch. Anyone with it can stream as you.")
                    }
                }
                Section {
                    Toggle("Save a copy", isOn: $direct.saveCopy)
                } footer: {
                    Text(source == .laptop
                         ? "Saves blurred + original videos on the laptop. Download them from its dashboard. Deleted after 14 days."
                         : "Saves the stream on this phone (Recordings tab), for editing. Deleted after 14 days.")
                }
            }
            .navigationTitle("Stream settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") {
                if !keyText.isEmpty { direct.saveKey(keyText) }
                dismiss()
            } } }
        }
        .preferredColorScheme(.dark)
    }
}
