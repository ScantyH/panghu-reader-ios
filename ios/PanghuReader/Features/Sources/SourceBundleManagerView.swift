import SwiftUI

/// 后端书源批次管理：重命名、合并。
struct SourceBundleManagerView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss

    let bundles: [String]
    let count: (String) -> Int
    let onChanged: () async -> Void

    @State private var renameTarget: String?
    @State private var renameText = ""
    @State private var mergeSelection = Set<String>()
    @State private var mergeInto = ""
    @State private var showMerge = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(bundles, id: \.self) { bundle in
                        HStack {
                            Button {
                                if mergeSelection.contains(bundle) {
                                    mergeSelection.remove(bundle)
                                } else {
                                    mergeSelection.insert(bundle)
                                }
                            } label: {
                                Image(systemName: mergeSelection.contains(bundle) ? "checkmark.circle.fill" : "circle")
                            }
                            .buttonStyle(.plain)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(bundle).font(.subheadline)
                                Text("\(count(bundle)) 个书源")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("重命名") {
                                renameTarget = bundle
                                renameText = bundle.isEmpty ? "未归类" : bundle
                            }
                            .font(.caption)
                        }
                    }
                } header: {
                    Text("书源批次")
                } footer: {
                    Text("勾选多个批次后可以合并；重命名只改批次名，不改书源地址。")
                }
            }
            .navigationTitle("批次管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("合并") {
                        mergeInto = mergeSelection.first ?? ""
                        showMerge = true
                    }
                    .disabled(mergeSelection.count < 2)
                }
            }
            .sheet(isPresented: $showMerge) {
                NavigationStack {
                    Form {
                        Section("合并到") {
                            TextField("目标批次名称", text: $mergeInto)
                        }
                    }
                    .navigationTitle("合并批次")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showMerge = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("合并") { mergeBundles() }
                                .disabled(mergeInto.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                NavigationStack {
                    Form {
                        Section("批次名称") {
                            TextField("批次名称", text: $renameText)
                        }
                    }
                    .navigationTitle("重命名批次")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { renameTarget = nil }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") { renameBundle() }
                        }
                    }
                }
                .presentationDetents([.medium])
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

    private func renameBundle() {
        guard let target = renameTarget, let client = session.client else { return }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        renameTarget = nil
        Task {
            do {
                try await client.renameBundle(from: target.isEmpty ? "未归类" : target, to: name)
                await onChanged()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func mergeBundles() {
        guard let client = session.client else { return }
        let into = mergeInto.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !into.isEmpty else { return }
        let names = Array(mergeSelection)
        showMerge = false
        Task {
            do {
                try await client.mergeBundles(names: names, into: into)
                await onChanged()
                mergeSelection.removeAll()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
