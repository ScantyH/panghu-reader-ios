import SwiftUI

/// 发现页：后端模式与本地模式共用同一套头部和右上角功能区。
/// - 搜索按钮单独放在三点左侧，点开直接弹出搜索窗口；
/// - 三点只保留「管理书源」「书源选择」，按钮为圆形液态玻璃。
struct ExploreHomeView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.appPalette) private var palette
    @ObservedObject private var sourceStore = OfflineSourceStore.shared
    @ObservedObject private var fileStore = LocalSourcesStore.shared
    @State private var showSearchSheet = false
    @State private var showSourcesSheet = false
    @State private var showBundlePicker = false
    /// 1.9.99：第 13 条，发现页内容流（一个书源 + 一个分类的三列网格）。
    @StateObject private var feed = ExploreFeedLoader()
    @AppStorage("local.search.selectedSources") private var localSelectedSources = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                // 六期 explore 区域：无自定义文档时 fallback 原生逐字不变。
                LayoutAreaHost(
                    area: .explore,
                    slots: [
                        LayoutSlot("header") { header },
                        LayoutSlot("feed") {
                            ExploreFeedSection(loader: feed) {
                                Task { await reloadFeed(forceRefresh: true) }
                            }
                        },
                    ]
                ) {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        ExploreFeedSection(loader: feed) {
                            Task { await reloadFeed(forceRefresh: true) }
                        }
                    }
                }
                // 1.9.106：发现页内容列 iPad 上放宽到 920（原来 640），
                // 两侧留白不再过大；网格列数见 ExploreFeedSection。
                .frame(maxWidth: iPadLayout.isPad ? iPadLayout.maxExploreColumnWidth : 640)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 28)
                .readerCSSRegion(.explore, part: "body", extra: ["mode": "explore", "source": localSelectedSources])
            }
            .background(palette.base.ignoresSafeArea())
            .navigationBarHidden(true)
            .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
            .task {
                await reloadFeed()
            }
            .refreshable {
                await reloadFeed(forceRefresh: true)
            }
            .onChange(of: localSelectedSources) { Task { await reloadFeed() } }
            .onChange(of: sourceStore.sources) { Task { await reloadFeed() } }
            .sheet(isPresented: $showSearchSheet) {
                NavigationStack {
                    OfflineSearchView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showSearchSheet = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showSourcesSheet) {
                NavigationStack {
                    LocalSourceManagerView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showSourcesSheet = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showBundlePicker) {
                LocalBundlePicker(
                    files: fileStore.files,
                    sources: sourceStore.sources,
                    selectedRaw: $localSelectedSources
                )
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Text("发现")
                    .font(.largeTitle.bold())
                Spacer()
                Button {
                    showSearchSheet = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 19, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .panghuGlass(cornerRadius: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索")

                Menu {
                    Button {
                        showSourcesSheet = true
                    } label: {
                        Label("管理书源", systemImage: "network")
                    }
                    Button {
                        showBundlePicker = true
                    } label: {
                        Label("书源选择", systemImage: "checklist")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 21))
                        .frame(width: 44, height: 44)
                        .panghuGlass(cornerRadius: 22)
                }
                .accessibilityLabel("发现选项")
            }
            Text("下一本好书，在这里遇见")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 24)
    }

    /// 两模式共用：发现页只从 APP 本地书源池加载。
    private func reloadFeed(forceRefresh: Bool = false) async {
        await feed.load(
            localSources: sourceStore.executableSources,
            selectedRaw: localSelectedSources,
            forceRefresh: forceRefresh
        )
    }
}
