// WorkspaceView.swift — workspace tab: editor (left), preview (right),
// terminal (bottom), controls sidebar (right floating).
import SwiftUI

struct WorkspaceView: View {
    @ObservedObject private var theme = ThemeManager.shared   // accent → live retint
    @Binding var sourceCode: String
    @Binding var isRendering: Bool
    @Binding var renderedVideoURL: URL?
    // Persisted via @AppStorage so the iPad layout you set (terminal split,
    // sidebar open/closed) sticks across launches. (@AppStorage has no
    // CGFloat overload, so the splits are stored as Double and bridged.)
    @AppStorage("manim_ws_sidebar_open") private var sidebarOpen = true
    @AppStorage("manim_ws_hsplit") private var hSplit: Double = 0.5   // editor↔preview
    @AppStorage("manim_ws_vsplit") private var vSplit: Double = 0.7   // top↔terminal
    /// The Controls sidebar where it floats over the preview (see
    /// regularBody): put away to begin with, not kept between launches.
    @State private var floatingSidebarOpen = false
    @State private var compactPane: CompactPane = .editor   // open on the code editor
    /// What went wrong in the last render, until the next one.
    @State private var renderError: RenderError?
    @State private var compactSheet: CompactSheet? = nil
    /// Top edge (global y) of the code editor's key bar while it floats
    /// over the on-screen keyboard, 0 when hidden; and where the workspace
    /// itself ends. Their overlap is how far the panes stop short, so
    /// nothing hides under the bar on any device.
    @State private var keyBarTop: CGFloat = 0
    @State private var workspaceBottom: CGFloat = 0
    private var keyBarHeight: CGFloat {
        keyBarTop > 0 ? max(0, workspaceBottom - keyBarTop) : 0
    }

    /// On iPhone the three-pane horizontal layout is cramped to the
    /// point of unusable. Switch to a tab-style picker so each pane
    /// gets the full width. Sidebar / controls move into a sheet.
    @Environment(\.horizontalSizeClass) private var hSizeClass

    enum CompactPane: String, CaseIterable, Identifiable {
        case editor, preview, terminal
        var id: String { rawValue }
        var label: String {
            switch self {
            case .editor:   return "Editor"
            case .preview:  return "Preview"
            case .terminal: return "Render Log"
            }
        }
        var icon: String {
            switch self {
            case .editor:   return "chevron.left.forwardslash.chevron.right"
            case .preview:  return "play.rectangle"
            case .terminal: return "doc.text.magnifyingglass"
            }
        }
    }
    enum CompactSheet: String, Identifiable {
        case controls
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if hSizeClass == .compact {
                compactBody
            } else {
                regularBody
            }
        }
        // Where the workspace really ends, measured inside the modifier
        // below: outside it SwiftUI reports the keyboard-avoiding edge
        // even while the content reaches past it (seen on the iPhone Duo
        // opened like a laptop with the keyboard already up).
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: {
            workspaceBottom = $0
        }
        // While the key bar is up the workspace reaches past the top of the
        // keyboard's frame, down to the bar itself: the frame can start well
        // above the keys (the iPhone Duo leaves a band there), and the bar
        // sits on the keys.
        .ignoresSafeArea(keyBarTop > 0 ? .keyboard : [], edges: .bottom)
        .onReceive(NotificationCenter.default.publisher(for: .editorKeyBarHeight)) { note in
            keyBarTop = note.userInfo?["top"] as? CGFloat ?? 0
        }
        // Here and not in the editor's pane, which the phone layout takes
        // down while it shows another one.
        .onReceive(NotificationCenter.default.publisher(for: .editorInsertCode)) { note in
            guard let code = note.userInfo?["code"] as? String else { return }
            // To where it can be seen: Assets, Help and Sketch are open over
            // or beside other tabs.
            NotificationCenter.default.post(name: .menuViewTab, object: nil,
                                            userInfo: ["tab": AppTab.workspace.rawValue])
            compactPane = .editor
            MonacoEditorView.shared().insertCode(code)
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorSetMarkers)) { note in
            if let markers = note.userInfo?["markers"] as? [MonacoEditorView.EditorMarker] {
                MonacoEditorView.shared().setMarkers(markers)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorClearMarkers)) { _ in
            clearError()
        }
        // The error was in the code that was there before.
        .onReceive(NotificationCenter.default.publisher(for: .editorShowsFile)) { _ in
            clearError()
        }
        .onReceive(NotificationCenter.default.publisher(for: .renderEnded)) { note in
            renderError = note.userInfo?["error"] as? RenderError
            // On a phone, to what there is to see: the result, or the error in
            // the editor. Not while someone is typing.
            if renderError != nil {
                if compactPane == .preview { compactPane = .editor }
            } else if note.userInfo?["hasOutput"] as? Bool == true, keyBarTop == 0,
                      PTYBridge.shared.terminalView?.isFirstResponder != true {
                compactPane = .preview
            }
        }
    }

    private func clearError() {
        MonacoEditorView.shared().setMarkers([])
        renderError = nil
    }

    // MARK: regular (iPad)

    private var regularBody: some View {
        GeometryReader { geo in
            // Typing in the editor: the key bar covers the bottom of what
            // the keyboard leaves, so everything stops above it, and the
            // editor takes most of that short space (the terminal keeps a
            // few lines; SwiftTerm can't be resized to nothing).
            let avail = geo.size.height - keyBarHeight
            // Under 1000 pt (the iPhone Duo opened flat, an iPad in a narrow
            // window) the Controls sidebar floats over the preview instead
            // of squeezing the editor and the preview into what's left.
            let floatSidebar = geo.size.width < 1000
            let sidebar = floatSidebar ? $floatingSidebarOpen : $sidebarOpen
            let sidebarOpen = sidebar.wrappedValue
            let panesWidth = geo.size.width - (sidebarOpen && !floatSidebar ? 280 : 0)
            let narrowest = min(220, panesWidth / 3)
            let editorWidth = min(max(panesWidth * CGFloat(hSplit), narrowest), panesWidth - narrowest)
            let topHeight = keyBarHeight > 0
                ? max(120, avail - 4 - 96)
                : max(180, geo.size.height * CGFloat(vSplit))
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        EditorPane(source: $sourceCode, renderError: $renderError)
                            .frame(width: editorWidth)
                        SplitHandle(moves: .horizontal, split: $hSplit, usual: 0.5,
                                    range: 0.2...0.8, length: panesWidth)
                            .zIndex(1)
                        PreviewPane(videoURL: $renderedVideoURL)
                    }
                    .frame(height: topHeight)

                    SplitHandle(moves: .vertical, split: $vSplit, usual: 0.7,
                                range: 0.25...0.85, length: geo.size.height)
                        .zIndex(1)

                    TerminalPane(showsMemory: !sidebarOpen)
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, keyBarHeight)

                if sidebarOpen && !floatSidebar {
                    ControlsSidebar(isOpen: sidebar)
                        .frame(width: 280)
                        .transition(.move(edge: .trailing))
                }
            }
            .filling(geo)
            .overlay(alignment: .trailing) {
                if sidebarOpen && floatSidebar {
                    ControlsSidebar(isOpen: sidebar)
                        .frame(width: 280)
                        .shadow(color: .black.opacity(0.45), radius: 16, x: -4)
                        .transition(.move(edge: .trailing))
                } else if !sidebarOpen {
                    Button {
                        withAnimation { sidebar.wrappedValue = true }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Theme.signatureGradient))
                            .shadow(color: Theme.glowPrimary, radius: 8)
                    }
                    .buttonStyle(.plain)
                    .help("Render controls")
                    .accessibilityLabel("Render controls")
                    .padding(.trailing, 12)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .menuViewToggleSidebar))
                { _ in withAnimation { sidebar.wrappedValue.toggle() } }
        }
        .background(Theme.bgPrimary)
    }

    // MARK: compact (iPhone)

    private var compactBody: some View {
        VStack(spacing: 0) {
            // Pane selector — segmented picker. Three panes get the
            // full screen one at a time; the user swipes the picker
            // or taps to switch.
            HStack(spacing: 6) {
                ForEach(CompactPane.allCases) { pane in
                    Button {
                        guard compactPane != pane else { return }
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.15)) { compactPane = pane }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: pane.icon).font(.system(size: 11))
                            Text(pane.label).font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(compactPane == pane ? .white : Theme.textSecondary)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(compactPane == pane
                                      ? AnyShapeStyle(Theme.signatureGradient)
                                      : AnyShapeStyle(Theme.bgTertiary))
                        )
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                // Render-controls drawer button.
                Button {
                    compactSheet = .controls
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(Theme.signatureGradient))
                }
                .buttonStyle(.plain)
                .help("Render controls")
                .accessibilityLabel("Render controls")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.bgSecondary)
            .overlay(Rectangle().fill(Theme.borderSubtle).frame(height: 1), alignment: .bottom)

            // Selected pane fills the rest of the screen.
            ZStack {
                switch compactPane {
                case .editor:
                    EditorPane(source: $sourceCode, renderError: $renderError) { compactPane = .terminal }
                case .preview:  PreviewPane(videoURL: $renderedVideoURL)
                case .terminal: TerminalPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, keyBarHeight)
        }
        .background(Theme.bgPrimary)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { PTYBridge.shared.expectWidth($0) }
        // The terminal opened a file in the editor (cmd edit).
        .onReceive(NotificationCenter.default.publisher(for: .editorShowsFile)) { _ in
            compactPane = .editor
        }
        .sheet(item: $compactSheet) { _ in
            // Sidebar repurposed as a sheet on compact. The sidebar's
            // `isOpen` controls the visibility on iPad — on iPhone we
            // bind a dummy that closes the sheet instead.
            ControlsSidebar(isOpen: Binding(
                get: { compactSheet != nil },
                set: { if !$0 { compactSheet = nil } }
            ))
            .presentationDetents([.medium, .large])
        }
        .onReceive(NotificationCenter.default.publisher(for: .menuViewToggleSidebar))
            { _ in compactSheet = (compactSheet == nil) ? .controls : nil }
    }
}

/// An error a render ended in, for the bar over the code.
struct RenderError {
    let message: String
    /// Where in the script it is, if it is in the script.
    let line: Int?
}

/// The bar between two panes. Dragging it gives one of them more room, two
/// taps bring back the usual split.
private struct SplitHandle: View {
    /// The way it moves.
    let moves: Axis
    @Binding var split: Double
    let usual: Double
    let range: ClosedRange<Double>
    /// Of both panes together.
    let length: CGFloat
    @State private var dragStart: Double?

    private var sideways: Bool { moves == .horizontal }

    var body: some View {
        Rectangle()
            .fill(Theme.borderSubtle)
            .overlay(Capsule().fill(Theme.accentPrimary.opacity(dragStart == nil ? 0.3 : 0.9))
                .frame(width: sideways ? 2 : 32, height: sideways ? 32 : 2))
            .frame(width: sideways ? 4 : nil, height: sideways ? nil : 4)
            // Easier to get hold of than it looks. On the side away from the
            // editor, whose scroll bar is right next to it.
            .padding(sideways ? .trailing : .bottom, 10)
            .contentShape(Rectangle())
            .gesture(
                // Not in its own coordinates, which move along with it.
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = dragStart ?? split
                        dragStart = start
                        let moved = sideways ? drag.translation.width : drag.translation.height
                        split = min(max(start + Double(moved / max(length, 1)), range.lowerBound), range.upperBound)
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .onTapGesture(count: 2) { withAnimation { split = usual } }
            .hoverEffect(.highlight)
            .padding(sideways ? .trailing : .bottom, -10)
            .accessibilityElement()
            .accessibilityLabel(sideways ? "Editor and preview" : "Workspace and terminal")
            .accessibilityValue("\(Int(split * 100)) percent")
            .accessibilityAdjustableAction { direction in
                split = min(max(split + (direction == .increment ? 0.05 : -0.05), range.lowerBound), range.upperBound)
            }
    }
}
