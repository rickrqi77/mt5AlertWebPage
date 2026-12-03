import SwiftUI

struct AlertRowView: View {
    let index: Int
    let item: AlertItem
    /// 这一行「到达通知价时的盈亏」（按当前模式公式算好后传入）；
    /// 算不出时为 nil，显示 --。
    let pnl: Double?
    /// 这一行「到达通知价时的剩余资金」= 当前结余 + 该行盈亏（价格到该行
    /// 那一刻的净值，MainView 算好传入）；算不出时为 nil，显示 --。
    /// 2026-11-29 ren 改定：盈亏与剩余资金同时显示（盈亏在上、剩余资金
    /// 在下），取代构建 66/67 的切换按钮——两个数都常驻，不再二选一。
    let remaining: Double?
    /// 当前实际结余：剩余资金的着色基准（比它少 = 红、多 = 蓝、相等 = 主色，
    /// ren 2026-11-27 定，改双显后沿用）。
    let balance: Double
    /// 本行高度：MainView 按面板可见高度 ÷ 8 算好传入，保证面板里正好
    /// 显示 8 行（ren 2026-11-29 定）。
    let rowHeight: CGFloat
    /// 日元模式下金额只显示整数、不带小数（ren 2026-10-30：日元金额大、
    /// MT5 本身也只显示整数日元）；美元模式仍显示两位小数。盈亏与
    /// 剩余资金同口径。
    let pnlInteger: Bool
    /// 是否在行上方画顶部分割线：只有列表第一行需要（每行下方一条线、
    /// 第一行上方再补一条，ren 2026-10-28 定）。分页时代（构建 25）曾
    /// 按每页首行画，改回一页内滚动后回到全表第一行。
    var showsTopDivider: Bool = false
    let onPriceChange: (String) -> Void
    let onToggleArm: () -> Void
    /// 当前通知方式是否为「分流通知」：分流时开着的按钮按
    /// 主/副分红/蓝；「全部通知」时开着的按钮统一蓝绿色
    /// （ren 2026-12-03 定）。
    var splitColoring: Bool = true

    // 注意：价格不设 @State 草稿。草稿是历次「新旧混合」的根源——行视图按位置
    // 复用时草稿残留上一份设定同位置的价格（2026-10-27 21:35 截图实证：第 5 行起
    // 逐行显示的正是旧 step3 网格在相同行号上的旧值），靠 onAppear/task/onChange
    // 同步总有行漏掉。改为直接绑定模型值：模型是什么价，画面就显示什么价，
    // 没有第二份状态可以残留。
    /// 价格字段直接读写模型：读 = item.priceText，写 = 用户编辑时回传模型。
    private var priceBinding: Binding<String> {
        Binding(get: { item.priceText }, set: { onPriceChange($0) })
    }

    var body: some View {
        HStack(spacing: 8) {
            // 序号：只显示数字、不带句号；最多两位，固定尺寸保证显示完整不截断。
            Text("\(index + 1)")
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)

            // 价格数字：无背景框，与背景同色（整行不要独立底色，ren 23:10 定版）。
            // 改价只靠点开编辑：整行左右滑调价已删除（ren 2026-11-17 定），
            // 行上不挂任何拖动手势，列表滚动（构建 26 起）无手势争抢。
            SelectAllPriceField(text: priceBinding)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(minWidth: 108, maxWidth: 108, minHeight: 36, alignment: .leading)
            .contentShape(Rectangle())

            // 中间一列上下两数（ren 2026-11-29 改定）：上 = 盈亏、下 = 剩余
            // 资金，同列右对齐、行距 3（等宽数字右对齐后小数点上下对齐，
            // ren 2026-11-29 追加定）。宽度给足以原字体大小完整显示大数字
            //（如 -12345.67），不许缩小字体。通知价一变（编辑改价写回模型），
            // 两数随画面重算同步跟着变（值由 MainView 算好传入）。
            VStack(alignment: .trailing, spacing: 3) {
                Text(pnlText)
                    .font(.body.monospacedDigit().weight(.semibold))
                    .foregroundStyle(pnlColor)
                    .lineLimit(1)
                Text(remainingText)
                    .font(.body.monospacedDigit().weight(.semibold))
                    .foregroundStyle(remainingColor)
                    .lineLimit(1)
            }
            .frame(minWidth: 100, maxWidth: 100, alignment: .trailing)

            Spacer(minLength: 0)

            // 触发按钮：宽一点，固定在这一行最右边、右对齐。
            Button(armTitle) { onToggleArm() }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 15)
                .padding(.vertical, 5)
                .frame(minWidth: 74)
                .glassButton(tint: armTint, fallback: armColor)
                .foregroundStyle(armForeground)
                .animation(.easeInOut(duration: 0.3), value: armColorKey)
        }
        // 行高由 MainView 按面板高度算好传入（面板正好 8 行，ren
        // 2026-11-29）：HStack 默认垂直居中，价格、序号、按钮、两数列
        // 都自动上下居中，不再靠内边距凑高度（旧版自然高约 51 已作废）。
        .frame(height: rowHeight)
        // 行底色与画面背景同色（appBackground：深色黑，浅色略压亮度的浅灰）。
        .background(Color.appBackground)
        // 行间分割线（ren 2026-10-28 要求）：每一行下方画一条线，列表
        // 第一行上方也画一条（最后一行下方的线就是它自己的底线）。用
        // overlay 画，不占布局尺寸，不影响行高。
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.25))
                .frame(height: 1)
        }
        .overlay(alignment: .top) {
            if showsTopDivider {
                Rectangle()
                    .fill(Color.primary.opacity(0.25))
                    .frame(height: 1)
            }
        }
    }

    private var pnlText: String {
        guard let pnl else { return "--" }
        return pnlInteger ? String(format: "%.0f", pnl) : String(format: "%.2f", pnl)
    }

    private var remainingText: String {
        guard let remaining else { return "--" }
        return pnlInteger ? String(format: "%.0f", remaining) : String(format: "%.2f", remaining)
    }

    private var pnlColor: Color {
        guard let pnl else { return .secondary }
        if pnl > 0 {
            // 正数用蓝色（系统蓝）：原深色绿/浅色蓝，ren 2026-10-28 改定统一蓝色系。
            return Color(uiColor: .systemBlue)
        }
        if pnl < 0 { return Color(red: 0.9, green: 0.4, blue: 0.35) }
        return Color.primary.opacity(0.55)
    }

    /// 剩余资金着色：与当前实际结余比——少用红色、多用蓝色、相等用主色
    /// （ren 2026-11-27 定，双显后沿用）。
    private var remainingColor: Color {
        guard let remaining else { return .secondary }
        if remaining < balance { return Color(red: 0.9, green: 0.4, blue: 0.35) }
        if remaining > balance { return Color(uiColor: .systemBlue) }
        return .primary
    }

    private var armTitle: String {
        if !item.enabled && item.triggered { return "已用" }
        return item.enabled ? "提醒" : "关闭"
    }

    /// 「全部通知」方式下开着的按钮的统一色：蓝绿色（ren
    /// 2026-12-03 续定，取代同日早先「全部通知一律素玻璃」）。
    private static let allModeColor = Color(red: 0.30, green: 0.85, blue: 0.72)

    // 主/副配色（ren 2026-12-02 定、2026-12-03 多次改定）：
    // 颜色只出现在开着的按钮上——「分流通知」时按主/副分色
    // （主通知走坏侧红、副通知蓝）；「全部通知」时不分主副、
    // 统一蓝绿色。关掉（含已用）一律素色、不留残色。
    private var armColor: Color {
        if item.enabled {
            if splitColoring {
                return item.notifyMain ? Color(uiColor: .systemRed) : Color.appButton
            }
            return Self.allModeColor
        }
        if item.triggered {
            return Color.primary.opacity(0.18)
        }
        return Color.primary.opacity(0.12)
    }

    /// 玻璃染色：与 armColor 同口径——开着时分流染红/蓝、
    /// 全部通知染蓝绿色；关闭/已用一律素玻璃（低版本回退填充
    /// 用 armColor，见 glassButton）。
    private var armTint: Color? {
        if item.enabled {
            if splitColoring {
                return item.notifyMain ? Color(uiColor: .systemRed) : Color.appButton
            }
            return Self.allModeColor
        }
        return nil
    }

    /// 颜色动画键（ren 2026-12-03 定：颜色变化加动态变色
    /// 效果）：开关、已用、主/副、通知方式任一变化，按钮颜色
    /// 都以 0.3 秒渐变到新色，不硬切。
    private var armColorKey: String {
        "\(item.enabled)-\(item.triggered)-\(item.notifyMain)-\(splitColoring)"
    }

    /// 按钮文字色：红/蓝底上用白字；蓝绿色底是浅色、用深字
    /// 才看得清；灰底（关闭/已用）随外观用主色/次色。
    private var armForeground: Color {
        if item.enabled {
            return splitColoring ? .white : Color.black.opacity(0.85)
        }
        if item.triggered { return .secondary }
        return .primary
    }
}
