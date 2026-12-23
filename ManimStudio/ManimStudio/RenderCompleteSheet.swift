// RenderCompleteSheet.swift — comes up when a Final render has finished, also
// one that finished while the app was in the background (RenderNotifier tells
// the user): save it to Files or Photos, or share it. Each makes a copy. The
// render itself stays in Documents/ToolOutputs, and so in History.
import SwiftUI

struct RenderCompleteSheet: View {
    let url: URL

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var thumbs = RenderThumbnailCache.shared
    @ObservedObject private var infos = RenderMediaInfoCache.shared
    @State private var showExporter = false
    @State private var showShare = false
    @State private var saving = false
    @State private var saved: String?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    HStack(spacing: 14) {
                        thumbnail
                        VStack(alignment: .leading, spacing: 4) {
                            Text(url.lastPathComponent)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(2).truncationMode(.middle)
                            Text(details)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, 4)

                    actionButton("Save to Files…", icon: "folder.badge.plus", tint: .blue) { showExporter = true }
                    if PhotoSaver.takes(url) {
                        actionButton("Save to Photos", icon: "photo.on.rectangle.angled", tint: .pink,
                                     busy: saving, action: saveToPhotos)
                            .disabled(saving)
                    }
                    actionButton("Share…", icon: "square.and.arrow.up", tint: .indigo) { showShare = true }

                    if let saved {
                        Label(saved, systemImage: "checkmark").foregroundStyle(.green)
                    } else if let problem {
                        Text(problem).foregroundStyle(.red).multilineTextAlignment(.center)
                    }
                    Text("It also stays in History until you delete it there.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 12))
                .padding(16)
            }
            .navigationTitle("Render complete")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .background(
                DocumentPicker(isPresented: $showExporter, saving: url) { finish("Saved to Files") }
            )
            .sheet(isPresented: $showShare) {
                // Closing it without sharing leaves the choice open.
                ShareSheet(items: [url]) { shared in
                    if shared { finish("Shared") }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            thumbs.request(for: url)
            infos.request(for: url)
        }
    }

    private var thumbnail: some View {
        ZStack {
            Color.black
            if let image = thumbs.image(for: url) {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.green)
            }
        }
        .frame(width: 128, height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }

    private var details: String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        return [infos.info(for: url)?.summary, size].compactMap { $0 }.joined(separator: " · ")
    }

    private func actionButton(_ title: String, icon: String, tint: Color, busy: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 8).fill(tint))
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.primary)
                Spacer()
                if busy {
                    ProgressView()
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground)))
        }
        .buttonStyle(.plain)
    }

    private func saveToPhotos() {
        saving = true
        problem = nil
        Task {
            do {
                try await PhotoSaver.save(url)
                finish("Saved to Photos")
            } catch let error as PhotoSaver.Denied {
                problem = error.localizedDescription
            } catch {
                // Photos turns down what it can't play back: a very large
                // video may not decode on this device. Files takes anything.
                problem = "Photos couldn't take it (\(error.localizedDescription)). Save it to Files instead."
            }
            saving = false
        }
    }

    /// Shows what was done for a moment, then gets out of the way.
    private func finish(_ message: String) {
        guard saved == nil else { return }
        problem = nil
        saved = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { dismiss() }
    }
}
