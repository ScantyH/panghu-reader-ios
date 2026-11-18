import SwiftUI

struct DpSheet: View {
    @EnvironmentObject private var session: Session
    let book: Book
    let index: Int
    let markers: [DpMarker]
    let focus: Int?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if markers.isEmpty {
                    EmptyStateView(icon: "text.bubble", title: "本章没有段评", message: "这个书源没有提供段评数据。")
                } else {
                    List(markers) { marker in
                        NavigationLink(value: marker) {
                            HStack {
                                Text("第 \(marker.paragraph + 1) 段")
                                    .font(.subheadline.weight(marker.paragraph == focus ? .semibold : .regular))
                                Spacer()
                                Text("\(marker.count) 条")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .navigationDestination(for: DpMarker.self) { marker in
                        DpCommentsView(book: book, index: index, marker: marker)
                    }
                }
            }
            .navigationTitle("段评 · 本章")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct DpCommentsView: View {
    @EnvironmentObject private var session: Session
    let book: Book
    let index: Int
    let marker: DpMarker

    @State private var comments: [DpComment] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        Group {
            if loading {
                ProgressView()
            } else if let error, comments.isEmpty {
                ErrorState(message: error) { Task { await load() } }
            } else if comments.isEmpty {
                EmptyStateView(icon: "text.bubble", title: "没有段评", message: "这一段还没有人评论。")
            } else {
                List(comments) { comment in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(comment.user).font(.caption.weight(.medium))
                            if !comment.ip.isEmpty {
                                Text(comment.ip).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("赞 \(comment.agree)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if !comment.quote.isEmpty {
                            Text("「\(comment.quote)」")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text(comment.content)
                            .font(.callout)
                    }
                    .padding(.vertical, 3)
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("第 \(marker.paragraph + 1) 段 · \(marker.count) 条")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        error = nil
        do {
            let panel = try await client.paragraphCommentPanel(book: book, index: index, paragraph: marker.paragraph)
            comments = panel.comments
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}

struct NotesSheet: View {
    @EnvironmentObject private var session: Session
    let book: Book
    let currentIndex: Int
    let currentQuote: String

    @Environment(\.dismiss) private var dismiss
    @State private var notes: [ChapterNote] = []
    @State private var loading = true

    var body: some View {
        NavigationStack {
            Group {
                if loading && notes.isEmpty {
                    ProgressView()
                } else if notes.isEmpty {
                    EmptyStateView(icon: "note.text", title: "还没有笔记", message: "右上角 + 记一条，可引用当前段落。")
                } else {
                    List {
                        ForEach(notes) { note in
                            VStack(alignment: .leading, spacing: 5) {
                                Text("第 \(note.chapterIndex + 1) 章")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if !note.quote.isEmpty {
                                    Text("「\(note.quote)」")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Text(note.note).font(.callout)
                            }
                            .padding(.vertical, 2)
                            .swipeActions {
                                Button(role: .destructive) {
                                    Task { await remove(note) }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink {
                        AddNoteView(book: book, chapterIndex: currentIndex, quote: currentQuote) {
                            await load()
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        notes = (try? await client.chapterNotes(bookUrl: book.bookUrl)) ?? []
        loading = false
    }

    private func remove(_ note: ChapterNote) async {
        guard let client = session.client else { return }
        try? await client.deleteChapterNote(bookUrl: book.bookUrl, id: note.id)
        notes.removeAll { $0.id == note.id }
    }
}

private struct AddNoteView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss

    let book: Book
    let chapterIndex: Int
    let quote: String
    let onSaved: () async -> Void

    @State private var noteText = ""

    var body: some View {
        Form {
            Section("原文") {
                Text(quote.isEmpty ? "（本章开头）" : quote)
                    .font(.callout)
                    .lineLimit(4)
                    .foregroundStyle(.secondary)
            }
            Section("笔记") {
                TextEditor(text: $noteText)
                    .frame(minHeight: 140)
            }
        }
        .navigationTitle("记笔记")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    Task { await save() }
                }
                .disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func save() async {
        guard let client = session.client else { return }
        _ = try? await client.saveChapterNote(
            bookUrl: book.bookUrl,
            chapterIndex: chapterIndex,
            quote: quote,
            note: noteText
        )
        await onSaved()
        dismiss()
    }
}
