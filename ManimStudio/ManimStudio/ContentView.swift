// ContentView.swift — top-level app shell.
import SwiftUI
import UniformTypeIdentifiers
import QuickLook

struct ContentView: View {
    // The first launch lands on the Gallery (animation templates) so the
    // app reads as a Manim animation studio, not an editor + terminal.
    // Later ones carry on where the user was (LastSession).
    @State private var selectedTab: AppTab = LastSession.tab
    @AppStorage("manim_source") private var sourceCode = SceneFile.firstLaunchCode
    @State private var isRendering = false
    /// True from the moment Stop is tapped until the render actually ends.
    /// Python stops at its next line, which in the middle of an 8K frame can
    /// be a while off, so the button says that it was heard.
    @State private var isStopping = false
    @State private var renderedVideoURL: URL? = LastSession.output
    /// Shows each scene's video as soon as it is finished, while the ones
    /// after it still render.
    @State private var renderOutputPoller: Timer? = nil
    @State private var renderStartedAt: Date = .distantPast
    /// Keeps the elapsed time in the terminal while a render is running: at
    /// 4K and up a single frame can take most of a minute, and without it the
    /// render looks hung.
    @State private var renderHeartbeat: Timer? = nil
    @State private var selectedScene: String = LastSession.scene
    /// New, Open, Save or a Gallery card, for SceneFileActions to carry out.
    @State private var fileRequest: SceneFileRequest? = nil
    @State private var confirmDeleteRenders = false
    @State private var renderCompleteURL: URL? = nil   // shows export sheet
    @State private var showCommandPalette = false
    /// The code editor's key bar is over the keyboard: the bottom tab bar
    /// steps aside (it would ride up behind the bar) so the editor can
    /// reach down to the bar.
    @State private var editorKeyBarUp = false
    /// Height of the iPhone Duo's lower screen while it's held like a
    /// laptop, nil otherwise (DuoLaptopLayout, at the app's root).
    @Environment(\.duoKeysTop) private var duoKeysTop
    /// Where the app's own frame ends (window y): the iPhone Duo's lower
    /// screen is reserved from the key bar down to here.
    @State private var appBottom: CGFloat = 0
    /// Drives the full-screen presentation cover (iPad "Present" button).
    @State private var showPresent = false
    /// A document a terminal command produced, shown in Quick Look.
    @State private var terminalPreviewURL: URL? = nil

    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var compact: Bool { hSizeClass == .compact }

    private var detectedScenes: [String] {
        SceneDetector.detect(in: sourceCode)
    }

    // Extracted from `body` so the (long) modifier chain below and this
    // content stack are type-checked separately — together they tripped
    // the compiler's "unable to type-check in reasonable time" limit.
    private var mainStack: some View {
        VStack(spacing: 0) {
            HeaderView(
                isRendering: $isRendering,
                selectedScene: $selectedScene,
                detectedScenes: detectedScenes,
                onRender:  { triggerRender(quick: false) },
                onPreview: { triggerRender(quick: true) },
                onStop:    { stopRender() },
                isStopping: isStopping,
                onNew:     { fileRequest = .new },
                onOpen:    { fileRequest = .open },
                onSave:    { fileRequest = .save },
                renderedVideoURL: renderedVideoURL,
                onPresent: {
                    // No guard on renderedVideoURL: the cover can also play
                    // earlier renders off disk, so it is worth opening even
                    // before anything has been rendered this session.
                    Haptics.impact(.medium)
                    showPresent = true
                }
            )
            // iPad keeps the top pill strip; iPhone moves navigation to a
            // native bottom tab bar (added via .safeAreaInset below) so the
            // nav is thumb-reachable instead of a third stacked top row.
            if !compact {
                TabBarView(selection: $selectedTab)
            }

            ZStack {
                // Workspace is KEPT ALIVE across tab switches (hidden, not
                // destroyed). It hosts the Monaco WKWebView, the SwiftTerm
                // terminal + PTY, and the preview WKWebView — all expensive
                // to tear down and rebuild. Destroying them on every tab
                // change (and animating that teardown) is what made
                // switching to/from the other tabs lag. Keeping it alive
                // also means the editor/terminal/render state persists and
                // returning to Workspace is instant.
                WorkspaceView(
                    sourceCode: $sourceCode,
                    isRendering: $isRendering,
                    renderedVideoURL: $renderedVideoURL
                )
                .opacity(selectedTab == .workspace ? 1 : 0)
                .allowsHitTesting(selectedTab == .workspace)
                // Lets the iPhone Duo held like a laptop bring the keyboard
                // up on arrival (the Workspace was there all along, hidden).
                .onChange(of: selectedTab) { _, tab in
                    if tab == .workspace {
                        NotificationCenter.default.post(name: .workspaceTabShown, object: nil)
                    }
                }

                // The lightweight tabs are created on demand and torn down
                // when you leave them (so e.g. the Gallery's six looping
                // video players stop when it's not visible).
                if selectedTab != .workspace {
                    Group {
                        switch selectedTab {
                        case .gallery:
                            GalleryView { fileRequest = .gallery($0.id) }
                        case .system:   SystemView()
                        case .assets:   AssetsView()
                        case .packages: PackagesView()
                        case .history:  HistoryView()
                        case .workspace: EmptyView()  // handled above
                        }
                    }
                    // Don't animate the content swap — animating a heavy
                    // view appearing/disappearing janks the transition. The
                    // tab-pill highlight still animates (in TabBarView).
                    .transaction { $0.animation = nil }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    var body: some View {
        // Split into two type-checked halves (`chrome` then the event
        // handlers) — the full modifier chain otherwise exceeds the
        // compiler's "type-check in reasonable time" limit.
        let chrome = mainStack
        .background(Theme.bgPrimary.ignoresSafeArea())
        // iPhone: native bottom tab bar, pinned above the home indicator
        // (its material bleeds under the indicator). iPad keeps the top
        // pill strip, so this inset is compact-only.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if compact && !editorKeyBarUp {
                BottomTabBar(selection: $selectedTab)
            }
        }
        // iPhone Duo held like a laptop: the lower screen is the keyboard
        // and nothing else. The app keeps to the upper screen with the
        // keyboard up or not — the preview, or a put-away keyboard, leaves
        // the lower screen empty instead of spreading the app over the fold.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let duoKeysTop {
                Theme.bgPrimary.frame(height: max(0, appBottom - duoKeysTop))
            }
        }
        // Measured outside the inset, so it doesn't change with it. The app's
        // frame moves when the status bar hides (held like a laptop), so a
        // height worked out from the window alone left a band above the keys.
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { appBottom = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .editorKeyBarHeight)) { note in
            editorKeyBarUp = (note.userInfo?["top"] as? CGFloat ?? 0) > 0
        }
        // ⇧⌘P command palette (posts the same menu notifications).
        .overlay {
            if showCommandPalette {
                CommandPaletteView(isPresented: $showCommandPalette)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: showCommandPalette)
        .onReceive(NotificationCenter.default.publisher(for: .menuOpenCommandPalette)) { _ in
            showCommandPalette = true
        }
        .preferredColorScheme(.dark)
        // Presentation mode — full-screen looping playback +
        // external-display routing. On `chrome` (the first body half) so the
        // long handler chain below stays under the type-checker's limit.
        .fullScreenCover(isPresented: $showPresent) {
            PresentationCoverView(url: renderedVideoURL) { showPresent = false }
        }
        // Once at launch, so that Present and History know the earlier
        // renders, and what a render that was cut short left behind goes.
        .task { RenderLibraryStore.shared.start() }
        // The video on show can be deleted in History or in Settings.
        .onReceive(RenderLibraryStore.shared.$items) { _ in
            if let url = renderedVideoURL, !FileManager.default.fileExists(atPath: url.path) {
                renderedVideoURL = nil
            }
        }
        // LaTeX loads as soon as the code needs it, never mid-render.
        .task { BusytexEngine.shared.noteCode(sourceCode) }
        .onChange(of: sourceCode) { _, code in BusytexEngine.shared.noteCode(code) }
        .onReceive(NotificationCenter.default.publisher(for: .menuRenderPresent)) { _ in
            showPresent = true
        }
        // pdflatex / md / nb in the terminal hand over what they produced.
        .quickLookPreview($terminalPreviewURL)
        .onReceive(NotificationCenter.default.publisher(for: .terminalPreviewRequest)) { note in
            guard let target = note.userInfo?["target"] as? String else { return }
            if target.hasPrefix("http://") || target.hasPrefix("https://") {
                if let url = URL(string: target) { UIApplication.shared.open(url) }
            } else {
                terminalPreviewURL = URL(fileURLWithPath: target)
            }
        }

        return chrome
        .onChange(of: detectedScenes) { _, scenes in
            if !selectedScene.isEmpty && !scenes.contains(selectedScene) {
                selectedScene = ""
            }
        }
        // ── Menu-bar (Magic Keyboard) wiring. Each notification is
        // posted by ManimStudioCommands when the user picks a menu
        // item or hits its accelerator. We observe at ContentView
        // level for app-wide actions; editor-local actions are
        // observed inside EditorPane.
        .onReceive(NotificationCenter.default.publisher(for: .menuFileNew))  { _ in fileRequest = .new }
        .onReceive(NotificationCenter.default.publisher(for: .menuFileOpen)) { _ in fileRequest = .open }
        .onReceive(NotificationCenter.default.publisher(for: .menuFileSave)) { _ in fileRequest = .save }
        .onReceive(NotificationCenter.default.publisher(for: .menuRenderRender))  { _ in triggerRender(quick: false) }
        .onReceive(NotificationCenter.default.publisher(for: .menuRenderPreview)) { _ in triggerRender(quick: true) }
        .onReceive(NotificationCenter.default.publisher(for: .menuRenderStop))    { _ in stopRender() }
        .onReceive(NotificationCenter.default.publisher(for: .menuRenderGPU))     { _ in
            let cur = UserDefaults.standard.object(forKey: "manim_gpu_on") as? Bool ?? true
            UserDefaults.standard.set(!cur, forKey: "manim_gpu_on")
        }
        .onReceive(NotificationCenter.default.publisher(for: .menuRenderClearOutputs)) { _ in
            confirmDeleteRenders = true
        }
        .alert("Delete every render?", isPresented: $confirmDeleteRenders) {
            Button("Delete All", role: .destructive) { RenderLibraryStore.shared.deleteAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every video, picture and page you have rendered will be deleted from the app. This can't be undone.")
        }
        // A file the terminal opened in the editor is saved as it's edited.
        .onChange(of: sourceCode) { _, text in EditedFile.shared.sourceChanged(text) }
        .onReceive(NotificationCenter.default.publisher(for: .menuViewTab)) { note in
            if let raw = (note.userInfo?["tab"] as? String),
               let tab = AppTab(rawValue: raw) {
                selectedTab = tab
            }
        }
        .modifier(SceneFileActions(request: $fileRequest, code: $sourceCode,
                                   selectedScene: $selectedScene, selectedTab: $selectedTab))
        .modifier(KeepsSession(tab: selectedTab, scene: selectedScene, output: renderedVideoURL))
        .sheet(item: Binding(
            get: { renderCompleteURL.map { RenderedItem(url: $0) } },
            set: { renderCompleteURL = $0?.url }
        )) { item in
            RenderCompleteSheet(url: item.url)
        }
    }

    // MARK: - Rendering

    private func triggerRender(quick: Bool) {
        guard !isRendering else { return }
        isRendering = true
        // The editor reports what is typed a moment after the last key, so
        // ⌘R straight after an edit rendered the code from before it.
        let editor = MonacoEditorView.shared()
        guard editor.currentText == sourceCode else { return beginRender(quick: quick, code: sourceCode) }
        editor.latestText { text in
            if let text, text != sourceCode { sourceCode = text }
            beginRender(quick: quick, code: text ?? sourceCode)
        }
    }

    private func beginRender(quick: Bool, code: String) {
        guard !isStopping else {   // Stop came first
            isRendering = false
            isStopping = false
            return
        }
        // Error marks are the last run's.
        NotificationCenter.default.post(name: .editorClearMarkers, object: nil)
        let label = quick ? "preview" : "render"
        guard code.contains(where: { !$0.isWhitespace }) else {
            let error = RenderError(message: "The editor is empty, so there is nothing to render.", line: nil)
            NotificationCenter.default.post(name: .renderEnded, object: nil, userInfo: ["hasOutput": false, "error": error])
            Haptics.notify(.error)
            isRendering = false
            return
        }
        Haptics.impact(quick ? .light : .medium)
        renderStartedAt = Date()
        PythonRuntime.shared.prepareForRender()
        RenderLibraryStore.shared.renderStarted()
        // Normally already loaded (noteCode); covers a render started
        // before the code was seen.
        if BusytexEngine.mayUseLaTeX(code) { BusytexEngine.shared.warmUp() }
        startRenderOutputPoller()
        startRenderHeartbeat(quick: quick)
        let target = selectedScene.isEmpty ? "all scenes" : selectedScene
        // Keep the render going if the user switches apps mid-render: on
        // iOS 26 a continued-processing task with the system's progress UI,
        // before that a ~30 s grace window (see BackgroundTaskGuard). When
        // iOS ends either, the render pauses rather than stops, and carries
        // on when the user returns. Released in renderEnded / stopRender.
        // A Final render ends with the save sheet; if that happens while the
        // user is in another app, a notification brings them back to it.
        if !quick { RenderNotifier.requestPermissionIfNeeded() }
        BackgroundTaskGuard.shared.begin(
            label: label,
            title: "\(quick ? "Previewing" : "Rendering") \(target)")
        // Render output flows into the live terminal automatically because
        // PythonRuntime redirects sys.stdout/stderr through PTYBridge's pipe.
        // We just write a header banner so the user sees where the run started.
        showInTerminal("\n\u{1b}[1;36m[\(label)]\u{1b}[0m starting at "
                       + "\(Date().formatted(date: .omitted, time: .standard)) — target: \(target)\r\n")
        // Read back in PythonRuntime, not by Python.
        setenv("OFFLINAI_MANIM_QUALITY", quick ? "low_quality" : "high_quality", 1)

        let scene: String? = selectedScene.isEmpty ? nil : selectedScene
        // Plain GCD, NOT Task.detached. The polling loop inside execute()
        // blocks on DispatchSemaphore.wait — that ties up a cooperative
        // thread for the whole render. Two renders in a row exhaust the
        // cooperative pool → MainActor messaging stalls → buttons stop
        // responding. Plain GCD has its own dedicated worker threads.
        DispatchQueue.global(qos: .userInitiated).async {
            // onOutput is intentionally a no-op for terminal display.
            // The wrapper's _StreamWriter tees stdout/stderr directly to
            // PTYBridge.stdoutPipeWriteFD via os.write(), so SwiftTerm
            // already shows live output as Python prints it, and feeding
            // it here too would show every line twice. We still pass the
            // closure (rather than nil) to keep PythonRuntime
            // in streaming mode — that triggers the file-poll loop which
            // is the canonical signal for "Python finished" + ensures
            // result.output is captured.
            let result = PythonRuntime.shared.execute(
                code: code,
                targetScene: scene,
                onOutput: { _ in /* PTY-tee handles terminal display */ }
            )
            DispatchQueue.main.async {
                self.renderEnded(quick: quick, result: result)
            }
        }
    }

    private func renderEnded(quick: Bool, result: PythonRuntime.ExecutionResult) {
        stopRenderOutputPoller()
        stopRenderHeartbeat()
        let stopped = isStopping
        let output = result.imagePath.map { URL(fileURLWithPath: $0) }
        if let output {
            renderedVideoURL = output
            showInTerminal("\n\u{1b}[1;32m[\(quick ? "preview" : "render")]\u{1b}[0m output: \(RenderOutputs.terminalPath(of: output))\r\n")
        }
        // An error is marked on its line, also when other scenes worked.
        let errors = result.failed && !stopped ? result.errors : []
        let marks = errors.compactMap { error in
            error.line.map { MonacoEditorView.EditorMarker(line: $0, column: error.column, message: error.message) }
        }
        if !marks.isEmpty {
            NotificationCenter.default.post(name: .editorSetMarkers, object: nil, userInfo: ["markers": marks])
        }
        let succeeded = output != nil && !result.failed && !stopped
        if stopped {
            Haptics.impact(.rigid)
        } else if result.failed {
            Haptics.notify(.error)
        } else if succeeded, !quick {
            // Offer to save the finished render to Files or Photos, or to
            // share it. Not after a Preview, where it would be in the way.
            renderCompleteURL = output
            Haptics.notify(.success)
        }
        if !quick, !stopped, succeeded || result.failed {
            RenderNotifier.renderEnded(fileName: output?.lastPathComponent, success: succeeded)
        }
        var ended: [String: Any] = ["hasOutput": output != nil && !stopped]
        if result.failed, !stopped {
            // The first is the one to begin with; the others may follow from it.
            ended["error"] = RenderError(message: errors.first?.message ?? "The render failed. The log says why.",
                                         line: errors.first?.line)
        }
        NotificationCenter.default.post(name: .renderEnded, object: nil, userInfo: ended)
        isRendering = false
        isStopping = false
        RenderLibraryStore.shared.renderEnded()
        BackgroundTaskGuard.shared.end(success: succeeded)
        PTYBridge.shared.showPrompt(result.prompt)
    }

    private func showInTerminal(_ text: String) {
        text.withCString { cs in
            _ = Darwin.write(PTYBridge.shared.stdoutPipeWriteFD, cs, strlen(cs))
        }
    }

    private func stopRender() {
        guard isRendering, !isStopping else { return }
        Haptics.impact(.rigid)
        // Show it at once; the run itself ends at Python's next line.
        isStopping = true
        showInTerminal("\n\u{1b}[1;33m[stop]\u{1b}[0m stopping…\r\n")
        PythonRuntime.shared.requestRenderCancel()
        BackgroundTaskGuard.shared.end()
        stopRenderOutputPoller()
        stopRenderHeartbeat()
    }

    private func startRenderOutputPoller() {
        stopRenderOutputPoller()
        let timer = Timer(timeInterval: 1.5, repeats: true) { _ in
            DispatchQueue.main.async {
                if isRendering, let url = PythonRuntime.shared.latestResult(), url != renderedVideoURL {
                    renderedVideoURL = url
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        renderOutputPoller = timer
    }

    private func stopRenderOutputPoller() {
        renderOutputPoller?.invalidate()
        renderOutputPoller = nil
    }

    private func startRenderHeartbeat(quick: Bool) {
        stopRenderHeartbeat()
        let started = renderStartedAt
        let size = RenderResolution.pixelSize(preview: quick)
        let note = size.w.multipliedReportingOverflow(by: size.h).partialValue >= 3840 * 2160
            ? " — at this size a frame can take a while" : ""
        let timer = Timer(timeInterval: 4, repeats: true) { _ in
            let seconds = Int(Date().timeIntervalSince(started))
            let elapsed = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
            DispatchQueue.main.async {
                PTYBridge.shared.showStatus("⏳ rendering, \(elapsed)\(note)")
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        renderHeartbeat = timer
    }

    private func stopRenderHeartbeat() {
        renderHeartbeat?.invalidate()
        renderHeartbeat = nil
        PTYBridge.shared.showStatus(nil)
    }
}

#Preview { ContentView() }

// MARK: - File document for Save (.py)

struct PythonSourceDoc: FileDocument {
    static var readableContentTypes: [UTType] { [.pythonScript, .plainText] }
    static var writableContentTypes: [UTType] { [.pythonScript] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        let data = configuration.file.regularFileContents ?? Data()
        text = String(data: data, encoding: .utf8) ?? ""
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

extension UTType {
    /// public.python-script — declared by the system on iOS 14+.
    static var pythonScript: UTType {
        UTType("public.python-script") ?? .plainText
    }
}

/// Wraps a URL so that .sheet(item:) can identify it.
private struct RenderedItem: Identifiable {
    let url: URL
    var id: URL { url }
}
