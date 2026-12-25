import UIKit
import WebKit

/// A WKWebView-hosted Monaco editor with Python IntelliSense.
/// Bridges to Swift via WKScriptMessageHandler for text-change notifications
/// and `resolveRequest` queries that hit the Python daemon for docstrings/signatures.
///
/// The bundled Monaco distribution is the Vite-built one (vs/loader.js +
/// vs/editor/editor.main.js + hashed workers under vs/assets/). The
/// editor.main.js module installs its own `MonacoEnvironment.getWorker`
/// pointing at those hashed files, so the editor.html bootstrap no
/// longer needs to declare its own (legacy `getWorkerUrl` pointed at
/// `vs/base/worker/workerMain.js`, which doesn't exist in this
/// distribution and was causing the editor to wedge at load). With
/// that fix in place, monacoEnabled is back to true; the UITextView
/// fallback is kept for older bundles or when JS is disabled.
final class MonacoEditorView: UIView {

    // MARK: - Public API

    /// One editor for the app, moved into whichever editor pane shows it:
    /// the phone layout builds a new pane each time Editor comes back, and
    /// a new view loaded Monaco (4 MB of script, a web content process)
    /// again and started with no undo history, cursor or scroll.
    static func shared() -> MonacoEditorView {
        if let sharedView { return sharedView }
        let view = MonacoEditorView(frame: .zero)
        // Creating it can come back here before it returns (seen at
        // launch; see TerminalPaneViewController.sharedTerminal). The
        // nested call's view is the one everyone shares; this one would
        // load Monaco for nothing, kept alive by its message handler.
        if let sharedView {
            view.discard()
            return sharedView
        }
        sharedView = view
        return view
    }
    private static var sharedView: MonacoEditorView?

    /// Stops a view that won't be used and lets it go.
    private func discard() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "editor")
        NotificationCenter.default.removeObserver(self)
    }

    /// True when the WKWebView Monaco editor should be used. Flip to
    /// false to force the UITextView fallback (e.g. while debugging a
    /// bundle change without rebuilding).
    static let monacoEnabled = true

    /// Fired whenever the editor's text changes (debounced ~150ms in Monaco
    /// path, immediate in fallback).
    var onTextChanged: ((String) -> Void)?
    /// Fired when the editor finishes loading and is ready to accept code.
    var onEditorReady: (() -> Void)?
    /// The most recent text the editor reported (mirror, to avoid async gets on the hot path).
    private(set) var currentText: String = ""

    // MARK: - Internals

    let webView: WKWebView
    /// Plain UITextView used when `monacoEnabled` is false. Mirrors the
    /// behaviour the app had before the Monaco port — line numbers and
    /// rich IntelliSense are gone, but typing/scrolling/selection work.
    private let fallbackTextView = UITextView()
    private var isReady = false
    /// Monaco has loaded and taken the code.
    var isEditorReady: Bool { isReady }
    private var pendingSetCode: (code: String, language: String)?
    /// The page's process ended while the app was in the background.
    private var reloadOnReturn = false
    /// Asked for before the page had loaded: inserted once it has the code.
    private var pendingInserts: [String] = []
    /// Font size in points; Monaco's own default until a pane sets one.
    private var fontSize: CGFloat = 13
    /// When the page started loading, for the "ready" log line.
    private var loadStarted = Date()
    /// Typing on the on-screen keyboard rather than a hardware one; see
    /// `setTouchTyping` in editor.html.
    private var typingOnScreen = false

    /// Coding keys over the on-screen keyboard (KeyBar), shown while
    /// Monaco has focus.
    private lazy var keyBar = KeyBar.editor(
        send: { [weak self] key, text in self?.sendKey(key, text: text) },
        hideKeyboard: { [weak self] in self?.hideKeyboard() })
    private lazy var keyBarPresenter = FloatingKeyBarPresenter(bar: keyBar, host: self)

    // MARK: iPhone Duo, held like a laptop
    //
    // Half-open with the hinge across the screen, iOS gives the keyboard
    // the whole lower half and the app the upper half. The keyboard comes
    // up by itself there when the editor is showing (the lower half is
    // the keyboard), with the key bar on its keys as everywhere else, and
    // goes away when the Duo is opened out flat.
    private var hingePartlyOpen = false
    private var laptopPosture = false
    private var hingeInteraction: UIInteraction?

    // Held like a book (half-open, hinge top to bottom: the window is wider
    // than tall), the right screen is ManimStudio's keyboard
    // (DuoBookKeyboard). The editor keeps the focus with an empty input
    // view, so iOS shows no keyboard, and takes the keys from there.
    private var bookPosture = false
    private let noKeyboard = UIView(frame: .zero)
    private lazy var bookBar = KeyBar.editor(
        send: { [weak self] key, text in self?.sendKey(key, text: text) },
        hideKeyboard: { [weak self] in self?.hideKeyboard() })
    private lazy var bookSink = DuoKeyTarget.Sink(owner: ObjectIdentifier(self), bar: bookBar) {
        [weak self] press in self?.bookKey(press)
    }

    private func bookKey(_ press: DuoKeyTarget.Press) {
        switch press {
        case .text(let text):
            // An armed ctrl takes the next letter: ⌃A select all, ⌃C copy…
            if bookBar.modifierArmed, text.count == 1, text.first?.isLetter == true {
                bookBar.modifierArmed = false
                sendKey("ctrlKey", text: text.lowercased())
            } else {
                sendKey("text", text: text)
            }
        case .backspace: sendKey("backspace", text: "")
        case .enter: sendKey("enter", text: "")
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, Self.monacoEnabled {
            // Back in a window after detach() turned the bar off: typing can
            // carry on through the move without a new focus message.
            keyBarPresenter.isActive = webContentView?.isFirstResponder ?? false
            // Moved into a new pane (the phone layout's Editor coming back):
            // after the pane switch's animation, as the page load used to.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.focusForLaptop() }
        }
        guard window != nil, hingeInteraction == nil else { return }
        if #available(iOS 27.1, *) {
            let interaction = UIHingeInteraction { [weak self] _, update in
                self?.hingePartlyOpen = update.hinge?.status == .partiallyOpen
                self?.updateLaptopPosture()
                self?.keyBarPresenter.hingeMoved()
            }
            addInteraction(interaction)
            hingeInteraction = interaction
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateLaptopPosture()   // rotation turns book posture into laptop
    }

    private func updateLaptopPosture() {
        guard let window else { return }
        // Laptop: half-open, and the hinge runs across the window (it's
        // taller than wide). Book: the hinge runs top to bottom.
        let laptop = hingePartlyOpen && window.bounds.height > window.bounds.width
        let book = hingePartlyOpen && window.bounds.width > window.bounds.height
        if book != bookPosture {
            bookPosture = book
            webView.setKeyboard(book ? noKeyboard : nil)
            if book {
                if webContentView?.isFirstResponder == true { DuoKeyTarget.shared.activate(bookSink) }
                focusForLaptop()
            } else {
                DuoKeyTarget.shared.deactivate(self)
                // Opened out flat: no keyboard, rather than iOS's popping up.
                if !hingePartlyOpen { hideKeyboard() }
            }
        }
        guard laptop != laptopPosture else { return }
        let wasLaptop = laptopPosture
        laptopPosture = laptop
        keyBarPresenter.laptopHinge = laptop
        if laptop {
            focusForLaptop()
        } else if wasLaptop && !hingePartlyOpen {
            // Opened out flat (or closed): the keyboard goes with the
            // laptop posture. Turned on its side it stays.
            hideKeyboard()
        }
    }

    /// Held like a laptop or a book on the editor: the keyboard's screen
    /// types into it straight away. Also once the page has loaded, and when
    /// the editor moves into a new pane.
    private func focusForLaptop() {
        guard laptopPosture || bookPosture, isReady, isOnScreen else { return }
        webView.becomeFirstResponder()
        webView.evaluateJavaScript("window.__editor && window.__editor.focusEditor && window.__editor.focusEditor()")
    }

    @objc private func workspaceTabShown() {
        // Once the tab is in front and hit-testable.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.focusForLaptop() }
    }

    /// Whether this editor is what's showing: the Workspace is kept alive
    /// (hidden, without hit testing) while other tabs are up.
    private var isOnScreen: Bool {
        guard let window, !isHidden, alpha > 0.01 else { return false }
        let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: window)
        return window.hitTest(center, with: nil)?.isDescendant(of: self) ?? false
    }

    override init(frame: CGRect) {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.allowsInlineMediaPlayback = true
        let ucc = WKUserContentController()
        config.userContentController = ucc
        // Allow WebGL/workers for Monaco
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.098, green: 0.102, blue: 0.114, alpha: 1)

        if Self.monacoEnabled {
            ucc.add(self, name: "editor")
            setupView()
            loadEditor()
            NotificationCenter.default.addObserver(
                self, selector: #selector(workspaceTabShown),
                name: .workspaceTabShown, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(appReturning),
                name: UIApplication.willEnterForegroundNotification, object: nil)
            keyBarPresenter.onTypingOnScreenChange = { [weak self] onScreen in
                self?.typingOnScreen = onScreen
                self?.applyTypingMode()
            }
        } else {
            setupFallbackView()
            // Ready immediately so any setCode queued by the controller
            // before viewDidLoad finishes flows through on the next tick.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isReady = true
                self.onEditorReady?()
                if let pending = self.pendingSetCode {
                    self.pendingSetCode = nil
                    self.setCode(pending.code, language: pending.language)
                }
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func setupView() {
        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        // KEEP the outer scrollView enabled — touch/pointer events flow
        // through it to Monaco's internal DOM scrollHandler. Disabling
        // it was silently swallowing two-finger-pan / wheel-scroll /
        // cursor-drag events on Mac Catalyst and iPad, so Monaco could
        // never see them. The body has `overflow: hidden` so the
        // scrollView itself never actually scrolls — Monaco's internal
        // div does. Directional locks stay off so horizontal pan
        // (wide lines) works too.
        webView.scrollView.isScrollEnabled = true
        webView.scrollView.delaysContentTouches = false  // selection gestures fire instantly
        webView.scrollView.canCancelContentTouches = false
        // Allow long-press / drag text selection — WKWebView treats
        // selection gestures through its scrollView by default; we
        // don't need to do anything special here, but make damn sure
        // nothing we set later accidentally gates it.
        webView.allowsLinkPreview = false       // don't steal long-press
        webView.isUserInteractionEnabled = true

        // Inspectable in debug builds so you can Safari-inspect Monaco
        // (right-click → Inspect Element) — invaluable for diagnosing
        // selection/scroll misbehaviour. No-op on release.
        #if DEBUG
        if #available(iOS 16.4, macCatalyst 16.4, *) {
            webView.isInspectable = true
        }
        #endif

        webView.hideFormAccessoryBar()
        // The keyboard takes its look from the focused view. SwiftUI's
        // dark scheme didn't reach the web view, so with the system in
        // light mode a light keyboard came up under the dark editor.
        webView.overrideUserInterfaceStyle = .dark

        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Re-attach Monaco's text input on every tap. After a manim
        // render the WKWebView's UITextInput conformance goes stale
        // (keyboard logs `View <(null)> does not conform to UITextInput
        // protocol`) and the editor stops accepting keystrokes. Forcing
        // becomeFirstResponder + JS editor.focus() rebinds it.
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTapToFocus))
        tap.cancelsTouchesInView = false   // let Monaco still receive the click
        tap.delegate = self
        webView.addGestureRecognizer(tap)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { keyBarPresenter.detach() }
    }

    /// Tells Monaco whether typing is on the screen, so Return there
    /// always starts a new line instead of taking a suggestion.
    private func applyTypingMode() {
        guard isReady else { return }
        webView.evaluateJavaScript(
            "window.__editor && window.__editor.setTouchTyping && window.__editor.setTouchTyping(\(typingOnScreen))")
    }

    /// A key from the key bar, handed to `window.__editor.key`.
    private func sendKey(_ key: String, text: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [key, text]),
              let args = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__editor && window.__editor.key(...\(args))")
    }

    /// Blurs Monaco's text area rather than only ending editing natively:
    /// that dropped WebKit's input session but left the text area focused
    /// in the page, so the next tap raised no new focus and a hardware
    /// keyboard's keys went nowhere until the on-screen one was brought
    /// back.
    private func hideKeyboard() {
        webView.evaluateJavaScript("document.activeElement && document.activeElement.blur()") { [weak self] _, _ in
            self?.webView.endEditing(true)
        }
    }

    /// WebKit's view that takes keyboard input.
    private var webContentView: UIView? {
        webView.scrollView.subviews.first { String(describing: type(of: $0)).hasPrefix("WKContent") }
    }

    @objc private func handleTapToFocus() {
        // Typing reaches the page only while WebKit's content view is first
        // responder. If it isn't (the keyboard was put away some other way
        // while the text area kept the page's focus), blur and refocus the
        // text area so WebKit starts a new input session.
        let typing = webContentView?.isFirstResponder ?? false
        webView.becomeFirstResponder()
        webView.evaluateJavaScript(typing
            ? "window.__editor && window.__editor.focusEditor && window.__editor.focusEditor()"
            : "window.__editor && window.__editor.refocusEditor && window.__editor.refocusEditor()")
    }

    private func loadEditor() {
        guard let url = Bundle.main.url(forResource: "editor", withExtension: "html") else {
            print("[MonacoEditor] editor.html not found in bundle")
            return
        }
        loadStarted = Date()
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    private func setupFallbackView() {
        fallbackTextView.translatesAutoresizingMaskIntoConstraints = false
        fallbackTextView.backgroundColor = UIColor(red: 0.039, green: 0.039, blue: 0.059, alpha: 1)
        fallbackTextView.textColor = UIColor(red: 0.94, green: 0.94, blue: 0.96, alpha: 1)
        fallbackTextView.tintColor = UIColor(red: 0.66, green: 0.33, blue: 0.97, alpha: 1)
        fallbackTextView.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        fallbackTextView.autocapitalizationType = .none
        fallbackTextView.autocorrectionType = .no
        fallbackTextView.smartDashesType = .no
        fallbackTextView.smartQuotesType = .no
        fallbackTextView.smartInsertDeleteType = .no
        fallbackTextView.spellCheckingType = .no
        fallbackTextView.keyboardAppearance = .dark
        fallbackTextView.alwaysBounceVertical = true
        fallbackTextView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        fallbackTextView.delegate = self
        addSubview(fallbackTextView)
        NSLayoutConstraint.activate([
            fallbackTextView.topAnchor.constraint(equalTo: topAnchor),
            fallbackTextView.leadingAnchor.constraint(equalTo: leadingAnchor),
            fallbackTextView.trailingAnchor.constraint(equalTo: trailingAnchor),
            fallbackTextView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    // MARK: - JS → Swift commands

    /// Replace the editor's code and set the language mode.
    ///
    /// Uses an explicit completion handler on `evaluateJavaScript` so
    /// that if the JS side errors out (escape bug, `window.__editor`
    /// not yet defined, WKWebView in a bad state, size limit, etc.)
    /// we see it in the console instead of silently leaving the buffer
    /// stale — that was the "file switched but content didn't update"
    /// symptom: the filename label updated synchronously from Swift,
    /// but `model.setValue(code)` never ran because the JS snippet
    /// threw, and the error vanished into `evaluateJavaScript`'s nil
    /// completion handler.
    ///
    /// `keepPlace`: it's the same code laid out anew (Format), so the cursor
    /// and the scroll position stay.
    func setCode(_ code: String, language: String = "python", keepPlace: Bool = false) {
        guard isReady else {
            pendingSetCode = (code, language)
            return
        }
        currentText = code
        if !Self.monacoEnabled {
            fallbackTextView.text = code
            return
        }
        let escaped = escapeForTemplate(code)
        let js = "window.__editor.setCode(`\(escaped)`, '\(language)', \(keepPlace)); true;"
        webView.evaluateJavaScript(js) { [weak self] _, err in
            guard let err = err else { return }
            // Log the failure AND retry once on the next runloop tick.
            // Common cause: a stray unescaped char in `code` that makes
            // the template-literal close early. The retry path uses
            // `postMessage` + a JSON-string payload, which doesn't need
            // to live inside a template literal and so doesn't share
            // the escaping hazard.
            print("[MonacoEditor] setCode JS failed: \(err.localizedDescription) — retrying via JSON payload")
            self?.setCodeViaJSON(code, language: language)
        }
    }

    /// Retry path that avoids template-literal escaping entirely by
    /// passing the code through `JSONSerialization` (which produces a
    /// valid JS string literal for any input) and `JSON.parse` on the
    /// JS side. Slower than the template-literal path, but immune to
    /// character-escaping bugs in `escapeForTemplate`.
    private func setCodeViaJSON(_ code: String, language: String) {
        guard let payload = try? JSONSerialization.data(
                withJSONObject: ["code": code, "language": language]),
              let json = String(data: payload, encoding: .utf8) else {
            print("[MonacoEditor] setCodeViaJSON: JSON encode failed")
            return
        }
        // Wrap in parens + JSON.parse so quotes/backslashes in `json`
        // don't need further escaping in the outer template literal.
        let js = """
        (function() {
          var o = \(json);
          window.__editor.setCode(o.code, o.language);
          return true;
        })();
        """
        webView.evaluateJavaScript(js) { _, err in
            if let err = err {
                print("[MonacoEditor] setCodeViaJSON JS failed: \(err.localizedDescription)")
            }
        }
    }

    /// Adds code on lines of its own, near the cursor (see editor.html).
    func insertCode(_ code: String) {
        guard isReady else {
            pendingInserts.append(code)
            return
        }
        if !Self.monacoEnabled {
            let range = fallbackTextView.selectedRange
            if let textRange = fallbackTextView.selectedTextRange {
                fallbackTextView.replace(textRange, withText: code)
            } else {
                fallbackTextView.text.append(code)
            }
            currentText = fallbackTextView.text ?? ""
            onTextChanged?(currentText)
            // Position cursor at end of inserted block.
            let newPos = range.location + (code as NSString).length
            fallbackTextView.selectedRange = NSRange(location: newPos, length: 0)
            return
        }
        let escaped = escapeForTemplate(code)
        webView.evaluateJavaScript("window.__editor.insertCode(`\(escaped)`)")
    }

    /// Shows `line` (from 1) and puts the cursor on it.
    func goToLine(_ line: Int) {
        guard isReady, Self.monacoEnabled else { return }
        webView.evaluateJavaScript("window.__editor.goToLine(\(line))")
    }

    /// Re-tag the editor's syntax-highlighting language without
    /// touching the buffer contents. Used when the user toggles
    /// the Python / C / C++ / Fortran selector — only the highlighter
    /// changes; their typed code stays put.
    /// Monaco's font size, line height in proportion (20 pt at its 13).
    func setFontSize(_ size: CGFloat) {
        guard size != fontSize else { return }
        fontSize = size
        applyFontSize()
    }

    private func applyFontSize() {
        guard isReady, Self.monacoEnabled else { return }
        webView.evaluateJavaScript(
            "window.__editor && window.__editor.setFontSize && window.__editor.setFontSize(\(Int(fontSize)))")
    }

    func setLanguage(_ language: String) {
        guard isReady else { return }
        if !Self.monacoEnabled {
            // Fallback UITextView has no syntax highlighting; nothing to do.
            return
        }
        let escaped = language.replacingOccurrences(of: "'", with: "\\'")
        webView.evaluateJavaScript(
            "window.__editor.setLanguage('\(escaped)'); true;",
            completionHandler: nil)
    }

    /// Get the current text asynchronously.
    func getText(completion: @escaping (String) -> Void) {
        if !Self.monacoEnabled {
            completion(fallbackTextView.text ?? currentText)
            return
        }
        webView.evaluateJavaScript("window.__editor.getText()") { [weak self] result, _ in
            let text = result as? String ?? self?.currentText ?? ""
            completion(text)
        }
    }

    /// The text in the editor this moment, with what was typed since the last
    /// report (they come a little after the last key). nil when the editor
    /// isn't loaded or doesn't answer at once.
    func latestText(completion: @escaping (String?) -> Void) {
        guard isReady, Self.monacoEnabled else { return completion(nil) }
        var answered = false
        func answer(_ text: String?) {
            guard !answered else { return }
            answered = true
            completion(text)
        }
        webView.evaluateJavaScript("window.__editor.getText()") { result, _ in answer(result as? String) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { answer(nil) }
    }

    /// Push a pre-built `{"modules": {mod: {name: kind, ...}, ...}}` JSON
    /// payload (built by `LibrarySymbolBuilder` after Python boots) into
    /// Monaco. The completion provider merges this with its hardcoded
    /// LIB_SYMBOLS so introspection-discovered names show up in suggest.
    /// Push a list of error markers (one per offending line) into
    /// Monaco. Each marker shows a red gutter dot + a tooltip and
    /// shows up in Monaco's problems counter. Pass an empty array
    /// to clear all markers.
    struct EditorMarker {
        let line: Int
        let column: Int
        let message: String
    }
    func setMarkers(_ markers: [EditorMarker]) {
        guard isReady, Self.monacoEnabled else { return }
        let payload: [[String: Any]] = markers.map {
            [
                "line": $0.line,
                "column": $0.column,
                "message": $0.message,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__editor && window.__editor.setMarkers(\(json));")
    }

    func setSymbolIndexJSON(_ json: String) {
        guard isReady, Self.monacoEnabled else { return }
        webView.evaluateJavaScript("window.__editor.setSymbolIndex(\(json))")
    }

    /// Trigger one of Monaco's built-in editor actions by ID.
    /// IDs are documented at https://microsoft.github.io/monaco-editor/api/
    /// e.g. "actions.find", "editor.action.startFindReplaceAction",
    /// "editor.action.formatDocument", "editor.action.commentLine".
    func runEditorAction(_ id: String) {
        guard isReady, Self.monacoEnabled else { return }
        webView.becomeFirstResponder()
        // window.__editor is the Swift-facing API wrapper. The inner
        // `editor` reference is captured in a closure inside editor.html
        // and isn't exposed as a property — earlier code that probed
        // `window.__editor.editor || .monacoEditor` always whiffed,
        // making Find/Replace silently no-op. Call the explicit
        // runAction method that editor.html exposes.
        let escaped = id.replacingOccurrences(of: "'", with: "\\'")
        webView.evaluateJavaScript("""
            window.__editor && window.__editor.runAction && window.__editor.runAction('\(escaped)');
            """)
    }

    /// Re-focus the editor input. Useful after a render: the WKWebView's
    /// text-input attachment goes stale (the keyboard logs `View <null>
    /// does not conform to UITextInput protocol`) and tapping the editor
    /// alone doesn't always reattach. Calling editor.focus() forces
    /// Monaco to put its caret back into a real input field.
    func refocus() {
        guard isReady, Self.monacoEnabled else { return }
        webView.becomeFirstResponder()
        webView.evaluateJavaScript("window.__editor && window.__editor.focusEditor && window.__editor.focusEditor()")
    }

    /// Convenience — empty index, mainly for first boot before Python is ready.
    func pushSymbolIndex() {
        setSymbolIndexJSON("{\"modules\":{}}")
    }

    // MARK: - Helpers

    /// Escape for JS template literal: backslash, backtick, `${`, and carriage returns.
    private func escapeForTemplate(_ s: String) -> String {
        return s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "$", with: "\\$")
    }
}

// MARK: - WKScriptMessageHandler

extension MonacoEditorView: UIGestureRecognizerDelegate {
    // Coexist with Monaco's own DOM tap handlers — recognize ours but
    // don't preempt theirs (Monaco's caret-positioning click still fires).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        return true
    }
}

extension MonacoEditorView: WKScriptMessageHandler {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "editor",
              let body = message.body as? [String: Any],
              let kind = body["kind"] as? String else { return }

        switch kind {
        case "ready":
            isReady = true
            CrashLogger.shared.log(String(format: "editor: Monaco ready in %.0f ms",
                                          Date().timeIntervalSince(self.loadStarted) * 1000), tag: "editor")
            // Before the code: the place is in lines of this size.
            if fontSize != 13 { applyFontSize() }
            if let place = LastSession.place {
                webView.evaluateJavaScript("window.__place = { line: \(place.line), column: \(place.column), "
                                           + "top: \(place.top), length: \(place.length) }; 0")
            }
            onEditorReady?()
            // Apply any setCode queued before ready
            if let pending = pendingSetCode {
                pendingSetCode = nil
                setCode(pending.code, language: pending.language)
            }
            // After the code, which the pane hands over on the next turn of
            // the main queue (onEditorReady).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let inserts = self.pendingInserts
                self.pendingInserts = []
                inserts.forEach(self.insertCode)
            }
            // Push symbol index now that JS is ready
            pushSymbolIndex()
            applyTypingMode()
            focusForLaptop()

        case "jserror":
            // editor.html installs a window.onerror that posts these.
            // Lets us see the precise reason Monaco failed to load
            // without attaching a Safari Web Inspector.
            let msg = body["msg"] as? String ?? "?"
            let src = body["src"] as? String ?? "?"
            let line = body["line"] as? Int ?? 0
            NSLog("[MonacoEditor] JS error: %@ (at %@:%d)", msg, src, line)

        case "textChanged":
            if let text = body["text"] as? String {
                currentText = text
                onTextChanged?(text)
            }

        case "place":
            if let line = body["line"] as? Int, let column = body["column"] as? Int,
               let top = body["top"] as? Double, let length = body["length"] as? Int {
                LastSession.place = .init(line: line, column: column, top: top, length: length)
            }

        case "focus":
            keyBarPresenter.isActive = body["focused"] as? Bool ?? false
            if bookPosture, body["focused"] as? Bool == true {
                DuoKeyTarget.shared.activate(bookSink)
            }
            // Monaco takes focus in its own touch handling, and WebKit
            // doesn't always make its content view first responder for it:
            // the caret showed but a hardware keyboard's keys went nowhere
            // (and no on-screen keyboard came up). Hand WebKit the focus
            // and refocus the text area so it starts an input session.
            if body["focused"] as? Bool == true, webContentView?.isFirstResponder == false {
                webView.becomeFirstResponder()
                webView.evaluateJavaScript(
                    "window.__editor && window.__editor.refocusEditor && window.__editor.refocusEditor()")
            }

        case "ctrlReleased":
            keyBar.modifierArmed = false
            if bookPosture { bookBar.modifierArmed = false }

        case "resolveRequest":
            handleResolveRequest(body)

        case "clipboardCopy":
            // Monaco sent selected text on Cmd+C/Cmd+X. Write to the
            // system pasteboard so it's available to other apps + the
            // iOS share sheet. Cut's buffer-side removal happens on
            // the JS side before this message arrives.
            if let text = body["text"] as? String, !text.isEmpty {
                UIPasteboard.general.string = text
            }

        case "clipboardPasteRequest":
            // Monaco wants to paste. Read the pasteboard and send the
            // text back via window.__editor.pasteFromClipboard(text).
            let text = UIPasteboard.general.string ?? ""
            let escaped = text
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "`", with: "\\`")
                .replacingOccurrences(of: "$", with: "\\$")
            webView.evaluateJavaScript("window.__editor.pasteFromClipboard(`\(escaped)`)")

        default:
            break
        }
    }

    private func handleResolveRequest(_ body: [String: Any]) {
        // ManimStudio doesn't ship the IntelliSenseEngine daemon — return
        // an empty resolve so Monaco's hover popup just doesn't fill in.
        guard let id = body["id"] as? String else { return }
        let js = "window.__editor.resolveResponse('\(id)', ``, ``)"
        webView.evaluateJavaScript(js)
    }
}

// MARK: - UITextViewDelegate (fallback path)

extension MonacoEditorView: WKNavigationDelegate {
    /// iOS ended the page's process — under memory pressure, most likely
    /// while the editor wasn't showing (it stays alive between panes).
    /// Load it again with the code it had, rather than leave it blank.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Behind other apps (a render carrying on there) memory is what's
        // short: iOS would only end it again. Load it when it's looked at.
        reloadOnReturn = UIApplication.shared.applicationState == .background
        CrashLogger.shared.log("editor: web content process ended — "
                               + (self.reloadOnReturn ? "reloading when the app is back" : "reloading"), tag: "editor")
        isReady = false
        keyBarPresenter.isActive = false
        if pendingSetCode == nil { pendingSetCode = (currentText, "python") }
        if !reloadOnReturn { loadEditor() }
    }

    @objc private func appReturning() {
        guard reloadOnReturn else { return }
        reloadOnReturn = false
        loadEditor()
    }
}

extension MonacoEditorView: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) {
        currentText = textView.text ?? ""
        onTextChanged?(currentText)
    }
}

// MARK: - WebKit's form bar

/// Associated-object key for the input view the content view returns.
nonisolated(unsafe) private var editorKeyboardKey: UInt8 = 0
nonisolated(unsafe) private var savedShortcutsKey: UInt8 = 0

private extension WKWebView {
    private var contentView: UIView? {
        scrollView.subviews.first { String(describing: type(of: $0)).hasPrefix("WKContent") }
    }

    /// Puts `keyboard` in place of the system keyboard while the editor has
    /// focus (nil: the system keyboard). The iPhone Duo held like a book
    /// gives it an empty view: the keys are on the right screen.
    func setKeyboard(_ keyboard: UIView?) {
        guard let content = contentView else { return }
        objc_setAssociatedObject(content, &editorKeyboardKey, keyboard, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // No shortcuts strip (WebKit's undo / redo / paste) without the
        // system keyboard: it would sit alone at the bottom of the screen.
        // Back for the system keyboard.
        let assistant = content.inputAssistantItem
        if keyboard != nil {
            if savedShortcuts == nil {
                savedShortcuts = (assistant.leadingBarButtonGroups, assistant.trailingBarButtonGroups)
            }
            assistant.leadingBarButtonGroups = []
            assistant.trailingBarButtonGroups = []
        } else if let saved = savedShortcuts {
            assistant.leadingBarButtonGroups = saved.0
            assistant.trailingBarButtonGroups = saved.1
            savedShortcuts = nil
        }
        content.reloadInputViews()
    }

    private var savedShortcuts: ([UIBarButtonItemGroup], [UIBarButtonItemGroup])? {
        get { objc_getAssociatedObject(self, &savedShortcutsKey) as? ([UIBarButtonItemGroup], [UIBarButtonItemGroup]) }
        set { objc_setAssociatedObject(self, &savedShortcutsKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// Drops WebKit's form bar (previous / next / Done) from over the
    /// keyboard. It does nothing useful for a code editor, and on a phone
    /// it took a third of the space left above the keyboard; the key bar
    /// has its own hide-keyboard key. WebKit's content view, which takes
    /// the keyboard's focus, gets a subclass whose inputAccessoryView is
    /// nil, the same way web-view app frameworks hide it. Its inputView
    /// is whatever setKeyboard gave it (nil: the system keyboard).
    func hideFormAccessoryBar() {
        guard let content = contentView else { return }
        let base: AnyClass = type(of: content)
        let name = "\(NSStringFromClass(base))_NoFormBar"
        if let existing = NSClassFromString(name) {
            object_setClass(content, existing)
            return
        }
        guard let subclass = objc_allocateClassPair(base, name, 0) else { return }
        let getter = #selector(getter: UIResponder.inputAccessoryView)
        if let method = class_getInstanceMethod(UIResponder.self, getter) {
            let nothing: @convention(block) (AnyObject) -> UIView? = { _ in nil }
            class_addMethod(subclass, getter, imp_implementationWithBlock(nothing),
                            method_getTypeEncoding(method))
        }
        let inputGetter = #selector(getter: UIResponder.inputView)
        if let method = class_getInstanceMethod(UIResponder.self, inputGetter) {
            let keyboard: @convention(block) (AnyObject) -> UIView? = { content in
                objc_getAssociatedObject(content, &editorKeyboardKey) as? UIView
            }
            class_addMethod(subclass, inputGetter, imp_implementationWithBlock(keyboard),
                            method_getTypeEncoding(method))
        }
        objc_registerClassPair(subclass)
        object_setClass(content, subclass)
    }
}
