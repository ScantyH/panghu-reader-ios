import SwiftUI

/// 本地模式搜索结果详情：先看简介/信息，再决定「加入书架」或「开始阅读」。
struct LocalSearchBookDetailView: View {
    let book: OfflineSearchBook
    let onRead: () -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var shelf = LocalSourceShelf.shared

    private var shelfBook: LocalSourceBook? { shelf.book(byUrl: book.bookUrl) }

    private var introText: String {
        var text = book.intro
        if text.hasPrefix("@html:") { text = String(text.dropFirst(6)) }
        text = text.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    actions
                    if !introText.isEmpty { introCard }
                    infoCard
                }
                .padding(20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("书籍详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            OfflineCoverImage(urlString: book.coverUrl, referer: book.referer, name: book.name)
                .frame(width: 112, height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
                // 1.9.142：点封面与点「开始阅读」同一打开动作（封面放大动画
                // 从网格卡片封面原位起跳，frame 在注册表里）。
                .onTapGesture {
                    dismiss()
                    onRead()
                }

            VStack(alignment: .leading, spacing: 7) {
                Text(book.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(3)
                Text(book.author.isEmpty ? "未知作者" : book.author)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !book.kind.isEmpty {
                    Text(book.kind)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Text("来源：\(book.sourceName)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if !book.lastChapter.isEmpty {
                    Text("最新：\(book.lastChapter)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                if let existing = shelfBook {
                    shelf.remove(existing)
                } else {
                    shelf.add(book)
                }
            } label: {
                Label(shelfBook == nil ? "加入书架" : "已在书架", systemImage: shelfBook == nil ? "plus" : "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
            }
            .buttonStyle(.bordered)
            .tint(shelfBook == nil ? .primary : .secondary)

            Button {
                dismiss()
                onRead()
            } label: {
                Label("开始阅读", systemImage: "book")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
            }
            .buttonStyle(.borderedProminent)
            .tint(.primary)
        }
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("简介").font(.headline)
            Text(introText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            row("来源", book.sourceName)
            Divider().padding(.leading, 16)
            row("分类", book.kind.isEmpty ? "—" : book.kind)
            Divider().padding(.leading, 16)
            row("最新章", book.lastChapter.isEmpty ? "—" : book.lastChapter)
            Divider().padding(.leading, 16)
            row("书架", shelfBook == nil ? "未加入" : "已加入")
        }
        .padding(.horizontal, 16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline).lineLimit(1)
        }
        .padding(.vertical, 12)
    }
}
