// Blurring on the phone: the phone's version of pipeline/pipeline.py. Owner: Aryan.
//
// In plain words: for every camera frame,
//   1. find what to hide with Apple's built-in detectors (Vision, part of iOS):
//        People  -> faces            Text / Plates -> text regions (signs, plate characters)
//   2. blur those boxes (mosaic + soft blur, like pipeline/blur.py),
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
        let boxes: Int
        let ms: Double
    }

    // What to hide, set from the Hide buttons (read on the camera queue).
    var hideFaces = true
    var hideText = true

    /// A frame whose detection takes longer than this is fully blurred (like the laptop's budget).
    let budgetMs = 150.0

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
        var boxes: [CGRect] = []
        var status = "ok"

        let faces = VNDetectFaceRectanglesRequest()
        let text = VNDetectTextRectanglesRequest()
        var requests: [VNRequest] = []
        if hideFaces { requests.append(faces) }
        if hideText { requests.append(text) }
        if !requests.isEmpty {
            do {
                try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform(requests)
                let found: [VNDetectedObjectObservation] = (hideFaces ? faces.results ?? [] : [])
                    + (hideText ? text.results ?? [] : [])
                // Vision's boxes are 0-1, origin bottom-left, which matches Core Image's coordinates.
                boxes = found.map { VNImageRectForNormalizedRect($0.boundingBox, Int(extent.width), Int(extent.height)) }
            } catch {
                status = "error"
            }
        }
        if (CACurrentMediaTime() - start) * 1000 > budgetMs { status = "late" }

        let safe = status == "ok" ? blurBoxes(image, boxes) : blurAll(image)
        guard let buffer = render(safe, size: extent.size) else { return nil }
        let ms = (CACurrentMediaTime() - start) * 1000
        record(ms: ms, failed: status != "ok")
        return Output(buffer: buffer, image: safe, status: status, boxes: boxes.count, ms: ms)
    }

    /// Median and slowest-5% processing time, frames, and fully blurred frames so far.
    func stats() -> (p50: Double, p95: Double, frames: Int, failClosed: Int) {
        lock.lock(); defer { lock.unlock() }
        let sorted = times.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        return (pct(0.5), pct(0.95), frames, failClosed)
    }

    func resetStats() { lock.lock(); times = []; frames = 0; failClosed = 0; lock.unlock() }

    // MARK: - Blurring (mosaic + soft blur, like pipeline/blur.py)

    private func blurBoxes(_ image: CIImage, _ boxes: [CGRect]) -> CIImage {
        var out = image
        for box in boxes {
            // Grow each box a little so the edges of a face or sign aren't left sharp.
            let padded = box.insetBy(dx: -box.width * 0.15, dy: -box.height * 0.15).intersection(image.extent)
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
