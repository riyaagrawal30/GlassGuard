// The Stream tab: pick the source, set what to hide and who not to blur, go live on Twitch.
// Owner: Aryan.
//
// Stream from:
//   Phone          the iPhone's camera, straight to Twitch (no laptop). The round button on the
//                  preview flips between back and front camera, even mid-stream.
//                  Faces and text are blurred on the phone (PhoneBlur.swift).
//   Meta glasses   placeholder: needs the Meta Wearables Device Access Toolkit and the glasses.
//   Laptop webcam  the phone is a remote control: the laptop (GlassGuard server) streams its own
//                  webcam to Twitch, blurred first, using the key in the laptop's .env.
// Hide:     People / License plates / Text & screens / Location (sent to the laptop's pipeline).
// Guests:   faces scanned before going live are recognized and not blurred (GuestRecognition.swift;
//           kept in memory only). Everyone else stays blurred.
// Twitch:   Live (default; asks to confirm) or Private test (Twitch receives it, nobody can watch).
// The ⚙︎ sheet holds the Twitch stream key, "Sound" and "Save a copy".

import SwiftUI

enum GlassGuardPalette {
    static let background = Color(red: 16/255, green: 17/255, blue: 22/255)
    static let surface = Color(red: 32/255, green: 33/255, blue: 41/255)
    static let purple = Color(red: 124/255, green: 58/255, blue: 237/255)
    static let protected = Color(red: 74/255, green: 222/255, blue: 128/255)
    static let text = Color(red: 244/255, green: 244/255, blue: 245/255)
}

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
    @State private var showVideoImport = false
    /// Scanning a guest: the preview shows the phone camera with a face guide, and the scan
    /// controls replace the usual ones. (One camera view only: see GuestScanPanel.)
    @State private var scanning = false
    /// True from the tap on the flip button until the other camera's picture is up.
    @State private var flipping = false
    @State private var confirmLive = false
    @State private var askSessionLog = false   // Record only: session log before recording

    private var busy: Bool { direct.state.isBusy || laptop.state.isBusy }
    /// Guests can be scanned before going live, and mid-stream on the Phone source (the stream
    /// keeps going; the new guest stays blurred until they're added). Not during Record only
    /// (nothing is blurred there) or a laptop stream (the laptop doesn't recognize guests yet).
    private var canScanGuest: Bool {
        !busy || (source == .phone && direct.state.isBusy && direct.mode != .recordOnly)
    }
    private var state: DirectState { source == .laptop ? laptop.state : (source == .glasses ? .idle : direct.state) }

    private var statusDetail: String {
        if case let .failed(message) = state { return message }
        return source == .laptop ? laptop.detail : (source == .glasses ? "" : direct.detail)
    }

    var body: some View {
        VStack(spacing: 8) {
            header
            HStack {
                protectionStatus
                Spacer()
                Text(busy ? (direct.testMode ? "Private test" : state.label) : "Preview mode")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Menu {
                Picker("Camera source", selection: $source) {
                    ForEach(StreamSource.allCases) { option in
                        Text(option == .phone ? "iPhone camera" : option.rawValue).tag(option)
                    }
                }
                Divider()
                Button { showVideoImport = true } label: {
                    Label("Import video", systemImage: "film")
                }
            } label: {
                HStack {
                    Label(source == .phone ? "iPhone camera" : source.rawValue,
                          systemImage: source == .phone ? "iphone" : source == .glasses ? "eyeglasses" : "laptopcomputer")
                    Spacer()
                    Image(systemName: "chevron.down").font(.caption)
                }
                .font(.subheadline)
                .foregroundStyle(GlassGuardPalette.text)
                .padding(12)
                .background(GlassGuardPalette.surface, in: RoundedRectangle(cornerRadius: 9))
            }
            .accessibilityLabel("Camera source: " + (source == .phone ? "iPhone camera" : source.rawValue))
            .disabled(busy || scanning)

            Color.black
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay { preview }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .layoutPriority(-1)

            if scanning {
                if busy { liveDuringScan }
                GuestScanPanel(live: busy) { endScan() }
            } else {
                if source != .glasses {
                    HideChips {
                        direct.setHide(hide.hidden)
                        if source == .laptop { Task { await laptop.applyHide(hide.laptopCategories) } }
                    }
                    GuestsRow(canScan: canScanGuest, phoneSource: source == .phone) { beginScan() }
                    Divider()
                }

                let detail = statusDetail
                if !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).lineLimit(3)
                }

                streamActions
            }
        }
        .padding(.horizontal).padding(.top, 6).padding(.bottom, 8)
        .background(GlassGuardPalette.background.ignoresSafeArea())
        .onAppear { switchTo(source); runDeveloperTestIfAsked() }
        .onChange(of: source) { _, new in switchTo(new) }
        .onChange(of: direct.usingFrontCamera) { _, _ in
            // The other camera is on; its first picture follows within about 0.2 s.
            Task {
                try? await Task.sleep(nanoseconds: 200_000_000)
                withAnimation(.easeOut(duration: 0.25)) { flipping = false }
            }
        }
        .sheet(isPresented: $showVideoImport) { VideoImportSheet() }
        .sheet(isPresented: $showSettings) { StreamSettingsSheet(source: source) }
        .sheet(isPresented: $askSessionLog) {
            SessionLogSheet { place, wearer, people, notes in
                Task { await direct.startRecordOnly(place: place, wearer: wearer, people: people, notes: notes) }
            }
        }
        .onAppear { direct.setHide(hide.hidden) }
        // The new list as it arrives (`guests.guests` itself still holds the old one at this moment).
        .onReceive(guests.$guests) { list in direct.setGuests(list.map { GuestPrint(number: $0.number, prints: $0.prints) }) }
        .alert("Go live on Twitch?", isPresented: $confirmLive) {
            Button("Go live") { Task { await startStream() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(source == .phone
                 ? "Anyone can watch your channel. The phone blurs faces (except recognized guests) and the text of license plates, street signs and building names."
                 : "Anyone can watch your channel. The laptop blurs what you chose to hide.")
        }
    }

    // MARK: - Header and preview

    private var header: some View {
        HStack {
            Image("GlassGuardMark")
                .resizable().scaledToFit()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            Text("GlassGuard").font(.title2.bold())
                .foregroundStyle(GlassGuardPalette.text)
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill").font(.title3).foregroundStyle(.secondary)
            }
            .accessibilityLabel("Stream settings")
        }
    }

    private var protectionStatus: some View {
        let label: String
        if scanning {
            label = "Guest scan"
        } else if source == .phone {
            if !direct.cameraReady {
                label = "Camera unavailable"
            } else if direct.mode == .recordOnly {
                label = "Original recording"
            } else if hide.hidden.isEmpty {
                label = "Phone filters off"
            } else {
                label = "Phone filters selected"
            }
        } else if source != .laptop || laptop.server?.reachable != true {
            label = "Protection unavailable"
        } else if !hide.hidden.contains(.text) {
            label = "Text filter off"
        } else {
            label = "Laptop filters selected"
        }
        return Label(label, systemImage: "shield")
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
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
                if direct.cameraReady && direct.showViewers && !scanning, let blurred = direct.viewerImage {
                    Image(uiImage: blurred).resizable().scaledToFit()   // exactly what viewers get
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if direct.cameraReady {
                    CameraPreview(session: direct.camera.session)
                } else {
                    Text(cameraMessage).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if flipping {   // instant answer to the tap while the camera switches
                    Rectangle().fill(.ultraThinMaterial)
                        .overlay(Image(systemName: "arrow.triangle.2.circlepath.camera")
                            .font(.largeTitle).foregroundStyle(.white.opacity(0.9)))
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
                // Flip between back and front camera. Works while streaming.
                Button { flip() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(11)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                }
                .padding(10)
                .accessibilityLabel(direct.usingFrontCamera ? "Switch to back camera" : "Switch to front camera")
            }
            .overlay(alignment: .topLeading) {
                if !scanning {   // switch the preview between "what viewers see" (blurred) and the plain camera
                    Button { direct.showViewers.toggle() } label: {
                        Label(direct.showViewers ? "Viewers see" : "Camera", systemImage: direct.showViewers ? "eye.fill" : "camera.fill")
                            .font(.caption.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                    }
                    .padding(10)
                }
            }
            .overlay {
                if scanning {   // face guide: a ring that fills green as the scan takes pictures
                    FaceScanRing().padding(30)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text(scanning ? "Scanning a guest"
                     : direct.mode == .recordOnly ? "Record only saves the ORIGINAL (training data)"
                     : direct.blurInfo.isEmpty ? "Starting…" : direct.blurInfo)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(scanning ? .white : direct.mode == .recordOnly ? .orange : .green)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.black.opacity(0.6))).padding(8)
            }
    }

    private var cameraMessage: String {
        if case let .failed(message) = direct.state { return message }
        #if targetEnvironment(simulator)
        return "Use an iPhone or select Laptop webcam to preview video."
        #else
        return "Waiting for camera access. If prompted, allow GlassGuard to use the camera."
        #endif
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
                                 color: .secondary).padding(8)
                        }
                    }
            } else {
                Text(laptop.server == nil
                     ? "Looking for the laptop…\nStart it with: python -m server.app --lan\n(same Wi-Fi or your phone's hotspot)"
                     : "Connected to \(laptop.server!.name).\nPress the button below to turn on its camera.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
            }
    }

    // MARK: - Camera flip

    private func flip() {
        withAnimation(.easeIn(duration: 0.12)) { flipping = true }
        direct.flipCamera()
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)   // in case the switch didn't happen
            if flipping { withAnimation(.easeOut(duration: 0.25)) { flipping = false } }
        }
    }

    // MARK: - Guest scan

    private func beginScan() {
        ScanProgress.shared.reset()   // never show a ring left from an earlier scan
        scanning = true
        Task { await direct.attachCamera() }   // the phone camera, also when streaming from the laptop
        print("[GlassGuard] guests: scan started")
    }

    /// Shown above the scan while streaming: the stream is still on, and can be ended from here.
    private var liveDuringScan: some View {
        HStack(spacing: 8) {
            Pill(text: direct.mode == .live ? "● LIVE" : "Private test", color: direct.mode == .live ? .red : .orange)
            Text("Still streaming. Viewers see the guest blurred until you add them.")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 4)
            Button(direct.testMode ? "Stop test" : "End stream") {
                endScan()
                Task { await stopStream() }
            }
            .font(.caption.weight(.semibold)).buttonStyle(.bordered).tint(.red)
        }
    }

    private func endScan() {
        scanning = false
        ScanProgress.shared.reset()
        switchTo(source)   // e.g. turn the phone camera off again for Laptop webcam / Meta glasses
        print("[GlassGuard] guests: scan closed")
    }

    // MARK: - Start / stop

    @ViewBuilder private var streamActions: some View {
        if busy {
            Button(direct.mode == .recordOnly ? "Stop recording" : direct.testMode ? "Stop test" : "End stream") {
                Task { await stopStream() }
            }
            .buttonStyle(.borderedProminent)
            .tint(GlassGuardPalette.purple)
        } else if source != .glasses {
            let modes: [OutputMode] = source == .phone ? [.test, .live, .recordOnly] : [.test, .live]
            GeometryReader { geometry in
                let available = max(0, geometry.size.width - 8 * CGFloat(modes.count - 1))
                let selectedWidth = available * (modes.count == 3 ? 0.42 : 0.60)
                HStack(spacing: 8) {
                    ForEach(modes) { mode in
                        streamOption(mode)
                            .frame(width: direct.mode == mode ? selectedWidth
                                   : (available - selectedWidth) / CGFloat(modes.count - 1))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: direct.mode)
            }
            .frame(height: 48)
        }
    }

    private func streamOption(_ mode: OutputMode) -> some View {
        let selected = direct.mode == mode
        let title = mode == .live ? "Go live" : mode == .recordOnly
            ? (selected ? "Start recording" : "Record only") : (selected ? "Start private test" : "Private test")
        return Button {
            if !selected {
                direct.mode = mode
            } else if mode == .recordOnly {
                askSessionLog = true
            } else if source == .phone && !direct.keySet {
                showSettings = true
            } else if mode == .test {
                Task { await startStream() }
            } else {
                confirmLive = true
            }
        } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(GlassGuardPalette.text)
                .background(selected ? GlassGuardPalette.purple : GlassGuardPalette.surface,
                            in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "Continues with this stream mode" : "Selects this stream mode")
    }

    private func startStream() async {
        print("[GlassGuard] stream: starting \(direct.mode.label) from \(source.rawValue), "
              + "hide \(hide.hidden.map(\.rawValue).sorted()), \(guests.guests.count) guest(s)")
        switch source {
        case .phone: await direct.start()
        case .laptop: await laptop.start(testMode: direct.testMode, saveCopy: direct.saveCopy, hide: hide.laptopCategories)
        case .glasses: break
        }
    }

    private func stopStream() async {
        let wasLive = direct.mode == .live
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
        case .laptop:
            if direct.mode == .recordOnly { direct.mode = .live }
            direct.detachCamera()
            laptop.activate()
        case .glasses: direct.detachCamera(); laptop.deactivate()
        }
    }

    // MARK: - Developer tests (only when launched from Xcode/devicectl with these flags)
    //   -glassguard-direct-selftest <rtmp url> <name>   phone camera -> a test receiver on the Mac
    //   -glassguard-twitch-test [url]                   phone camera -> Twitch, PRIVATE test, saved key
    //   -glassguard-laptop-test                         laptop's moving TEST picture -> Twitch, private test
    //   -glassguard-log-delays                          log the phone delay / bitrate line every second
    //   -glassguard-midstream-scan                      PRIVATE Twitch test on the front camera; after 6 s scans
    //                                                   whoever faces it as a guest mid-stream, logs, stops at 30 s
    //   -glassguard-text-check [s]                      back camera: every 2 s logs the text lines read and which are blurred
    //   -glassguard-guest-import-check <guest folder> <stranger folder>   photo folders in Documents (13+ and 8+
    //                                                   LFW photos): imports a clip of the guest beside a stranger and logs
    //                                                   how often each is blurred
    //   -glassguard-scan-restart-check                  cancel a guest scan after 0.6 s and scan again at once; logs that
    //                                                   the first stopped and the second finished (didn't hang)
    //   -glassguard-faceid-check [s]                    scan whoever faces the front camera as a guest, then
    //                                                   log for s seconds how often they're recognized
    //   -glassguard-flip-check                          flip the camera 4 times and log how long each takes
    //   -glassguard-ring-demo                           play the guest scan ring without a camera (works in Simulator)
    //   -glassguard-follow-check <file in Documents> <x> <y> <w> <h> [glasses width] [quick]   play a picture as a moving clip
    //                                                       (quick: only the glasses clip, imported, joined up)
    //                                                   through the live blur and as imported videos (a landscape clip and
    //                                                   a 1440x1920 glasses-like one, the picture that share of its width),
    //                                                   and log how often the sign at x,y,w,h is blurred
    //   -glassguard-record   -glassguard-flip-after <s>   -glassguard-stop-after <s>   -glassguard-no-mic (stream without sound)

    private func runDeveloperTestIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.count > $0 + 1 ? args[$0 + 1] : nil }
        }
        let record = args.contains("-glassguard-record")
        direct.logDelays = args.contains("-glassguard-log-delays")   // delay line every second, not every 5 s
        let flipAfter = value("-glassguard-flip-after").flatMap(Double.init)
        let stopAfter = value("-glassguard-stop-after").flatMap(Double.init)

        if let i = args.firstIndex(of: "-glassguard-follow-check"), args.count > i + 5 {
            let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(args[i + 1])
            let n = args[(i + 2)...(i + 5)].compactMap { Double($0) }
            // Optional 7th: how much of the glasses clip's width the picture takes (smaller = farther away).
            let far = args.count > i + 6 ? Double(args[i + 6]) : nil
            if n.count == 4 {
                direct.runFollowCheck(path: file.path, sign: CGRect(x: n[0], y: n[1], width: n[2], height: n[3]), glassesWidth: far ?? 0.62,
                                      quick: args.count > i + 7 && args[i + 7] == "quick")
            }
            return
        }
        if args.contains("-glassguard-ring-demo") {
            // Play the scan ring without a camera (for checking the animation, also in Simulator).
            Task {
                beginScan()
                let ring = ScanProgress.shared
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                ring.start()
                for n in 1...5 {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    ring.advance(to: Double(n) / 5)
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
                ring.finish()
            }
            return
        }
        if args.contains("-glassguard-flip-check") {
            // Flip the camera a few times with the preview on, to time it (see "flip timing" lines).
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                for _ in 0..<4 {
                    direct.flipCamera()
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
            return
        }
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
        } else if args.contains("-glassguard-record-only") {
            source = .phone
            run = { await direct.attachCamera(); await direct.runRecordOnlyTest() }
        } else if args.contains("-glassguard-front-check") {
            source = .phone
            run = { await direct.attachCamera(); direct.camera.runFrontCameraCheck() }
        } else if args.contains("-glassguard-midstream-scan") {
            source = .phone
            run = { await direct.attachCamera(); await runMidstreamScanCheck() }
        } else if args.contains("-glassguard-text-check") {
            source = .phone
            let seconds = value("-glassguard-text-check").flatMap(Double.init) ?? 40
            run = { await direct.attachCamera(); await runTextCheck(seconds: seconds) }
        } else if args.contains("-glassguard-faceid-check") {
            source = .phone
            let seconds = value("-glassguard-faceid-check").flatMap(Double.init) ?? 40
            run = { await direct.attachCamera(); await runFaceIDCheck(seconds: seconds) }
        } else if let i = args.firstIndex(of: "-glassguard-guest-import-check"), args.count > i + 2 {
            run = { direct.runGuestImportCheck(guestFolder: args[i + 1], strangerFolder: args[i + 2]) }
        } else if args.contains("-glassguard-scan-restart-check") {
            run = {
                // A scan cancelled after 0.6 s, then a new one straight away (Cancel, then Scan again):
                // the first must stop and the second must finish on its own, not hang.
                await direct.attachCamera()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let camera = direct.camera
                let first = Task { await GuestScan.capture(camera: camera) }
                try? await Task.sleep(nanoseconds: 600_000_000)
                let cancelled = CACurrentMediaTime()
                first.cancel()
                _ = await first.value
                let stopped = CACurrentMediaTime()
                let second = await GuestScan.capture(camera: camera)
                let outcome: String
                switch second { case .success: outcome = "face found"; case let .failure(problem): outcome = problem }
                print(String(format: "[GlassGuard] scan restart check: cancelled scan stopped in %.0f ms; next scan finished "
                             + "in %.1f s: %@", (stopped - cancelled) * 1000, CACurrentMediaTime() - stopped, outcome))
            }
        } else if args.contains("-glassguard-blur-selftest") {
            source = .phone
            run = { direct.runBlurSelfTest() }
        } else if args.contains("-glassguard-laptop-test") {
            source = .laptop
            laptop.useTestCamera = true
            run = {
                direct.mode = .test   // developer tests never go public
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

extension StreamView {
    /// Developer check for adding a guest mid-stream: a PRIVATE Twitch test (nobody can watch)
    /// on the front camera. After 6 s it opens the guest scan while streaming, scans whoever faces
    /// the camera (same steps as the Scan button), adds them, and logs for 20 s whether the stream
    /// kept going and the guest was shown. Then it stops the test; the guest is deleted.
    func runMidstreamScanCheck() async {
        if !direct.usingFrontCamera { direct.flipCamera(); try? await Task.sleep(nanoseconds: 1_500_000_000) }
        direct.mode = .test   // developer checks never go public
        await direct.runTwitchTest(url: twitchIngestURL)
        guard direct.state == .live else { print("[GlassGuard] midstream check: stream didn't start: \(direct.detail)"); return }
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        print("[GlassGuard] midstream check: \(direct.detail) | can scan while live: \(canScanGuest)")
        beginScan()
        var added = false
        for _ in 0..<20 where !added {
            switch await GuestScan.capture(camera: direct.camera) {
            case let .success(face, prints): guests.add(face, prints: prints); added = true
            case let .failure(problem):
                print("[GlassGuard] midstream check: scan: \(problem)")
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        endScan()
        print("[GlassGuard] midstream check: guest \(added ? "added" : "NOT added") while \(direct.state == .live ? "still live" : "NOT live")")
        direct.sink.blur.resetStats()
        for second in stride(from: 2, through: 20, by: 2) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let s = direct.sink.blur.stats()
            print("[GlassGuard] midstream check \(second)s: \(direct.detail) | \(s.frames) frames, face in \(s.withFaces), "
                  + "guest shown in \(s.withGuests), fully blurred \(s.failClosed)")
            direct.sink.blur.resetStats()
        }
        await stopStream()
        // A Private test keeps its guests (so you can test, then go live); a live stream deletes them.
        print("[GlassGuard] midstream check: done, \(guests.guests.count) guest(s) kept after the private test")
        guests.clear()
    }

    /// Developer check for the Text filter with the real camera (back camera; point it at signs,
    /// plates, shirts, menus). Every 2 s logs each line read in the latest frame and whether it's
    /// blurred. Frames are only looked at in memory; nothing is saved or streamed.
    func runTextCheck(seconds: Double) async {
        if direct.usingFrontCamera { direct.flipCamera(); try? await Task.sleep(nanoseconds: 1_500_000_000) }
        direct.showViewers = true   // frames go through the blur
        direct.sink.blur.logText = true
        direct.sink.blur.resetStats()
        var elapsed = 0.0
        while elapsed < seconds {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            elapsed += 2
            let s = direct.sink.blur.stats()
            let lines = direct.sink.blur.lastLines.map { "\($0.1.hide ? "BLUR" : "clear") \"\($0.0)\" (\($0.1.rawValue))" }
            print("[GlassGuard] text check \(Int(elapsed))s: \(s.frames) frames, blur p50 \(Int(s.p50)) ms p95 \(Int(s.p95)) ms, "
                  + "sensitive text in \(s.withText) [\(direct.sink.blur.takeStages()) ms] | "
                  + (lines.isEmpty ? "no text" : lines.joined(separator: " · ")))
            direct.sink.blur.resetStats()
        }
        direct.sink.blur.logText = false
        print("[GlassGuard] text check: done")
    }

    /// Developer check for guest recognition. Uses the front camera: scans the first face it sees
    /// as Guest 1 (the same steps as the Scan button), then watches the "What viewers see" frames
    /// and logs how often that face is left clear and how close each face was. Nothing is saved;
    /// the guest is deleted at the end.
    func runFaceIDCheck(seconds: Double) async {
        if !direct.usingFrontCamera { direct.flipCamera(); try? await Task.sleep(nanoseconds: 1_500_000_000) }
        direct.showViewers = true   // frames go through the blur
        var added = false
        for _ in 0..<30 {
            switch await GuestScan.capture(camera: direct.camera) {
            case let .success(face, prints):
                guests.add(face, prints: prints); added = true
            case let .failure(problem):
                print("[GlassGuard] faceid check: scan: \(problem)")
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if added { break }
        }
        guard added else { print("[GlassGuard] faceid check: no guest scanned, stopping"); return }
        direct.sink.blur.logMatches = true
        direct.sink.blur.resetStats()
        _ = direct.sink.blur.takeChecked()
        var elapsed = 0.0
        while elapsed < seconds {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            elapsed += 2
            let s = direct.sink.blur.stats()
            // Every checked face's similarity to Guest 1, split into shown (left clear) and blurred.
            let checked = direct.sink.blur.takeChecked()
            func spread(_ list: [Float]) -> String {
                let s = list.sorted()
                return s.isEmpty ? "none" : String(format: "%d (similarity %.2f-%.2f, median %.2f)", s.count, s.first!, s.last!, s[s.count / 2])
            }
            let spread = "shown " + spread(checked.filter(\.shown).map(\.score))
                + " · blurred " + spread(checked.filter { !$0.shown }.map(\.score))
            print("[GlassGuard] faceid check \(Int(elapsed))s: \(s.frames) frames, face in \(s.withFaces), "
                  + "guest shown in \(s.withGuests), fully blurred \(s.failClosed), blur p50 \(Int(s.p50)) ms p95 \(Int(s.p95)) ms | \(spread)")
            direct.sink.blur.resetStats()
        }
        direct.sink.blur.logMatches = false
        guests.clear()
        print("[GlassGuard] faceid check: done (threshold \(FaceRecognizer.threshold))")
    }
}

/// ⚙︎ sheet: Twitch stream key, "Sound" and "Save a copy".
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
                if source == .phone {
                    Section {
                        Toggle("Sound", isOn: $direct.soundOn)
                    } footer: {
                        Text("The microphone goes to Twitch and into saved copies. Turn it off to send silence; you can "
                             + "switch it mid-stream. Sound isn't filtered: names or addresses said out loud are heard.")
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
