// HeaderView.swift — top header bar with functional Settings / Theme / Help / Colors.
import SwiftUI

struct HeaderView: View {
    @Binding var isRendering: Bool
    @Binding var selectedScene: String   // "" = all scenes, "*" = explicit-all, otherwise class name
    var detectedScenes: [String]          // class names found in current source
    var onRender:  () -> Void
    var onPreview: () -> Void
    var onStop:    () -> Void
    /// Stop tapped, abort not yet landed — the button says so and stops
    /// accepting taps rather than looking broken.
    var isStopping: Bool = false
    var onNew:     () -> Void
    var onOpen:    () -> Void
    var onSave:    () -> Void
    /// Latest finished render, threaded down from ContentView. It seeds
    /// what Present opens on; it no longer decides whether Present exists
    /// (RenderLibraryStore does, so earlier renders stay reachable).
    var renderedVideoURL: URL?
    /// Opens the full-screen presentation cover (handled in ContentView).
    var onPresent: () -> Void

    /// Frames of 4K and larger are drawn with Metal (manimstudio_gpu.py reads
    /// it through AppState). The encoder has its own setting in Controls.
    @AppStorage("manim_gpu_on") private var gpuOn = true

    // Persistent UI state — used by the Settings sheet.
    @AppStorage("manim_accent_hex") private var accentHex: String = "6366F1"
                                                        // indigo default
    @AppStorage("manim_terminal_font") private var terminalFontSize: Double = 13

    // Observe the accent so the header's gradient buttons retint live the
    // moment the colour changes in Settings or the colour popover.
    @ObservedObject private var theme = ThemeManager.shared

    @State private var showSettings = false
    @State private var showColors   = false
    @State private var showSketch   = false
    @State private var showLog      = false
    /// Non-nil while Help is open: the section it opened on. Driving the
    /// sheet from this (`.sheet(item:)`) rather than a Bool plus a separate
    /// tab is deliberate: `.sheet(isPresented:)` builds its content from the
    /// last body pass, and a tab read only inside that closure never
    /// refreshes it, so the sheet opened on a stale section.
    @State private var helpSheetTab: HelpSheet.Tab?
    /// Version of the What's New notes the user has opened. Same key as
    /// HelpSheet's own @AppStorage, so opening the notes clears the dot.
    @AppStorage("help_whats_new_seen_version") private var helpSeenVersion = ""

    /// Live external-display status so the Present button reads "Present on
    /// TV" and the cover lays out for an external screen.
    @ObservedObject private var externalDisplay = ExternalDisplayManager.shared
    /// Past renders on disk. Present is worth offering whenever there is
    /// something to play, which includes a cold launch where nothing has
    /// been rendered yet this session.
    @ObservedObject private var library = RenderLibraryStore.shared
    @ObservedObject private var latex = LaTeXStatus.shared

    /// iPhone gets a stripped-down single-line header — three-block
    /// layout with title + scene picker + render/preview/stop only.
    /// All secondary controls (GPU toggle, colors, theme, settings,
    /// help, file ops) move into a single overflow menu so the row
    /// fits in 390-pt portrait without truncating.
    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var compact: Bool { hSizeClass == .compact }

    /// Marketing version straight from the bundle
    /// (CFBundleShortVersionString = project MARKETING_VERSION), so the
    /// header label always matches the real build instead of a hardcoded
    /// string that silently drifts out of sync.
    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.3"
    }

    /// True until the user has opened the current What's New notes.
    private var helpHasNews: Bool { helpSeenVersion != HelpSheet.notesVersion }

    /// Open Help on `tab`, or on What's New while it is unread.
    private func openHelp(_ tab: HelpSheet.Tab? = nil) {
        helpSheetTab = tab ?? (helpHasNews ? .whatsNew : .guide)
    }

    var body: some View {
        Group {
            if compact { compactBody } else { regularBody }
        }
        .preferredColorScheme(.dark)   // Resonance is a dark-only design
        .sheet(isPresented: $showSettings) {
            SettingsSheet(accentHex: $accentHex,
                          terminalFontSize: $terminalFontSize,
                          gpuOn: $gpuOn)
        }
        .sheet(item: $helpSheetTab) { HelpSheet(startTab: $0) }
        .sheet(isPresented: $showSketch) { SketchSheetView() }
        .sheet(isPresented: $showLog) {
            if let url = CrashLogger.shared.fileURL {
                NavigationStack {
                    LogViewerView(url: url).toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showLog = false }
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .menuOpenSketch))       { _ in showSketch = true }
        .onReceive(NotificationCenter.default.publisher(for: .menuHelpOpenHelp))     { _ in openHelp() }
        .onReceive(NotificationCenter.default.publisher(for: .menuHelpShortcuts))    { _ in openHelp(.shortcuts) }
        .onReceive(NotificationCenter.default.publisher(for: .menuHelpOpenSettings)) { _ in showSettings = true }
        .onReceive(NotificationCenter.default.publisher(for: .menuHelpOpenLog))      { _ in showLog = true }
    }

    // MARK: compact (iPhone)

    private var compactBody: AnyView {
        HStack(spacing: 8) {
            // App icon as a more menu — taps open settings/help/etc.
            appMenu
            .popover(isPresented: $showColors, arrowEdge: .bottom) {
                ColorPanelPopover(accentHex: $accentHex)
            }

            // Takes what the buttons leave; a long name is cut.
            scenePicker(.fits)
                .layoutPriority(1)

            // Live memory sparkline, centred between the scene picker and
            // the Run button — the iPhone equivalent of the iPad RAM HUD.
            // Only the number beside a long name.
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                CompactRAMGraph()
                CompactRAMGraph(graph: false)
            }
            Spacer(minLength: 0)

            // Render / Preview / Stop — iconified versions to fit.
            Button(action: onRender) {
                HStack(spacing: 4) {
                    Image(systemName: "play.fill").font(.system(size: 11, weight: .bold))
                    Text("Run").font(.system(size: 12, weight: .semibold))
                }
                .fixedSize()
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.signatureGradient))
            }
            .buttonStyle(.plain)
            .dimmed(isRendering)
            .help("Render (⌘R)")
            // Stop takes Preview's place, never Run's: a second tap on Run
            // must not stop what the first one started.
            if !isRendering {
                Button(action: onPreview) {
                    Image(systemName: "eye")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 34, height: 34)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bgTertiary))
                }
                .buttonStyle(.plain)
                .help("Preview (⇧⌘R)")
                .accessibilityLabel("Preview")
            }
            if isRendering {
                Button(action: onStop) {
                    Image(systemName: isStopping ? "hourglass" : "stop.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(RoundedRectangle(cornerRadius: 8)
                            .fill(isStopping ? Theme.amber : Theme.error))
                }
                .buttonStyle(.plain)
                .disabled(isStopping)
                .help(isStopping ? "Stopping…" : "Stop (⌘.)")
                .accessibilityLabel(isStopping ? "Stopping" : "Stop")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(height: 48)
        .background(
            Theme.bgSecondary
                .overlay(Rectangle().fill(Theme.borderSubtle).frame(height: 1), alignment: .bottom)
        )
        .sealed()
    }

    // MARK: regular (iPad)

    /// How much of the header there is, most first.
    private enum Room {
        /// The title too.
        case all
        /// The title gives way first,
        case buttons
        /// then the words on the buttons (an iPad held upright, the iPhone
        /// Duo opened flat),
        case icons
        /// then the file buttons and Colors, into the menu behind the app's
        /// icon (an iPad mini held upright, a narrow window).
        case menu
    }

    private var regularBody: AnyView {
        // Measured as a whole. In parts, the smallest of each together were
        // still wider than an iPad mini, and Settings and Help off the screen.
        ViewThatFits(in: .horizontal) {
            regularRow(.all)
            regularRow(.buttons)
            regularRow(.icons)
            regularRow(.menu)
        }
        // Here rather than on the Colors button, which every version has.
        .popover(isPresented: $showColors, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            ColorPanelPopover(accentHex: $accentHex)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(
            Theme.bgSecondary
                .overlay(Rectangle().fill(Theme.borderSubtle).frame(height: 1), alignment: .bottom)
        )
        .sealed()
    }

    private func regularRow(_ room: Room) -> AnyView {
        // An iPad held upright (820 points) has room for the icons only when
        // they stand closer together.
        let close = room == .icons || room == .menu
        return HStack(spacing: close ? 9 : 16) {
            // LEFT — logo + title + autosave.
            HStack(spacing: 10) {
                if room == .menu {
                    appMenu
                } else {
                    Text("🎬").font(.system(size: 22))
                }
                if room == .all {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Manim Animation Studio")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Professional Edition v\(appVersion)")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textDim)
                    }
                    .fixedSize()
                }
                autosaveBadge(label: room == .all || room == .buttons)
            }

            Spacer(minLength: close ? 6 : 12)
            centerControls(room)
            Spacer(minLength: close ? 6 : 12)

            // RIGHT — LaTeX status, settings, theme toggle, help
            HStack(spacing: 8) {
                latexBadge(label: room != .menu)

                headerBtn("gearshape", "Settings") { showSettings.toggle() }
                headerBtn("questionmark.circle",
                          helpHasNews ? "Help — what's new in \(HelpSheet.notesVersion)" : "Help") {
                    openHelp()
                }
                .overlay(alignment: .topTrailing) {
                    // Unread What's New; clears once the notes are opened.
                    if helpHasNews {
                        Circle()
                            .fill(Theme.accentPrimary)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().stroke(Theme.bgSecondary, lineWidth: 1.5))
                            .offset(x: 2, y: -2)
                            .allowsHitTesting(false)
                    }
                }
                .contextMenu {
                    Button { openHelp(.whatsNew) }  label: { Label("What's New", systemImage: "sparkles") }
                    Button { openHelp(.shortcuts) } label: { Label("Keyboard Shortcuts", systemImage: "keyboard") }
                    Button { openHelp(.snippets) }  label: { Label("Code Snippets", systemImage: "curlybraces") }
                    Button { openHelp(.trouble) }   label: { Label("Troubleshooting", systemImage: "wrench.and.screwdriver") }
                }
            }
        }
        .sealed()
    }

    private func centerControls(_ room: Room) -> AnyView {
        let iconsOnly = room == .icons || room == .menu
        return HStack(spacing: 6) {
            if room != .menu {
                headerBtn("doc.badge.plus", "New",  action: onNew)
                headerBtn("folder",         "Open", action: onOpen)
                headerBtn("square.and.arrow.down", "Save", action: onSave)
                headerBtn("scribble.variable", "Sketch with Apple Pencil") { showSketch = true }
                Divider().frame(height: 18).background(Theme.borderSubtle)
            }

            // On an upright iPad a longer name would cost the file buttons.
            scenePicker(room == .icons ? .upTo(60) : room == .menu ? .upTo(110) : .full)
            primaryBtn(label: "Render", icon: "play.fill", shortcut: "⌘R",
                       action: onRender)
                .dimmed(isRendering)
            // Stop takes Preview's place, and its size: nothing moves under
            // the finger when a render starts.
            secondaryBtn(label: "Preview", icon: "eye", shortcut: "⇧⌘R", compact: iconsOnly,
                         action: onPreview)
                .opacity(isRendering ? 0 : 1)
                .disabled(isRendering)
                .accessibilityHidden(isRendering)
                .overlay {
                    if isRendering { stopBtn(compact: iconsOnly) }
                }
            // Present — distraction-free looping playback with a
            // library strip for earlier renders (external-display
            // routing). iPad-only (regularBody); hidden only when there
            // is genuinely nothing on disk to play.
            if renderedVideoURL != nil || !library.videos.isEmpty {
                secondaryBtn(
                    label: externalDisplay.isConnected ? "Present on TV" : "Present",
                    icon: externalDisplay.isConnected ? "tv.fill" : "play.rectangle.on.rectangle",
                    shortcut: "⌥⌘P", compact: iconsOnly,
                    action: onPresent)
            }

            Divider().frame(height: 18).background(Theme.borderSubtle)
            Button {
                gpuOn.toggle()
            } label: {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(gpuOn ? .white : Theme.textSecondary)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(gpuOn
                                  ? AnyShapeStyle(Theme.signatureGradient)
                                  : AnyShapeStyle(Theme.bgTertiary))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(gpuOn ? Color.clear : Theme.borderSubtle,
                                    lineWidth: 1)
                    )
                    .shadow(color: gpuOn ? Theme.glowPrimary : .clear,
                            radius: 6)
            }
            .buttonStyle(.plain)
            .help(gpuOn ? "GPU acceleration is on: frames of 4K and larger are drawn with Metal"
                        : "GPU acceleration is off")
            .accessibilityLabel("GPU acceleration")
            .accessibilityValue(gpuOn ? "On" : "Off")

            // Colors → opens accent color picker.
            if room != .menu {
                headerBtn("paintpalette", "Colors") { showColors.toggle() }
            }
        }
        .sealed()
    }

    /// The app's icon with everything behind it that has no button of its own.
    private var appMenu: AnyView {
        Menu {
            Button { onNew() }  label: { Label("New File",  systemImage: "doc.badge.plus") }
            Button { onOpen() } label: { Label("Open…",     systemImage: "folder") }
            Button { onSave() } label: { Label("Save…",     systemImage: "square.and.arrow.down") }
            Button { showSketch = true } label: { Label("Sketch", systemImage: "scribble.variable") }
            Divider()
            if compact {
                Toggle(isOn: $gpuOn) { Label("GPU acceleration", systemImage: "bolt.fill") }
            }
            Button { showColors = true }  label: { Label("Accent color", systemImage: "paintpalette") }
            if compact {
                Divider()
                Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                Button { openHelp() } label: {
                    Label(helpHasNews ? "Help · What's New" : "Help",
                          systemImage: helpHasNews ? "sparkles" : "questionmark.circle")
                }
            }
        } label: {
            Text("🎬").font(.system(size: 20))
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bgTertiary))
        }
        .accessibilityLabel("Menu")
        .sealed()
    }

    /// What the LaTeX engine is doing. It takes most of a gigabyte, so it
    /// is only there once the code uses it.
    private func latexBadge(label: Bool) -> AnyView {
        let (color, says): (Color, String) = switch latex.state {
        case .unloaded: (Theme.textDim, "LaTeX loads by itself when your code uses it")
        case .loading:  (Theme.amber, "LaTeX is loading")
        case .ready:    (Theme.success, "LaTeX is ready")
        case .failed:   (Theme.error, "LaTeX couldn't start. The next formula tries again.")
        }
        return HStack(spacing: 4) {
            // One width for all states: the header's buttons moved aside when
            // LaTeX began to load.
            Image(systemName: latex.state == .loading ? "hourglass" : "function").font(.system(size: 10))
                .frame(width: 15)
            if label { Text("LaTeX").font(.system(size: 10, weight: .medium)) }
        }
        .fixedSize()
        .foregroundStyle(color)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.12)))
        .overlay(Capsule().stroke(color.opacity(0.4), lineWidth: 1))
        .help(says)
        .accessibilityElement()
        .accessibilityLabel(says)
        .sealed()
    }

    /// Green dot, and "Autosaved" unless there's no room for it.
    private func autosaveBadge(label: Bool) -> AnyView {
        HStack(spacing: 4) {
            Circle().fill(Theme.success).frame(width: 6, height: 6)
            if label {
                Text("Autosaved").font(.system(size: 10)).foregroundStyle(Theme.textSecondary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, label ? 8 : 6).padding(.vertical, label ? 3 : 6)
        .background(Capsule().fill(Theme.bgTertiary))
        .help("Your code is saved as you type")
        .sealed()
    }

    // MARK: scene picker

    /// How much room the chosen scene's name gets: all it needs, no more than
    /// so much, or what there is.
    private enum PickerWidth: Equatable { case full, upTo(CGFloat), fits }

    private func scenePicker(_ width: PickerWidth) -> AnyView {
        let most: CGFloat? = if case .upTo(let points) = width { points } else { nil }
        return Menu {
            Button {
                selectedScene = ""
            } label: {
                if selectedScene.isEmpty {
                    Label("All scenes", systemImage: "checkmark")
                } else {
                    Text("All scenes")
                }
            }
            if !detectedScenes.isEmpty { Divider() }
            ForEach(detectedScenes, id: \.self) { name in
                Button {
                    selectedScene = name
                } label: {
                    if selectedScene == name {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(name)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "rectangle.stack").font(.system(size: 11))
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: width == .full, vertical: false)
                    .frame(maxWidth: most)
                Image(systemName: "chevron.down").font(.system(size: 9))
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bgTertiary))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.borderSubtle, lineWidth: 1))
        }
        .help("Choose which Scene class to render")
        .disabled(detectedScenes.isEmpty)
        .sealed()
    }

    private var label: String {
        if selectedScene.isEmpty {
            return detectedScenes.isEmpty ? "No Scene" : "All (\(detectedScenes.count))"
        }
        return selectedScene
    }

    // MARK: button styles

    private func headerBtn(_ icon: String, _ tooltip: String, action: @escaping () -> Void = {}) -> AnyView {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bgTertiary))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.borderSubtle, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)   // trackpad pointer feedback on iPad
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .sealed()
    }

    private func primaryBtn(label: String, icon: String, shortcut: String, action: @escaping () -> Void) -> AnyView {
        // Shortcut badge dropped — the menu bar shows the shortcuts.
        // Inline badge + label was forcing truncation on iPad headers.
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 12, weight: .bold))
                Text(label)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.signatureGradient))
            .shadow(color: Theme.glowPrimary, radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .help("\(label) (\(shortcut))")
        .sealed()
    }

    private func secondaryBtn(label: String, icon: String, shortcut: String, compact: Bool = false,
                              action: @escaping () -> Void) -> AnyView {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 12))
                if !compact {
                    Text(label)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bgTertiary))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.borderActive, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("\(label) (\(shortcut))")
        .accessibilityLabel(label)
        .sealed()
    }

    /// As large as the button it takes the place of.
    private func stopBtn(compact: Bool) -> AnyView {
        Button(action: onStop) {
            HStack(spacing: 5) {
                Image(systemName: isStopping ? "hourglass" : "stop.fill").font(.system(size: 11))
                if !compact {
                    Text(isStopping ? "Stopping…" : "Stop")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).fill(isStopping ? Theme.amber : Theme.error))
        }
        .buttonStyle(.plain)
        .disabled(isStopping)
        .help(isStopping ? "Stopping…" : "Stop (⌘.)")
        .accessibilityLabel(isStopping ? "Stopping" : "Stop")
        .sealed()
    }
}

extension View {
    /// Hides the view's type from the views around it. SwiftUI's types nest,
    /// one level for every modifier and container, and Swift works a whole
    /// type out at once on the main thread's stack, which has 1 MB on an iPad
    /// (8 MB for a Mac app). The header alone filled that: 1.8 (1) crashed at
    /// launch on iPadOS 27.4. So large views are put together from sealed parts.
    func sealed() -> AnyView { AnyView(self) }
}

private extension View {
    /// Out of reach, and looking it, while a render runs.
    func dimmed(_ on: Bool) -> some View {
        disabled(on).opacity(on ? 0.4 : 1)
    }
}

// MARK: - Sheets

private struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// Drives the hidden developer-menu unlock (seven taps on Version).
    @ObservedObject private var dev = DevMode.shared
    @Binding var accentHex: String
    @Binding var terminalFontSize: Double
    @Binding var gpuOn: Bool

    // Additional settings — read where the rest of the app reads them.
    @AppStorage("manim_final_quality") private var finalQuality = "1080p"
    @AppStorage("manim_final_fps")     private var finalFPS = 30
    @AppStorage("manim_format")        private var format = "mp4"
    @AppStorage("manim_terminal_font_family") private var terminalFontFamily = "Menlo"
    @AppStorage("manim_custom_width")  private var customWidth = 1080
    @AppStorage("manim_custom_height") private var customHeight = 1920
    /// Read by BackgroundTaskGuard when a render starts.
    @AppStorage("manim_keep_awake")    private var keepAwake = true

    @FocusState private var typingSize: Bool
    @State private var confirmReset = false
    @State private var confirmClearOutputs = false
    @State private var confirmClearLogs = false
    @State private var showShareLog = false

    var body: some View {
        NavigationStack {
            Form {
                // — Accent ————————————————————————————————————
                Section {
                    AccentPicker(hex: $accentHex)
                        .padding(.vertical, 2)
                    // Live preview — retints the instant the accent changes.
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.accentGradient(forHex: accentHex))
                        .frame(height: 24)
                        .overlay(Text("Signature gradient")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9)))
                } header: {
                    Text("Accent colour")
                } footer: {
                    Text("Tints buttons, highlights and selection across the app.")
                }

                // — Render Log ─────────────────────────────────────
                Section("Render Log") {
                    HStack {
                        Text("Font size")
                        Slider(value: $terminalFontSize, in: 9...22, step: 1)
                        Text("\(Int(terminalFontSize))pt")
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 44, alignment: .trailing)
                    }
                    Picker("Font family", selection: $terminalFontFamily) {
                        Text("Menlo").tag("Menlo")
                        Text("SF Mono").tag("SF Mono")
                        Text("Courier").tag("Courier")
                    }
                }

                // — Render —————————————————————————————————————
                Section("Render") {
                    Toggle(isOn: $keepAwake) {
                        Label("Keep screen awake while rendering",
                              systemImage: "sun.max")
                    }
                    Toggle(isOn: $gpuOn) {
                        Label("GPU acceleration (4K and larger)",
                              systemImage: "bolt.fill")
                    }
                    Picker(selection: $finalQuality) {
                        ForEach(["480p", "720p", "1080p", "1440p", "4K", "8K", "12K", "14K", "Custom"],
                                id: \.self) { Text($0).tag($0) }
                    } label: {
                        Label("Final quality", systemImage: "film")
                    }
                    if finalQuality == "Custom" {
                        HStack {
                            Label("Width", systemImage: "arrow.left.and.right")
                            Spacer()
                            TextField("W", value: $customWidth, format: .number.grouping(.never))
                                .keyboardType(.numberPad)
                                .focused($typingSize)
                                .multilineTextAlignment(.trailing).frame(width: 90)
                        }
                        HStack {
                            Label("Height", systemImage: "arrow.up.and.down")
                            Spacer()
                            TextField("H", value: $customHeight, format: .number.grouping(.never))
                                .keyboardType(.numberPad)
                                .focused($typingSize)
                                .multilineTextAlignment(.trailing).frame(width: 90)
                        }
                    }
                    Picker(selection: $finalFPS) {
                        // With the one in use, or the row would be blank.
                        ForEach(Set([24, 30, 60, 120, finalFPS]).sorted(), id: \.self) { Text("\($0) fps").tag($0) }
                    } label: {
                        Label("Final FPS", systemImage: "speedometer")
                    }
                    Picker(selection: $format) {
                        ForEach(["mp4", "mov", "gif", "html"], id: \.self) {
                            Text(ControlsSidebar.title($0)).tag($0)
                        }
                    } label: {
                        Label("Output format", systemImage: "doc")
                    }
                }

                // — Storage ————————————————————————————————————
                Section("Storage") {
                    LabeledContent("Renders folder",
                                   value: "Documents/ToolOutputs")
                    LabeledContent("Assets folder",
                                   value: "Documents/Assets")
                    LabeledContent("Workspace cwd",
                                   value: "Documents/Workspace")
                    Button(role: .destructive) {
                        confirmClearOutputs = true
                    } label: {
                        Label("Delete all rendered outputs",
                              systemImage: "film.stack")
                    }
                }

                // — Diagnostics ———————————————————————————————
                Section("Diagnostics") {
                    if let url = CrashLogger.shared.fileURL {
                        LabeledContent("Log file",
                                       value: url.lastPathComponent)
                            .font(.system(size: 12, design: .monospaced))
                        NavigationLink {
                            LogViewerView(url: url)
                        } label: {
                            Label("View log", systemImage: "doc.text.magnifyingglass")
                        }
                        Button {
                            showShareLog = true
                        } label: {
                            Label("Share log file",
                                  systemImage: "square.and.arrow.up")
                        }
                    }
                    Button(role: .destructive) {
                        confirmClearLogs = true
                    } label: {
                        Label("Clear log file", systemImage: "trash")
                    }
                }

                // — About ———————————————————————————————————————
                // The Version row is the hidden developer-mode trigger:
                // seven taps, the same gesture Android uses for Developer
                // options. The build number is deliberately NOT shown here —
                // it lives inside the developer menu.
                Section {
                    Button {
                        dev.registerTap()
                    } label: {
                        LabeledContent("Version", value: bundleVersion())
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    LabeledContent("Manim",        value: BundledPackages.manimVersion)
                    LabeledContent("Python",       value: BundledPackages.pythonVersion)
                    LabeledContent("Device",       value: deviceModel())
                    Link(destination: URL(string: "https://docs.manim.community/")!) {
                        Label("Manim documentation",
                              systemImage: "book")
                    }
                    Link(destination: URL(string: "https://github.com/yu314-coder/python-ios-lib/")!) {
                        Label("python-ios-lib repo",
                              systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                } header: {
                    Text("About")
                } footer: {
                    // Android-style countdown ("3 steps away…") lives here so
                    // it never shifts the layout.
                    if let toast = dev.toast {
                        Text(toast).foregroundStyle(Color(hex: accentHex) ?? .indigo)
                    }
                }

                // — Developer (hidden until unlocked) ———————————
                if dev.isUnlocked {
                    Section {
                        NavigationLink {
                            DeveloperMenuView()
                        } label: {
                            Label("Developer menu", systemImage: "hammer")
                        }
                    } footer: {
                        Text("Build number, detailed diagnostics, cache and storage tools.")
                    }
                }

                // — Reset ———————————————————————————————————————
                Section {
                    Button(role: .destructive) {
                        confirmReset = true
                    } label: {
                        Label("Reset all settings", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                // The number pad has no Return key.
                ToolbarItemGroup(placement: .keyboard) {
                    if typingSize {
                        Spacer()
                        Button("Done") { typingSize = false }
                    }
                }
            }
            .confirmationDialog("Reset every setting?",
                                isPresented: $confirmReset,
                                titleVisibility: .visible) {
                Button("Reset", role: .destructive) { resetAllSettings() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Colours, fonts, layout and render settings go back to how they were at first. Your code and files stay.")
            }
            .confirmationDialog("Delete all rendered outputs?",
                                isPresented: $confirmClearOutputs,
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) { RenderLibraryStore.shared.deleteAll() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every render and preview is deleted. This can't be undone.")
            }
            .confirmationDialog("Clear log file?",
                                isPresented: $confirmClearLogs,
                                titleVisibility: .visible) {
                Button("Clear", role: .destructive) { clearLogFile() }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $showShareLog) {
                if let url = CrashLogger.shared.fileURL {
                    ShareSheet(items: [url])
                }
            }
        }
    }

    // MARK: actions

    private func resetAllSettings() {
        for key in ["manim_accent_hex", "manim_terminal_font", "manim_terminal_font_family", "editor_font_size",
                    "manim_gpu_on", "manim_keep_awake",
                    "manim_preview_quality", "manim_preview_fps", "manim_final_quality", "manim_final_fps",
                    "manim_format", "manim_custom_width", "manim_custom_height",
                    "manim_video_codec", "manim_queue_depth", "manim_queue_budget_mb",
                    "manim_ws_sidebar_open", "manim_ws_hsplit", "manim_ws_vsplit"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func clearLogFile() {
        guard let url = CrashLogger.shared.fileURL else { return }
        try? Data().write(to: url)
    }

    private func bundleVersion() -> String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    }
    private func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) { ptr -> String in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
    }
}

private struct ColorPanelPopover: View {
    @Binding var accentHex: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Accent colour").font(.system(size: 13, weight: .semibold))
            AccentPicker(hex: $accentHex)
        }
        .padding(14)
        .frame(minWidth: 240)
        .presentationCompactAdaptation(.popover)
    }
}

/// The accent colours to choose from, and a field for any other.
private struct AccentPicker: View {
    @Binding var hex: String
    /// What is in the field. Only a whole colour becomes the accent.
    @State private var typed = ""
    @FocusState private var typing: Bool

    private static let presets = [
        ("Indigo", "6366F1"), ("Purple", "8B5CF6"), ("Violet", "A855F7"), ("Pink", "EC4899"), ("Rose", "F43F5E"),
        ("Amber", "F59E0B"), ("Emerald", "10B981"), ("Teal", "14B8A6"), ("Cyan", "06B6D4"), ("Blue", "3B82F6"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 12), count: 5),
                      alignment: .leading, spacing: 10) {
                ForEach(Self.presets, id: \.1) { name, preset in
                    let chosen = hex.uppercased() == preset
                    Button { hex = preset } label: {
                        Circle()
                            .fill(Color(hex: preset) ?? .indigo)
                            .frame(width: 30, height: 30)
                            .overlay(Circle().strokeBorder(.white, lineWidth: chosen ? 2.5 : 0))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            HStack(spacing: 4) {
                Text("#").foregroundStyle(.secondary)
                TextField("6366F1", text: $typed)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($typing)
                    .frame(width: 80)
                    .accessibilityLabel("Colour as a hex number")
                Circle()
                    .fill(Color(hex: hex) ?? .indigo)
                    .frame(width: 18, height: 18)
            }
            .font(.system(size: 13, design: .monospaced))
        }
        .onAppear { typed = hex.uppercased() }
        .onChange(of: hex) { _, new in
            if new.uppercased() != typed { typed = new.uppercased() }
        }
        .onChange(of: typed) { _, new in
            let digits = String(new.uppercased().filter { $0.isASCII && $0.isHexDigit }.prefix(6))
            if digits != new { typed = digits }
            if digits.count == 6 { hex = digits }
        }
        .onChange(of: typing) { _, now in
            if !now { typed = hex.uppercased() }
        }
    }
}

// MARK: - Color hex helper

extension Color {
    /// Initialize from a 6- or 8-char hex string ("#RRGGBB" or "RRGGBBAA").
    init?(hex raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8,
              let v = UInt64(s, radix: 16) else { return nil }
        let r, g, b, a: Double
        if s.count == 8 {
            r = Double((v >> 24) & 0xff) / 255
            g = Double((v >> 16) & 0xff) / 255
            b = Double((v >>  8) & 0xff) / 255
            a = Double(  v        & 0xff) / 255
        } else {
            r = Double((v >> 16) & 0xff) / 255
            g = Double((v >>  8) & 0xff) / 255
            b = Double(  v        & 0xff) / 255
            a = 1
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}
