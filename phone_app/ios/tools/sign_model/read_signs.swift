// Step 2b of training the sign model: READ each candidate sign to check OWLv2's guess. Owner: Aryan.
//
// In plain words: OWLv2 (step 2) finds sign-shaped things but can't tell a street-name sign from a
// parking sign, or a shop name from a whole building. This Mac tool reads the text in each box
// with Apple's text reader (Vision, accurate mode) and judges it with the app's own rules
// (SensitiveText.swift: plates, street names, routes, building names) plus a list of traffic-rule
// words (PARKING, NO TURN, SPEED LIMIT...). make_training_sets.py then uses the answer to keep,
// move or drop each box. Only used for building the training data, never on the phone.
//
// Build and run (from the repo root):
//   swiftc -O phone_app/ios/tools/sign_model/read_signs.swift phone_app/ios/GlassGuard/SensitiveText.swift \
//       -o data/signs/read_signs && data/signs/read_signs data/signs/to_read.json data/signs/read.json

import CoreGraphics
import Foundation
import ImageIO
import Vision

struct Job: Decodable { let key: String; let image: String; let box: [Double] }   // box: x1 y1 x2 y2, 0-1, top-left origin
struct Answer: Encodable { let text: String; let kind: String; let rules: Int; let words: Int }

/// Words of ordinary traffic and parking rules: signs made of these say nothing about where you are.
let ruleWords: Set<String> = [
    "PARKING", "PARK", "NO", "ONLY", "TURN", "TURNS", "LEFT", "RIGHT", "SPEED", "LIMIT", "STOP", "YIELD",
    "PERMIT", "PERMITS", "ZONE", "MON", "TUE", "WED", "THU", "FRI", "SAT", "SUN", "AM", "PM", "HOUR", "HOURS",
    "ALLOWED", "SCHOOL", "PERMITTED", "EXCEPT", "TOW", "AWAY", "VEHICLES", "VEHICLE", "ENTER", "ONE", "WAY",
    "KEEP", "LANE", "BUS", "TAXI", "LOADING", "PEDESTRIAN", "PEDESTRIANS", "CROSSING", "SLOW", "CAUTION",
    "DETOUR", "CLOSED", "MPH", "KM", "AHEAD", "END", "DO", "NOT", "ALL", "TIMES", "OTHER", "HOLDERS",
    "RESIDENT", "RESIDENTS", "TRUCKS", "OVER", "IN", "LENGTH", "MIN", "MAX", "SERVICE", "WRONG", "DEAD",
    "BICYCLE", "BIKE", "ROUTE", "TO", "AND", "THE", "OF", "FOR", "AT", "ON",
]

@main
struct ReadSigns {
    static func main() throws {
        let args = CommandLine.arguments
        let jobs = try JSONDecoder().decode([Job].self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        var answers: [String: Answer] = [:]
        var images: [String: CGImage] = [:]
        for (n, job) in jobs.enumerated() {
            if images[job.image] == nil {
                images = [:]   // one photo at a time (jobs are sorted by photo)
                guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: job.image) as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
                images[job.image] = image
            }
            guard let image = images[job.image] else { continue }
            let w = Double(image.width), h = Double(image.height)
            let rect = CGRect(x: job.box[0] * w, y: job.box[1] * h, width: (job.box[2] - job.box[0]) * w,
                              height: (job.box[3] - job.box[1]) * h).insetBy(dx: -4, dy: -4)
                .intersection(CGRect(x: 0, y: 0, width: w, height: h))
            guard let crop = image.cropping(to: rect) else { continue }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            try? VNImageRequestHandler(cgImage: crop, options: [:]).perform([request])
            let lines = (request.results ?? []).map {
                SensitiveText.Line(text: $0.topCandidates(1).first?.string ?? "", box: $0.boundingBox)
            }
            let kinds = SensitiveText.classify(lines: lines)
            let text = lines.map(\.text).joined(separator: " | ")
            let words = text.uppercased().components(separatedBy: CharacterSet.letters.inverted).filter { $0.count >= 2 }
            let kind = kinds.first(where: { $0 == .streetSign })
                ?? kinds.first(where: { $0 == .plate }) ?? kinds.first(where: { $0 == .buildingName }) ?? .other
            answers[job.key] = Answer(text: text, kind: kind.rawValue,
                                      rules: words.filter(ruleWords.contains).count, words: words.count)
            if (n + 1) % 500 == 0 { print("  read \(n + 1)/\(jobs.count)") }
        }
        try JSONEncoder().encode(answers).write(to: URL(fileURLWithPath: args[2]))
        print("read \(answers.count) boxes -> \(args[2])")
    }
}
