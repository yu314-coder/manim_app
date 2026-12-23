// PhotoSaver.swift — adds renders and screenshots to the photo library. It
// asks for permission the first time.
import Photos
import UIKit

nonisolated enum PhotoSaver {
    struct Denied: LocalizedError {
        var errorDescription: String? {
            "ManimStudio isn't allowed to add to Photos. You can change that in the Settings app."
        }
    }

    /// Whether Photos takes this kind of file at all.
    static func takes(_ file: URL) -> Bool {
        ["mp4", "mov", "m4v", "gif", "png", "jpg", "jpeg"].contains(file.pathExtension.lowercased())
    }

    /// The file as it is, not read as a picture first: a GIF would lose all
    /// its frames but one.
    static func save(_ file: URL) async throws {
        let kind: PHAssetResourceType = RenderOutputs.kind(of: file) == .video ? .video : .photo
        try await add { $0.addResource(with: kind, fileURL: file, options: nil) }
    }

    static func save(_ picture: UIImage) async throws {
        guard let data = picture.pngData() else { throw CocoaError(.fileWriteUnknown) }
        try await add { $0.addResource(with: .photo, data: data, options: nil) }
    }

    private static func add(_ resource: @escaping @Sendable (PHAssetCreationRequest) -> Void) async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard status == .authorized || status == .limited else { throw Denied() }
        try await PHPhotoLibrary.shared().performChanges { resource(.forAsset()) }
    }
}
