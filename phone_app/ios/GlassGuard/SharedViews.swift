// Small views shared by the app's screens. Owner: Aryan.
//
// Pill: a rounded status label ("Streaming", "Error"...).
// CameraPreview: shows the live camera on screen (Apple's preview layer draws it directly).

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
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
