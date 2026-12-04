#if canImport(UIKit)
import UIKit
import Social
#endif
import OmacatchCore

/// Share-sheet capture: the selected text lands as a new note in the same
/// store the app uses, through the same per-keystroke persistence contract.
#if canImport(UIKit)
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let extensionItem = extensionContext?.inputItems.first as? NSExtensionItem
        let provider = extensionItem?.attachments?.first(where: {
            $0.hasItemConformingToTypeIdentifier("public.plain-text")
        })
        guard let provider else {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }
        provider.loadItem(forTypeIdentifier: "public.plain-text") { [weak self] item, _ in
            let text = (item as? String) ?? ""
            self?.capture(text: text)
        }
    }

    private func capture(text: String) {
        let dir = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.co.joshuaswarren.omacatch")
        guard let dir else {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }
        guard let store = try? NoteStore(
            path: dir.appendingPathComponent("store.sqlite").path) else {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }
        let id = UUID().uuidString
        let now = Date().timeIntervalSince1970
        try? store.createNote(id: id, at: now)
        try? store.commitKeystroke(noteID: id, content: text, at: now)
        try? store.reindex(noteID: id, content: text)
        extensionContext?.completeRequest(returningItems: nil)
    }
}
#endif
