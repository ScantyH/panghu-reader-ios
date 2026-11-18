import SwiftUI

struct StatsView: View {
    @EnvironmentObject private var session: Session
    @State private var stats: ReadingStats?
    @State private var loading = false
    @State private var error: String?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        NavigationStack {
            Group {
                if let error, stats == nil {
                    ErrorState(message: error) { Task { await load() } }
                } else if let stats {
                    content(stats)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("统计")
            .refreshable { await load() }
            .task { await load() }
            .onAppear {
                if stats != nil {
                    Task { await load() }
                }
            }
        }
    }

    private func content(_ stats: ReadingStats) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                LazyVGrid(columns: columns, spacing: 12) {
                    MetricCard(icon: "clock", label: "今日阅读", value: format(seconds: todaySeconds(stats)))
                    MetricCard(icon: "text.book.closed", label: "今日章节", value: "\(todayChapters(stats)) 章")
                    MetricCard(icon: "hourglass", label: "累计阅读", value: format(seconds: stats.totalSeconds))
                    MetricCard(icon: "books.vertical", label: "累计章节", value: "\(stats.totalChapters) 章")
                    MetricCard(icon: "bookmark", label: "书架", value: "\(stats.books) 本")
                    MetricCard(icon: "checkmark.seal", label: "已读完", value: "\(stats.finished) 本")
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("最近 30 天")
                        .font(.headline)
                    if stats.days.isEmpty {
                        Text("还没有阅读记录，去读几章吧。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(recentDays(stats), id: \.date) { day in
                            dayRow(day, maxSeconds: maxSeconds(stats))
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .padding(20)
            .padding(.bottom, 20)
        }
    }

    private func dayRow(_ day: ReadingDay, maxSeconds: Int) -> some View {
        HStack(spacing: 10) {
            Text(shortDate(day.date))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(uiColor: .systemFill))
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: max(2, geometry.size.width * CGFloat(day.seconds) / CGFloat(max(1, maxSeconds))))
                }
            }
            .frame(height: 6)
            Text(format(seconds: day.seconds))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .trailing)
                .monospacedDigit()
        }
    }

    private func todayKey() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: Date())
    }

    private func todaySeconds(_ stats: ReadingStats) -> Int {
        stats.days.first { $0.date == todayKey() }?.seconds ?? 0
    }

    private func todayChapters(_ stats: ReadingStats) -> Int {
        stats.days.first { $0.date == todayKey() }?.chapters ?? 0
    }

    private func recentDays(_ stats: ReadingStats) -> [ReadingDay] {
        Array(stats.days.suffix(30).reversed())
    }

    private func maxSeconds(_ stats: ReadingStats) -> Int {
        max(1, stats.days.map(\.seconds).max() ?? 0)
    }

    private func shortDate(_ value: String) -> String {
        guard value.count >= 10 else { return value }
        return String(value.dropFirst(5))
    }

    private func format(seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) 秒" }
        if seconds < 3600 { return "\(seconds / 60) 分钟" }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        return minutes == 0 ? "\(hours) 小时" : "\(hours) 小时 \(minutes) 分"
    }

    private func load() async {
        guard let client = session.client else { return }
        loading = true
        error = nil
        do {
            stats = try await client.stats()
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}

private struct MetricCard: View {
    let icon: String
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption)
                Text(label)
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
