// Developer check for the front camera's picture orientation. Owner: Aryan.
//
// Why: the front camera on newer iPhones (square sensor) doesn't follow the rotation setting the
// same way in every mode: at 720p it gave an upright picture, at 1080p a sideways one. Rather than
// guess, this check (launched with -glassguard-front-check, while someone faces the front camera)
// tries the camera's modes and runs Apple's face finder on the RAW frames in all four rotations.
// The rotation that finds the face is the one that makes that mode upright. Nothing is saved:
// frames are checked in memory and only the results are printed.

import AVFoundation
import Vision

extension PhoneCameraSource {
    func runFrontCameraCheck() {
        DispatchQueue.global().async {
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else { return }
            // Every distinct 30 fps mode, from most square to widest.
            var seen = Set<String>()
            let modes = device.formats.filter { f in
                f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 30 }
            }.filter { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return seen.insert("\(d.width)x\(d.height)").inserted && min(d.width, d.height) >= 720
            }
            print("[GlassGuard] front check: \(modes.count) modes: " + modes.map {
                let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription); return "\(d.width)x\(d.height)"
            }.joined(separator: ", "))
            for mode in modes {
                let d = CMVideoFormatDescriptionGetDimensions(mode.formatDescription)
                guard (try? device.lockForConfiguration()) != nil else { continue }
                device.activeFormat = mode
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                device.unlockForConfiguration()
                Thread.sleep(forTimeInterval: 1.2)   // let the new mode settle
                var results: [String] = []
                for _ in 0..<3 {
                    guard let raw = self.rawSnapshotSync() else { continue }
                    let size = "\(raw.width)x\(raw.height)"
                    var hits: [String] = []
                    for (name, o) in [("as-is", CGImagePropertyOrientation.up), ("turn-left", .left),
                                      ("turn-right", .right), ("upside-down", .down)] {
                        let r = VNDetectFaceRectanglesRequest()
                        try? VNImageRequestHandler(cgImage: raw, orientation: o).perform([r])
                        if let f = r.results?.first { hits.append("\(name)(\(String(format: "%.2f", f.confidence)))") }
                    }
                    results.append("\(size): \(hits.isEmpty ? "no face" : hits.joined(separator: " "))")
                    Thread.sleep(forTimeInterval: 0.3)
                }
                print("[GlassGuard] front check: mode \(d.width)x\(d.height) -> " + results.joined(separator: " | "))
            }
            print("[GlassGuard] front check: done")
        }
    }
}
