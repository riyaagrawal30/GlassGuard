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
//   The scan takes five pictures a moment apart (front, two slight turns, chin up, chin down).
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

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Scan a guest").font(.headline)
                Spacer()
                Button("Cancel", action: onClose)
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
                        self.found = nil
                        prints = []
                        agreed = false
                        message = "Point the camera at the guest's face, then tap Scan."
                    }
                    .buttonStyle(.bordered)
                    Button("Add guest") { guests.add(found, prints: prints); onClose() }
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
    }

    /// Guide the guest through five views (see GuestScan.capture).
    private func scan() {
        scanning = true
        Task {
            let result = await GuestScan.capture(camera: direct.camera) { prompt in
                message = prompt
            }
            scanning = false
            switch result {
            case let .failure(problem): message = problem
            case let .success(face, faceprints):
                found = face
                prints = faceprints
                message = "Face found. Check the guest agreed, then add them."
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

    /// Guided scans take a front view, two slight turns and a slight look up and down: on the LFW
    /// test (tools/face_check/) five views kept 99.0% of a guest's later photos clear at the 0.55
    /// threshold, against 98.2% for three. The developer check can still take a quick burst
    /// without prompts. Every picture must show the same face.
    static func capture(camera: PhoneCameraSource, pictures: Int = 5,
                        onPrompt: (@MainActor (String) -> Void)? = nil) async -> Result {
        guard FaceRecognizer.shared.available else {
            return .failure("This build has no face model (phone_app/ios/tools/make_face_model.py), so guests can't be recognized.")
        }
        var thumbnail: UIImage?
        var prints: [[Float]] = []
        let prompts = [
            "Face the camera and hold still.",
            "Turn your head slightly left and hold still.",
            "Turn your head slightly right and hold still.",
            "Lift your chin slightly and hold still.",
            "Lower your chin slightly and hold still.",
        ]
        for n in 0..<(onPrompt == nil ? pictures : prompts.count) {
            if let onPrompt {
                await onPrompt(prompts[n])
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            } else if n > 0 {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let image = await withCheckedContinuation({ done in camera.snapshot { done.resume(returning: $0) } }) else {
                return .failure("Couldn't get a picture. Try again.")
            }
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
            if found.count == 0 { return .failure("No face found. Move closer and make sure the face is lit.") }
            if found.count > 1 { return .failure("\(found.count) faces found. Scan one guest at a time.") }
            guard let faceprint = found.faceprint else {
                return .failure("The face is too small or turned away. Move closer and face the camera.")
            }
            prints.append(faceprint)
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
