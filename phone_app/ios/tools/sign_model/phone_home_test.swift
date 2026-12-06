// The home test with the PHONE's own sign code. Owner: Aryan.
//
// In plain words: home_test.py checks the models in Python, but the phone runs them through its
// own Swift code (SignFinder.swift), and a bug there once made the checker veto almost every
// sign on the phone while the Python test passed. This runs the very same SignFinder.swift and
// model files on the 12 slide photos here on the Mac, framed like the iPhone camera (the middle
// 16:9 area at 1280 x 720), prints what the phone would blur, and draws it (green = blurred,
// red = left clear) into data/signs/home_test/results-phone/.
//
//   cd phone_app/ios/tools/sign_model && mkdir -p /tmp/gg && \
//     for m in SignDetector SignChecker; do xcrun coremlcompiler compile ../../GlassGuard/$m.mlpackage /tmp/gg; done && \
//     swiftc -O -parse-as-library -o /tmp/gg/phone_home_test phone_home_test.swift ../../GlassGuard/SignFinder.swift && \
//     /tmp/gg/phone_home_test ../../../../data/signs/home_test ../../../../data/signs/home_test/results-phone
// (The compiled models must sit next to the program, as they do in the app.)

import AppKit
import CoreImage
import Vision

@main
struct PhoneHomeTest {
    static func main() {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1]), out = URL(fileURLWithPath: CommandLine.arguments[2])
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let ctx = CIContext()
        let files = try! FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("slide_") && $0.pathExtension == "jpg" }.sorted { $0.path < $1.path }
        for f in files {
            let src = CIImage(contentsOf: f)!
            let w = src.extent.width, h = src.extent.height
            let cropW = min(w, h * 16 / 9), cropH = cropW * 9 / 16
            let crop = CGRect(x: ((w - cropW) / 2).rounded(), y: ((h - cropH) / 2).rounded(), width: cropW.rounded(), height: cropH.rounded())
            let s = 1280 / crop.width
            let img = src.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)).transformed(by: CGAffineTransform(scaleX: s, y: s))
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb)
            ctx.render(img, to: pb!, bounds: CGRect(x: 0, y: 0, width: 1280, height: 720), colorSpace: CGColorSpaceCreateDeviceRGB())
            let image = CIImage(cvPixelBuffer: pb!)
            let req = SignFinder.shared.makeRequest()!
            try! VNImageRequestHandler(cvPixelBuffer: pb!, orientation: .up).perform([req])
            let found = try! SignFinder.shared.signs(from: req, image: image)
            print(f.lastPathComponent, found.isEmpty ? "nothing" : "")
            for x in found { print(String(format: "   %@ %@ %.2f checker %@  box x%.0f y%.0f w%.0f h%.0f (bottom-left origin)", x.blur ? "BLUR " : "clear", x.kind, x.score, x.checkerSaid ?? "-", x.box.minX, x.box.minY, x.box.width, x.box.height)) }
            // draw
            let rep = NSBitmapImageRep(ciImage: image)
            let ns = NSImage(size: NSSize(width: 1280, height: 720)); ns.addRepresentation(rep)
            let canvas = NSImage(size: NSSize(width: 1280, height: 720))
            canvas.lockFocus()
            ns.draw(in: NSRect(x: 0, y: 0, width: 1280, height: 720))
            for x in found { (x.blur ? NSColor.green : NSColor.red).setStroke(); let p = NSBezierPath(rect: x.box); p.lineWidth = 5; p.stroke() }
            canvas.unlockFocus()
            let jpg = NSBitmapImageRep(data: canvas.tiffRepresentation!)!.representation(using: .jpeg, properties: [.compressionFactor: 0.8])!
            try! jpg.write(to: out.appendingPathComponent(f.lastPathComponent))
        }
    }
}
