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
    @State private var looked = 0.0   // how much of the clip has been looked at (0-1)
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
                    if looked < 1 {
                        ProgressView("Finding faces and signs… \(Int(looked * 100))%", value: looked)
                    } else {
                        ProgressView("Saving blurred video…")
                    }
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
            looked = 0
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
                    var shown = 0
                    output = try await ImportBlur.export(clip.url, guests: approved) { part in
                        let percent = Int(part * 100)
                        guard percent != shown else { return }
                        shown = percent
                        Task { @MainActor in looked = part }
                    }
                    looked = 1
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

enum VideoImportError: LocalizedError {
    case unreadable, frameRender, exportFailed

    var errorDescription: String? {
        switch self {
        case .unreadable: return "GlassGuard couldn't open this video."
        case .frameRender: return "GlassGuard couldn't process a frame. No video was exported."
        case .exportFailed: return "GlassGuard couldn't export the blurred video."
        }
    }
}
