import SwiftUI
import UIKit

// MARK: - 外观模式

/// 用户在「设置 → 外观」里选择的显示模式。
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "hplayer.appearance"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var symbol: String {
        switch self {
        case .system: return AppIcon.appearanceSystem.name
        case .light: return AppIcon.appearanceLight.name
        case .dark: return AppIcon.appearanceDark.name
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// 直接设置窗口的 overrideUserInterfaceStyle。
/// 比 `.preferredColorScheme` 可靠：从深色切回「跟随系统」时不会卡在旧的模式上。
@MainActor
enum AppearanceController {
    static func apply(_ mode: AppearanceMode) {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.overrideUserInterfaceStyle = mode.interfaceStyle
            }
        }
    }
}

// MARK: - 颜色

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    static func adaptive(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traits in traits.userInterfaceStyle == .dark ? dark : light }
    }
}

/// 放映厅（Screening Room，3.0 · 方案 A）：克制精密的石墨灰阶。整个界面基本是灰阶，
/// 唯一亮起来的颜色是琥珀——观看进度、「在看 / 更新」和进行中的数量，像暗场里只有放映机那一束光。
/// 主操作色是白（深色）/ 墨黑（浅色）。层级靠底色深浅和细线，卡片不用投影，只有浮层在浅色模式下带一层轻投影。
/// 完整规范见仓库根目录 `.interface-design/system.md`。
/// 名称沿用 1.x / 2.0（gold / onPrimary / tileTint / prismGradient …），调用处不用改，只换了取值。
enum Theme {
    // MARK: 石墨：页面、表面、控件
    // 中性灰，只改明度：页面 → 卡片 → 弹层 → 控件，每一级只差几个百分点。

    /// 页面底
    static let pageBackground = Color(uiColor: .adaptive(light: UIColor(hex: 0xF7F7F8), dark: UIColor(hex: 0x0A0A0B)))
    /// 卡片、分组、列表行（第一级）
    static let surface = Color(uiColor: .adaptive(light: UIColor(hex: 0xFFFFFF), dark: UIColor(hex: 0x141416)))
    /// 抬高一层：弹层、底部面板、轻提示、封面占位
    static let surfaceRaised = Color(uiColor: .adaptive(light: UIColor(hex: 0xEFEFF1), dark: UIColor(hex: 0x1C1C1F)))
    /// 控件底：分段选中块
    static let surfaceHigh = Color(uiColor: .adaptive(light: UIColor(hex: 0xE6E6E9), dark: UIColor(hex: 0x26262A)))
    /// 输入框底：比周围略深一点，表示「往里写」
    static let inputFill = Color(uiColor: .adaptive(light: UIColor(hex: 0xEFEFF1), dark: UIColor(hex: 0x060607)))

    // MARK: 文字（四级）

    static let textPrimaryUIColor = UIColor.adaptive(light: UIColor(hex: 0x111113), dark: UIColor(hex: 0xEDEDEF))
    static let textPrimary = Color(uiColor: textPrimaryUIColor)
    static let textSecondaryUIColor = UIColor.adaptive(light: UIColor(hex: 0x52525B), dark: UIColor(hex: 0xA1A1AA))
    static let textSecondary = Color(uiColor: textSecondaryUIColor)
    static let textTertiaryUIColor = UIColor.adaptive(light: UIColor(hex: 0x62626B), dark: UIColor(hex: 0x85858E))
    static let textTertiary = Color(uiColor: textTertiaryUIColor)
    /// 第四级：不可用、占位。刻意不满足正文对比度，只用在禁用态和占位字。
    static let textMutedUIColor = UIColor.adaptive(light: UIColor(hex: 0xA1A1AA), dark: UIColor(hex: 0x5A5A62))
    static let textMuted = Color(uiColor: textMutedUIColor)
    /// 首页铺的是封面取色的底：上面的灰色次要文字会发闷，改用半透明白，底色偏亮偏暗都看得清。
    static let textSecondaryOnArtwork = Color.white.opacity(0.78)
    static let textTertiaryOnArtwork = Color.white.opacity(0.56)

    // MARK: 线

    /// 最轻的边：卡片外沿、封面描边、输入框
    static let hairline = Color(uiColor: .adaptive(
        light: UIColor(white: 0, alpha: 0.08),
        dark: UIColor(white: 1, alpha: 0.07)
    ))
    /// 分隔线：列表行之间、浮层边
    static let rule = Color(uiColor: .adaptive(
        light: UIColor(white: 0, alpha: 0.10),
        dark: UIColor(white: 1, alpha: 0.10)
    ))
    /// 强调边：未选中的勾选圈、描边标签
    static let ruleStrong = Color(uiColor: .adaptive(
        light: UIColor(white: 0, alpha: 0.22),
        dark: UIColor(white: 1, alpha: 0.20)
    ))
    /// 进度条、开关之类的轨道
    static let track = Color(uiColor: .adaptive(
        light: UIColor(white: 0, alpha: 0.10),
        dark: UIColor(white: 1, alpha: 0.12)
    ))
    /// 卡片不用投影：保留这个名字只为了旧调用处编译通过，两种模式下都是透明。
    static let shadow = Color.clear
    /// 浮层（轻提示、浮动操作栏）的投影：只在浅色模式出现；深色模式投影看不出来，靠底色和线。
    static let floatShadow = Color(uiColor: .adaptive(
        light: UIColor(white: 0, alpha: 0.12),
        dark: UIColor(white: 0, alpha: 0)
    ))
    /// 图标块、选中行、淡底
    static let tileTint = Color(uiColor: .adaptive(
        light: UIColor(white: 0, alpha: 0.05),
        dark: UIColor(white: 1, alpha: 0.06)
    ))
    /// 按下时压在控件上的一层（不改尺寸，只改明度）
    static let pressTint = Color(uiColor: .adaptive(
        light: UIColor(white: 0, alpha: 0.07),
        dark: UIColor(white: 1, alpha: 0.08)
    ))
    /// 弹层后面的遮罩
    static let scrim = Color.black.opacity(0.5)
    /// 压在封面上的小标签底：近黑半透明，任何画面上都清楚
    static let badgeScrim = Color(uiColor: UIColor(hex: 0x0A0A0B, alpha: 0.78))

    // MARK: 主操作色（白 / 墨）

    /// 主操作色：每屏唯一的主按钮、当前集、选中胶囊、勾选。深色模式为白，浅色模式为墨黑。
    static let gold = Color(uiColor: .adaptive(light: UIColor(hex: 0x111113), dark: UIColor(hex: 0xF5F5F6)))
    static let goldLight = Color(uiColor: .adaptive(light: UIColor(hex: 0x2A2A2E), dark: UIColor.white))
    static let goldDeep = Color(uiColor: .adaptive(light: UIColor(hex: 0x6B4910), dark: UIColor(hex: 0xCF9440)))
    static let primaryAction = gold
    /// 压在主操作色上的文字和图标（与 gold 反相）
    static let onPrimary = Color(uiColor: .adaptive(light: .white, dark: UIColor(hex: 0x0A0A0B)))
    /// 固定的墨色与白：不随深浅模式变，用在始终是深色的画面上（播放页、封面上的按钮）
    static let ink = Color(uiColor: UIColor(hex: 0x0A0A0B))
    static let paper = Color(uiColor: UIColor(hex: 0xF5F5F6))
    static let brandNight = ink

    // MARK: 导航栏按键色

    /// 导航栏按键色：返回键，以及右上角的文字按钮和图标（清空、搜索、关闭、完成 …）都用它，保持同一个颜色。
    /// 由 NavigationStack 上的 `.tint` 统一下发；工具栏按钮不要再单独设前景色，
    /// 这样禁用时也由系统统一变灰。危险操作的红色留给二次确认弹窗里的按钮。
    static let navigationButtonUIColor = textPrimaryUIColor
    static let navigationButton = textPrimary

    // MARK: HUD 提示

    /// 全应用 HUD 提示的样式、位置、时长、震动：只在这里改（组件在 HUD.swift）
    enum HUD {
        /// 页面轻提示离底部安全区的距离：浮在标签栏 / 多选操作栏上方
        static let pageBottomInset: CGFloat = 96
        /// 弹窗、面板里的轻提示离顶部的距离：在拖动条下面
        static let sheetTopInset: CGFloat = 20
        /// 播放窗口里的提示离顶部安全区的距离（和手势 HUD 同一高度）
        static let playerTopInset: CGFloat = 18
        /// 轻提示圆角：单行时正好是胶囊，多行时是圆角卡片
        static let toastRadius: CGFloat = 22

        /// 普通、成功：2.4 秒；注意、失败：3.5 秒；带按钮：4 秒
        static let shortDuration: Double = 2.4
        static let longDuration: Double = 3.5
        static let actionDuration: Double = 4
        /// 复制按钮「已复制」的停留时间
        static let copiedDuration: Double = 2

        static func duration(for tone: HUDTone, hasAction: Bool) -> Double {
            if hasAction { return actionDuration }
            switch tone {
            case .neutral, .success: return shortDuration
            case .warning, .error: return longDuration
            }
        }

        /// 进度 HUD 的遮罩：比弹窗遮罩浅，卡片本身已经够显眼
        static let scrim = Color(uiColor: .adaptive(light: UIColor(hex: 0x0A0A0B, alpha: 0.28),
                                                     dark: UIColor(hex: 0x000000, alpha: 0.45)))
        /// 播放器快进量的琥珀色：播放画面永远是深色，固定不随深浅模式变
        static let playerAccentUIColor = UIColor(hex: 0xE9B061)
        static let playerAccent = Color(uiColor: playerAccentUIColor)

        /// 语气对应的图标；普通提示不带图标
        static func icon(for tone: HUDTone) -> AppIcon? {
            switch tone {
            case .neutral: return nil
            case .success: return .success
            case .warning: return .alert
            case .error: return .failure
            }
        }

        /// 语气对应的图标颜色（文字统一主文字色）
        static func tint(for tone: HUDTone) -> Color {
            switch tone {
            case .neutral: return Theme.textSecondary
            case .success: return Theme.success
            case .warning: return Theme.warning
            case .error: return Theme.danger
            }
        }

        @MainActor
        static func haptic(for tone: HUDTone) {
            switch tone {
            case .neutral: break
            case .success: Haptics.success()
            case .warning, .error: Haptics.warning()
            }
        }
    }

    // MARK: 强调（柔金 #E9B061，深浅两种模式同一个颜色，和播放器进度条一致；全应用唯一的彩色）
    // 注意：浅色底上柔金做文字对比度只有约 1.9:1，小字会偏淡；这是用户选的效果

    static let accentUIColor = UIColor.adaptive(light: UIColor(hex: 0xE9B061), dark: UIColor(hex: 0xE9B061))
    static let accentAltUIColor = UIColor.adaptive(light: UIColor(hex: 0x6B4910), dark: UIColor(hex: 0xF2C88A))
    /// 琥珀：观看进度、更新、在看、进行中的数量、焦点。文字、细线、进度用它，不做大面积底色。
    static let accent = Color(uiColor: accentUIColor)
    static let accentAlt = Color(uiColor: accentAltUIColor)
    /// 琥珀实心：开关、实心角标。上面的字和图标用 onAccentFill。
    static let accentFill = Color(uiColor: accentUIColor)
    /// 压在强调色实心上的文字：柔金很亮，两种模式都用墨字（10.2:1）；白字在柔金上看不清
    static let onAccentFill = Color(uiColor: UIColor(hex: 0x0A0A0B))
    /// 琥珀淡底：选中行、强调提示的底色
    static let accentWash = Color(uiColor: .adaptive(
        light: UIColor(hex: 0xE9B061, alpha: 0.18),
        dark: UIColor(hex: 0xE9B061, alpha: 0.14)
    ))

    /// 评分和排名也用琥珀（方案 A 不另设铜金）
    static let brass = accent
    static let rating = accent
    /// 压在封面暗底上的评分（不随模式变）
    static let ratingOnArtwork = Color(uiColor: UIColor(hex: 0xE9B061))

    // MARK: 语义色

    static let success = Color(uiColor: .adaptive(light: UIColor(hex: 0x16754D), dark: UIColor(hex: 0x4CC38A)))
    static let warning = Color(uiColor: .adaptive(light: UIColor(hex: 0xA84A16), dark: UIColor(hex: 0xF0884B)))
    static let danger = Color(uiColor: .adaptive(light: UIColor(hex: 0xC42B33), dark: UIColor(hex: 0xF2555A)))
    /// 危险按钮的实心底（上面放白字，两种模式都 ≥ 5:1）
    static let dangerFill = Color(uiColor: .adaptive(light: UIColor(hex: 0xC42B33), dark: UIColor(hex: 0xC9363D)))
    /// 信息提示不单独用蓝色，和次要文字同色
    static let info = textSecondary

    /// 来源色点：在线 / 115 / 磁力 / 本地。低饱和的灰调，只区分类别，不抢琥珀。
    enum Source {
        static let online = Theme.accent
        static let cloud115 = Color(uiColor: .adaptive(light: UIColor(hex: 0x46617A), dark: UIColor(hex: 0x7E9CB8)))
        static let magnet = Color(uiColor: .adaptive(light: UIColor(hex: 0x5E5480), dark: UIColor(hex: 0x9C8FC0)))
        static let local = Color(uiColor: .adaptive(light: UIColor(hex: 0x3F6E55), dark: UIColor(hex: 0x7FB89A)))
    }

    /// 棱镜五色只留给品牌标志（H 标志、应用图标）和弹幕取色，界面里不再用作装饰。
    static let prismColors: [Color] = ([0x35D0FF, 0x5B7CFF, 0xA45CFF, 0xFF4D8D, 0xFF8A5C] as [UInt32]).map { Color(uiColor: UIColor(hex: $0)) }
    static let prismStops: [Gradient.Stop] = zip(prismColors, [0.0, 0.32, 0.60, 0.84, 1.0] as [CGFloat]).map { Gradient.Stop(color: $0.0, location: $0.1) }

    /// 文件夹图标：琥珀背板、浅琥珀前板
    static let folderBack = Color(uiColor: UIColor(hex: 0xC99A52))
    static let folderFront = Color(uiColor: UIColor(hex: 0xE8C27F))
    static let folderTile = Color(uiColor: .adaptive(
        light: UIColor(hex: 0xEFEFF1),
        dark: UIColor(white: 1, alpha: 0.07)
    ))

    static let playerBackground = Color(uiColor: UIColor(hex: 0x000000))
    static let playerSurface = Color(uiColor: UIColor(hex: 0x141416))

    /// 固定的音乐播放背景。内容面板沿用页面的自适应颜色。
    enum Music {
        static let sky = Color(uiColor: UIColor(hex: 0x062344))
        static let background = [sky, Color(uiColor: UIColor(hex: 0x031425)), Color(uiColor: UIColor(hex: 0x07111F))]
        static let glow = Color(uiColor: UIColor(hex: 0x124675))
        static let vinyl = Color(uiColor: UIColor(hex: 0x070F1D))
        static let reflection = Color(uiColor: UIColor(hex: 0x93C6FF))
        static let labelShadow = Color(uiColor: UIColor(hex: 0xA56326))
        static let smallIcon: CGFloat = 20
        static let modeIcon: CGFloat = 22
        static let skipIcon: CGFloat = 26
        static let play = Font.system(size: 40, weight: .semibold)
        static let compactPlay = Font.system(size: 34, weight: .semibold)
        static let lyric = Font.system(.title3)
    }

    /// 自己发的弹幕外面那圈描边：画面上永远是深色，固定用深色模式的琥珀
    static let danmakuMine = Color(uiColor: UIColor(hex: 0xE9B061))

    // MARK: 间距（4pt 网格，偏紧凑）

    /// 页面左右边距
    static let contentInset: CGFloat = Space.page

    /// 首页「继续观看」和磁力「最新出种」共用的紧凑横卡。
    static let shelfVideoWidth: CGFloat = 168
    static let shelfVideoAspect: CGFloat = 16.0 / 9.0

    enum Space {
        /// 2：图标和角标里的微调
        static let hair: CGFloat = 2
        /// 4：同一组里的紧密元素（标题与副标题）
        static let xs: CGFloat = 4
        /// 8：组件内部的间隙、标题到内容
        static let sm: CGFloat = 8
        /// 12：卡片内的段落间隙
        static let md: CGFloat = 12
        /// 16：页面边距、卡片内边距、行的左右内边距
        static let lg: CGFloat = 16
        /// 16：页面左右边距
        static let page: CGFloat = 16
        /// 24：分组之间
        static let xl: CGFloat = 24
        /// 32：页面里的大段落之间
        static let section: CGFloat = 32
        /// 32：首页货架之间
        static let shelf: CGFloat = 32
    }

    // MARK: 线宽

    enum Stroke {
        /// 外沿、描边、分隔线
        static let hairline: CGFloat = 0.5
        /// 焦点环、次按钮外框
        static let rule: CGFloat = 1
    }

    /// 所有线框图标统一的字重
    static let iconWeight: Font.Weight = .medium

    /// 圆角台阶。嵌套时外层 = 内层 + 内边距。主按钮和筛选块不用这里的值，直接是胶囊（`Capsule`）。
    enum Radius {
        /// 封面上的小标签
        static let badge: CGFloat = 4
        /// 海报、缩略图
        static let poster: CGFloat = 8
        /// 分段里的选中块
        static let chip: CGFloat = 8
        /// 次按钮、输入框
        static let control: CGFloat = 10
        /// 小块（图标底、封面占位）
        static let tile: CGFloat = 10
        /// 卡片、分组、轻提示
        static let card: CGFloat = 14
        /// 自己画的底部面板、浮动操作栏
        static let sheet: CGFloat = 20
    }

    /// 叠在画面上的黑 / 白半透明只用这几档（遮罩、渐变、画面上的控件底）。
    enum Opacity {
        static let hint: Double = 0.08
        static let faint: Double = 0.15
        static let soft: Double = 0.25
        static let medium: Double = 0.4
        static let strong: Double = 0.6
        static let heavy: Double = 0.75
        static let solid: Double = 0.9
    }

    /// 外观设置里的小预览图：分别画浅色和深色两种模式，所以取的是两套固定值（和上面的 token 一致）。
    enum Preview {
        static let lightPage = Color(uiColor: UIColor(hex: 0xF7F7F8))
        static let lightCard = Color(uiColor: UIColor(hex: 0xFFFFFF))
        static let lightLine = Color.black.opacity(0.14)
        static let darkPage = Color(uiColor: UIColor(hex: 0x0A0A0B))
        static let darkCard = Color(uiColor: UIColor(hex: 0x1C1C1F))
        static let darkLine = Color.white.opacity(0.3)
        static let accent = Color(uiColor: UIColor(hex: 0xE9B061))
    }

    /// 2.0 的棱镜渐变改成琥珀实色：进度、选中指示都用它，调用处不用改。
    static var accentGradient: LinearGradient {
        LinearGradient(colors: [accent, accent], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// 进度条、选中指示条
    static var prismGradient: LinearGradient {
        LinearGradient(colors: [accent, accent], startPoint: .leading, endPoint: .trailing)
    }
}

// MARK: - 封面色底上的文字

private struct ArtworkTintedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 这一块铺在封面取色的底上（首页）。卡片、货架标题据此换用 `textSecondaryOnArtwork` 这一组颜色。
    var artworkTinted: Bool {
        get { self[ArtworkTintedKey.self] }
        set { self[ArtworkTintedKey.self] = newValue }
    }
}

private struct TintAwareForeground: ViewModifier {
    let tertiary: Bool
    @Environment(\.artworkTinted) private var artworkTinted

    private var color: Color {
        if artworkTinted { return tertiary ? Theme.textTertiaryOnArtwork : Theme.textSecondaryOnArtwork }
        return tertiary ? Theme.textTertiary : Theme.textSecondary
    }

    func body(content: Content) -> some View {
        content.foregroundStyle(color)
    }
}

extension View {
    /// 导航栏按键配色：套在每个 NavigationStack 上（包括弹窗里自带的导航栈），
    /// 返回键、关闭、完成、取消和右上角按钮就统一成 Theme.navigationButton。
    func navigationButtonTint() -> some View { tint(Theme.navigationButton) }

    /// 次要文字：普通页面用主题灰，铺了封面色的首页用半透明白。
    func secondaryTextStyle() -> some View { modifier(TintAwareForeground(tertiary: false)) }
    /// 三级文字（数量、注释）：同上。
    func tertiaryTextStyle() -> some View { modifier(TintAwareForeground(tertiary: true)) }
}

// MARK: - 一级页面的导航栏

/// 一级页面（导航栈的根页）的系统导航栏状态。网盘根目录进入多选模式时要一条真正的导航栏（全选 / 完成），
/// 其余时候根页的导航栏都是「隐形」的。
@MainActor
final class RootNavigationBarState: ObservableObject {
    /// true：显示正常的系统导航栏（可点、内容让出导航栏高度）
    @Published var showsSystemBar = false
    /// TabView 的内容页不能直接给外层 NavigationStack 提供工具栏。
    @Published var directoryToolbars: [String: DirectoryToolbar] = [:]

    /// 只用来做隐形导航栏、从不切换的导航栈（比如搜索页）共用这一个
    static let transparent = RootNavigationBarState()
}

private struct RootNavigationBarStateKey: EnvironmentKey {
    static let defaultValue: RootNavigationBarState? = nil
}

extension EnvironmentValues {
    /// 所在导航栈根页的导航栏状态；不在 HomeView 的一级页面里时为 nil
    var rootNavigationBarState: RootNavigationBarState? {
        get { self[RootNavigationBarStateKey.self] }
        set { self[RootNavigationBarStateKey.self] = newValue }
    }
}

extension View {
    /// 一级页面用：系统导航栏一直显示，但透明、没有标题、不拦截点击，并把它占的顶部安全区抵消掉，
    /// 根页的布局和「隐藏导航栏」时一模一样。
    ///
    /// 不用 `.toolbar(.hidden)` 的原因：根页藏起导航栏、二级页再显示时，系统让整条导航栏跟着新页面单独滑进来，
    /// 它走的距离只有页面的约 88%，推入时先偏出去、最后再回正（真机录屏逐帧量过）。
    /// 导航栏一直在，推入时就只是返回键和标题在原地出现，不会整条偏移。
    /// `depth` 是导航栈当前的层数（有路径时传 path.count）：层数一变就在推入 / 返回动画结束后再确认一次设置。
    func rootNavigationBar(_ state: RootNavigationBarState, depth: Int = 0) -> some View {
        modifier(RootNavigationBarModifier(state: state, depth: depth))
    }

    /// iOS 26 的导航栏会在滚动视图顶边加一层渐隐（scroll edge effect）；隐形导航栏下面不要它
    @ViewBuilder
    fileprivate func topScrollEdgeEffectHidden(_ hidden: Bool) -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectHidden(hidden, for: .top)
        } else {
            self
        }
    }
}

private struct RootNavigationBarModifier: ViewModifier {
    @ObservedObject var state: RootNavigationBarState
    let depth: Int

    func body(content: Content) -> some View {
        let system = state.showsSystemBar
        content
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .toolbarBackground(system ? .automatic : .hidden, for: .navigationBar)
            .toolbar {
                if system, let selection = state.directoryToolbars["0"]?.selection { selection }
            }
            .topScrollEdgeEffectHidden(!system)
            .background(RootNavigationBarHost(showsSystemBar: system, depth: depth))
    }
}

/// 在 UIKit 那一层处理根页的导航栏：抵消导航栏占的安全区、根页在最上面时让导航栏不接收点击，
/// 并始终关掉大标题（从根页推入时标题高度不跳）。
private struct RootNavigationBarHost: UIViewControllerRepresentable {
    let showsSystemBar: Bool
    let depth: Int

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.showsSystemBar = showsSystemBar
        controller.apply()
        // 导航路径刚变时，导航控制器要到下一轮才真正推入 / 弹出；动画结束后再确认几次（apply 可以重复调用）
        DispatchQueue.main.async { [weak controller] in controller?.apply() }
        if controller.lastDepth != depth {
            controller.lastDepth = depth
            for delay in [0.1, 0.35, 0.7] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak controller] in controller?.apply() }
            }
        }
    }

    final class Controller: UIViewController {
        var showsSystemBar = false
        var lastDepth = 0
        private var largeTitleObserver: NSKeyValueObservation?
        private weak var observedBar: UINavigationBar?

        override func loadView() {
            let view = UIView()
            view.isHidden = true
            view.isUserInteractionEnabled = false
            self.view = view
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            apply()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            apply()
        }

        override func viewWillLayoutSubviews() {
            super.viewWillLayoutSubviews()
            apply()
        }

        /// 自己所在的那一页：导航控制器的直接子控制器
        private var page: UIViewController? {
            var current: UIViewController = self
            while let parent = current.parent {
                if parent is UINavigationController { return current }
                current = parent
            }
            return nil
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil {
                // 页面不用了：把挂在根页上的探针也拿掉
                appearanceProbe?.detach()
                appearanceProbe = nil
                probeTarget = nil
            }
            apply()
        }

        /// 挂在根页（导航控制器的直接子控制器）上的探针。SwiftUI 不一定把出现 / 消失转发给这个控制器，
        /// 返回一级页面后就没人把导航栏改回「不接收点击」；挂在根页上的子控制器一定能收到。
        private var appearanceProbe: AppearanceProbe?
        private weak var probeTarget: UIViewController?

        private func attachProbeIfNeeded(to page: UIViewController) {
            guard probeTarget !== page else { return }
            probeTarget = page
            appearanceProbe?.detach()
            let probe = AppearanceProbe()
            probe.onAppearanceChange = { [weak self] in self?.apply() }
            appearanceProbe = probe
            // 不在布局过程中改根页的视图层级
            DispatchQueue.main.async { [weak probe, weak page] in
                guard let probe, let page, probe.parent == nil else { return }
                page.addChild(probe)
                probe.view.frame = .zero
                page.view.addSubview(probe.view)
                probe.didMove(toParent: page)
            }
        }

        func apply() {
            guard let nav = navigationController, let page else { return }
            attachProbeIfNeeded(to: page)
            let bar = nav.navigationBar

            if bar.prefersLargeTitles { bar.prefersLargeTitles = false }
            if page.navigationItem.largeTitleDisplayMode != .never {
                page.navigationItem.largeTitleDisplayMode = .never
            }
            if observedBar !== bar {
                observedBar = bar
                // 系统偶尔会把大标题开回来；在主线程同步关掉，不留一帧
                largeTitleObserver = bar.observe(\.prefersLargeTitles, options: [.new]) { bar, _ in
                    if bar.prefersLargeTitles { bar.prefersLargeTitles = false }
                }
            }

            let transparent = !showsSystemBar
            // 导航栏显示时，根页的安全区顶部会多出导航栏的高度；隐形时把它减回去，根页布局不变
            let inset: CGFloat = transparent && !nav.isNavigationBarHidden ? -bar.frame.height : 0
            if abs(page.additionalSafeAreaInsets.top - inset) > 0.5 {
                page.additionalSafeAreaInsets.top = inset
            }
            // 根页在最上面时，隐形导航栏盖在根页顶部的频道条、标题上：不接收点击，让点击落到下面的页面
            let interactive = !(nav.topViewController === page && transparent)
            if bar.isUserInteractionEnabled != interactive {
                bar.isUserInteractionEnabled = interactive
            }
        }
    }
}

/// 看不见的子控制器：根页出现 / 消失（推入、返回、滑动返回取消）时回调
private final class AppearanceProbe: UIViewController {
    var onAppearanceChange: (() -> Void)?

    override func loadView() {
        let view = UIView()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        self.view = view
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        onAppearanceChange?()
        // 滑动返回途中取消、或动画结束时再确认一次
        transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in self?.onAppearanceChange?() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onAppearanceChange?()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        onAppearanceChange?()
        transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in self?.onAppearanceChange?() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onAppearanceChange?()
    }

    func detach() {
        guard parent != nil else { return }
        willMove(toParent: nil)
        view.removeFromSuperview()
        removeFromParent()
    }
}

// MARK: - 字体

extension Font {
    /// 片名和大标题：系统字体粗体（中文苹方，西文 SF Pro），跟随系统字号缩放。
    /// `size` 是默认字号下的大小，`relativeTo` 决定随「更大字体」怎么放大。字重最多 bold，不用 black。
    static func display(_ size: CGFloat, relativeTo style: Font.TextStyle? = nil) -> Font {
        let anchor: Font.TextStyle = style ?? (size >= 30 ? .largeTitle : size >= 24 ? .title : size >= 19 ? .title3 : .headline)
        return .system(size: UIFontMetrics(forTextStyle: anchor.uiTextStyle).scaledValue(for: size), weight: .bold)
    }

    /// 页面里原来写死的字号统一走这里：默认字号下大小不变，随系统「更大字体」放大，放大比例和同档的系统字号
    /// （.caption / .footnote / .body…）完全一样，不再单独封顶——否则开辅助功能大字体后，
    /// 这里的标题会比旁边的系统字号说明文字还小，层级颠倒。
    /// 放不下的固定尺寸区域（频道 / 分类头部、播放器控件）在容器上用
    /// `.dynamicTypeSize(...DynamicTypeSize.xxxLarge)` 统一限制，而不是在这里偷偷限。
    /// 最小 11pt。字重最多 bold——传进来的 heavy / black 会降成 bold。
    static func scaled(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        let base = max(size, 11)
        let anchor: Font.TextStyle = base >= 30 ? .largeTitle : base >= 24 ? .title : base >= 19 ? .title3
            : base >= 16 ? .body : base >= 14 ? .subheadline : base >= 12.5 ? .footnote : base >= 11.5 ? .caption : .caption2
        let scaledSize = UIFontMetrics(forTextStyle: anchor.uiTextStyle).scaledValue(for: base)
        let capped: Font.Weight = (weight == .heavy || weight == .black) ? .bold : weight
        return .system(size: scaledSize, weight: capped, design: design)
    }

    /// 排名、序号、统计这类数字：SF 半粗、等宽数字。
    static func numeral(_ size: CGFloat) -> Font {
        .system(size: UIFontMetrics(forTextStyle: .title2).scaledValue(for: size), weight: .semibold).monospacedDigit()
    }
}

private extension Font.TextStyle {
    var uiTextStyle: UIFont.TextStyle {
        switch self {
        case .largeTitle: return .largeTitle
        case .title: return .title1
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption1
        case .caption2: return .caption2
        default: return .body
        }
    }
}

extension Theme {
    /// 字号阶梯：只用系统字体（苹方 / SF），全部跟随系统字号。
    /// 最小 11pt；字重最多 bold。层级主要靠字重和颜色，而不是字号。时间、集数、容量一律 `.monospacedDigit()`。
    enum Typo {
        /// 一级页面大标题：34 bold
        static let pageTitle = Font.largeTitle.weight(.bold)
        /// 详情页片名：22 bold
        static let detailTitle = Font.title2.weight(.bold)
        /// 栏目 / 货架标题：17 semibold
        static let section = Font.headline
        /// 卡片标题、强调行：17 semibold
        static let headline = Font.headline
        /// 正文：17
        static let body = Font.body
        /// 列表行标题：15
        static let row = Font.subheadline
        /// 按钮文字：15 semibold
        static let button = Font.subheadline.weight(.semibold)
        /// 辅助信息、行尾数值：13
        static let meta = Font.footnote
        /// 卡片下的小字、说明：12
        static let caption = Font.caption
        /// 封面上的角标：11 semibold（全应用最小字号）
        static let badge = Font.caption2.weight(.semibold)
    }
}

// MARK: - 卡片与玻璃

extension View {
    /// iOS 26 用 Liquid Glass，低版本降级成毛玻璃
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat = Theme.Radius.sheet) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(
                .regular,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
        } else {
            self.background(
                .ultraThinMaterial,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
        }
    }

    @ViewBuilder
    func glassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5) }
        }
    }

    @ViewBuilder
    func glassInteractiveCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5) }
        }
    }

    /// 浮在画面上的玻璃圆钮。iOS 26 用可交互的 Liquid Glass，低版本降级成毛玻璃。
    @ViewBuilder
    func glassCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Circle())
        } else {
            self.background(.ultraThinMaterial, in: Circle())
                .overlay { Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5) }
        }
    }

    /// 带品牌色的玻璃胶囊，用在播放这类主操作上。
    @ViewBuilder
    func glassProminentCapsule(tint: Color = Theme.primaryAction) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(tint).interactive(), in: Capsule())
        } else {
            self.background(tint, in: Capsule())
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.5) }
        }
    }

    /// 带品牌色的玻璃圆钮
    @ViewBuilder
    func glassProminentCircle(tint: Color = Theme.primaryAction) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(tint).interactive(), in: Circle())
        } else {
            self.background(tint, in: Circle())
                .overlay { Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.5) }
        }
    }

    /// 内容卡片：比页面高一级的纸面，外沿一圈细线。不用投影。
    func surfaceCard(cornerRadius: CGFloat = Theme.Radius.card) -> some View {
        self
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: Theme.Stroke.hairline)
            }
    }

    /// 浮在内容上的一层（轻提示、浮动操作栏、操作中卡片）：抬高一级的底色 + 细边；
    /// 浅色模式再加一层轻投影（y 8 · 模糊 24 · 12%），深色模式只靠底色和线。
    func floatingSurface(cornerRadius: CGFloat = Theme.Radius.card) -> some View {
        self
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Theme.rule, lineWidth: Theme.Stroke.hairline)
            }
            .shadow(color: Theme.floatShadow, radius: 12, x: 0, y: 8)
    }

    /// 输入框外观：比周围略深的底 + 细边；获得焦点时边变成 1pt 琥珀。
    /// 搜索框、表单输入框都用它，形状统一是 10pt 圆角矩形。
    func fieldChrome(focused: Bool = false, enabled: Bool = true) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        return self
            .background(Theme.inputFill, in: shape)
            .overlay {
                shape.strokeBorder(focused ? Theme.accent : Theme.hairline,
                                   lineWidth: focused ? Theme.Stroke.rule : Theme.Stroke.hairline)
            }
            .opacity(enabled ? 1 : 0.55)
            .animation(Motion.quick, value: focused)
    }

    /// 自定义底部面板统一的外观：卡片底色、20pt 圆角、显示拖动条（iOS 16.4 起；更早的系统用默认样式）。
    @ViewBuilder
    func designSheet() -> some View {
        if #available(iOS 16.4, *) {
            self
                .presentationBackground(Theme.surface)
                .presentationCornerRadius(Theme.Radius.sheet)
                .presentationDragIndicator(.visible)
        } else {
            self.presentationDragIndicator(.visible)
        }
    }
}

/// 胶囊按钮：图标 + 文字
struct GlassCapsuleButton: View {
    let title: String
    let systemImage: String
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HPIconLabel(Text(title), image: systemImage)
                .font(Theme.Typo.button)
                .padding(.horizontal, Theme.Space.page)
                .padding(.vertical, Theme.Space.md)
                .foregroundStyle(prominent ? Theme.onPrimary : Color.primary)
                .background {
                    if prominent {
                        Capsule().fill(Theme.primaryAction)
                    }
                }
                .modifier(ConditionalGlass(prominent: prominent))
                .hoverEffect(.highlight)
        }
        .buttonStyle(.pressable(scale: 0.98))
    }
}

private struct ConditionalGlass: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if prominent {
            // 实心主按钮自己就够醒目，不加投影
            content
        } else {
            content.glassInteractiveCapsule()
        }
    }
}

struct SectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Theme.Typo.section)
            .foregroundStyle(Theme.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 列表分组标题（卡片上方的小标题）
struct GroupLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Theme.Typo.meta.weight(.medium))
            .foregroundStyle(Theme.textTertiary)
            .padding(.leading, Theme.Space.xs)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 海报和缩略图底部的进度线：3pt 的琥珀细线，压在半透明的白色轨道上。
struct GlassProgressBar: View {
    /// 0...1
    let value: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.paper.opacity(0.20))
                Rectangle()
                    .fill(Theme.prismGradient)
                    .frame(width: max(0, proxy.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 3)
        .accessibilityElement()
        .accessibilityLabel("已看 \(Int((min(max(value, 0), 1) * 100).rounded()))%")
    }
}

/// 只有上面两个角是圆角的矩形，首页内容区用它盖住横幅下沿。
struct TopRoundedRectangle: Shape {
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(UIBezierPath(
            roundedRect: rect,
            byRoundingCorners: [.topLeft, .topRight],
            cornerRadii: CGSize(width: radius, height: radius)
        ).cgPath)
    }
}
