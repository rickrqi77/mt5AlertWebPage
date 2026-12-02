import SwiftUI
import WebKit
import CoreLocation

/// 谷歌地图画面（第三种画面模式，ren 2026-12-02 定）：与雅虎画面
/// 同一套路——常驻 WKWebView 装谷歌地图网页版，搜索地址、查路线、
/// 网页版导航都用谷歌自己的界面（伪装显示）。网页定位需要 app 层
/// 定位授权：第一次进入地图模式时申请（见 requestLocationIfNeeded，
/// Info.plist 里有用途说明），网页侧的定位请求只对谷歌域名放行
/// （见 MapsWebUIDelegate）。
@MainActor
final class MapsBrowserModel: ObservableObject {
    let webView: WKWebView
    private let locationManager = CLLocationManager()
    private let webUIDelegate = MapsWebUIDelegate()

    init() {
        webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        // iPhone Safari 的 UA：让谷歌返回手机版页面（与雅虎画面一致）。
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        webView.uiDelegate = webUIDelegate
        webView.load(URLRequest(url: URL(string: "https://www.google.co.jp/maps/")!))
    }

    /// 第一次进入地图模式时申请定位授权（还没问过才申请）：网页里
    /// 的定位/导航要先有 app 层授权。
    func requestLocationIfNeeded() {
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
    }

    /// 切走地图模式时收起键盘（窗口级，不收会盖到别的画面上）。
    func endEditing() {
        webView.window?.endEditing(true)
    }
}

/// 网页定位请求的放行判定：只对谷歌自家域名放行，其余拒绝。
private final class MapsWebUIDelegate: NSObject, WKUIDelegate {
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (Bool) -> Void) {
        decisionHandler(origin.host.contains("google."))
    }
}

/// 把地图状态里的 WKWebView 摆进 SwiftUI 层级。
struct MapsWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
