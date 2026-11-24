import SwiftUI

struct DpSheet: View {
    @EnvironmentObject private var session: Session
    let book: Book
    let index: Int
    let markers: [DpMarker]
    let focus: Int?
    let theme: ReaderTheme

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
                        DpPanelView(book: book, index: index, marker: marker, quote: "", theme: theme)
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

struct AddNoteView: View {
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

/// 正文里的神评论/本章说卡片图：按段落顺序展示，点击图片可保存/分享。
struct DpCardsSheet: View {
    let cards: [DpCard]
    let theme: ReaderTheme
    let client: APIClient?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(cards) { card in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(card.alt.isEmpty ? "神评论 / 本章说" : card.alt)
                                .font(.caption)
                                .foregroundStyle(theme.text.opacity(0.6))
                            DpCardView(card: card, theme: theme, client: client)
                        }
                    }
                }
                .padding(16)
            }
            .scrollContentBackground(.hidden)
            .background {
                Rectangle().fill(.clear)
                    .glassEffect(.regular, in: .rect(cornerRadius: 0))
                    .ignoresSafeArea()
            }
            .navigationTitle("神评论 · 本章说")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }
}
