// HelpSheet.swift — in-app help: the header "?" button, ⌘? and ⇧⌘K.
//
// Six sections behind a scrollable chip bar (a segmented control cannot fit
// six labels on an iPhone), and one search field that looks across every
// section at once — searching "stop" should find the shortcut, the guide
// entry and the troubleshooting note from wherever you start.
//
// Keep the content true to the code. Shortcuts are the ones MenuCommands.swift
// binds, plus Monaco defaults checked against the key codes compiled into the
// bundled Monaco: there ⌘L selects a line and ⇧⌥↑ copies one, which an earlier
// version of this sheet listed as "Go to line" and "Expand selection".
import SwiftUI
import UIKit

struct HelpSheet: View {

    enum Tab: String, CaseIterable, Identifiable {
        case whatsNew  = "What's New"
        case guide     = "Guide"
        case shortcuts = "Shortcuts"
        case snippets  = "Snippets"
        case faq       = "FAQ"
        case trouble   = "Troubleshooting"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .whatsNew:  return "sparkles"
            case .guide:     return "book"
            case .shortcuts: return "keyboard"
            case .snippets:  return "curlybraces"
            case .faq:       return "questionmark.bubble"
            case .trouble:   return "wrench.and.screwdriver"
            }
        }
    }

    /// The release the What's New notes describe. Bump it together with the
    /// notes: the header's Help button shows a dot until the user has opened
    /// notes for this version, so it reappears only when there is news.
    static let notesVersion = "1.8"

    @Environment(\.dismiss) private var dismiss
    /// Same key HeaderView reads to decide whether to show the dot.
    @AppStorage("help_whats_new_seen_version") private var seenVersion = ""
    @State private var tab: Tab
    @State private var query = ""
    @State private var toast: String?

    init(startTab: Tab = .guide) {
        _tab = State(initialValue: startTab)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if query.isEmpty {
                    chipBar
                    Divider()
                }
                content
            }
            .navigationTitle("Help")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search all of Help")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) { toastView }
            .animation(.easeOut(duration: 0.2), value: toast)
            .onChange(of: tab, initial: true) { _, t in
                if t == .whatsNew { seenVersion = Self.notesVersion }
            }
        }
    }

    // MARK: - Navigation

    private var chipBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Tab.allCases) { t in
                        Button {
                            Haptics.selection()
                            tab = t
                        } label: {
                            Label(t.rawValue, systemImage: t.icon)
                                .font(.system(size: 13, weight: tab == t ? .semibold : .regular))
                                .foregroundStyle(tab == t ? Color.white : Theme.textPrimary)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(Capsule().fill(tab == t ? Theme.accentPrimary : Theme.bgTertiary))
                                .overlay(Capsule().stroke(Theme.borderSubtle,
                                                          lineWidth: tab == t ? 0 : 1))
                        }
                        .buttonStyle(.plain)
                        .id(t)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .onAppear { proxy.scrollTo(tab, anchor: .center) }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !query.isEmpty {
            searchResults
        } else {
            switch tab {
            case .whatsNew:  whatsNewTab
            case .guide:     topicsList(HelpContent.guide)
            case .shortcuts: shortcutsTab
            case .snippets:  snippetsTab
            case .faq:       faqTab
            case .trouble:   troubleTab
            }
        }
    }

    // MARK: - Sections

    private var whatsNewTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("New in \(Self.notesVersion)")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                newItems(HelpContent.whatsNew)
                Text("Also new in \(HelpContent.previousVersion)")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.top, 12)
                newItems(HelpContent.whatsNewPrevious)
            }
            .padding(16)
        }
    }

    private func newItems(_ items: [HelpNewItem]) -> some View {
        ForEach(items) { item in
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: item.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.accentPrimary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    md(item.body)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.bgSecondary))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.borderSubtle, lineWidth: 1))
        }
    }

    private func topicsList(_ topics: [HelpTopic]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(topics) { topicView($0) }
            }
            .padding(16)
        }
    }

    private var shortcutsTab: some View {
        List {
            ForEach(HelpContent.shortcuts) { group in
                Section(group.name) {
                    ForEach(group.items) { shortcutRow($0) }
                }
            }
            Section {
                Text("Keyboard shortcuts need a hardware keyboard; without one, the row of keys above the on-screen keyboard covers the essentials. The editor ones are Monaco's, the code editor inside the app.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var snippetsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("**Insert** puts a snippet at the editor's cursor and switches to Workspace.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                ForEach(HelpContent.snippets) { group in
                    Text(group.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.top, 4)
                    ForEach(group.items) { snippetCard($0) }
                }
            }
            .padding(16)
        }
    }

    private var faqTab: some View {
        List {
            ForEach(HelpContent.faq) { item in
                DisclosureGroup {
                    md(item.body)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                } label: {
                    Text(item.title).font(.system(size: 13, weight: .medium))
                }
            }
        }
    }

    private var troubleTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(HelpContent.troubleshooting) { topicView($0) }
                Divider().padding(.vertical, 4)
                Text("Quick actions")
                    .font(.system(size: 13, weight: .semibold))
                if let log = CrashLogger.shared.fileURL {
                    ShareLink(item: log) {
                        actionLabel("Share log file", icon: "square.and.arrow.up")
                    }
                    .buttonStyle(.plain)
                    Button {
                        UIApplication.shared.open(folderURL(log))
                    } label: {
                        actionLabel("Show log file in Files", icon: "doc.text.magnifyingglass")
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    if let u = URL(string: "https://docs.manim.community/") { UIApplication.shared.open(u) }
                } label: {
                    actionLabel("Manim documentation", icon: "book")
                }
                .buttonStyle(.plain)
                Button {
                    if let u = URL(string: "https://github.com/yu314-coder/python-ios-lib/") { UIApplication.shared.open(u) }
                } label: {
                    actionLabel("python-ios-lib (the bundled Python) on GitHub",
                                icon: "chevron.left.forwardslash.chevron.right")
                }
                .buttonStyle(.plain)
            }
            .padding(16)
        }
    }

    // MARK: - Search across every section

    @ViewBuilder
    private var searchResults: some View {
        let hits = HelpContent.search(query)
        if hits.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            List {
                ForEach(Tab.allCases) { t in
                    let rows = hits.filter { $0.tab == t }
                    if !rows.isEmpty {
                        Section {
                            ForEach(rows) { hit in
                                Button {
                                    query = ""
                                    tab = t
                                } label: {
                                    hitRow(hit)
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            Label(t.rawValue, systemImage: t.icon)
                        }
                    }
                }
            }
        }
    }

    private func hitRow(_ hit: HelpHit) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(hit.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            if hit.mono {
                Text(hit.detail)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.accentPrimary)
            } else {
                md(hit.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    // MARK: - Rows

    private func topicView(_ t: HelpTopic) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t.title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            md(t.body)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func shortcutRow(_ s: HelpShortcut) -> some View {
        HStack {
            Text(s.keys)
                .font(.system(size: 13, design: .monospaced))
                .frame(width: 110, alignment: .leading)
                .foregroundStyle(Theme.accentPrimary)
            Text(s.action).foregroundStyle(Theme.textPrimary)
        }
    }

    private func snippetCard(_ s: HelpSnippet) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(s.name).font(.system(size: 12, weight: .semibold))
                Spacer()
                Button { copy(s) } label: {
                    Label("Copy", systemImage: "doc.on.doc").font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(Theme.accentPrimary)
                Button { insert(s) } label: {
                    Label("Insert", systemImage: "text.insert")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(Theme.accentPrimary)
            }
            Text(s.code)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bgSecondary))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.borderSubtle, lineWidth: 1))
                .textSelection(.enabled)
        }
    }

    private func actionLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(Theme.accentPrimary)
                .frame(width: 24)
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textDim)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bgSecondary))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.borderSubtle, lineWidth: 1))
    }

    @ViewBuilder
    private var toastView: some View {
        if let t = toast {
            Text(t)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.thinMaterial, in: Capsule())
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - Actions

    private func copy(_ s: HelpSnippet) {
        UIPasteboard.general.string = s.code
        Haptics.selection()
        toast = "Copied: \(s.name)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toast == "Copied: \(s.name)" { toast = nil }
        }
    }

    /// The Workspace inserts it at the cursor, and comes forward.
    private func insert(_ s: HelpSnippet) {
        NotificationCenter.default.post(name: .editorInsertCode, object: nil,
                                        userInfo: ["code": s.code + "\n\n"])
        Haptics.impact(.light)
        dismiss()
    }

    /// `shareddocuments://` opens the Files app at a directory.
    private func folderURL(_ fileURL: URL) -> URL {
        URL(string: "shareddocuments://\(fileURL.deletingLastPathComponent().path)") ?? fileURL
    }

    /// Inline Markdown — `code`, **bold**, *italic* — with line breaks kept.
    private func md(_ s: String) -> Text {
        if let a = try? AttributedString(
            markdown: s,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(a)
        }
        return Text(s)
    }
}

// MARK: - Content

struct HelpTopic: Identifiable {
    let title: String
    let body: String
    var id: String { title }
}

struct HelpNewItem: Identifiable {
    let icon: String
    let title: String
    let body: String
    var id: String { title }
}

struct HelpShortcut: Identifiable {
    let keys: String
    let action: String
    var id: String { keys + action }
}

struct HelpShortcutGroup: Identifiable {
    let name: String
    let items: [HelpShortcut]
    var id: String { name }
}

struct HelpSnippet: Identifiable {
    let name: String
    let code: String
    var id: String { name }
}

struct HelpSnippetGroup: Identifiable {
    let name: String
    let items: [HelpSnippet]
    var id: String { name }
}

struct HelpHit: Identifiable {
    let id = UUID()
    let tab: HelpSheet.Tab
    let title: String
    let detail: String
    let mono: Bool
}

enum HelpContent {

    /// What's new in `HelpSheet.notesVersion`.
    static let whatsNew: [HelpNewItem] = [
        HelpNewItem(icon: "textformat", title: "Text as on a desktop",
                    body: "`Text` and `MarkupText` come out at manim's own size, with bold, italics and markup. Scenes made before 1.8 show their text about a third larger, so a tight layout may need a smaller `font_size`."),
        HelpNewItem(icon: "character.book.closed", title: "More fonts and languages",
                    body: "Use the fonts of iOS by name, as in `Text(\"Hi\", font=\"Avenir Next\")`. Arabic, Hebrew, Hindi, Tamil and Thai are written as they should be."),
        HelpNewItem(icon: "film.stack", title: "Renders you can count on",
                    body: "MOV export works again, and so do scenes without animations and `plt.show()` charts. Final renders stay in History until you delete them."),
        HelpNewItem(icon: "bolt", title: "4K on the GPU",
                    body: "With the GPU button on, frames of 4K and larger are drawn on the GPU."),
        HelpNewItem(icon: "exclamationmark.bubble", title: "Clearer errors",
                    body: "An error names the line of your script and marks it in the editor."),
        HelpNewItem(icon: "square.and.arrow.down", title: "Python files from other apps",
                    body: "Share a `.py` file in another app and choose ManimStudio. It opens in the editor, and a copy stays in Workspace."),
        HelpNewItem(icon: "arrow.uturn.backward", title: "Back where you were",
                    body: "Come back from another app and the video plays on from where it was, with the editor at the same line, also when iOS closed ManimStudio in the background."),
    ]

    /// The release before, shown under the new notes for anyone who
    /// skipped it.
    static let previousVersion = "1.7"
    static let whatsNewPrevious: [HelpNewItem] = [
        HelpNewItem(icon: "chevron.left.forwardslash.chevron.right", title: "Optimized editor",
             body: "On iPhone, coming back to the Editor is instant and picks up where you left off — undo history, cursor and scroll position — instead of loading the editor again each time."),
        HelpNewItem(icon: "textformat.size", title: "Editor font size",
             body: "The size menu above the editor now changes the size of your code, and keeps it the next time you open the app."),
        HelpNewItem(icon: "function", title: "Equations drawn like on a desktop",
             body: "MathTex and Tex formulas are now real vector shapes: Write draws them stroke by stroke, Transform morphs one formula into another, and set_color_by_tex and TransformMatchingTex find each part. A formula you've rendered before comes back at once."),
        HelpNewItem(icon: "bolt", title: "Faster renders",
             body: "Renders are faster, most of all at 4K and 8K: a pause (wait) is no longer encoded frame by frame, frames are prepared on several cores, large images only cost the area they cover, and with GPU acceleration on, frames of 4K and larger are drawn with Metal."),
        HelpNewItem(icon: "sparkles.rectangle.stack", title: "A new Gallery",
             body: "Six fresh scenes to start from: the Pythagorean rearrangement proof, Fourier epicycles drawing a square wave, a rotating 3D surface, a breadth-first search spreading across a grid, a unit-circle sine trace and an animated title. Each card's preview is a real render of the code it loads."),
    ]

    static let guide: [HelpTopic] = [
        HelpTopic(title: "Getting started",
             body: "Write Python in **Workspace**: one or more `class MyScene(Scene):` classes with a `construct(self)` method. Tap **Render** or **Preview**; the video appears in the preview pane and progress streams into the terminal. If something is wrong, a bar above the code says what; tap it to go to the line. The **Gallery** has six ready-made scenes to start from."),
        HelpTopic(title: "Render vs Preview",
             body: "Render uses the Final settings (default 1080p at 30 fps). Preview uses its own Quick Preview quality (default 480p at 15 fps) so you can iterate fast — raise it in the right sidebar when you need a closer look. Preview always makes an mp4, and only the latest five previews are kept. Final renders stay until you delete them."),
        HelpTopic(title: "Scene picker",
             body: "When the file has more than one Scene class, the menu next to Render picks one. **All scenes** renders every Scene subclass in source order."),
        HelpTopic(title: "Quality and size",
             body: "Final quality runs from 480p to 14K, plus **Custom** width × height with 9:16, 1:1, 4:5 and 16:9 shortcuts. Sizes are rounded to even numbers, which video encoding requires. How large a video can get depends on the device: the note under **Encoder** in Controls says what yours will use, or that it can't. Everything above 4K is heavy on memory — keep an eye on the RAM meter."),
        HelpTopic(title: "Encoding",
             body: "**Controls → Encoding → Encoder**: Auto uses the hardware — H.264, or HEVC for sizes H.264 can't take — and falls back to software MPEG-4, which can't encode frames wider or taller than 8190 pixels. **Queue depth** is how many finished frames may wait for the encoder; Auto sizes it to the memory budget, and deeper queues use more memory."),
        HelpTopic(title: "Stopping a render",
             body: "Tap **Stop** (⌘.). It shows *Stopping…* right away and the render ends within moments, even during slow setup before the first frame. A single long step — one very large drawing or matrix operation — has to finish first."),
        HelpTopic(title: "GPU button (lightning)",
             body: "Draws frames of 4K and larger with Metal, which saves up to half the drawing time in scenes with many or large shapes. Smaller frames are drawn just as quickly by the CPU, and so are all frames while the app is in the background, where iOS doesn't allow the GPU. Much of a render is manim's own Python math, so a lower frame rate or resolution saves more time. The video encoder is chosen separately, in **Controls → Encoding**."),
        HelpTopic(title: "Output formats",
             body: "Final Render can make **mp4** (video), **mov** (transparent background in HEVC with alpha, for putting over other footage or slides), **gif** (looping animation) or **html** (a self-contained player page). A scene without any animation gives a picture (PNG)."),
        HelpTopic(title: "Presenting",
             body: "**Present** (⌥⌘P) plays a render full-screen on a loop. The stack button lists every earlier video, each labelled with its resolution, codec, frame rate, length and data rate. To show it on a TV or projector, use AirPlay or HDMI screen mirroring."),
        HelpTopic(title: "Sketching with Apple Pencil",
             body: "On iPad, the scribble button in the header opens a canvas. Draw circles, rectangles, polygons, lines or curves, and they come back as editable Manim code at the cursor."),
        HelpTopic(title: "Command palette",
             body: "**⇧⌘P** opens a searchable list of every command — the quickest way around with a keyboard."),
        HelpTopic(title: "LaTeX (Tex / MathTex)",
             body: "Manim's `Tex` and `MathTex` are typeset by a LaTeX built into the app, without a connection. It loads by itself when your code uses it, which takes a few seconds the first time; on iPad, the **LaTeX** badge in the header shows how it's doing. A formula you've rendered before comes back at once. Whole documents compile with `pdflatex` in the terminal."),
        HelpTopic(title: "The terminal",
             body: "The terminal in Workspace is a shell with over 100 commands — type `help`. Commands can be joined: `|` hands the output to the next one, `>` and `>>` write it to a file, and `;`, `&&` and `||` run one after the other. `js` runs JavaScript; `pdflatex` and `tex` compile LaTeX and plain TeX, and the PDF opens in a preview. To download a file use `wget <url>` or `curl -L -o <file> <url>`; plain `curl <url>` shows the start of the response."),
        HelpTopic(title: "Typing on the on-screen keyboard",
             body: "A row of extra keys sits above the keyboard. In the terminal: **esc**, **ctrl** (tap it, then a letter), tab to complete, ^C to interrupt, ^D, ^L to clear the screen, ^U to clear the line, arrows for history, and the shell's symbols. In the editor: indent and outdent, the brackets, colon and other symbols Python needs (brackets close themselves), undo, redo, completion, comment and arrows. Swipe the symbols sideways for more keys; on an iPhone they have a row of their own, with the other keys fixed below. The editor's **ctrl** key works the same way: tap it, then A to select all, C to copy, X to cut, V to paste, Z to undo, Y to redo, F to find or / to comment a line. In the editor, Return always starts a new line; to take a suggestion, tap it in the list or tap the indent key. To paste code from another app, tap the **Paste** key (the clipboard, next to the indent keys in the editor and after tab in the terminal); iOS may ask to allow pasting, and Settings → Apps → ManimStudio → Paste from Other Apps → Allow stops it asking. The editor's row also has copy, cut and select all."),
        HelpTopic(title: "Rendering in the background",
             body: "On iOS and iPadOS 26 a render keeps going after you switch apps: a Live Activity shows the scene, the animation it's on and its progress (\"typesetting a formula…\" while a formula compiles). It runs slower in the background. On some iOS 26 versions, locking the screen pauses it until you unlock.\n\niOS can end the background time: when you tap **Cancel** in the Live Activity, or when the device needs its resources back. The render then pauses rather than stops, and carries on when you return to ManimStudio; tap **Stop** there to end it. Coming back also switches background rendering back on, so you can leave again.\n\niOS closes background apps outright when it needs memory. A render caught by that is lost, and the terminal says so when you reopen ManimStudio; for very heavy renders, keep the app open or lower the quality.\n\niOS may not let an app in the background use the hardware video encoder. The render then carries on with the software encoder, and the pieces are joined into one video at the end, with the hardware encoder if you're back by then. Above 8190 pixels the software encoder can't write the final video, so the Live Activity asks you to open ManimStudio to finish it.\n\nA notification tells you when a render has finished, needs the app, or was paused. Before iOS 26 the app gets about 30 seconds after you leave; the render then pauses until you return, so keep ManimStudio open for long renders."),
        HelpTopic(title: "Saving a render",
             body: "When a Final render finishes, a sheet offers **Save to Files…** (any format and any size, to any folder, iCloud Drive included), **Save to Photos** (videos and images) and **Share…**. Photos can turn down a video this device can't play back, such as a very large one; Files always takes it. The original stays in History whichever you pick."),
        HelpTopic(title: "Where outputs land",
             body: "The History tab lists every render and preview. In the Files app they are under **On My iPad** (or On My iPhone) **→ ManimStudio → ToolOutputs**, each in a folder of its own."),
        HelpTopic(title: "Workspace, Assets, History",
             body: "Workspace is the folder the shell starts in. Assets is for files you import. A scene finds them by name: `ImageMobject(\"photo.png\")`, `SVGMobject(\"logo.svg\")`, `self.add_sound(\"music.mp3\")`, or `\"folder/photo.png\"` for one in a folder. Hold a file there to insert its code into the editor; the picture button above the editor does the same with a photo from your library. History lists every render with a thumbnail, share and delete."),
        HelpTopic(title: "Packages tab",
             body: "Lists every bundled Python package — name, version, category, short description. Fully offline; filter by category or search."),
        HelpTopic(title: "Appearance",
             body: "The app uses a fixed dark theme. Pick an accent colour in **Settings → Accent colour** or the palette button in the header; it retints buttons, highlights and the signature gradient across the app."),
    ]

    static let shortcuts: [HelpShortcutGroup] = [
        HelpShortcutGroup(name: "File", items: [
            HelpShortcut(keys: "⌘ N", action: "New file"),
            HelpShortcut(keys: "⌘ O", action: "Open file…"),
            HelpShortcut(keys: "⌘ S", action: "Save…"),
        ]),
        HelpShortcutGroup(name: "Render", items: [
            HelpShortcut(keys: "⌘ R", action: "Render (Final quality)"),
            HelpShortcut(keys: "⇧ ⌘ R", action: "Preview (Quick Preview quality)"),
            HelpShortcut(keys: "⌘ .", action: "Stop"),
            HelpShortcut(keys: "⌥ ⌘ P", action: "Present"),
            HelpShortcut(keys: "⌥ ⌘ G", action: "Toggle GPU acceleration"),
        ]),
        HelpShortcutGroup(name: "View", items: [
            HelpShortcut(keys: "⇧ ⌘ P", action: "Command palette"),
            HelpShortcut(keys: "⌘ 1", action: "Gallery"),
            HelpShortcut(keys: "⌘ 2", action: "Workspace"),
            HelpShortcut(keys: "⌘ 3", action: "Assets"),
            HelpShortcut(keys: "⌘ 4", action: "Packages"),
            HelpShortcut(keys: "⌘ 5", action: "History"),
            HelpShortcut(keys: "⌘ 6", action: "System"),
            HelpShortcut(keys: "⌘ \\", action: "Toggle right sidebar"),
        ]),
        HelpShortcutGroup(name: "Editor", items: [
            HelpShortcut(keys: "⌘ F", action: "Find"),
            HelpShortcut(keys: "⌥ ⌘ F", action: "Find and replace"),
            HelpShortcut(keys: "⌘ G", action: "Find next"),
            HelpShortcut(keys: "⇧ ⌘ G", action: "Find previous"),
            HelpShortcut(keys: "⌘ /", action: "Toggle line comment"),
            HelpShortcut(keys: "⌘ ]", action: "Indent"),
            HelpShortcut(keys: "⌘ [", action: "Outdent"),
            HelpShortcut(keys: "⌥ ↑", action: "Move line up"),
            HelpShortcut(keys: "⌥ ↓", action: "Move line down"),
            HelpShortcut(keys: "⇧ ⌥ ↑", action: "Copy line up"),
            HelpShortcut(keys: "⇧ ⌥ ↓", action: "Copy line down"),
            HelpShortcut(keys: "⇧ ⌘ D", action: "Duplicate selection"),
            HelpShortcut(keys: "⌥ ⌘ I", action: "Format document"),
            HelpShortcut(keys: "⌘ I", action: "Show completions"),
        ]),
        HelpShortcutGroup(name: "Selection", items: [
            HelpShortcut(keys: "⌘ A", action: "Select all"),
            HelpShortcut(keys: "⌘ L", action: "Select line"),
            HelpShortcut(keys: "⌘ D", action: "Add next match to selection"),
        ]),
        HelpShortcutGroup(name: "Help", items: [
            HelpShortcut(keys: "⌘ ?", action: "Open Help"),
            HelpShortcut(keys: "⇧ ⌘ K", action: "Keyboard shortcuts"),
        ]),
        HelpShortcutGroup(name: "Terminal", items: [
            HelpShortcut(keys: "help", action: "List every command"),
            HelpShortcut(keys: "ls / cd", action: "Browse files"),
            HelpShortcut(keys: "clear", action: "Clear the terminal"),
            HelpShortcut(keys: "top / htop", action: "CPU and memory snapshot"),
            HelpShortcut(keys: "wget <url>", action: "Download a file"),
            HelpShortcut(keys: "⌃ C", action: "Interrupt the running command"),
        ]),
    ]

    static let snippets: [HelpSnippetGroup] = [
        HelpSnippetGroup(name: "Manim", items: [
            HelpSnippet(name: "Hello scene", code: """
                from manim import *

                class Hello(Scene):
                    def construct(self):
                        t = Text("Hello, ManimStudio!")
                        self.play(Write(t))
                        self.wait(1)
                """),
            HelpSnippet(name: "Bold, italic and colored words", code: """
                from manim import *

                class Words(Scene):
                    def construct(self):
                        title = Text("bold, italic and yellow", t2w={"bold": BOLD},
                                     t2s={"italic": ITALIC}, t2c={"yellow": YELLOW})
                        note = MarkupText("H<sub>2</sub>O, x<sup>2</sup> and <u>more</u>", font_size=36)
                        self.play(Write(title))
                        self.play(FadeIn(note.next_to(title, DOWN)))
                        self.wait(1)
                """),
            HelpSnippet(name: "Fade between two formulas", code: """
                from manim import *

                class FadeMath(Scene):
                    def construct(self):
                        a = MathTex(r"e^{i\\pi} + 1 = 0")
                        b = MathTex(r"\\int_0^1 x^2\\,dx = \\tfrac{1}{3}")
                        self.play(Write(a))
                        self.wait(0.5)
                        self.play(ReplacementTransform(a, b))
                        self.wait(1)
                """),
            HelpSnippet(name: "Move and recolor", code: """
                from manim import *

                class Move(Scene):
                    def construct(self):
                        dot = Dot(LEFT * 3, color=YELLOW)
                        self.add(dot)
                        self.play(dot.animate.shift(RIGHT * 6).set_color(BLUE), run_time=2)
                """),
            HelpSnippet(name: "Plot a function", code: """
                from manim import *

                class PlotSine(Scene):
                    def construct(self):
                        axes = Axes(x_range=[-PI, PI, PI / 2], y_range=[-1.5, 1.5, 0.5])
                        graph = axes.plot(lambda x: np.sin(x), color=BLUE)
                        self.play(Create(axes))
                        self.play(Create(graph), run_time=2)
                        self.wait(1)
                """),
            HelpSnippet(name: "Animate a changing value", code: """
                from manim import *

                class Tracker(Scene):
                    def construct(self):
                        t = ValueTracker(0)
                        dot = always_redraw(lambda: Dot(RIGHT * t.get_value(), color=YELLOW))
                        label = always_redraw(lambda: DecimalNumber(t.get_value()).next_to(dot, UP))
                        self.add(dot, label)
                        self.play(t.animate.set_value(3), run_time=2)
                        self.wait(1)
                """),
        ]),
        HelpSnippetGroup(name: "Python", items: [
            HelpSnippet(name: "NumPy and matplotlib", code: """
                import numpy as np, matplotlib.pyplot as plt
                x = np.linspace(0, 2 * np.pi, 200)
                plt.plot(x, np.sin(x))
                plt.show()  # opens in the preview, and stays in History
                """),
            HelpSnippet(name: "HTTPS request", code: """
                import requests
                r = requests.get("https://example.com", timeout=15)
                print(r.status_code, len(r.content), "bytes")
                """),
        ]),
    ]

    static let faq: [HelpTopic] = [
        HelpTopic(title: "Why does Preview look lower-res than Render?",
             body: "Preview has its own Quick Preview quality (default 480p at 15 fps), separate from Final Render, so you can iterate fast and still render at full quality. Raise Quick Preview in the right sidebar, or press ⌘R for a Final render."),
        HelpTopic(title: "Where can I find my renders?",
             body: "Files → **On My iPad** (or On My iPhone) → **ManimStudio** → `ToolOutputs`, or the History tab."),
        HelpTopic(title: "The app freezes on launch.",
             body: "Close it once and reopen. The first launch after an update warms up Python and imports manim, NumPy, SciPy and matplotlib (about 10 s); later launches are much faster."),
        HelpTopic(title: "`pip install …` doesn't work.",
             body: "Right — pip can't install. iOS apps have no writable site-packages, and most wheels need a compiler iOS doesn't allow. `pip list` and `pip show` work offline on what's bundled, `pip install` says which packages are already built in, and the Packages tab lists everything."),
        HelpTopic(title: "Which fonts can `Text` use?",
             body: "Without `font=` it is Computer Modern, the font of LaTeX. Others go by name: the app's own, such as `Noto Sans` or `DejaVu Sans Mono`, and those of iOS, such as `Avenir Next` or `Georgia`. `print(Text.font_list())` lists them all.\n`Text('Bold', weight=BOLD)`, `Text('Italic', slant=ITALIC)`"),
        HelpTopic(title: "Can I use my own fonts?",
             body: "Yes. Import the `.ttf` or `.otf` in Assets, register it, then use its *family name* — `font=` takes a name, not a file:\n`with register_font('MyFont.ttf'):`\n`    title = Text('Hello', font='My Font')`"),
        HelpTopic(title: "Why is there no 16K option?",
             body: "16K couldn't complete a render on device, so it was removed; 14K is the top preset. If you had 16K selected, it is now 14K."),
        HelpTopic(title: "Can ManimStudio run AI models?",
             body: "No. ManimStudio makes animations and has no engine for running AI models. The terminal's old `ai` command came from another app and has been removed."),
        HelpTopic(title: "Why does `top` show only this app?",
             body: "iOS sandboxing hides other processes. `top` shows this app's memory and CPU time plus the device-wide numbers iOS exposes (RAM, CPU count, uptime)."),
        HelpTopic(title: "What's in the log file?",
             body: "Python tracebacks, render output and crash backtraces. Share it from **Settings → Diagnostics → Share log file**, or from Troubleshooting here, when reporting a problem."),
    ]

    static let troubleshooting: [HelpTopic] = [
        HelpTopic(title: "Render hangs at \"loading manim…\"",
             body: "The first render of a session imports manim and friends, which can take 10–30 s. Later renders take seconds. If it's still stuck after a minute, force-quit and reopen."),
        HelpTopic(title: "Render produces no video",
             body: "Look for a Python traceback in the terminal; the failing lines are also marked red in the editor. Common causes: a Scene that raises in `construct()`, a missing font file, low storage, or a size the chosen encoder can't take — the note under **Controls → Encoding → Encoder** says which encoder this device can use at your size."),
        HelpTopic(title: "The app closed during a render",
             body: "Usually memory. Lower the Final quality or frame rate, keep **Queue depth** on Auto, and watch the RAM meter. If it keeps happening, share the log file."),
        HelpTopic(title: "Stop takes a moment",
             body: "Stop waits for the step that's running to finish — usually a fraction of a second, longer for one very large frame. Everything after that stops at once."),
        HelpTopic(title: "Editor completion is empty",
             body: "manim, Python builtins and the bundled libraries (NumPy, SciPy, SymPy, matplotlib…) complete from an index that loads with the editor — no setup needed. If it looks incomplete, fully quit and reopen the app."),
        HelpTopic(title: "\"symbol not found in flat namespace\" on import",
             body: "A compiled extension needs a symbol the app doesn't bundle. Share the log file — these are usually small fixes."),
        HelpTopic(title: "Files doesn't show my renders",
             body: "Open Files → **On My iPad** (or On My iPhone) → **ManimStudio** → `ToolOutputs`. Files can take a few seconds to catch up after a render; pull down to refresh."),
    ]

    /// Every entry whose text contains `query`, across all sections.
    static func search(_ query: String) -> [HelpHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        func matches(_ parts: String...) -> Bool {
            parts.contains { $0.lowercased().contains(needle) }
        }
        var hits: [HelpHit] = []
        for n in whatsNew + whatsNewPrevious where matches(n.title, n.body) {
            hits.append(HelpHit(tab: .whatsNew, title: n.title, detail: n.body, mono: false))
        }
        for t in guide where matches(t.title, t.body) {
            hits.append(HelpHit(tab: .guide, title: t.title, detail: t.body, mono: false))
        }
        for g in shortcuts {
            for s in g.items where matches(g.name, s.keys, s.action) {
                hits.append(HelpHit(tab: .shortcuts, title: s.action, detail: s.keys, mono: true))
            }
        }
        for g in snippets {
            for s in g.items where matches(g.name, s.name, s.code) {
                hits.append(HelpHit(tab: .snippets, title: s.name, detail: g.name, mono: false))
            }
        }
        for t in faq where matches(t.title, t.body) {
            hits.append(HelpHit(tab: .faq, title: t.title, detail: t.body, mono: false))
        }
        for t in troubleshooting where matches(t.title, t.body) {
            hits.append(HelpHit(tab: .trouble, title: t.title, detail: t.body, mono: false))
        }
        return hits
    }
}
