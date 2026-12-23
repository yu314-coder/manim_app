// RenderResolution.swift — the quality ladder and its pixel dimensions.
//
// This was RenderMemoryGuard, which estimated peak footprint before a render
// and offered a lower quality when it looked too big. That estimate modelled
// the encoder hand-off queue as 32 full-resolution frames — true when it was
// written, but python-ios-lib 709ae8dd made the queue byte-bounded, so 8K now
// queues 2 frames rather than 32. The guard was over-predicting by roughly 4x
// and warning about renders that complete comfortably: 8K at 120 fps measured
// under 2 GB on an iPad Air M3.
//
// A pre-flight that refuses work the device can actually do is worse than no
// pre-flight, and the memory watchdog in the render path is the real safety
// net either way, so the estimate is gone and only the resolution table — the
// part other code actually needs — remains.
import Foundation

enum RenderResolution {

    /// Quality ladder, high → low (matches ControlsSidebar's picker).
    static let ladder = ["14K", "12K", "8K", "4K", "1440p", "1080p", "720p", "480p"]

    /// manim's preset pixel dimensions.
    static func pixelSize(forQuality label: String) -> (w: Int, h: Int) {
        switch label {
        case "480p":  return (854, 480)
        case "720p":  return (1280, 720)
        case "1080p": return (1920, 1080)
        case "1440p": return (2560, 1440)
        case "4K":    return (3840, 2160)
        case "8K":    return (7680, 4320)
        // 16:9 multiples of the 4K base (3840x2160): 3x and 3.5x. Even on
        // both axes, so nothing is rounded away. Past 8K it depends on the
        // device whether its hardware encodes them; the encoder note in
        // Controls says so before the render starts.
        case "12K":   return (11520, 6480)
        case "14K":   return (13440, 7560)
        case "Custom":
            // 1080 × 1920 is what the fields show until they are changed.
            // Even, as the video needs it. No upper limit here: whether a
            // size can be rendered is for the device to say.
            func side(_ key: String, _ usual: Int) -> Int {
                let pixels = max(UserDefaults.standard.object(forKey: key) as? Int ?? usual, 16)
                return pixels - pixels % 2
            }
            return (side("manim_custom_width", 1080), side("manim_custom_height", 1920))
        default:      return (1920, 1080)
        }
    }

    /// The size Controls asks for: Quick Preview's or Final Render's.
    static func pixelSize(preview: Bool) -> (w: Int, h: Int) {
        let d = UserDefaults.standard
        return pixelSize(forQuality: preview ? d.string(forKey: "manim_preview_quality") ?? "480p"
                                             : d.string(forKey: "manim_final_quality") ?? "1080p")
    }

    /// Rungs that have been retired, mapped to what a stored selection
    /// should become. A device still holding a retired label would
    /// otherwise show an empty picker and render at `pixelSize`'s 1080p
    /// default — a silent downgrade with nothing on screen to explain it.
    private static let retiredRungs = ["16K": "14K"]

    /// Rewrite a stored quality that no longer exists. Called once from
    /// the app's init.
    static func migrateRetiredSelection() {
        let defaults = UserDefaults.standard
        for key in ["manim_final_quality", "manim_preview_quality"] {
            guard let stored = defaults.string(forKey: key),
                  let replacement = retiredRungs[stored] else { continue }
            defaults.set(replacement, forKey: key)
        }
    }

    /// Reverse of `pixelSize`: the ladder name for an exact pixel size, or
    /// nil when it matches no rung (i.e. a custom resolution). Used to label
    /// a finished file — the render settings that produced it are not stored
    /// alongside the mp4, so the pixels are the only evidence left.
    static func qualityLabel(width: Int, height: Int) -> String? {
        for q in ladder where pixelSize(forQuality: q) == (w: width, h: height) {
            return q
        }
        return nil
    }
}
