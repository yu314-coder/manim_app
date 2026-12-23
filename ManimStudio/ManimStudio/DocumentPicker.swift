// DocumentPicker.swift — the system's file browser, for bringing files in and
// for saving one.
//
// Not SwiftUI's .fileImporter: attached inside a ScrollView or a sheet it now
// and then doesn't come up. And not .fileExporter for a render: its
// FileDocument reads the whole file into memory, and a multi-GB one got the
// app killed at the moment of saving. This one copies the file itself.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct DocumentPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    private let make: () -> UIDocumentPickerViewController
    /// The files picked, or the one saved. Not called when it is cancelled.
    private let onDone: ([URL]) -> Void

    /// Hands over copies of the files the user picks.
    init(isPresented: Binding<Bool>, contentTypes: [UTType] = [.item], allowsMultiple: Bool = true,
         onPick: @escaping ([URL]) -> Void) {
        _isPresented = isPresented
        make = {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
            picker.allowsMultipleSelection = allowsMultiple
            return picker
        }
        onDone = onPick
    }

    /// Saves a copy of `file` where the user wants it.
    init(isPresented: Binding<Bool>, saving file: URL, onSave: @escaping () -> Void) {
        _isPresented = isPresented
        make = { UIDocumentPickerViewController(forExporting: [file], asCopy: true) }
        onDone = { _ in onSave() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// Only there to present the picker.
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard isPresented, !coordinator.isUp, host.presentedViewController == nil else { return }
        coordinator.isUp = true
        let picker = make()
        picker.delegate = coordinator
        // Once SwiftUI is done with this update: presenting during it can be
        // ignored.
        DispatchQueue.main.async {
            host.present(picker, animated: true)
            // Swiping it away doesn't always count as cancelling.
            if picker.presentationController?.delegate == nil {
                picker.presentationController?.delegate = coordinator
            }
        }
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        fileprivate var parent: DocumentPicker
        /// From when the picker is on its way until it has gone.
        fileprivate var isUp = false

        fileprivate init(_ parent: DocumentPicker) { self.parent = parent }

        func documentPicker(_ picker: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(picker, with: urls)
        }

        func documentPickerWasCancelled(_ picker: UIDocumentPickerViewController) {
            finish(picker, with: nil)
        }

        func presentationControllerDidDismiss(_ controller: UIPresentationController) {
            finish(controller.presentedViewController, with: nil)
        }

        /// What comes next may be an alert, which doesn't show while the
        /// picker is still on its way out.
        private func finish(_ picker: UIViewController, with urls: [URL]?, tries: Int = 40) {
            guard isUp else { return }
            if picker.presentingViewController != nil, tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.finish(picker, with: urls, tries: tries - 1)
                }
                return
            }
            isUp = false
            parent.isPresented = false
            if let urls, !urls.isEmpty { parent.onDone(urls) }
        }
    }
}
