import SwiftUI
import WebKit

/// 雅虎日本首页内嵌网页（隐私画面用，ren 2026-12-01 定）。
/// 用 iPhone Safari 的 UA 打开 https://www.yahoo.co.jp/，让雅虎返回
/// 手机版首页；页面可滚动、可点链接，与真浏览器一致。视图常驻在
/// MainView 的最上层（非雅虎模式时隐形），切走切回不重新加载。
struct YahooWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        if let url = URL(string: "https://www.yahoo.co.jp/") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
