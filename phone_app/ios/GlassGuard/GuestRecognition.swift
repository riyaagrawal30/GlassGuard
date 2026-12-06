// Recognizing scanned guests: who stays unblurred. Owner: Aryan.
//
// In plain words:
//   1. Apple's face finder (Vision) finds each face and five points on it: both eyes, the
//      nose tip and the two mouth corners.
//   2. The face is straightened and cut out at 112 x 112 pixels, with those five points
//      always in the same places (the standard layout SFace was trained on).
//   3. SFace, a pretrained face-recognition network (OpenCV model zoo, Apache-2.0, converted
//      to Core ML by tools/make_face_model.py), turns that picture into 128 numbers, the
//      face's "faceprint". Two pictures of the same person give faceprints that point the
//      same way (similarity near 1); different people give ones that don't (near 0).
//   4. A face counts as a guest only if its faceprint is close enough to one taken during
//      the guest scan. Anything in doubt stays blurred: no model, no landmarks, a face too
//      small to recognize, or a similarity under the threshold.
//
// Privacy (product doc): faceprints are kept in memory only, never saved, numbered (Guest 1)
// rather than named, and deleted with the guest when the live stream ends.

import CoreImage
import CoreML
import Vision

/// One guest's faceprints (several, taken a moment apart during the scan).
struct GuestPrint {
    let number: Int
    let prints: [[Float]]
}

final class FaceRecognizer {
    static let shared = FaceRecognizer()

    /// Same person if the faceprints' similarity is at least this. OpenCV suggests 0.363 for
    /// SFace; we ask for more, because letting a stranger through is worse than blurring a guest.
    /// Measured on an iPhone 18 Pro (Dec 3): the scanned guest scored 0.58-0.99, a different
    /// person's face 0.03-0.38 (about 960 frames, never shown).
    /// On LFW (13,233 public test photos, tools/face_check/), with a 5-picture scan, 0.50 kept
    /// 99.6% of the guest's other photos clear and let 2 of 124,241 strangers through on a single
    /// photo; 0.55 let none through but, on the phone, blurred the guest in their weaker frames
    /// (the guest's own lows are around 0.58), which made them flicker. So 0.50, and in a stream
    /// a stranger would also need to pass in two frames in a row.
    static let threshold: Float = 0.50
    /// Faces narrower than this (in the 1280 x 720 frame) are too small to recognize: blurred.
    static let minFaceWidth: CGFloat = 40
    // Require a stronger match when the face has fewer pixels to compare.
    static func matchThreshold(faceWidth: CGFloat) -> Float {
        faceWidth < 48 ? threshold + 0.10 : threshold
    }

    private let model: MLModel?
    private let lock = NSLock()   // one prediction at a time (camera queue + guest scan)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?

    /// False if this build doesn't include SFace.mlpackage: then nobody is recognized and every face is blurred.
    var available: Bool { model != nil }

    private init() {
        let config = MLModelConfiguration()
        config.computeUnits = .all   // Neural Engine when it can
        if let url = Bundle.main.url(forResource: "SFace", withExtension: "mlmodelc") {
            model = try? MLModel(contentsOf: url, configuration: config)
        } else {
            model = nil
        }
        print("[GlassGuard] faceid: " + (model == nil
            ? "model missing from this build (run phone_app/ios/tools/make_face_model.py): guests stay blurred"
            : "SFace model loaded"))
    }

    // MARK: - Faceprints

    /// The faceprint of one face found with landmarks in `image` (Core Image coordinates).
    /// Nil when the face can't be recognized reliably (too small, landmarks missing, model error).
    func faceprint(of face: VNFaceObservation, in image: CIImage) -> [Float]? {
        guard let model else { return nil }
        let size = image.extent.size
        guard face.boundingBox.width * size.width >= Self.minFaceWidth,
              let points = Self.fivePoints(face, imageSize: size) else { return nil }

        // Straighten and cut out the face: move the five points onto SFace's standard layout.
        let move = Self.similarity(from: points, to: Self.template)
        let aligned = image.transformed(by: move).cropped(to: CGRect(x: 0, y: 0, width: 112, height: 112))

        lock.lock(); defer { lock.unlock() }
        guard let buffer = makeBuffer() else { return nil }
        context.render(aligned, to: buffer, bounds: CGRect(x: 0, y: 0, width: 112, height: 112),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        guard let input = try? MLDictionaryFeatureProvider(dictionary: ["face": MLFeatureValue(pixelBuffer: buffer)]),
              let output = try? model.prediction(from: input),
              let numbers = output.featureValue(for: "embedding")?.multiArrayValue else { return nil }
        let values = (0..<numbers.count).map { numbers[$0].floatValue }
        let length = sqrt(values.reduce(0) { $0 + $1 * $1 })
        guard length > 0 else { return nil }
        return values.map { $0 / length }   // length 1, so similarity is a plain dot product
    }

    /// How alike two faceprints are: 1 = same direction, 0 = unrelated.
    static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        return zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    /// The guest this faceprint is closest to, and how close.
    static func bestMatch(_ faceprint: [Float], among guests: [GuestPrint]) -> (number: Int, score: Float)? {
        var best: (number: Int, score: Float)?
        for guest in guests {
            for p in guest.prints {
                let s = similarity(faceprint, p)
                if best == nil || s > best!.score { best = (guest.number, s) }
            }
        }
        return best
    }

    // MARK: - Lining up the face

    /// SFace's standard 112 x 112 layout (the "ArcFace" template): left eye, right eye, nose tip,
    /// left and right mouth corner as seen in the picture. Flipped to Core Image's bottom-left origin.
    static let template: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014), CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655), CGPoint(x: 70.7299, y: 92.2041),
    ].map { CGPoint(x: $0.x, y: 112 - $0.y) }

    /// The five points from Vision's landmarks, in the same order as `template` (image pixels,
    /// bottom-left origin). Works for a tilted head too: "left" means left along the eye line.
    static func fivePoints(_ face: VNFaceObservation, imageSize: CGSize) -> [CGPoint]? {
        guard let marks = face.landmarks else { return nil }
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint]? {
            guard let region, region.pointCount > 0 else { return nil }
            return region.pointsInImage(imageSize: imageSize)
        }
        func middle(_ p: [CGPoint]) -> CGPoint {
            CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        guard let eyeA = points(marks.leftPupil).map(middle) ?? points(marks.leftEye).map(middle),
              let eyeB = points(marks.rightPupil).map(middle) ?? points(marks.rightEye).map(middle),
              let crest = points(marks.noseCrest), let lips = points(marks.outerLips), lips.count >= 2 else { return nil }
        let eyesMiddle = CGPoint(x: (eyeA.x + eyeB.x) / 2, y: (eyeA.y + eyeB.y) / 2)
        // Nose tip: the point of the nose line farthest from the eyes.
        let nose = crest.max { hypot($0.x - eyesMiddle.x, $0.y - eyesMiddle.y) < hypot($1.x - eyesMiddle.x, $1.y - eyesMiddle.y) }!
        // Order the eyes so the face's "down" (eyes -> nose) is to the right of the eye line, as in the template.
        let down = CGPoint(x: nose.x - eyesMiddle.x, y: nose.y - eyesMiddle.y)
        func cross(_ from: CGPoint, _ to: CGPoint) -> CGFloat { (to.x - from.x) * down.y - (to.y - from.y) * down.x }
        let (left, right) = cross(eyeA, eyeB) < 0 ? (eyeA, eyeB) : (eyeB, eyeA)
        // Mouth corners: the lip points farthest along the eye line in each direction.
        let along = CGPoint(x: right.x - left.x, y: right.y - left.y)
        func position(_ p: CGPoint) -> CGFloat { p.x * along.x + p.y * along.y }
        let mouthLeft = lips.min { position($0) < position($1) }!
        let mouthRight = lips.max { position($0) < position($1) }!
        return [left, right, nose, mouthLeft, mouthRight]
    }

    /// The best rotate + scale + move (no stretching) taking the points `from` onto `to`
    /// (least squares, like OpenCV's estimateAffinePartial2D used by its own SFace alignment).
    static func similarity(from: [CGPoint], to: [CGPoint]) -> CGAffineTransform {
        let n = CGFloat(from.count)
        let fromMid = CGPoint(x: from.map(\.x).reduce(0, +) / n, y: from.map(\.y).reduce(0, +) / n)
        let toMid = CGPoint(x: to.map(\.x).reduce(0, +) / n, y: to.map(\.y).reduce(0, +) / n)
        var dotSum: CGFloat = 0, crossSum: CGFloat = 0, norm: CGFloat = 0
        for (p, q) in zip(from, to) {
            let s = CGPoint(x: p.x - fromMid.x, y: p.y - fromMid.y), d = CGPoint(x: q.x - toMid.x, y: q.y - toMid.y)
            dotSum += s.x * d.x + s.y * d.y
            crossSum += s.x * d.y - s.y * d.x
            norm += s.x * s.x + s.y * s.y
        }
        guard norm > 0 else { return .identity }
        let c = dotSum / norm, s = crossSum / norm   // scale * cos(angle), scale * sin(angle)
        return CGAffineTransform(a: c, b: s, c: -s, d: c,
                                 tx: toMid.x - (c * fromMid.x - s * fromMid.y),
                                 ty: toMid.y - (s * fromMid.x + c * fromMid.y))
    }

    private func makeBuffer() -> CVPixelBuffer? {
        if pool == nil {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: 112, kCVPixelBufferHeightKey as String: 112,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
