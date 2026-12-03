// "Record only": data collection for training the models. Owner: Aryan.
//
// In plain words: records the ORIGINAL camera video (no Twitch, no blur, because the models
// need to learn from real frames) at the same settings as the stream (1280 x 720, 30 fps,
// H.264), plus a session log, in the layout data/README.md asks for:
//
//   <session id>/                e.g. 2026-12-03_14-02-10_mckeldin-library
//     clip.mp4                   the original video
//     session.json               date, place, wearer, people in the clip, consent, device...
//
// Export zips the folder; unzip it into data/raw/ on the laptop (or upload to the team Drive).
// eval/make_splits.py can then keep whole sessions, days and places together in train or test.
//
// Consent: recording can't start until the streamer confirms that everyone who appears is a
// teammate who agreed to be recorded (doc + data/README.md: no strangers in our data).
// Like all recordings on the phone, sessions are deleted after 14 days: export them first.

import AVFoundation
import SwiftUI

struct SessionLog: Codable {
    var session_id: String
    var date: String
    var start_time: String
    var end_time: String?
    var duration_s: Double?
    var place: String
    var wearer: String
    var people_in_clip: [String]
    var consent_confirmed: Bool
    var notes: String
    var device: String
    var camera: String          // back / front / both (flipped during the session)
    var resolution: String
    var fps: Int
    var codec: String
    var file: String
    var app: String
}

enum DataSessions {
    static var folder: URL {
        var url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DataSessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true   // raw video never goes to iCloud
        try? url.setResourceValues(values)
        return url
    }

    /// A new session folder and its log (written now; finished when recording stops).
    static func start(place: String, wearer: String, people: [String], notes: String, camera: String) -> (URL, SessionLog) {
        let now = Date()
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"
        let slug = place.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: "-")
        let id = stamp.string(from: now) + (slug.isEmpty ? "" : "_" + slug)
        let dir = folder.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let log = SessionLog(session_id: id, date: day.string(from: now), start_time: ISO8601DateFormatter().string(from: now),
                             place: place, wearer: wearer, people_in_clip: people, consent_confirmed: true, notes: notes,
                             device: deviceModel(), camera: camera, resolution: "\(PhoneCameraSource.outputWidth)x\(PhoneCameraSource.outputHeight)", fps: DirectStreamer.fps,
                             codec: "h264", file: "clip.mp4", app: "GlassGuard \(version) (\(build))")
        write(log, to: dir)
        return (dir, log)
    }

    static func finish(_ log: SessionLog, in dir: URL, camera: String) {
        var log = log
        let end = Date()
        log.end_time = ISO8601DateFormatter().string(from: end)
        if let start = ISO8601DateFormatter().date(from: log.start_time) {
            log.duration_s = (end.timeIntervalSince(start) * 10).rounded() / 10
        }
        log.camera = camera
        write(log, to: dir)
    }

    static func write(_ log: SessionLog, to dir: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(log).write(to: dir.appendingPathComponent("session.json"))
    }

    /// Zip a session folder for AirDrop / Files (iOS zips a folder when it's shared "for uploading").
    static func zip(_ dir: URL) -> URL? {
        var result: URL?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &error) { zipped in
            let out = FileManager.default.temporaryDirectory.appendingPathComponent(dir.lastPathComponent + ".zip")
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.copyItem(at: zipped, to: out)
            result = out
        }
        return result
    }

    /// Delete sessions older than 14 days (same rule as all recordings on the phone).
    static func deleteOld(now: Date = Date()) {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for dir in dirs {
            let created = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
            if now.timeIntervalSince(created) > Double(RecordingFiles.keepDays) * 86400 {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    static func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        return machine   // e.g. "iPhone19,2"
    }
}

/// One saved data-collection session, for the Recordings tab.
struct DataSessionItem: Identifiable {
    let dir: URL
    let log: SessionLog?
    let bytes: Int
    let created: Date
    var id: URL { dir }
    var daysLeft: Int { max(0, RecordingFiles.keepDays - Int(Date().timeIntervalSince(created) / 86400)) }

    static func all() -> [DataSessionItem] {
        DataSessions.deleteOld()
        let dirs = (try? FileManager.default.contentsOfDirectory(at: DataSessions.folder,
                                                                 includingPropertiesForKeys: [.creationDateKey])) ?? []
        return dirs.compactMap { dir in
            let log = (try? Data(contentsOf: dir.appendingPathComponent("session.json")))
                .flatMap { try? JSONDecoder().decode(SessionLog.self, from: $0) }
            let clip = dir.appendingPathComponent("clip.mp4")
            let bytes = (try? clip.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let created = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            return DataSessionItem(dir: dir, log: log, bytes: bytes, created: created)
        }.sorted { $0.created > $1.created }
    }
}

// MARK: - The session log form (before "Record only" starts)

struct SessionLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("lastPlace") private var place = ""
    @AppStorage("lastWearer") private var wearer = ""
    @State private var people = ""
    @State private var notes = ""
    @State private var consent = false
    var onStart: (_ place: String, _ wearer: String, _ people: [String], _ notes: String) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Place (e.g. McKeldin Library, front steps)", text: $place)
                    TextField("Who is wearing / holding the camera", text: $wearer)
                    TextField("Who appears (teammates, comma separated)", text: $people)
                    TextField("Notes (lighting, weather, what you filmed)", text: $notes, axis: .vertical)
                } header: { Text("Session log") } footer: {
                    Text("Saved next to the clip as session.json, so sessions, days and places can be kept together "
                         + "when the team splits data into training and test sets.")
                }
                Section {
                    Toggle("Everyone who will appear is a teammate who agreed to be recorded", isOn: $consent)
                } footer: {
                    Text("No strangers in our data. If someone else walks into the shot, cut that part out before labeling.")
                }
            }
            .navigationTitle("Record only")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        let names = people.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        onStart(place.trimmingCharacters(in: .whitespaces), wearer.trimmingCharacters(in: .whitespaces), names, notes)
                        dismiss()
                    }
                    .disabled(!consent || place.trimmingCharacters(in: .whitespaces).isEmpty || wearer.isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// iOS share sheet (AirDrop, Save to Files...) for a file made on demand.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
