import SwiftUI
import UIKit

extension Color {
    /// 品牌金：深色模式沿用原来的金色；浅色模式自动加深，
    /// 保证在白底上也看得清。跟随系统外观实时切换。
    ///（目前用于解锁按钮底色等少数保留金色的位置。）
    static let appGold = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.83, green: 0.63, blue: 0.09, alpha: 1)
            : UIColor(red: 0.55, green: 0.40, blue: 0.0, alpha: 1)
    })

    /// 强调文字色：最终价、左上角「提醒事项」与铃铛图标。
    /// 原为深色绿/浅色蓝，ren 2026-10-28 改定：统一用蓝色系（系统蓝），
    /// 且画面已固定深色模式，此色在黑底上就是系统蓝。
    static let appAccentText = Color(uiColor: .systemBlue)

    /// 防窥灰（ren 2026-12-01 定）：隐藏提醒模式下全画面文字改用这个灰，
    /// 自己凑近能看清、旁边人扫一眼看不清（黑底上约 40% 白）。
    static let stealthText = Color(white: 0.40)

    /// 画面背景（ren 2026-10-28 定）：深色模式纯黑；浅色模式不用纯白，
    /// 亮度稍微压低一点点（0.93 的浅灰）。
    static let appBackground = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.black
            : UIColor(white: 0.93, alpha: 1)
    })

    /// 按钮底色：保存按钮与提醒按钮统一用它、配白字。
    /// 原为深色绿/浅色蓝，ren 2026-10-28 改定：统一用蓝色系（系统蓝）。
    static let appButton = Color(uiColor: .systemBlue)
}

extension View {
    /// 按钮玻璃面（iOS 27 的 Liquid Glass 效果，ren 2026-11-29 要求全 app
    /// 按钮适配，其它 app 同晚同做法）：iOS 26+ 用系统玻璃材质（带折射、
    /// 高光与按压发光，tint 非空时染色），低于 iOS 26 回退到原来的扁平
    /// 填充 fallback。不用系统 .glass 按钮样式——它自带内边距和胶囊形，
    /// 会把定死的布局撑变形；这里只换材质，尺寸一律不动。
    @ViewBuilder
    func glassButton(tint: Color?, fallback: Color, cornerRadius: CGFloat = 8) -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(
                tint.map { Glass.regular.tint($0).interactive() } ?? .regular.interactive(),
                in: RoundedRectangle(cornerRadius: cornerRadius)
            )
        } else {
            self.background(RoundedRectangle(cornerRadius: cornerRadius).fill(fallback))
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    /// 隐藏（防窥）模式下的按钮外观（ren 2026-12-01 定）：stealth 为真时
    /// 什么背景都不加（全透明），由调用处把文字改成 stealthText 灰；
    /// 为假时与普通 glassButton 完全一致。
    @ViewBuilder
    func glassButton(tint: Color?, fallback: Color, cornerRadius: CGFloat = 8, stealth: Bool) -> some View {
        if stealth {
            self
        } else {
            self.glassButton(tint: tint, fallback: fallback, cornerRadius: cornerRadius)
        }
    }
}
