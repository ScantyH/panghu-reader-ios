import SwiftUI

struct LocalSourceEditorView: View {
    let source: OfflineSource
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = LocalSourcesStore.shared
    @State private var text: String
    @State private var message: String?

    init(source: OfflineSource) {
        self.source = source
        _text = State(initialValue: source.rawJSON)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .font(.system(size: 12, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(8)
            }
            .navigationTitle("编辑书源 JSON")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .alert("提示", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("好") { message = nil }
            } message: {
                Text(message ?? "")
            }
        }
    }

    private func save() {
        do {
            try store.updateSourceJSON(url: source.bookSourceUrl, json: text)
            OfflineSourceStore.shared.reload()
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}
