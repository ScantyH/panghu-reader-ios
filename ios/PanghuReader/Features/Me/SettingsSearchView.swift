import SwiftUI

/// 设置搜索（1.9.97，第 17 条）：索引我的页与各功能页的设置项，
/// 搜到点一下跳到对应页面。放在我的页的 NavigationStack 里推，
/// 这里不另建 NavigationStack。
struct SettingsSearchView: View {
    @Environment(\.appPalette) private var palette
    @State private var query = ""

    // 1.9.129：与我的页重复的 13 项已删，只留独有的“阅读外观”
    //（主人还没定它的去留，先保留）；无用的 .account 死分支一并删掉。
    private enum Destination {
        case readerAppearance
    }

    private struct Entry: Identifiable {
        let id = UUID()
        let title: String
        let keywords: String
        let icon: String
        let section: String
        let destination: Destination
    }

    private var entries: [Entry] {
        let list: [Entry] = [
            Entry(title: "阅读外观", keywords: "外观 字体 字号 行距 段距 翻页 动画 背景 亮度 标题 简繁 加载动画 菜单",
                  icon: "textformat", section: "阅读", destination: .readerAppearance),
        ]
        return list
    }

    private var filteredEntries: [Entry] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return entries }
        return entries.filter {
            $0.title.localizedCaseInsensitiveContains(key)
                || $0.keywords.localizedCaseInsensitiveContains(key)
                || $0.section.localizedCaseInsensitiveContains(key)
        }
    }

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ForEach(["阅读", "数据", "设置", "服务器"], id: \.self) { section in
                    let rows = filteredEntries.filter { $0.section == section }
                    if !rows.isEmpty {
                        Section(section) {
                            ForEach(rows) { entry in row(entry).listRowBackground(palette.cardFill) }
                        }
                    }
                }
            } else if filteredEntries.isEmpty {
                Text("没有找到相关设置")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(filteredEntries) { entry in row(entry).listRowBackground(palette.cardFill) }
            }
        }
        .appThemedList(palette: palette)
        .navigationTitle("设置搜索")
        .searchable(text: $query, prompt: "搜索设置")
    }

    @ViewBuilder
    private func row(_ entry: Entry) -> some View {
        NavigationLink { destination(for: entry.destination) } label: {
            Label(entry.title, systemImage: entry.icon)
        }
    }

    @ViewBuilder
    private func destination(for target: Destination) -> some View {
        switch target {
        case .readerAppearance: ReaderAppearancePage()
        }
    }
}
