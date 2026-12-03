// "What to hide" and "Guests (not blurred)": set up before going live. Owner: Aryan.
//
// Hide: the streamer picks which kinds of private things to blur: people, license plates,
//   text & screens, location details. With the Laptop webcam source these are sent to the
//   laptop's pipeline (its category switches). With the Phone source they're saved for when
//   blurring runs on the phone. The detectors themselves are teammates' work.
//
// Guests: before the stream, a guest who agrees to appear unblurred gets their face scanned.
//   Following the product doc's privacy rules:
//   - the guest must agree (the streamer confirms that before adding them),
//   - guests are numbered ("Guest 1"), never linked to a name,
//   - the face picture is kept IN MEMORY ONLY (never saved to disk), and
//   - all guest faces are deleted when a live stream ends (or the app closes).
//   Not used for blurring yet: the faces lead's model will turn each face into numbers
//   (an embedding) and keep only those. Apple's built-in face finder (Vision) is used here
//   only to check that a face is in the picture and to crop it.

import AVFoundation
import SwiftUI
import Vision

enum HideCategory: String, CaseIterable, Identifiable {
    case people = "People"
    case plates = "License plates"
    case text = "Text & screens"
    case location = "Location"
    var id: String { rawValue }
    /// Short button label so all four fit on one row.
    var short: String {
        switch self {
        case .people: return "People"
        case .plates: return "Plates"
        case .text: return "Text"
        case .location: return "Location"
        }
    }
    var icon: String {
        switch self {
        case .people: return "person.2.fill"
        case .plates: return "car.fill"
        case .text: return "textformat"
        case .location: return "mappin.and.ellipse"
        }
    }
}

@MainActor
final class HideSettings: ObservableObject {
    @Published private(set) var hidden: Set<HideCategory>

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: "hideCategories")
        hidden = Set((saved ?? HideCategory.allCases.map(\.rawValue)).compactMap(HideCategory.init(rawValue:)))
    }

    func toggle(_ c: HideCategory) {
        if hidden.contains(c) { hidden.remove(c) } else { hidden.insert(c) }
        UserDefaults.standard.set(hidden.map(\.rawValue), forKey: "hideCategories")
    }

    /// The laptop pipeline's category switches (see pipeline/pipeline.py DETECTORS).
    /// Plates and text are one detector there (detectors/text_plates.py).
    var laptopCategories: [String: Bool] {
        ["faces": hidden.contains(.people),
         "text_plates": hidden.contains(.plates) || hidden.contains(.text),
         "location": hidden.contains(.location)]
    }
}

struct Guest: Identifiable {
    let id = UUID()
    let number: Int
    let face: UIImage   // in memory only
}

@MainActor
final class GuestsStore: ObservableObject {
    @Published private(set) var guests: [Guest] = []
    private var next = 1

    func add(_ face: UIImage) {
        guests.append(Guest(number: next, face: face))
        next += 1
        print("[GlassGuard] guests: added Guest \(next - 1) (kept in memory only)")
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
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(HideCategory.allCases) { c in
                        let on = hide.hidden.contains(c)
                        Button { hide.toggle(c); onChange() } label: {
                            VStack(spacing: 5) {
                                Image(systemName: c.icon).font(.subheadline)
                                Text(c.short).font(.caption.weight(.medium))
                            }
                            .frame(width: 94, height: 58)
                            .foregroundStyle(on ? GlassGuardPalette.protected : Color.secondary)
                            .background(on ? GlassGuardPalette.protected.opacity(0.12) : GlassGuardPalette.surface,
                                        in: RoundedRectangle(cornerRadius: 10))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(on ? GlassGuardPalette.protected.opacity(0.33) : Color.clear)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(c.rawValue)
                        .accessibilityValue(on ? "On" : "Off")
                    }
                }
            }
        }
    }
}

/// "Guests (not blurred)": scanned faces, plus the button to scan another.
struct GuestsRow: View {
    @EnvironmentObject var guests: GuestsStore
    var canScan: Bool
    var onScan: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Approved guests").font(.subheadline.weight(.semibold))
                    Text("Scan guests who consent to appear.")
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
    var onClose: () -> Void
    @State private var found: UIImage?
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
                        agreed = false
                        message = "Point the camera at the guest's face, then tap Scan."
                    }
                    .buttonStyle(.bordered)
                    Button("Add guest") { guests.add(found); onClose() }
                        .buttonStyle(.borderedProminent).disabled(!agreed)
                }
            } else {
                Button { scan() } label: {
                    Text(scanning ? "Scanning…" : "Scan").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent).disabled(scanning || !direct.cameraReady)
            }
            Text("The face is kept in memory only, never saved, and deleted when the live stream ends.")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    /// Take one picture and check (with Apple's face finder) that exactly one face is in it.
    private func scan() {
        scanning = true
        direct.camera.snapshot { image in
            scanning = false
            guard let image else { message = "Couldn't get a picture. Try again."; return }
            let request = VNDetectFaceRectanglesRequest()
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let faces = request.results ?? []
            guard faces.count == 1, let face = faces.first else {
                message = faces.isEmpty ? "No face found. Move closer and make sure the face is lit."
                                        : "\(faces.count) faces found. Scan one guest at a time."
                return
            }
            // Vision's box is 0-1 with the origin at the bottom-left; crop with some margin.
            let w = CGFloat(image.width), h = CGFloat(image.height)
            var box = CGRect(x: face.boundingBox.minX * w, y: (1 - face.boundingBox.maxY) * h,
                             width: face.boundingBox.width * w, height: face.boundingBox.height * h)
            box = box.insetBy(dx: -box.width * 0.25, dy: -box.height * 0.25).intersection(CGRect(x: 0, y: 0, width: w, height: h))
            found = image.cropping(to: box).map { UIImage(cgImage: $0) }
            message = "Face found. Check the guest agreed, then add them."
            print("[GlassGuard] guests: scan found 1 face")
        }
    }
}
