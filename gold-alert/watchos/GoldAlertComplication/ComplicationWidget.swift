import WidgetKit
import SwiftUI

/// 表盘复杂功能（点按即打开手表端 App，WidgetKit 复杂功能的默认行为）：
/// 圆形/矩形/行内/边角四种样式都支持。2026-11-18 ren 改定：**固定
/// 显示数字「8」**（取代构建 19–25 的铃铛图标方案；更早是价格数字
/// 方案）——复杂功能就是个打开 app 的入口，内容固定不变。
/// 2026-11-30 ren 再改定：**不用「8」了，固定显示一个叉（xmark）**，
/// 且必须在表盘上看得清——粗体亮红色，不许再用暗色（「8」那版他
/// 嫌底太黑看不清）。仍是全静态、不刷新（同日他否决了抬腕刷新方案，
/// 维持原做法）。
/// 2026-12-05 ren 三改定：**叉换成白色圆圈**（SF Symbol circle、
/// 粗体、纯白），其余不变。
/// 构建 21 起时间线改**全静态**：内容不需要任何数据，provider 不再
/// 联网取价、policy 为 .never。原因（ren 构建 19 实测、照片实证）：
/// 原 provider 的 snapshot/timeline 都要先等 Swissquote 网络请求
/// （10 秒超时），手表端网络常完不成，WidgetKit 预算耗尽后表盘就
/// 一直显示系统占位灰条（矩形位是一条灰色横条）、真实内容画不出
/// 来。静态时间线即时完成，占位条随之消失。
struct PriceEntry: TimelineEntry {
    let date: Date
}

struct PriceProvider: TimelineProvider {
    func placeholder(in context: Context) -> PriceEntry {
        PriceEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (PriceEntry) -> Void) {
        completion(PriceEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PriceEntry>) -> Void) {
        completion(Timeline(entries: [PriceEntry(date: Date())], policy: .never))
    }
}

struct ComplicationView: View {
    @Environment(\.widgetFamily) private var family
    var entry: PriceEntry

    /// 固定显示一个白色圆圈（ren 2026-12-05 定，取代 2026-11-30
    /// 的红色叉）：SF Symbol circle、粗体、纯白，在系统标准深色
    /// 复杂功能底上醒目。字号按样式给：矩形位最大、圆形次之、
    /// 边角与行内较小（沿用叉那版的字号）。
    /// 背景仍用系统标准复杂功能底 AccessoryWidgetBackground（灰黑色，
    /// 与其他复杂功能一致）；行内样式没有底、不加。
    var body: some View {
        ZStack {
            if family != .accessoryInline {
                AccessoryWidgetBackground()
            }
            Image(systemName: "circle")
                .font(.system(size: fontSize, weight: .bold))
                .foregroundStyle(.white)
        }
    }

    private var fontSize: CGFloat {
        switch family {
        case .accessoryRectangular: return 32
        case .accessoryCircular: return 24
        case .accessoryCorner: return 20
        default: return 17
        }
    }
}

@main
struct GoldAlertComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "GoldAlertComplication", provider: PriceProvider()) { entry in
            ComplicationView(entry: entry)
        }
        .configurationDisplayName("金价")
        .description("点按打开手表端，选间隔推送到 EA。")
        .supportedFamilies([
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
            .accessoryCorner,
        ])
    }
}
