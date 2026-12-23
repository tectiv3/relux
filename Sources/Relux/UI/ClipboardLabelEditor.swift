import SwiftUI

/// The entry whose label is being edited and the text the field starts with.
struct ClipboardLabelDraft: Equatable {
    let entryID: ClipboardEntry.ID
    let text: String
}

/// Small card that names a clipboard entry. Return saves; the panel handles Escape, because it
/// already arbitrates that key between its overlays.
struct ClipboardLabelEditor: View {
    let draft: ClipboardLabelDraft
    let onSave: (String) -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(draft: ClipboardLabelDraft, onSave: @escaping (String) -> Void) {
        self.draft = draft
        self.onSave = onSave
        _text = State(initialValue: draft.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "tag")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                TextField("Label (optional)", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($isFocused)
                    // `onSubmit`, not a Return key handler: an input method's Return commits its
                    // composition first and must not save half-composed text.
                    .onSubmit { onSave(text) }
            }
            HStack(spacing: 12) {
                Spacer()
                KeyboardHint(key: "⏎", label: "Save")
                KeyboardHint(key: "esc", label: "Cancel")
            }
            .font(.system(size: 11))
            .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(width: 300)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(.ultraThickMaterial)
                .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
        )
        .onAppear {
            DispatchQueue.main.async { isFocused = true }
        }
    }
}
