import SwiftUI

struct SourceOrderView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss

    let sources: [BookSourceRow]
    let onChanged: () async -> Void

    @State private var order: [BookSourceRow]
    @State private var saving = false
    @State private var message: String?

    init(sources: [BookSourceRow], onChanged: @escaping () async -> Void) {
        self.sources = sources
        self.onChanged = onChanged
        _order = State(initialValue: sources)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(order) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(source.bookSourceName).font(.subheadline)
                            Text(source.bookSourceGroup.isEmpty ? source.bookSourceUrl : source.bookSourceGroup)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .onMove { from, to in
                        order.move(fromOffsets: from, toOffset: to)
                    }
                } header: {
                    Text("拖动排序")
                } footer: {
                    Text("保存后，搜索结果和书源列表会按这个顺序排列。")
                }
            }
            .navigationTitle("书源排序")
            .navigationBarTitleDisplayMode(.inline)
            .environment(\.editMode, .constant(.active))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") { save() }
                        .disabled(saving)
                }
            }
            .overlay {
                if saving {
                    ProgressView().padding(18).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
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
        guard let client = session.client else { return }
        let changed = order.map(\.bookSourceUrl) != sources.map(\.bookSourceUrl)
        guard changed else {
            dismiss()
            return
        }
        saving = true
        Task {
            do {
                try await client.reorderBookSources(urls: order.map(\.bookSourceUrl))
                await onChanged()
                dismiss()
            } catch {
                message = error.localizedDescription
            }
            saving = false
        }
    }
}
