// Face test, step 2: a faceprint for every LFW photo, made by the app's own code. Owner: Aryan.
//
// In plain words: this Mac tool runs each test photo through exactly what the iPhone does for a
// guest: Apple's face finder (Vision) finds the face and its eyes, nose and mouth, the app's
// GuestRecognition.swift lines the face up and SFace turns it into 128 numbers. It writes them
// all to one file, which lfw_check.py then compares. Only for testing; never on the phone.
//
// Build and run (from the repo root; lfw_check.py does this for you):
//   xcrun coremlcompiler compile phone_app/ios/GlassGuard/SFace.mlpackage data/faces/
//   swiftc -O -parse-as-library phone_app/ios/tools/face_check/lfw_prints.swift \
//       phone_app/ios/GlassGuard/GuestRecognition.swift -o data/faces/lfw_prints
//   data/faces/lfw_prints data/faces/lfw/photos.json data/faces/lfw/prints.json

import CoreImage
import Foundation
import Vision

struct Photo: Decodable { let key: String; let path: String }

@main
struct LFWPrints {
    static func main() throws {
        let args = CommandLine.arguments
        let photos = try JSONDecoder().decode([Photo].self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        guard FaceRecognizer.shared.available else { print("SFace.mlmodelc must sit next to this tool"); exit(1) }
        var prints: [String: [Float]] = [:]
        var noFace = 0, tooMany = 0
        for (n, photo) in photos.enumerated() {
            guard let image = CIImage(contentsOf: URL(fileURLWithPath: photo.path)) else { continue }
            let request = VNDetectFaceLandmarksRequest()
            try? VNImageRequestHandler(ciImage: image).perform([request])
            // LFW photos are centred on the named person; other people sometimes show at the edges.
            // Keep the face nearest the middle, as long as it's a real one.
            let faces = request.results ?? []
            if faces.count > 1 { tooMany += 1 }
            let middle = faces.min { a, b in
                hypot(a.boundingBox.midX - 0.5, a.boundingBox.midY - 0.5) < hypot(b.boundingBox.midX - 0.5, b.boundingBox.midY - 0.5)
            }
            guard let face = middle, hypot(face.boundingBox.midX - 0.5, face.boundingBox.midY - 0.5) < 0.2,
                  let p = FaceRecognizer.shared.faceprint(of: face, in: image) else { noFace += 1; continue }
            prints[photo.key] = p
            if (n + 1) % 1000 == 0 { print("  \(n + 1)/\(photos.count) photos") }
        }
        try JSONEncoder().encode(prints).write(to: URL(fileURLWithPath: args[2]))
        print("faceprints for \(prints.count) of \(photos.count) photos (no usable face: \(noFace),"
              + " more than one face: \(tooMany)) -> \(args[2])")
    }
}
