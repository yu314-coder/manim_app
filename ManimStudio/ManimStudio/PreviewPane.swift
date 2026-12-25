// PreviewPane.swift — the last render, with its name and size above it.
//
// It plays in a WKWebView and not in AVPlayer: given a file that had only just
// been finished, AVPlayer now and then came up with a "valid URL, no tracks"
// item and stayed black, mostly for renders over ~5 MB or ~10 s. WebKit reads
// the file as any program does, and shows GIFs, pictures and pages as well.
import SwiftUI
import Combine
import AVKit
import AVFoundation
import UIKit
import WebKit

struct PreviewPane: View {
    @ObservedObject private var theme = ThemeManager.shared   // accent → live retint
    @Binding var videoURL: URL?
    /// The view it plays in, which a screenshot asks for the time it is at.
    @StateObject private var player = PreviewPlayer()
    @State private var fullscreen: Fullscreen?
    @State private var share: SharedPicture?
    @State private var toast: String?
    @State private var toastEnds: Task<Void, Never>?
    /// The size on disk. Read when the file changes, not in `body`, which
    /// runs often during a render.
    @State private var fileSizeText: String?

    private struct Fullscreen: Identifiable {
        let id = UUID()
        let url: URL
        let time: Double
    }

    private struct SharedPicture: Identifiable {
        let id = UUID()
        let picture: UIImage
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "play.rectangle")
                    .font(.system(size: 11)).foregroundStyle(Theme.accentSecondary)
                Text("Preview").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Group {
                    toolBtn("camera", "Screenshot") { takeScreenshot() }
                    toolBtn("arrow.up.left.and.arrow.down.right", "Fullscreen") { goFullscreen() }
                }
                .disabled(videoURL == nil)
                .opacity(videoURL == nil ? 0.4 : 1)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.bgSecondary)
            .overlay(Rectangle().fill(Theme.borderSubtle).frame(height: 1), alignment: .bottom)

            // File info bar
            HStack {
                Image(systemName: "doc").font(.system(size: 10)).foregroundStyle(Theme.textDim)
                Text(videoURL?.lastPathComponent ?? "—")
                    .font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if let sizeText = fileSizeText {
                    Text(sizeText)
                        .font(.system(size: 10)).foregroundStyle(Theme.textDim)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Theme.bgTertiary)

            if let url = videoURL {
                // A new view for a new file.
                PreviewWebView(file: url, player: player).id(url)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "film")
                        .font(.system(size: 56))
                        .foregroundStyle(Theme.textDim)
                    Text("No Preview")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    Text("Render or preview an animation")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textDim)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.bgPrimary)
            }
        }
        .background(Theme.bgPrimary)
        .task(id: videoURL) { refreshFileSize() }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10)
                        .fill(Color.black.opacity(0.78)))
                    .padding(.horizontal, 12)
                    .padding(.top, 56)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .fullScreenCover(item: $fullscreen) { shown in
            FullscreenView(url: shown.url, time: shown.time) { fullscreen = nil }
        }
        .onChange(of: fullscreen?.id) { _, id in
            // Not twice at once, with the sound of both.
            player.run(id == nil ? "play()" : "pause()")
        }
        .sheet(item: $share) { ShareSheet(items: [$0.picture]) }
    }

    private func refreshFileSize() {
        let size = videoURL.flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64
        }
        fileSizeText = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
    }

    // MARK: actions

    private func goFullscreen() {
        guard let url = videoURL else { return }
        Task { fullscreen = Fullscreen(url: url, time: await player.time()) }
    }

    /// Saves what is on show to Photos: the frame a video is at, or the
    /// picture itself. Where Photos may not be used, it is shared instead.
    private func takeScreenshot() {
        guard let url = videoURL else { return }
        Task {
            do {
                if RenderOutputs.kind(of: url) == .image {
                    try await PhotoSaver.save(url)
                } else {
                    guard let frame = await currentFrame(of: url) else {
                        return flash("The picture couldn't be taken")
                    }
                    do {
                        try await PhotoSaver.save(frame)
                    } catch is PhotoSaver.Denied {
                        share = SharedPicture(picture: frame)
                        return
                    }
                }
                flash("✓ Saved to Photos")
            } catch {
                flash("Not saved: \(error.localizedDescription)")
            }
        }
    }

    private func currentFrame(of url: URL) async -> UIImage? {
        // The page of an HTML render plays the video beside it. Any other
        // page is taken as it is on the screen.
        guard let video = RenderOutputs.kind(of: url) == .page ? RenderOutputs.video(of: url) : url else {
            return try? await player.webView?.takeSnapshot(configuration: nil)
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: await player.time(), preferredTimescale: 6000)
        guard let frame = try? await generator.image(at: time).image else { return nil }
        return UIImage(cgImage: frame)
    }

    private func flash(_ message: String) {
        withAnimation(.easeOut(duration: 0.2)) { toast = message }
        // The one before must not take this one down early.
        toastEnds?.cancel()
        toastEnds = Task {
            try? await Task.sleep(for: .seconds(message.hasPrefix("✓") ? 1.8 : 4))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) { toast = nil }
        }
    }

    private func toolBtn(_ icon: String, _ tooltip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bgTertiary))
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }
}

// MARK: - Full screen

/// A video in the system's player (AirPlay, picture in picture, scrubbing),
/// from where the preview was. Anything else as in the preview. Closed from a
/// bar above it: the player has its own controls in every corner.
private struct FullscreenView: View {
    let url: URL
    let time: Double
    let close: () -> Void

    @State private var player = AVPlayer()

    private var video: URL? {
        switch RenderOutputs.kind(of: url) {
        case .video: return url
        case .page:  return RenderOutputs.video(of: url)
        default:     return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(.white.opacity(0.18)))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                Text(url.lastPathComponent)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)

            if let video {
                SystemPlayer(player: player)
                    .onAppear {
                        player.replaceCurrentItem(with: AVPlayerItem(url: video))
                        player.seek(to: CMTime(seconds: time, preferredTimescale: 6000),
                                    toleranceBefore: .zero, toleranceAfter: .zero)
                        player.play()
                    }
                    .onDisappear { player.pause() }
                    .modifier(PlaysOn(player: player) { LastSession.keep(time: $0, playing: $1, of: url) })
                    .ignoresSafeArea(edges: [.horizontal, .bottom])
            } else {
                PreviewWebView(file: url, player: PreviewPlayer())
                    .ignoresSafeArea(edges: [.horizontal, .bottom])
            }
        }
        .background(Color.black.ignoresSafeArea())
    }
}

/// iOS stops the player when the app leaves the screen. This starts it again
/// when the app is back, if it was playing.
struct PlaysOn: ViewModifier {
    let player: AVPlayer
    /// Told the time, and whether it was playing, when the app is left.
    var leaving: (Double, Bool) -> Void = { _, _ in }
    @State private var wasPlaying = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                wasPlaying = player.rate != 0
                let time = player.currentTime().seconds
                if time.isFinite { leaving(time, wasPlaying) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                if wasPlaying { player.play() }
                wasPlaying = false
            }
    }
}

private struct SystemPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}
}

// MARK: - The web view

/// The video on show, for what is outside the web view.
final class PreviewPlayer: ObservableObject {
    fileprivate(set) weak var webView: WKWebView?

    /// Where the video is, in seconds. 0 for anything that isn't one.
    func time() async -> Double {
        let time = try? await webView?.evaluateJavaScript("document.getElementById('v')?.currentTime ?? 0")
        return (time as? NSNumber)?.doubleValue ?? 0
    }

    /// Calls the video element, if there is one.
    func run(_ call: String) {
        webView?.evaluateJavaScript("document.getElementById('v')?.\(call); 0", completionHandler: nil)
    }
}

private struct PreviewWebView: UIViewRepresentable {
    let file: URL
    let player: PreviewPlayer

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "player")
    }

    /// Remembers where the video is, and loads the page again when iOS has
    /// ended its process, which left a blank preview.
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        private let file: URL
        weak var web: WKWebView?
        var reload: () -> Void = {}
        private var loaded = Date()
        private var reloadOnReturn = false

        init(file: URL) {
            self.file = file
            super.init()
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(leaving),
                               name: UIApplication.willResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(back),
                               name: UIApplication.didBecomeActiveNotification, object: nil)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let time = body["time"] as? Double,
                  let playing = body["playing"] as? Bool else { return }
            LastSession.keep(time: time, playing: playing, of: file)
        }

        @objc private func leaving() {
            web?.evaluateJavaScript("window.msLeaving && msLeaving(); 0", completionHandler: nil)
        }

        @objc private func back() {
            if reloadOnReturn {
                reloadOnReturn = false
                loadAgain()
            } else {
                web?.evaluateJavaScript("window.msBack && msBack(); 0", completionHandler: nil)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            let away = UIApplication.shared.applicationState != .active
            // One that ends as soon as it is loaded would do so for ever.
            let again = away || Date().timeIntervalSince(loaded) > 10
            CrashLogger.shared.log("preview: web content process ended — "
                                   + (away ? "reloading when the app is back" : again ? "reloading" : "left as it is"),
                                   tag: "preview")
            if away { reloadOnReturn = true } else if again { loadAgain() }
        }

        private func loadAgain() {
            loaded = Date()
            reload()
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "player")
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.backgroundColor = .black
        web.isOpaque = false
        web.scrollView.backgroundColor = .black
        player.webView = web
        web.navigationDelegate = context.coordinator
        context.coordinator.web = web
        context.coordinator.reload = { [weak web] in if let web { load(into: web) } }
        load(into: web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    private func load(into web: WKWebView) {
        // The page of an HTML render holds its whole video as text. Loading
        // that used up the memory a web view may have and closed the app on
        // iPad, so the video beside it is played instead.
        let shown = RenderOutputs.video(of: file) ?? file
        guard RenderOutputs.kind(of: shown) != .page else {
            web.loadFileURL(shown, allowingReadAccessTo: shown.deletingLastPathComponent())
            return
        }
        web.scrollView.isScrollEnabled = false
        // WebKit lets a page read files only from the folder it was given, so
        // the page goes there too. The name keeps it out of sight in Files.
        var folder = shown.deletingLastPathComponent()
        if let outputs = RenderOutputs.folder, shown.path.hasPrefix(outputs.path + "/") { folder = outputs }
        let page = folder.appendingPathComponent(".player.html")
        let path = String(shown.path.dropFirst(folder.path.count + 1))
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "/._-"))) ?? ""
        do {
            try Self.page(showing: path, isPicture: RenderOutputs.kind(of: shown) == .image,
                          from: LastSession.playback(of: file))
                .write(to: page, atomically: true, encoding: .utf8)
            web.loadFileURL(page, allowingReadAccessTo: folder)
        } catch {
            NSLog("[preview] the player page wasn't written: %@", error.localizedDescription)
        }
    }

    /// Fills the view with the picture or video. A video starts by itself,
    /// without sound (iOS wouldn't start it otherwise), and goes round. One
    /// seen before carries on from where it was, or stays paused there.
    private static func page(showing path: String, isPicture: Bool, from last: LastSession.Playback?) -> String {
        let plays = last?.playing ?? true
        let element = isPicture
            ? "<img id=\"shown\" src=\"\(path)\">"
            : "<video id=\"v\" src=\"\(path)\" playsinline preload=\"auto\"\(plays ? " autoplay" : "") muted controls loop></video>"
        let problem = isPicture
            ? "The picture couldn’t be loaded."
            : "This video can’t be played on this device, most likely because of its size. "
                + "The file is fine: save it or share it from History."
        return """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
        <style>
        *{margin:0;padding:0;box-sizing:border-box;-webkit-user-select:none;-webkit-tap-highlight-color:transparent}
        html,body{height:100%;background:#000;overflow:hidden}
        body{display:flex;align-items:center;justify-content:center}
        img,video{max-width:100%;max-height:100%}
        p{color:#d4d4d8;padding:24px;max-width:420px;font:14px/1.5 -apple-system,sans-serif;text-align:center}
        </style></head>
        <body>\(element)
        <script>
        document.body.firstElementChild.addEventListener('error', () => {
          const p = document.createElement('p');
          p.textContent = '\(problem)';
          document.body.replaceChildren(p);
        });
        const v = document.getElementById('v');
        if (v) {
          // iOS pauses the video itself when the app is left. That isn't the
          // user's doing, so it isn't told, and the video goes on afterwards.
          let away = false, played = false, ready = false;
          const tell = () => {
            if (ready && !away) webkit.messageHandlers.player.postMessage({ time: v.currentTime, playing: !v.paused });
          };
          v.addEventListener('loadedmetadata', () => {
            const start = \(last?.time ?? 0);
            if (start > 0 && start < v.duration) v.currentTime = start;
            ready = true;
          }, { once: true });
          for (const e of ['timeupdate', 'seeked', 'play', 'pause']) v.addEventListener(e, tell);
          window.msLeaving = () => { if (!away) { tell(); played = !v.paused; away = true; } };
          window.msBack = () => {
            if (!away) return;
            away = false;
            if (played && v.paused) v.play().catch(() => {});
          };
        }
        </script>
        </body></html>
        """
    }
}
