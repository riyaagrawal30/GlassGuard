// Small views shared by the app's screens. Owner: Aryan.
//
// Pill: a rounded status label ("Streaming", "Error"...).
// CameraPreview: shows the live camera on screen (Apple's preview layer draws it directly).
//   Only one CameraPreview per camera can be connected at a time, so the app never shows two:
//   the guest scan reuses the Stream tab's camera view (see GuestScanPanel).

import AVFoundation
import SwiftUI

struct Pill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .foregroundStyle(color)
            .overlay(Capsule().stroke(color, lineWidth: 1))
            .background(Capsule().fill(Color.black.opacity(0.4)))
    }
}

/// Shows the live camera on screen. Apple's preview layer draws it directly, so it costs almost nothing.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { PreviewView.onScreen.add(self) } else { PreviewView.onScreen.remove(self) }
        }
        static let onScreen = NSHashTable<PreviewView>.weakObjects()
    }

    /// Developer check: is each camera view on screen still receiving the camera?
    static func report(_ label: String) {
        let views = PreviewView.onScreen.allObjects
        print("[GlassGuard] preview check (\(label)): \(views.count) camera view(s) on screen")
        for (i, v) in views.enumerated() {
            let c = v.previewLayer.connection
            print("[GlassGuard]   view \(i + 1): connected \(c != nil), enabled \(c?.isEnabled ?? false), "
                  + "receiving \(c?.isActive ?? false), session running \(v.previewLayer.session?.isRunning ?? false)")
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
