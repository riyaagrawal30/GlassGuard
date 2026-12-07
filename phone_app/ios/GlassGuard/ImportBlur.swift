// Blurring an imported video (a Meta glasses clip). Owner: Aryan.
//
// In plain words: live, the phone only knows the frames so far. An imported video is all there,
// so it's blurred in three steps that can look both ways in time:
//   1. LOOK: every frame, in order, goes through the same detectors as live (PhoneBlur.swift), with
//      the careful text reader on every frame. Only the boxes are kept (where the faces, plates and
//      signs are), never the pictures.
//   2. JOIN UP: the boxes of one face or sign are linked from frame to frame. A frame where the
//      detectors missed it gets a box between where it was just before and just after, so the blur
//      can't flicker off, and it moves with the sign when the head turns instead of staying put.
//      Each one is also blurred a little before it's first found and after it's last found. A
//      plate or sign box found in only one frame is a stray and isn't blurred (as live).
//   3. BLUR: the video is written out with those boxes blurred. A frame with no result, or whose
//      detectors failed, is blurred completely (fail closed).
// The same video always gives the same result: the models give the same answer for the same
// picture, so importing it again doesn't change anything.

import AVFoundation
import CoreImage

enum ImportBlur {
    /// One frame's boxes: pixels, origin bottom-left (Core Image), margins already added.
    struct Frame {
        let time: Double          // seconds into the video
        let size: CGSize
        var faces: [CGRect]
        var text: [CGRect]        // plates, street signs, building names
        var guests: [CGRect]      // recognized guests, left clear
        var failed: Bool          // a detector failed: the whole frame is blurred
    }

    /// How one kind of box is joined up across frames.
    struct Joining {
        let sightings: Int                  // found in at least this many frames to be blurred
        let gap: Double                     // the longest gap (s) bridged between two sightings
        let before: Double, after: Double   // blurred this long (s) before its first and after its last
    }
    /// Faces: blurred from the first sighting (as live), with a short lead and the live 0.5 s hold.
    static let faces = Joining(sightings: 1, gap: 0.6, before: 0.3, after: 0.5)
    /// Plates and signs: two sightings (no one-frame strays), gaps of up to 1.2 s bridged (a turn of
    /// the head, motion blur), and blurred from half a second before they're first found.
    static let text = Joining(sightings: 2, gap: 1.2, before: 0.5, after: 0.5)
    /// Developer comparison only (-glassguard-follow-check): off = each frame's own boxes, the old way.
    static var joinFrames = true
    /// Developer follow check: the last import's planned boxes.
    static var lastPlan: [Frame] = []

    // MARK: - The whole import

    /// Blurs the video at `input` into a new MP4 (with the original sound). `progress` gets 0-1 while
    /// the frames are looked at; writing the blurred video comes after.
    /// `signsOnly` is for the developer follow check.
    static func export(_ input: URL, guests: [GuestPrint], signsOnly: Bool = false,
                       progress: @escaping (Double) -> Void = { _ in }) async throws -> URL {
        let asset = AVURLAsset(url: input)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard !tracks.isEmpty,
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality),
              session.supportedFileTypes.contains(.mp4) else { throw VideoImportError.unreadable }
        let duration = try await asset.load(.duration).seconds
        let blur = PhoneBlurPipeline(offline: true)
        blur.setGuests(guests)
        if signsOnly { blur.hideFaces = false }

        // 1. Look at every frame, in order. The frames come through the same kind of video composition
        // as the export below, so they're the same size and the same way up.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        output.videoComposition = AVVideoComposition(asset: asset) { $0.finish(with: $0.sourceImage, context: nil) }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw VideoImportError.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? VideoImportError.unreadable }
        var found: [Frame] = []
        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            autoreleasepool {
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
                let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                found.append(blur.findings(pixels, time: t))
                if duration > 0 { progress(min(1, t / duration)) }
            }
        }
        guard reader.status == .completed, !found.isEmpty else { throw reader.error ?? VideoImportError.frameRender }
        progress(1)

        // 2. Join the boxes up across frames.
        let plan = Self.plan(found.sorted { $0.time < $1.time }, isGuest: blur.matchesGuestBox)
        lastPlan = plan
        let joined = plan.filter { !$0.text.isEmpty }.count, own = found.filter { !$0.text.isEmpty }.count
        print("[GlassGuard] import: \(found.count) frames looked at, \(found.filter(\.failed).count) failed; "
              + "plates/signs blurred in \(joined) (found in \(own) on their own)")

        // 3. Write the video out with the planned boxes blurred.
        session.videoComposition = AVVideoComposition(asset: asset) { request in
            let extent = request.sourceImage.extent
            let image = request.sourceImage.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            let out: CIImage
            if let f = frame(at: request.compositionTime.seconds, in: plan),
               f.size.width == extent.width.rounded(), f.size.height == extent.height.rounded() {
                out = blur.blurred(image, faces: f.faces, text: f.text, failed: f.failed)
            } else {
                out = blur.blurred(image, faces: [], text: [], failed: true)   // no result for this frame
            }
            request.finish(with: out.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY)),
                           context: nil)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("GlassGuard Protected.mp4")
        session.outputURL = file
        session.outputFileType = .mp4
        await session.export()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: folder)
            throw session.error ?? VideoImportError.exportFailed
        }
        return file
    }

    /// The planned frame for a time in the video (both passes see the same frame times).
    static func frame(at t: Double, in frames: [Frame]) -> Frame? {
        var low = 0, high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].time < t { low = mid + 1 } else { high = mid }
        }
        let near = [low - 1, low].filter { frames.indices.contains($0) }
            .min { abs(frames[$0].time - t) < abs(frames[$1].time - t) }
        guard let near, abs(frames[near].time - t) <= 0.02 else { return nil }
        return frames[near]
    }

    // MARK: - Joining boxes up across frames

    /// Every frame's boxes after joining up. A filled-in face box is never put on a recognized guest.
    static func plan(_ frames: [Frame], isGuest: (CGRect, CGRect) -> Bool) -> [Frame] {
        guard joinFrames else { return frames }
        let faceBoxes = join(frames, \.faces, faces), textBoxes = join(frames, \.text, text)
        var out = frames
        for i in out.indices {
            out[i].faces = faceBoxes[i].filter { box in !frames[i].guests.contains { isGuest($0, box) } }
            out[i].text = textBoxes[i]
        }
        return out
    }

    /// One face or sign through the video: the frames it was found in, and its box there.
    private struct Track { var points: [(i: Int, box: CGRect)] }

    private static func join(_ frames: [Frame], _ boxes: KeyPath<Frame, [CGRect]>, _ rule: Joining) -> [[CGRect]] {
        var tracks: [Track] = []
        var open: [Int] = []   // tracks last found within `gap`
        for i in frames.indices {
            let t = frames[i].time
            open.removeAll { t - frames[tracks[$0].points.last!.i].time > rule.gap }
            var taken = Set<Int>()
            // Biggest first, each to the track whose expected place it overlaps most.
            for box in merged(frames[i][keyPath: boxes]).sorted(by: { $0.width * $0.height > $1.width * $1.height }) {
                var best: (k: Int, score: CGFloat)?
                for k in open where !taken.contains(k) {
                    let guess = expected(tracks[k], at: t, frames)
                    var score = PhoneBlurPipeline.overlap(guess, box)
                    if score == 0, guess.insetBy(dx: -guess.width * 0.5, dy: -guess.height * 0.5)
                        .contains(CGPoint(x: box.midX, y: box.midY)) { score = 0.01 }
                    if score > (best?.score ?? 0) { best = (k, score) }
                }
                if let best {
                    tracks[best.k].points.append((i, box))
                    taken.insert(best.k)
                } else {
                    tracks.append(Track(points: [(i, box)]))
                    open.append(tracks.count - 1)
                    taken.insert(tracks.count - 1)
                }
            }
        }
        var result = frames.map { _ in [CGRect]() }
        for track in tracks where track.points.count >= rule.sightings {
            fill(track, frames, rule, into: &result)
        }
        return result
    }

    /// Puts a track's boxes into the frames: where it was found, in between (gliding from one
    /// sighting to the next, a little bigger the longer the gap), and before and after (moving on at
    /// its speed, a little bigger the further from a sighting).
    private static func fill(_ track: Track, _ frames: [Frame], _ rule: Joining, into result: inout [[CGRect]]) {
        let full = CGRect(origin: .zero, size: frames[track.points[0].i].size)
        func put(_ i: Int, _ box: CGRect) {
            let b = box.intersection(full)
            if !b.isNull, b.width >= 4, b.height >= 4 { result[i].append(b) }
        }
        for (n, p) in track.points.enumerated() {
            put(p.i, p.box)
            guard n + 1 < track.points.count else { break }
            let q = track.points[n + 1], t0 = frames[p.i].time, t1 = frames[q.i].time
            for j in (p.i + 1)..<q.i {
                let f = (frames[j].time - t0) / max(t1 - t0, 0.001)
                put(j, grow(mix(p.box, q.box, f), by: 0.1 + min(0.2, (t1 - t0) * 0.2)))
            }
        }
        for (end, span, step) in [(track.points.first!, rule.before, -1), (track.points.last!, rule.after, 1)] {
            let v = speed(track, frames, atEnd: step == 1)
            var j = end.i + step
            while frames.indices.contains(j), abs(frames[j].time - frames[end.i].time) <= span {
                let dt = frames[j].time - frames[end.i].time
                put(j, grow(end.box.offsetBy(dx: v.dx * dt, dy: v.dy * dt), by: 0.1 + abs(dt) * 0.4))
                j += step
            }
        }
    }

    /// Where a track's face or sign should be at time `t`: its last box, moved on at its recent speed.
    private static func expected(_ track: Track, at t: Double, _ frames: [Frame]) -> CGRect {
        let last = track.points.last!, v = speed(track, frames, atEnd: true), dt = t - frames[last.i].time
        return last.box.offsetBy(dx: v.dx * dt, dy: v.dy * dt)
    }

    /// Pixels per second over the last (or first) 0.4 s of a track; zero if it was found only once there.
    /// Capped at one frame width (height) a second.
    private static func speed(_ track: Track, _ frames: [Frame], atEnd: Bool) -> CGVector {
        let ends = atEnd ? Array(track.points.reversed()) : track.points
        guard let a = ends.first,
              let b = ends.last(where: { abs(frames[$0.i].time - frames[a.i].time) <= 0.4 }) else { return CGVector(dx: 0, dy: 0) }
        let dt = frames[a.i].time - frames[b.i].time
        guard abs(dt) >= 0.05 else { return CGVector(dx: 0, dy: 0) }
        let size = frames[a.i].size
        func cap(_ v: CGFloat, _ limit: CGFloat) -> CGFloat { max(-limit, min(limit, v)) }
        return CGVector(dx: cap((a.box.midX - b.box.midX) / dt, size.width),
                        dy: cap((a.box.midY - b.box.midY) / dt, size.height))
    }

    /// Boxes of the same thing in one frame (the whole frame and a closer piece both found it) as one.
    static func merged(_ boxes: [CGRect]) -> [CGRect] {
        var out: [CGRect] = []
        for box in boxes {
            var joined = box
            while let k = out.firstIndex(where: {
                PhoneBlurPipeline.overlap($0, joined) > 0.3
                    || $0.contains(CGPoint(x: joined.midX, y: joined.midY)) || joined.contains(CGPoint(x: $0.midX, y: $0.midY))
            }) {
                joined = joined.union(out.remove(at: k))
            }
            out.append(joined)
        }
        return out
    }

    static func mix(_ a: CGRect, _ b: CGRect, _ f: Double) -> CGRect {
        func m(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * f }
        return CGRect(x: m(a.minX, b.minX), y: m(a.minY, b.minY), width: m(a.width, b.width), height: m(a.height, b.height))
    }

    static func grow(_ r: CGRect, by f: Double) -> CGRect { r.insetBy(dx: -r.width * f / 2, dy: -r.height * f / 2) }
}
