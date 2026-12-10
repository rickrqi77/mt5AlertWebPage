import SwiftUI

struct MainView: View {
    @EnvironmentObject private var model: AppViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @StateObject private var liquidation = LiquidationViewModel()
    @State private var confirmSaveEmpty = false
    /// 点最终价弹出的明细页（公式各项可看可改）。
    @State private var showLiquidationDetail = false
    /// 价格推演表（ren 2026-12-02 定）：双击实时价右侧/右上角热区
    /// 打开；锚点在打开那一刻定格，间隔固定 1、不参照提醒的间隔
    /// 设置（见 openPriceTable）。
    @State private var showPriceTable = false
    @State private var priceTableAnchor: Double = 0
    @State private var priceTableStep: Double = 1
    /// 提醒行中间一列同时显示盈亏（上）与剩余资金（下）（ren 2026-11-29
    /// 改定，取代构建 66/67 的切换按钮与 showRemainingFunds 记忆）。
    /// 提醒列表为一整列连续滚动（构建 75，ren 2026-11-30 改定，取代
    /// 构建 70 的手势分页）。
    /// 画面三态（ren 2026-12-02 晚续定）：普通 | 网页（雅虎浏览器）
    /// | 谷歌地图，并排成横带、顺序固定。切换靠双指横滑（任意
    /// 位置，见文件末尾的 TwoFingerSwipeInstaller；单指滑动留给
    /// 列表与网页滚动）：拖动时整带跟着手指走；抬手时位移超过
    /// 60 点就沿拖动方向落到相邻页（左滑下一页、右滑上一页，
    /// 到头无相邻页则弹回），否则弹回本页。网页/地图上的价格
    /// 胶囊双击是保底出口（直接回普通）。模式不记忆，重启 app
    /// 后回到普通。（两态时代「不分方向都能切」是因为只有一页
    /// 邻居，三态起方向决定去哪一页。）
    private enum ScreenMode: Int {
        case normal = 0, yahoo = 1, maps = 2
    }
    @State private var screenMode: ScreenMode = .normal
    /// 两页的横向位移（当前页的 x 偏移）：拖动中就是手指位移，静止
    /// 时为 0；切页动画把它推到 ±屏宽，动画完了再翻模式、归零
    /// （视觉上无跳变）。另一页的位置由它推导（见 body）。
    @State private var pageOffset: CGFloat = 0
    /// 切页动画的代次（防过期的动画完成回调误翻模式）。
    @State private var pageAnimID = 0

    /// 切到指定页：整带滑过去（可跨页，如地图上胶囊双击直接回
    /// 普通会从雅虎上方掠过），动画完了再翻模式、归零（视觉无
    /// 跳变）。pageAnimID 防过期的完成回调误翻模式。
    private func goToMode(_ target: ScreenMode, width: CGFloat) {
        guard target != screenMode else { return }
        pageAnimID += 1
        let id = pageAnimID
        let delta = CGFloat(screenMode.rawValue - target.rawValue) * width
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9), completionCriteria: .logicallyComplete) {
            pageOffset = delta
        } completion: {
            guard pageAnimID == id else { return }
            screenMode = target
            pageOffset = 0
        }
    }

    /// 双指横滑抬手：位移超过 60 点沿拖动方向切到相邻页（左滑
    /// 下一页、右滑上一页），到头或没过门槛就弹回本页。
    private func endPageDrag(translationX: CGFloat, width: CGFloat) {
        guard abs(translationX) > 60,
              let target = ScreenMode(rawValue: screenMode.rawValue + (translationX < 0 ? 1 : -1)) else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { pageOffset = 0 }
            return
        }
        goToMode(target, width: width)
    }

    /// 拖动中整带的位移：手指位移直接用；往没有相邻页的方向拖
    /// （第一页右滑/最后一页左滑）只给四分之一的橡皮筋位移。
    private func dragOffset(_ translation: CGFloat, width: CGFloat) -> CGFloat {
        let atFirst = screenMode == .normal && translation > 0
        let atLast = screenMode == .maps && translation < 0
        let raw = (atFirst || atLast) ? translation * 0.25 : translation
        return min(width, max(-width, raw))
    }

    /// 某页在横带里的 x 位置：（页序 − 当前页序）× 屏宽 + 拖动
    /// 位移。静止时当前页落位、其余页停在屏幕外。
    private func pageX(_ mode: ScreenMode, width: CGFloat) -> CGFloat {
        CGFloat(mode.rawValue - screenMode.rawValue) * width + pageOffset
    }

    /// 雅虎浏览器的网页状态（返回/前进可用性、当前网址、收藏列表）。
    @StateObject private var browser = YahooBrowserModel()
    /// 谷歌地图的网页状态（常驻 WKWebView，见 MapsWebView.swift）。
    @StateObject private var mapsBrowser = MapsBrowserModel()
    /// 收藏列表弹层开关。
    @State private var showBookmarks = false
    /// 地址栏正在显示/编辑的文字（不编辑时显示当前网址的域名）。
    @State private var addressText = ""
    /// 地址栏是否正在编辑（编辑时不把域名回填进输入框）。
    @State private var addressEditing = false

    var body: some View {
        // 三页并排成横带（普通 | 雅虎 | 地图），每页位置由 pageX
        // 推导：拖动时整带贴手指走，静止时当前页落位、其余页停
        // 在屏幕外。模式切换的双指横滑识别器挂在窗口根视图上
        // （见 TwoFingerSwipeInstaller），网页上方也收得到。
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                mainContent
                    .offset(x: pageX(.normal, width: w))
                yahooLayer(width: w)
                    .offset(x: pageX(.yahoo, width: w))
                mapsLayer(width: w)
                    .offset(x: pageX(.maps, width: w))
            }
            .contentShape(Rectangle())
            .background(TwoFingerSwipeInstaller(
                onDrag: { pageOffset = dragOffset($0, width: w) },
                onEnd: { endPageDrag(translationX: $0, width: w) }
            ))
            .sheet(isPresented: $showBookmarks) { bookmarksSheet }
            .onChange(of: screenMode) { _, mode in
                if mode != .yahoo { browser.endEditing() }
                if mode != .maps { mapsBrowser.endEditing() }
                if mode == .maps { mapsBrowser.requestLocationIfNeeded() }
            }
        }
    }

    /// 主画面：无滚动、整屏紧凑排版一屏装下。
    private var mainContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            priceHero
            // 提醒区域在上、按钮区（间隔设定/保存/取消/设定）在最底部——两者对调（ren 23:10）。
            alertsPanel
            toolbarRow
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // 整屏都是命中区：画面空白处也算主画面的一部分（点按类手势
        // 的落点判定用）。模式切换的双指横滑挂在窗口根视图上，不靠它。
        .contentShape(Rectangle())
        // 截图解析只在打开画面、或从别处切换回 app 时各做一次：
        // 取最新截图解析；其他时候不取不解析（ren 2026-11-19 改定，
        // 持续识别已取消）。找不到/图不对静默。
        .task {
            await liquidation.autoCalculateFromLatestScreenshot()
            // 识别后按最新持仓方向自动重分类提醒的主/副标记
            // （ren 2026-12-03 定，见 AppViewModel）。
            await model.reclassifyAlertsAfterRecognition()
            // 日元模式下每行盈亏数字要用美日实时汇率，打开画面时先刷一次。
            if liquidation.mode == .jpy { await liquidation.refreshUSDJPYRate() }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                // 回到前台：价格循环重启并立刻先取一次价刷新显示，
                // 不等间隔（ren 2026-11-19 要求，手机/手表同口径）；
                // 截图也在这时取最新一张解析一次。
                model.onAppear()
                Task {
                    await liquidation.autoCalculateFromLatestScreenshot()
                    await model.reclassifyAlertsAfterRecognition()
                    if liquidation.mode == .jpy { await liquidation.refreshUSDJPYRate() }
                }
            }
        }
        // 切到日元模式时补刷一次汇率（切模式重算最终价已带回汇率时则以那次为准，
        // 这里主要兜底没有持仓数据可重算的情况）。
        .onChange(of: liquidation.mode) { _, newMode in
            if newMode == .jpy {
                Task { await liquidation.refreshUSDJPYRate() }
            }
        }
        .sheet(isPresented: $showLiquidationDetail) {
            LiquidationDetailView(liquidation: liquidation)
        }
        .sheet(isPresented: $showPriceTable) {
            PriceTableView(anchor: priceTableAnchor, step: priceTableStep, liquidation: liquidation)
        }
        .confirmationDialog(
            "没有点「触发」的价格，EA 不会提醒。仍要保存吗？",
            isPresented: $confirmSaveEmpty,
            titleVisibility: .visible
        ) {
            Button("仍要保存") {
                Task { await model.saveAlerts() }
            }
            Button("取消", role: .cancel) {}
        }
    }

    /// 悬浮价只显示价格的末段：整数末两位＋小数两位（ren 2026-12-01
    /// 定，如 3074.22 显示「74.22」）：完整价格太显眼，这样像网页
    /// 自己的角标，旁边人看不出是什么；整数补零到两位（3700.5 显示
    /// 「00.50」）。按总分四舍五入算，避免浮点截断把分算少一位。
    private var pillPriceText: String {
        let cents = Int((model.displayPrice * 100).rounded())
        return String(format: "%02d.%02d", (cents / 100) % 100, cents % 100)
    }

    /// 雅虎网页画面（ren 2026-12-01 定、同日晚改成浏览器形态）：整屏
    /// 网页（雅虎日本首页起步），实时价格末段悬浮左上角；底部是浏览器
    /// 操作条（返回/前进、地址栏、收藏星、收藏列表）。网页常驻不
    /// 销毁，切走切回不重新加载；非网页模式时整层停在屏幕外
    /// （位移在 body 里给），且不接触摸。
    /// 模式切换靠双指横滑；价格胶囊双击是保底出口（切回普通）。
    private func yahooLayer(width: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            ZStack(alignment: .topLeading) {
                YahooWebView(webView: browser.webView)
                Text(pillPriceText)
                    // 字号 17→19（ren 2026-12-02 续定：大一点点）。
                    .font(.system(size: 19, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .padding(.top, 10)
                    .padding(.leading, 12)
                    .onTapGesture(count: 2) { goToMode(.normal, width: width) }
            }
            browserBar
        }
        .allowsHitTesting(screenMode == .yahoo)
    }

    /// 谷歌地图画面（ren 2026-12-02 定，第三种画面模式）：整屏
    /// 谷歌地图网页版，搜索/路线/导航都用谷歌自己的界面；实时
    /// 价格末段悬浮左上角（位置比雅虎胶囊低，避开顶部搜索栏）。
    /// 网页常驻不销毁，切走切回不重新加载；非地图模式时整层
    /// 停在屏幕外且不接触摸。胶囊双击回普通（保底出口）。
    private func mapsLayer(width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            MapsWebView(webView: mapsBrowser.webView)
            Text(pillPriceText)
                .font(.system(size: 19, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.55), in: Capsule())
                .padding(.top, 112)
                .padding(.leading, 12)
                .onTapGesture(count: 2) { goToMode(.normal, width: width) }
        }
        .allowsHitTesting(screenMode == .maps)
    }

    /// 底部浏览器操作区（ren 2026-12-01 定，仿 Safari 两排式悬浮卡片）：
    /// 上排地址栏（胶囊形，点入显示完整网址并自动全选、直接
    /// 打字替换；输域名自动补 https://、输关键词走雅虎搜索），地址栏
    /// 右边是网页字体加减按钮（一下 5%）；下排
    /// 五个按钮等距排开：返回/前进（不可用时变灰禁用）/收藏星（当前
    /// 页已收藏时实心）/收藏列表/回雅虎首页。整块悬浮在网页底部。
    /// 随滚动收缩（ren 2026-12-01 晚续定，仿 Safari）：网页向下滚时
    /// 下排按钮收起、地址行变矮，整块只剩一条瘦地址栏；向上滚或回到
    /// 顶部附近恢复两排（状态在 YahooBrowserModel.barCollapsed）。
    private var browserBar: some View {
        VStack(spacing: browser.barCollapsed ? 0 : 12) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    SelectAllTextField(
                        text: $addressText,
                        focusText: { browser.currentURL },
                        onSubmit: { browser.openAddress(addressText) },
                        onEditingChanged: { editing in
                            addressEditing = editing
                            if !editing { addressText = browser.displayHost }
                        }
                    )
                    .frame(height: browser.barCollapsed ? 34 : 42)
                    // 右侧留一个与左侧图标等宽的空位，让文字视觉居中。
                    Color.clear.frame(width: 13, height: 1)
                }
                .padding(.horizontal, 14)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 21))

                // 地址栏右侧的网页字体加减按钮（ren 2026-12-01 定）：
                // 一下 5%，范围 50%–200%，点完弹提示报当前百分比；
                // 选择会存下来、换页自动重套（YahooBrowserModel）。
                HStack(spacing: 6) {
                    fontSizeButton("minus", delta: -5, disabled: browser.textSizePercent <= 50)
                    fontSizeButton("plus", delta: 5, disabled: browser.textSizePercent >= 200)
                }
            }

            if !browser.barCollapsed {
                HStack {
                    browserBarButton("chevron.left", size: 21, dimmed: !browser.canGoBack) {
                        browser.webView.goBack()
                    }
                    .disabled(!browser.canGoBack)
                    Spacer()
                    browserBarButton("chevron.right", size: 21, dimmed: !browser.canGoForward) {
                        browser.webView.goForward()
                    }
                    .disabled(!browser.canGoForward)
                    Spacer()
                    browserBarButton(browser.bookmarks.contains { $0.url == browser.currentURL } ? "star.fill" : "star", size: 20) {
                        toggleBookmark()
                    }
                    Spacer()
                    browserBarButton("book", size: 20) {
                        showBookmarks = true
                    }
                    Spacer()
                    browserBarButton("house", size: 20) {
                        browser.openAddress("https://www.yahoo.co.jp/")
                    }
                }
                .padding(.horizontal, 8)
                .transition(.opacity)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, browser.barCollapsed ? 8 : 12)
        .padding(.bottom, browser.barCollapsed ? 10 : 14)
        .background(Color(white: 0.16).opacity(0.96), in: RoundedRectangle(cornerRadius: 26))
        .animation(.easeInOut(duration: 0.25), value: browser.barCollapsed)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .onAppear { addressText = browser.displayHost }
        .onChange(of: browser.currentURL) { _, _ in
            if !addressEditing { addressText = browser.displayHost }
        }
    }

    /// 字体加减按钮（地址栏右侧、与地址栏同高的胶囊）：点一下按 5%
    /// 调网页字体，点完用全局提示报当前百分比；到上下限时压暗禁用。
    private func fontSizeButton(_ systemImage: String, delta: Int, disabled: Bool) -> some View {
        Button {
            browser.adjustTextSize(by: delta)
            model.showToast("字体 \(browser.textSizePercent)%", error: false)
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(disabled ? Color.white.opacity(0.3) : Color.white)
                .frame(width: 40, height: browser.barCollapsed ? 34 : 42)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 21))
        }
        .disabled(disabled)
    }

    /// 操作区下排的图标按钮（统一样式；dimmed 时压暗表示不可用）。
    private func browserBarButton(_ systemImage: String, size: CGFloat, dimmed: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size))
                .foregroundStyle(dimmed ? Color.white.opacity(0.3) : Color.white)
                .frame(width: 44, height: 40)
        }
        .buttonStyle(.plain)
    }

    /// 点收藏星：已收藏过就提示，没收藏就存当前页并提示。
    private func toggleBookmark() {
        if browser.bookmarks.contains(where: { $0.url == browser.currentURL }) {
            model.showToast("已在收藏里", error: false)
        } else {
            browser.addCurrentBookmark()
            model.showToast("已收藏", error: false)
        }
    }

    /// 收藏列表弹层：点一条打开该网址，左滑删除。
    private var bookmarksSheet: some View {
        NavigationStack {
            List {
                if browser.bookmarks.isEmpty {
                    Text("还没有收藏。在浏览器底栏点星星可以收藏当前页。")
                        .foregroundStyle(.secondary)
                }
                ForEach(browser.bookmarks) { item in
                    Button {
                        browser.openAddress(item.url)
                        showBookmarks = false
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text(item.url)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { browser.bookmarks.remove(atOffsets: $0) }
            }
            .navigationTitle("收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showBookmarks = false }
                }
            }
        }
        .tint(.white)
        .presentationDetents([.medium, .large])
    }

    /// EA 同步间隔菜单行的当前值文本（目标值优先，未知显示 --）。
    private var eaSyncIntervalLabel: String {
        switch model.eaDesiredSyncSeconds ?? model.eaSyncSeconds {
        case 3:
            return "3 秒"
        case 3600:
            return "3600 秒（省电）"
        default:
            return "--"
        }
    }

    private var header: some View {
        HStack {
            // 点左上「提醒事项」弹出菜单（ren 2026-12-09 简化定版）：
            // 模式、实时来源、EA 同步间隔、通知通道各只占一行，行上
            // 显示当前值，点一下就切到另一个；外加暂停/恢复提醒。
            // 设定都会记住，下次打开画面默认沿用。
            Menu {
                Button {
                    let next: LiquidationMode = liquidation.mode == .jpy ? .usd : .jpy
                    Task { await liquidation.switchMode(next) }
                } label: {
                    Label("模式：\(liquidation.mode == .jpy ? "日元" : "美元")", systemImage: "arrow.left.arrow.right")
                }
                Button {
                    model.setPriceSource(model.priceSource == .ea ? .swiss : .ea)
                } label: {
                    Label("实时来源：\(model.priceSource.rawValue)", systemImage: "arrow.left.arrow.right")
                }
                // EA 同步间隔：点一下在 3 秒与 3600 秒（省电）之间
                // 切换；显示跟目标值走（没设过时跟 EA 上报的实际
                // 值），未知时点按先设回 3 秒。与底部价格「间隔
                // 设定」（网格步长）是两回事。
                Button {
                    let cur = model.eaDesiredSyncSeconds ?? model.eaSyncSeconds
                    Task { await model.setEaSyncInterval(cur == 3 ? 3600 : 3) }
                } label: {
                    Label("间隔：\(eaSyncIntervalLabel)", systemImage: "arrow.left.arrow.right")
                }
                // 通知通道（ren 2026-12-10 定，二选一）：点一下在
                // Telegram 与 Bark 之间切换。Bark 通道时 EA 不发
                // Telegram、服务器在触发时转发 Bark（国内可用）；
                // 分流/全部的方式在两个通道里都照常生效。
                Button {
                    Task { await model.setUseBark(!model.useBark) }
                } label: {
                    Label("通知通道：\(model.useBark ? "Bark" : "Telegram")", systemImage: "arrow.left.arrow.right")
                }
                // 通知方式已按 ren 2026-12-07 要求从菜单删除：
                // 改为在「提醒价格」标题行右侧空白区滑动统一切换
                // （全部通知 ⇄ 分流通知），见 alertsPanel。
                // 暂停/恢复提醒：原画面右上按钮移到这里（ren 2026-10-28）。
                Section {
                    Button {
                        Task { await model.togglePause() }
                    } label: {
                        Label(
                            model.alertsPaused ? "恢复提醒" : "暂停提醒",
                            systemImage: model.alertsPaused ? "play.fill" : "pause.fill"
                        )
                    }
                    .disabled(model.busy)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "bell.badge.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(Color.appAccentText)
                    Text("提醒事项")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(Color.appAccentText)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("点按打开菜单，可切换模式、实时来源、同步间隔与通知通道")

            Spacer()
            // 右上角不放「退出」按钮（ren 21:54 要求去掉）；退出登录逻辑本身保留，
            // Token 失效时仍会自动回到解锁画面。
            // 右上角透明热区：双击打开价格推演表（ren 2026-12-02 定）。
            // 原「跳 XAU app」（2026-10-31 定，初为双击、后改单击）就此
            // 废止。不显示任何东西。
            Color.clear
                .frame(width: 72, height: 36)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { openPriceTable() }
                .accessibilityHidden(true)
        }
    }

    /// 打开价格推演表：锚点 = 这一刻显示价的整数部分（与提醒网格
    /// 起点同口径）、间隔 = 当前间隔，都在打开时定格，免得实时价
    /// 跳动或中途改间隔时整表重排（ren 2026-12-02 定）。
    private func openPriceTable() {
        priceTableAnchor = model.displayPrice.rounded(.down)
        // 间隔不参照设置，全部按 1 逐档推演（ren 2026-12-02 定）。
        priceTableStep = 1
        showPriceTable = true
    }

    /// 点实时价格数字：用 metatrader5 scheme 把 MetaTrader 5 拉到前台
    /// （ren 2026-10-31 定；最终价画面改由点平均价/最终价行打开）。
    /// 打不开（未安装）时弹提示，不假装成功。
    private func openMT5App() {
        guard let url = URL(string: "metatrader5://") else { return }
        openURL(url) { accepted in
            if !accepted {
                model.showToast("打不开 MetaTrader 5（未安装）", error: true)
            }
        }
    }

    private var priceHero: some View {
        VStack(spacing: 3) {
            // 不再单独占一行显示 XAUUSD：只剩价格行，接通状态点（绿/红）放在价格右边。
            // 价格按所选来源显示（EA 推送价或 Swiss 报价）。点实时价跳转到
            // MetaTrader 5（ren 2026-10-31 改定，取代 2026-10-28 的「点实时价
            // 弹最终价画面」；最终价画面只从下方平均价/最终价行打开）。
            ZStack {
                // 实时价格只按数字本身居中（圆点不参与居中计算）：
                // Text 作为 ZStack 直接子视图被居中，圆点用 overlay 贴在数字
                // 右边缘再往右一点的位置。
                Text(format(model.displayPrice))
                    .font(.system(size: 32, weight: .bold).monospacedDigit())
                    .foregroundStyle(Color.primary)
                    .contentShape(Rectangle())
                    .onTapGesture { openMT5App() }
                    .overlay(alignment: .trailing) {
                        Circle()
                            .fill(model.eaOnline
                                  ? Color(red: 0.3, green: 0.75, blue: 0.45)
                                  : Color(red: 0.9, green: 0.3, blue: 0.28))
                            .frame(width: 9, height: 9)
                            .offset(x: 22)
                            .accessibilityLabel(model.eaOnline ? "EA 在线" : "EA 离线")
                    }
                // 暂停按钮已从画面去掉，改到左上角「提醒事项」菜单里（ren 2026-10-28）。
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            // 双击价格行打开价格推演表（ren 2026-12-02 定）：手势挂
            // 在整行上，数字左/右的空白处都收得到；点价格数字本身
            // 仍是跳 MT5（子视图手势优先），不变。
            .onTapGesture(count: 2) { openPriceTable() }

            // 平均价与最终价在同一行左右显示、中间一条竖线隔开（ren 2026-10-28）：
            // 左边平均价、右边最终价，两者同色（appAccentText 蓝；平均价两位小数，还没有持仓数据显示 --），最终价
            //（强调蓝，计算结果最后一步的值；从未计算成功过显示 0，成功过则显示
            // 上次结果，读到新图算成功才刷新）。整行可点，弹出最终价明细页
            //（ren 2026-10-31 起最终价画面只从这一行打开，实时价改跳 MT5）。
            HStack(spacing: 14) {
                Text(averagePriceText)
                    .font(.system(size: 24, weight: .bold).monospacedDigit())
                    .foregroundStyle(Color.appAccentText)
                Rectangle()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: 1, height: 22)
                Text(formatFinalPrice(liquidation.displayedLiquidationPrice))
                    .font(.system(size: 24, weight: .bold).monospacedDigit())
                    .foregroundStyle(Color.appAccentText)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .onTapGesture { showLiquidationDetail = true }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
    }

    /// 间隔设定（下拉选间隔）+ 保存 + 取消（全取消）+ 设定（全设定）：
    /// 一行四等分、全部等宽（ren 2026-11-29 改定，取代原三等分）。
    /// 间隔改动即立刻重新设定；取消与设定都是点后立即保存生效。
    private var toolbarRow: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(AppViewModel.stepChoices, id: \.self) { value in
                    Button(String(Int(value))) {
                        Task { await model.applyStep(value) }
                    }
                }
            } label: {
                // 按钮文字只显示当前间隔数字（ren 2026-11-29 定：构建 71
                // 一度改成「间隔设定」四字，随即改回显示数字）。
                Text(String(Int(model.step)))
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .glassButton(tint: nil, fallback: Color.primary.opacity(0.1))
                    .foregroundStyle(Color.primary)
            }
            .buttonStyle(.plain)

            Button {
                if !model.alerts.isEmpty && model.armedCount == 0 {
                    confirmSaveEmpty = true
                } else {
                    Task { await model.saveAlerts() }
                }
            } label: {
                Text("保存")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .glassButton(tint: Color.appButton, fallback: Color.appButton)
                    .foregroundStyle(Color.white)
            }
            .disabled(model.busy)

            // 「取消」＝全取消（ren 2026-11-29）：把全部提醒关掉（已触发
            // 标记一并清零）并立即保存生效。构建 70 曾放在标题行右侧，
            // 构建 71 按 ren 要求移到底部按钮行。
            Button {
                Task { await model.disableAllAlerts() }
            } label: {
                Text("取消")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .glassButton(tint: Color.appButton, fallback: Color.appButton)
                    .foregroundStyle(Color.white)
            }
            .disabled(model.busy || model.alerts.isEmpty)

            // 「设定」＝全设定（ren 2026-10-28 定、2026-11-29 改短名）：
            // 先按现价与间隔重新计算全部通知，再除第 8 项外全部打开，
            // 并立即保存到服务器。
            Button {
                Task { await model.enableAllAlerts() }
            } label: {
                Text("设定")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .glassButton(tint: Color.appButton, fallback: Color.appButton)
                    .foregroundStyle(Color.white)
            }
            .disabled(model.busy)
        }
    }

    private var alertsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("提醒价格")
                    .font(.headline)
                if model.doneFlash {
                    Text("  完成")
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                // 标题行右侧空白区（ren 2026-12-07 定入口、2026-12-10
                // 改手势）：左右滑动统一切换通知方式（全部通知 ⇄
                // 分流通知，走 setNotifySplit 既有逻辑：写服务器、
                // 切到分流时按现价重算主/副并整表写回，按钮颜色随
                // 之变——颜色就是当前方式的指示，原「通知方式」菜单
                // 已删）。原双击切换就此废除；单击、竖直滑动无动作。
                // 透明色块充当弹性空白＋滑动热区。
                Color.clear
                    .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 24)
                            .onEnded { value in
                                let dx = value.translation.width
                                let dy = value.translation.height
                                guard abs(dx) >= 24, abs(dx) > abs(dy) * 1.5 else { return }
                                Task { await model.setNotifySplit(!model.notifySplit) }
                            }
                    )
            }

            if model.alerts.isEmpty {
                Text("暂无提醒")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity)
            } else {
                // 连续滚动显示（ren 2026-11-30 改定，取代构建 70 的手势
                // 分页——他实测分页不方便，要求回到一页内滚动）：全部行
                // 放进一个 ScrollView 一滑到底。行高保留构建 69 的反推
                // 口径（（面板高度 − 7 个行间隔）÷ 8、钳 57...76），每屏
                // 仍约 8 行、其余滚动看；行间隔 4、滚动条隐藏（原定版）。
                GeometryReader { geo in
                    let rowH = min(max((geo.size.height - Self.rowSpacing * 7) / 8, 57), 76)
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: Self.rowSpacing) {
                            ForEach(allAlerts, id: \.item.rowKey) { pair in
                                AlertRowView(
                                    index: pair.index,
                                    item: pair.item,
                                    pnl: pnl(for: pair.item),
                                    remaining: remaining(for: pair.item),
                                    balance: liquidation.currentInputs.balance,
                                    rowHeight: rowH,
                                    pnlInteger: liquidation.mode == .jpy,
                                    showsTopDivider: pair.index == 0,
                                    onPriceChange: { model.updatePrice(at: pair.index, text: $0) },
                                    onToggleArm: { model.toggleArm(at: pair.index) },
                                    splitColoring: model.notifySplit
                                )
                                // 行身份只能用 rowKey，绝不能用 .id(index) 按位置认行：
                                // 按位置认行时视图被复用到新设定同行号上，是新旧混合的来源。
                                .id(pair.item.rowKey)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(10)
        // 面板占满工具栏下方的全部空间、内容顶对齐：清除到空列表时也稳稳贴在上方，
        // 不会缩成一小块浮在画面中间。
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 提醒区域不要独立底色，与画面背景同色（appBackground）。
        .background(Color.appBackground)
    }

    /// 行间隔 4（ren 2026-11-29 随双显改定收紧，原构建 17 的 8 已作废）：
    /// 行高不再固定，由 alertsPanel 按面板高度反推、保证正好显示 8 行。
    private static let rowSpacing: CGFloat = 4

    /// 每页行数 8：与行高反推的口径一致，一页正好铺满面板（ren 2026-11-29）。

    /// 全部行（带全表下标，行内序号与操作都按全表位置）。
    private var allAlerts: [(index: Int, item: AlertItem)] {
        model.alerts.enumerated().map { ($0.offset, $0.element) }
    }

    /// 每行上数「盈亏」：价格到达这一行通知价时，持仓的实际盈亏（与 MT5 显示同号）。
    /// buy：(通知价格 − 平均价) × 合计手数 × 100；
    /// sell：方向相反，结果乘 −1（即 (平均价 − 通知价) × 合计手数 × 100）。
    /// 括号里算的是美元盈亏（金价以美元计、1 手 = 100 盎司）；日元模式（账户
    /// 货币是日元）下 MT5 显示的盈亏是日元，再乘以美日实时汇率换算。
    /// 2026-10-30 ren 截图实证：sell 0.05 @4019.91、现价 4011.31，美元盈亏
    /// 8.60×0.05×100 = 43.00，×157.717 = 6781.8 ≈ MT5 显示 6 781 JPY；
    /// 旧版误用除法，结果差了汇率平方倍。显示：美元模式两位小数，日元模式
    /// 只显示整数（ren 2026-10-30）。
    /// 注：原公式 (平均价 − 通知价格) 算出的符号正好反了（2026-10-27 23:25 ren
    /// 用 MT5 截图核对：现价处应为 +465.80、原公式得 −465.80），已按实际盈亏改定。
    /// 平均价 = 所有开单价格的平均价（按手数加权，与最终价计算用的同一个平均价），
    /// 不是实时价格（ren 22:59 纠正）。平均价、合计手数、方向、汇率都来自最近一次
    /// 截图解析/最终价计算（LiquidationViewModel）。任一输入缺失（无持仓数据、
    /// 日元模式无汇率）返回 nil 显示 --；通知价一变，本函数随画面重算自动刷新。
    private func pnl(for item: AlertItem) -> Double? {
        guard let alertPrice = item.priceValue, alertPrice > 0, liquidation.averageEntry > 0 else { return nil }
        var value = (alertPrice - liquidation.averageEntry) * liquidation.totalLots * 100
        if liquidation.mode == .jpy {
            guard liquidation.usdJpyRate > 0 else { return nil }
            value *= liquidation.usdJpyRate
        }
        if liquidation.positionSide == .sell {
            value *= -1
        }
        return value
    }

    /// 每行下数「剩余资金」= 结余 + 该行盈亏（ren 2026-11-27 定公式，
    /// 2026-11-29 起与盈亏同行双显）。盈亏是带符号的（盈为正、亏为负，
    /// 与 MT5 显示同号），所以剩余资金就是价格到达该行通知价那一刻的
    /// 净值（结余 + 浮动盈亏，与 MT5 的「净值」同口径）。ren 原话是「结余
    /// 减去盈利亏损金额」——那是按亏损金额为正数的心算说法，落到带符号的
    /// 盈亏上必须相加：字面相减会把亏损行算成越亏剩得越多。结余与均价、
    /// 手数同源（最近一次截图解析或手工输入，currentInputs），缺结余数据
    /// 返回 nil 显示 --。
    private func remaining(for item: AlertItem) -> Double? {
        guard let pnl = pnl(for: item) else { return nil }
        let balance = liquidation.currentInputs.balance
        guard balance > 0 else { return nil }
        return balance + pnl
    }

    private func format(_ value: Double) -> String {
        guard value > 0 else { return "--" }
        if abs(value - (value * 100).rounded() / 100) < 1e-9 {
            return String(format: "%.2f", value)
        }
        return String(format: "%.3f", value)
    }

    private func formatFinalPrice(_ value: Double) -> String {
        guard value > 0 else { return "0" }
        return String(format: "%.2f", value)
    }

    /// 主画面与最终价同行的平均价：有持仓数据时四舍五入到两位小数，没有时 --。
    /// 均价右边带合计手数（全角括号，如「3538.56（0.60）」；ren 2026-11-20
    /// 要求：在主画面一眼看到这组均价是多少手算出来的）。手数写法与最终价
    /// 明细页的合计手数一致（两位小数）；没有手数数据时只显示均价。
    private var averagePriceText: String {
        guard liquidation.averageEntry > 0 else { return "--" }
        let avg = String(format: "%.2f", liquidation.averageEntry)
        guard liquidation.totalLots > 0 else { return avg }
        return "\(avg)（\(String(format: "%.2f", liquidation.totalLots))）"
    }
}

/// 双指横滑切换模式（ren 2026-12-01 晚定，取代单指横滑）：SwiftUI 的
/// 手势数不了手指，用 UIKit 的双指平移识别器挂到窗口根视图上——主
/// 画面、提醒列表、网页上方都收得到；与单指滚动/点按同时识别、互不
/// 拦截（cancelsTouchesInView 为假）。拖动中把水平位移实时回给画面
/// 让两页跟着手指走，抬手再回最终位移决定滑到相邻页还是弹回（阈值
/// 60 点，ren 续定：不用滑过半屏、且要有跟随过程不要直接跳变）；
/// 竖向滑动不触发（shouldBegin 里先比横竖分量）。
private struct TwoFingerSwipeInstaller: UIViewRepresentable {
    /// 拖动中：实时水平位移（页面跟随手指用）。
    var onDrag: (CGFloat) -> Void
    /// 抬手/取消：最终水平位移（决定落点用）。
    var onEnd: (CGFloat) -> Void

    func makeUIView(context: Context) -> SwipeHostView {
        let view = SwipeHostView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        context.coordinator.hostView = view
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: SwipeHostView, context: Context) {
        context.coordinator.onDrag = onDrag
        context.coordinator.onEnd = onEnd
    }

    static func dismantleUIView(_ uiView: SwipeHostView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onDrag: onDrag, onEnd: onEnd) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onDrag: (CGFloat) -> Void
        var onEnd: (CGFloat) -> Void
        weak var hostView: SwipeHostView?
        private weak var attachedView: UIView?
        private var recognizer: UIPanGestureRecognizer?

        init(onDrag: @escaping (CGFloat) -> Void, onEnd: @escaping (CGFloat) -> Void) {
            self.onDrag = onDrag
            self.onEnd = onEnd
        }

        /// 宿主视图进窗口后调一次：把识别器挂到根视图上（只挂一次）。
        func attachIfNeeded() {
            guard recognizer == nil, let host = hostView, let window = host.window else { return }
            let target = window.rootViewController?.view ?? window
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.minimumNumberOfTouches = 2
            pan.maximumNumberOfTouches = 2
            pan.cancelsTouchesInView = false
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.delegate = self
            target.addGestureRecognizer(pan)
            recognizer = pan
            attachedView = target
        }

        func detach() {
            if let recognizer, let attachedView {
                attachedView.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            attachedView = nil
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            let dx = pan.translation(in: pan.view).x
            switch pan.state {
            case .changed:
                onDrag(dx)
            case .ended, .cancelled, .failed:
                onEnd(dx)
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let t = pan.translation(in: pan.view)
            return abs(t.x) > abs(t.y)
        }
    }
}

/// 安装器的宿主视图（透明、不接收触摸）：进窗口时触发挂识别器。
final class SwipeHostView: UIView {
    fileprivate var coordinator: TwoFingerSwipeInstaller.Coordinator?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { coordinator?.attachIfNeeded() }
    }
}

/// 价格推演表（ren 2026-12-02 定）：双击实时价右侧/右上角热区打开。
/// 从现价（打开那一刻显示价的整数部分，与提醒网格起点同口径）起，
/// 按间隔 1 逐档罗列（不参照提醒的间隔设置）：向上 70 档、向下逐
/// 档直到价格为 0（最多 70 档），且任一侧推演到剩余资金 ≤0 就停
/// 在该档。每档给出到达该价时持仓的盈亏与
/// 剩余资金——公式、着色、小数位全部与提醒列表的行同口径（见
/// MainView 的 pnl/remaining）。只显示：没有提醒按钮、不改任何
/// 设定。锚点在打开时定格（参数由 MainView 传入），盈亏的输入
/// （均价/手数/方向/结余/汇率）取 LiquidationViewModel 的最新值。
private struct PriceTableView: View {
    /// 打开时的现价锚点（整数部分）。
    let anchor: Double
    /// 档位间隔（固定 1，不参照提醒的间隔设置）。
    let step: Double
    @ObservedObject var liquidation: LiquidationViewModel
    @Environment(\.dismiss) private var dismiss

    /// 档位价格（从高到低）：锚点上方 70 档、锚点本身、锚点下方
    /// 逐档到价格 ≤0 为止（最多 70 档）。每一侧单独向外走：推演到
    /// 剩余资金 ≤0 的第一档就停在该档、再往外不要了（ren
    /// 2026-12-02 定，资金归零之后没有意义）；无持仓数据（剩余资金
    /// 算不出）时不截断，照常列满。
    private var prices: [Double] {
        var up: [Double] = []
        for k in 1...70 {
            let p = anchor + Double(k) * step
            up.append(p)
            if let rest = remaining(at: p), rest <= 0 { break }
        }
        var list: [Double] = up.reversed()
        list.append(anchor)
        for k in 1...70 {
            let p = anchor - Double(k) * step
            guard p > 0 else { break }
            list.append(p)
            if let rest = remaining(at: p), rest <= 0 { break }
        }
        return list
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("价格推演")
                    .font(.headline)
                Spacer()
                Button("完成") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            // 列头（与行内列宽对齐）。列宽口径（ren 2026-12-02
            // 定）：价格列收窄（推演价都是整数、字短），盈亏与剩余
            // 资金两列加宽拉开间隔（原来各 100、间距只有 8，长数字
            // 显示不全），盈亏改居中、剩余资金仍右对齐。
            HStack(spacing: 8) {
                Text("价格")
                    .frame(width: 76, alignment: .leading)
                Spacer(minLength: 0)
                Text("盈亏")
                    .frame(width: 112, alignment: .center)
                Text("剩余资金")
                    .frame(width: 112, alignment: .trailing)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)

            Divider()

            // 定位走底层 UIScrollView 算偏移量（ren 2026-12-03
            // 定，构建 87/88 两次实测 scrollTo/scrollPosition 在
            // 弹层里都停不到现价行）：行高固定 44、现价行序号
            // 确定，直接算出让现价行居中的 contentOffset 设进
            // 去。内容仍是全量 VStack（一百多行静态文本，全量
            // 排版才能量到完整内容高度）。
            AnchorScrollView(anchorIndex: prices.firstIndex(of: anchor) ?? 0, rowHeight: 44) {
                VStack(spacing: 0) {
                    ForEach(prices, id: \.self) { price in
                        row(price: price)
                    }
                }
            }
        }
        .background(Color.appBackground)
    }

    private func row(price: Double) -> some View {
        let value = pnl(at: price)
        let rest = remaining(at: price)
        let isCurrent = price == anchor
        return HStack(spacing: 8) {
            Text(priceText(price))
                .font(.body.monospacedDigit().weight(isCurrent ? .bold : .regular))
                .foregroundStyle(isCurrent ? Color.appAccentText : Color.primary)
                .frame(width: 76, alignment: .leading)
            if isCurrent {
                Text("现价")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.appAccentText)
            }
            Spacer(minLength: 0)
            Text(amountText(value))
                .font(.body.monospacedDigit().weight(.semibold))
                .foregroundStyle(pnlColor(value))
                .frame(width: 112, alignment: .center)
            Text(amountText(rest))
                .font(.body.monospacedDigit().weight(.semibold))
                .foregroundStyle(remainingColor(rest))
                .frame(width: 112, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(isCurrent ? Color.primary.opacity(0.07) : Color.clear)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.15))
                .frame(height: 1)
        }
    }



    /// 与提醒行同公式（见 MainView.pnl(for:)）：(价 − 均价) × 合计
    /// 手数 × 100，sell 反号，日元模式再 × 美日汇率；输入缺失（无
    /// 持仓数据、日元模式无汇率）返回 nil，行内显示 --。
    private func pnl(at price: Double) -> Double? {
        guard price > 0, liquidation.averageEntry > 0 else { return nil }
        var value = (price - liquidation.averageEntry) * liquidation.totalLots * 100
        if liquidation.mode == .jpy {
            guard liquidation.usdJpyRate > 0 else { return nil }
            value *= liquidation.usdJpyRate
        }
        if liquidation.positionSide == .sell {
            value *= -1
        }
        return value
    }

    /// 剩余资金 = 结余 + 该档盈亏（与 MainView.remaining(for:) 同口径）。
    private func remaining(at price: Double) -> Double? {
        guard let pnl = pnl(at: price) else { return nil }
        let balance = liquidation.currentInputs.balance
        guard balance > 0 else { return nil }
        return balance + pnl
    }

    /// 价格文本：整数不带小数尾巴，非整数两位小数。
    private func priceText(_ value: Double) -> String {
        if value == value.rounded() {
            return String(format: "%.0f", value)
        }
        return String(format: "%.2f", value)
    }

    /// 金额文本：日元模式只显示整数、美元模式两位小数（与提醒行同口径）。
    private func amountText(_ value: Double?) -> String {
        guard let value else { return "--" }
        return liquidation.mode == .jpy ? String(format: "%.0f", value) : String(format: "%.2f", value)
    }

    /// 盈亏着色（与提醒行同口径）：盈蓝、亏红、零主色淡。
    private func pnlColor(_ value: Double?) -> Color {
        guard let value else { return .secondary }
        if value > 0 { return Color(uiColor: .systemBlue) }
        if value < 0 { return Color(red: 0.9, green: 0.4, blue: 0.35) }
        return Color.primary.opacity(0.55)
    }

    /// 剩余资金着色（与提醒行同口径）：比当前结余少红、多蓝、相等主色。
    private func remainingColor(_ value: Double?) -> Color {
        guard let value else { return .secondary }
        let balance = liquidation.currentInputs.balance
        if value < balance { return Color(red: 0.9, green: 0.4, blue: 0.35) }
        if value > balance { return Color(uiColor: .systemBlue) }
        return .primary
    }
}

/// 推演表专用滚动容器：把整列行（SwiftUI 内容）装进 UIScrollView，
/// 打开时按「现价行序号 × 行高」算出让现价行居中的 contentOffset
/// 直接设进去。SwiftUI 的 scrollTo / scrollPosition 在弹层呈现
/// 动画期间会被系统的滚动跟踪覆盖（构建 87、88 两次真机实测都
/// 停在顶部），算偏移量没有这个竞态。定位只在呈现初期（首次
/// 有效布局后的 1.5 秒内、且用户还没开始拖动前）随每次布局
/// 校正——弹层动画中视口高度在变，落定那一帧自然摆正；之后
/// 永不再动，用户滚动与数据刷新都不受影响。
private struct AnchorScrollView<Content: View>: UIViewRepresentable {
    let anchorIndex: Int
    let rowHeight: CGFloat
    @ViewBuilder var content: Content

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PositioningScrollView {
        let scroll = PositioningScrollView()
        scroll.backgroundColor = .clear
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delegate = context.coordinator
        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .clear
        scroll.addSubview(host.view)
        context.coordinator.host = host
        let coordinator = context.coordinator
        let index = anchorIndex
        let height = rowHeight
        scroll.onLayout = { [weak scroll] in
            guard let scroll else { return }
            coordinator.layout(scroll, anchorIndex: index, rowHeight: height)
        }
        return scroll
    }

    func updateUIView(_ scroll: PositioningScrollView, context: Context) {
        context.coordinator.host?.rootView = content
        context.coordinator.layout(scroll, anchorIndex: anchorIndex, rowHeight: rowHeight)
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var host: UIHostingController<Content>?
        private var deadline: Date?
        private var userDragged = false

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            userDragged = true
        }

        func layout(_ scroll: UIScrollView, anchorIndex: Int, rowHeight: CGFloat) {
            guard let host else { return }
            let width = scroll.bounds.width
            let viewport = scroll.bounds.height
            guard width > 0, viewport > 0 else { return }
            let fitting = host.view.sizeThatFits(
                CGSize(width: width, height: .greatestFiniteMagnitude))
            let contentHeight = max(fitting.height, 1)
            host.view.frame = CGRect(x: 0, y: 0, width: width, height: contentHeight)
            scroll.contentSize = CGSize(width: width, height: contentHeight)
            if deadline == nil {
                deadline = Date().addingTimeInterval(1.5)
            }
            guard !userDragged, let deadline, Date() <= deadline else { return }
            let target = CGFloat(anchorIndex) * rowHeight - (viewport - rowHeight) / 2
            let maxOffset = max(0, contentHeight - viewport)
            scroll.contentOffset = CGPoint(x: 0, y: min(max(target, 0), maxOffset))
        }
    }
}

/// layoutSubviews 时回调 onLayout 的 UIScrollView：弹层动画期间
/// bounds 每变一次就回调一次，保证落定帧能校正定位。
private final class PositioningScrollView: UIScrollView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}
