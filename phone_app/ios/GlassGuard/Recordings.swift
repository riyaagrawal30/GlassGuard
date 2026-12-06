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

    /// e.g. "GlassGuard 2026-12-03 14.02.10 blurred.mp4" (a pair shares the same date).
    static func newFile(kind: String = "original", date: Date = Date()) -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return folder.appendingPathComponent("GlassGuard \(f.string(from: date)) \(kind).mp4")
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
    /// Sound track (AAC, compressed by the writer). Only when the microphone is on for this recording.
    private let withAudio: Bool
    private var audioInput: AVAssetWriterInput?
    private var audioDropped = 0
    private let queue = DispatchQueue(label: "glassguard.recorder")
    private var needKeyframe = true   // a file (or a gap) must start on a keyframe to be playable
    private(set) var dropped = 0

    init(url: URL = RecordingFiles.newFile(), withAudio: Bool = false) { self.url = url; self.withAudio = withAudio }

    /// Raw mic sound, already timed in seconds since the recording's clock started (the same clock
    /// as the video's frame times). Sound from before the first video keyframe is dropped.
    func appendAudio(_ sample: CMSampleBuffer) {
        queue.async {
            guard let audioInput = self.audioInput else { return }
            if audioInput.isReadyForMoreMediaData { audioInput.append(sample) } else { self.audioDropped += 1 }
        }
    }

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
                if self.withAudio {
                    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                                                   AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000]
                    let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
                    audio.expectsMediaDataInRealTime = true
                    if writer.canAdd(audio) { writer.add(audio); self.audioInput = audio }
                }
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
            self.audioInput?.markAsFinished()
            self.input = nil; self.audioInput = nil   // nothing more is appended after this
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
                        let sound = (try? await asset.loadTracks(withMediaType: .audio).first?.load(.timeRange).duration.seconds) ?? nil
                        print(String(format: "[GlassGuard] recording: plays %.1f s, %.0fx%.0f, %d frames skipped, ",
                                     seconds, size?.width ?? 0, size?.height ?? 0, self.dropped)
                              + (sound.map { String(format: "sound %.1f s (%d pieces skipped)", $0, self.audioDropped) } ?? "no sound"))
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
    @Published private(set) var sessions: [DataSessionItem] = []

    func refresh() {
        RecordingFiles.deleteOld()
        sessions = DataSessionItem.all()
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

    func delete(_ session: DataSessionItem) {
        try? FileManager.default.removeItem(at: session.dir)
        refresh()
    }
}

/// Presentation metadata from the recorder's timestamp and version suffix.
private struct RecordingVersion: Identifiable {
    let item: Recording
    let sessionID: String
    let isProtected: Bool
    let isDeveloperTest: Bool

    init(_ item: Recording) {
        self.item = item
        let filename = item.url.deletingPathExtension().lastPathComponent
        let pattern = #"^(GlassGuard \d{4}-\d{2}-\d{2} \d{2}\.\d{2}\.\d{2})[ _-]+(.+)$"#
        if let match = filename.range(of: pattern, options: .regularExpression) {
            let stem = String(filename[match].prefix(30))
            let suffix = filename.dropFirst(stem.count)
            let words = suffix.lowercased().split(whereSeparator: { !$0.isLetter })
            isProtected = words.contains("blurred") || words.contains("protected")
            isDeveloperTest = words.contains("selftest") || words.contains("devtest")
                || words.contains("developer") && words.contains("test")
                || words.contains("dev") && words.contains("test")
            let knownVersion = isProtected || words.contains("original") || words.contains("raw")
            sessionID = knownVersion ? stem : item.url.path
        } else {
            sessionID = item.url.path
            isProtected = false
            isDeveloperTest = false
        }
    }

    var id: URL { item.id }
    var title: String { isProtected ? "Protected" : "Original" }
    var icon: String { isProtected ? "checkmark.shield" : "film" }
}

private struct RecordingSession: Identifiable {
    let id: String
    let versions: [RecordingVersion]

    var created: Date { versions.map(\.item.created).min() ?? .distantPast }

    var duration: String {
        let seconds = versions.compactMap(\.item.seconds).filter { $0.isFinite && $0 >= 0 }.max()
        guard let seconds else { return "Duration unavailable" }
        return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    static func group(_ versions: [RecordingVersion]) -> [Self] {
        Dictionary(grouping: versions, by: \.sessionID).map { id, versions in
            Self(id: id, versions: versions.sorted {
                if $0.isProtected != $1.isProtected { return $0.isProtected }
                return $0.item.url.path < $1.item.url.path
            })
        }.sorted { ($0.created, $0.id) > ($1.created, $1.id) }
    }
}

struct RecordingsView: View {
    @EnvironmentObject var store: RecordingsStore
    @State private var source: Source = .phone
    @State private var showDeveloperTests = false
    @State private var pendingDelete: RecordingVersion?
    @State private var pendingSessionDelete: DataSessionItem?
    @State private var shareURL: URL?

    private enum Source: String, CaseIterable {
        case phone = "iPhone"
        case laptop = "Laptop"
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text("Recordings").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Text("Manage and export your saved streams.")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ForEach(Source.allCases, id: \.self) { option in
                        Button(option.rawValue) { source = option }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(source == option ? GlassGuardPalette.text : Color.secondary)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .background(source == option ? GlassGuardPalette.surface : Color.clear, in: Capsule())
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(source == option ? .isSelected : [])
                    }
                }
                if source == .phone {
                    phoneLibrary
                    dataLibrary
                } else {
                    laptopLibrary
                }
                Label("Automatically deleted after \(RecordingFiles.keepDays) days.", systemImage: "clock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(GlassGuardPalette.text)
        .background(GlassGuardPalette.background.ignoresSafeArea())
        .onAppear { store.refresh() }
        .refreshable { store.refresh() }
        .sheet(item: Binding(get: { shareURL.map(ShareItem.init) }, set: { shareURL = $0?.url })) { item in
            ShareSheet(items: [item.url])
        }
        .alert("Delete data session?", isPresented: Binding(
            get: { pendingSessionDelete != nil },
            set: { if !$0 { pendingSessionDelete = nil } }
        ), presenting: pendingSessionDelete) { session in
            Button("Delete session", role: .destructive) { store.delete(session) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes the original clip and its session log from this iPhone.")
        }
        .alert("Delete recording?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { version in
            Button("Delete \(version.title)", role: .destructive) { store.delete(version.item) }
            Button("Cancel", role: .cancel) {}
        } message: { version in
            Text("This removes the \(version.title.lowercased()) version from this iPhone.")
        }
    }

    private var phoneLibrary: some View {
        let versions = store.items.map(RecordingVersion.init)
        let sessions = RecordingSession.group(versions.filter { !$0.isDeveloperTest })
        let tests = RecordingSession.group(versions.filter(\.isDeveloperTest))
        return VStack(alignment: .leading, spacing: 10) {
            if sessions.isEmpty {
                VStack(alignment: .leading, spacing: 18) {
                    libraryIntro(icon: "iphone", title: "iPhone recordings",
                                 detail: "Your saved iPhone streams will appear here.")
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Save your next stream").font(.headline)
                        Text("In Stream settings, turn on Save a copy before you start streaming.")
                            .font(.subheadline)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(GlassGuardPalette.surface, in: RoundedRectangle(cornerRadius: 14))
                }
            } else {
                HStack {
                    Text("Recent streams").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text("Newest first").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(sessions) { session in
                    RecordingSessionCard(session: session) { pendingDelete = $0 }
                }
            }
            if !tests.isEmpty {
                DisclosureGroup("Developer tests (\(tests.count))", isExpanded: $showDeveloperTests) {
                    VStack(spacing: 10) {
                        ForEach(tests) { session in
                            RecordingSessionCard(session: session) { pendingDelete = $0 }
                        }
                    }
                    .padding(.top, 8)
                }
                .padding(12)
                .background(GlassGuardPalette.surface, in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private var dataLibrary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Data collection").font(.headline).accessibilityAddTraits(.isHeader)
            if store.sessions.isEmpty {
                Text("Choose Record only in the Stream tab to capture training data.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(store.sessions) { session in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.log?.place ?? session.dir.lastPathComponent).font(.subheadline.weight(.semibold))
                        Text(sessionDetails(session)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { shareURL = DataSessions.zip(session.dir) } label: {
                        Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Export session ZIP")
                    Button(role: .destructive) { pendingSessionDelete = session } label: {
                        Image(systemName: "trash").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Delete session")
                }
                .buttonStyle(.plain)
                .padding(10)
                .background(GlassGuardPalette.surface, in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private func sessionDetails(_ s: DataSessionItem) -> String {
        let length = s.log?.duration_s.map { String(format: "%d:%02d", Int($0) / 60, Int($0) % 60) } ?? "…"
        let size = ByteCountFormatter.string(fromByteCount: Int64(s.bytes), countStyle: .file)
        let who = s.log.map { "\($0.wearer)" + ($0.people_in_clip.isEmpty ? "" : " · with \($0.people_in_clip.joined(separator: ", "))") } ?? ""
        return "\(s.log?.date ?? "") · \(who) · \(length) · \(size) · deleted in \(s.daysLeft) d"
    }

    private func libraryIntro(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title)
                .foregroundStyle(GlassGuardPalette.purple)
                .frame(width: 68, height: 68)
                .background(GlassGuardPalette.purple.opacity(0.16), in: RoundedRectangle(cornerRadius: 16))
                .accessibilityHidden(true)
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private var laptopLibrary: some View {
        VStack(alignment: .leading, spacing: 18) {
            libraryIntro(icon: "laptopcomputer", title: "Laptop recordings",
                         detail: "Streams captured on your laptop are stored on that computer.")

            VStack(alignment: .leading, spacing: 12) {
                Text("Access your recordings").font(.headline)
                Text("Open Recordings in the GlassGuard desktop dashboard to view and export either version.")
                    .font(.subheadline)
                Divider()
                Label {
                    Text("Protected recording")
                } icon: {
                    Image(systemName: "checkmark.shield").foregroundStyle(GlassGuardPalette.protected)
                }
                Label("Original recording", systemImage: "film")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(GlassGuardPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        }
    }
}

private struct RecordingSessionCard: View {
    let session: RecordingSession
    let onDelete: (RecordingVersion) -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "video")
                        .foregroundStyle(GlassGuardPalette.purple)
                        .frame(width: 44, height: 44)
                        .background(GlassGuardPalette.purple.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.created.formatted(.dateTime.month(.wide).day().hour().minute()))
                            .font(.subheadline.weight(.semibold))
                        Text("\(session.duration) · \(session.versions.map(\.title).joined(separator: " / "))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            if expanded {
                ForEach(session.versions) { version in
                    Divider()
                    versionRow(version)
                }
            }
        }
        .padding(12)
        .background(GlassGuardPalette.surface, in: RoundedRectangle(cornerRadius: 14))
    }

    private func versionRow(_ version: RecordingVersion) -> some View {
        HStack(spacing: 9) {
            Image(systemName: version.icon)
                .foregroundStyle(version.isProtected ? GlassGuardPalette.protected : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(version.title).font(.subheadline)
                Text((version.isProtected ? "Blurred" : "Unblurred") + " · "
                     + ByteCountFormatter.string(fromByteCount: Int64(version.item.bytes), countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            ShareLink(item: version.item.url) {
                Image(systemName: "square.and.arrow.down")
                    .frame(width: 44, height: 44)
                    .background(GlassGuardPalette.purple.opacity(0.16), in: RoundedRectangle(cornerRadius: 9))
            }
            .accessibilityLabel("Export \(version.title)")
            Button(role: .destructive) { onDelete(version) } label: {
                Image(systemName: "trash").frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Delete \(version.title)")
        }
    }
}


/// Wraps a URL so it can drive a .sheet(item:).
struct ShareItem: Identifiable {
    let url: URL
    var id: URL { url }
}
