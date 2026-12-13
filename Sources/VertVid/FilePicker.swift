import UIKit
import UniformTypeIdentifiers

/// The Files picker, presented straight from UIKit. SwiftUI's .fileImporter never reported a tapped
/// song back on device, so the app doesn't use it. With asCopy the system copies the file into
/// the app's inbox (downloading it from iCloud first if needed), so no security scope is involved.
@MainActor
enum FilePicker {
    private static var delegate: Delegate?

    static func present(types: [UTType], multiple: Bool = false, onPick: @escaping ([URL]) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = multiple
        let d = Delegate(onPick: onPick)
        delegate = d
        picker.delegate = d
        topViewController()?.present(picker, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var vc = window?.rootViewController
        while let next = vc?.presentedViewController, !next.isBeingDismissed { vc = next }
        return vc
    }

    private final class Delegate: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            FilePicker.delegate = nil
            if !urls.isEmpty { onPick(urls) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            FilePicker.delegate = nil
        }
    }
}
