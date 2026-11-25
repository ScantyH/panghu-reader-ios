import SwiftUI
import UIKit

struct CurlPage {
    /// 已经是排好版的富文本（段评气泡是附件），控制器直接显示，不再二次排版，
    /// 否则页内换行会和分页时不一致，底部正文被裁掉。
    let attributed: NSAttributedString
    /// 本页在纯文本里的起始偏移，用于进度上报。
    let start: Int
}

struct CurlPageConfig {
    var fontSize: Double
    var lineHeight: Double
    var paragraphSpacing: Double
    var firstLineIndent: Double
    var alignment: String
    var fontName: String
    var theme: ReaderTheme
    var textInsets: UIEdgeInsets = UIEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
    var title: String = ""
    var titleFontSize: Double = 24

    var font: UIFont {
        if !fontName.isEmpty, let custom = UIFont(name: fontName, size: fontSize) {
            return custom
        }
        return UIFont.systemFont(ofSize: fontSize)
    }

    var textColor: UIColor {
        UIColor(theme.text)
    }

    static func dpAttachment(count: Int, color: UIColor) -> NSAttributedString? {
        let label = "\(count)"
        let font = UIFont.systemFont(ofSize: 12, weight: .semibold)
        let textWidth = (label as NSString).size(withAttributes: [.font: font]).width
        let width = 38 + textWidth
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: 26))
        let image = renderer.image { _ in
            let rect = CGRect(x: 0, y: 0, width: width, height: 26)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 13)
            color.withAlphaComponent(0.10).setFill()
            path.fill()
            if let symbol = UIImage(systemName: "text.bubble")?.withTintColor(color.withAlphaComponent(0.65), renderingMode: .alwaysOriginal) {
                symbol.draw(in: CGRect(x: 9, y: 7, width: 12, height: 12))
            }
            (label as NSString).draw(
                at: CGPoint(x: 25, y: 6),
                withAttributes: [.font: font, .foregroundColor: color.withAlphaComponent(0.7)]
            )
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -6, width: width, height: 26)
        let attributed = NSMutableAttributedString(attachment: attachment)
        attributed.addAttribute(.link, value: "panghu-dp://\(count)", range: NSRange(location: 0, length: attributed.length))
        return attributed
    }

    /// 生成排版用的富文本，同时记录「富文本下标 → 纯文本下标」的映射。
    /// 段评气泡会被替换成附件，两者长度不同；分页和渲染必须共用这一份富文本，
    /// 否则用富文本下标去切纯文本会错位，每页底部会少一截字。
    func makeAttributed(_ text: String) -> (attributed: NSMutableAttributedString, plainMap: [Int]) {
        let nsText = text as NSString

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = max(0, fontSize * (lineHeight - 1))
        paragraph.paragraphSpacing = max(0, fontSize * paragraphSpacing)
        paragraph.alignment = alignment == "center" ? .center : .left
        paragraph.firstLineHeadIndent = max(0, firstLineIndent) * fontSize
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ]

        let output = NSMutableAttributedString()
        var plainMap: [Int] = []

        func appendPlain(_ range: NSRange) {
            guard range.length > 0 else { return }
            output.append(NSAttributedString(string: nsText.substring(with: range), attributes: baseAttributes))
            for offset in 0..<range.length {
                plainMap.append(range.location + offset)
            }
        }

        var cursor = 0
        if let regex = try? NSRegularExpression(pattern: "💬(\\d+)") {
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
            for match in matches {
                let matchRange = match.range
                appendPlain(NSRange(location: cursor, length: matchRange.location - cursor))
                let count = Int(nsText.substring(with: match.range(at: 1))) ?? 0
                if let attachment = Self.dpAttachment(count: count, color: textColor) {
                    output.append(attachment)
                    plainMap.append(matchRange.location)
                } else {
                    appendPlain(matchRange)
                }
                cursor = matchRange.location + matchRange.length
            }
        }
        appendPlain(NSRange(location: cursor, length: nsText.length - cursor))
        plainMap.append(nsText.length)

        if !title.isEmpty, text.hasPrefix(title) {
            let titleParagraph = NSMutableParagraphStyle()
            titleParagraph.lineSpacing = 6
            titleParagraph.paragraphSpacing = max(10, fontSize * 0.8)
            titleParagraph.alignment = alignment == "center" ? .center : .left
            let range = (output.string as NSString).range(of: title)
            if range.location != NSNotFound {
                output.addAttributes([
                    .font: UIFont.boldSystemFont(ofSize: titleFontSize),
                    .paragraphStyle: titleParagraph,
                ], range: range)
            }
        }
        return (output, plainMap)
    }
}

/// TextKit 分页：按行高把整章切成页，供 UIPageViewController 做真实卷页。
/// 分页和渲染共用同一份富文本；续页首行会去掉首行缩进，避免多折一行把末行挤出屏幕。
enum CurlPaginator {
    static func paginate(text: String, size: CGSize, config: CurlPageConfig) -> [CurlPage] {
        guard size.width > 40, size.height > 80, !text.isEmpty else { return [] }
        let (attributed, plainMap) = config.makeAttributed(text)
        let storage = NSTextStorage(attributedString: attributed)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)

        let nsAttributed = attributed.string as NSString
        let isParagraphStart: (Int) -> Bool = { index in
            guard index > 0, index <= nsAttributed.length else { return true }
            return nsAttributed.substring(with: NSRange(location: index - 1, length: 1)) == "\n"
        }

        let totalLength = attributed.length
        let fallback = { makePage(attributed: attributed, plainMap: plainMap, from: 0, to: totalLength) }

        let glyphCount = layout.numberOfGlyphs
        guard glyphCount > 0 else { return [fallback()] }

        var pages: [CurlPage] = []
        var pageStart = 0
        var pageTop: CGFloat = 0
        var started = false
        let limit = size.height - 0.5

        layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: glyphCount)) { rect, _, _, glyphRange, _ in
            if !started {
                started = true
                pageTop = rect.minY
            }
            let bottom = rect.maxY - pageTop
            if bottom > limit {
                let charRange = layout.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                if charRange.location > pageStart {
                    pages.append(makePage(
                        attributed: attributed,
                        plainMap: plainMap,
                        from: pageStart,
                        to: charRange.location,
                        startsParagraph: isParagraphStart(pageStart)
                    ))
                    pageStart = charRange.location
                    pageTop = rect.minY
                }
            }
        }
        if pageStart < totalLength {
            pages.append(makePage(
                attributed: attributed,
                plainMap: plainMap,
                from: pageStart,
                to: totalLength,
                startsParagraph: isParagraphStart(pageStart)
            ))
        }
        return pages.isEmpty ? [fallback()] : pages
    }

    private static func makePage(
        attributed: NSAttributedString,
        plainMap: [Int],
        from start: Int,
        to end: Int,
        startsParagraph: Bool = true
    ) -> CurlPage {
        let safeStart = max(0, min(start, attributed.length))
        let safeEnd = max(safeStart, min(end, attributed.length))
        let slice = NSMutableAttributedString(attributedString: attributed.attributedSubstring(
            from: NSRange(location: safeStart, length: safeEnd - safeStart)
        ))
        if !startsParagraph, slice.length > 0 {
            clearFirstLineIndent(slice)
        }
        let plainStart = plainMap.indices.contains(safeStart) ? plainMap[safeStart] : 0
        return CurlPage(attributed: slice, start: plainStart)
    }

    /// 续页第一行不是段落开头：把首行缩进清零，让它的换行和整章排版时完全一致。
    private static func clearFirstLineIndent(_ string: NSMutableAttributedString) {
        let ns = string.string as NSString
        let newline = ns.range(of: "\n")
        let length = newline.location == NSNotFound ? string.length : newline.location
        guard length > 0 else { return }
        let range = NSRange(location: 0, length: length)
        var updates: [(NSRange, NSMutableParagraphStyle)] = []
        string.enumerateAttribute(.paragraphStyle, in: range, options: []) { value, attrRange, _ in
            guard let style = value as? NSParagraphStyle,
                  let copy = style.mutableCopy() as? NSMutableParagraphStyle else { return }
            copy.firstLineHeadIndent = 0
            updates.append((attrRange, copy))
        }
        for (attrRange, style) in updates {
            string.addAttribute(.paragraphStyle, value: style, range: attrRange)
        }
    }
}

/// 仿真翻页：系统 UIPageViewController 的 pageCurl，手指拖动时纸张跟手卷起。
struct CurlPagerView: UIViewControllerRepresentable {
    let pages: [CurlPage]
    @Binding var currentIndex: Int
    let config: CurlPageConfig
    let onPageChanged: (Int, Int) -> Void
    let onBoundary: (Bool) -> Void
    let onCenterTap: () -> Void
    let onDpTap: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: [.spineLocation: UIPageViewController.SpineLocation.min.rawValue]
        )
        controller.isDoubleSided = false
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.view.backgroundColor = UIColor(config.theme.background)
        context.coordinator.controller = controller
        context.coordinator.rebuild(pages: pages, current: currentIndex)
        return controller
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.pageCount != pages.count {
            context.coordinator.rebuild(pages: pages, current: currentIndex)
            return
        }
        context.coordinator.sync(to: currentIndex, animated: false)
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: CurlPagerView
        weak var controller: UIPageViewController?
        private var pageList: [CurlPage] = []
        private var pageControllers: [Int: CurlPageController] = [:]
        private var current = 0
        private var turning = false

        var pageCount: Int { pageList.count }

        init(_ parent: CurlPagerView) {
            self.parent = parent
        }

        func rebuild(pages: [CurlPage], current: Int) {
            pageList = pages
            pageControllers.removeAll()
            guard let controller, !pages.isEmpty else { return }
            let index = min(max(0, current), pages.count - 1)
            self.current = index
            let vc = pageController(for: index)
            controller.setViewControllers([vc], direction: .forward, animated: false)
        }

        func sync(to index: Int, animated: Bool) {
            guard !turning, !pageList.isEmpty, index != current else { return }
            let target = min(max(0, index), pageList.count - 1)
            let direction: UIPageViewController.NavigationDirection = target > current ? .forward : .reverse
            turning = true
            controller?.setViewControllers([pageController(for: target)], direction: direction, animated: animated) { [weak self] _ in
                guard let self else { return }
                self.current = target
                self.turning = false
            }
        }

        private func pageController(for index: Int) -> CurlPageController {
            if let existing = pageControllers[index] { return existing }
            let vc = CurlPageController(page: pageList[index], config: parent.config)
            vc.onDpTap = parent.onDpTap
            vc.onTap = { [weak self] x in
                guard let self else { return }
                let width = self.controller?.view.bounds.width ?? 1
                if x < width * 0.3 {
                    if self.current > 0 { self.go(to: self.current - 1) }
                    else { self.parent.onBoundary(false) }
                } else if x > width * 0.7 {
                    if self.current + 1 < self.pageList.count { self.go(to: self.current + 1) }
                    else { self.parent.onBoundary(true) }
                } else {
                    self.parent.onCenterTap()
                }
            }
            pageControllers[index] = vc
            return vc
        }

        private func go(to index: Int) {
            guard !pageList.isEmpty else { return }
            let target = min(max(0, index), pageList.count - 1)
            guard target != current else { return }
            let direction: UIPageViewController.NavigationDirection = target > current ? .forward : .reverse
            turning = true
            controller?.setViewControllers([pageController(for: target)], direction: direction, animated: true) { [weak self] _ in
                guard let self else { return }
                self.current = target
                self.turning = false
                self.parent.currentIndex = target
                self.parent.onPageChanged(target, self.pageList[target].start)
            }
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let vc = viewController as? CurlPageController,
                  let index = pageList.firstIndex(where: { $0.start == vc.page.start }),
                  index > 0 else { return nil }
            return pageController(for: index - 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let vc = viewController as? CurlPageController,
                  let index = pageList.firstIndex(where: { $0.start == vc.page.start }),
                  index + 1 < pageList.count else { return nil }
            return pageController(for: index + 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed,
                  let vc = pageViewController.viewControllers?.first as? CurlPageController,
                  let index = pageList.firstIndex(where: { $0.start == vc.page.start }) else { return }
            current = index
            parent.currentIndex = index
            parent.onPageChanged(index, pageList[index].start)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            spineLocationFor orientation: UIInterfaceOrientation
        ) -> UIPageViewController.SpineLocation {
            .min
        }
    }
}

private final class CurlPageController: UIViewController {
    let page: CurlPage
    private let config: CurlPageConfig
    private let textView = UITextView()
    var onTap: ((CGFloat) -> Void)?
    var onDpTap: ((Int) -> Void)?

    init(page: CurlPage, config: CurlPageConfig) {
        self.page = page
        self.config = config
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(config.theme.background)
        textView.isEditable = false
        textView.isSelectable = true
        textView.delegate = self
        textView.isScrollEnabled = false
        textView.contentInsetAdjustmentBehavior = .never
        textView.adjustsFontForContentSizeCategory = false
        textView.insetsLayoutMarginsFromSafeArea = false
        additionalSafeAreaInsets = .zero
        edgesForExtendedLayout = .all
        view.insetsLayoutMarginsFromSafeArea = false
        textView.backgroundColor = .clear
        textView.textContainerInset = config.textInsets
        textView.textContainer.lineFragmentPadding = 0
        textView.attributedText = page.attributed
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        // 点在段评链接上时交给 UITextViewDelegate，不再触发中间的显隐菜单。
        let point = recognizer.location(in: textView)
        if let position = textView.closestPosition(to: point) {
            let index = textView.offset(from: textView.beginningOfDocument, to: position)
            if index < textView.attributedText.length,
               textView.attributedText.attribute(.link, at: index, effectiveRange: nil) != nil {
                return
            }
        }
        let x = recognizer.location(in: view).x
        onTap?(x)
    }
}

extension CurlPageController: UITextViewDelegate {
    func textView(
        _ textView: UITextView,
        shouldInteractWith URL: URL,
        in characterRange: NSRange,
        interaction: UITextItemInteraction
    ) -> Bool {
        if URL.scheme == "panghu-dp", let count = Int(URL.host ?? "") {
            onDpTap?(count)
            return false
        }
        return true
    }
}

extension CurlPageController: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}
