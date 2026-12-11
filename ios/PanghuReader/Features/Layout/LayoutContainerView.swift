import SwiftUI

/// 六期布局容器渲染层：LayoutAreaHost 包裹原生区域，自定义文档存在
/// 时按 HTML 子集渲染、插槽放真实原生组件；无文档 / 总开关关 /
/// 解析失败一律回退 fallback 原生界面（逐字不变、不白屏）。
/// 节点渲染是独立 struct 递归（LayoutNodeView），不往宿主页面 body
/// 里堆 modifier 长链，防类型嵌套栈溢出（1.9.141 教训）。

// MARK: - 插槽

/// 宿主提供的一个原生组件插槽。内容为空（数据空/开关关）时用
/// LayoutSlot.empty，布局里写了也不会强显。
struct LayoutSlot {
    var name: String
    var view: AnyView?

    init<Content: View>(
        _ name: String, @ViewBuilder content: () -> Content
    ) {
        self.name = name
        self.view = AnyView(content())
    }

    private init(name: String, view: AnyView?) {
        self.name = name
        self.view = view
    }

    static func empty(_ name: String) -> LayoutSlot {
        LayoutSlot(name: name, view: nil)
    }

    /// 条件插槽：condition 为假时等同 empty。
    static func when<Content: View>(
        _ condition: Bool, _ name: String,
        @ViewBuilder content: () -> Content
    ) -> LayoutSlot {
        condition ? LayoutSlot(name, content: content) : .empty(name)
    }
}

// MARK: - 解析缓存

/// 文档解析缓存：bookRow 等逐行区域每行都要查同一份文档，
/// 解析结果按文档内容缓存，行渲染只做字典查找。
enum LayoutParseCache {
    private static let lock = NSLock()
    private static var cache: [String: [LayoutNode]?] = [:]

    static func nodes(for document: String) -> [LayoutNode]? {
        lock.lock()
        if let hit = cache[document] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let parsed = try? LayoutHTMLParser.parse(html: document)
        lock.lock()
        if cache.count > 64 { cache.removeAll() }
        cache[document] = parsed
        lock.unlock()
        return parsed
    }
}

// MARK: - 区域宿主

struct LayoutAreaHost<Fallback: View>: View {
    let area: LayoutArea
    let slots: [LayoutSlot]
    let context: LayoutContext
    /// 阅读区传阅读 palette 的 isDark；nil 时按 App 日夜口径判定。
    let nightOverride: Bool?
    let fallback: Fallback

    @ObservedObject private var store = LayoutContainerStore.shared
    @StateObject private var session = LayoutProviderSession()
    @Environment(\.appPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("app.appearance") private var appearance = "system"

    init(
        area: LayoutArea,
        slots: [LayoutSlot],
        context: LayoutContext? = nil,
        nightOverride: Bool? = nil,
        @ViewBuilder fallback: () -> Fallback
    ) {
        self.area = area
        self.slots = slots
        self.context = context ?? LayoutContext(area: area)
        self.nightOverride = nightOverride
        self.fallback = fallback()
    }

    private var night: Bool {
        if let nightOverride { return nightOverride }
        return appearance == "dark"
            || (appearance == "system" && colorScheme == .dark)
            || palette.isDark
    }

    var body: some View {
        if let document = store.document(area: area, night: night) {
            if document.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty {
                // 空字符串 = 移除该区域组件。
                EmptyView()
            } else if let nodes = LayoutParseCache.nodes(for: document) {
                LayoutDocumentView(
                    nodes: nodes,
                    slots: slots,
                    session: session,
                    context: context,
                    night: night,
                    autoLoadProviders: true
                )
                .onDisappear { session.cancel() }
            } else {
                // 解析失败回退原生，不白屏。
                fallback
            }
        } else {
            fallback
        }
    }
}

// MARK: - 文档渲染

/// 一份已解析文档的渲染。编辑器草稿预览也用它（示例插槽 +
/// autoLoadProviders=false，预览默认不运行提供器、手动运行）。
struct LayoutDocumentView: View {
    let nodes: [LayoutNode]
    let slots: [LayoutSlot]
    @ObservedObject var session: LayoutProviderSession
    let context: LayoutContext
    let night: Bool
    var autoLoadProviders: Bool = true
    var highlightNodeID: String? = nil

    @Environment(\.appPalette) private var palette

    private var slotMap: [String: AnyView] {
        var result: [String: AnyView] = [:]
        for slot in slots where result[slot.name] == nil {
            if let view = slot.view {
                result[slot.name] = view
            }
        }
        return result
    }

    /// 同名插槽只出现一次：文档顺序里第一个同名 cay-slot 才允许
    /// 渲染；each 重复子树里的插槽不允许（会重复出现原生组件）。
    private var allowedSlotNodeIDs: Set<String> {
        var seen: Set<String> = []
        var allowed: Set<String> = []
        func walk(_ list: [LayoutNode], insideEach: Bool) {
            for node in list {
                if node.tag == "cay-slot", let name = node.slotName {
                    if !insideEach, !seen.contains(name) {
                        seen.insert(name)
                        allowed.insert(node.id)
                    }
                }
                walk(node.children,
                     insideEach: insideEach
                        || node.attributes["each"] != nil)
            }
        }
        walk(nodes, insideEach: false)
        return allowed
    }

    private var providerSpecs: [LayoutProviderSpec] {
        LayoutProviderSpec.specs(in: nodes)
    }

    var body: some View {
        let environment = LayoutRenderEnvironment(
            palette: palette,
            slots: slotMap,
            allowedSlotNodeIDs: allowedSlotNodeIDs,
            providerStates: session.states,
            highlightNodeID: highlightNodeID)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(nodes) { node in
                LayoutNodeView(
                    node: node, scope: LayoutScope(),
                    environment: environment)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: context.fingerprint + (night ? "|n" : "|d")
            + "|" + nodes.map { $0.id }.joined(separator: ",")) {
            if autoLoadProviders {
                session.loadIfNeeded(
                    specs: providerSpecs, context: context, night: night)
            }
        }
        .modifier(LayoutProviderRefreshModifier(
            enabled: autoLoadProviders && !providerSpecs.isEmpty,
            refresh: {
                session.refresh(
                    specs: providerSpecs, context: context, night: night)
            }))
    }
}

/// 长按刷新数据提供器（只在有提供器时挂 contextMenu，
/// 无提供器的区域不改变原生手势）。
struct LayoutProviderRefreshModifier: ViewModifier {
    let enabled: Bool
    let refresh: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.contextMenu {
                Button {
                    refresh()
                } label: {
                    Label("刷新布局数据", systemImage: "arrow.clockwise")
                }
            }
        } else {
            content
        }
    }
}

// MARK: - 渲染环境

struct LayoutRenderEnvironment {
    var palette: AppPalette
    var slots: [String: AnyView]
    var allowedSlotNodeIDs: Set<String>
    var providerStates: [String: LayoutProviderState]
    var highlightNodeID: String?
    var inheritedColor: Color?
    var inheritedFontSize: CGFloat?
    var inheritedTextAlign: String = ""
}

// MARK: - 节点渲染（独立 struct 递归）

struct LayoutNodeView: View {
    let node: LayoutNode
    let scope: LayoutScope
    let environment: LayoutRenderEnvironment

    private var style: LayoutStyle {
        LayoutStyle.parse(node.attributes["style"])
    }

    var body: some View {
        if node.isHidden || style.isDisplayNone {
            EmptyView()
        } else if let condition = node.attributes["if"],
                  !scope.evaluate(condition: condition) {
            EmptyView()
        } else if let condition = node.attributes["unless"],
                  scope.evaluate(condition: condition) {
            EmptyView()
        } else if let eachPath = node.attributes["each"] {
            eachContent(path: eachPath)
        } else {
            styledContent
        }
    }

    // MARK: each 重复

    @ViewBuilder
    private func eachContent(path: String) -> some View {
        let items = eachItems(path: path)
        // 单分支 ≤100 项；limit 属性再钳 1–50。
        let limit = min(
            LayoutProviderLimits.maxBranchItems,
            max(1, Int(node.attributes["limit"] ?? "") ?? 50))
        let visible = Array(items.prefix(limit))
        let variableName = node.attributes["as"] ?? "item"
        VStack(alignment: .leading, spacing: style.gap ?? 8) {
            ForEach(Array(visible.enumerated()), id: \.offset) { pair in
                LayoutNodeView(
                    node: nodeWithoutEach,
                    scope: itemScope(
                        item: pair.element, index: pair.offset,
                        count: visible.count, variableName: variableName),
                    environment: environment)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func eachItems(path: String) -> [LayoutJSONValue] {
        let value = scope.lookup(path)
        if case .array(let items) = value {
            return items
        }
        return []
    }

    private var nodeWithoutEach: LayoutNode {
        var copy = node
        copy.attributes.removeValue(forKey: "each")
        copy.attributes.removeValue(forKey: "limit")
        copy.attributes.removeValue(forKey: "as")
        return copy
    }

    private func itemScope(
        item: LayoutJSONValue, index: Int, count: Int,
        variableName: String
    ) -> LayoutScope {
        var variables = scope.variables
        variables[variableName] = item
        variables["item"] = item
        variables["index"] = .number(Double(index))
        variables["first"] = .bool(index == 0)
        variables["last"] = .bool(index == count - 1)
        return LayoutScope(value: item, variables: variables)
    }

    // MARK: 数据作用域

    private var scopedValue: LayoutScope {
        if let dataPath = node.attributes["data"] {
            return LayoutScope(
                value: scope.lookup(dataPath),
                variables: scope.variables)
        }
        return scope
    }

    // MARK: 内容分发

    @ViewBuilder
    private var styledContent: some View {
        LayoutNodeSurface(style: style, environment: environment,
                          highlighted: node.id
                            == environment.highlightNodeID) {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch node.tag {
        case "cay-slot":
            slotContent
        case "cay-data":
            dataContent
        case "cay-image":
            imageContent
        case "cay-book":
            bookContent
        case "hr":
            Divider()
        case "br":
            Color.clear.frame(height: style.fontSize ?? 8)
        case "cay-spacer":
            spacerContent
        case "p", "span", "h1", "h2", "h3", "label":
            textContent
        default:
            containerContent
        }
    }

    @ViewBuilder
    private var slotContent: some View {
        if environment.allowedSlotNodeIDs.contains(node.id),
           let name = node.slotName,
           let view = environment.slots[name] {
            view
        } else {
            // 未放入/重复/宿主内容为空：不显示、不占位。
            EmptyView()
        }
    }

    @ViewBuilder
    private var dataContent: some View {
        let state = environment.providerStates[node.id]
            ?? LayoutProviderState()
        let childScope = LayoutScope(
            value: state.value, variables: scope.variables)
        VStack(alignment: .leading, spacing: style.gap ?? 8) {
            if state.status == .loading, state.value == .null {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载数据…")
                        .font(.footnote)
                        .foregroundStyle(environment.palette.secondaryText)
                }
            }
            if case .failed(let message) = state.status {
                Text("数据加载失败：\(message)")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            ForEach(node.children.filter { $0.tag != "script" }) { child in
                LayoutNodeView(
                    node: child, scope: childScope,
                    environment: childEnvironment)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var imageContent: some View {
        let source = scope.interpolate(node.attributes["src"] ?? "")
        let alt = scope.interpolate(node.attributes["alt"] ?? "")
        CoverImage(url: URL(string: source), name: alt)
            .frame(
                width: style.width,
                height: style.height ?? (style.width == nil ? 140 : nil))
            .frame(maxWidth: style.width == nil
                ? (style.maxWidth ?? .infinity) : nil)
            .clipShape(RoundedRectangle(
                cornerRadius: style.borderRadius ?? 10,
                style: .continuous))
    }

    @ViewBuilder
    private var bookContent: some View {
        let title = attributeOrField("title", fields: ["title", "name"])
        let author = attributeOrField("author", fields: ["author"])
        let cover = attributeOrField(
            "cover", fields: ["cover", "coverUrl", "coverURL"])
        let intro = attributeOrField("intro", fields: ["intro"])
        HStack(alignment: .top, spacing: 12) {
            CoverImage(url: URL(string: cover), name: title)
                .frame(width: 54, height: 72)
                .clipShape(RoundedRectangle(
                    cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(title.isEmpty ? "未命名" : title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if !author.isEmpty {
                    Text(author)
                        .font(.caption)
                        .foregroundStyle(
                            environment.palette.secondaryText)
                        .lineLimit(1)
                }
                if !intro.isEmpty {
                    Text(intro)
                        .font(.caption)
                        .foregroundStyle(
                            environment.palette.secondaryText)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            environment.palette.cardFill,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func attributeOrField(
        _ attribute: String, fields: [String]
    ) -> String {
        if let raw = node.attributes[attribute], !raw.isEmpty {
            return scope.interpolate(raw)
        }
        for field in fields {
            let value = scope.lookup(field).displayText
            if !value.isEmpty { return value }
        }
        return ""
    }

    @ViewBuilder
    private var spacerContent: some View {
        if let height = style.height {
            Color.clear.frame(height: height)
        } else if let width = style.width {
            Color.clear.frame(width: width)
        } else {
            Spacer(minLength: 8)
        }
    }

    @ViewBuilder
    private var textContent: some View {
        let text = scopedValue.interpolate(node.text)
        let align = style.textAlign.isEmpty
            ? environment.inheritedTextAlign : style.textAlign
        Text(text)
            .font(textFont)
            .foregroundStyle(textColor)
            .multilineTextAlignment(textAlignment(align))
            .frame(
                maxWidth: .infinity,
                alignment: frameAlignment(align))
    }

    private var textFont: Font {
        let size = style.fontSize ?? environment.inheritedFontSize
        switch node.tag {
        case "h1":
            return .system(size: size ?? 24, weight: .bold)
        case "h2":
            return .system(size: size ?? 20, weight: .semibold)
        case "h3":
            return .system(size: size ?? 17, weight: .semibold)
        default:
            return .system(size: size ?? 15)
        }
    }

    private var textColor: Color {
        LayoutStyle.color(style.color, palette: environment.palette)
            ?? environment.inheritedColor
            ?? environment.palette.text
    }

    private func textAlignment(_ align: String) -> TextAlignment {
        switch align {
        case "center": return .center
        case "right", "end": return .trailing
        default: return .leading
        }
    }

    private func frameAlignment(_ align: String) -> Alignment {
        switch align {
        case "center": return .center
        case "right", "end": return .trailing
        default: return .leading
        }
    }

    // MARK: 容器布局

    private var childEnvironment: LayoutRenderEnvironment {
        var child = environment
        if let color = LayoutStyle.color(
            style.color, palette: environment.palette) {
            child.inheritedColor = color
        }
        if let fontSize = style.fontSize {
            child.inheritedFontSize = fontSize
        }
        if !style.textAlign.isEmpty {
            child.inheritedTextAlign = style.textAlign
        }
        return child
    }

    @ViewBuilder
    private var containerContent: some View {
        if style.overflow == "scroll" {
            ScrollView(style.flexDirection.hasPrefix("row")
                ? .horizontal : .vertical, showsIndicators: false) {
                layoutContent
            }
        } else if style.overflow == "hidden" {
            layoutContent.clipped()
        } else {
            layoutContent
        }
    }

    @ViewBuilder
    private var layoutContent: some View {
        let children = node.children
        let gap = style.gap ?? 8
        if style.display == "grid" {
            let columns = Array(
                repeating: GridItem(.flexible(), spacing: gap),
                count: style.gridColumns ?? 2)
            LazyVGrid(columns: columns, alignment: .leading,
                      spacing: gap) {
                ForEach(children) { child in
                    LayoutNodeView(
                        node: child, scope: scopedValue,
                        environment: childEnvironment)
                }
            }
        } else if style.display == "flex",
                  style.flexDirection.hasPrefix("row") {
            let ordered = style.flexDirection == "row-reverse"
                ? Array(children.reversed()) : children
            HStack(alignment: verticalAlignment, spacing: gap) {
                ForEach(ordered) { child in
                    LayoutNodeView(
                        node: child, scope: scopedValue,
                        environment: childEnvironment)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let ordered = style.flexDirection == "column-reverse"
                ? Array(children.reversed()) : children
            VStack(alignment: horizontalAlignment, spacing: gap) {
                ForEach(ordered) { child in
                    LayoutNodeView(
                        node: child, scope: scopedValue,
                        environment: childEnvironment)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var verticalAlignment: VerticalAlignment {
        switch style.alignItems {
        case "center": return .center
        case "end", "flex-end": return .bottom
        default: return .top
        }
    }

    private var horizontalAlignment: HorizontalAlignment {
        switch style.alignItems {
        case "center": return .center
        case "end", "flex-end": return .trailing
        default: return .leading
        }
    }
}

// MARK: - 样式表面（尺寸/边距/背景/玻璃/边框/形状）

struct LayoutNodeSurface<Content: View>: View {
    let style: LayoutStyle
    let environment: LayoutRenderEnvironment
    var highlighted: Bool = false
    let content: Content

    init(
        style: LayoutStyle,
        environment: LayoutRenderEnvironment,
        highlighted: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.style = style
        self.environment = environment
        self.highlighted = highlighted
        self.content = content()
    }

    private var cornerRadius: CGFloat {
        switch style.shape {
        case "capsule", "circle": return 999
        case "rect", "rectangle", "none": return 0
        default:
            if let radius = style.borderRadius { return radius }
            return (style.background.isEmpty && !style.isGlass) ? 0 : 16
        }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        content
            .padding(.top, style.paddingTop ?? 0)
            .padding(.leading, style.paddingLeading ?? 0)
            .padding(.bottom, style.paddingBottom ?? 0)
            .padding(.trailing, style.paddingTrailing ?? 0)
            .frame(width: style.width, height: style.height)
            .frame(maxWidth: style.maxWidth)
            .frame(minHeight: style.minHeight)
            .modifier(LayoutPercentWidthModifier(
                percent: style.widthPercent))
            .background(backgroundView)
            .clipShape(shape)
            .overlay(borderOverlay)
            .overlay(highlightOverlay)
            .opacity(style.opacity ?? 1)
            .padding(.top, style.marginTop ?? 0)
            .padding(.leading, style.marginLeading ?? 0)
            .padding(.bottom, style.marginBottom ?? 0)
            .padding(.trailing, style.marginTrailing ?? 0)
    }

    @ViewBuilder
    private var backgroundView: some View {
        if style.isGlass {
            glassBackground
        } else if let color = LayoutStyle.color(
            style.background, palette: environment.palette) {
            shape.fill(color.opacity(style.backgroundOpacity ?? 1))
        } else {
            Color.clear
        }
    }

    /// 液态玻璃：iOS 26 系统 glassEffect（regular/clear 两档），
    /// 旧系统磨砂模拟（ultraThinMaterial + tint 盖色）。
    @ViewBuilder
    private var glassBackground: some View {
        let tint = LayoutStyle.color(
            style.glassTint, palette: environment.palette)
            ?? environment.palette.glassTint
        if #available(iOS 26.0, *) {
            if style.glassVariant == "clear" {
                Color.clear.glassEffect(
                    .clear.tint(tint), in: shape)
            } else {
                Color.clear.glassEffect(
                    .regular.tint(tint), in: shape)
            }
        } else {
            shape.fill(.ultraThinMaterial)
                .overlay { shape.fill(tint) }
        }
    }

    @ViewBuilder
    private var borderOverlay: some View {
        let width = style.borderWidth
            ?? (style.borderColor.isEmpty ? 0 : 1)
        if width > 0 {
            shape.strokeBorder(
                LayoutStyle.color(
                    style.borderColor, palette: environment.palette)
                    ?? environment.palette.text.opacity(0.12),
                lineWidth: width)
        }
    }

    @ViewBuilder
    private var highlightOverlay: some View {
        if highlighted {
            // 编辑器预览：橙色虚线标当前组件。
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    Color.orange,
                    style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
        }
    }
}

/// width 百分比：按容器宽度换算（iOS 17+ containerRelativeFrame）。
struct LayoutPercentWidthModifier: ViewModifier {
    let percent: CGFloat?

    func body(content: Content) -> some View {
        if let percent {
            content.containerRelativeFrame(.horizontal) { length, _ in
                length * min(100, max(0, percent)) / 100
            }
        } else {
            content
        }
    }
}
