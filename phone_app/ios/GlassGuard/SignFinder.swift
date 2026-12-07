// Finding plates, street signs and building names with our own trained models. Owner: Aryan.
//
// In plain words: two small models we trained (phone_app/ios/tools/sign_model/, see the README):
//   1. SignDetector (border detection) looks at the whole frame and draws a box around every
//      license plate, street-name sign and building-name sign, with which of the three it is.
//   2. SignChecker (image classification) then looks at each box close up and says plate,
//      street sign, building sign, or OTHER (a stop sign, poster, shirt, screen...).
// A box is blurred unless the checker is sure (>= 0.60) it's OTHER: when in doubt, blur.
// No text is read, so nothing else (shirts, menus, prices) is ever blurred by the Text button.
//
// A third, optional model, DemoSigns (tools/sign_model/demo_signs.py), knows only the three signs
// on our demo street (the Denny's logo, the Taco Bell signs, the Metrobus / Shuttle-UM bus stop). It
// runs on imported videos only, and its boxes are always blurred (no checker).
//
// Without the model files (they stay out of git; train.py builds them) `available` is false and
// the blur falls back to reading text (SensitiveText.swift).

import CoreImage
import CoreML
import Vision

final class SignFinder {
    static let shared = SignFinder()

    /// The detector's lowest score to count a box, per kind (low on purpose: missing a sign is
    /// worse). Street and building signs are harder to be sure of than plates, so their bar is lower;
    /// the numbers come from scoring the test photos (see the README).
    static let minScore: [String: Float] = ["plate": 0.25, "street_sign": 0.15, "building_sign": 0.15]
    static var lowestScore: Float { minScore.values.min() ?? 0.25 }
    /// The checker must be at least this sure a box is "other" to leave it clear.
    static let otherVeto: Float = 0.60
    /// At most this many boxes are checked per frame (biggest first); the rest are blurred unchecked.
    static let maxChecked = 8

    private let detector: VNCoreMLModel?
    private let checker: VNCoreMLModel?
    private let demo: VNCoreMLModel?
    /// The demo model's lowest score to count a box (it only knows three signs, so it can be low).
    static let demoMinScore: Float = 0.20
    var available: Bool { detector != nil }

    struct Found {
        let box: CGRect        // pixels, origin bottom-left (Core Image coordinates)
        let kind: String       // plate, street_sign, building_sign
        let score: Float
        var checkerSaid: String?
        var blur: Bool
    }

    private init() {
        func load(_ name: String) -> VNCoreMLModel? {
            let config = MLModelConfiguration()
            config.computeUnits = .all
            return Bundle.main.url(forResource: name, withExtension: "mlmodelc")
                .flatMap { try? MLModel(contentsOf: $0, configuration: config) }
                .flatMap { try? VNCoreMLModel(for: $0) }
        }
        detector = load("SignDetector")
        // The model's own overlap removal drops boxes under 0.25 unless told otherwise.
        detector?.featureProvider = try? MLDictionaryFeatureProvider(dictionary: [
            "confidenceThreshold": MLFeatureValue(double: Double(Self.lowestScore)),
            "iouThreshold": MLFeatureValue(double: 0.5)])
        checker = load("SignChecker")
        demo = load("DemoSigns")
        demo?.featureProvider = try? MLDictionaryFeatureProvider(dictionary: [
            "confidenceThreshold": MLFeatureValue(double: Double(Self.demoMinScore)),
            "iouThreshold": MLFeatureValue(double: 0.5)])
        if demo != nil { print("[GlassGuard] signs: demo street signs model loaded (imports)") }
        print("[GlassGuard] signs: " + (detector == nil
            ? "trained sign model missing from this build (tools/sign_model/train.py): Text falls back to reading text"
            : "trained sign detector loaded" + (checker == nil ? " (no checker: every box is blurred)" : " with its checker")))
    }

    /// The detector request, to run in the same Vision pass as the face finder.
    func makeRequest() -> VNCoreMLRequest? {
        guard let detector else { return nil }
        let request = VNCoreMLRequest(model: detector)
        request.imageCropAndScaleOption = .scaleFit   // same letterboxing as in training
        return request
    }

    /// The demo street's signs model request (nil without the model file).
    func makeDemoRequest() -> VNCoreMLRequest? {
        guard let demo else { return nil }
        let request = VNCoreMLRequest(model: demo)
        request.imageCropAndScaleOption = .scaleFit
        return request
    }

    /// The demo signs in `request`'s results: pixels, origin bottom-left, with their kind and score.
    func demoSigns(from request: VNCoreMLRequest, image: CIImage) -> [(box: CGRect, kind: String, score: Float)] {
        let extent = image.extent
        return (request.results as? [VNRecognizedObjectObservation] ?? [])
            .filter { $0.confidence >= Self.demoMinScore }
            .map { (VNImageRectForNormalizedRect($0.boundingBox, Int(extent.width), Int(extent.height))
                        .offsetBy(dx: extent.minX, dy: extent.minY),
                    $0.labels.first?.identifier ?? "demo", $0.confidence) }
    }

    /// The signs in `request`'s results (after it ran on `image`), each checked close up.
    func signs(from request: VNCoreMLRequest, image: CIImage) throws -> [Found] {
        let extent = image.extent
        let observations = (request.results as? [VNRecognizedObjectObservation] ?? [])
            .filter { $0.confidence >= Self.minScore[$0.labels.first?.identifier ?? "", default: Self.lowestScore] }
            .sorted { $0.boundingBox.width * $0.boundingBox.height > $1.boundingBox.width * $1.boundingBox.height }
        var found: [Found] = []
        for (n, o) in observations.enumerated() {
            let box = VNImageRectForNormalizedRect(o.boundingBox, Int(extent.width), Int(extent.height))
                .offsetBy(dx: extent.minX, dy: extent.minY)
            var item = Found(box: box, kind: o.labels.first?.identifier ?? "sign", score: o.confidence,
                             checkerSaid: nil, blur: true)
            if let checker, n < Self.maxChecked {
                let said = try check(box, in: image, with: checker)
                item.checkerSaid = "\(said.label) \(String(format: "%.2f", said.score))"
                if said.label == "other" && said.score >= Self.otherVeto { item.blur = false }
            }
            found.append(item)
        }
        return found
    }

    /// The checker's answer for one box (cut out with a 15% margin, like in training).
    private func check(_ box: CGRect, in image: CIImage, with checker: VNCoreMLModel) throws -> (label: String, score: Float) {
        let crop = box.insetBy(dx: -box.width * 0.15, dy: -box.height * 0.15).intersection(image.extent)
        guard !crop.isNull, crop.width >= 4, crop.height >= 4 else { return ("too small", 0) }
        let request = VNCoreMLRequest(model: checker)
        request.imageCropAndScaleOption = .centerCrop   // same as the checker's testing in train.py
        // Move the cut-out to (0, 0): Vision reads a CIImage from its origin, so a cut-out left at its
        // place in the frame came through as mostly empty, and the checker said "other" to everything.
        let cutOut = image.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        try VNImageRequestHandler(ciImage: cutOut, orientation: .up).perform([request])
        guard let top = (request.results as? [VNClassificationObservation])?.first else { return ("none", 0) }
        return (top.identifier, top.confidence)
    }
}
