// Blurring on the phone: the phone's version of pipeline/pipeline.py. Owner: Aryan.
//
// In plain words: for every camera frame,
//   1. find what to hide with Apple's built-in detectors (Vision, part of iOS):
//        People  -> faces            Text / Plates -> text regions (signs, plate characters)
//   2. blur those boxes (mosaic + soft blur, like pipeline/blur.py), and KEEP blurring each one
//      for half a second after it was last seen, so a frame where the detector misses (a turn
//      of the head, motion blur) doesn't flash the face or sign unblurred,
//   3. FAIL CLOSED: if detection errors or takes longer than the budget, the WHOLE frame is
//      blurred instead, so nothing private slips through on a slow frame.
// Viewers (Twitch) and the blurred recording only ever get this output.
//
// This is a stand-in: the team's own detectors (detectors/*.py) run on the laptop. Converted
// to Apple's model format (Core ML) they can replace Vision here. Screens and location are
// laptop-only for now. Guests aren't unblurred on the phone yet (that needs the face model).

import CoreImage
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
        let ms: Double
    }

    // What to hide, set from the Hide buttons (read on the camera queue).
    var hideFaces = true
    var hideText = true

    /// A frame whose detection takes longer than this is fully blurred (like the laptop's budget).
    let budgetMs = 150.0
    /// How long a box keeps being blurred after it was last detected.
    let holdSeconds = 0.5
    /// Extra margin around boxes: Vision's face box covers only the inner face (not hair, ears, chin).
    let faceMargin: CGFloat = 0.30, textMargin: CGFloat = 0.15

    private var held: [(box: CGRect, until: CFTimeInterval)] = []
    private var loggedError = false
    private var heldFrameSize = CGSize.zero
    private var framesWithFaces = 0, framesWithText = 0

    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private let lock = NSLock()
    private var times: [Double] = []
    private(set) var frames = 0
    private(set) var failClosed = 0

    func process(_ pixels: CVPixelBuffer) -> Output? {
        let start = CACurrentMediaTime()
        let image = CIImage(cvPixelBuffer: pixels)
        let extent = image.extent
        var found: [CGRect] = []
        var status = "ok"

        let faces = VNDetectFaceRectanglesRequest()
        let text = VNDetectTextRectanglesRequest()
        var requests: [VNRequest] = []
        if hideFaces { requests.append(faces) }
        if hideText { requests.append(text) }
        if !requests.isEmpty {
            do {
                try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform(requests)
                // Vision's boxes are 0-1, origin bottom-left, which matches Core Image's coordinates.
                func rects(_ obs: [VNDetectedObjectObservation], margin: CGFloat) -> [CGRect] {
                    obs.map {
                        let r = VNImageRectForNormalizedRect($0.boundingBox, Int(extent.width), Int(extent.height))
                        return r.insetBy(dx: -r.width * margin, dy: -r.height * margin)
                    }
                }
                let faceBoxes = hideFaces ? rects(faces.results ?? [], margin: faceMargin) : []
                let textBoxes = hideText ? rects(text.results ?? [], margin: textMargin) : []
                found = faceBoxes + textBoxes
                lock.lock()
                if !faceBoxes.isEmpty { framesWithFaces += 1 }
                if !textBoxes.isEmpty { framesWithText += 1 }
                lock.unlock()
            } catch {
                status = "error"
                if !loggedError { loggedError = true; print("[GlassGuard] blur: detector error: \(error)") }
            }
        }
        if (CACurrentMediaTime() - start) * 1000 > budgetMs { status = "late" }

        // Hold each box for half a second after it was last seen (forget them if the picture changes size).
        let now = CACurrentMediaTime()
        if extent.size != heldFrameSize { held = []; heldFrameSize = extent.size }
        held.removeAll { $0.until < now }
        // A new detection replaces the held box it overlaps (same face or sign seen again), so each
        // thing is held once instead of piling up a copy per frame.
        for box in found {
            held.removeAll { Self.overlap($0.box, box) > 0.3 }
            held.append((box: box, until: now + holdSeconds))
        }
        let boxes = held.map(\.box)

        let safe = status == "ok" ? blurBoxes(image, boxes) : blurAll(image)
        guard let buffer = render(safe, size: extent.size) else { return nil }
        let ms = (CACurrentMediaTime() - start) * 1000
        record(ms: ms, failed: status != "ok")
        return Output(buffer: buffer, image: safe, status: status, found: found.count, boxes: boxes.count, ms: ms)
    }

    /// Median and slowest-5% processing time, frames, fully blurred frames, and how many frames had
    /// a face / text found.
    func stats() -> (p50: Double, p95: Double, frames: Int, failClosed: Int, withFaces: Int, withText: Int) {
        lock.lock(); defer { lock.unlock() }
        let sorted = times.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        return (pct(0.5), pct(0.95), frames, failClosed, framesWithFaces, framesWithText)
    }

    func resetStats() {
        lock.lock(); times = []; frames = 0; failClosed = 0; framesWithFaces = 0; framesWithText = 0; lock.unlock()
    }

    /// How much two boxes overlap: shared area / combined area (0 = apart, 1 = the same box).
    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let shared = i.width * i.height
        return shared / (a.width * a.height + b.width * b.height - shared)
    }

    // MARK: - Blurring (mosaic + soft blur, like pipeline/blur.py)

    private func blurBoxes(_ image: CIImage, _ boxes: [CGRect]) -> CIImage {
        var out = image
        for box in boxes {
            let padded = box.intersection(image.extent)   // margins were added when detected
            guard !padded.isEmpty else { continue }
            let tile = max(8, min(padded.width, padded.height) / 6)   // ~6 tiles across the short side
            let mosaic = image.clampedToExtent()
                .applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: tile,
                                                            kCIInputCenterKey: CIVector(x: padded.midX, y: padded.midY)])
                .applyingGaussianBlur(sigma: Double(tile) / 3)
                .cropped(to: padded)
            out = mosaic.composited(over: out)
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
