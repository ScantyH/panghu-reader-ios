import SwiftUI

/// 发现页：后端模式与本地模式共用同一套头部和右上角功能区。
/// - 搜索按钮单独放在三点左侧，点开直接弹出搜索窗口；
/// - 三点只保留「管理书源」「书源选择」，按钮为圆形液态玻璃。
struct ExploreHomeView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.appPalette) private var palette
    @ObservedObject private var sourceStore = OfflineSourceStore.shared
    @ObservedObject private var fileStore = LocalSourcesStore.shared
    @State private var sources: [BookSourceRow] = []
    @State private var loading = true
    @State private var showSearchSheet = false
    @State private var showSourcesSheet = false
    @State private var showBundlePicker = false
    /// 1.9.99：第 13 条，发现页内容流（一个书源 + 一个分类的三列网格）。
    @StateObject private var feed = ExploreFeedLoader()
    @AppStorage("search.selectedSources") private var selectedSources = ""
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
                .readerCSSRegion(.explore, part: "body", extra: ["mode": "explore", "source": selectedSources])
            }
            .background(palette.base.ignoresSafeArea())
            .navigationBarHidden(true)
            .navigationDestination(for: Book.self) { BookDetailView(book: $0) }
            .task {
                await load()
                await reloadFeed()
            }
            .refreshable {
                await load()
                await reloadFeed(forceRefresh: true)
            }
            .onChange(of: selectedSources) { Task { await reloadFeed() } }
            .onChange(of: localSelectedSources) { Task { await reloadFeed() } }
            .onChange(of: sourceStore.sources) { Task { await reloadFeed() } }
            .sheet(isPresented: $showSearchSheet) {
                NavigationStack {
                    if session.localMode {
                        OfflineSearchView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("关闭") { showSearchSheet = false }
                                }
                            }
                    } else {
                        SearchView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("关闭") { showSearchSheet = false }
                                }
                            }
                    }
                }
            }
            .sheet(isPresented: $showSourcesSheet) {
                NavigationStack {
                    if session.localMode {
                        LocalSourceManagerView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("关闭") { showSourcesSheet = false }
                                }
                            }
                    } else {
                        SourcesView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("关闭") { showSourcesSheet = false }
                                }
                            }
                    }
                }
            }
            .sheet(isPresented: $showBundlePicker) {
                if session.localMode {
                    LocalBundlePicker(
                        files: fileStore.files,
                        sources: sourceStore.sources,
                        selectedRaw: $localSelectedSources
                    )
                } else {
                    BackendBundlePicker(sources: sources, selectedRaw: $selectedSources)
                }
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

    private func load() async {
        guard !session.localMode, let client = session.client else {
            loading = false
            return
        }
        loading = true
        sources = (try? await client.sourceList()) ?? []
        loading = false
    }

    /// 1.9.99：发现页内容流加载。书源列表（后端）与本地书源（sourceStore）
    /// 由调用方现取现传；换书源选择、书源到货都会触发，不用手动刷新。
    private func reloadFeed(forceRefresh: Bool = false) async {
        await feed.load(
            localMode: session.localMode,
            client: session.client,
            backendSources: sources,
            selectedBackendRaw: selectedSources,
            localSources: sourceStore.sources,
            selectedLocalRaw: localSelectedSources,
            forceRefresh: forceRefresh
        )
    }
}
