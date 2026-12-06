import AVFoundation
import CoreImage
import CoreTransferable
import PhotosUI
import SwiftUI

struct VideoImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var guests: GuestsStore
    @State private var useApprovedGuests = false
    @State private var selection: PhotosPickerItem?
    @State private var exporting = false
    @State private var output: URL?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "film").font(.system(size: 44)).foregroundStyle(GlassGuardPalette.purple)
                Text("Import your Meta glasses clip to Photos first. GlassGuard processes it on this iPhone and keeps the original audio.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Toggle("Use approved guests", isOn: $useApprovedGuests)
                    .tint(GlassGuardPalette.purple)
                    .disabled(exporting || guests.guests.isEmpty)
                if guests.guests.isEmpty {
                    Text("Scan guests on the Stream screen before importing a clip.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                PhotosPicker(selection: $selection, matching: .videos) {
                    Label("Choose video from Photos", systemImage: "photo.on.rectangle")
                }
                .buttonStyle(.borderedProminent)
                .tint(GlassGuardPalette.purple)
                .disabled(exporting)
                if exporting {
                    ProgressView("Blurring video…")
                }
                if let output {
                    ShareLink(item: output) {
                        Label("Share blurred video", systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .padding(.horizontal, 16)
                            .background(.white, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(GlassGuardPalette.background.ignoresSafeArea())
            .navigationTitle("Import video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(exporting)
                }
            }
        }
        .interactiveDismissDisabled(exporting)
        .onChange(of: selection) { _, item in
            guard let item, !exporting else { return }
            exporting = true
            error = nil
            removeOutput()
            let approved = useApprovedGuests
                ? guests.guests.map { GuestPrint(number: $0.number, prints: $0.prints) }
                : []
            Task {
                defer {
                    selection = nil
                    exporting = false
                }
                do {
                    guard let clip = try await item.loadTransferable(type: ImportedClip.self) else {
                        throw VideoImportError.unreadable
                    }
                    defer { try? FileManager.default.removeItem(at: clip.url) }
                    output = try await VideoRedactor.export(clip.url, guests: approved)
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
        .onDisappear { removeOutput() }
    }

    private func removeOutput() {
        if let output { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
        output = nil
    }
}

private struct ImportedClip: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: url)
            return ImportedClip(url: url)
        }
    }
}

private enum VideoImportError: LocalizedError {
    case unreadable, frameRender, exportFailed

    var errorDescription: String? {
        switch self {
        case .unreadable: return "GlassGuard couldn't open this video."
        case .frameRender: return "GlassGuard couldn't process a frame. No video was exported."
        case .exportFailed: return "GlassGuard couldn't export the blurred video."
        }
    }
}

// AVFoundation may request several frames at once. Serialize access to the blur pipeline.
private final class VideoRedactor: @unchecked Sendable {
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let blur = PhoneBlurPipeline(offline: true)

    private init(guests: [GuestPrint]) {
        blur.setGuests(guests)
    }

    private func render(_ request: AVAsynchronousCIImageFilteringRequest) {
        lock.lock()
        defer { lock.unlock() }
        let extent = request.sourceImage.extent.integral
        var pixels: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, Int(extent.width), Int(extent.height),
                                  kCVPixelFormatType_32BGRA, attributes, &pixels) == kCVReturnSuccess,
              let pixels else {
            request.finish(with: VideoImportError.frameRender)
            return
        }
        let source = request.sourceImage.transformed(by: .init(translationX: -extent.minX, y: -extent.minY))
        context.render(source, to: pixels)
        guard let frame = blur.process(pixels, presentationTime: request.compositionTime.seconds) else {
            request.finish(with: VideoImportError.frameRender)
            return
        }
        let result = CIImage(cvPixelBuffer: frame.buffer)
            .transformed(by: .init(translationX: extent.minX, y: extent.minY))
        request.finish(with: result, context: context)
    }

    static func export(_ input: URL, guests: [GuestPrint]) async throws -> URL {
        let asset = AVURLAsset(url: input)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty,
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality),
              session.supportedFileTypes.contains(.mp4) else { throw VideoImportError.unreadable }

        let redactor = VideoRedactor(guests: guests)
        session.videoComposition = AVVideoComposition(asset: asset) { request in
            redactor.render(request)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("GlassGuard Protected.mp4")
        session.outputURL = output
        session.outputFileType = .mp4
        do {
            await session.export()
            guard session.status == .completed else { throw session.error ?? VideoImportError.exportFailed }
            return output
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}
