import SwiftUI

/// iPad 布局常量（1.9.106，第 22 条：iPad 支持）。
/// 大屏只做两件事：网格按实际宽度加列、正文列宽封顶居中。
/// iPhone（idiom != .pad）全部返回原值，外观和行为不变。
enum iPadLayout {
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// 正文最大行宽：19pt 字约 36 个汉字一行，iPad 横屏不拉满整屏。
    static let maxReadingTextWidth: CGFloat = 680
    /// 内容列（书架列表、继续阅读卡）最大宽度。
    static let maxContentColumnWidth: CGFloat = 720
    /// 发现页内容列最大宽度（原来 640，iPad 上放宽到 920，网格随之加列）。
    static let maxExploreColumnWidth: CGFloat = 920

    /// 按可用宽度算网格列数。目标卡宽 110pt（紧凑 84pt）：
    /// iPhone 宽度（约 350pt）算出来正好是现在的 3 / 4 列，不变；
    /// iPad 竖屏约 6 列、横屏封顶 6 列（紧凑 8 列）。
    static func gridColumns(for width: CGFloat, compact: Bool, spacing: CGFloat) -> [GridItem] {
        let target: CGFloat = compact ? 84 : 110
        let minColumns = compact ? 4 : 3
        let maxColumns = compact ? 8 : 6
        let count = max(minColumns, min(maxColumns, Int((width + spacing) / (target + spacing))))
        return Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: count)
    }
}
