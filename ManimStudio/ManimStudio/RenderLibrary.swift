// RenderLibrary.swift — the past renders as the app shows them: History, the
// Present cover, the header, System. RenderOutputs has the files themselves.
//
// Thumbnailing is deliberately SERIAL. AVAssetImageGenerator decodes at
// the asset's native resolution regardless of `maximumSize` — that cap
// only bounds the image it hands back. With 14K on the quality ladder a
// single decoded frame is ~388 MB, so generating a screenful of
// thumbnails concurrently would be several gigabytes in flight and a
// certain jetsam. Funnelling every request through one actor means at
// most one full-size frame exists at a time.
import Foundation
import AVFoundation
import ImageIO
import UIKit
import Combine

// MARK: - Store

/// Every result on disk, newest first. One for the app, so History, Present
/// and the header agree, and deleting in one shows in the others.
final class RenderLibraryStore: ObservableObject {
    static let shared = RenderLibraryStore()

    @Published private(set) var items: [RenderItem] = []
    /// The ones AVPlayer can play, for Present.
    @Published private(set) var videos: [RenderItem] = []
    /// The first look at the disk is done, so an empty list means none.
    @Published private(set) var scanned = false

    var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }

    /// When the render in progress began. Its files aren't listed, and can't
    /// be deleted, until it is over.
    private var running: Date?

    /// All file work, in order, off the main thread.
    private let files = DispatchQueue(label: "renders.files", qos: .userInitiated)

    private init() {}

    /// Once at launch: what earlier runs left over goes (one that was cut
    /// short, say), then the list is read.
    func start() { tidy() }

    func refresh() { change {} }

    func renderStarted() { running = .now }

    func renderEnded() {
        running = nil
        tidy()
    }

    func delete(_ item: RenderItem) { change { RenderOutputs.delete(item) } }

    func deleteAll(then: @escaping () -> Void = {}) {
        let date = running ?? .now
        change({ RenderOutputs.deleteAll(before: date) }, then: then)
    }

    /// The date is taken here, not when the work gets its turn: a render
    /// started in between must not be tidied while it runs.
    private func tidy() {
        let date = Date.now
        change { RenderOutputs.tidy(before: date) }
    }

    /// Runs `work` on the files, then reads the list again.
    private func change(_ work: @escaping @Sendable () -> Void, then: @escaping () -> Void = {}) {
        let date = running
        files.async {
            work()
            let found = RenderOutputs.all(before: date ?? .distantFuture)
            DispatchQueue.main.async {
                self.items = found
                self.videos = found.filter { $0.kind == .video && $0.url.pathExtension.lowercased() != "webm" }
                self.scanned = true
                then()
            }
        }
    }
}

// MARK: - Thumbnails

/// One-at-a-time frame extraction. See the file header for why this is an
/// actor rather than a pile of concurrent Tasks.
private actor ThumbnailGenerator {
    static let shared = ThumbnailGenerator()

    /// Where in a render to look for something to show. Most has been drawn
    /// late in it, though a scene may clear the screen before it ends, and
    /// it nearly always opens on nothing.
    private nonisolated static let places = [0.7, 0.45, 0.9, 0.2]

    func thumbnail(for url: URL) async -> UIImage? {
        switch RenderOutputs.kind(of: url) {
        case .image: return picture(url)
        case .page:  // The page of an HTML render plays the video beside it.
            guard let video = RenderOutputs.video(of: url) else { return nil }
            return await frame(of: video)
        default:     return await frame(of: url)
        }
    }

    private func frame(of video: URL) async -> UIImage? {
        let asset = AVURLAsset(url: video)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 480, height: 480)
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        // Any frame around there will do, which saves decoding. Not a whole
        // second off, or a short clip would show its first, empty one.
        let around = CMTime(seconds: min(1, duration * 0.08), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = around
        gen.requestedTimeToleranceAfter = around

        var first: CGImage?
        for place in Self.places {
            let time = CMTime(seconds: duration * place, preferredTimescale: 600)
            guard let frame = try? await gen.image(at: time).image else { continue }
            if Self.showsSomething(frame) { return UIImage(cgImage: frame) }
            first = first ?? frame
        }
        return first.map { UIImage(cgImage: $0) }
    }

    /// A PNG, or a frame of a GIF.
    private func picture(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        var first: CGImage?
        for place in count > 1 ? Self.places : [0] {
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, Int(Double(count) * place), [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
            ] as CFDictionary) else { continue }
            if Self.showsSomething(image) { return UIImage(cgImage: image) }
            first = first ?? image
        }
        return first.map { UIImage(cgImage: $0) }
    }

    /// Not one colour all over.
    private nonisolated static func showsSomething(_ image: CGImage) -> Bool {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return true }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // The pixels are the context's, and go with it.
        return withExtendedLifetime(context) {
            guard let data = context.data else { return true }
            let greys = UnsafeRawBufferPointer(start: data, count: width * height)
            guard let darkest = greys.min(), let lightest = greys.max() else { return true }
            return lightest - darkest > 24
        }
    }
}

/// Memory-only thumbnail cache. Views call `request(for:)` when a cell
/// appears and read `image(for:)` on redraw.
///
/// Bounded, because a long-lived studio accumulates renders: each cached
/// frame is a 480x270-ish CGImage (~0.5 MB), so an uncapped dictionary
/// over a few hundred clips would quietly cost more than the video being
/// presented. Oldest-inserted entries are dropped first; anything evicted
/// is regenerated if the user scrolls back to it.
final class RenderThumbnailCache: ObservableObject {
    static let shared = RenderThumbnailCache()

    private static let capacity = 40      // ~20 MB worst case

    @Published private var images: [URL: UIImage] = [:]
    /// Insertion order, oldest first — the eviction queue.
    private var order: [URL] = []
    private var inFlight: Set<URL> = []
    private var failed: Set<URL> = []

    private init() {}

    func image(for url: URL) -> UIImage? { images[url] }

    func request(for url: URL) {
        guard images[url] == nil, !inFlight.contains(url), !failed.contains(url) else { return }
        inFlight.insert(url)
        Task {
            let img = await ThumbnailGenerator.shared.thumbnail(for: url)
            self.inFlight.remove(url)
            guard let img else {
                // Don't retry forever on a file we can't decode.
                self.failed.insert(url)
                return
            }
            self.store(img, for: url)
        }
    }

    private func store(_ img: UIImage, for url: URL) {
        images[url] = img
        order.append(url)
        while order.count > Self.capacity {
            let oldest = order.removeFirst()
            // Guard against evicting a URL that was re-requested and
            // re-appended after this entry was queued.
            if !order.contains(oldest) { images.removeValue(forKey: oldest) }
        }
    }
}

// MARK: - Media details

/// What a finished render actually is, read back off the file. The render
/// settings that produced it aren't stored anywhere alongside the mp4, so
/// the container is the only evidence of what you got — which matters most
/// exactly when it disagrees with what you asked for (a 14K request that
/// fell back to software mpeg4, say, or a custom size rounded to even).
struct RenderMediaInfo: Equatable {
    var width: Int
    var height: Int
    var fps: Double
    var duration: Double        // seconds
    var codec: String
    var dataRateMbps: Double

    /// Ladder name ("4K", "14K") when the pixels match a rung exactly,
    /// else nil — a custom resolution has no name.
    var qualityLabel: String? { RenderResolution.qualityLabel(width: width, height: height) }

    var resolutionText: String { "\(width)×\(height)" }

    var durationText: String {
        let t = Int(duration.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    /// "4K · 3840×2160 · H.264 · 60 fps · 0:24 · 12.4 Mb/s"
    var summary: String {
        var parts: [String] = []
        if let q = qualityLabel { parts.append(q) } else { parts.append("Custom") }
        parts.append(resolutionText)
        parts.append(codec)
        if fps > 0 { parts.append("\(Int(fps.rounded())) fps") }
        if duration > 0 { parts.append(durationText) }
        if dataRateMbps > 0 { parts.append(String(format: "%.1f Mb/s", dataRateMbps)) }
        return parts.joined(separator: " · ")
    }

    /// Short badge for a filmstrip thumbnail: the rung name, or the pixel
    /// height for anything off-ladder.
    var badge: String { qualityLabel ?? "\(height)p" }
}

/// Reads and caches track metadata. Cheap next to thumbnailing — this only
/// parses the container, it never decodes a frame — so it is not serialized.
final class RenderMediaInfoCache: ObservableObject {
    static let shared = RenderMediaInfoCache()

    @Published private var infos: [URL: RenderMediaInfo] = [:]
    private var inFlight: Set<URL> = []
    private var failed: Set<URL> = []

    private init() {}

    func info(for url: URL) -> RenderMediaInfo? { infos[url] }

    func request(for url: URL) {
        guard infos[url] == nil, !inFlight.contains(url), !failed.contains(url) else { return }
        inFlight.insert(url)
        Task {
            let got = await Self.load(url)
            self.inFlight.remove(url)
            if let got { self.infos[url] = got } else { self.failed.insert(url) }
        }
    }

    private static func load(_ url: URL) async -> RenderMediaInfo? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize)
        else { return nil }

        // naturalSize ignores rotation; applying the transform gives the
        // dimensions as presented, which is what the pixel-size lookup and
        // the on-screen readout should both use.
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let shown = size.applying(transform)
        let w = Int(abs(shown.width).rounded())
        let h = Int(abs(shown.height).rounded())

        let fps = Double((try? await track.load(.nominalFrameRate)) ?? 0)
        let rate = Double((try? await track.load(.estimatedDataRate)) ?? 0)
        let dur = (try? await asset.load(.duration))?.seconds ?? 0

        var codec = "—"
        if let fds = try? await track.load(.formatDescriptions), let fd = fds.first {
            codec = Self.codecName(CMFormatDescriptionGetMediaSubType(fd))
        }

        return RenderMediaInfo(
            width: w, height: h,
            fps: fps,
            duration: dur.isFinite ? dur : 0,
            codec: codec,
            dataRateMbps: rate > 0 ? rate / 1_000_000 : 0)
    }

    /// FourCC → the name the app's own encoder picker uses, so what the
    /// file says lines up with what you selected.
    private static func codecName(_ code: FourCharCode) -> String {
        switch code {
        case kCMVideoCodecType_H264:               return "H.264"
        case kCMVideoCodecType_HEVC:               return "HEVC"
        case kCMVideoCodecType_MPEG4Video:         return "mpeg4"
        case kCMVideoCodecType_Animation:          return "qtrle (alpha)"
        case kCMVideoCodecType_AppleProRes4444:    return "ProRes 4444"
        case kCMVideoCodecType_AppleProRes422:     return "ProRes 422"
        case kCMVideoCodecType_JPEG:               return "JPEG"
        default:
            // Print unknown types as their FourCC rather than "unknown" —
            // e.g. hev1 vs hvc1 is exactly the kind of tagging detail that
            // has bitten this app before.
            let b = [UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
                     UInt8((code >> 8) & 0xff), UInt8(code & 0xff)]
            let s = String(bytes: b, encoding: .ascii)?
                .trimmingCharacters(in: .whitespaces) ?? "?"
            return s.isEmpty ? "—" : s
        }
    }
}
