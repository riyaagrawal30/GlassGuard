// "What to hide" and "Guests (not blurred)": set up before going live. Owner: Aryan.
//
// Hide: two buttons. People blurs faces (except guests). Text blurs only the text that gives a
//   location or identity away: license plates, street signs and building names
//   (SensitiveText.swift); other text (shirts, menus, screens) stays clear. With the Phone source
//   the phone does this itself; with Laptop webcam they switch the laptop pipeline's categories,
//   whose detectors are teammates' work.
//
// Guests: before the stream, a guest who agrees to appear unblurred gets their face scanned.
//   Following the product doc's privacy rules:
//   - the guest must agree (the streamer confirms that before adding them),
//   - guests are numbered ("Guest 1"), never linked to a name,
//   - the face picture and its faceprints are kept IN MEMORY ONLY (never saved to disk), and
//   - all guest faces are deleted when a live stream ends (or the app closes).
//   Guests can be added before going live or mid-stream (Phone source): the stream keeps going
//   during the scan and the new guest stays blurred until they're added. Removing a guest
//   (long-press) blurs them again from the next frame.
//   The scan is a quick burst: five pictures in about 1.5 s while the guest turns a little.
//   Each must show exactly one face, which is turned into a faceprint (GuestRecognition.swift). While streaming from the Phone, a face that matches
//   a guest's faceprints is left clear; every other face is blurred.

import AVFoundation
import SwiftUI
import Vision

enum HideCategory: String, CaseIterable, Identifiable {
    case people = "People"
    case text = "Text"
    var id: String { rawValue }
    var short: String { rawValue }
    /// What the button covers (shown under it and read by VoiceOver).
    var detail: String {
        switch self {
        case .people: return "Faces, except guests"
        case .text: return "Plates, signs, buildings"
        }
    }
    var icon: String {
        switch self {
        case .people: return "person.2.fill"
        case .text: return "textformat"
        }
    }
}

@MainActor
final class HideSettings: ObservableObject {
    @Published private(set) var hidden: Set<HideCategory>

    init() {
        // Older versions had four buttons (People, License plates, Text & screens, Location):
        // any of the last three being on now means Text is on.
        let saved = UserDefaults.standard.stringArray(forKey: "hideCategories")
        hidden = Set((saved ?? HideCategory.allCases.map(\.rawValue)).compactMap { name -> HideCategory? in
            if let c = HideCategory(rawValue: name) { return c }
            return ["License plates", "Text & screens", "Location"].contains(name) ? .text : nil
        })
    }

    func toggle(_ c: HideCategory) {
        if hidden.contains(c) { hidden.remove(c) } else { hidden.insert(c) }
        UserDefaults.standard.set(hidden.map(\.rawValue), forKey: "hideCategories")
    }

    /// The laptop pipeline's category switches (see pipeline/pipeline.py DETECTORS).
    /// Text is the laptop's text, plate and screen detectors (teammates' detectors/*.py).
    var laptopCategories: [String: Bool] {
        ["faces": hidden.contains(.people),
         "text_plates": hidden.contains(.text),
         "location": false]
    }
}

struct Guest: Identifiable {
    let id = UUID()
    let number: Int
    let face: UIImage       // in memory only
    let prints: [[Float]]   // faceprints from the scan, in memory only
}

@MainActor
final class GuestsStore: ObservableObject {
    @Published private(set) var guests: [Guest] = []
    private var next = 1

    func add(_ face: UIImage, prints: [[Float]]) {
        guests.append(Guest(number: next, face: face, prints: prints))
        next += 1
        print("[GlassGuard] guests: added Guest \(next - 1) with \(prints.count) faceprint(s) (kept in memory only)")
    }

    func remove(_ guest: Guest) { guests.removeAll { $0.id == guest.id } }

    /// Called when a live stream ends: guest faces are session-only.
    func clear() {
        if !guests.isEmpty { print("[GlassGuard] guests: deleted \(guests.count) guest face(s)") }
        guests = []
        next = 1
    }
}

// MARK: - Views on the Stream tab

/// "Hide" buttons: tap to turn a category on/off.
struct HideChips: View {
    @EnvironmentObject var hide: HideSettings
    var onChange: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Privacy filters").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(hide.hidden.count) active")
                    .font(.caption).foregroundStyle(.secondary)
            }
            // Both buttons share the row equally, so they're always the same size.
            HStack(spacing: 6) {
                    ForEach(HideCategory.allCases) { c in
                        let on = hide.hidden.contains(c)
                        Button { hide.toggle(c); onChange() } label: {
                            VStack(spacing: 3) {
                                Label(c.short, systemImage: c.icon).font(.subheadline.weight(.semibold))
                                Text(c.detail).font(.caption2).lineLimit(2).multilineTextAlignment(.center)
                                    .minimumScaleFactor(0.8)
                            }
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: 64)
                            .foregroundStyle(on ? GlassGuardPalette.protected : Color.secondary)
                            .background(on ? GlassGuardPalette.protected.opacity(0.12) : GlassGuardPalette.surface,
                                        in: RoundedRectangle(cornerRadius: 10))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(on ? GlassGuardPalette.protected.opacity(0.33) : Color.clear)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(c.rawValue): \(c.detail)")
                        .accessibilityValue(on ? "On" : "Off")
                    }
            }
        }
    }
}

/// "Guests (not blurred)": scanned faces, plus the button to scan another.
struct GuestsRow: View {
    @EnvironmentObject var guests: GuestsStore
    var canScan: Bool
    var phoneSource = true
    var onScan: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Approved guests").font(.subheadline.weight(.semibold))
                    Text(!FaceRecognizer.shared.available ? "This build has no face model, so every face stays blurred."
                         : phoneSource ? "Scan guests who consent to appear. Only they stay unblurred."
                         : "Recognized on the Phone source only. The laptop blurs every face for now.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onScan) {
                    Label("Add", systemImage: "faceid")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(GlassGuardPalette.text)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(GlassGuardPalette.purple.opacity(0.24),
                                    in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(!canScan)
                .opacity(canScan ? 1 : 0.4)
            }

            if !guests.guests.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(guests.guests) { g in
                            VStack(spacing: 4) {
                                Image(uiImage: g.face).resizable().scaledToFill()
                                    .frame(width: 44, height: 44).clipShape(Circle())
                                Text("Guest \(g.number)").font(.caption2)
                            }
                            .contextMenu { Button("Remove", role: .destructive) { guests.remove(g) } }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - The scan ring (drawn on the camera view while scanning)
//
// A ring of tick marks around the face guide. Each picture the scan takes lights the next part
// of the ring green; when the scan succeeds the ring closes into a solid green circle with a
// check mark (and a success tap), and when it fails the ring resets (with an error tap).

@MainActor final class ScanProgress: ObservableObject {
    static let shared = ScanProgress()
    enum Phase { case idle, scanning, done, failed }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var fraction: Double = 0
    private let tap = UIImpactFeedbackGenerator(style: .light)
    private let result = UINotificationFeedbackGenerator()

    func start() { phase = .scanning; fraction = 0; tap.prepare(); result.prepare() }
    func advance(to value: Double) { fraction = min(1, value); tap.impactOccurred() }
    func finish() { fraction = 1; phase = .done; result.notificationOccurred(.success) }
    func fail() { phase = .failed; fraction = 0; result.notificationOccurred(.error) }
    func reset() { phase = .idle; fraction = 0 }
}

struct FaceScanRing: View {
    @ObservedObject private var progress = ScanProgress.shared
    private let ticks = 72
    @State private var breathe = false

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                if progress.phase == .done {
                    Circle().stroke(Color.green, lineWidth: max(4, side * 0.02))
                        .frame(width: side * 0.86, height: side * 0.86)
                        .transition(.scale(scale: 1.08).combined(with: .opacity))
                    Image(systemName: "checkmark")
                        .font(.system(size: side * 0.2, weight: .bold))
                        .foregroundStyle(.green)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                } else {
                    ForEach(0..<ticks, id: \.self) { i in
                        let lit = Double(i) < progress.fraction * Double(ticks) - 0.01
                        Capsule()
                            .fill(lit ? Color.green : Color.white.opacity(idleOpacity))
                            .frame(width: max(2, side * 0.009), height: side * (lit ? 0.075 : 0.05))
                            .offset(y: -side * 0.43)
                            .rotationEffect(.degrees(Double(i) / Double(ticks) * 360))
                            // Light the ticks one after another, sweeping round the ring.
                            .animation(.easeOut(duration: 0.18).delay(Double(i % (ticks / 5)) * 0.012), value: lit)
                    }
                    .transition(.opacity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.spring(response: 0.45, dampingFraction: 0.65), value: progress.phase)
        }
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { breathe = true }
        }
        .onDisappear { progress.reset() }
    }

    private var idleOpacity: Double {
        switch progress.phase {
        case .scanning: return breathe ? 0.85 : 0.45   // gently pulses while it works
        case .failed: return 0.35
        default: return 0.6
        }
    }
}

// MARK: - The face scan (shown in place of the Stream tab's controls)
//
// The scan uses the Stream tab's own camera view (with a face guide drawn on it) instead of
// opening a second screen: iOS lets only one live camera view stay connected, and a second
// one left the Stream preview black after a scan.

struct GuestScanPanel: View {
    @EnvironmentObject var direct: DirectStreamer
    @EnvironmentObject var guests: GuestsStore
    /// Scanning mid-stream: the stream keeps going, with this guest blurred until they're added.
    var live = false
    var onClose: () -> Void
    @State private var found: UIImage?
    @State private var prints: [[Float]] = []
    @State private var message = "Point the camera at the guest's face, then tap Scan."
    @State private var agreed = false
    @State private var scanning = false
    @State private var scanTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Scan a guest").font(.headline)
                Spacer()
                Button("Cancel") { stopScan(); onClose() }
            }
            HStack(spacing: 12) {
                if let found {
                    Image(uiImage: found).resizable().scaledToFill()
                        .frame(width: 64, height: 64).clipShape(Circle())
                }
                Text(message).font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let found {
                Toggle("This person agreed to appear on stream without blur", isOn: $agreed).font(.footnote)
                HStack {
                    Button("Retake") {
                        stopScan()
                        self.found = nil
                        prints = []
                        agreed = false
                        message = "Point the camera at the guest's face, then tap Scan."
                    }
                    .buttonStyle(.bordered)
                    Button("Add guest") { guests.add(found, prints: prints); stopScan(); onClose() }
                        .buttonStyle(.borderedProminent).disabled(!agreed)
                }
            } else {
                Button { scan() } label: {
                    Text(scanning ? "Scanning…" : "Scan").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent).disabled(scanning || !direct.cameraReady)
            }
            Text((live ? "Once added, they're unblurred within a moment. " : "")
                 + "The face and its faceprint are kept in memory only, never saved, and deleted when the live stream ends.")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .onAppear { ScanProgress.shared.reset() }
        .onDisappear { stopScan() }   // closed any other way (the stream ended, the source changed)
    }

    /// Stops a scan still taking pictures and clears the ring, so the next scan starts fresh. (A
    /// cancelled scan used to keep going in the background, moving the ring and taking the camera's
    /// pictures from the next scan.)
    private func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        scanning = false
        ScanProgress.shared.reset()
    }

    /// A quick burst of pictures (see GuestScan.capture), shown as the ring on the camera view.
    private func scan() {
        scanTask?.cancel()
        scanning = true
        let ring = ScanProgress.shared
        ring.start()
        scanTask = Task {
            let result = await GuestScan.capture(camera: direct.camera,
                                                 onPrompt: { prompt in message = prompt },
                                                 onProgress: { ring.advance(to: $0) })
            guard !Task.isCancelled else { return }   // Cancel or Retake: this scan's result is dropped
            scanning = false
            scanTask = nil
            switch result {
            case let .failure(problem):
                message = problem
                ring.fail()
            case let .success(face, faceprints):
                found = face
                prints = faceprints
                message = "Face found. Check the guest agreed, then add them."
                ring.finish()
            }
        }
    }
}

/// The guest scan's work, shared with the developer check (-glassguard-faceid-check).
enum GuestScan {
    enum Result {
        case success(face: UIImage, prints: [[Float]])
        case failure(String)
    }

    /// A quick burst: about 1.5 s for five pictures while the guest turns their head a little, so
    /// the guest has prints from more than one angle (on the LFW test, five views kept more of a
    /// guest's later photos clear than three). A picture with no usable face (a blink, turned too
    /// far) is skipped and retaken, up to a few times, instead of failing the scan.
    /// Every picture must show the same face.
    static func capture(camera: PhoneCameraSource, pictures: Int = 5,
                        onPrompt: (@MainActor (String) -> Void)? = nil,
                        onProgress: (@MainActor (Double) -> Void)? = nil) async -> Result {
        guard FaceRecognizer.shared.available else {
            return .failure("This build has no face model (phone_app/ios/tools/make_face_model.py), so guests can't be recognized.")
        }
        var thumbnail: UIImage?
        var prints: [[Float]] = []
        var tries = 0, lastProblem = ""
        if let onPrompt { await onPrompt("Face the camera and slowly turn your head a little left and right.") }
        while prints.count < pictures {
            if Task.isCancelled { return .failure("Cancelled.") }
            tries += 1
            if tries > pictures + 6 { return .failure(lastProblem) }
            if tries > 1 { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard let image = await withCheckedContinuation({ done in camera.snapshot { done.resume(returning: $0) } }) else {
                return .failure("The camera isn't sending pictures. Wait a moment and scan again.")
            }
            if Task.isCancelled { return .failure("Cancelled.") }
            let found = await Task.detached { () -> (count: Int, faceprint: [Float]?, crop: CGImage?) in
                let request = VNDetectFaceLandmarksRequest()
                try? VNImageRequestHandler(cgImage: image).perform([request])
                let faces = request.results ?? []
                guard faces.count == 1, let face = faces.first else { return (faces.count, nil, nil) }
                let faceprint = FaceRecognizer.shared.faceprint(of: face, in: CIImage(cgImage: image))
                // Thumbnail: Vision's box is 0-1 with the origin at the bottom-left; crop with some margin.
                let w = CGFloat(image.width), h = CGFloat(image.height)
                var box = CGRect(x: face.boundingBox.minX * w, y: (1 - face.boundingBox.maxY) * h,
                                 width: face.boundingBox.width * w, height: face.boundingBox.height * h)
                box = box.insetBy(dx: -box.width * 0.25, dy: -box.height * 0.25).intersection(CGRect(x: 0, y: 0, width: w, height: h))
                return (1, faceprint, image.cropping(to: box))
            }.value
            if found.count > 1 { return .failure("\(found.count) faces found. Scan one guest at a time.") }
            guard let faceprint = found.faceprint else {
                lastProblem = found.count == 0 ? "No face found. Move closer and make sure the face is lit."
                                               : "The face is too small or turned away. Move closer and face the camera."
                continue
            }
            if Task.isCancelled { return .failure("Cancelled.") }
            prints.append(faceprint)
            if let onProgress { await onProgress(Double(prints.count) / Double(pictures)) }
            if thumbnail == nil { thumbnail = found.crop.map { UIImage(cgImage: $0) } }
        }
        // The pictures should all be the same person: each one must agree with the front view.
        // (Not every pair: a left turn and a right turn are the two least alike views of one face.)
        var lowest: Float = 1
        for b in 1..<max(1, prints.count) { lowest = min(lowest, FaceRecognizer.similarity(prints[0], prints[b])) }
        print("[GlassGuard] guests: scan found 1 face in \(prints.count) pictures, lowest agreement \(String(format: "%.2f", lowest))")
        guard lowest >= 0.5, let thumbnail else { return .failure("The pictures didn't agree. Scan one guest at a time and make smaller turns.") }
        return .success(face: thumbnail, prints: prints)
    }
}
