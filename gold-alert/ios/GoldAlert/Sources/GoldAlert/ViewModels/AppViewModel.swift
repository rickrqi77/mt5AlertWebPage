import Foundation
import SwiftUI

/// 实时价格来源（ren 2026-10-28 要求在「提醒事项」菜单里可选）：
/// EA = 用 EA 推送到服务器的价格；Swiss = 直接取 Swissquote 的 XAU/USD 报价。
/// 选定后持久化，下次打开默认沿用。
enum PriceSource: String, CaseIterable, Identifiable {
    case ea = "EA"
    case swiss = "Swiss"

    var id: String { rawValue }
}

@MainActor
final class AppViewModel: ObservableObject {
    static let maxAlerts = 15
    static let stepChoices: [Double] = [1, 2, 3, 4, 5, 10]

    @Published var isUnlocked = false
    @Published var tokenInput = ""
    @Published var baseURLInput = KeychainStore.readBaseURL()
    @Published var authError: String?
    @Published var toast: String?
    @Published var toastIsError = false
    /// 夜间节流提示弹窗（服务器 throttle_notice_at 驱动，
    /// 每个节流事件只弹一次）。
    @Published var showThrottleNotice = false
    /// 恢复提示弹窗（服务器 restore_notice_at 驱动，每个
    /// 恢复事件只弹一次，并盖过待弹的节流提示）。
    @Published var showRestoreNotice = false
    /// EA 当前实际同步间隔（服务器 status 的 sync_seconds）
    /// 与 app 里设过的目标间隔：菜单勾选状态用。
    @Published var eaSyncSeconds: Int?
    @Published var eaDesiredSyncSeconds: Int?
    @Published var doneFlash = false

    @Published var step: Double = 5
    @Published var alerts: [AlertItem] = []
    @Published var alertsPaused = false
    /// 通知方式（ren 2026-12-02 定）：true = 分流通知（亏损走主机器
    /// 人、盈利走无声的新机器人），false = 全部通知（都走主机器人）。
    /// 真值在服务器 settings 里，这里只是它的镜像（刷新时从
    /// /api/status 带回，改动经 /api/settings 写回）。
    @Published var notifySplit = true
    /// 通知通道（ren 2026-12-10 定，二选一）：true = Bark 通道
    /// （服务器转发 Bark、EA 不发 Telegram），false = Telegram
    /// 通道。真值同样在服务器 settings 里，这里只是镜像。
    @Published var useBark = false
    @Published var alertsDirty = false
    @Published var busy = false
    @Published var eaOnline = false

    private var token = KeychainStore.readToken()
    private var baseURL = KeychainStore.readBaseURL()
    private static let priceSourceKey = "priceSource"

    /// EA 推送到服务器、由 /api/status 带回的价格。
    @Published private(set) var eaPrice: Double = 0
    /// Swissquote 的 XAU/USD 报价（选 Swiss 来源时用，Swiss 模式下 1 秒刷新一次）。
    @Published private(set) var swissPrice: Double = 0
    /// 当前实时价格来源（「提醒事项」菜单里切换，持久化）。
    @Published var priceSource: PriceSource = .ea

    /// 画面显示与生成网格用的当前价：按所选来源取 EA 推送价或 Swiss 报价
    ///（尚无价格时为 0，画面显示 --）。
    var displayPrice: Double { priceSource == .ea ? eaPrice : swissPrice }
    private var cloudTask: Task<Void, Never>?
    private var swissTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var doneFlashTask: Task<Void, Never>?

    /// 云端状态（EA 在线小圆点、已触发）轮询间隔。
    private static let cloudPollSeconds: Double = 3

    var armedCount: Int { alerts.filter(\.enabled).count }

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.priceSourceKey),
           let saved = PriceSource(rawValue: raw) {
            priceSource = saved
        }
        if !token.isEmpty {
            isUnlocked = true
        }
        // Show the last-known state instantly; refreshCloudState() updates it in the background.
        alerts = LocalCache.loadAlerts() ?? []
        if let s = LocalCache.loadStep() { step = s }
        if let p = LocalCache.loadPaused() { alertsPaused = p }
        if let o = LocalCache.loadOnline() { eaOnline = o }
        // 手表端：激活 WatchConnectivity 并注册手表设定指令的处理者
        // （手表只发 {间隔, 每边档数}，建网格与推送仍在本机完成，token 不出手表）。
        WatchBridge.shared.activate()
        WatchBridge.shared.onSetGridCommand = { [weak self] step, perSide in
            await self?.handleWatchSetGrid(step: step, perSide: perSide)
                ?? (false, "手机端还没准备好")
        }
        WatchBridge.shared.onCloseAll = { [weak self] in
            await self?.handleWatchCloseAll()
                ?? ["ok": false, "message": "手机端还没准备好"]
        }
        WatchBridge.shared.credentialsProvider = { [weak self] in
            guard let self, self.isUnlocked, !self.token.isEmpty else { return nil }
            return (self.baseURL, self.token)
        }
        // 手表打开时即时要价：绕过来源开关现取一次 Swiss（手表
        // 显示的本来就是 Swiss 口径），取到顺带更新本机 swissPrice。
        WatchBridge.shared.onPriceRequest = { [weak self] in
            guard let quote = try? await SwissquoteClient.shared.fetchQuote(),
                  quote.price > 0 else { return nil }
            await MainActor.run { self?.swissPrice = quote.price }
            return quote.price
        }
    }

    func onAppear() {
        guard isUnlocked else { return }
        startLoops()
    }

    func unlock() async {
        authError = nil
        let t = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = baseURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !t.isEmpty else {
            authError = "请输入 API Token"
            return
        }
        guard !base.isEmpty else {
            authError = "请输入 Cloudflare 地址"
            return
        }

        busy = true
        defer { busy = false }
        do {
            try await CloudflareClient.shared.unlock(baseURL: base, token: t)
            token = t
            baseURL = base
            KeychainStore.saveToken(t)
            KeychainStore.saveBaseURL(base)
            tokenInput = ""
            isUnlocked = true
            startLoops()
            showToast("已解锁", error: false)
        } catch {
            authError = error.localizedDescription
            isUnlocked = false
        }
    }

    func logout() {
        stopLoops()
        KeychainStore.clearToken()
        token = ""
        tokenInput = ""
        alerts = []
        eaPrice = 0
        swissPrice = 0
        isUnlocked = false
        authError = nil
        LocalCache.clear()
    }

    func startLoops() {
        stopLoops()
        // 打开/回到 app 时先立刻取一次价刷新显示，不等任何间隔
        // （ren 2026-11-19 要求）：Swiss 报价与云端状态各走一个任务
        // 并行取、互不等待——旧写法把 Swiss 排在云端状态后面，慢
        // 网络下要多等几秒才见新价。之后再按各自间隔轮询。
        Task { await refreshSwissPrice() }
        Task { await refreshCloudState() }
        // 每次打开都把当前凭据再同步一次给手表（手表设定直发
        // 服务器用）；refreshCloudState 同时会把服务器上的最新
        // 设定（网格+间隔，含手表刚改的）刷回本机显示。
        WatchBridge.shared.pushCredentialsToWatch(baseURL: baseURL, token: token)
        // 定时刷新云端状态：EA 推送价格、在线小圆点（连上后变绿）、已触发的行变成“已用”。
        let cloudNanos = UInt64(Self.cloudPollSeconds * 1_000_000_000)
        cloudTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: cloudNanos)
                await self?.refreshCloudState()
            }
        }
        // Swiss 模式专属的 1 秒报价轮询（ren 2026-10-28 定）：循环常开，
        // refreshSwissPrice 内部按当前来源把关——EA 模式下每秒只是空转不取价。
        swissTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await self?.refreshSwissPrice()
            }
        }
    }

    /// 「提醒事项」菜单里切换实时价格来源：设定后持久化，下次打开默认沿用；
    /// 切到 Swiss 时立刻取一次报价，不等下一个轮询周期。
    func setPriceSource(_ source: PriceSource) {
        priceSource = source
        UserDefaults.standard.set(source.rawValue, forKey: Self.priceSourceKey)
        if source == .swiss {
            Task { await refreshSwissPrice() }
        }
    }

    /// 刷新 Swissquote 黄金报价（仅来源选 Swiss 时才取）；失败静默、保留上次的值。
    func refreshSwissPrice() async {
        // 取价条件（2026-12-05 扩）：来源是 Swiss 时照旧；来源是
        // EA 时若配了手表也取——手机取到后经 WatchBridge 推给
        // 手表，手表优先显示推送价（比手表自己经 iPhone 中继
        // 直连 Swissquote 快得多），直连只作手机没在推时的兜底。
        guard priceSource == .swiss || WatchBridge.shared.watchNeedsPrice else { return }
        if let quote = try? await SwissquoteClient.shared.fetchQuote(), quote.price > 0 {
            swissPrice = quote.price
            WatchBridge.shared.pushPriceToWatch(price: quote.price)
        }
    }

    func stopLoops() {
        cloudTask?.cancel()
        cloudTask = nil
        swissTask?.cancel()
        swissTask = nil
    }

    /// 列表内容指纹（价格+触发+已用），与网页版 alertsFingerprint 同义。
    private static func alertsFingerprint(_ items: [AlertItem]) -> String {
        items.map { "\($0.priceText)|\($0.enabled ? 1 : 0)|\($0.triggered ? 1 : 0)" }
            .joined(separator: ",")
    }

    private func persistState() {
        LocalCache.saveAlerts(alerts)
        LocalCache.saveStep(step)
        LocalCache.savePaused(alertsPaused)
        LocalCache.saveOnline(eaOnline)
    }

    func refreshCloudState() async {
        guard isUnlocked, !token.isEmpty else { return }
        do {
            async let statusReq = CloudflareClient.shared.getStatus(baseURL: baseURL, token: token)
            async let alertsReq = CloudflareClient.shared.getAlerts(baseURL: baseURL, token: token)
            let status = try await statusReq
            let alertsPayload = try await alertsReq
            // 与网页版一致：优先用 /api/status 一并带回的 alerts（与状态同一快照，
            // 是 EA/网站正在用的那份）；/api/alerts 只在 status 没带列表时兜底。
            let remoteDTOs = status.alerts ?? alertsPayload.alerts
            eaOnline = status.ea_online == true
            alertsPaused = status.paused == true || status.alerts_enabled == false
            if let ns = status.notify_split { notifySplit = ns }
            if let ub = status.use_bark { useBark = ub }
            if let ss = status.sync_seconds { eaSyncSeconds = ss }
            eaDesiredSyncSeconds = status.desired_sync_seconds
            // 恢复提示优先于节流提示（ren 2026-12-09 定）：刷到
            // 更新的恢复时间戳就弹「已恢复」，并把同一轮的节流
            // 提示一并标记已读，避免先弹节流再弹恢复。
            if let r = status.restore_notice_at, r > 0,
               r > UserDefaults.standard.double(forKey: "restoreNoticeShownAt") {
                UserDefaults.standard.set(r, forKey: "restoreNoticeShownAt")
                if let t = status.throttle_notice_at, t > 0 {
                    let shown = UserDefaults.standard.double(forKey: "throttleNoticeShownAt")
                    if t > shown {
                        UserDefaults.standard.set(t, forKey: "throttleNoticeShownAt")
                    }
                }
                showRestoreNotice = true
            } else if let at = status.throttle_notice_at, at > 0,
               at > UserDefaults.standard.double(forKey: "throttleNoticeShownAt") {
                // 夜间节流提示：刷到的节流时间戳比本地已提示过的
                // 更新，就弹一次窗（同一事件只弹一次）。
                UserDefaults.standard.set(at, forKey: "throttleNoticeShownAt")
                showThrottleNotice = true
            }
            if let p = status.price, p > 0 { eaPrice = p }
            // 生成/保存进行中不要用服务器的旧 step 覆盖用户刚选的新间隔。
            if !busy, let s = status.step, s > 0 { step = s }
            if !alertsDirty {
                let existing = alerts
                let mapped = remoteDTOs.map { dto -> AlertItem in
                    var item = dto.asItem()
                    // 复用稳定身份（id 与价格都对上才算同一行，其次按价格），
                    // 避免刷新时重建行、滚动位置跳回顶部；价格不同绝不继承身份，
                    // 否则新设定的一行会被误认成旧设定同价的那一行。
                    let byId = existing.first(where: { $0.id != nil && $0.id == item.id && $0.priceText == item.priceText })
                    let byPrice = existing.first(where: { $0.priceText == item.priceText })
                    if let match = byId ?? byPrice {
                        item.localID = match.localID
                    }
                    return item
                }
                // 内容指纹没变就不替换列表（同网页版的做法），避免无谓重建行、
                // 以及把刚应用的新设定又换回一份等价/滞后的拷贝。
                if Self.alertsFingerprint(mapped) != Self.alertsFingerprint(existing) {
                    alerts = mapped
                }
            }
            persistState()
        } catch AppError.unauthorized {
            logout()
            authError = "Token 无效"
        } catch {
            // 切入画面/后台刷新失败不弹红色错误提示；3 秒后会自动再刷。
        }
    }

    /// 间隔下拉改动后立刻生效：本地按间隔逻辑直接算出完整网格，一次保存覆盖服务器。
    /// （2026-10-27 实测服务器：POST /api/alerts 与 /api/alerts/auto 都是整表替换、
    /// 不合并，EA 同步也不会把旧设定带回来；截图里的新旧混合出在 app 行视图：
    /// 行按位置（.id(index)）复用 + 行内 @State 价格草稿残留同行号旧值。
    /// 现已拆除草稿——价格直接显示模型值，行身份统一用 AlertItem.rowKey。）
    ///
    /// 间隔逻辑（ren 定版）：先确定当前显示价格（来源可选 EA/Swiss）的整数部分（只取整数、小数直接舍去，
    /// 不是四舍五入），以这个整数为起点，往小按间隔设 7 个、往大按间隔设 7 个，
    /// 加上起点本身共 15 个；全部设完后按价格升序排序显示。
    /// 除起点外其余全部设为有效（触发），起点设为关闭（现价就在该点附近，避免立即触发）。
    ///
    /// 推送顺序（ren 定版）：价格定下来、网格算好后，先把新网格刷新到画面上；
    /// 之后等到下一次推送时间（一个 3 秒同步周期，EA 同步与云端轮询都是 3 秒）
    /// 再把这份网格推给服务器。等待期间 busy+alertsDirty 保持锁定，
    /// 后台轮询不许用服务器上的旧设定盖掉画面刚显示的新网格。
    /// 推送失败时画面不回退：新网格继续留在画面上、保持锁定，用户可点「保存」重试。
    ///
    /// 「立刻刷新」的关键：定价直接用画面上正在显示的价格（displayPrice 按所选来源取 EA 推送价或 Swiss 报价，本来就由
    /// 3 秒轮询保持最新），算网格、换列表全部在第一个 await 之前同步完成——
    /// 旧版先 await 一次网络刷新才换列表，画面要等网络回来才动，
    /// 看起来就像等到下一次价格更新才刷新（ren 21:35 实测反馈）。
    func applyStep(_ value: Double) async {
        let previousStep = step
        let wasDirty = alertsDirty
        step = value
        persistState()

        busy = true
        defer { busy = false }
        alertsDirty = true

        // 价格就此定下：用画面当前显示的价格（按所选来源：EA 推送价或 Swiss 报价），
        // 不先等网络。
        var price = displayPrice
        if price <= 0 {
            // 只有当前来源还从未取到过价（画面显示 --）时，才现取一次兜底。
            if priceSource == .ea {
                await refreshCloudState()
            } else {
                await refreshSwissPrice()
            }
            price = displayPrice
        }
        guard price > 0 else {
            alertsDirty = wasDirty
            step = previousStep
            persistState()
            showToast(priceSource == .ea ? "还没有 EA 价格" : "还没有 Swiss 价格", error: true)
            return
        }

        let grid = classifyNotify(Self.buildGrid(centerPrice: price, step: value), currentPrice: price)

        // 第一步：立刻刷新画面——新网格当场显示，不等网络、不等下一次价格更新。
        alerts = grid
        persistState()

        // 第二步：等下一次推送时间到（一个 3 秒周期）再推给服务器。
        try? await Task.sleep(nanoseconds: UInt64(Self.cloudPollSeconds * 1_000_000_000))

        do {
            let data = try await CloudflareClient.shared.saveAlerts(
                baseURL: baseURL,
                token: token,
                alerts: grid,
                step: value
            )
            // 推送完成：服务器回显与画面网格内容一致时保留画面这份、不再整表替换，
            // 避免推送后画面无谓地再重建一次；不一致时才以服务器回显为准。
            let echoed = (data.alerts ?? []).map { $0.asItem() }
            if !echoed.isEmpty, Self.alertsFingerprint(echoed) != Self.alertsFingerprint(grid) {
                alerts = echoed
            }
            alertsDirty = false
            persistState()
            flashDone()
        } catch {
            // 已先刷新画面，失败也不把画面退回旧设定；保持锁定防轮询盖回，
            // 提示后用户可点「保存」把画面这份网格重试推送。
            alertsDirty = true
            persistState()
            showToast(error.localizedDescription, error: true)
        }
    }

    /// 手表一键全平（ren 2026-11-18 改定：即发即走）：只把一次性
    /// 指令 POST 给服务器就返回，不轮询、不等 EA 执行结果——EA 在
    /// 下一次 3 秒同步时领走执行。回执自带 EA 当下是否在线，
    /// 不在线时如实回话（这个信息不额外花时间）。
    func handleWatchCloseAll() async -> [String: Any] {
        guard isUnlocked, !token.isEmpty else {
            return ["ok": false, "message": "手机端未解锁，先在手机上打开提醒事项"]
        }
        do {
            let cmd = try await CloudflareClient.shared.sendCloseAllCommand(baseURL: baseURL, token: token)
            if cmd.ea_online == false {
                return ["ok": false, "message": "EA 不在线，指令没人执行"]
            }
            return ["ok": true, "message": "平仓指令已发送"]
        } catch {
            return ["ok": false, "message": "指令没发出去，检查手机网络"]
        }
    }

    /// 手表端发来的设定指令（ren 2026-11-15 定：执行留在手机上）：
    /// 与 applyStep 同一套流程——定价用画面现价、先把新网格刷到画面上、
    /// 等一个 3 秒周期再 POST——区别只是间隔与每边档数来自手表，
    /// 且结果要回传给手表显示。每边档数钳在 1...7（共最多 15 行，
    /// 与 maxAlerts 一致）；手表只会发 3/5/7。
    func handleWatchSetGrid(step newStep: Double, perSide: Int) async -> (Bool, String) {
        guard isUnlocked, !token.isEmpty else {
            return (false, "手机端未解锁，先在手机上打开提醒事项")
        }
        let side = min(max(perSide, 1), 7)
        let previousStep = step
        let wasDirty = alertsDirty
        step = newStep
        persistState()

        busy = true
        defer { busy = false }
        alertsDirty = true

        var price = displayPrice
        if price <= 0 {
            if priceSource == .ea {
                await refreshCloudState()
            } else {
                await refreshSwissPrice()
            }
            price = displayPrice
        }
        guard price > 0 else {
            alertsDirty = wasDirty
            step = previousStep
            persistState()
            return (false, "手机上还没有价格")
        }

        let grid = classifyNotify(Self.buildGrid(centerPrice: price, step: newStep, perSide: side), currentPrice: price)
        alerts = grid
        persistState()

        try? await Task.sleep(nanoseconds: UInt64(Self.cloudPollSeconds * 1_000_000_000))

        do {
            let data = try await CloudflareClient.shared.saveAlerts(
                baseURL: baseURL,
                token: token,
                alerts: grid,
                step: newStep
            )
            let echoed = (data.alerts ?? []).map { $0.asItem() }
            if !echoed.isEmpty, Self.alertsFingerprint(echoed) != Self.alertsFingerprint(grid) {
                alerts = echoed
            }
            alertsDirty = false
            persistState()
            flashDone()
            return (true, "已设定 · 间隔 \(String(format: "%g", newStep)) · 共 \(grid.count) 个")
        } catch {
            alertsDirty = true
            persistState()
            return (false, error.localizedDescription)
        }
    }

    /// 按间隔逻辑本地生成网格（ren 定版，严格按此顺序）：
    /// 1. 起点 = 当前价的整数部分（Int 直接截断小数，不四舍五入；
    ///    例：4013.80 的起点是 4013，不是 4014。服务器 /api/alerts/auto 同样用 4013，
    ///    旧版用 rounded() 四舍五入是小数 ≥.5 时整格错位 1 的根源）；
    /// 2. 从起点往小设 perSide 个：起点 − 间隔×1...perSide；
    /// 3. 从起点往大设 perSide 个：起点 + 间隔×1...perSide；
    ///    （perSide 默认 7；手表端可选 3/5/7，手机端沿用 7。）
    /// 4. 全部设完后按价格升序排序。
    /// 起点关闭（enabled=false），其余全部触发（enabled=true），均未触发过。
    private static func buildGrid(centerPrice: Double, step: Double, perSide: Int = 7) -> [AlertItem] {
        let start = Double(Int(centerPrice))
        var points: [(price: Double, isStart: Bool)] = [(start, true)]
        for i in 1...perSide {
            points.append((start - step * Double(i), false))
        }
        for i in 1...perSide {
            points.append((start + step * Double(i), false))
        }
        return points
            .sorted { $0.price < $1.price }
            .map { point in
                AlertItem(
                    id: nil,
                    priceText: String(format: "%.2f", point.price),
                    enabled: !point.isStart,
                    triggered: false
                )
            }
    }

    /// 给一批提醒打主/副通知标记（ren 2026-12-02 定，app 设定时
    /// 分类）：按保存当下的现价与持仓方向（最近一次截图解析出的
    /// 方向）逐条判定——sell 时提醒价高于现价 = 价格进一步走坏 =
    /// 主通知，低于现价 = 副通知；buy 时反之（低于现价 = 走坏 =
    /// 主通知）。没有持仓数据、或现价还没有时，一律主通知（宁可
    /// 多响不漏）。标记随提醒存服务器、下发 EA；EA 触发时还要看
    /// 通知方式：分流通知才照标记分主/副，全部通知时主副都走主
    /// 机器人（ren 2026-12-02 特别叮嘱）。
    private func classifyNotify(_ items: [AlertItem], currentPrice: Double) -> [AlertItem] {
        let side = LiquidationViewModel.loadTradeData()?.side
        return items.map { item in
            var item = item
            guard let side, let p = item.priceValue, currentPrice > 0 else {
                item.notifyMain = true
                return item
            }
            switch side {
            case .sell: item.notifyMain = p > currentPrice
            case .buy: item.notifyMain = p < currentPrice
            }
            return item
        }
    }

    /// 截图识别后自动重分类（ren 2026-12-03 定）：持仓方向
    /// （buy/sell）会变，旧标记会跟着过期——每次识别完（打开
    /// app/切回前台时）按最新方向＋当前现价把现有提醒的主/副
    /// 标记重算一遍，按钮颜色与通知分流随之自动对。只改标记：
    /// 价格、开关、已用状态一律不动。标记没变就不写服务器；
    /// 变了就静默保存（不弹提示）；本地有未保存修改时只改内存
    /// 里的标记（颜色先对），等手动保存时一并落盘。
    func reclassifyAlertsAfterRecognition() async {
        guard !busy else { return }
        await reclassifyCore()
    }

    /// 重分类本体：按最新方向＋当前现价重算全部提醒的主/副
    /// 标记，整表算好后一次性写回（颜色一步到位，不逐行闪）。
    /// 识别后自动重分类与「通知方式切到分流时按现价重设颜色」
    /// （ren 2026-12-03 续定）共用这一份。
    private func reclassifyCore() async {
        // 先拉一次服务器最新状态再分类、保存（2026-12-03 修）：
        // 本地列表可能还不知道某条提醒刚被 EA 触发过，拿旧列表
        // 整表静默存回去会把已用提醒复活——实证：3651 在 14:04
        // 触发并标记已用，14:05 一次静默保存把它复活，14:06
        // 同一条又重复通知了一次。refreshCloudState 在有未保存
        // 修改（alertsDirty）时不会覆盖本地、而那种情况下下面
        // 本来就不写服务器，所以先刷新对两条路都安全。
        await refreshCloudState()
        guard !alerts.isEmpty, displayPrice > 0 else { return }
        let updated = classifyNotify(alerts, currentPrice: displayPrice)
        guard zip(updated, alerts).contains(where: { $0.notifyMain != $1.notifyMain }) else { return }
        alerts = updated
        persistState()
        guard !alertsDirty else { return }
        do {
            let data = try await CloudflareClient.shared.saveAlerts(
                baseURL: baseURL, token: token, alerts: updated, step: step
            )
            if let serverAlerts = data.alerts {
                alerts = serverAlerts.map { $0.asItem() }
                persistState()
            }
        } catch {
            // 静默保存失败：标记先留在本地并标脏，防状态同步拿
            // 服务器的旧标记把颜色刷回去；下次手动保存会带上。
            alertsDirty = true
        }
    }

    func saveAlerts() async {
        for item in alerts {
            guard let p = item.priceValue, p > 0 else {
                showToast("存在无效价格：\(item.priceText)", error: true)
                return
            }
        }
        guard alerts.count <= Self.maxAlerts else {
            showToast("最多 \(Self.maxAlerts) 个提醒", error: true)
            return
        }
        busy = true
        defer { busy = false }
        do {
            let data = try await CloudflareClient.shared.saveAlerts(
                baseURL: baseURL,
                token: token,
                alerts: classifyNotify(alerts, currentPrice: displayPrice),
                step: step
            )
            alerts = (data.alerts ?? []).map { $0.asItem() }
            alertsDirty = false
            persistState()
            flashDone()
        } catch {
            showToast(error.localizedDescription, error: true)
        }
    }

    /// 按当前显示价格与当前间隔重新生成整份网格（与改间隔同一套 buildGrid
    /// 逻辑）：定价用画面现价，所选来源还没取到价时现取一次兜底；
    /// 仍取不到价则提示并返回 nil，画面列表保持不动。
    private func regeneratedGrid() async -> [AlertItem]? {
        var price = displayPrice
        if price <= 0 {
            if priceSource == .ea {
                await refreshCloudState()
            } else {
                await refreshSwissPrice()
            }
            price = displayPrice
        }
        guard price > 0 else {
            showToast(priceSource == .ea ? "还没有 EA 价格" : "还没有 Swiss 价格", error: true)
            return nil
        }
        // 返回前先按同一定价把主/副算好（ren 2026-12-03 定）：
        // 「全设定」把网格一次性写回画面，若标记还是 buildGrid
        // 的默认全主，会先整表变红、等保存时分类完再一部分变
        // 蓝——先算好再显示，只呈现最终颜色一帧。
        return classifyNotify(Self.buildGrid(centerPrice: price, step: step), currentPrice: price)
    }

    /// 「全设定」：先按现价与间隔重新计算全部通知，再按网格默认状态设定
    /// （第 8 项即网格起点保持关闭、其余全部打开、已触发标记清零），
    /// 立即保存到服务器（ren 2026-10-28 改定）。
    func enableAllAlerts() async {
        alertsDirty = true
        guard let grid = await regeneratedGrid() else { return }
        alerts = grid
        persistState()
        await saveAlerts()
    }

    /// 「全取消」：把全部提醒关掉（价格保留、已触发标记一并清零），
    /// 立即保存到服务器生效（ren 2026-11-29）。
    func disableAllAlerts() async {
        guard !alerts.isEmpty else { return }
        for index in alerts.indices {
            alerts[index].enabled = false
            alerts[index].triggered = false
        }
        alertsDirty = true
        persistState()
        await saveAlerts()
    }

    func togglePause() async {
        busy = true
        defer { busy = false }
        do {
            let data = try await CloudflareClient.shared.setPaused(
                baseURL: baseURL,
                token: token,
                paused: !alertsPaused
            )
            alertsPaused = data.paused ?? !alertsPaused
            persistState()
        } catch {
            showToast(error.localizedDescription, error: true)
        }
    }

    /// 切换通知方式（全部通知 ⇄ 分流通知）：写服务器 settings，
    /// EA 下一次同步（约 3 秒）就按新方式发。颜色联动（ren
    /// 2026-12-03 定）：切到全部通知时按钮一律素玻璃（行视图按
    /// notifySplit 渲染，不动标记）；切到分流时按当前价格把
    /// 全部提醒的主/副重算一遍、整表一次性写回显示颜色。
    func setNotifySplit(_ split: Bool) async {
        guard split != notifySplit else { return }
        busy = true
        defer { busy = false }
        do {
            let data = try await CloudflareClient.shared.setNotifySplit(
                baseURL: baseURL,
                token: token,
                split: split
            )
            notifySplit = data.notify_split ?? split
            if notifySplit {
                await reclassifyCore()
            }
        } catch {
            showToast(error.localizedDescription, error: true)
        }
    }

    /// 切换通知通道（Telegram ⇄ Bark，二选一）：写服务器
    /// settings，EA 下一次同步（约 3 秒）领走——Bark 通道时
    /// EA 跳过 Telegram 发送、改由服务器在触发上报时转发
    /// Bark；Telegram 通道时服务器不转发。与分流方式无关，
    /// 通道内仍按分流/全部决定响或静音。
    func setUseBark(_ bark: Bool) async {
        guard bark != useBark else { return }
        busy = true
        defer { busy = false }
        do {
            let data = try await CloudflareClient.shared.setUseBark(
                baseURL: baseURL,
                token: token,
                useBark: bark
            )
            useBark = data.use_bark ?? bark
        } catch {
            showToast(error.localizedDescription, error: true)
        }
    }

    /// 在 app 里直接设 EA 同步间隔（ren 2026-12-09 定）：
    /// 写服务器 settings，Mac 守护 15 分钟内落到间隔文件，
    /// EA v1.24 起下次同步也会自己领走。触发判定走 tick、
    /// 不受同步间隔影响，这里改的只是服务器往返频率。
    func setEaSyncInterval(_ seconds: Int) async {
        guard seconds != (eaDesiredSyncSeconds ?? eaSyncSeconds) else { return }
        busy = true
        defer { busy = false }
        do {
            let data = try await CloudflareClient.shared.setSyncInterval(
                baseURL: baseURL,
                token: token,
                seconds: seconds
            )
            eaDesiredSyncSeconds = data.desired_sync_seconds ?? seconds
            showToast("同步间隔已提交：\(seconds) 秒（稍后生效）", error: false)
        } catch {
            showToast(error.localizedDescription, error: true)
        }
    }

    func toggleArm(at index: Int) {
        guard alerts.indices.contains(index) else { return }
        var item = alerts[index]
        item.enabled.toggle()
        if item.enabled {
            item.triggered = false
            // 未选中→选中（开启）这一刻，按当前价格把这一条的
            // 主/副重新判定一次（ren 2026-12-03 定）：按钮颜色
            // 读的就是这个标记、会立刻跟着变；分流标记随提醒
            // 一起保存、下发 EA。用与整表保存相同的分类规则
            // （classifyNotify），无持仓数据/无现价时默认主。
            // 先在副本上把开关、已用、主/副都定好，最后一次性
            // 写回（ren 2026-12-03 续定）：分步改会先以旧标记
            // 渲染一帧（旧标记多为主=红），出现「先变红、再变成
            // 最终色」的两段闪变；一次性写回只有最终状态一帧。
            item = classifyNotify([item], currentPrice: displayPrice)[0]
        }
        alerts[index] = item
        alertsDirty = true
    }

    func deleteAlert(at index: Int) {
        guard alerts.indices.contains(index) else { return }
        alerts.remove(at: index)
        alertsDirty = true
    }

    func updatePrice(at index: Int, text: String) {
        guard alerts.indices.contains(index) else { return }
        // 行视图 onAppear 会回显一次相同价格，此时不应标记 dirty；
        // 只有用户真正改了价格才标记，避免云端刷新被挡住、已触发状态无法更新。
        guard alerts[index].priceText != text else { return }
        alerts[index].priceText = text
        alertsDirty = true
    }

    func flashDone() {
        doneFlash = true
        doneFlashTask?.cancel()
        doneFlashTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if !Task.isCancelled {
                doneFlash = false
            }
        }
    }

    func showToast(_ message: String, error: Bool) {
        toast = message
        toastIsError = error
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            if !Task.isCancelled {
                toast = nil
            }
        }
    }

}
