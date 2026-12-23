import UIKit
import SwiftTerm

/// A reusable "terminal pane" that hosts a real xterm emulator
/// (SwiftTerm) attached to the shared PTY. Drop it anywhere a
/// terminal is needed and every byte Python writes to stdout/stderr
/// renders with correct ANSI color, `\r` line-overwrite, and
/// cursor positioning. pip, rich, tqdm, click, pytest all "just work"
/// because `os.isatty(1)` returns True inside Python.
final class TerminalPaneViewController: UIViewController {

    // MARK: - UI

    private let titleBar = UIView()
    private let trafficClose = UIButton(type: .system)
    private let trafficMin   = UIButton(type: .system)
    private let trafficMax   = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let interruptButton = UIButton(type: .system)
    private let fontMinusButton = UIButton(type: .system)
    private let fontPlusButton  = UIButton(type: .system)
    private let menuButton      = UIButton(type: .system)
    private let clearButton     = UIButton(type: .system)

    /// The actual xterm emulator view. One for the app, moved into
    /// whichever pane shows it: the phone layout builds a new pane each
    /// time Render Log comes back, and a new view would start blank (the
    /// screen and scrollback live in the view).
    let terminal = TerminalPaneViewController.sharedTerminal()
    private static var shared: FocusReportingTerminalView?

    /// Not a `static let`: creating the view can come back here before it
    /// returns — SwiftTerm's input accessory makes UIKit set up the
    /// keyboard's window, which asks SwiftUI about the status bar, which
    /// can build another terminal pane meanwhile — and a `static let`
    /// traps on that (it crashed at launch). The nested call makes the
    /// view that everyone then shares.
    private static func sharedTerminal() -> FocusReportingTerminalView {
        if let shared { return shared }
        let view = FocusReportingTerminalView()
        if let shared { return shared }
        shared = view
        return view
    }

    /// Optional prompt banner that the hosting VC can set.
    var onMinimize: (() -> Void)?
    var onMaximize: (() -> Void)?
    var onClose:    (() -> Void)?
    var onInterrupt: (() -> Void)?

    private var fontSize: CGFloat = 13
    private var fontFamily: String = "Menlo"

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.020, green: 0.024, blue: 0.032, alpha: 1.0)
        buildUI()

        // Point the shared PTY at this terminal (its output once the
        // terminal has its width; see attachToPTYWhenSized).
        terminal.terminalDelegate = PTYBridge.shared

        // Extra keys over the on-screen keyboard, in place of SwiftTerm's
        // generic accessory (see KeyBar).
        terminal.inputAccessoryView = keyBar
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        terminal.onFocusChange = { [weak self] focused in
            guard let self else { return }
            self.floatingBarPresenter.isActive = focused && self.laptopPosture
            if focused && self.bookPosture { DuoKeyTarget.shared.activate(self.bookSink) }
        }
        watchHinge()
        NotificationCenter.default.addObserver(
            self, selector: #selector(workspaceTabShown),
            name: .workspaceTabShown, object: nil)

        // Apply the saved font prefs, and live-update when the Settings
        // sheet changes terminal font size / family.
        applyFontSize()
        NotificationCenter.default.addObserver(
            self, selector: #selector(fontPrefsChanged),
            name: UserDefaults.didChangeNotification, object: nil)

        // After a tick (once the terminal has laid out and knows its
        // column count) send the size over to the PTY so rich / textual
        // auto-fit.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.syncSizeToPTY()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateLaptopPosture()   // rotation turns book posture into laptop
        attachToPTYWhenSized()
        syncSizeToPTY()
    }

    /// Output goes to the terminal once it's laid out at its width. Handed
    /// over at viewDidLoad, the output that waited for it — the banner and
    /// the prompt, on the phone layout where this pane is built only when
    /// Render Log is first opened — went into a terminal not yet sized,
    /// two columns wide, and stayed that way (SwiftTerm doesn't re-wrap).
    /// Until then PTYBridge keeps it, as before the pane existed.
    private func attachToPTYWhenSized() {
        guard PTYBridge.shared.terminalView !== terminal else { return }
        terminal.layoutIfNeeded()   // SwiftTerm works out its columns there
        guard terminal.getTerminal().cols >= 10 else { return }
        PTYBridge.shared.terminalView = terminal
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // viewDidDisappear detached the bar; the terminal may still have
        // the keyboard.
        floatingBarPresenter.isActive = laptopPosture && terminal.isFirstResponder
        // After the pane switch's animation, once the hinge has reported.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.focusForLaptop() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        floatingBarPresenter.detach()
    }

    // MARK: - iPhone Duo, held like a laptop
    //
    // Half-open with the hinge across the screen, iOS gives the keyboard
    // the lower half: keys at the bottom, a see-through band above them.
    // An input accessory goes on top of that band, well clear of the
    // keys, so the key bar floats on the keys instead, as the editor's
    // does (FloatingKeyBarPresenter), and the terminal stops at it. On
    // the phone layout the keyboard comes up by itself when the terminal
    // shows, as it does for the editor.

    private lazy var keyBar = KeyBar.terminal(for: terminal)
    private lazy var floatingBarPresenter = FloatingKeyBarPresenter(
        bar: KeyBar.terminal(for: terminal), host: view)
    private var hingePartlyOpen = false
    private var laptopPosture = false

    // Held like a book (hinge top to bottom), the right screen is
    // ManimStudio's keyboard (DuoBookKeyboard): the terminal keeps the
    // focus with an empty input view and takes the keys from there. Text
    // goes in as typed text, so an armed ctrl applies to it.
    private var bookPosture = false
    private let noKeyboard = UIView(frame: .zero)
    private lazy var bookSink = DuoKeyTarget.Sink(
        owner: ObjectIdentifier(self), bar: KeyBar.terminal(for: terminal)) { [weak self] press in
        guard let terminal = self?.terminal else { return }
        switch press {
        case .text(let text): terminal.insertText(text)
        case .backspace: terminal.deleteBackward()
        case .enter: terminal.send([0x0d])
        }
    }
    /// Showing on its own, not beside the editor (set by TerminalPane).
    var isOnlyPane = false

    private func watchHinge() {
        guard #available(iOS 27.1, *) else { return }
        view.addInteraction(UIHingeInteraction { [weak self] _, update in
            self?.hingePartlyOpen = update.hinge?.status == .partiallyOpen
            self?.updateLaptopPosture()
            self?.floatingBarPresenter.hingeMoved()
        })
    }

    private func updateLaptopPosture() {
        guard let window = view.window else { return }
        let laptop = hingePartlyOpen && window.bounds.height > window.bounds.width
        let book = hingePartlyOpen && window.bounds.width > window.bounds.height
        guard laptop != laptopPosture || book != bookPosture else { return }
        let wasHalfOpen = laptopPosture || bookPosture
        laptopPosture = laptop
        if book != bookPosture {
            bookPosture = book
            if book {
                if terminal.isFirstResponder { DuoKeyTarget.shared.activate(bookSink) }
            } else {
                DuoKeyTarget.shared.deactivate(self)
            }
        }
        // Opened out flat: the keyboard goes with the half-open posture.
        if wasHalfOpen && !hingePartlyOpen && terminal.isFirstResponder {
            _ = terminal.resignFirstResponder()
        }
        terminal.inputView = book ? noKeyboard : nil
        aboveKeyboard.isActive = !laptop && !book
        updateAccessory(reload: true)
        floatingBarPresenter.laptopHinge = laptop
        floatingBarPresenter.isActive = laptop && terminal.isFirstResponder
        focusForLaptop()
    }

    // MARK: - Hardware keyboard
    //
    // Typing on a hardware keyboard, iOS still shows the input accessory,
    // pinned to the bottom of the screen with nothing under it, and the
    // keyboard has esc, ctrl and the arrows itself. The bar goes then, as
    // the editor's does, and comes back with the on-screen keyboard (which
    // can be brought up with a hardware keyboard connected).
    //
    // What the keyboard covers of the window says which: on-screen keys
    // are hundreds of points tall, while a hardware keyboard brings the bar
    // and at most a shortcuts bar. Not the keyboard's height — with a
    // hardware keyboard iOS reports the full on-screen keyboard, mostly
    // below the screen (1.6.1 (4) read that and kept the bar). A key
    // pressed on a hardware keyboard says so too: it arrives as a UIPress
    // (on-screen keys don't). SwiftTerm keeps the letters' presses, so only
    // Return and the like came up the responder chain (1.6.1 (5)), but it
    // passes on every key's release. GCKeyboard said nothing with a Magic
    // Keyboard on an iPad Air (1.6.1 (3)). Each keyboard frame is logged.

    /// Typing on the on-screen keyboard (true) or a hardware one.
    private var typingOnScreen = true

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        hardwareKey(in: presses)
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        hardwareKey(in: presses)
        super.pressesEnded(presses, with: event)
    }

    private func hardwareKey(in presses: Set<UIPress>) {
        guard typingOnScreen, presses.contains(where: { $0.key != nil }) else { return }
        typingOnScreen = false
        CrashLogger.shared.log("terminal: a hardware key — key bar off", tag: "keyboard")
        updateAccessory()
    }

    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        guard let window = view.window, let screen = window.windowScene?.screen,
              let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        else { return }
        let overlap = window.bounds.maxY - window.convert(end, from: screen.coordinateSpace).minY
        let bar = terminal.isFirstResponder && terminal.inputAccessoryView === keyBar
            ? keyBar.bounds.height : 0
        if terminal.isFirstResponder {
            CrashLogger.shared.log("terminal: keyboard frame \(Int(end.height)) pt, \(Int(overlap)) pt over "
                                   + "the window, key bar \(Int(bar)) pt", tag: "keyboard")
        }
        // Only a keyboard that's up: going away it leaves the window, and a
        // floating or split on-screen keyboard reports no frame. Held like a
        // book the keyboard is ManimStudio's.
        guard terminal.isFirstResponder, !bookPosture, overlap > 0 else { return }
        let keys = overlap - bar
        let onScreen: Bool
        if keys > 200 { onScreen = true } else if keys < 120 { onScreen = false } else { return }
        guard onScreen != typingOnScreen else { return }
        typingOnScreen = onScreen
        CrashLogger.shared.log("terminal: \(onScreen ? "on-screen" : "hardware") keyboard — key bar "
                               + (onScreen ? "on" : "off"), tag: "keyboard")
        // After this notification: reloading the input views from inside
        // it starts another keyboard change while this one is running.
        DispatchQueue.main.async { [weak self] in self?.updateAccessory() }
    }

    /// The key bar as the terminal's accessory: not held half-open (the bar
    /// floats on the keys, or the keyboard is ManimStudio's own), and not
    /// while typing on a hardware keyboard.
    private func updateAccessory(reload: Bool = false) {
        let accessory: UIView? = laptopPosture || bookPosture || !typingOnScreen ? nil : keyBar
        guard reload || terminal.inputAccessoryView !== accessory else { return }
        terminal.inputAccessoryView = accessory
        terminal.reloadInputViews()
    }

    @objc private func workspaceTabShown() {
        // Once the tab is in front and hit-testable.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.focusForLaptop() }
    }

    /// Only where the terminal has the screen to itself (the phone
    /// layout's Render Log); next to the editor, the editor keeps it.
    private func focusForLaptop() {
        guard laptopPosture || bookPosture, isOnlyPane,
              let window = view.window, !terminal.isFirstResponder else { return }
        // Not while another tab hides the Workspace (it stays alive).
        let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
        guard window.hitTest(center, with: nil)?.isDescendant(of: view) ?? false else { return }
        _ = terminal.becomeFirstResponder()
    }

    // MARK: - UI construction

    private func buildUI() {
        // Inner title bar (traffic lights + Terminal · xterm-256color
        // strip + interrupt/font/menu/clear buttons) was removed — the
        // outer SwiftUI TerminalPane already exposes Copy + Del, and
        // the duplicate row was eating vertical space + showing extra
        // controls the user explicitly asked to drop.

        terminal.translatesAutoresizingMaskIntoConstraints = false
        terminal.backgroundColor = UIColor(red: 0.020, green: 0.024, blue: 0.032, alpha: 1.0)
        // Let SwiftTerm manage its own input — it renders a software
        // cursor and hands keystrokes to the delegate (PTYBridge).
        view.addSubview(terminal)

        // Down to the pane's bottom, but never under the keyboard: the pane
        // can reach under the on-screen keys on iPhone, and the newest lines
        // were hidden there, out of scrolling's reach. Half-open, the Duo's
        // keyboard frame starts above the keys (see updateLaptopPosture).
        let fill = terminal.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        fill.priority = .defaultHigh
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        NSLayoutConstraint.activate([
            terminal.topAnchor.constraint(equalTo: view.topAnchor),
            terminal.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            fill,
            aboveKeyboard,
            // A line or two whatever the keyboard leaves: SwiftTerm can't
            // be resized to nothing.
            terminal.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ])
    }

    private lazy var aboveKeyboard: NSLayoutConstraint = {
        let c = terminal.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor)
        c.priority = .required - 1
        return c
    }()

    private func buildTitleBar() {
        titleBar.translatesAutoresizingMaskIntoConstraints = false
        titleBar.backgroundColor = UIColor(red: 0.071, green: 0.071, blue: 0.102, alpha: 1.0)

        // Bottom divider line
        let divider = UIView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.backgroundColor = UIColor(white: 0.16, alpha: 1)
        titleBar.addSubview(divider)

        // Traffic lights — close/minimize/maximize
        func makeLight(_ button: UIButton, color: UIColor, glyph: String, action: Selector) {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.backgroundColor = color
            button.layer.cornerRadius = 6
            // Priority 999 so the 0-width temporary layout pass breaks this
            // gracefully instead of logging a constraint conflict on launch.
            let bw = button.widthAnchor.constraint(equalToConstant: 12)
            let bh = button.heightAnchor.constraint(equalToConstant: 12)
            bw.priority = .init(999); bh.priority = .init(999)
            bw.isActive = true; bh.isActive = true
            let cfg = UIImage.SymbolConfiguration(pointSize: 8, weight: .heavy)
            if let img = UIImage(systemName: glyph, withConfiguration: cfg)?
                .withTintColor(UIColor(white: 0.12, alpha: 1), renderingMode: .alwaysOriginal) {
                button.setImage(img, for: .normal)
            }
            button.addTarget(self, action: action, for: .touchUpInside)
        }
        makeLight(trafficClose, color: UIColor(red: 1.00, green: 0.38, blue: 0.38, alpha: 1),
                  glyph: "xmark", action: #selector(didTapClose))
        makeLight(trafficMin,   color: UIColor(red: 1.00, green: 0.75, blue: 0.20, alpha: 1),
                  glyph: "minus", action: #selector(didTapMinimize))
        makeLight(trafficMax,   color: UIColor(red: 0.35, green: 0.85, blue: 0.45, alpha: 1),
                  glyph: "arrow.up.left.and.arrow.down.right", action: #selector(didTapMaximize))

        let lights = UIStackView(arrangedSubviews: [trafficClose, trafficMin, trafficMax])
        lights.translatesAutoresizingMaskIntoConstraints = false
        lights.axis = .horizontal
        lights.spacing = 8

        // Center title
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = "Terminal · xterm-256color"
        titleLabel.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = UIColor(white: 0.88, alpha: 1)
        titleLabel.textAlignment = .center

        // Right-side icon buttons
        func iconButton(_ button: UIButton, systemName: String, tint: UIColor, action: Selector) {
            button.translatesAutoresizingMaskIntoConstraints = false
            var cfg = UIButton.Configuration.plain()
            cfg.image = UIImage(systemName: systemName,
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
            cfg.baseForegroundColor = tint
            button.configuration = cfg
            button.addTarget(self, action: action, for: .touchUpInside)
        }
        iconButton(interruptButton, systemName: "stop.fill",
                   tint: UIColor(red: 1, green: 0.5, blue: 0.5, alpha: 1),
                   action: #selector(didTapInterrupt))
        iconButton(fontMinusButton, systemName: "textformat.size.smaller",
                   tint: UIColor(white: 0.7, alpha: 1),
                   action: #selector(didTapFontSmaller))
        iconButton(fontPlusButton, systemName: "textformat.size.larger",
                   tint: UIColor(white: 0.7, alpha: 1),
                   action: #selector(didTapFontLarger))
        iconButton(menuButton, systemName: "ellipsis.circle",
                   tint: UIColor(white: 0.7, alpha: 1),
                   action: #selector(didTapMenu))
        iconButton(clearButton, systemName: "trash",
                   tint: UIColor(white: 0.7, alpha: 1),
                   action: #selector(didTapClear))

        let rightControls = UIStackView(arrangedSubviews: [
            interruptButton, fontMinusButton, fontPlusButton,
            menuButton, clearButton,
        ])
        rightControls.translatesAutoresizingMaskIntoConstraints = false
        rightControls.axis = .horizontal
        rightControls.spacing = 0

        titleBar.addSubview(lights)
        titleBar.addSubview(titleLabel)
        titleBar.addSubview(rightControls)

        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: titleBar.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 0.5),

            lights.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 10),
            lights.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),

            titleLabel.centerXAnchor.constraint(equalTo: titleBar.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: lights.trailingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: rightControls.leadingAnchor, constant: -12),

            rightControls.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -4),
            rightControls.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            rightControls.heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    // MARK: - Actions

    @objc private func didTapClose()     { onClose?() }
    @objc private func didTapMinimize()  { onMinimize?() }
    @objc private func didTapMaximize()  { onMaximize?() }
    @objc private func didTapInterrupt() {
        // Send Ctrl+C (0x03) to the PTY — Python sees it as SIGINT.
        PTYBridge.shared.send(data: [0x03])
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onInterrupt?()
    }

    @objc private func didTapFontSmaller() {
        // Persist first; applyFontSize() reads the value back from defaults
        // so the +/- buttons and the Settings slider stay in sync.
        UserDefaults.standard.set(Double(max(9, fontSize - 1)), forKey: "manim_terminal_font")
        applyFontSize()
    }

    @objc private func didTapFontLarger() {
        UserDefaults.standard.set(Double(min(22, fontSize + 1)), forKey: "manim_terminal_font")
        applyFontSize()
    }

    @objc private func didTapClear() {
        // CSI 2J (erase display) + CSI H (home cursor)
        PTYBridge.shared.showStatus(nil)
        PTYBridge.shared.terminalView?.feed(text: "\u{1b}[2J\u{1b}[H")
    }

    @objc private func didTapMenu(_ sender: UIButton) {
        let alert = UIAlertController(title: "Render Log", message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Reset PTY (reconnect Python)", style: .destructive) { [weak self] _ in
            self?.resetPTY()
        })
        alert.addAction(UIAlertAction(title: "Send Ctrl+D (EOF)", style: .default) { _ in
            PTYBridge.shared.send(data: [0x04])
        })
        alert.addAction(UIAlertAction(title: "Send Ctrl+Z (suspend)", style: .default) { _ in
            PTYBridge.shared.send(data: [0x1a])
        })
        alert.addAction(UIAlertAction(title: "Paste clipboard into terminal", style: .default) { _ in
            if let text = UIPasteboard.general.string {
                PTYBridge.shared.send(text: text)
            }
        })
        alert.addAction(UIAlertAction(title: "Select all in terminal", style: .default) { [weak self] _ in
            self?.terminal.selectAll(nil)
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = sender
            popover.sourceRect = sender.bounds
        }
        present(alert, animated: true)
    }

    private func resetPTY() {
        // Clear the screen, then actually tear down + restart the PTY
        // read loop (recovers a wedged stdin/stdout pipe), and finally
        // send a newline so the Python shell re-prompts.
        PTYBridge.shared.showStatus(nil)
        PTYBridge.shared.terminalView?.feed(text: "\u{1b}[2J\u{1b}[H")
        PTYBridge.shared.reset()
        PTYBridge.shared.send(data: [0x0a])
    }

    private func applyFontSize() {
        (fontSize, fontFamily) = Self.fontChoice
        terminal.font = Self.preferredFont
        syncSizeToPTY()
    }

    /// The terminal's size and font family from Settings.
    private static var fontChoice: (CGFloat, String) {
        let d = UserDefaults.standard
        let size = d.object(forKey: "manim_terminal_font") as? Double ?? 13
        return (CGFloat(max(9, min(22, size))), d.string(forKey: "manim_terminal_font_family") ?? "Menlo")
    }

    static var preferredFont: UIFont {
        let (size, family) = fontChoice
        return resolveFont(size: size, family: family)
    }

    /// Resolve a font-family label from Settings ("Menlo" / "SF Mono" /
    /// "Courier") to a concrete UIFont, falling back to the system
    /// monospaced face if the named font can't be loaded.
    private static func resolveFont(size: CGFloat, family: String) -> UIFont {
        let named: UIFont?
        switch family {
        case "SF Mono": named = UIFont(name: "SFMono-Regular", size: size)
        case "Courier": named = UIFont(name: "Courier", size: size)
        case "Menlo":   named = UIFont(name: "Menlo", size: size)
        default:        named = nil
        }
        return named ?? UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// React to the Settings sheet writing manim_terminal_font[_family].
    /// UserDefaults.didChangeNotification fires for ANY key, so re-apply
    /// only when the terminal's own prefs actually changed (avoids spamming
    /// the PTY with size syncs during a render).
    @objc private func fontPrefsChanged() {
        guard Self.fontChoice != (fontSize, fontFamily) else { return }
        DispatchQueue.main.async { [weak self] in self?.applyFontSize() }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func syncSizeToPTY() {
        // After font or view size change, tell the PTY the new cols/rows.
        let cols = max(10, UInt16(terminal.getTerminal().cols))
        let rows = max(3,  UInt16(terminal.getTerminal().rows))
        PTYBridge.shared.updateWindowSize(cols: cols, rows: rows)
    }

    // MARK: - Public helpers

    /// Write a literal line into the terminal (without routing through PTY).
    /// Useful for the boot banner.
    func writeBanner(_ text: String) {
        terminal.feed(text: text)
    }
}

/// Tells its owner when it takes or gives up the keyboard's focus.
final class FocusReportingTerminalView: TerminalView {
    var onFocusChange: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocusChange?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChange?(false) }
        return resigned
    }
}
