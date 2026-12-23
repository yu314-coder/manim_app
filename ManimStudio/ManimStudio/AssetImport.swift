// AssetImport.swift — files on their way into Documents/Assets, and the code
// that uses them. A scene loads an asset by its name: the render wrapper in
// PythonRuntime.swift sets config.assets_dir to that folder.
//
// manim reads pictures with Pillow, which knows PNG, JPEG, GIF and BMP here,
// and it takes no notice of the orientation a camera writes in a photo. So a
// picture of any other kind (HEIC, WebP, …), or one lying on its side, is
// saved again as one that comes out right.
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum AssetImport {
    static var folder: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = documents.appendingPathComponent("Assets", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: files

    /// Copies `file` into `target`. The same file again isn't copied again;
    /// another one by its name gets a number.
    static func copy(_ file: URL, to target: URL) throws -> URL {
        let there = target.appendingPathComponent(file.lastPathComponent)
        if FileManager.default.contentsEqual(atPath: file.path, andPath: there.path) { return there }
        let copy = unused(file.lastPathComponent, in: target)
        try FileManager.default.copyItem(at: file, to: copy)
        return copy
    }

    /// `name` in `target`, or "name (2)" and so on if that is taken.
    static func unused(_ name: String, in target: URL) -> URL {
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var url = target.appendingPathComponent(name)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = target.appendingPathComponent(ext.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(ext)")
            number += 1
        }
        return url
    }

    // MARK: pictures

    static func isPicture(_ file: URL) -> Bool {
        UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true
    }

    static func isSound(_ file: URL) -> Bool {
        UTType(filenameExtension: file.pathExtension)?.conforms(to: .audio) == true
    }

    /// `file` as manim can load it: itself, or a converted copy in the
    /// temporary folder.
    static func loadable(_ file: URL) throws -> URL {
        guard file.pathExtension.lowercased() != "svg" else { return file }   // SVGMobject
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int
        else { throw CocoaError(.fileReadCorruptFile) }
        let type = CGImageSourceGetType(source) as String? ?? ""
        let upright = (info[kCGImagePropertyOrientation] as? Int ?? 1) == 1
        let known: [UTType] = [.png, .jpeg, .gif, .bmp]
        if upright, known.contains(where: { $0.identifier == type }) { return file }

        // The "thumbnail" is the whole picture, turned the right way up.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ]
        guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let kind: UTType = info[kCGImagePropertyHasAlpha] as? Bool == true ? .png : .jpeg
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(file.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(kind == .png ? "png" : "jpg")
        guard let destination = CGImageDestinationCreateWithURL(copy as CFURL, kind.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, picture, [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            // In sRGB: Pillow doesn't look at a wider colour space either.
            kCGImageDestinationOptimizeColorForSharing: true,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return copy
    }

    // MARK: code

    /// Code that uses `file`, which goes into Assets first if it isn't there
    /// yet or manim couldn't load it as it is.
    static func code(using file: URL) throws -> String {
        let folder = folder.standardizedFileURL
        var asset = isPicture(file) ? try loadable(file) : file
        if !asset.standardizedFileURL.path.hasPrefix(folder.path + "/") {
            // Beside the picture it was made from, or at the top.
            let parent = file.deletingLastPathComponent().standardizedFileURL
            asset = try copy(asset, to: parent.path.hasPrefix(folder.path + "/") ? parent : folder)
        }
        let path = asset.standardizedFileURL.path.dropFirst(folder.path.count + 1)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        guard isPicture(asset) else {
            return isSound(asset) ? "self.add_sound(\"\(path)\")" : "\"\(path)\""
        }
        let name = variable(for: asset)
        let object = asset.pathExtension.lowercased() == "svg"
            ? "SVGMobject(\"\(path)\")" : "ImageMobject(\"\(path)\").scale_to_fit_height(4)"
        return "\(name) = \(object)\nself.play(FadeIn(\(name)))"
    }

    /// The file's name as a Python variable: "My Photo-2.png" → my_photo_2.
    static func variable(for file: URL) -> String {
        let stem = file.deletingPathExtension().lastPathComponent.lowercased()
        let name = String(stem.map { $0.isASCII && ($0.isLetter || ("0"..."9").contains($0)) ? $0 : "_" })
            .split(separator: "_").joined(separator: "_")
        guard let first = name.first else { return "picture" }
        return first.isLetter && !taken.contains(name) ? name : "picture_\(name)"
    }

    private static let taken: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else",
        "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal", "not",
        "or", "pass", "raise", "return", "try", "while", "with", "yield",
        "self", "config", "manim", "np",
    ]
}
