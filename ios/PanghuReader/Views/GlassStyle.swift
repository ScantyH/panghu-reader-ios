import SwiftUI

extension View {
    /// iOS 26 的系统 Liquid Glass 材质。自定义悬浮控件用它，
    /// 标准导航栏/标签栏/Sheet 由系统自动加玻璃，不需要手写。
    @ViewBuilder
    func panghuGlass(cornerRadius: CGFloat = 22) -> some View {
        self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
    }
}
