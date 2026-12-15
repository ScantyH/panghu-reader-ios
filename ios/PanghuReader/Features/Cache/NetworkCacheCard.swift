import SwiftUI

/// 1.9.133（第 6 条）：步进器改中间数值 + 滑动——不用系统 Stepper，
/// 中间数值 Text（minWidth 44 居中）+ 两侧加减按钮，数值区可横向拖动。
/// 预加载连续 0...50（~12pt/格），搜索并发离散表 [1,2,4,8,12,18,24,30]
///（~16pt/格）；这里与 ReaderScreenPanel（ReaderDisplaySettingsViews）
/// 共用同一组件。点按 ±1 步；拖动按累计位移取整，只把新增的格数交给 onSteps。
struct DragStepperRow: View {
    let title: String
    let value: Int
    var valueSuffix: String = ""
    var pointsPerStep: CGFloat = 12
    let onSteps: (Int) -> Void

    /// 本次拖动已应用的格数（onChanged 给的是自手势起点的累计位移，
    /// 用已应用格数去重；onEnded 清零）。
    @State private var appliedSteps = 0

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            HStack(spacing: 4) {
                Button { onSteps(-1) } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("减少")
                Text("\(value)\(valueSuffix)")
                    .font(.body.monospacedDigit())
                    .frame(minWidth: 44, alignment: .center)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture()
                            .onChanged { gesture in
                                // 只认横向为主的拖动，竖向滑动留给列表滚动。
                                guard abs(gesture.translation.width) >= abs(gesture.translation.height) else { return }
                                let steps = Int(gesture.translation.width / pointsPerStep)
                                let delta = steps - appliedSteps
                                if delta != 0 {
                                    appliedSteps = steps
                                    onSteps(delta)
                                }
                            }
                            .onEnded { _ in appliedSteps = 0 }
                    )
                Button { onSteps(1) } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("增加")
            }
        }
    }
}

struct NetworkCacheCard: View {
    @AppStorage("reader.preloadCount") private var preloadCount = ReaderSettingsDefaults.preloadCount
    /// 预载触发阈值：默认 75%，50% / 75% 两档（执行侧封顶 75%），
    /// 与阅读设置页同一设置项（reader.preloadThreshold）。
    @AppStorage("reader.preloadThreshold") private var preloadThreshold = ReaderSettingsDefaults.preloadThreshold
    /// 1.9.133（第 6 条）：搜索并发默认 4（原来 6）；离散值表
    /// [1,2,4,8,12,18,24,30]，存的仍是 search.concurrency 的 Int 值本身，
    /// 不改 key、不改 SearchView 消费侧。
    @AppStorage("search.concurrency") private var searchConcurrency = 4

    /// 搜索并发离散值表（1.9.133 第 6 条）。
    private static let concurrencyOptions = [1, 2, 4, 8, 12, 18, 24, 30]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("网络与阅读")
                .font(.headline)

            DragStepperRow(title: "预加载章节", value: preloadCount) { steps in
                preloadCount = min(ReaderSettingsDefaults.preloadCountCap, max(0, preloadCount + steps))
            }

            Text(preloadCount == 0 ? "已关闭自动预加载" : "阅读时会向后预加载 \(preloadCount) 章整包，并常驻上一章；手动「缓存后 20 章」不受此上限")
                .font(.caption2)
                .foregroundStyle(.secondary)

            // 1.9.114：预载触发阈值——读到本章该比例时触发预载管线
            // 补位；只影响触发时机，不影响预载章数和顺序。
            Picker("读到本章多少时开始预载", selection: $preloadThreshold) {
                Text("50%").tag(0.5)
                Text("75%").tag(0.75)
            }
            .pickerStyle(.segmented)
            .disabled(preloadCount == 0)

            Divider()

            DragStepperRow(title: "搜索并发数", value: searchConcurrency, pointsPerStep: 16) { steps in
                searchConcurrency = Self.steppedConcurrency(from: searchConcurrency, by: steps)
            }
            Text("同时搜索的书源数量，越大越快但更耗性能。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onAppear { normalizeConcurrency(); normalizePreload() }
    }

    /// 旧值向下吸附：取表内不大于旧值的最大值（6→4）；读到非表内值
    /// 时规范化并写回；表内值不动。
    /// 存量超封顶值回写到实际执行值，文案与行为一致。
    private func normalizePreload() {
        if preloadCount > ReaderSettingsDefaults.preloadCountCap {
            preloadCount = ReaderSettingsDefaults.preloadCountCap
        }
        if preloadThreshold > ReaderSettingsDefaults.preloadThresholdCap {
            preloadThreshold = ReaderSettingsDefaults.preloadThresholdCap
        }
    }

    private func normalizeConcurrency() {
        let normalized = Self.normalizedConcurrency(searchConcurrency)
        if normalized != searchConcurrency { searchConcurrency = normalized }
    }

    private static func normalizedConcurrency(_ value: Int) -> Int {
        concurrencyOptions.filter { $0 <= value }.max() ?? concurrencyOptions[0]
    }

    /// 加减按离散表进一格（滑动多格同理），首尾 clamp。
    private static func steppedConcurrency(from value: Int, by steps: Int) -> Int {
        let current = normalizedConcurrency(value)
        let index = concurrencyOptions.firstIndex(of: current) ?? 0
        let next = min(concurrencyOptions.count - 1, max(0, index + steps))
        return concurrencyOptions[next]
    }
}
