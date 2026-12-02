// Recordings on the phone: saving streams, the Recordings tab, and 14-day clean-up. Owner: Aryan.
//
// In plain words: when "Save a copy" is on, the video the phone is already compressing for
// Twitch is also written to an MP4 file on the phone (StreamRecorder). No second compression,
// so it costs almost no extra battery. The Recordings tab lists those files: Save/Share sends
// one to Photos, Files or AirDrop for editing, e.g. for YouTube. Files are deleted after 14 days.
//
// Privacy: off by default; files stay on this phone, are kept out of iCloud backups, and are
// deleted after 14 days. Phone streams aren't blurred yet, so these files are the original
// video; a blurred copy comes when blurring runs on the phone. (Laptop webcam streams are
// saved on the laptop, blurred + original: download them from its dashboard.)

import AVFoundation
import SwiftUI

enum RecordingFiles {
    static let keepDays = 14

    /// Documents/Recordings. Also visible in the Files app (On My iPhone > GlassGuard).
    static var folder: URL {
        var url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true   // raw video never goes to iCloud
        try? url.setResourceValues(values)
        return url
    }

    static func newFile(kind: String = "original") -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return folder.appendingPathComponent("GlassGuard \(f.string(from: Date())) \(kind).mp4")
    }

    /// Delete recordings older than 14 days. Returns how many were deleted.
    @discardableResult
    static func deleteOld(now: Date = Date()) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var deleted = 0
        for url in files where url.pathExtension == "mp4" {
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
            if now.timeIntervalSince(created) > Double(keepDays) * 86400 {
                try? FileManager.default.removeItem(at: url)
                deleted += 1
            }
        }
        if deleted > 0 { print("[GlassGuard] recordings: deleted \(deleted) older than \(keepDays) days") }
        return deleted
    }
}

/// Writes already-compressed H.264 frames to an MP4, as they are (no re-compression).
final class StreamRecorder {
    let url: URL
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private let queue = DispatchQueue(label: "glassguard.recorder")
    private var needKeyframe = true   // a file (or a gap) must start on a keyframe to be playable
    private(set) var dropped = 0

    init(url: URL = RecordingFiles.newFile()) { self.url = url }

    func append(_ frame: H264Encoder.Frame) {
        let sample = frame.sample
        let isKey = frame.isKeyframe
        queue.async {
            if self.writer == nil {
                guard isKey, let format = CMSampleBufferGetFormatDescription(sample),
                      let writer = try? AVAssetWriter(outputURL: self.url, fileType: .mp4) else { return }
                // Saved in 2-second pieces: if the app is killed, everything up to then still plays.
                writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else { return }
                writer.add(input)
                writer.startWriting()
                writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
                self.writer = writer
                self.input = input
                print("[GlassGuard] recording: started \(self.url.lastPathComponent)")
            }
            guard let input = self.input else { return }
            if self.needKeyframe && !isKey { return }
            if input.isReadyForMoreMediaData {
                input.append(sample)
                self.needKeyframe = false
            } else {
                self.dropped += 1
                self.needKeyframe = true   // skipped a frame: wait for the next keyframe so the file stays clean
            }
        }
    }

    func finish(completion: @escaping (URL?) -> Void) {
        queue.async {
            guard let writer = self.writer, let input = self.input else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            input.markAsFinished()
            writer.finishWriting {
                let ok = writer.status == .completed
                print("[GlassGuard] recording: \(ok ? "saved" : "FAILED") \(self.url.lastPathComponent)"
                      + (ok ? "" : " (\(writer.error?.localizedDescription ?? "?"))"))
                if ok {
                    // Check the file really plays: read its length and picture size back.
                    let url = self.url
                    Task {
                        let asset = AVURLAsset(url: url)
                        let seconds = (try? await asset.load(.duration).seconds) ?? 0
                        let size = try? await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
                        print(String(format: "[GlassGuard] recording: plays %.1f s, %.0fx%.0f, %d frames skipped",
                                     seconds, size?.width ?? 0, size?.height ?? 0, self.dropped))
                    }
                }
                DispatchQueue.main.async { completion(ok ? self.url : nil) }
            }
        }
    }
}

struct Recording: Identifiable {
    let url: URL
    let created: Date
    let bytes: Int
    var seconds: Double?
    var id: URL { url }
    var daysLeft: Int { max(0, RecordingFiles.keepDays - Int(Date().timeIntervalSince(created) / 86400)) }
}

@MainActor
final class RecordingsStore: ObservableObject {
    @Published private(set) var items: [Recording] = []

    func refresh() {
        RecordingFiles.deleteOld()
        let keys: [URLResourceKey] = [.creationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: RecordingFiles.folder, includingPropertiesForKeys: keys)) ?? []
        items = files.filter { $0.pathExtension == "mp4" }.compactMap { url in
            let v = try? url.resourceValues(forKeys: Set(keys))
            return Recording(url: url, created: v?.creationDate ?? Date(), bytes: v?.fileSize ?? 0)
        }.sorted { $0.created > $1.created }
        for item in items {
            Task {
                let seconds = try? await AVURLAsset(url: item.url).load(.duration).seconds
                if let i = items.firstIndex(where: { $0.url == item.url }) { items[i].seconds = seconds }
            }
        }
    }

    func delete(_ item: Recording) {
        try? FileManager.default.removeItem(at: item.url)
        refresh()
    }
}

struct RecordingsView: View {
    @EnvironmentObject var store: RecordingsStore

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.items.isEmpty {
                        Text("Nothing saved yet. Turn on \"Save a copy\" in the Stream tab before you go live.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.items) { item in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.created.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                                Text(details(item)).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            // Save to Photos or Files, AirDrop to a computer, or open in an editing app.
                            ShareLink(item: item.url) { Image(systemName: "square.and.arrow.down").font(.title3) }
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { store.delete(item) }
                        }
                    }
                } header: {
                    Text("On this iPhone")
                } footer: {
                    Text("Original video of your phone streams (phone streams aren't blurred yet). Tap ↓ to save it to "
                         + "Photos or Files or AirDrop it to an editor. Swipe left to delete. Deleted automatically after "
                         + "\(RecordingFiles.keepDays) days.")
                }
                Section {
                    Text("Laptop webcam streams are saved on the laptop, both blurred and original. Download them from "
                         + "the dashboard's Recordings tab on that computer.")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("On the laptop")
                }
            }
            .navigationTitle("Recordings")
            .onAppear { store.refresh() }
            .refreshable { store.refresh() }
        }
    }

    private func details(_ item: Recording) -> String {
        let length = item.seconds.map { String(format: "%d:%02d", Int($0) / 60, Int($0) % 60) } ?? "…"
        let size = ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file)
        return "Original · \(length) · \(size) · deleted in \(item.daysLeft) day\(item.daysLeft == 1 ? "" : "s")"
    }
}
