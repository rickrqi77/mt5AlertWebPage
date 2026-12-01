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
    @Published var bookmarks: [BrowserBookmark] = [] {
        didSet { saveBookmarks() }
    }

    private var observations: [NSKeyValueObservation] = []
    private static let bookmarksKey = "yahooBrowserBookmarks"

    init() {
        webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        // iPhone Safari 的 UA：让各站点返回手机版页面。
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        if let data = UserDefaults.standard.data(forKey: Self.bookmarksKey),
           let saved = try? JSONDecoder().decode([BrowserBookmark].self, from: data) {
            bookmarks = saved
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

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: Self.bookmarksKey)
        }
    }
}

/// 把浏览器状态里的 WKWebView 摆进 SwiftUI 层级。
struct YahooWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
