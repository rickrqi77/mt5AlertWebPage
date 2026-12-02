import SwiftUI
import WebKit

/// 收藏的一条网址（标题＋地址）。
struct BrowserBookmark: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var url: String
}

/// 雅虎隐私画面的浏览器状态（ren 2026-12-01 定）：持有常驻的
/// WKWebView（切走切回不重新加载），对外发布返回/前进可用性与当前
/// 网址；收藏存 UserDefaults、重启 app 还在。
@MainActor
final class YahooBrowserModel: ObservableObject {
    let webView: WKWebView
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var currentURL = "https://www.yahoo.co.jp/"
    /// 底部浏览器栏是否已收缩（ren 2026-12-01 晚定，仿 Safari）：网页
    /// 向下滚动时底栏收起只剩地址行，向上滚或回到顶部附近展开。
    @Published var barCollapsed = false
    /// 上一次的纵向滚动位置（算滚动方向用）。
    private var lastContentOffsetY: CGFloat = 0
    /// 网页字体大小（百分比，ren 2026-12-01 定）：地址栏右侧按钮调，
    /// 存 UserDefaults、重启还在；换页后新页面没有这个样式，每次
    /// 页面加载完都要重新套用。
    @Published var textSizePercent: Int = 100 {
        didSet {
            UserDefaults.standard.set(textSizePercent, forKey: Self.textSizeKey)
            applyTextSize()
        }
    }
    @Published var bookmarks: [BrowserBookmark] = [] {
        didSet { saveBookmarks() }
    }

    private var observations: [NSKeyValueObservation] = []
    private static let bookmarksKey = "yahooBrowserBookmarks"
    private static let textSizeKey = "yahooBrowserTextSizePercent"

    init() {
        webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        // iPhone Safari 的 UA：让各站点返回手机版页面。
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        // 广告屏蔽规则（异步编译/读取后挂上，见 installAdBlockRules）。
        Self.installAdBlockRules(on: webView)
        if let data = UserDefaults.standard.data(forKey: Self.bookmarksKey),
           let saved = try? JSONDecoder().decode([BrowserBookmark].self, from: data) {
            bookmarks = saved
        }
        if let savedSize = UserDefaults.standard.object(forKey: Self.textSizeKey) as? Int {
            textSizePercent = savedSize
        }
        observations = [
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, change in
                let value = change.newValue ?? false
                Task { @MainActor in self?.canGoBack = value }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, change in
                let value = change.newValue ?? false
                Task { @MainActor in self?.canGoForward = value }
            },
            webView.observe(\.url, options: [.new]) { [weak self] _, change in
                let value = change.newValue??.absoluteString
                Task { @MainActor in
                    if let value { self?.currentURL = value }
                }
            },
            // 页面加载完把字体大小套到新页面上（换页后样式丢失）。
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, change in
                guard change.newValue == false else { return }
                Task { @MainActor in self?.applyTextSize() }
            },
            // 底栏随滚动收缩（仿 Safari）：离开顶部后向下滚就收起，
            // 向上滚或回到顶部附近（<= 44）就展开；位移太小不处理，
            // 免得高频回调白白排队。
            webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, change in
                guard let y = change.newValue?.y else { return }
                Task { @MainActor in
                    guard let self else { return }
                    let dy = y - self.lastContentOffsetY
                    guard abs(dy) >= 1 else { return }
                    self.lastContentOffsetY = y
                    if y <= 44 {
                        self.barCollapsed = false
                    } else if dy > 3 {
                        self.barCollapsed = true
                    } else if dy < -3 {
                        self.barCollapsed = false
                    }
                }
            },
        ]
        webView.load(URLRequest(url: URL(string: "https://www.yahoo.co.jp/")!))
    }

    /// 地址栏平时显示的域名部分。
    var displayHost: String {
        URL(string: currentURL)?.host ?? currentURL
    }

    /// 打开地址栏输入：完整网址直接打开；像域名的补 https://；
    /// 其余当关键词走雅虎搜索（和真浏览器地址栏一个逻辑）。
    func openAddress(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let target: String
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            target = trimmed
        } else if !trimmed.contains(" "), trimmed.contains(".") {
            target = "https://" + trimmed
        } else {
            let q = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            target = "https://search.yahoo.co.jp/search?p=\(q)"
        }
        if let url = URL(string: target) {
            webView.load(URLRequest(url: url))
        }
    }

    /// 字体加减（地址栏右侧的加减按钮）：一下 5%，钳在 50%–200%。
    func adjustTextSize(by delta: Int) {
        textSizePercent = min(200, max(50, textSizePercent + delta))
    }

    /// 把字体大小套到当前页面：给根元素设 -webkit-text-size-adjust
    /// （Safari 的文字大小调整走的也是这个属性，多数站点都吃）。
    func applyTextSize() {
        webView.evaluateJavaScript("document.documentElement.style.webkitTextSizeAdjust = '\(textSizePercent)%';")
    }

    /// 收藏当前页（标题取网页标题，没取到就用域名）。
    func addCurrentBookmark() {
        guard let url = webView.url else { return }
        let title: String
        if let pageTitle = webView.title, !pageTitle.isEmpty {
            title = pageTitle
        } else {
            title = url.host ?? url.absoluteString
        }
        bookmarks.append(BrowserBookmark(title: title, url: url.absoluteString))
    }

    /// 切走雅虎模式时收起地址栏键盘（键盘是窗口级的，不收会盖到主画面上）。
    func endEditing() {
        webView.window?.endEditing(true)
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: Self.bookmarksKey)
        }
    }

    /// 广告屏蔽（ren 2026-12-02 定）：用 WebKit 的内容规则列表——
    /// 已知广告/追踪域名的请求直接拦下，再用 CSS 隐藏常见广告位。
    /// 规则编译一次存进系统仓库、跨启动复用；挂上时若还停在起始
    /// 页就静默重载一次（规则异步挂上，第一次加载可能已带着广告
    /// 发完请求；此时 app 还在解锁页后面，用户看不见这次重载）。
    /// 从雅虎自家域名直出的广告拦不住，只能靠 CSS 隐藏兜底。
    private static func installAdBlockRules(on webView: WKWebView) {
        let identifier = "goldalert.adblock.v1"
        guard let store = WKContentRuleListStore.default() else { return }
        store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
            if let list {
                attachAdBlockList(list, to: webView)
            } else {
                store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: adBlockRulesJSON) { compiled, _ in
                    if let compiled { attachAdBlockList(compiled, to: webView) }
                }
            }
        }
    }

    private static func attachAdBlockList(_ list: WKContentRuleList, to webView: WKWebView) {
        DispatchQueue.main.async {
            webView.configuration.userContentController.add(list)
            if webView.url?.absoluteString == "https://www.yahoo.co.jp/" {
                webView.reload()
            }
        }
    }

    /// 内容规则列表（JSON）：前半是按域名拦请求，后一条是 CSS
    /// 隐藏常见广告位（选择器从保守，只用广告专属标记）。
    private static let adBlockRulesJSON = #"""
    [
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?doubleclick\\.net/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?googlesyndication\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?googleadservices\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?adservice\\.google\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?google-analytics\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?googletagmanager\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?yads\\.yahoo\\.co\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?ads\\.yahoo\\.co\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?ad\\.yahoo\\.co\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?analytics\\.yahoo\\.co\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?amazon-adsystem\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?aax\\.amazon\\.co\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?scorecardresearch\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?outbrain\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?taboola\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?nend\\.net/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?i-mobile\\.co\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?fluct\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?geniee\\.co\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?microad\\.co\\.jp/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?amoad\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://([^/]+\\.)?ad-stir\\.com/"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": ".*"}, "action": {"type": "css-display-none", "selector": "ins.adsbygoogle, .adsbygoogle, iframe[id^='google_ads'], iframe[src*='doubleclick'], iframe[src*='googlesyndication'], [id^='div-gpt-ad'], div[data-google-query-id], [id*='yjad'], [class*='yjad']"}}
    ]
    """#
}

/// 把浏览器状态里的 WKWebView 摆进 SwiftUI 层级。
struct YahooWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// 地址栏输入框（UIKit 版）：SwiftUI 的 TextField 没法在点入时自动
/// 全选，这里用 UITextField 实现——点进去先换成完整网址并全选，
/// 直接打字就替换，不用先删（ren 2026-12-01 定，仿 Safari 地址栏）。
struct SelectAllTextField: UIViewRepresentable {
    @Binding var text: String
    /// 开始编辑时要显示的完整文字（完整网址）。
    var focusText: () -> String
    var onSubmit: () -> Void
    var onEditingChanged: (Bool) -> Void

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.keyboardType = .URL
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.returnKeyType = .go
        field.textAlignment = .center
        field.font = .systemFont(ofSize: 18)
        field.textColor = .white
        field.text = text
        return field
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        // 编辑中不回写，避免打断输入与全选状态。
        if !uiView.isFirstResponder, uiView.text != text {
            uiView.text = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        private let parent: SelectAllTextField
        init(_ parent: SelectAllTextField) { self.parent = parent }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            textField.text = parent.focusText()
            parent.text = textField.text ?? ""
            parent.onEditingChanged(true)
            // 全选要等一拍：等字段完成布局后再选（UIKit 的老规矩）。
            DispatchQueue.main.async { textField.selectAll(nil) }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            parent.onEditingChanged(false)
        }

        func textFieldDidChangeSelection(_ textField: UITextField) {
            parent.text = textField.text ?? ""
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onSubmit()
            textField.resignFirstResponder()
            return true
        }
    }
}
