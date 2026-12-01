// The app's one screen. Owner: Aryan.
//
// Top: status (connected? frames per second sent).
// Middle: either your own camera, or "What viewers see" (the blurred frames coming back
//         from the server, with how old they are).
// Bottom: which server (found automatically), camera or test pattern, quality, Start/Stop.

import AVFoundation
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: RelayModel
    @EnvironmentObject var finder: ServerFinder
    @State private var askAddress = false
    @State private var addressText = ""

    var body: some View {
        VStack(spacing: 12) {
            header
            Picker("View", selection: $model.viewMode) {
                ForEach(ViewMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            video
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            controls
        }
        .padding()
        .background(Color(red: 0.06, green: 0.07, blue: 0.08).ignoresSafeArea())
        .alert("Server address", isPresented: $askAddress) {
            TextField("10.0.0.5:8000", text: $addressText)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Use") { model.useManualAddress(addressText) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only needed if the server isn't found by itself. Type the address the server printed after \"Dashboard:\".")
        }
    }

    private var header: some View {
        HStack {
            Text("GlassGuard").font(.title2.bold())
            Spacer()
            Pill(text: model.sending ? (model.connected ? "Sending" : "Connecting") : "Not sending",
                 color: model.sending ? (model.connected ? .green : .orange) : .gray)
            Pill(text: String(format: "%.0f fps", model.sentFPS), color: .gray)
        }
    }

    @ViewBuilder private var video: some View {
        switch model.viewMode {
        case .camera:
            if model.source == .phoneCamera && model.cameraReady {
                CameraPreview(session: model.camera.session)
            } else if model.source == .testPattern {
                Placeholder(text: model.hasCamera ? "Sending a moving test pattern instead of the camera."
                                                  : "No camera here (simulator), so a moving test pattern is sent.")
            } else {
                Placeholder(text: "Waiting for camera access…")
            }
        case .viewers:
            if let image = model.viewerImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .overlay(alignment: .topTrailing) {
                        if let delay = model.viewerDelayMs {
                            Pill(text: delay < 0 ? "On hold: no camera frames" : "\(delay) ms behind",
                                 color: delay < 0 || delay > 500 ? .orange : .green).padding(8)
                        }
                    }
            } else {
                Placeholder(text: model.selected == nil ? "No server yet." : "Waiting for frames from the server…")
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Menu {
                ForEach(finder.servers) { server in
                    Button(server.name) { model.selected = server }
                }
                Button("Enter address…") { askAddress = true }
            } label: {
                Row(title: "Server", value: model.selected?.name ?? "Searching…")
            }
            if model.selected == nil {
                Text(finder.state).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            } else if model.selected?.reachable == false {
                Text("Found your Mac, but the phone can't reach it on this network (campus Wi-Fi often blocks this). "
                     + "Use your iPhone's Personal Hotspot, then restart the server.")
                    .font(.footnote).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.hasCamera {
                Picker("Source", selection: $model.source) {
                    ForEach(SourceKind.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(model.sending)
            }
            Menu {
                ForEach(Quality.all) { q in Button(q.label) { model.quality = q } }
            } label: {
                Row(title: "Quality", value: model.quality.label)
            }
            .disabled(model.sending)

            Text(model.status).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)

            Button {
                model.sending ? model.stop() : model.start()
            } label: {
                Text(model.sending ? "Stop" : "Start sending")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(model.sending ? Color.red.opacity(0.85) : Color(red: 0.31, green: 0.82, blue: 0.77))
                    .foregroundStyle(model.sending ? .white : .black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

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

private struct Row: View {
    let title: String
    let value: String
    var body: some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).lineLimit(1).foregroundStyle(.primary)
            Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
    }
}

private struct Placeholder: View {
    let text: String
    var body: some View {
        Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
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
