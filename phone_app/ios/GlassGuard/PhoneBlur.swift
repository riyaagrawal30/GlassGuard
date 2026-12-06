// Blurring on the phone: the phone's version of pipeline/pipeline.py. Owner: Aryan.
//
// In plain words: for every camera frame,
//   1. find what to hide with Apple's built-in detectors (Vision, part of iOS):
//        People -> faces (except recognized guests)
//        Text   -> our trained models find license plates, street signs and building names
//                  (SignFinder.swift), plus the pretrained plate detector (PlateDetector.swift);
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
        // Video composition can request frames out of order.
        if offline { held.removeAll() }
        let image = CIImage(cvPixelBuffer: pixels)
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
        var guestBoxes: [CGRect] = []
        var requests: [VNRequest] = []
        if hideFaces { requests.append(faces) }
        if hideText { requests.append(signs ?? text) }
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
                if recognize {
                    let (shown, rest) = matchGuests(faceResults, guests: guests, image: image, now: presentationTime ?? start)
                    guestBoxes = rects(shown, margin: faceMargin)   // same margin as held face boxes, to compare them
                    faceResults = rest
                }
                var faceBoxes = rects(faceResults, margin: faceMargin)
                var textBoxes: [CGRect] = []
                if hideText {
                    let t = CACurrentMediaTime()
                    if let signs {
                        textBoxes = try signBoxes(signs, image: image)
                        stage("sign checker", since: t)
                    } else {
                        textBoxes = try sensitiveText(text.results ?? [], pixels: pixels, image: image, now: start)
                        stage("plates + rules", since: t)
                    }
                }
                if hideFaces {
                    // Prefer the full-frame observations, which also carry guest identity.
                    let tileStart = CACurrentMediaTime()
                    for _ in 0..<(offline ? 6 : 2) {
                        // Leave time for rendering and avoid a second crop on slow frames.
                        guard offline || (CACurrentMediaTime() - start) * 1000 < budgetMs / 2 else { break }
                        let candidates = try detectFacesInNextTile(image)
                        for candidate in candidates {
                            if !faceBoxes.contains(where: { Self.overlap($0, candidate) > 0.5 }),
                               !guestBoxes.contains(where: { matchesGuestBox($0, candidate) }) {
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

    private func matchesGuestBox(_ guest: CGRect, _ candidate: CGRect) -> Bool {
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
    /// checker is sure it's something else (SignFinder.swift).
    private func signBoxes(_ request: VNCoreMLRequest, image: CIImage) throws -> [CGRect] {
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
        return (found.filter(\.blur).map(\.box) + plates)
            .map { $0.insetBy(dx: -$0.width * textMargin, dy: -$0.height * textMargin) }
    }

    struct DetectorFailed: Error {}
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
    private var careful: (boxes: [CGRect], until: CFTimeInterval, size: CGSize) = ([], 0, .zero)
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
    private func readCarefully(_ pixels: CVPixelBuffer, size: CGSize) {
        carefulQueue.async { [weak self] in
            guard let self else { return }
            let request = self.carefulRequest
            var boxes: [CGRect] = []
            if (try? VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])) != nil {
                let read = (request.results ?? []).map {
                    SensitiveText.Line(text: $0.topCandidates(1).first?.string ?? "",
                                       box: VNImageRectForNormalizedRect($0.boundingBox, Int(size.width), Int(size.height)))
                }
                for (line, kind) in zip(read, SensitiveText.classify(lines: read)) where kind.hide {
                    boxes.append(line.box.insetBy(dx: -line.box.width * self.textMargin, dy: -line.box.height * self.textMargin))
                }
            }
            self.lock.lock()
            self.careful = (boxes, CACurrentMediaTime() + self.carefulHold, size)
            self.carefulBusy = false
            self.lock.unlock()
        }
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
