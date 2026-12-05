import Foundation
import WatchConnectivity

/// 手机与手表的桥（ren 2026-11-15 定：执行留在手机上）：
/// 手表只把 {间隔, 每边档数} 经 sendMessage 发过来，手机用现有的建网格
/// 逻辑生成网格并 POST /api/alerts，再把结果回传给手表显示。
/// token 和服务器地址只留在手机上，不同步给手表。
@MainActor
final class WatchBridge: NSObject, WCSessionDelegate {
    static let shared = WatchBridge()

    /// 手表设定指令的处理者，由 AppViewModel 在 init 时注册：
    /// 入参 (间隔, 每边档数)，返回 (是否成功, 给手表显示的结果文案)。
    var onSetGridCommand: ((Double, Int) async -> (Bool, String))?

    /// 手表一键全平的处理者（下指令即返回，不等 EA 结果），
    /// 返回直接回给手表的字典。
    var onCloseAll: (() async -> [String: Any])?

    /// 手表打开时即时要价的处理者（AppViewModel 注册）：现取
    /// 一次 Swiss 价返回（取不到返回 nil）。手表打开 app 时与
    /// 自身直连并行抢价，谁先到用谁（2026-12-06 加）。
    var onPriceRequest: (() async -> Double?)?

    /// 当前凭据提供者（AppViewModel 注册）：会话刚激活完成时若
    /// 已有凭据，顺手同步一次给手表，堵住「解锁时会话还没激活、
    /// 同步被跳过」的时序缝。
    var credentialsProvider: (() -> (baseURL: String, token: String)?)?

    /// 最近一次同步给手表的凭据与推送过的价格：applicationContext
    /// 是整份替换的，写价格时必须把凭据一起带上、反之亦然，
    /// 否则后写的一份会把先前那份冲掉（2026-12-05 价格推送接入）。
    private var lastCredentials: (baseURL: String, token: String)?
    private var lastPrice: Double = 0

    /// 是否有手表在等手机推价（已激活会话＋已配对＋手表端装了
    /// 本 app）：AppViewModel 据此决定 EA 来源时要不要也取 Swiss
    /// 价——取了就是为了推给手表（ren 2026-12-05 定：手表价格改
    /// 手机推送，手表直连 Swissquote 只作兜底）。
    var watchNeedsPrice: Bool {
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        return session.activationState == .activated
            && session.isPaired && session.isWatchAppInstalled
    }

    private override init() {
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    /// 把服务器地址+token 同步给手表（ren 2026-11-20 改定：手表
    /// 设定直发服务器，不再经手机中转）。走 applicationContext：
    /// 系统持久保存、手表 app 下次打开也必送达，解锁后与每次打开
    /// app 时各推一次，保证手表上存的始终是当前凭据。
    func pushCredentialsToWatch(baseURL: String, token: String) {
        guard WCSession.isSupported(), !baseURL.isEmpty, !token.isEmpty else { return }
        lastCredentials = (baseURL, token)
        writeApplicationContext()
    }

    /// 把最新 Swiss 价推给手表（ren 2026-12-05 定）：手表 app
    /// 开着且可达时走 sendMessage 即时送达；同时把价格写进
    /// applicationContext，手表 app 没开着时下次打开也能先拿到
    /// 一个近期价格、不用冷启动直连干等。推送节奏跟手机自己的
    /// 1 秒取价循环走（AppViewModel.refreshSwissPrice 成功后调）。
    func pushPriceToWatch(price: Double) {
        guard WCSession.isSupported(), price > 0 else { return }
        lastPrice = price
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        if session.isReachable {
            session.sendMessage(
                ["swissPrice": price, "swissPriceAt": Date().timeIntervalSince1970],
                replyHandler: nil, errorHandler: nil
            )
        }
        writeApplicationContext()
    }

    /// applicationContext 整份写：凭据与最新价格合并在同一份里，
    /// 两个来源谁后写都不会冲掉另一个。
    private func writeApplicationContext() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        var context: [String: Any] = [:]
        if let c = lastCredentials {
            context["apiBaseURL"] = c.baseURL
            context["apiToken"] = c.token
        }
        if lastPrice > 0 {
            context["swissPrice"] = lastPrice
            context["swissPriceAt"] = Date().timeIntervalSince1970
        }
        guard !context.isEmpty else { return }
        try? session.updateApplicationContext(context)
    }

    // MARK: - WCSessionDelegate

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        guard activationState == .activated else { return }
        Task { @MainActor in
            if let c = WatchBridge.shared.credentialsProvider?() {
                WatchBridge.shared.pushCredentialsToWatch(baseURL: c.baseURL, token: c.token)
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        WCSession.default.activate()
    }

    /// 手表点「设定并推送」时发来的即时消息：必须回 replyHandler，
    /// 手表靠这个回复显示成功/失败（手机不在附近时消息根本到不了这里，
    /// 手表端会自己报连接失败）。
    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let command = message["command"] as? String
        if command == "closeAll" {
            nonisolated(unsafe) let reply = replyHandler
            Task { @MainActor in
                guard let handler = WatchBridge.shared.onCloseAll else {
                    reply(["ok": false, "message": "手机端还没准备好"])
                    return
                }
                reply(await handler())
            }
            return
        }
        if command == "pricePlease" {
            nonisolated(unsafe) let reply = replyHandler
            Task { @MainActor in
                guard let handler = WatchBridge.shared.onPriceRequest,
                      let price = await handler(), price > 0 else {
                    reply(["ok": false])
                    return
                }
                reply(["swissPrice": price])
                // 顺手把推送流也喂上这个价，手表后续几秒不缺价。
                WatchBridge.shared.pushPriceToWatch(price: price)
            }
            return
        }
        guard command == "setGrid",
              let step = (message["step"] as? NSNumber)?.doubleValue,
              let perSide = (message["perSide"] as? NSNumber)?.intValue else {
            replyHandler(["ok": false, "message": "指令格式不对"])
            return
        }
        // replyHandler 是系统保证只回一次、可跨队列调用的句柄，但
        // Swift 6 并发检查推不出这一点，进 @MainActor Task 前用
        // nonisolated(unsafe) 放行（与史记 WatchBridge 同一处理）。
        nonisolated(unsafe) let reply = replyHandler
        Task { @MainActor in
            guard let handler = WatchBridge.shared.onSetGridCommand else {
                reply(["ok": false, "message": "手机端还没准备好"])
                return
            }
            let (ok, text) = await handler(step, perSide)
            reply(["ok": ok, "message": text])
        }
    }

    /// 排队消息（transferUserInfo）：手表在手机 app 没运行时点间隔/
    /// 全平会走这条通道，消息在手机 app 下次被唤醒/打开时送达。
    /// setGrid 直接执行同一处理者（无回话，执行结果手机上以 toast
    /// 显示）；closeAll 带时间戳，只执行 60 秒内的——过期的排队
    /// 全平宁可丢弃，防旧指令在不合时宜时误平仓。
    nonisolated func session(
        _ session: WCSession,
        didReceiveUserInfo userInfo: [String: Any] = [:]
    ) {
        let command = userInfo["command"] as? String
        if command == "closeAll" {
            let ts = (userInfo["ts"] as? NSNumber)?.doubleValue ?? 0
            guard Date().timeIntervalSince1970 - ts <= 60 else { return }
            Task { @MainActor in
                _ = await WatchBridge.shared.onCloseAll?()
            }
            return
        }
        guard command == "setGrid",
              let step = (userInfo["step"] as? NSNumber)?.doubleValue,
              let perSide = (userInfo["perSide"] as? NSNumber)?.intValue else {
            return
        }
        Task { @MainActor in
            _ = await WatchBridge.shared.onSetGridCommand?(step, perSide)
        }
    }
}
