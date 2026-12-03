import SwiftUI

struct LocalStatsView: View {
    @ObservedObject private var library = LocalLibrary.shared
    @ObservedObject private var sourceShelf = LocalSourceShelf.shared

    private var books: [LocalBook] { library.books }

    private var totalChapters: Int {
        books.reduce(0) { $0 + $1.chapters.count }
    }

    private var readChapters: Double {
        books.reduce(0.0) { partial, book in
            guard !book.chapters.isEmpty else { return partial }
            let done = min(book.chapters.count, max(0, book.progressIndex))
            let fraction = Double(done) / Double(book.chapters.count)
            return partial + fraction * Double(book.chapters.count)
        }
    }

    private var totalCharacters: Int {
        books.reduce(0) { $0 + $1.chapters.reduce(0) { $0 + $1.content.count } }
    }

    private var overallProgress: Double {
        guard totalChapters > 0 else { return 0 }
        return min(1, readChapters / Double(totalChapters))
    }

    private var totalReadingSeconds: Int {
        let imported = books.reduce(0) { partial, book in
            partial + UserDefaults.standard.integer(forKey: "local.file.readingSeconds.\(book.id)")
        }
        let network = sourceShelf.books.reduce(0) { partial, book in
            partial + UserDefaults.standard.integer(forKey: "offline.readingSeconds.\(book.bookUrl)")
        }
        return imported + network
    }

    private var readingTimeText: String {
        guard totalReadingSeconds > 0 else { return "0 分钟" }
        let minutes = totalReadingSeconds / 60
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) 小时" : "\(hours) 小时 \(rest) 分"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    summaryCard
                    bookList
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("统计")
        }
    }

    private var summaryCard: some View {
        VStack(spacing: 18) {
            HStack {
                Text("本地阅读").font(.headline)
                Spacer()
                Text("\(books.count) 本").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 0) {
                stat("章节", "\(totalChapters)")
                Divider().frame(height: 36)
                stat("已读", "\(Int(overallProgress * 100))%")
                Divider().frame(height: 36)
                stat("字数", "\(totalCharacters)")
            }
            ProgressView(value: overallProgress)
                .tint(.blue)
            HStack {
                Text("阅读时长").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(readingTimeText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var bookList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("阅读进度").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 6)
            ForEach(books.sorted { $0.readingProgress > $1.readingProgress }) { book in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(book.title).font(.subheadline).lineLimit(1)
                        Spacer()
                        Text("\(Int(book.readingProgress * 100))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ReadingProgressBar(value: book.readingProgress)
                    Text("\(min(book.chapters.count, max(0, book.progressIndex + 1))) / \(book.chapters.count) 章")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                if book.id != books.last?.id {
                    Divider().padding(.leading, 16)
                }
            }
        }
        .padding(.bottom, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
