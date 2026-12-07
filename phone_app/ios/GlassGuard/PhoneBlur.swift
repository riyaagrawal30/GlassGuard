// Blurring on the phone: the phone's version of pipeline/pipeline.py. Owner: Aryan.
//
// In plain words: for every camera frame,
//   1. find what to hide with Apple's built-in detectors (Vision, part of iOS):
//        People -> faces (except recognized guests)
//        Text   -> our trained models find license plates, street signs and building names
//                  (SignFinder.swift), plus the pretrained plate detector (PlateDetector.swift)
//                  and the careful text reader for building names the model misses (every 0.6 s);
//                  no other text is blurred. Without the sign model files it
//                  falls back to reading every line and keeping only those (SensitiveText.swift)
//   2. blur those boxes (mosaic + soft blur, like pipeline/blur.py), and KEEP blurring each one
//      for half a second after it was last seen, so a frame where the detector misses (a turn
//      of the head, motion blur) doesn't flash the face or sign unblurred,
//   3. FAIL CLOSED: if detection errors or takes longer than the budget, the WHOLE frame is
//      blurred instead, so nothing private slips through on a slow frame.
// Viewers (Twitch) and the blurred recording only ever get this output.
//
// Guests: when guests were scanned, each face is also checked against their faceprints
// (GuestRecognition.swift). Only a face recognized in two frames in a row is left clear; everything in
// doubt stays blurred.
//
// This is a stand-in: the team's own detectors (detectors/*.py) run on the laptop. Converted
// to Apple's model format (Core ML) they can replace Vision here.

import CoreImage
import CoreML
import CoreVideo
import QuartzCore
import Vision

final class PhoneBlurPipeline {
    struct Output {
        let buffer: CVPixelBuffer
        let image: CIImage
        let status: String      // "ok", or why the whole frame was blurred: "late" / "error"
        let found: Int          // boxes detected in this frame
        let boxes: Int          // boxes blurred (found now + still held from the last half second)
        let guestsShown: Int    // faces recognized as guests and left clear
        let ms: Double
    }

    // What to hide, set from the Hide buttons (read on the camera queue).
    var hideFaces = true
    var hideText = true

    /// A frame whose detection takes longer than this is fully blurred (like the laptop's budget).
    let budgetMs = 150.0
    private let offline: Bool

    init(offline: Bool = false) {
        self.offline = offline
    }
    /// How long a box keeps being blurred after it was last detected.
    let holdSeconds = 0.5
    /// Extra margin around boxes: Vision's face box covers only the inner face (not hair, ears, chin).
    let faceMargin: CGFloat = 0.30, textMargin: CGFloat = 0.15

    private typealias Region = (box: CGRect, isFace: Bool)
    private var held: [(region: Region, until: CFTimeInterval)] = []
    /// Scanned guests' faceprints (set from the app; read on the camera queue, so behind `lock`).
    private var guests: [GuestPrint] = []
    /// Faces that matched a guest in the previous frame: a face is shown only if it matches again.
    private var lastMatches: [(box: CGRect, number: Int)] = []
    private var lastMatchTime: CFTimeInterval = 0
    private var framesWithGuests = 0
    /// Recent checked faces (similarity to the closest guest, and whether shown), for the developer check.
    private var checked: [(score: Float, shown: Bool)] = []
    var logMatches = false
    /// Keep the lines read in the latest frame and their kind (developer self-test).
    var logText = false
    private(set) var lastLines: [(String, TextKind)] = []
    /// How long each step of a frame took (developer checks; only kept while logText is on).
    private var stageMs: [String: [Double]] = [:]
    private func stage(_ name: String, since t: CFTimeInterval) {
        guard logText else { return }
        let ms = (CACurrentMediaTime() - t) * 1000
        lock.lock(); stageMs[name, default: []].append(ms); lock.unlock()
    }
    /// "step p50/p95 ms" for each step since the last call, then clears them.
    func takeStages() -> String {
        lock.lock(); let all = stageMs; stageMs = [:]; lock.unlock()
        return all.keys.sorted().map { name in
            let v = all[name]!.sorted()
            return "\(name) \(Int(v[v.count / 2]))/\(Int(v[min(v.count - 1, v.count * 95 / 100)]))"
        }.joined(separator: ", ")
    }
    private var loggedError = false
    private var heldFrameSize = CGSize.zero
    private var faceTileIndex = 0
    private var wasRecognizingGuests = false
    private var framesWithFaces = 0, framesWithText = 0

    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private let lock = NSLock()
    private var times: [Double] = []
    private(set) var frames = 0
    private(set) var failClosed = 0

    func process(_ pixels: CVPixelBuffer, presentationTime: TimeInterval? = nil) -> Output? {
        let start = CACurrentMediaTime()
        let image = CIImage(cvPixelBuffer: pixels)
        let extent = image.extent
        let (found, guestBoxes, detected) = detect(pixels, image: image, start: start, time: presentationTime ?? start)
        var status = detected
        if !offline && (CACurrentMediaTime() - start) * 1000 > budgetMs { status = "late" }

        // Hold each box for half a second after it was last seen (forget them if the picture changes size).
        let now = CACurrentMediaTime()
        if extent.size != heldFrameSize { held = []; heldFrameSize = extent.size }
        held.removeAll { $0.until < now }
        // A new detection replaces the held box it overlaps (same face or sign seen again), so each
        // thing is held once instead of piling up a copy per frame.
        for region in found {
            held.removeAll { $0.region.isFace == region.isFace && Self.overlap($0.region.box, region.box) > 0.3 }
        }
        // Clear older blur boxes for confirmed guests before adding this frame's
        // detections, so a nearby face explicitly marked for blur keeps its box.
        for box in guestBoxes {
            held.removeAll { $0.region.isFace && matchesGuestBox(box, $0.region.box) }
        }
        held.append(contentsOf: found.map { (region: $0, until: now + holdSeconds) })
        let boxes = held.map(\.region)

        let blurStart = CACurrentMediaTime()
        let safe = status == "ok" ? blurBoxes(image, boxes) : blurAll(image)
        guard let buffer = render(safe, size: extent.size) else { return nil }
        stage("blur + draw", since: blurStart)
        let ms = (CACurrentMediaTime() - start) * 1000
        record(ms: ms, failed: status != "ok")
        return Output(buffer: buffer, image: safe, status: status, found: found.count, boxes: boxes.count,
                      guestsShown: status == "ok" ? guestBoxes.count : 0, ms: ms)
    }

    /// One frame's detections (with margins): the faces and text to blur, the guests to leave clear,
    /// and "ok", or "error" when a detector failed (the whole frame is then blurred).
    private func detect(_ pixels: CVPixelBuffer, image: CIImage, start: CFTimeInterval,
                        time: TimeInterval) -> (found: [Region], guests: [CGRect], status: String) {
        let extent = image.extent
        var found: [Region] = []
        var status = "ok"

        lock.lock(); let guests = self.guests; lock.unlock()
        let recognizer = FaceRecognizer.shared
        let recognize = hideFaces && !guests.isEmpty && recognizer.available
        if recognize != wasRecognizingGuests {
            // Clear boxes from the previous detector mode before applying guest exemptions.
            held.removeAll { $0.region.isFace }
            lastMatches = []
            wasRecognizingGuests = recognize
        }
        // With guests, also find the eyes, nose and mouth (needed to recognize a face).
        let faceMarks = VNDetectFaceLandmarksRequest(), faceRects = VNDetectFaceRectanglesRequest()
        let faces: VNRequest = recognize ? faceMarks : faceRects
        // Read the text (not just find it), so only plates, street signs and building names are blurred.
        // "Fast" reading keeps up with 30 fps; corrections are off because plates aren't words.
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = offline ? .accurate : .fast
        text.usesLanguageCorrection = false
        text.minimumTextHeight = 0.012   // small, far-away plates and signs too
        // With the trained sign model, it runs instead of the text reader.
        let signs = hideText ? SignFinder.shared.makeRequest() : nil
        // Imports also look for the demo street's three signs (SignFinder.swift), in the same pass.
        let demo = hideText && offline ? SignFinder.shared.makeDemoRequest() : nil
        importDemo = []
        var guestBoxes: [CGRect] = []
        var requests: [VNRequest] = []
        if hideFaces { requests.append(faces) }
        if hideText { requests.append(signs ?? text) }
        if let demo { requests.append(demo) }
        if !requests.isEmpty {
            do {
                try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform(requests)
                stage(signs != nil ? "signs + faces" : "read + faces", since: start)
                // Vision's boxes are 0-1, origin bottom-left, which matches Core Image's coordinates.
                func rects(_ obs: [VNDetectedObjectObservation], margin: CGFloat) -> [CGRect] {
                    obs.map {
                        let r = VNImageRectForNormalizedRect($0.boundingBox, Int(extent.width), Int(extent.height))
                        return r.insetBy(dx: -r.width * margin, dy: -r.height * margin)
                    }
                }
                var faceResults = hideFaces ? ((recognize ? faceMarks.results : faceRects.results) ?? []) : []
                importGuesses = []
                if recognize && offline {
                    // An import decides who is a guest per face over the whole clip (ImportBlur.swift), so
                    // here every face is kept, with the guest it looks like in this frame.
                    importGuesses = guessGuests(faceResults, guests: guests, image: image)
                } else if recognize {
                    let (shown, rest) = matchGuests(faceResults, guests: guests, image: image, now: time)
                    guestBoxes = rects(shown, margin: faceMargin)   // same margin as held face boxes, to compare them
                    faceResults = rest
                }
                var faceBoxes = rects(faceResults, margin: faceMargin)
                var textBoxes: [CGRect] = []
                if hideText {
                    let t = CACurrentMediaTime()
                    if let signs {
                        textBoxes = try signBoxes(signs, pixels: pixels, image: image, now: start)
                        stage("sign checker", since: t)
                    } else {
                        textBoxes = try sensitiveText(text.results ?? [], pixels: pixels, image: image, now: start)
                        stage("plates + rules", since: t)
                    }
                }
                if let demo {
                    importDemo = SignFinder.shared.demoSigns(from: demo, image: image)
                        .map { $0.box.insetBy(dx: -$0.box.width * textMargin, dy: -$0.box.height * textMargin) }
                    if logText, !importDemo.isEmpty { print("[GlassGuard] demo signs: \(importDemo.count) at \(String(format: "%.2f", time)) s") }
                }
                if hideFaces {
                    // Prefer the full-frame observations, which also carry guest identity.
                    let tileStart = CACurrentMediaTime()
                    for _ in 0..<(offline ? 6 : 2) {
                        // Leave time for rendering and avoid a second crop on slow frames.
                        guard offline || (CACurrentMediaTime() - start) * 1000 < budgetMs / 2 else { break }
                        let candidates = try detectFacesInNextTile(image)
                        for candidate in candidates {
                            // (In an import the whole-frame faces include the guests, so a piece of one, such as
                            // the nose and mouth, is that face too and not a new one.)
                            if !faceBoxes.contains(where: { Self.overlap($0, candidate) > 0.5 }),
                               !guestBoxes.contains(where: { matchesGuestBox($0, candidate) }),
                               !(offline && faceBoxes.contains(where: { matchesGuestBox($0, candidate) })) {
                                faceBoxes.append(candidate)
                            }
                        }
                    }
                    stage("face tiles", since: tileStart)
                }
                found = faceBoxes.map { ($0, true) } + textBoxes.map { ($0, false) }
                lock.lock()
                if !faceBoxes.isEmpty || !guestBoxes.isEmpty { framesWithFaces += 1 }
                if !textBoxes.isEmpty { framesWithText += 1 }
                if !guestBoxes.isEmpty { framesWithGuests += 1 }
                lock.unlock()
            } catch {
                status = "error"
                guestBoxes = []
                if offline { lastMatches = [] }
                if !loggedError { loggedError = true; print("[GlassGuard] blur: detector error: \(error)") }
            }
        }
        return (found, guestBoxes, status)
    }

    /// For an imported video (ImportBlur.swift): one frame's detections at `time` (seconds into the
    /// video), with nothing held or followed: the import joins the frames up itself, looking both ways.
    /// Every face is listed (guests too), with the guest it looks like in this frame, if any.
    func findings(_ pixels: CVPixelBuffer, time: TimeInterval) -> ImportBlur.Frame {
        let image = CIImage(cvPixelBuffer: pixels)
        let (found, _, status) = detect(pixels, image: image, start: CACurrentMediaTime(), time: time)
        let faces = found.filter(\.isFace).map(\.box)
        let guesses = (0..<faces.count).map { $0 < importGuesses.count ? importGuesses[$0] : (guest: nil, checked: false) }
        return ImportBlur.Frame(time: time, size: image.extent.size, faces: faces,
                                faceGuest: guesses.map(\.guest), faceChecked: guesses.map(\.checked),
                                text: found.filter { !$0.isFace }.map(\.box), demo: importDemo, failed: status != "ok")
    }

    /// Imports: the demo street's signs found in the last frame (with margin).
    private var importDemo: [CGRect] = []

    /// Imports: for each whole-frame face of the last frame, the guest it matched (nil: none) and
    /// whether it could be checked at all (big enough, one of the 4 biggest, a faceprint made).
    private var importGuesses: [(guest: Int?, checked: Bool)] = []

    /// Imports: the guest each face looks like in this frame (same bar as live), with no "two frames in
    /// a row" rule: the import looks at the face's whole time in the clip instead.
    private func guessGuests(_ faces: [VNFaceObservation], guests: [GuestPrint], image: CIImage) -> [(guest: Int?, checked: Bool)] {
        let biggest = Set(faces.sorted { $0.boundingBox.width > $1.boundingBox.width }.prefix(4).map(\.uuid))
        return faces.map { face in
            guard biggest.contains(face.uuid), let faceprint = FaceRecognizer.shared.faceprint(of: face, in: image),
                  let best = FaceRecognizer.bestMatch(faceprint, among: guests) else { return (nil, false) }
            let faceWidth = face.boundingBox.width * image.extent.width
            return (best.score >= FaceRecognizer.matchThreshold(faceWidth: faceWidth) ? best.number : nil, true)
        }
    }

    /// An imported frame (at the origin) with these boxes blurred, or all of it when `failed`.
    func blurred(_ image: CIImage, faces: [CGRect], text: [CGRect], failed: Bool) -> CIImage {
        failed ? blurAll(image) : blurBoxes(image, faces.map { ($0, true) } + text.map { ($0, false) })
    }

    func matchesGuestBox(_ guest: CGRect, _ candidate: CGRect) -> Bool {
        // Compare the face itself, excluding the margin added for rendering.
        // A small background face can sit inside a nearby guest's padded box.
        let marginFraction = faceMargin / (1 + 2 * faceMargin)
        let guestFace = guest.insetBy(dx: guest.width * marginFraction, dy: guest.height * marginFraction)
        let candidateFace = candidate.insetBy(dx: candidate.width * marginFraction, dy: candidate.height * marginFraction)
        // A crop that cuts through the guest's face can find part of it (nose and mouth) as a
        // smaller "face": that box sits inside the guest's face, so it's the guest, not a stranger.
        // (Anyone else whose face centre is inside the guest's face is hidden behind it anyway.)
        if guestFace.contains(CGPoint(x: candidateFace.midX, y: candidateFace.midY)) { return true }
        return Self.overlap(guestFace, candidateFace) > 0.4
    }

    /// Rotate through six overlapping crops so small faces around the frame get a closer pass.
    private func detectFacesInNextTile(_ image: CIImage) throws -> [CGRect] {
        let extent = image.extent
        let width = floor(extent.width * 0.45), height = floor(extent.height * 0.60)
        let x = extent.minX + floor(CGFloat(faceTileIndex % 3) * (extent.width - width) / 2)
        let y = faceTileIndex / 3 == 0 ? extent.minY : extent.maxY - height
        faceTileIndex = (faceTileIndex + 1) % 6
        let tile = CGRect(x: x, y: y, width: width, height: height)
        let crop = image.cropped(to: tile).transformed(by: CGAffineTransform(translationX: -x, y: -y))
        let request = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(ciImage: crop, orientation: .up).perform([request])
        return (request.results ?? []).map { observation in
            let box = VNImageRectForNormalizedRect(observation.boundingBox, Int(width), Int(height))
                .offsetBy(dx: x, dy: y)
            return box.insetBy(dx: -box.width * faceMargin, dy: -box.height * faceMargin)
        }
    }

    // MARK: - Text: plates, street signs, building names

    /// The trained models' boxes to blur (with margin): every sign the detector found, unless the
    /// checker is sure it's something else (SignFinder.swift), plus two second opinions: the
    /// pretrained plate detector, and the careful reader for building names (lettering the sign
    /// model doesn't know, like white letters on a library's glass door).
    private func signBoxes(_ request: VNCoreMLRequest, pixels: CVPixelBuffer, image: CIImage,
                           now: CFTimeInterval) throws -> [CGRect] {
        let found = try SignFinder.shared.signs(from: request, image: image)
        // The pretrained plate detector (PlateDetector.swift) runs too: it's better at plates than our
        // model, especially close up. If it fails, the frame is fully blurred (fail closed).
        guard let plates = PlateDetector.shared.plates(in: image) else { throw DetectorFailed() }
        if logText {
            let kinds: [String: TextKind] = ["plate": .plate, "street_sign": .streetSign, "building_sign": .buildingName]
            let lines = found.map { f -> (String, TextKind) in
                ("[\(f.kind) \(String(format: "%.2f", f.score)), checker: \(f.checkerSaid ?? "not run")]",
                 f.blur ? (kinds[f.kind] ?? .plate) : .other)
            } + plates.map { _ in ("[plate detector]", TextKind.plate) }
            lock.lock()
            lastLines = lines
            lastPlates = found.filter { $0.kind == "plate" }.count + plates.count
            lock.unlock()
        }
        let detected = (found.filter(\.blur).map(\.box) + plates)
            .map { $0.insetBy(dx: -$0.width * textMargin, dy: -$0.height * textMargin) }
        // Building names read by the careful reader: every 0.6 s alongside; in an imported video, on
        // every frame (there's time). An import's boxes are joined up across frames by ImportBlur.swift,
        // not followed here.
        let size = image.extent.size
        if offline {
            return detected + carefulQueue.sync { carefulBoxes(pixels, size: size, buildingNamesOnly: true).boxes }
        }
        lock.lock()
        let reading = careful
        let start = !carefulBusy && now - lastCarefulStart >= carefulEvery
        if start { carefulBusy = true; lastCarefulStart = now }
        lock.unlock()
        if start { readCarefully(pixels, size: size, buildingNamesOnly: true) }
        if !followTextOn {   // the old way (developer comparison): every box as found, readings last 1 s
            return detected + (reading.size == size && reading.until >= now ? reading.boxes : [])
        }
        return followText(pixels, size: size, detected: detected, reading: reading, now: now)
    }

    struct DetectorFailed: Error {}

    // MARK: - Steady text boxes: two sightings to start, then followed

    /// A plate, sign or building name being blurred, followed from frame to frame by Vision's object
    /// tracker (like a moving face) so the box stays put on it between detections.
    private struct FollowedText {
        var request: VNTrackObjectRequest
        var box: CGRect                   // pixels, origin bottom-left
        var confirmed: CFTimeInterval     // when a detection or reading last saw it
        var lasts: CFTimeInterval         // how long it stays without being seen again
        var lostSince: CFTimeInterval?    // when the tracker lost it (the box then stays where it was)
    }
    /// The tracker's confidence dips on blurry or noisy frames while the sign is still there, so a lost
    /// box stays where it was last seen (the tracker restarts there) and a plate or sign box is dropped
    /// only if it stays lost this long.
    let lostFor: CFTimeInterval = 1.0
    private var followed: [FollowedText] = []
    /// Boxes seen once and waiting for a second sighting (a box seen in only one frame is never blurred).
    private var sightings: [(box: CGRect, seen: CFTimeInterval)] = []
    private var follower = VNSequenceRequestHandler()
    /// Trackers no longer needed: run once more with isLastFrame so Vision frees them (Vision keeps a
    /// tracker's state until then, and too many get the app stopped).
    private var retiring: [VNTrackObjectRequest] = []
    private var followedSize = CGSize.zero
    private var followedStamp = 0
    /// A new box starts being blurred when it's seen again within this time (about 2 frames at 30 fps,
    /// with room for one missed frame). A real sign starts 1 frame (~33 ms) later; a one-frame stray never shows.
    let secondSighting: CFTimeInterval = 0.3
    /// How long a followed box stays without being detected again: plates and signs from the models
    /// (found most frames), and building names from the careful reader (which misses often: screen
    /// shimmer, motion). The tracker drops a box sooner if its sign leaves the picture.
    let modelBoxLasts: CFTimeInterval = 1.0, readNameLasts: CFTimeInterval = 8
    let maxFollowed = 8
    /// Off only in the developer follow check, to compare with the old behaviour.
    var followTextOn = true

    /// Developer follow check: careful readings so far, and how many found a building name.
    private(set) var carefulReadings = 0, carefulReadingsWithNames = 0
    /// Developer follow check: where the followed boxes are now, and boxes seen only once (not blurred).
    var followedBoxes: [CGRect] { followed.map(\.box) }
    private(set) var seenOnce = 0, lostByTracker = 0, timedOut = 0

    private static func observation(_ box: CGRect, size: CGSize) -> VNDetectedObjectObservation {
        VNDetectedObjectObservation(boundingBox: VNNormalizedRectForImageRect(box, Int(size.width), Int(size.height)))
    }
    private static func tracker(for box: CGRect, size: CGSize) -> VNTrackObjectRequest {
        let request = VNTrackObjectRequest(detectedObjectObservation: observation(box, size: size))
        request.trackingLevel = .accurate
        return request
    }
    /// Puts a followed box exactly where it was just detected (same tracker, new starting point).
    private func reaim(_ i: Int, at box: CGRect, size: CGSize) {
        followed[i].request.inputObservation = Self.observation(box, size: size)
        followed[i].box = box
        followed[i].lostSince = nil
    }

    /// The text boxes to blur in this frame:
    ///   1. every followed box is moved along with what it's on (dropped if the tracker loses it);
    ///   2. a detection on a followed box re-confirms it and puts it exactly where it was detected;
    ///   3. a new detection is blurred only from its second sighting on, then followed;
    ///   4. a new reading's building names are followed at once (reading is already careful), and any
    ///      text it read on a followed name re-confirms it (even misread: "MEMORIAL LIBRAR");
    ///   5. a box not seen again for `modelBoxLasts` / `readNameLasts` is dropped.
    private func followText(_ pixels: CVPixelBuffer, size: CGSize, detected: [CGRect],
                            reading: (boxes: [CGRect], until: CFTimeInterval, size: CGSize, lines: [CGRect], stamp: Int),
                            now: CFTimeInterval) -> [CGRect] {
        if size != followedSize {
            followed = []; sightings = []; retiring = []; follower = VNSequenceRequestHandler(); followedSize = size
        }
        let full = CGRect(origin: .zero, size: size)
        func usable(_ box: CGRect) -> CGRect? {
            let b = box.intersection(full)
            return b.isNull || b.width < 8 || b.height < 8 ? nil : b
        }
        func same(_ a: CGRect, _ b: CGRect) -> Bool {
            Self.overlap(a, b) > 0.2 || a.contains(CGPoint(x: b.midX, y: b.midY)) || b.contains(CGPoint(x: a.midX, y: a.midY))
        }
        // 1. Move followed boxes.
        for request in retiring { request.isLastFrame = true }
        if !followed.isEmpty || !retiring.isEmpty {
            try? follower.perform(followed.map(\.request) + retiring, on: pixels, orientation: .up)
            retiring = []
            followed = followed.compactMap { item in
                var moved = item
                guard let seen = item.request.results?.first as? VNDetectedObjectObservation, seen.confidence >= 0.3 else {
                    let since = item.lostSince ?? now
                    // Gone for a second: the sign left the picture. A building name the reader found stays
                    // until no reading sees text there for `readNameLasts` (readings miss it often).
                    if item.lasts != readNameLasts && now - since > lostFor {
                        retiring.append(item.request)
                        lostByTracker += 1
                        return nil
                    }
                    moved.lostSince = since
                    item.request.inputObservation = Self.observation(item.box, size: size)   // restart where it was
                    return moved
                }
                moved.lostSince = nil
                item.request.inputObservation = seen
                moved.box = VNImageRectForNormalizedRect(seen.boundingBox, Int(size.width), Int(size.height))
                return moved
            }
        }
        var extra: [CGRect] = []   // confirmed boxes with no free tracker: blurred anyway (fail closed)
        // 2 + 3. This frame's detections.
        sightings.removeAll { now - $0.seen > secondSighting }
        for raw in detected {
            guard let box = usable(raw) else { continue }
            if let i = followed.firstIndex(where: { same($0.box, box) }) {
                reaim(i, at: box, size: size)
                followed[i].confirmed = now
                followed[i].lasts = max(followed[i].lasts, modelBoxLasts)
            } else if let j = sightings.firstIndex(where: { same($0.box, box) }) {
                sightings.remove(at: j)
                if followed.count < maxFollowed {
                    followed.append(FollowedText(request: Self.tracker(for: box, size: size), box: box, confirmed: now, lasts: modelBoxLasts))
                } else {
                    extra.append(box)
                }
            } else {
                sightings.append((box, now))
                seenOnce += 1
            }
        }
        // 4. A new careful reading.
        if reading.size == size && reading.stamp != followedStamp {
            followedStamp = reading.stamp
            for i in followed.indices where followed[i].lasts == readNameLasts
                && reading.lines.contains(where: { $0.intersects(followed[i].box) }) {
                followed[i].confirmed = now
            }
            for raw in reading.boxes {
                guard let box = usable(raw) else { continue }
                if let i = followed.firstIndex(where: { same($0.box, box) }) {
                    followed[i].confirmed = now
                    followed[i].lasts = readNameLasts
                    if box.width * box.height > followed[i].box.width * followed[i].box.height {   // the whole sign
                        reaim(i, at: box, size: size)
                    }
                } else if followed.count < maxFollowed {
                    followed.append(FollowedText(request: Self.tracker(for: box, size: size), box: box, confirmed: now, lasts: readNameLasts))
                } else {
                    extra.append(box)
                }
            }
        }
        // 5. Forget what hasn't been seen for a while.
        retiring += followed.filter { now - $0.confirmed > $0.lasts }.map(\.request)
        timedOut += followed.filter { now - $0.confirmed > $0.lasts }.count
        followed.removeAll { now - $0.confirmed > $0.lasts }
        return followed.map(\.box) + extra
    }

    /// The careful reader starts at most this often, and its boxes last `carefulHold`, so there's
    /// no gap between readings. Apple's text reader does one reading at a time, so the frame
    /// after a careful start waits for it (~70 ms instead of ~15 ms): back to back it slowed
    /// every frame, at 0.6 s it costs about one late frame in 18.
    let carefulEvery = 0.6
    let carefulHold = 1.0
    private let carefulQueue = DispatchQueue(label: "glassguard.careful-text", qos: .utility)
    private var carefulBusy = false
    private var lastCarefulStart: CFTimeInterval = 0
    /// Made once and reused (only on carefulQueue): setting one up each time stalled a frame.
    private lazy var carefulRequest: VNRecognizeTextRequest = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.012
        Self.useCPU(request)
        return request
    }()
    /// The latest careful reading: its sensitive boxes, how long they count, the frame size, every
    /// line it read (to re-confirm followed names), and a count that goes up with each reading.
    private var careful: (boxes: [CGRect], until: CFTimeInterval, size: CGSize, lines: [CGRect], stamp: Int) = ([], 0, .zero, [], 0)
    private(set) var lastPlates = 0

    /// The boxes (with margin) of the text to blur in this frame, from three sources:
    ///   1. this frame's fast reading, judged by SensitiveText (with split lines joined), plus any
    ///      line read in a spot that's still blurred (so a misread doesn't unblur it),
    ///   2. the plate detector (finds plates by their look, readable or not),
    ///   3. the latest careful reading, run alongside every 0.6 s (~60 ms a pass, on the CPU): it
    ///      reads signs the fast reader garbles ("Schuster 8fvd").
    /// Throws if the plate detector fails, so the frame is fully blurred (fail closed).
    private func sensitiveText(_ observations: [VNRecognizedTextObservation], pixels: CVPixelBuffer,
                               image: CIImage, now: CFTimeInterval) throws -> [CGRect] {
        let extent = image.extent
        func pad(_ r: CGRect, _ margin: CGFloat) -> CGRect { r.insetBy(dx: -r.width * margin, dy: -r.height * margin) }
        let read = observations.map {
            SensitiveText.Line(text: $0.topCandidates(1).first?.string ?? "",
                               box: VNImageRectForNormalizedRect($0.boundingBox, Int(extent.width), Int(extent.height)))
        }
        var kinds = SensitiveText.classify(lines: read)
        let stillHeld = held.filter { !$0.region.isFace && $0.until >= now }.map { $0.region.box }
        var boxes: [CGRect] = []
        for i in read.indices {
            let padded = pad(read[i].box, textMargin)
            if !kinds[i].hide, stillHeld.contains(where: { Self.overlap($0, padded) > 0.3 }) { kinds[i] = .seenBefore }
            if kinds[i].hide { boxes.append(padded) }
        }

        guard let plates = PlateDetector.shared.plates(in: image) else { throw DetectorFailed() }
        boxes += plates.map { pad($0, textMargin) }
        if offline { return boxes }

        lock.lock()
        if careful.size == extent.size && careful.until >= now { boxes += careful.boxes }
        let start = !carefulBusy && now - lastCarefulStart >= carefulEvery
        if start { carefulBusy = true; lastCarefulStart = now }
        lastPlates = plates.count
        if logText { lastLines = zip(read, kinds).map { ($0.text, $1) } + plates.map { _ in ("[plate detector]", TextKind.plate) } }
        lock.unlock()
        if start { readCarefully(pixels, size: extent.size) }
        return boxes
    }

    /// Runs a Vision request on the CPU only. The careful reader uses this so it leaves the
    /// Neural Engine and GPU to the frame's own steps (face finder, plate detector).
    static func useCPU(_ request: VNRequest) {
        guard let stages = try? request.supportedComputeStageDevices else { return }
        for (stage, devices) in stages {
            if let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) {
                request.setComputeDevice(cpu, for: stage)
            }
        }
    }

    /// One careful reading of a frame on its own thread; its sensitive boxes are used by the
    /// following frames for `carefulHold` (and from then on stay blurred while seen, via `held`).
    /// `buildingNamesOnly`: with the trained sign model, reading only adds building names (and the
    /// rest of their sign); plates and street signs come from the models.
    private func readCarefully(_ pixels: CVPixelBuffer, size: CGSize, buildingNamesOnly: Bool = false) {
        carefulQueue.async { [weak self] in
            guard let self else { return }
            let (boxes, lines) = self.carefulBoxes(pixels, size: size, buildingNamesOnly: buildingNamesOnly)
            self.lock.lock()
            self.careful = (boxes, CACurrentMediaTime() + self.carefulHold, size, lines, self.careful.stamp + 1)
            self.carefulReadings += 1   // (developer follow check)
            if !boxes.isEmpty { self.carefulReadingsWithNames += 1 }
            self.carefulBusy = false
            self.lock.unlock()
        }
    }

    /// One careful reading: the boxes (padded) of its sensitive lines, and every line it read.
    /// For building names, the lines of one sign are joined into one box. Only on carefulQueue.
    private func carefulBoxes(_ pixels: CVPixelBuffer, size: CGSize, buildingNamesOnly: Bool) -> (boxes: [CGRect], lines: [CGRect]) {
        let request = carefulRequest
        guard (try? VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])) != nil else { return ([], []) }
        let read = (request.results ?? []).map {
            SensitiveText.Line(text: $0.topCandidates(1).first?.string ?? "",
                               box: VNImageRectForNormalizedRect($0.boundingBox, Int(size.width), Int(size.height)))
        }
        let picked = buildingNamesOnly ? SensitiveText.buildingNameLines(read)
                                       : zip(read.indices, SensitiveText.classify(lines: read)).filter { $0.1.hide }.map(\.0)
        let padded = picked.map { read[$0].box.insetBy(dx: -read[$0].box.width * textMargin, dy: -read[$0].box.height * textMargin) }
        return (buildingNamesOnly ? Self.joinSigns(padded) : padded, read.map(\.box))
    }

    /// Joins boxes that touch or nearly touch (lines of one sign) into one box per sign.
    static func joinSigns(_ boxes: [CGRect]) -> [CGRect] {
        var signs: [CGRect] = []
        for box in boxes {
            var joined = box
            while let i = signs.firstIndex(where: { $0.insetBy(dx: -joined.height * 0.5, dy: -joined.height * 0.5).intersects(joined) }) {
                joined = joined.union(signs.remove(at: i))
            }
            signs.append(joined)
        }
        return signs
    }

    // MARK: - Guests

    /// The guests to leave unblurred (empty = blur every face).
    func setGuests(_ list: [GuestPrint]) {
        lock.lock(); guests = list; lock.unlock()
    }

    /// Splits the faces into guests to show and faces to blur. A face is shown only if it matches a
    /// guest now AND matched the same guest at the same place in the previous frame (a one-frame
    /// lookalike stays blurred). At most the 4 biggest faces are checked; the rest are blurred.
    private func matchGuests(_ faces: [VNFaceObservation], guests: [GuestPrint], image: CIImage,
                             now: CFTimeInterval) -> (show: [VNFaceObservation], blur: [VNFaceObservation]) {
        // A repeated or out-of-order export frame cannot confirm a guest match.
        let elapsed = now - lastMatchTime
        if !(elapsed > 0 && elapsed <= 0.4) { lastMatches = [] }
        var show: [VNFaceObservation] = [], blur: [VNFaceObservation] = [], matches: [(box: CGRect, number: Int)] = []
        let biggest = Set(faces.sorted { $0.boundingBox.width > $1.boundingBox.width }.prefix(4).map(\.uuid))
        for face in faces {
            guard biggest.contains(face.uuid), let faceprint = FaceRecognizer.shared.faceprint(of: face, in: image),
                  let best = FaceRecognizer.bestMatch(faceprint, among: guests) else { blur.append(face); continue }
            let seenBefore = lastMatches.contains { $0.number == best.number && Self.overlap($0.box, face.boundingBox) > 0.3 }
            let faceWidth = face.boundingBox.width * image.extent.width
            let qualifies = best.score >= FaceRecognizer.matchThreshold(faceWidth: faceWidth)
            let shown = qualifies && seenBefore
            if logMatches { lock.lock(); checked.append((best.score, shown)); lock.unlock() }
            if qualifies { matches.append((face.boundingBox, best.number)) }
            if shown { show.append(face) } else { blur.append(face) }
        }
        lastMatches = matches
        lastMatchTime = now
        return (show, blur)
    }

    /// The faces checked since the last call (developer check), then clears the list.
    func takeChecked() -> [(score: Float, shown: Bool)] {
        lock.lock(); defer { checked = []; lock.unlock() }
        return checked
    }

    /// Median and slowest-5% processing time, frames, fully blurred frames, and how many frames had
    /// a face / text found.
    func stats() -> (p50: Double, p95: Double, frames: Int, failClosed: Int, withFaces: Int, withText: Int, withGuests: Int) {
        lock.lock(); defer { lock.unlock() }
        let sorted = times.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        return (pct(0.5), pct(0.95), frames, failClosed, framesWithFaces, framesWithText, framesWithGuests)
    }

    func resetStats() {
        lock.lock(); times = []; frames = 0; failClosed = 0; framesWithFaces = 0; framesWithText = 0; framesWithGuests = 0
        lock.unlock()
    }

    /// How much two boxes overlap: shared area / combined area (0 = apart, 1 = the same box).
    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let shared = i.width * i.height
        return shared / (a.width * a.height + b.width * b.height - shared)
    }

    // MARK: - Blurring (mosaic + soft blur, like pipeline/blur.py)

    private func blurBoxes(_ image: CIImage, _ boxes: [Region]) -> CIImage {
        var out = image
        for (box, isFace) in boxes {
            let padded = box.intersection(image.extent)   // margins were added when detected
            guard !padded.isEmpty else { continue }
            let tile = max(8, min(padded.width, padded.height) / 6)   // ~6 tiles across the short side
            let mosaic = image.clampedToExtent()
                .applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: tile,
                                                            kCIInputCenterKey: CIVector(x: padded.midX, y: padded.midY)])
                .applyingGaussianBlur(sigma: Double(tile) / 3)
                .cropped(to: padded)
            if isFace {
                // The solid core covers the corners of Vision's original face box.
                // Feather only the extra margin and keep the ellipse centered at frame edges.
                guard let gradient = CIFilter(name: "CIRadialGradient", parameters: [
                    kCIInputCenterKey: CIVector(x: 0, y: 0),
                    "inputRadius0": 0.90,
                    "inputRadius1": 1.0,
                    "inputColor0": CIColor(red: 1, green: 1, blue: 1),
                    "inputColor1": CIColor(red: 0, green: 0, blue: 0),
                ])?.outputImage else {
                    out = mosaic.composited(over: out)
                    continue
                }
                let mask = gradient.transformed(by: CGAffineTransform(a: box.width / 2, b: 0, c: 0,
                                                   d: box.height / 2, tx: box.midX, ty: box.midY))
                .cropped(to: padded)
                let blended = mosaic.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: out.cropped(to: padded),
                    kCIInputMaskImageKey: mask,
                ]).cropped(to: padded)
                out = blended.composited(over: out)
            } else {
                out = mosaic.composited(over: out)
            }
        }
        return out
    }

    /// The fail-closed frame: the whole picture as a very coarse mosaic.
    private func blurAll(_ image: CIImage) -> CIImage {
        let tile = min(image.extent.width, image.extent.height) / 6
        return image.clampedToExtent()
            .applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: tile])
            .applyingGaussianBlur(sigma: 24)
            .cropped(to: image.extent)
    }

    // MARK: - Output frames

    private func render(_ image: CIImage, size: CGSize) -> CVPixelBuffer? {
        if pool == nil || poolSize != size {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: Int(size.width),
                                        kCVPixelBufferHeightKey as String: Int(size.height),
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = size
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return nil }
        context.render(image, to: buffer)
        return buffer
    }

    /// A still picture of a blurred frame, for the "What viewers see" preview.
    func picture(_ image: CIImage) -> CGImage? { context.createCGImage(image, from: image.extent) }

    private func record(ms: Double, failed: Bool) {
        lock.lock()
        times.append(ms)
        if times.count > 300 { times.removeFirst(times.count - 300) }
        frames += 1
        if failed { failClosed += 1 }
        lock.unlock()
    }
}
