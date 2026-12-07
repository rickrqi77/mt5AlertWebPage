import Foundation
import Network
import WatchConnectivity

/// 手表端状态与流程（ren 2026-11-15 确认的口径）：
/// - 价格固定 Swiss：打开 app 时直连 Swissquote 取中间价，刷新间隔
///   在设定页用步进器在 0.5 / 1 / 2 / 5 / 10 秒间循环切换（默认 0.5）；
/// - 选择只有一项：间隔 [1, 2, 3, 4, 5, 10] 默认 5；每边档数固定 7
///   （上下各 7、共 15 个，与手机端一致，表上不再提供选择）；
/// - 亮度不做 app 内调节（ren 2026-11-20 定）：直接用手表系统亮度；
/// - 设定执行（ren 2026-11-20 改定）：表上点间隔直接把网格 POST 到
///   服务器 /api/alerts（用表上现取的 Swiss 价建网格，规则与手机
///   buildGrid 一致），不经手机中转——手机 app 没打开也能生效，
///   EA 下个同步周期即采用。凭据（服务器地址+token）由手机解锁后
///   经 applicationContext 同步到手表、存 Keychain；还没同步到时
///   回退旧通道：sendMessage 发给手机执行（手机不可达时
///   transferUserInfo 排队），sendMessage 有 12 秒回话看门狗。
@MainActor
final class WatchModel: NSObject, ObservableObject {
    @Published var swissPrice: Double = 0
    /// 最近一次取价（直连）失败/超时：时钟页价格位置改显「失败」
    /// 而不是默默留着旧价（ren 2026-12-05 定）；任一路径取到价
    /// （手机推送或直连成功）即清掉。
    @Published var priceFailed = false
    /// 是否有一次直连取价正在进行：取价途中不显「失败」（打开
    /// app 第一次取价还没回来时先显 -- 或旧价，别一开屏就摆
    /// 失败，ren 2026-12-06 定）。
    @Published var priceFetchInFlight = false
    /// 打开/回前台后的宽限期（20 秒）：期间直连失败只继续重试、
    /// 不显「失败」。手机 app 被划掉后手表只能靠自己取价，而
    /// 经手机中继的通路刚唤醒时常常要十几秒才就绪、头几次请求
    /// 会瞬间报错——旧行为第一次报错就摆「失败」，看着像一打开
    /// 就坏（ren 2026-12-07 报）。宽限期过后仍没取到才如实
    /// 显失败，手动点按刷新不受宽限影响之外的逻辑不变。
    @Published var inOpenGrace = false
    private var graceTask: Task<Void, Never>?
    /// 连续直连失败次数：自动刷新循环据此退避（失败时拉长
    /// 重试间隔，别 0.5 秒一次往死路上撞），成功即清零。
    private var consecutiveFetchFailures = 0
    /// 系统通路监测：只用来在通路恢复时立刻补取一次，
    /// 不拿它拦取价。教训（113 版实报）：watchOS 经手机中继
    /// 时通路状态会长期停在 requiresConnection（并不等于
    /// 不通），113 曾用它拦 refreshPrice，结果数字冻住不动
    /// （ren 2026-12-07 20:16 报）——114 起只做恢复加速。
    private let pathMonitor = NWPathMonitor()
    private var pathKnownDown = false
    /// 最近一次收到手机推送价的时刻：推送新鲜（<5 秒）时直连
    /// 取价跳过，推送断了自动回落直连（ren 2026-12-05 定：手表
    /// 价格改手机推送为主、直连 Swissquote 兜底）。
    private var lastPushAt: Date?
    @Published var selectedStep: Double = 5
    @Published var phoneReachable = false
    @Published var pushing = false
    @Published var notice: String?
    @Published var noticeIsError = false
    @Published var lastUpdated: Date?

    /// 实时价格刷新间隔（秒），设定页可选；循环每轮读当前值，改完
    /// 下一轮即生效。实际周期 = 请求耗时 + 此间隔。
    @Published var refreshInterval: Double = 0.5 {
        didSet { UserDefaults.standard.set(refreshInterval, forKey: Self.refreshIntervalKey) }
    }
    private static let refreshIntervalKey = "refreshInterval"
    static let refreshChoices: [Double] = [0.5, 1, 2, 5, 10]

    /// 刷新间隔步进（ren 2026-11-20 改定）：设定页改成 − 值 + 的
    /// 步进器，在 [0.5, 1, 2, 5, 10] 之间循环切换（加号往大、
    /// 减号往小，到头绕回另一端）。
    func cycleRefreshInterval(increase: Bool) {
        let choices = Self.refreshChoices
        guard let idx = choices.firstIndex(of: refreshInterval) else {
            refreshInterval = choices[0]
            return
        }
        let next = increase
            ? (idx + 1) % choices.count
            : (idx - 1 + choices.count) % choices.count
        refreshInterval = choices[next]
    }

    static let stepChoices: [Double] = [1, 2, 3, 4, 5, 10]

    /// 服务器凭据（手机同步过来、存 Keychain）：设定直发服务器用。
    @Published private(set) var apiBaseURL: String?
    @Published private(set) var apiToken: String?
    var hasServerCredentials: Bool {
        !(apiBaseURL?.isEmpty ?? true) && !(apiToken?.isEmpty ?? true)
    }
    private static let baseURLAccount = "apiBaseURL"
    private static let tokenAccount = "apiToken"
    /// 每边档数固定 7（ren 定：表上不提供选择，与手机一致）。
    static let perSide = 7

    private var refreshLoopTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

    override init() {
        super.init()
        apiBaseURL = WatchSecrets.load(account: Self.baseURLAccount)
        apiToken = WatchSecrets.load(account: Self.tokenAccount)
        if let saved = UserDefaults.standard.object(forKey: Self.refreshIntervalKey) as? Double,
           Self.refreshChoices.contains(saved) {
            refreshInterval = saved
        }
        activateSession()
        startPathMonitor()
    }

    /// 通路监测：只记通路是否曾被判不可用，恢复时若还没价
    /// 或正失败着，立刻补取一次（不拦取价，见 pathMonitor
    /// 注释里的 113 教训）。
    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let down = path.status != .satisfied
            Task { @MainActor in
                guard let self else { return }
                let wasDown = self.pathKnownDown
                self.pathKnownDown = down
                if wasDown, !down, self.priceFailed || self.swissPrice <= 0 {
                    await self.refreshPrice()
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "goldalert.pathmonitor"))
    }

    // MARK: - 价格（固定 Swiss：手机推送优先、直连兜底）

    /// 应用一个手机推送过来的价格（即时消息或 applicationContext
    /// 两路共用）：记推送时刻供直连让路判断，并清失败标记。
    func applyPushedPrice(_ price: Double) {
        guard price > 0 else { return }
        swissPrice = price
        lastUpdated = Date()
        lastPushAt = Date()
        priceFailed = false
    }

    /// 取价：手机推送新鲜（<5 秒）时跳过直连（推送更快、更省电）；
    /// force=true（价格两侧热区手动点按）时必直连取一次。直连
    /// 失败/超时置 priceFailed，价格位置显「失败」（ren 2026-12-05
    /// 定，取代旧版 try? 静默吞失败、旧价一直挂着看不出来）。
    func refreshPrice(force: Bool = false) async {
        if !force, let t = lastPushAt, Date().timeIntervalSince(t) < 5 { return }
        priceFetchInFlight = true
        defer { priceFetchInFlight = false }
        do {
            let price = try await WatchAPI.shared.fetchSwissPrice()
            swissPrice = price
            lastUpdated = Date()
            priceFailed = false
            consecutiveFetchFailures = 0
        } catch {
            priceFailed = true
            consecutiveFetchFailures += 1
        }
    }

    /// 打开 app / 回到前台时的第一时间取价（ren 2026-12-06 定：
    /// 打开就要最快先取到一次价，不要先摆「失败」等点按）：
    /// 向手机即时要价与自己直连两路并行，谁先到用谁；推送还
    /// 新鲜时直连自动让路（refreshPrice 内部判断）。
    func refreshOnOpen() {
        // 每次打开/回前台重启 20 秒宽限：期间失败不显「失败」
        // （见 inOpenGrace 注释），给冷通路留出就绪时间。
        graceTask?.cancel()
        inOpenGrace = true
        graceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if Task.isCancelled { return }
            self?.inOpenGrace = false
        }
        requestPriceFromPhone()
        Task { await refreshPrice() }
    }

    /// 向手机即时要一次价：手机 app 在前台时立刻回；手机 app
    /// 在后台时带回复的消息能把它短暂唤醒处理。不可达就静默
    /// 放弃——直连那路在并行取，不依赖这路成功。
    func requestPriceFromPhone() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessage(["command": "pricePlease"], replyHandler: { [weak self] reply in
            guard let price = reply["swissPrice"] as? Double, price > 0 else { return }
            Task { @MainActor in self?.applyPushedPrice(price) }
        }, errorHandler: nil)
    }

    /// 时钟页价格左右热区的点按入口：强制直连手动刷一次。
    func manualRefreshPrice() {
        Task { await refreshPrice(force: true) }
    }

    func startAutoRefresh() {
        refreshLoopTask?.cancel()
        refreshLoopTask = Task { [weak self] in
            await self?.refreshPrice()
            while !Task.isCancelled {
                // 成功时按用户设定的刷新间隔；连续失败时退避
                // （2/4/8 秒封顶），别高频撞死通路、也省电。
                var interval = self?.refreshInterval ?? 0.5
                if let failures = self?.consecutiveFetchFailures, failures > 0 {
                    let backoff = min(pow(2.0, Double(failures)), 8.0)
                    interval = max(interval, backoff)
                }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { break }
                await self?.refreshPrice()
            }
        }
    }

    func stopAutoRefresh() {
        refreshLoopTask?.cancel()
        refreshLoopTask = nil
    }

    // MARK: - 设定执行（直发服务器优先，无凭据回退经手机）

    /// 点间隔的统一入口：有服务器凭据就直发服务器；还没有（手机
    /// 没同步过来）就回退经手机执行的旧通道，保证任何状态下点了都有用。
    func applyStepSelection() {
        if hasServerCredentials {
            Task { await sendGridDirectly() }
        } else {
            pushSelection()
        }
    }

    /// 用手表当前 Swiss 价建网格（规则与手机 buildGrid 一致：起点=
    /// 价格整数部分、起点关闭、上下各 7 档），直接 POST 到服务器。
    func sendGridDirectly() async {
        guard !pushing else { return }
        guard let base = apiBaseURL, let tok = apiToken else {
            pushSelection()
            return
        }
        pushing = true
        defer { pushing = false }
        if swissPrice <= 0 { await refreshPrice() }
        let price = swissPrice
        guard price > 0 else {
            showNotice("还没有取到价格，稍后再试", isError: true)
            return
        }
        let start = Double(Int(price))
        var rows: [(price: Double, enabled: Bool)] = [(start, false)]
        for i in 1...Self.perSide {
            rows.append((start - selectedStep * Double(i), true))
            rows.append((start + selectedStep * Double(i), true))
        }
        rows.sort { $0.price < $1.price }
        do {
            try await WatchAPI.shared.postAlerts(baseURL: base, token: tok, step: selectedStep, rows: rows)
            showNotice("已设定", isError: false)
        } catch {
            showNotice("发送失败：\(error.localizedDescription)", isError: true)
        }
    }

    /// sendMessage 回话看门狗：12 秒内既没回复也没报错就解锁并
    /// 报错。旧版没有这层：手机端不回话时 pushing 永远为真，之后
    /// 每次点间隔都被 guard 静默挡下——点了没反应（ren 2026-11-20 报）。
    private var pushWatchdogTask: Task<Void, Never>?

    func pushSelection() {
        // 点间隔直接触发推送（无按钮）；推送进行中再点不重复发。
        guard !pushing else { return }
        guard WCSession.isSupported() else {
            showNotice("这只手表不支持与手机通信", isError: true)
            return
        }
        let session = WCSession.default
        phoneReachable = session.isReachable
        let message: [String: Any] = [
            "command": "setGrid",
            "step": selectedStep,
            "perSide": Self.perSide,
        ]
        guard session.activationState == .activated else {
            session.activate()
            showNotice("手表还没连上手机，请稍后再点一次", isError: true)
            return
        }
        guard session.isReachable else {
            // 手机 app 当下不可达（没在运行）：排队发送，手机 app
            // 下次被唤醒/打开时由手机端执行；如实告知是排队、不装已生效。
            session.transferUserInfo(message)
            showNotice("手机 app 没在运行，已排队，打开手机 app 后生效", isError: false)
            return
        }
        pushing = true
        pushWatchdogTask?.cancel()
        pushWatchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if Task.isCancelled { return }
            guard let self, self.pushing else { return }
            self.pushing = false
            self.showNotice("手机 12 秒没回话，请确认手机 app 已打开后重试", isError: true)
        }
        session.sendMessage(message, replyHandler: { [weak self] reply in
            let ok = reply["ok"] as? Bool ?? false
            let text = reply["message"] as? String ?? (ok ? "已设定" : "推送失败")
            Task { @MainActor in
                self?.pushWatchdogTask?.cancel()
                self?.pushing = false
                self?.showNotice(text, isError: !ok)
            }
        }, errorHandler: { [weak self] error in
            Task { @MainActor in
                self?.pushWatchdogTask?.cancel()
                self?.pushing = false
                self?.showNotice("发送失败：\(error.localizedDescription)", isError: true)
            }
        })
    }

    // MARK: - 一键全平（第三页）

    /// ren 2026-11-18 改定为即发即走：不向手机取数（不查持仓数、
    /// 不等 EA 结果），点确认即把指令发给手机、立刻显示已发送。
    enum CloseAllPhase {
        case idle
        case confirm
        case result(text: String, isError: Bool)
    }

    @Published var closeAllPhase: CloseAllPhase = .idle
    private var closeAllResetTask: Task<Void, Never>?

    /// 点「全部平仓」：只进确认态，不发任何请求。
    func closeAllAskConfirm() {
        closeAllPhase = .confirm
    }

    func closeAllCancel() {
        closeAllPhase = .idle
    }

    /// 点「确认全平」：即发即走、不等 EA 结果（ren 定版不变），但
    /// 发送本身的成败必须如实显示——旧版 errorHandler 是空的，消息
    /// 没送达也照样显示「已发送」，ren 2026-11-20 实测不平仓才发现。
    /// 手机 app 没在运行时改走排队：带时间戳发送，手机端只执行
    /// 60 秒内的排队全平（过期的宁可不平，防旧指令误平仓）。
    func closeAllConfirm() {
        guard WCSession.isSupported() else {
            closeAllPhase = .result(text: "这只手表不支持与手机通信", isError: true)
            scheduleCloseAllReset()
            return
        }
        let session = WCSession.default
        phoneReachable = session.isReachable
        guard session.activationState == .activated else {
            session.activate()
            closeAllPhase = .result(text: "手表还没连上手机，请稍后再试", isError: true)
            scheduleCloseAllReset()
            return
        }
        guard session.isReachable else {
            session.transferUserInfo([
                "command": "closeAll",
                "ts": Date().timeIntervalSince1970,
            ])
            closeAllPhase = .result(text: "手机没在运行，已排队：60 秒内打开手机 app 才执行", isError: false)
            scheduleCloseAllReset()
            return
        }
        session.sendMessage(
            ["command": "closeAll"],
            replyHandler: { _ in },
            errorHandler: { [weak self] error in
                Task { @MainActor in
                    self?.closeAllPhase = .result(
                        text: "发送失败：\(error.localizedDescription)",
                        isError: true
                    )
                    self?.scheduleCloseAllReset()
                }
            }
        )
        closeAllPhase = .result(text: "平仓指令已发送", isError: false)
        scheduleCloseAllReset()
    }

    /// 放下手腕时把确认/结果态收回待机（发送中、准备中不打断，等回复落定）。
    func closeAllPageReset() {
        switch closeAllPhase {
        case .confirm, .result:
            closeAllResetTask?.cancel()
            closeAllPhase = .idle
        default:
            break
        }
    }

    /// 结果态停留约 3 秒后自动回待机态。
    private func scheduleCloseAllReset() {
        closeAllResetTask?.cancel()
        closeAllResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if Task.isCancelled { return }
            if let phase = self?.closeAllPhase, case .result = phase {
                self?.closeAllPhase = .idle
            }
        }
    }

    static func formatStep(_ step: Double) -> String {
        String(format: "%.0f", step)
    }

    static func formatInterval(_ value: Double) -> String {
        value < 1 ? String(format: "%.1f", value) : String(format: "%.0f", value)
    }

    private func showNotice(_ text: String, isError: Bool) {
        notice = text
        noticeIsError = isError
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return }
            self?.notice = nil
        }
    }

    // MARK: - WatchConnectivity

    private func activateSession() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }
}

extension WatchModel: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.phoneReachable = reachable
        }
        // 激活时先把已送达的 context 处理一遍：app 没开着时手机
        // 推来的凭据/近期价格都在里面，开 app 即有价可显示。
        if activationState == .activated {
            handleApplicationContext(session.receivedApplicationContext)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.phoneReachable = reachable
        }
    }

    /// 手机同步过来的服务器凭据（解锁后与每次打开 app 时推送）：
    /// 存进 Keychain，设定从此可直发服务器、不依赖手机 app 开着。
    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        handleApplicationContext(applicationContext)
    }

    /// 手机即时推送的价格（sendMessage 通道，手表 app 开着时
    /// 实时到达）：直接应用，不等下一轮直连。
    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any]
    ) {
        guard let price = message["swissPrice"] as? Double, price > 0 else { return }
        Task { @MainActor in
            self.applyPushedPrice(price)
        }
    }

    /// applicationContext 统一处理（新送达与激活时补处理共用）：
    /// 一份 context 里同时有凭据与最新价格，两样都认。价格带
    /// 时间戳，太旧（>30 秒）的只当没推过——宁可直连取新的，
    /// 不拿陈价冒充现价。nonisolated：两个调用点都是 nonisolated
    /// 的 delegate 方法，本体只拆字典、状态写入在 MainActor
    /// 任务里做。
    private nonisolated func handleApplicationContext(_ applicationContext: [String: Any]) {
        let base = applicationContext["apiBaseURL"] as? String
        let tok = applicationContext["apiToken"] as? String
        let price = applicationContext["swissPrice"] as? Double
        let priceAt = applicationContext["swissPriceAt"] as? Double
        Task { @MainActor in
            if let base, !base.isEmpty, let tok, !tok.isEmpty {
                WatchSecrets.save(base, account: Self.baseURLAccount)
                WatchSecrets.save(tok, account: Self.tokenAccount)
                self.apiBaseURL = base
                self.apiToken = tok
            }
            if let price, price > 0 {
                let age = priceAt.map { Date().timeIntervalSince1970 - $0 } ?? 999
                if age < 30 { self.applyPushedPrice(price) }
            }
        }
    }
}
