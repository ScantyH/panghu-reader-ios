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
            .navigationTitle("段评")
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
struct DpCardsSheet: View {    let cards: [DpCard]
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

/// 章末「神评论 / 本章说」区块：书源没有给卡片图时，也能看到本章讨论。
struct ChapterCommentsSection: View {
    let markers: [DpMarker]
    let paragraphs: [String]
    let comments: [DpComment]
    let hotComment: DpComment?
    let target: DpMarker?
    let theme: ReaderTheme
    let onOpen: (DpMarker) -> Void
    let onOpenAll: () -> Void
    let onRetry: () -> Void

    private var total: Int { markers.reduce(0) { $0 + $1.count } }

    private var fallbackMarkers: [DpMarker] {
        markers
            .filter { $0.paragraph >= 0 }
            .sorted { $0.count > $1.count }
            .prefix(3)
            .map { $0 }
    }

    private func preview(_ paragraph: Int) -> String {
        paragraphs.indices.contains(paragraph) ? paragraphs[paragraph] : ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let hotComment, !hotComment.content.isEmpty {
                hotCard(hotComment)
            }
            chapterCard
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func badge(_ title: String, _ color: Color) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func hotCard(_ comment: DpComment) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            badge("神评论", Color(red: 0.78, green: 0.29, blue: 0.27))
            Text(comment.content)
                .font(.callout)
                .lineLimit(3)
                .foregroundStyle(theme.text.opacity(0.9))
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Text(comment.user)
                Spacer()
                Image(systemName: "hand.thumbsup.fill").font(.system(size: 10))
                Text("\(comment.agree)")
            }
            .font(.caption2)
            .foregroundStyle(theme.text.opacity(0.55))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(theme.text.opacity(0.08)))
    }

    private var chapterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                badge("本章说", Color(red: 0.31, green: 0.53, blue: 0.36))
                Spacer()
                Button(action: onOpenAll) {
                    HStack(spacing: 2) {
                        Text("\(total)条评论")
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.caption2)
                    .foregroundStyle(theme.text.opacity(0.55))
                }
                .buttonStyle(.plain)
            }

            if comments.isEmpty {
                ForEach(fallbackMarkers) { marker in
                    Button {
                        onOpen(marker)
                    } label: {
                        HStack(spacing: 8) {
                            Text("第 \(marker.paragraph + 1) 段")
                                .font(.caption2)
                                .foregroundStyle(theme.text.opacity(0.5))
                            Text(preview(marker.paragraph))
                                .font(.caption)
                                .lineLimit(1)
                                .foregroundStyle(theme.text.opacity(0.8))
                            Spacer(minLength: 6)
                            Text("\(marker.count)")
                                .font(.caption2)
                                .foregroundStyle(theme.text.opacity(0.5))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
                if !fallbackMarkers.isEmpty {
                    Button(action: onRetry) {
                        Label("加载评论内容", systemImage: "arrow.clockwise")
                            .font(.caption2)
                            .foregroundStyle(theme.text.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ForEach(comments) { comment in
                    Button {
                        if let target { onOpen(target) }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(comment.user)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(theme.text.opacity(0.7))
                                Spacer()
                                Image(systemName: "hand.thumbsup.fill").font(.system(size: 9))
                                Text("\(comment.agree)").font(.system(size: 10))
                            }
                            .foregroundStyle(theme.text.opacity(0.5))
                            Text(comment.content)
                                .font(.footnote)
                                .lineLimit(2)
                                .foregroundStyle(theme.text.opacity(0.85))
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(theme.text.opacity(0.08)))
    }
}

/// 阅读器里的「神评论 / 本章说」面板：卡片图 + 本章热门评论。
/// 滚动模式下正文末尾已有同样的内容；卷页模式从这里进入。
struct ChapterDiscussSheet: View {
    @Environment(\.dismiss) private var dismiss

    let book: Book
    let index: Int
    let markers: [DpMarker]
    let paragraphs: [String]
    let cards: [DpCard]
    let comments: [DpComment]
    let hotComment: DpComment?
    let target: DpMarker?
    let theme: ReaderTheme
    let client: APIClient?
    let onShowAll: () -> Void

    @State private var panelMarker: DpMarker?
    @State private var panelQuote = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if cards.isEmpty, markers.isEmpty {
                        EmptyStateView(
                            icon: "text.bubble",
                            title: "本章还没有讨论",
                            message: "这个书源没有返回段评或本章说。"
                        )
                    }
                    ForEach(cards) { card in
                        DpCardView(card: card, theme: theme, client: client)
                    }
                    if !markers.isEmpty {
                        ChapterCommentsSection(
                            markers: markers,
                            paragraphs: paragraphs,
                            comments: comments,
                            hotComment: hotComment,
                            target: target,
                            theme: theme,
                            onOpen: { marker in open(marker) },
                            onOpenAll: onShowAll,
                            onRetry: {}
                        )
                    }
                }
                .padding(16)
            }
            .background(theme.background)
            .navigationTitle("神评论 · 本章说")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .sheet(item: $panelMarker) { marker in
            DpPanelView(book: book, index: index, marker: marker, quote: panelQuote, theme: theme, cards: cards)
                .presentationDetents([.medium, .large])
                .preferredColorScheme(theme.isDark ? .dark : .light)
        }
    }

    private func open(_ marker: DpMarker) {
        if marker.paragraph < 0 {
            panelQuote = ""
        } else if paragraphs.indices.contains(marker.paragraph) {
            panelQuote = paragraphs[marker.paragraph]
        } else {
            panelQuote = ""
        }
        panelMarker = marker
    }
}
