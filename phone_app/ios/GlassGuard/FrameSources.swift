// Where frames come from. Owner: Aryan.
//
// In plain words: anything that can hand the app a stream of pictures is a FrameSource.
// - PhoneCameraSource: the iPhone's camera, back or front (flip() switches, even mid-stream).
// The Ray-Ban Meta glasses will be another FrameSource (Meta Wearables Device Access
// Toolkit); the encoder, sender and recorder won't need to change when it arrives.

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
    private let output = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private(set) var position: AVCaptureDevice.Position = .back
    private var configured = false
    private var sending = false
    private var paused = false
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

    /// Turn the camera off when another source is chosen (saves battery, frees the camera).
    func pause() { queue.async { self.paused = true; if self.session.isRunning { self.session.stopRunning() } } }
    func resume() {
        queue.async {
            self.paused = false
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }

    /// Switch between the back and front camera. Works mid-stream: frames keep flowing.
    func flip(completion: ((AVCaptureDevice.Position) -> Void)? = nil) {
        queue.async {
            let target: AVCaptureDevice.Position = self.position == .back ? .front : .back
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: target),
                  let newInput = try? AVCaptureDeviceInput(device: device) else { return }
            self.session.beginConfiguration()
            if let old = self.input { self.session.removeInput(old) }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.input = newInput
                self.position = target
            } else if let old = self.input {
                self.session.addInput(old)   // couldn't switch: keep the old camera
            }
            self.setPortrait()
            self.session.commitConfiguration()
            print("[GlassGuard] camera: now using the \(self.position == .front ? "front" : "back") camera")
            let now = self.position
            DispatchQueue.main.async { completion?(now) }
        }
    }

    private func configure() -> Bool {
        if configured { return true }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        if session.canAddInput(input) { session.addInput(input); self.input = input }
        output.alwaysDiscardsLateVideoFrames = true   // never queue old frames
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        setPortrait()
        session.commitConfiguration()
        configured = true
        return true
    }

    /// Portrait 720 x 1280 frames, upright for viewers (not mirrored, so text reads correctly),
    /// for both cameras. A new camera gets a new connection, so this runs after every flip.
    private func setPortrait() {
        guard let connection = output.connection(with: .video) else { return }
        if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
    }

    /// One still picture from the camera (for the guest face scan). Kept in memory only.
    func snapshot(completion: @escaping (CGImage?) -> Void) {
        queue.async { self.snapshotHandler = completion }
    }
    private var snapshotHandler: ((CGImage?) -> Void)?
    private let snapshotContext = CIContext()

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let handler = snapshotHandler, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) {
            snapshotHandler = nil
            let image = CIImage(cvPixelBuffer: pixels)
            let still = snapshotContext.createCGImage(image, from: image.extent)   // copy: the camera reuses its buffers
            DispatchQueue.main.async { handler(still) }
        }
        guard sending, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()
        guard now - lastFrame >= minInterval * 0.9 else { return }   // keep to the chosen frame rate
        lastFrame = now
        onFrame?(CIImage(cvPixelBuffer: pixels))
    }
}
