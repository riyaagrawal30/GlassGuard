// Finding license plates by how they look. Owner: Aryan.
//
// In plain words: the same pretrained YOLOv8 plate detector the laptop uses
// (detectors/plates.py), converted to Core ML (PlatesYOLO.mlpackage) by tools/make_plate_model.py. It looks at the
// whole frame (shrunk to 640 x 640) and returns a box around every plate it sees, whether or
// not the text on it can be read. So a plate is blurred even when the text reader misreads it,
// or it's too small or blurry to read.
//
// Same settings as the laptop: a box counts from a score of 0.25, and overlapping boxes of the
// same plate are merged (non-maximum suppression at 0.45). Without the model file the app still
// works; plates are then only caught by reading their text (SensitiveText.swift).

import CoreImage
import CoreML

final class PlateDetector {
    static let shared = PlateDetector()

    static let scoreThreshold: Float = 0.25
    static let overlapThreshold: CGFloat = 0.45
    private static let side: CGFloat = 640

    private let model: MLModel?
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    var available: Bool { model != nil }

    private init() {
        let config = MLModelConfiguration()
        config.computeUnits = .all
        model = Bundle.main.url(forResource: "PlatesYOLO", withExtension: "mlmodelc")
            .flatMap { try? MLModel(contentsOf: $0, configuration: config) }
        print("[GlassGuard] plates: " + (model == nil
            ? "model missing from this build (run phone_app/ios/tools/make_plate_model.py): plates found by reading only"
            : "YOLOv8 plate detector loaded"))
    }

    /// Plate boxes in `image`'s coordinates (Core Image: pixels, origin bottom-left).
    /// Nil if the detector couldn't run (the caller then treats the frame as failed: fail closed).
    func plates(in image: CIImage) -> [CGRect]? {
        guard let model else { return [] }
        let extent = image.extent
        let scale = Self.side / max(extent.width, extent.height)
        let shrunkHeight = extent.height * scale
        // Shrink the frame to fit 640 wide and put it at the TOP of a grey 640 x 640 square
        // (YOLO's usual padding), so model y (from the top) maps straight back to the frame.
        let placed = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: 0, y: Self.side - shrunkHeight))
        let square = placed.composited(over: CIImage(color: CIColor(red: 0.447, green: 0.447, blue: 0.447))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.side, height: Self.side)))

        lock.lock(); defer { lock.unlock() }
        guard let buffer = makeBuffer() else { return nil }
        context.render(square, to: buffer, bounds: CGRect(x: 0, y: 0, width: Self.side, height: Self.side),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        guard let input = try? MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: buffer)]),
              let output = try? model.prediction(from: input),
              let boxes = output.featureValue(for: "boxes")?.multiArrayValue,
              boxes.shape.count == 3, boxes.shape[1].intValue >= 5 else { return nil }

        // boxes: [1, 5, 8400] = centre x, centre y, width, height (640-pixel units, y from the top), score.
        // Read the memory directly, using its real row spacing (strides): on the phone the rows
        // are padded, so the array's plain number index doesn't match the layout.
        let count = boxes.shape[2].intValue
        let s1 = boxes.strides[1].intValue, s2 = boxes.strides[2].intValue
        let half = boxes.dataType == .float16
        guard half || boxes.dataType == .float32 else { return nil }
        var found: [(box: CGRect, score: Float)] = []
        boxes.withUnsafeBytes { raw in
            func value(_ row: Int, _ i: Int) -> Float {
                let index = row * s1 + i * s2
                return half ? Float(raw.load(fromByteOffset: index * 2, as: Float16.self))
                            : raw.load(fromByteOffset: index * 4, as: Float.self)
            }
            for i in 0..<count {
                let score = value(4, i)
                guard score >= Self.scoreThreshold else { continue }
                let w = CGFloat(value(2, i)) / scale, h = CGFloat(value(3, i)) / scale
                let x = CGFloat(value(0, i)) / scale - w / 2
                let yFromTop = CGFloat(value(1, i)) / scale - h / 2
                let box = CGRect(x: extent.minX + x, y: extent.maxY - yFromTop - h, width: w, height: h).intersection(extent)
                if !box.isNull, box.width > 2, box.height > 2 { found.append((box, score)) }
            }
        }
        // Keep the best box of each plate.
        var kept: [CGRect] = []
        for candidate in found.sorted(by: { $0.score > $1.score }) where
            !kept.contains(where: { PhoneBlurPipeline.overlap($0, candidate.box) > Self.overlapThreshold }) {
            kept.append(candidate.box)
        }
        return kept
    }

    private func makeBuffer() -> CVPixelBuffer? {
        if pool == nil {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: Int(Self.side),
                                        kCVPixelBufferHeightKey as String: Int(Self.side),
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
