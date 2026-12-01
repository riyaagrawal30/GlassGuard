// Where frames come from. Owner: Aryan.
//
// In plain words: anything that can hand the app a stream of pictures is a FrameSource.
// - PhoneCameraSource: the iPhone's back camera (the phone-camera fallback in the doc).
// - TestPatternSource: a moving fake picture, for the simulator (which has no camera)
//   and for testing without pointing the camera at anyone.
// The Ray-Ban Meta glasses will be a third FrameSource (Meta Wearables Device Access
// Toolkit); nothing else in the app has to change when it arrives.

import AVFoundation
import CoreImage
import UIKit

protocol FrameSource: AnyObject {
    /// Called with each new picture, on a background queue.
    var onFrame: ((CIImage) -> Void)? { get set }
    func start(fps: Int)
    func stop()
}

final class PhoneCameraSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    var onFrame: ((CIImage) -> Void)?

    private let queue = DispatchQueue(label: "glassguard.camera")
    private var configured = false
    private var sending = false
    private var minInterval: CFTimeInterval = 1.0 / 15
    private var lastFrame: CFTimeInterval = 0

    /// Ask for camera permission and turn the camera on (for the on-screen preview).
    func prepare(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else { DispatchQueue.main.async { completion(false) }; return }
            self.queue.async {
                let ok = self.configure()
                if ok && !self.paused && !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async { completion(ok) }
            }
        }
    }

    func start(fps: Int) { queue.async { self.minInterval = 1.0 / Double(fps); self.sending = true } }
    func stop() { queue.async { self.sending = false } }

    /// Free the camera for Direct mode (only one part of the app can use it at a time).
    func pause() { queue.async { self.paused = true; if self.session.isRunning { self.session.stopRunning() } } }
    func resume() {
        queue.async {
            self.paused = false
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }
    private var paused = false

    private func configure() -> Bool {
        if configured { return true }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        if session.canAddInput(input) { session.addInput(input) }
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true   // never queue old frames
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        // Portrait frames, like the glasses produce.
        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        session.commitConfiguration()
        configured = true
        return true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard sending, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()
        guard now - lastFrame >= minInterval * 0.9 else { return }   // keep to the chosen frame rate
        lastFrame = now
        onFrame?(CIImage(cvPixelBuffer: pixels))
    }
}

final class TestPatternSource: FrameSource {
    var onFrame: ((CIImage) -> Void)?

    private let queue = DispatchQueue(label: "glassguard.pattern")
    private var timer: DispatchSourceTimer?
    private let began = Date()

    func start(fps: Int) {
        stop()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / Double(fps))
        timer.setEventHandler { [weak self] in
            guard let self, let image = self.render() else { return }
            self.onFrame?(image)
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    /// A 720 x 1280 portrait picture: green background, a moving "face" and a fake plate.
    func render() -> CIImage? {
        let size = CGSize(width: 720, height: 1280)
        let t = Date().timeIntervalSince(began)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(red: 0.16, green: 0.35, blue: 0.24, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let x = size.width / 2 + size.width / 3 * CGFloat(sin(t))
            UIColor(red: 0.9, green: 0.72, blue: 0.6, alpha: 1).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: x - 120, y: 420, width: 240, height: 240))
            let big: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 72), .foregroundColor: UIColor.white]
            ("ABC 1234" as NSString).draw(at: CGPoint(x: 190, y: 1040), withAttributes: big)
            let clock = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
            let small: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: 44, weight: .semibold),
                                                        .foregroundColor: UIColor.white]
            (clock as NSString).draw(at: CGPoint(x: 40, y: 80), withAttributes: small)
        }
        return image.cgImage.map { CIImage(cgImage: $0) }
    }
}
