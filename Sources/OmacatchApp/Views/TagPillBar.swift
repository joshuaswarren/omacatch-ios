#if canImport(SwiftUI)
import SwiftUI
import OmacatchCore

/// The tag pill bar at the top of the editor: subtle when empty, Enter or
/// comma adds a pill, backspace on an empty field deletes the last tag.
struct TagPillBar: View {
    let store: NoteStore
    let noteID: String
    @State private var tags: [String] = []
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                HStack(spacing: 3) {
                    Text(tag).font(.caption)
                    Button {
                        try? store.removeTag(tag, from: noteID)
                        reload()
                    } label: {
                        Image(systemName: "xmark").font(.caption2)
                    }
                }
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Color.secondary.opacity(0.12))
                .clipShape(Capsule())
            }
            TextField("", text: $draft)
                .font(.caption)
                .focused($fieldFocused)
                .frame(minWidth: tags.isEmpty ? 90 : 60)
                .onSubmit(add)
                .onChange(of: draft) { _, value in
                    if value.hasSuffix(",") {
                        draft = String(value.dropLast())
                        add()
                    }
                }
                #if os(macOS)
                .onExitCommand {
                    if draft.isEmpty && !tags.isEmpty {
                        let last = tags.last!
                        try? store.removeTag(last, from: noteID)
                        reload()
                    }
                }
                #endif
        }
        .onAppear { reload() }
    }

    private func add() {
        let name = draft.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        try? store.addTag(name, to: noteID)
        draft = ""
        reload()
    }

    private func reload() {
        tags = (try? store.tags(of: noteID)) ?? []
    }
}
#endif
