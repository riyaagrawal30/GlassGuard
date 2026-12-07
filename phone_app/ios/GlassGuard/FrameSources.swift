// Where frames come from. Owner: Aryan.
//
// In plain words: anything that can hand the app a stream of pictures is a FrameSource.
// - PhoneCameraSource: the iPhone's camera, back or front (flip() switches, even mid-stream).
// The Ray-Ban Meta glasses will be another FrameSource (Meta Wearables Device Access
// Toolkit); the encoder, sender and recorder won't need to change when it arrives.
//
// Every frame leaves here as LANDSCAPE 1280 x 720 (16:9, the usual shape for Twitch), upright
// and level with the horizon, for both cameras:
// - Each camera follows how the phone is held, using Apple's RotationCoordinator, which gives
//   each camera its OWN correct angle. (The front camera needs a different angle from the back
//   one; forcing it to the back camera's 90 degrees left the picture sideways.)
// - Both capture in 4:3 (1920 x 1440), the camera's full picture. Held upright, the picture is
//   1440 wide and the middle 16:9 strip is used (1440 x 810, a third wider than a 16:9 mode
//   gives); held sideways, the full 1920 width is used.
//
// Sound: while a stream or a saved copy runs, the microphone joins the same camera session
// (setMicrophone) and its raw sound goes to onAudio. Off otherwise, so the mic isn't in use (and
// the orange dot isn't shown) while you're only looking at the preview.

import AVFoundation
import CoreImage
import UIKit

protocol FrameSource: AnyObject {
    /// Called with each new picture, on a background queue.
    var onFrame: ((CIImage) -> Void)? { get set }
    func start(fps: Int)
    func stop()
}

final class PhoneCameraSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate,
                               AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    var onFrame: ((CIImage) -> Void)?
    /// Called with the microphone's raw sound and when it was heard (seconds on the
    /// CACurrentMediaTime clock), on the audio queue. Only while the microphone is on.
    var onAudio: ((CMSampleBuffer, CFTimeInterval) -> Void)?

    static let outputWidth = 1280, outputHeight = 720

    private let queue = DispatchQueue(label: "glassguard.camera")   // frames (and the blur) run here
    /// Turning the camera on/off and flipping run on their own queue, as Apple recommends: on the
    /// frame queue a flip had to wait behind frames being blurred (up to 1.3 s measured).
    private let sessionQueue = DispatchQueue(label: "glassguard.camera.session")
    private let output = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private(set) var position: AVCaptureDevice.Position =
        ProcessInfo.processInfo.arguments.contains("-glassguard-start-front") ? .front : .back   // developer check
    private var configured = false
    private var sending = false
    private var paused = false
    private var minInterval: CFTimeInterval = 1.0 / 15
    private var lastFrame: CFTimeInterval = 0
    private var lastSize = CGSize.zero
    private var flipAsked: CFTimeInterval = 0   // when the last flip was asked for (timing log)
    private var rotation: AVCaptureDevice.RotationCoordinator?   // keeps the picture level as the phone turns
    private var rotationWatch: NSKeyValueObservation?
    private let audioQueue = DispatchQueue(label: "glassguard.camera.audio")
    private let audioOutput = AVCaptureAudioDataOutput()
    private var micInput: AVCaptureDeviceInput?

    /// Ask for camera permission and turn the camera on (for the on-screen preview).
    func prepare(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else { DispatchQueue.main.async { completion(false) }; return }
            self.sessionQueue.async {
                let ok = self.configure()
                if ok && !self.paused && !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async { completion(ok) }
            }
        }
    }

    func start(fps: Int) { queue.async { self.minInterval = 1.0 / Double(fps); self.sending = true } }
    func stop() { queue.async { self.sending = false } }

    /// Turn the camera off when another source is chosen (saves battery, frees the camera).
    func pause() { sessionQueue.async { self.paused = true; if self.session.isRunning { self.session.stopRunning() } } }
    func resume() {
        sessionQueue.async {
            self.paused = false
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }

    /// Switch between the back and front camera. Works mid-stream: frames keep flowing.
    func flip(completion: ((AVCaptureDevice.Position) -> Void)? = nil) {
        let asked = CACurrentMediaTime()
        sessionQueue.async {
            let began = CACurrentMediaTime()
            let target: AVCaptureDevice.Position = self.position == .back ? .front : .back
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: target),
                  let newInput = try? AVCaptureDeviceInput(device: device) else { return }
            self.session.beginConfiguration()
            if let old = self.input { self.session.removeInput(old) }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.input = newInput
                self.position = target
                self.useFullPicture(device)
            } else if let old = self.input {
                self.session.addInput(old)   // couldn't switch: keep the old camera
            }
            self.session.commitConfiguration()
            let switched = CACurrentMediaTime()
            self.followRotation(of: self.input?.device ?? device)
            self.flipAsked = asked
            print(String(format: "[GlassGuard] flip timing: waited %.0f ms to start, switching took %.0f ms",
                         (began - asked) * 1000, (switched - began) * 1000))
            print("[GlassGuard] camera: now using the \(self.position == .front ? "front" : "back") camera")
            let now = self.position
            DispatchQueue.main.async { completion?(now) }
        }
    }

    /// Microphone on (a stream or recording started) or off. Needs microphone permission
    /// (asked for by the caller); without it this does nothing and the video carries on silent.
    func setMicrophone(_ on: Bool, completion: ((Bool) -> Void)? = nil) {
        sessionQueue.async {
            defer { let now = self.micInput != nil; DispatchQueue.main.async { completion?(now) } }
            if on == (self.micInput != nil) { return }
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }
            if !on {
                if let mic = self.micInput { self.session.removeInput(mic) }
                self.micInput = nil
                print("[GlassGuard] audio: microphone off")
                return
            }
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                  let device = AVCaptureDevice.default(for: .audio),
                  let mic = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(mic) else {
                print("[GlassGuard] audio: no microphone (permission off or not available), video only")
                return
            }
            self.session.addInput(mic)
            if !self.session.outputs.contains(self.audioOutput) {
                guard self.session.canAddOutput(self.audioOutput) else { self.session.removeInput(mic); return }
                self.audioOutput.setSampleBufferDelegate(self, queue: self.audioQueue)
                self.session.addOutput(self.audioOutput)
            }
            self.micInput = mic
            print("[GlassGuard] audio: microphone on (\(device.localizedName))")
        }
    }

    private func configure() -> Bool {
        if configured { return true }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        session.beginConfiguration()
        session.sessionPreset = .high   // replaced by the 4:3 mode in useFullPicture(_:)
        if session.canAddInput(input) { session.addInput(input); self.input = input }
        useFullPicture(device)
        output.alwaysDiscardsLateVideoFrames = true   // never queue old frames
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false   // not mirrored: text reads correctly for viewers
        }
        session.commitConfiguration()
        configured = true
        followRotation(of: device)
        return true
    }

    /// The camera's full 4:3 picture (1920 x 1440) at 30 fps, for the widest view once it's turned
    /// upright and cut to 16:9. Falls back to whatever mode the camera has if it lacks one.
    private func useFullPicture(_ device: AVCaptureDevice) {
        let candidates = device.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width == 1920 && d.height == 1440 && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 30 }
        }
        let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard let format = candidates.first(where: { CMFormatDescriptionGetMediaSubType($0.formatDescription) == fullRange })
                ?? candidates.first,
              (try? device.lockForConfiguration()) != nil else { return }
        device.activeFormat = format
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        device.unlockForConfiguration()
    }

    /// Keep the camera's picture level with the horizon as the phone turns (upright or sideways).
    /// A new camera gets a new connection, so this runs after every flip.
    private func followRotation(of device: AVCaptureDevice) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotation = coordinator
        let apply = { [weak self] (angle: CGFloat) in
            self?.queue.async {
                guard let self, let connection = self.output.connection(with: .video) else { return }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            }
        }
        apply(coordinator.videoRotationAngleForHorizonLevelCapture)
        print("[GlassGuard] camera: \(device.position == .front ? "front" : "back") camera follows the phone, "
              + "now \(Int(coordinator.videoRotationAngleForHorizonLevelCapture)) degrees")
        rotationWatch = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { c, _ in
            apply(c.videoRotationAngleForHorizonLevelCapture)
        }
    }

    // MARK: - Making every frame landscape 1280 x 720

    private let cropContext = CIContext(options: [.cacheIntermediates: false])
    private var cropPool: CVPixelBufferPool?

    /// Any camera frame -> a landscape 1280 x 720 frame. A wide picture is scaled (trimmed to
    /// exactly 16:9 if needed); an upright (tall) picture gives its middle 16:9 strip.
    /// Not private: the blur self-test pushes known pictures through it.
    func landscapeFrame(_ pixels: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CGFloat(CVPixelBufferGetWidth(pixels)), h = CGFloat(CVPixelBufferGetHeight(pixels))
        if Int(w) == Self.outputWidth && Int(h) == Self.outputHeight { return pixels }
        // The largest 16:9 area in the middle of the picture.
        let cropW = min(w, h * 16 / 9), cropH = cropW * 9 / 16
        let crop = CGRect(x: ((w - cropW) / 2).rounded(), y: ((h - cropH) / 2).rounded(),
                          width: cropW.rounded(), height: cropH.rounded())
        let scale = CGFloat(Self.outputWidth) / crop.width
        let image = CIImage(cvPixelBuffer: pixels)
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        if cropPool == nil {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: Self.outputWidth,
                                        kCVPixelBufferHeightKey as String: Self.outputHeight,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &cropPool)
        }
        guard let cropPool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, cropPool, &out)
        guard let out else { return nil }
        cropContext.render(image, to: out, bounds: CGRect(x: 0, y: 0, width: Self.outputWidth, height: Self.outputHeight),
                           colorSpace: CGColorSpaceCreateDeviceRGB())
        return out
    }

    // MARK: - Still pictures (guest scan)

    /// One still picture from the camera (for the guest face scan). Kept in memory only.
    /// Every waiting request gets the same next frame, and a request no frame answers within `timeout`
    /// gets nil (the camera is off or switching), so a guest scan can never wait forever. (There was
    /// one slot: a second scan's request replaced the first's, and the replaced one waited forever.)
    func snapshot(timeout: TimeInterval = 2, completion: @escaping (CGImage?) -> Void) {
        queue.async {
            let id = UUID()
            self.snapshotHandlers[id] = completion
            self.queue.asyncAfter(deadline: .now() + timeout) {
                if let late = self.snapshotHandlers.removeValue(forKey: id) { DispatchQueue.main.async { late(nil) } }
            }
        }
    }
    private var snapshotHandlers: [UUID: (CGImage?) -> Void] = [:]   // only on `queue`
    private let snapshotContext = CIContext()
    private var rawSnapshotHandler: ((CGImage?) -> Void)?

    /// The camera's next frame exactly as it arrives (no rotation or cropping), for the front
    /// camera check. Blocks the caller (not the camera) for at most 2 s.
    func rawSnapshotSync() -> CGImage? {
        let done = DispatchSemaphore(value: 0)
        var image: CGImage?
        queue.async { self.rawSnapshotHandler = { image = $0; done.signal() } }
        _ = done.wait(timeout: .now() + 2)
        return image
    }

    // MARK: - Frames from the camera

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {   // sound (audio queue)
            var heard = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if let clock = session.synchronizationClock { heard = CMSyncConvertTime(heard, from: clock, to: CMClockGetHostTimeClock()) }
            onAudio?(sampleBuffer, heard.seconds)
            return
        }
        guard let raw = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if flipAsked > 0 {
            print(String(format: "[GlassGuard] flip timing: first picture from the new camera %.0f ms after the tap",
                         (CACurrentMediaTime() - flipAsked) * 1000))
            flipAsked = 0
        }
        if let handler = rawSnapshotHandler {
            rawSnapshotHandler = nil
            let image = CIImage(cvPixelBuffer: raw)
            handler(snapshotContext.createCGImage(image, from: image.extent))
        }
        let size = CGSize(width: CVPixelBufferGetWidth(raw), height: CVPixelBufferGetHeight(raw))
        if size != lastSize {   // log when the camera's picture size changes (e.g. after a flip)
            lastSize = size
            print("[GlassGuard] camera: camera gives \(Int(size.width))x\(Int(size.height))"
                  + (size.width > size.height ? " (wide), scaled to 1280x720" : " (upright), middle strip cut to 1280x720"))
        }
        let wantsSnapshot = !snapshotHandlers.isEmpty
        guard sending || wantsSnapshot else { return }
        let now = CACurrentMediaTime()
        if !wantsSnapshot && now - lastFrame < minInterval * 0.9 { return }   // keep to the chosen frame rate
        guard let pixels = landscapeFrame(raw) else { return }

        if wantsSnapshot {
            let handlers = Array(snapshotHandlers.values)
            snapshotHandlers = [:]
            let image = CIImage(cvPixelBuffer: pixels)
            let still = snapshotContext.createCGImage(image, from: image.extent)   // copy: buffers get reused
            DispatchQueue.main.async { handlers.forEach { $0(still) } }
        }
        guard sending, now - lastFrame >= minInterval * 0.9 else { return }
        lastFrame = now
        onFrame?(CIImage(cvPixelBuffer: pixels))
    }
}
