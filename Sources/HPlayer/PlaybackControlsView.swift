import SwiftUI
import UIKit

struct PlaybackListItem: Identifiable, Hashable {
    let id: String
    let title: String
    var subtitle: String = ""
    /// 看到的比例（播放记录里有续播位置才有），选集里画成进度条
    var progress: Double? = nil
}

struct PlaybackChoice: Identifiable, Hashable {
    let id: String
    let title: String
    /// 可选右侧副标题：nil 时沿用 115 的「原画/转码」规则；空串表示不显示副标题。
    var detail: String? = nil
}

/// 手势调节时显示的提示内容
private struct PlaybackAdjustment {
    enum Kind: Equatable {
        case seek
        case brightness
        case volume
        case notice
    }

    let kind: Kind
    let title: String
    let valueText: String
    let progress: Double
    var detail = ""
    var targetTime: Double? = nil
    var cancelled = false
}

/// 竖屏信息页上五个快捷入口点开的菜单：在按钮旁边弹出，不再是底部面板
private enum QuickMenu: Hashable {
    case quality, speed, tracks, aspect, decoding
}

/// 菜单要贴着点开它的那个入口，入口把自己的位置报上来
private struct QuickAnchorKey: PreferenceKey {
    static var defaultValue: [QuickMenu: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [QuickMenu: Anchor<CGRect>], nextValue: () -> [QuickMenu: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// 横屏播放页上点按钮弹出的玻璃层：底栏的画质、倍速、字幕音轨、选集，顶栏的画面比例、更多
private enum PlayerPopover: Hashable {
    case quality, speed, tracks, episodes, aspect, more
}

/// 「更多」菜单里的二级页
private enum MoreSection: Hashable {
    case decoding, readahead, sleep

    var title: String {
        switch self {
        case .decoding: return "解码"
        case .readahead: return "提前缓存"
        case .sleep: return "定时关闭"
        }
    }
}

/// 弹出层要知道按钮和进度条在哪：按钮报自己的位置，弹出层贴着它长出来，底栏的弹出层停在进度条上方
private enum PlayerAnchor: Hashable {
    case popover(PlayerPopover)
    case timeline
}

private struct PlayerAnchorKey: PreferenceKey {
    static var defaultValue: [PlayerAnchor: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [PlayerAnchor: Anchor<CGRect>], nextValue: () -> [PlayerAnchor: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

private extension View {
    func playerAnchor(_ anchor: PlayerAnchor) -> some View {
        anchorPreference(key: PlayerAnchorKey.self, value: .bounds) { [anchor: $0] }
    }

    func quickAnchor(_ menu: QuickMenu) -> some View {
        anchorPreference(key: QuickAnchorKey.self, value: .bounds) { [menu: $0] }
    }

    /// 弹出层的玻璃底：iOS 26 用系统液态玻璃的 Regular 款（磨砂、适合放文字），
    /// 低版本用磨砂材质加一层压暗和细边，亮画面上也看得清
    @ViewBuilder
    func playerGlass(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background {
                ZStack {
                    shape.fill(.thinMaterial)
                    shape.fill(Color.black.opacity(Theme.Opacity.soft))
                }
            }
            .overlay { shape.strokeBorder(Color.white.opacity(Theme.Opacity.faint), lineWidth: 0.5) }
            .shadow(color: .black.opacity(Theme.Opacity.soft), radius: 18, y: 8)
        }
    }
}

/// 选项不多时按内容大小显示；超过 maxHeight 时高度停住，在里面滚动。宽度始终按内容
private struct HuggingScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: () -> Content

    var body: some View {
        // 隐藏的一份只用来撑出宽高（高度封顶），真正能点的那份放在上面的滚动视图里
        content()
            .fixedSize(horizontal: true, vertical: false)
            .hidden()
            .accessibilityHidden(true)
            .frame(maxHeight: maxHeight, alignment: .top)
            .overlay(alignment: .top) {
                ScrollView {
                    content()
                }
                .scrollIndicators(.hidden)
            }
    }
}

/// 画面比例的小图示：外框是屏幕，里面的实心块是画面落在屏幕上的样子
private struct AspectGlyph: View {
    let option: VideoAspect

    /// 实心块在 34×26 画布里的位置；外框在 (1.5, 3, 31, 20)
    private var inner: CGRect {
        switch option {
        case .fit: return CGRect(x: 6, y: 7.5, width: 22, height: 11)
        case .fill: return CGRect(x: -2, y: 4.5, width: 38, height: 17)
        case .stretch: return CGRect(x: 4, y: 5.5, width: 26, height: 15)
        case .ratio16x9: return CGRect(x: 4, y: 5.7, width: 26, height: 14.6)
        case .ratio4x3: return CGRect(x: 7, y: 5.5, width: 20, height: 15)
        case .ratio235: return CGRect(x: 4, y: 7.5, width: 26, height: 11)
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                .strokeBorder(lineWidth: 1.5)
                .opacity(0.6)
                .frame(width: 31, height: 20)
                .offset(x: 1.5, y: 3)
            RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                .opacity(0.85)
                .frame(width: inner.width, height: inner.height)
                .offset(x: inner.minX, y: inner.minY)
        }
        .frame(width: 34, height: 26, alignment: .topLeading)
        .clipped()
        .accessibilityHidden(true)
    }
}

/// 字幕样式的选项本身就按那种样式显示
private struct SubtitleStyleLabel: View {
    let style: SubtitleStyle

    var body: some View {
        let text = Text(style.title).foregroundColor(.white)
        switch style {
        case .classic:
            text.font(.scaled(13, weight: .medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.black.opacity(Theme.Opacity.strong), in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
        case .large:
            text.font(.scaled(16, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 1)
                .background(Color.black.opacity(Theme.Opacity.strong), in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
        case .outline:
            text.font(.scaled(14, weight: .bold))
                .shadow(color: .black, radius: 0, x: 1, y: 1)
                .shadow(color: .black, radius: 0, x: -1, y: -1)
                .shadow(color: .black, radius: 0, x: 1, y: -1)
                .shadow(color: .black, radius: 0, x: -1, y: 1)
        case .soft:
            text.font(.scaled(14, weight: .semibold))
                .shadow(color: .black.opacity(Theme.Opacity.solid), radius: 1.5, y: 1)
                .shadow(color: .black.opacity(Theme.Opacity.strong), radius: 5)
        }
    }
}

/// 定时关闭
private enum SleepTimer: Equatable, Identifiable {
    case off, episodeEnd, minutes(Int)
    var id: String {
        switch self {
        case .off: return "off"
        case .episodeEnd: return "end"
        case .minutes(let value): return "\(value)"
        }
    }
    var title: String {
        switch self {
        case .off: return "关闭"
        case .episodeEnd: return "本集结束"
        case .minutes(let value): return "\(value) 分钟"
        }
    }
    static let options: [SleepTimer] = [.off, .episodeEnd, .minutes(15), .minutes(30), .minutes(60)]
}

/// 横竖屏共享的播放器控制层，视频画面由 mpv 绘制。
struct PlaybackControlsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.colorScheme) private var hostScheme
    @ObservedObject var playback: PlaybackController
    let title: String
    var loading = false
    var loadingText = "正在准备播放…"
    var error = ""
    var items: [PlaybackListItem] = []
    var selectedID = ""
    var qualities: [PlaybackChoice] = []
    var selectedQuality = ""
    var selectedQualityID = ""
    var qualityStatus: String?
    var qualityMenuTitle = "画质"
    var portraitQualityMenuTitle = "清晰度"
    /// 边下边播时的网络状态，例如「12 个节点 · 1.2 MB/s」
    var networkStatus = ""
    /// 边下边播时节点的总下载速度（字节 / 秒）：横屏右上角的网速用它；nil 时用内核报告的下载速度
    var networkRate: Double? = nil
    /// 在线动漫才有：弹幕和评论
    var danmaku: DanmakuStore? = nil
    var commentsVid: Int? = nil
    var onSelect: (String) -> Void = { _ in }
    var onOpenQuality: () -> Void = { }
    var onQuality: (String) -> Void = { _ in }
    var onRetry: () -> Void = { }
    var showsCastButton = false
    var playMode: PlaybackPlayMode = .off
    var onPlayModeChange: ((PlaybackPlayMode) -> Void)? = nil
    var onPlaybackEnded: (() -> Void)? = nil
    var onSleepAtEpisodeEndChanged: ((Bool) -> Void)? = nil
    var onScrubbingChanged: ((Bool) -> Void)? = nil
    var onResolveAirPlayStream: (() async -> CastResolvedStream?)? = nil
    var onClose: () -> Void

    @StateObject private var systemVolume = SystemVolumeController()
    @StateObject private var castManager = CastManager()
    @State private var showCastPicker = false
    @State private var controlsVisible = true
    @State private var locked = false
    @State private var showList = false
    /// 竖屏信息区的选集：与动漫详情页、片库详情页共用 UnifiedEpisodeShelf
    @State private var episodesExpanded = false
    @State private var episodesDescending = false
    /// 竖屏快捷入口（画质、倍速、字幕、画面比例、解码）点开的菜单
    @State private var quickMenu: QuickMenu?
    @ObservedObject private var gestureStore = PlaybackGestureStore.shared
    private var gestureSettings: PlaybackGestureSettings { gestureStore.settings }
    /// 竖屏右上角的自动 HDR 和定时关闭菜单
    @State private var showPortraitMore = false
    @State private var boosting = false
    /// 长按上滑锁定 / 长按下滑取消锁定倍速状态机（锁定期间画面不显示悬浮条）
    @State private var boostTracker = PlaybackBoostLockTracker()
    private var boostLocked: Bool { boostTracker.isLocked }
    private var boostLockPrimed: Bool { boostTracker.isLockPrimed }
    private var boostUnlockHolding: Bool { boostTracker.isHoldingUnlock }
    /// 临时长按期间、或锁定倍速后再次长按屏幕期间显示顶部胶囊；锁定松手观看时隐藏，画面无遮挡。
    private var showsBoostPill: Bool { boostTracker.showsHUD(boosting: boosting) && adjustment == nil }
    private var displayedRate: Float { boostLocked ? playback.effectiveRate : playback.rate }
    @State private var dragging = false
    @State private var dragTime = 0.0
    /// 拖进度条开始时的播放位置，用来算「+ 00:20」
    @State private var scrubStart = 0.0
    /// 当前的 dragging 是不是由画面上的横滑快进带起来的（不是手指按在进度条上）
    @State private var panScrubbing = false
    /// 横滑快进过程中手指下滑触发了「松手取消跳转」
    @State private var seekCancelled = false
    /// 分区双击左右快进/快退的连点累加提示状态
    @State private var doubleTapRegion: PlaybackDoubleTapRegion?
    @State private var doubleTapSeconds: Double = 0
    @State private var doubleTapHideTask: Task<Void, Never>?
    /// 双指捏合起手时的缩放值与防抖标记
    @State private var pinchStartZoom: Double = 1.0
    @State private var pinchToggleFired = false
    /// 横屏点按钮弹出的玻璃层（画质、倍速、字幕音轨、选集、画面比例、更多）
    @State private var popover: PlayerPopover?
    /// 「更多」菜单里当前打开的二级页
    @State private var moreSection: MoreSection?
    /// 字幕菜单里是否进入在线搜索二级列表
    @State private var tracksSearching = false
    @State private var onlineSubtitleQueryText = ""
    /// 选完一项后稍等一下再收起弹出层，让选中的那块玻璃先滑过去
    @State private var popoverCloseTask: Task<Void, Never>?
    @State private var hideTask: Task<Void, Never>?
    @State private var panSeekHaptics = SeekHapticTracker(mode: .pan)
    @State private var scrubberHaptics = SeekHapticTracker(mode: .scrubber)
    /// 正在转回竖屏准备关闭，期间不再响应关闭和手势
    @State private var closing = false
    @State private var adjustment: PlaybackAdjustment?
    @State private var adjustmentStartTime = 0.0
    @State private var adjustmentStartBrightness = 0.0
    @State private var adjustmentStartVolume = 1.0
    @State private var adjustmentHideTask: Task<Void, Never>?
    @State private var panKind: PlaybackAdjustment.Kind?
    @State private var lastAdjustment = ""
    @State private var originalBrightness: CGFloat?
    @State private var brightnessLevel: Double = 0.5
    @State private var brightnessAdjusted = false
    @State private var sleepTimer: SleepTimer = .off
    @State private var sleepTask: Task<Void, Never>?
    /// 缓冲超过一小会儿才显示转圈，打开视频和小卡顿时画面上不闪「正在缓冲」
    @State private var showBusy = false
    @State private var busyTask: Task<Void, Never>?
    @StateObject private var diagnosticsCopier = CopyFeedback()
    /// 播放器窗口当前是不是横屏（给状态栏和系统手势用，它们在 GeometryReader 外面）
    @State private var isLandscapeWindow = !PlayerWindowController.usesFullScreenCover && PlayerWindowController.startsInLandscape
    @ObservedObject private var orientationState = PlayerOrientationState.shared
    /// 正在柔和关闭：整个播放页淡出并轻轻缩小
    @State private var closeFade = false
    @State private var infoTab: PlayerInfoTab = .intro
    @State private var showDanmakuSettings = false
    /// 正在写的弹幕 / 评论：输入栏盖在整页上，贴着键盘
    @State private var composer: SocialComposerTarget?
    @State private var showSignIn = false

    /// 竖屏时顶部小窗播放器的高度（不含状态栏）：跟着视频的比例走。
    /// 16:9 和更宽的片子是 16:9 的框，画面铺满整个宽度；4:3、竖拍的片子框更高，最高到正方形。
    private func inlineVideoHeight(in size: CGSize) -> CGFloat {
        PlayerVideoGeometry.inlineHeight(width: size.width, screenHeight: size.height,
                                         aspect: playback.displayAspect.map { CGFloat($0) })
    }
    private static var isUITest: Bool { ProcessInfo.processInfo.environment["HPLAYER_UI_TEST_URL"] != nil }
    private static var testAutoNext: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["HPLAYER_UI_TEST_AUTO_NEXT"] == "1"
        #else
        return false
        #endif
    }

    /// 横屏时的安全区：沿用系统给的左右刘海避让，上沿贴边，下沿至少留 20 给进度条
    private static func layoutInsets(landscape: Bool, system: EdgeInsets) -> EdgeInsets {
        guard landscape else { return system }
        return EdgeInsets(top: 0, leading: system.leading, bottom: max(system.bottom, 20), trailing: system.trailing)
    }

    /// 伪横屏旋转安全区映射：确保灵动岛与 Home 条在旋转后落到左右两侧而非上下
    private static func rotatedSafeAreaInsets(_ system: EdgeInsets, angle: Double) -> EdgeInsets {
        if angle < 0 {
            // -90°（逆时针）：物理 top(灵动岛) 落到右侧 trailing，物理 bottom(Home条) 落到左侧 leading
            return EdgeInsets(
                top: system.leading,
                leading: system.bottom,
                bottom: system.trailing,
                trailing: system.top
            )
        }
        // +90°（顺时针，landscapeRight 默认）：物理 top(灵动岛) 落到左侧 leading，物理 bottom(Home条) 落到右侧 trailing
        return EdgeInsets(
            top: system.trailing,
            leading: system.top,
            bottom: system.leading,
            trailing: system.bottom
        )
    }

    private static let speedOptions: [Float] = [0.75, 1, 1.25, 1.5, 2, 3]

    /// 竖屏页面（信息区和面板）跟随的外观。播放器窗口本身固定深色，所以要问窗口控制器 App 实际是浅色还是深色；
    /// 界面预览里没有独立窗口，直接用环境里的值。
    private var appScheme: ColorScheme {
        PlayerWindowController.shared.isPresented ? PlayerWindowController.shared.appColorScheme : hostScheme
    }

    /// 竖屏 + 浅色：信息区和面板用浅色；横屏和视频区永远是深色
    private var lightChrome: Bool { !isLandscapeWindow && appScheme == .light }

    var body: some View {
        // 外层读系统安全区；里层铺满整块屏幕（含安全区）拿到真实的屏幕大小。
        // 播放器在独立窗口里，横竖屏就是窗口的真实方向：宽大于高就是横屏。
        GeometryReader { geometry in
            let systemInsets = geometry.safeAreaInsets
            GeometryReader { full in
                let isRealLandscape = full.size.width > full.size.height
                let isPseudoLandscape = orientationState.isPseudoLandscape && !isRealLandscape
                let landscape = isRealLandscape || isPseudoLandscape
                let layoutSize = isPseudoLandscape
                    ? CGSize(width: full.size.height, height: full.size.width)
                    : full.size
                let effectiveSystemInsets = isPseudoLandscape
                    ? Self.rotatedSafeAreaInsets(systemInsets, angle: orientationState.pseudoAngle)
                    : systemInsets
                let insets = Self.layoutInsets(landscape: landscape, system: effectiveSystemInsets)
                ZStack {
                    if isPseudoLandscape { Color.black }
                    ZStack(alignment: .top) {
                        if landscape {
                            Theme.playerBackground
                        } else {
                            Theme.pageBackground
                        }

                        // 竖屏：上面是 16:9 的小窗播放器，下面是影片信息、选集和文件信息；横屏：画面铺满
                        VStack(spacing: 0) {
                            if !landscape { Color.black.frame(height: insets.top) }
                            // 画面区永远是深色：浅色模式下也不会变成白色的控制按钮
                            videoLayer(landscape: landscape, insets: insets, width: layoutSize.width,
                                       inlineHeight: inlineVideoHeight(in: layoutSize),
                                       useViewBoundsForEdges: isPseudoLandscape)
                                .environment(\.colorScheme, .dark)
                                .foregroundStyle(Color.white)
                            if !landscape { infoPage(bottomInset: insets.bottom) }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        // 出画面后才知道视频比例：小窗从默认的 16:9 变到实际比例时顺滑过渡，下面的内容跟着让开
                        .animation(reduceMotion ? nil : Motion.smooth, value: playback.displayAspect)
                        // 竖屏快捷入口的菜单：贴着入口弹出，画在整页上面
                        .overlayPreferenceValue(QuickAnchorKey.self) { anchors in
                            if !landscape && !locked {
                                quickMenuLayer(anchors, insets: insets)
                            }
                        }

                        if showPortraitMore && !locked && !landscape {
                            portraitMoreMenu(insets: insets)
                                .zIndex(6)
                        }

                        // 横屏的选集是弹出层里的玻璃面板，这里只管竖屏的选集抽屉
                        if showList && !locked && !landscape {
                            playlistPanel(landscape: false, insets: insets)
                                .zIndex(9)
                        }

                        if showsCastButton && showCastPicker {
                            let descriptor = playback.castMediaDescriptor
                            let airplayUnsupported = descriptor.map { !AirPlayCastController.isAirPlayNativelySupported(url: $0.url) } ?? false
                            CastDevicePickerView(
                                castManager: castManager,
                                discovery: castManager.discovery,
                                isLandscape: landscape,
                                mediaTitle: title,
                                isMKVOrUnsupportedAirPlay: airplayUnsupported,
                                onSelectDLNA: { device in
                                    guard let media = playback.castMediaDescriptor else { return }
                                    Task { await castManager.castToDLNA(device, media: media) }
                                },
                                onPrepareAirPlay: {
                                    guard let media = playback.castMediaDescriptor else { return false }
                                    return await castManager.prepareAirPlay(media: media, fallbackResolver: onResolveAirPlayStream)
                                },
                                onClose: {
                                    withAnimation(Motion.snappy) { showCastPicker = false }
                                    castManager.cancelPendingAirPlay()
                                    revealControls()
                                }
                            )
                            .transition(.opacity)
                            .zIndex(20)
                        }
                    }
                    // 横屏整页深色；竖屏信息区和面板跟随 App 外观（浅色 / 深色）
                    .foregroundStyle(landscape ? Color.white : Color.primary)
                    .tint(landscape ? Color.white : Theme.accent)
                    .environment(\.colorScheme, landscape ? .dark : appScheme)
                    .frame(width: layoutSize.width, height: layoutSize.height)
                    .rotationEffect(isPseudoLandscape ? .degrees(orientationState.pseudoAngle) : .zero)
                    .frame(width: full.size.width, height: full.size.height)
                    .clipped()
                }
                .opacity(closeFade ? 0 : 1)
                .scaleEffect(closeFade ? 0.96 : 1)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isPseudoLandscape)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsBoostPill)
                // onChange 不管初始值：窗口没能转成横屏（系统拒绝）时，状态栏和系统手势也要按真实方向来
                .onAppear { isLandscapeWindow = landscape }
                .onChange(of: isRealLandscape) { real in
                    if real { PlayerOrientation.clearPseudoLandscapeIfNeeded() }
                }
                .onChange(of: landscape) { isLandscape in
                    isLandscapeWindow = isLandscape
                    popover = nil
                    showPortraitMore = false
                    quickMenu = nil
                    // 竖屏的选集抽屉在横屏不显示，转过去时收起，免得挡住手势
                    if isLandscape { showList = false }
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                // 控制栏收起时弹出层跟着收起，不会留一个看不见的弹出层挡住自动隐藏
                .onChange(of: controlsVisible) { if !$0 { popover = nil; showPortraitMore = false } }
            }
            .ignoresSafeArea()
        }
        .background(SystemVolumeHost(controller: systemVolume).frame(width: 1, height: 1).allowsHitTesting(false))
        .overlay {
            if let composer {
                SocialComposer(target: composer, danmaku: danmaku, currentTime: { playback.currentTime },
                               scheme: isLandscapeWindow ? .dark : appScheme) {
                    self.composer = nil
                    revealControls()
                }
            }
        }
        .animeSignInSheet(isPresented: $showSignIn)
        .designScreen("player")
        .statusBarHidden(isLandscapeWindow)
        .defersSystemGestures(on: isLandscapeWindow ? .bottom : [])
        .persistentSystemOverlays(controlsVisible ? .automatic : .hidden)
        .onAppear {
            updateBusy(loading || playback.buffering)
            originalBrightness = ScreenBrightness.screen.brightness
            brightnessLevel = Double(ScreenBrightness.screen.brightness)
            systemVolume.start()
            bindCastCallbacks()
            PlayerHaptics.warmUp()
            #if DEBUG
            switch InterfacePreview.screen {
            case "playback": quickMenu = .speed
            case "tracks": quickMenu = .tracks
            case "episodes": showList = true
            case "aspect": quickMenu = .aspect
            case "sleep":
                // 竖屏「…」的定时关闭菜单：预设 30 分钟，截图里能看到选中行和按钮上的小点
                sleepTimer = .minutes(30)
                showPortraitMore = true
            default: break
            }
            #endif
            revealControls()
        }
        .onDisappear {
            hideTask?.cancel()
            adjustmentHideTask?.cancel()
            doubleTapHideTask?.cancel()
            sleepTask?.cancel()
            panSeekHaptics.reset()
            scrubberHaptics.reset()
            PlayerHaptics.cooldown()
            boosting = false
            boostTracker.reset()
            playback.setBoost(false)
            castManager.stopCasting(resumeLocal: false)
            castManager.discovery.stopScan()
            systemVolume.stop()
            if brightnessAdjusted, let originalBrightness { ScreenBrightness.screen.brightness = originalBrightness }
        }
        .onChange(of: playback.castMediaRevision) { _ in
            guard castManager.isCasting, let media = playback.castMediaDescriptor else { return }
            playback.pauseForCasting()
            Task { await castManager.updateMedia(media, fallbackResolver: onResolveAirPlayStream) }
        }
        .onChange(of: castManager.ended) { didEnd in
            guard didEnd else { return }
            if sleepTimer == .episodeEnd {
                sleepTimer = .off
                onSleepAtEpisodeEndChanged?(false)
                showNotice("定时关闭：本集已结束")
                return
            }
            if let onPlaybackEnded {
                onPlaybackEnded()
            } else if playMode != .off || Self.testAutoNext, !Self.isUITest || Self.testAutoNext, let id = nextID {
                onSelect(id)
            }
        }
        .onChange(of: castManager.notice) { text in
            guard !text.isEmpty else { return }
            showNotice(text)
            castManager.notice = ""
        }
        .onChange(of: playback.playing) { playing in
            if !playing, boostLocked || boosting {
                cancelLockedBoost(silent: true)
            }
        }
        // 播放中途打开 VoiceOver：把已经收起的控制栏拿出来，否则只剩一块「播放画面」可以摸到
        .onChange(of: voiceOverEnabled) { enabled in
            if enabled { revealControls() }
        }
        .onChange(of: systemVolume.externalChangeCount) { _ in
            showSystemVolumeChange()
        }
        .onChange(of: loading || playback.buffering) { busy in
            updateBusy(busy)
        }
        .onChange(of: playback.notice) { text in
            guard !text.isEmpty else { return }
            showNotice(text)
            playback.notice = ""
        }
        .onChange(of: dragging) { isDragging in
            onScrubbingChanged?(isDragging)
        }
        .onChange(of: playback.ended) { ended in
            guard ended else { return }
            if sleepTimer == .episodeEnd {
                sleepTimer = .off
                onSleepAtEpisodeEndChanged?(false)
                showNotice("定时关闭：本集已结束")
                return
            }
            // 自动连播：统一交给上层按 PlaybackPlayMode 决策（界面测试里保持关闭）
            if let onPlaybackEnded {
                if !Self.isUITest || Self.testAutoNext { onPlaybackEnded() }
            } else if playMode != .off || Self.testAutoNext, !Self.isUITest || Self.testAutoNext, let id = nextID {
                onSelect(id)
            }
        }
        .onChange(of: playback.currentTime) { time in
            // 定时关闭「本集结束」：快到结尾时暂停，不再自动播下一集
            guard sleepTimer == .episodeEnd, playback.duration > 0, time >= playback.duration - 1.5, playback.playing else { return }
            playback.toggle()
            sleepTimer = .off
            onSleepAtEpisodeEndChanged?(false)
            showNotice("定时关闭：本集已结束")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            // 离开 App 时把亮度还给系统，回来后再恢复播放页的亮度
            if brightnessAdjusted, let originalBrightness { ScreenBrightness.screen.brightness = originalBrightness }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if brightnessAdjusted { ScreenBrightness.screen.brightness = CGFloat(brightnessLevel) }
        }
        // 播放器控件都是固定尺寸，叠在画面上：字号最多放到 xxxLarge（约 1.35 倍），和以前的上限一致
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private func edgeControlInset(safe: CGFloat, width: CGFloat) -> CGFloat {
        max(safe + 12, width * 0.11 - 20)
    }

    // MARK: 顶部

    /// 左边关闭和片名，右边画面比例、字幕音轨、更多设置；按钮都是液态玻璃
    private func topBar(landscape: Bool, insets: EdgeInsets, width: CGFloat) -> some View {
        let hudWidth = topHUDWidth(landscape: landscape, insets: insets, width: width)
        let boostShowing = showsBoostPill
        let leadingWidth = (width - hudWidth) / 2 - max(insets.leading, 28) - 12
        return HStack(alignment: .center, spacing: 0) {
            HStack(spacing: 12) {
                GlassIconButton(systemImage: AppIcon.close.name, label: "关闭播放", action: closePlayer)
                    .accessibilityIdentifier("playback.close")
                    .fixedSize()

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                    statusBadges(showsNetworkSpeed: !landscape)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)
            }
            .frame(width: boostShowing ? max(0, leadingWidth) : nil, alignment: .leading)

            Spacer(minLength: 8)

            // 字幕和音轨在底栏右边已经有一个按钮，顶栏不再重复
            // 顶栏只在横屏出现；竖屏的「…」在视频区自己的控制层里
            GlassButtonGroup {
                if showsCastButton {
                    GlassIconButton(systemImage: AppIcon.cast.name, label: castManager.isCasting ? "投屏中" : "投屏") { openCastPicker() }
                        .overlay(alignment: .topTrailing) {
                            if castManager.isCasting {
                                Circle()
                                    .fill(Theme.gold)
                                    .frame(width: 8, height: 8)
                                    .overlay { Circle().strokeBorder(Color.black.opacity(Theme.Opacity.strong), lineWidth: 1.5) }
                                    .padding(.top, 6)
                                    .padding(.trailing, 6)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityIdentifier("playback.cast")
                }
                if playback.pictureInPictureSupported {
                    GlassIconButton(systemImage: pipIconName, label: pipLabel) { togglePictureInPicture() }
                        .accessibilityIdentifier("playback.pip")
                }
                GlassIconButton(systemImage: AppIcon.screenshot.name, label: "截图") { takeScreenshot() }
                    .accessibilityIdentifier("playback.screenshot")
                GlassIconButton(systemImage: AppIcon.aspect.name, label: "画面比例") { togglePopover(.aspect) }
                    .overlay { popoverRing(.aspect) }
                    .accessibilityIdentifier("playback.aspect")
                    .playerAnchor(.popover(.aspect))
                GlassIconButton(systemImage: AppIcon.more.name, label: "更多设置") { togglePopover(.more) }
                    .overlay { popoverRing(.more) }
                    .accessibilityIdentifier("playback.more")
                    .playerAnchor(.popover(.more))
            }
        }
    }

    /// 片名下面的小标签：画质、分辨率、HDR，再跟一行灰字说明解码和倍速
    private func statusBadges(showsNetworkSpeed: Bool) -> some View {
        let line = statusText(showsNetworkSpeed: showsNetworkSpeed)
        return HStack(spacing: 6) {
            ForEach(badges, id: \.self) { badge in
                Text(badge)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(Theme.Opacity.faint), in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
            }
            if !line.isEmpty {
                Text(line)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(Theme.Opacity.heavy))
                    .lineLimit(1)
            }
        }
    }

    private var badges: [String] {
        var result: [String] = []
        let resolution = playback.videoBadges.first { $0.hasSuffix("K") || $0.hasSuffix("P") }
        if !selectedQuality.isEmpty {
            result.append([selectedQuality, selectedQuality == "原画" ? resolution : nil].compactMap { $0 }.joined(separator: " "))
        } else if let resolution {
            result.append(resolution)
        }
        if let badge = playback.hdr.badge(inPictureInPicture: playback.pictureInPictureActive) {
            result.append(badge)
        }
        return result
    }

    private var statusLine: String { statusText(showsNetworkSpeed: true) }

    /// `showsNetworkSpeed` 为 false（横屏）时去掉网速：横屏最上面的状态行已经显示了，这里只留节点数、已下载这些
    private func statusText(showsNetworkSpeed: Bool) -> String {
        var parts: [String] = []
        if abs(playback.rate - 1) > 0.01 { parts.append("\(String(format: "%g", playback.rate))×") }
        if sleepTimer != .off { parts.append("定时 \(sleepTimer.title)") }
        if !networkStatus.isEmpty {
            let detail = showsNetworkSpeed ? networkStatus
                : networkStatus.components(separatedBy: " · ").filter { !$0.hasSuffix("/s") }.joined(separator: " · ")
            if !detail.isEmpty { parts.append(detail) }
        }
        return parts.joined(separator: " · ")
    }

    /// 横屏最上面状态行的网速：磁力边下边播用节点的总下载速度，其他网络视频用内核报告的下载速度；本机文件为 nil（只显示电量）
    private var statusRowNetworkSpeed: Double? {
        if let networkRate { return networkRate }
        if playback.isLocalFile { return nil }
        return playback.downloadSpeed
    }

    // MARK: 底部

    /// 横屏底栏。上一行：已播放时间、进度条、总时长排成一行；
    /// 下一行：画质和倍速在左，上一集、暂停、下一集在正中，字幕、选集和横竖屏在右。
    private func bottomBar(landscape: Bool) -> some View {
        VStack(spacing: landscape ? 0 : 10) {
            HStack(spacing: 4) {
                let shown = dragging ? dragTime : playback.currentTime
                let long = max(playback.duration, shown) >= 3600
                timeSlot(long: long, alignment: .leading) {
                    Text(timeText(shown))
                        .font(.caption.weight(.medium).monospacedDigit())
                        .accessibilityIdentifier("playback.elapsed")
                }
                scrubber
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                timeSlot(long: long, alignment: .trailing) {
                    Text(playback.duration > 0 ? timeText(playback.duration) : "00:00")
                        .font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(.white.opacity(Theme.Opacity.strong))
                        .accessibilityLabel("总时长")
                }
            }
            // 底栏的弹出层停在这一行上方，不盖住进度条和时间
            .playerAnchor(.timeline)

            sideControls(landscape: landscape)
        }
    }

    /// 时间文字按内容收紧宽度，紧贴进度条；宽度按「是否一小时以上」预留，
    /// 刚打开视频时总时长还是 0，但续播位置已经是 1:59:52，也不会被挤成两行。
    private func timeSlot<Slot: View>(long: Bool, alignment: Alignment, @ViewBuilder label: () -> Slot) -> some View {
        ZStack(alignment: alignment) {
            Text(long ? "0:00:00" : "00:00")
                .font(.caption.weight(.medium).monospacedDigit())
                .hidden()
                .accessibilityHidden(true)
            label()
        }
        .lineLimit(1)
        .fixedSize()
        .allowsHitTesting(false)
    }

    /// 画质、倍速在左，字幕音轨、选集和横竖屏在右，按钮都是不带底色的图标；
    /// 点开时图标下面亮起一块玻璃，对应的玻璃层从按钮的位置长出来。
    private func sideControls(landscape: Bool) -> some View {
        ZStack {
            HStack(spacing: 0) {
                HStack(spacing: 0) {
                    if !qualities.isEmpty {
                        Button { togglePopover(.quality) } label: { qualityIcon }
                            .buttonStyle(.plain)
                            .background { popoverLens(.quality) }
                            .accessibilityLabel("播放画质")
                            .accessibilityIdentifier("playback.quality")
                            .playerAnchor(.popover(.quality))
                    }
                    Button { togglePopover(.speed) } label: {
                        controlIcon(AppIcon.speed.name, label: "播放速度", size: 20)
                            .foregroundStyle(abs(displayedRate - 1) > 0.01 ? Theme.gold : Color.white)
                    }
                    .buttonStyle(.plain)
                    .background { popoverLens(.speed) }
                    .accessibilityValue("\(String(format: "%g", displayedRate))×")
                    .accessibilityIdentifier("playback.speed")
                    .playerAnchor(.popover(.speed))
                    if let danmaku {
                        PlayerDanmakuButton(store: danmaku)
                        if landscape && danmaku.canSend {
                            DanmakuInputPill(compact: Self.narrowLandscape, action: composeDanmaku)
                        }
                    }
                }
                // 图标四周有留白，往外挪一点，让图标本身和左边的时间文字对齐
                .padding(.leading, -10)
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    Button { togglePopover(.tracks) } label: {
                        controlIcon(AppIcon.subtitle.name, label: "字幕和音轨", size: 20)
                            .foregroundStyle(playback.selectedSubtitle == nil ? Color.white : Theme.gold)
                    }
                    .buttonStyle(.plain)
                    .background { popoverLens(.tracks) }
                    .accessibilityIdentifier("playback.subtitles")
                    .playerAnchor(.popover(.tracks))
                    Button { togglePopover(.episodes) } label: {
                        controlIcon(AppIcon.playlist.name, label: "选集", size: 20)
                    }
                    .buttonStyle(.plain)
                    .background { popoverLens(.episodes) }
                    .accessibilityIdentifier("playback.playlist")
                    .playerAnchor(.popover(.episodes))
                    Button { toggleOrientation(landscape: landscape) } label: {
                        controlIcon(landscape ? AppIcon.exitFullscreen.name : AppIcon.fullscreen.name,
                                    label: landscape ? "竖屏" : "横屏", size: 18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("playback.orientation")
                }
                .padding(.trailing, -10)
            }
            transportControls(spacing: 10, compact: true)
        }
        .frame(minHeight: 56)
    }

    /// 画质图标：圆角框里写 HD
    private var qualityIcon: some View {
        Text("HD")
            .font(.scaled(11, weight: .bold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1.5)
            .overlay { RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).strokeBorder(lineWidth: 1.6) }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    /// 底栏图标打开弹出层时，图标下面亮起的一块玻璃
    @ViewBuilder
    private func popoverLens(_ kind: PlayerPopover) -> some View {
        if popover == kind {
            Circle()
                .fill(Color.white.opacity(Theme.Opacity.faint))
                .overlay { Circle().strokeBorder(Color.white.opacity(Theme.Opacity.soft), lineWidth: 0.5) }
                .padding(2)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .allowsHitTesting(false)
        }
    }

    /// 顶栏玻璃按钮打开弹出层时多一圈亮边
    @ViewBuilder
    private func popoverRing(_ kind: PlayerPopover) -> some View {
        if popover == kind {
            Circle()
                .strokeBorder(Color.white.opacity(Theme.Opacity.strong), lineWidth: 1.2)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    // MARK: 弹出层

    /// 弹出菜单的节奏照系统菜单（UIMenu）来：快速弹开、带一点点回弹，约 0.3 秒落定；以前 0.42 秒的弹簧显得拖
    private static let popoverSpring = Animation.spring(response: 0.28, dampingFraction: 0.82)

    /// 收起和系统菜单一样干脆：0.14 秒淡出、略微缩小，不再整个缩回按钮里
    private var popoverCloseAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .easeOut(duration: 0.14)
    }

    private func togglePopover(_ kind: PlayerPopover) {
        hideTask?.cancel()
        popoverCloseTask?.cancel()
        let next: PlayerPopover? = popover == kind ? nil : kind
        moreSection = nil
        tracksSearching = false
        if next == .tracks {
            onlineSubtitleQueryText = playback.onlineSubtitleSearchQuery
        }
        if next == .quality { onOpenQuality() }
        if next != nil { diagnosticsCopier.reset() }
        withAnimation(next == nil ? popoverCloseAnimation : (reduceMotion ? .easeOut(duration: 0.15) : Self.popoverSpring)) {
            popover = next
        }
        if next == nil { revealControls() }
    }

    /// 收起弹出层；选完一项时可以稍等一下再收（让选中的那块玻璃先滑过去、勾先亮起来）
    private func closePopover(after delay: Double = 0) {
        popoverCloseTask?.cancel()
        guard delay > 0 else {
            withAnimation(popoverCloseAnimation) { popover = nil }
            moreSection = nil
            tracksSearching = false
            revealControls()
            return
        }
        popoverCloseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            closePopover()
        }
    }

    /// 和系统菜单一样：打开时从按钮的位置弹出来（从 0.6 倍放大到原大），收起时原地淡出并略微缩小
    private func popoverTransition(from rect: CGRect?, in size: CGSize) -> AnyTransition {
        guard !reduceMotion, let rect, size.width > 0, size.height > 0 else { return .opacity }
        let anchor = UnitPoint(x: rect.midX / size.width, y: rect.midY / size.height)
        return .asymmetric(
            insertion: .scale(scale: 0.6, anchor: anchor).combined(with: .opacity),
            removal: .scale(scale: 0.94, anchor: anchor).combined(with: .opacity)
        )
    }

    /// 弹出层盖在整个横屏控制层上。先铺一层点击区：点弹出层以外的任何地方都收起（选集打开时顺便压暗画面）；
    /// 再把玻璃层放到按钮旁边：画质、倍速在左下，字幕在右下（都停在进度条上方），
    /// 画面比例和更多从右上的按钮下面长出来，选集是右侧整条悬浮面板。
    private func popoverLayer(_ anchors: [PlayerAnchor: Anchor<CGRect>], insets: EdgeInsets) -> some View {
        GeometryReader { proxy in
            ZStack {
                if let kind = popover {
                    Rectangle()
                        .fill(Color.black.opacity(kind == .episodes ? 0.32 : 0))
                        .contentShape(Rectangle())
                        .onTapGesture { closePopover() }
                        .transition(.opacity)
                        .accessibilityHidden(true)
                    popoverPanel(kind, anchors: anchors, proxy: proxy, insets: insets)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .allowsHitTesting(popover != nil)
    }

    @ViewBuilder
    private func popoverPanel(_ kind: PlayerPopover, anchors: [PlayerAnchor: Anchor<CGRect>],
                              proxy: GeometryProxy, insets: EdgeInsets) -> some View {
        let size = proxy.size
        let leadingEdge = max(insets.leading, 28)
        let trailingEdge = max(insets.trailing, 28)
        let topEdge = max(insets.top, 12)
        let bottomEdge = max(insets.bottom, 8)
        let button = anchors[.popover(kind)].map { proxy[$0] }
        let timelineTop = anchors[.timeline].map { proxy[$0].minY } ?? size.height - bottomEdge - 88
        // 底栏的弹出层：底边停在进度条上方，最高到顶栏下面
        let aboveBottom = size.height - timelineTop + 6
        let aboveHeight = max(120, timelineTop - 6 - (topEdge + 46))
        switch kind {
        case .quality, .speed, .tracks:
            let leading = kind != .tracks
            popoverContent(kind, maxHeight: aboveHeight)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: leading ? .bottomLeading : .bottomTrailing)
                .padding(.leading, leading ? leadingEdge - 10 : 0)
                .padding(.trailing, leading ? 0 : trailingEdge - 10)
                .padding(.bottom, aboveBottom)
                .transition(popoverTransition(from: button, in: size))
        case .aspect, .more:
            let top = (button?.maxY ?? topEdge + 44) + 8
            let bottom = kind == .more ? size.height - bottomEdge : timelineTop
            popoverContent(kind, maxHeight: max(120, bottom - top - 8))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, top)
                .padding(.trailing, trailingEdge)
                .transition(popoverTransition(from: button, in: size))
        case .episodes:
            episodesPopover
                .frame(width: 340, height: max(160, size.height - topEdge - bottomEdge))
                .playerGlass(cornerRadius: Theme.Radius.sheet)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .padding(.trailing, trailingEdge - 10)
                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private func popoverContent(_ kind: PlayerPopover, maxHeight: CGFloat) -> some View {
        switch kind {
        case .quality:
            qualityPopover(maxHeight: maxHeight).fixedSize().playerGlass(cornerRadius: Theme.Radius.sheet)
        case .speed:
            speedPopover.fixedSize().playerGlass(cornerRadius: Theme.Radius.sheet)
        case .tracks:
            tracksPopover(maxHeight: maxHeight).fixedSize().playerGlass(cornerRadius: Theme.Radius.sheet)
        case .aspect:
            aspectPopover.fixedSize().playerGlass(cornerRadius: Theme.Radius.sheet)
        case .more:
            HuggingScroll(maxHeight: maxHeight) { morePopover }
                .fixedSize().playerGlass(cornerRadius: Theme.Radius.sheet)
        case .episodes:
            EmptyView()
        }
    }

    // MARK: 弹出层 · 画质

    private func qualityPopover(maxHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            popoverHeader(qualityMenuTitle)
            if qualities.isEmpty {
                popoverRow(title: "原画", detail: originalQualityDetail, selected: true) { closePopover() }
                popoverNote("这个视频只有原画，没有别的清晰度可选。")
            } else {
                HuggingScroll(maxHeight: max(88, maxHeight - 40)) {
                    VStack(spacing: 0) {
                        ForEach(qualities) { quality in
                            popoverRow(title: quality.title, detail: qualityDetail(quality),
                                       selected: isSelectedQuality(quality)) {
                                if !isSelectedQuality(quality) { onQuality(quality.id) }
                                closePopover(after: 0.12)
                            }
                        }
                    }
                }
            }
            if let qualityStatus { popoverNote(qualityStatus) }
        }
        .padding(6)
    }

    private func isSelectedQuality(_ quality: PlaybackChoice) -> Bool {
        if !selectedQualityID.isEmpty {
            return quality.id == selectedQualityID
        }
        return quality.title == selectedQuality || (selectedQuality.isEmpty && quality.id == qualities.first?.id)
    }

    /// 原画写出正在播放的分辨率和 HDR；没拿到时写「不转码」
    private var originalQualityDetail: String {
        let playingOriginal = selectedQuality.isEmpty || selectedQuality == "原画"
        let parts = playingOriginal
            ? playback.videoBadges.filter { $0.hasSuffix("K") || $0.hasSuffix("P") || $0 == "HDR" }
            : []
        return parts.isEmpty ? "不转码" : parts.joined(separator: " · ")
    }

    private func qualityDetail(_ quality: PlaybackChoice) -> String {
        if let detail = quality.detail {
            return detail
        }
        return quality.title == "原画" ? originalQualityDetail : "转码"
    }

    // MARK: 弹出层 · 倍速

    /// 一条玻璃分段条：选中的那块亮玻璃会弹性滑到新档位
    private var speedPopover: some View {
        let index = Self.speedOptions.firstIndex { abs($0 - playback.rate) < 0.001 } ?? 1
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 24) {
                Text("播放速度")
                    .font(.scaled(13, weight: .semibold))
                    .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                Spacer(minLength: 0)
                Text(gestureSettings.longPressExtra == .swipeUpToLock
                     ? "长按加速，上滑锁定，再次长按下滑取消"
                     : "长按画面临时加速，优先保持音画同步")
                    .font(.scaled(12))
                    .foregroundStyle(.white.opacity(Theme.Opacity.strong))
            }
            .padding(.horizontal, 10)
            .padding(.top, 2)
            // 和下面的分段条一样宽，提示文字靠右
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                ForEach(Array(Self.speedOptions.enumerated()), id: \.offset) { offset, rate in
                    Button {
                        if boostLocked { cancelLockedBoost(silent: true) }
                        playback.setRate(rate)
                        closePopover(after: 0.12)
                    } label: {
                        Text(Self.speedLabel(rate))
                            .font(.scaled(15, weight: .semibold).monospacedDigit())
                            .foregroundStyle(offset == index ? Theme.accent : Color.white.opacity(Theme.Opacity.solid))
                            .frame(width: 58, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(offset == index ? .isSelected : [])
                }
            }
            .padding(4)
            .background(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(Theme.Opacity.soft))
                    .overlay { Capsule().strokeBorder(Color.white.opacity(Theme.Opacity.soft), lineWidth: 0.5) }
                    .shadow(color: .black.opacity(Theme.Opacity.soft), radius: 5, y: 2)
                    .frame(width: 58, height: 44)
                    .offset(x: 4 + CGFloat(index) * 58)
                    .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.68), value: index)
            }
            .background(Color.black.opacity(Theme.Opacity.soft), in: Capsule())
        }
        .padding(10)
    }

    /// 1 写成 1.0×，档位文字长短接近，分段条看起来更整齐
    private static func speedLabel(_ rate: Float) -> String {
        rate == rate.rounded() ? String(format: "%.1f×", rate) : "\(String(format: "%g", rate))×"
    }

    // MARK: 弹出层 · 字幕与音轨

    /// 字幕、音轨、样式三栏横排：横屏宽而矮，三栏并排比一长串列表好找；选了不收起，可以连着选
    @ViewBuilder
    private func tracksPopover(maxHeight: CGFloat) -> some View {
        if tracksSearching {
            onlineSubtitleSearchPanel(landscape: true, width: 388, maxHeight: maxHeight)
                .padding(6)
        } else {
            // 弹出层可用高度减去栏目标题（约 28）和上下留白（12），剩下的放选项
            let rowsHeight = max(88, maxHeight - 40)
            HStack(alignment: .top, spacing: 0) {
                trackColumn("字幕") {
                    VStack(alignment: .leading, spacing: 0) {
                        HuggingScroll(maxHeight: rowsHeight) {
                            VStack(alignment: .leading, spacing: 0) {
                                onlineSubtitleEntryControls(landscape: true)

                                popoverDivider

                                popoverRow(title: "关闭", selected: playback.selectedSubtitle == nil) {
                                    playback.selectSubtitle(nil)
                                    revealControls()
                                }
                                ForEach(playback.subtitleTracks) { track in
                                    popoverRow(title: track.title, detail: track.detail, selected: playback.selectedSubtitle == track.id) {
                                        playback.selectSubtitle(track.id)
                                        revealControls()
                                    }
                                }
                                if playback.subtitleTracks.isEmpty {
                                    popoverNote("这个视频没有内嵌字幕。可开启上方自动匹配或手动搜索在线字幕。", width: 176)
                                }
                                if playback.selectedSubtitle != nil {
                                    popoverDivider
                                    subtitleSyncControl(landscape: true)
                                }
                            }
                            .frame(width: 196, alignment: .leading)
                        }
                    }
                }
                trackColumn("音轨", divided: true) {
                    HuggingScroll(maxHeight: rowsHeight) {
                        VStack(spacing: 0) {
                            ForEach(playback.audioTracks) { track in
                                popoverRow(title: track.title, detail: track.detail, selected: playback.selectedAudio == track.id) {
                                    playback.selectAudio(track.id)
                                    revealControls()
                                }
                            }
                            if playback.audioTracks.isEmpty {
                                popoverNote("视频加载后会在这里列出所有音轨。", width: 150)
                            }
                        }
                    }
                }
                trackColumn("样式", divided: true) {
                    VStack(spacing: 0) {
                        ForEach(SubtitleStyle.allCases) { style in
                            subtitleStyleRow(style)
                        }
                        if selectedSubtitleKeepsOwnStyle {
                            popoverNote("特效和图形字幕会保留自带的样式。", width: 112)
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private func trackColumn<Content: View>(_ title: String, divided: Bool = false,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            popoverHeader(title)
            content()
        }
        .frame(minWidth: 128, alignment: .topLeading)
        .padding(.leading, divided ? 4 : 0)
        .overlay(alignment: .leading) {
            if divided {
                Rectangle()
                    .fill(Color.white.opacity(Theme.Opacity.faint))
                    .frame(width: 0.5)
                    .padding(.vertical, 12)
            }
        }
    }

    private func subtitleStyleRow(_ style: SubtitleStyle) -> some View {
        let selected = playback.subtitleStyle == style
        return Button {
            playback.setSubtitleStyle(style)
            revealControls()
        } label: {
            HStack(spacing: 10) {
                HPIcon(assetName: AppIcon.check.name, size: 13)
                    .font(.scaled(13, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                SubtitleStyleLabel(style: style)
            }
            .padding(.leading, 12)
            .padding(.trailing, 16)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? Color.white.opacity(Theme.Opacity.faint) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("字幕样式：\(style.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// ASS 这类特效字幕、PGS 这类图形字幕有自己的样式，换样式时提醒一句
    private var selectedSubtitleKeepsOwnStyle: Bool {
        guard let id = playback.selectedSubtitle,
              let track = playback.subtitleTracks.first(where: { $0.id == id }) else { return false }
        let detail = track.detail.uppercased()
        return ["ASS", "SSA", "PGS", "DVD", "DVB"].contains { detail.contains($0) }
    }

    // MARK: 弹出层 · 选集

    /// 右侧整条的悬浮玻璃面板：每集一行，左边是集数小块（看过的部分画成进度条），当前这集高亮
    private var episodesPopover: some View {
        let currentIndex = items.firstIndex { $0.id == selectedID } ?? 0
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("选集")
                    .font(.scaled(17, weight: .semibold))
                Text("共 \(items.count) 集")
                    .font(.scaled(13))
                    .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                Spacer(minLength: 8)
                Menu {
                    ForEach(PlaybackPlayMode.allCases) { mode in
                        Button {
                            onPlayModeChange?(mode)
                            revealControls()
                        } label: {
                            Label(mode.title, systemImage: mode == playMode ? "checkmark" : mode.icon)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: playMode.icon)
                        Text(playMode.shortTitle)
                    }
                    .font(.scaled(13, weight: .medium))
                    .foregroundStyle(playMode == .off ? Color.white.opacity(Theme.Opacity.heavy) : Theme.gold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(Theme.Opacity.faint), in: Capsule())
                }
                .accessibilityLabel("播放模式")
                .accessibilityValue(playMode.title)
                .accessibilityIdentifier("playback.playMode")
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(height: 44)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            episodeRow(item, index: index, current: index == currentIndex)
                                .id(item.id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onAppear { reader.scrollTo(selectedID, anchor: .center) }
            }
        }
        .padding(.top, 12)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    private func episodeRow(_ item: PlaybackListItem, index: Int, current: Bool) -> some View {
        Button {
            closePopover()
            onSelect(item.id)
            revealControls()
        } label: {
            HStack(spacing: 12) {
                episodeTile(index: index, current: current, progress: item.progress)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.scaled(14, weight: .semibold))
                        .foregroundStyle(current ? Theme.accent : Color.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if current {
                        HStack(spacing: 5) {
                            HPIcon(assetName: AppIcon.nowPlaying.name, size: 10)
                                .font(.scaled(10, weight: .semibold))
                            Text("正在播放")
                        }
                        .font(.scaled(12, weight: .medium))
                        .foregroundStyle(Theme.accent)
                    } else if let progress = item.progress, progress > 0 {
                        Text("看到 \(Int((progress * 100).rounded()))%")
                            .font(.scaled(12))
                            .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                    } else if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.scaled(12))
                            .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(6)
            .background(current ? Color.white.opacity(Theme.Opacity.faint) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityIdentifier("playback.item.\(item.id)")
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    /// 集数小块；有播放记录时底下画一条看到的进度
    private func episodeTile(index: Int, current: Bool, progress: Double?) -> some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(current ? Theme.accent.opacity(0.22) : Color.white.opacity(Theme.Opacity.hint))
            Text(String(format: "%02d", index + 1))
                .font(.scaled(19, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(current ? Theme.accent : Color.white.opacity(Theme.Opacity.solid))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let progress, progress > 0 {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(Theme.Opacity.soft))
                    Capsule().fill(Theme.accent).frame(width: max(4, 60 * min(progress, 1)))
                }
                .frame(width: 60, height: 3)
                .padding(.leading, 6)
                .padding(.bottom, 5)
            }
        }
        .frame(width: 72, height: 44)
        .accessibilityHidden(true)
    }

    // MARK: 弹出层 · 画面比例

    /// 3×2 的玻璃格，每格一个小图示；下面一行是缩放和还原。选了不收起，方便接着调缩放
    private var aspectPopover: some View {
        VStack(alignment: .leading, spacing: 4) {
            popoverHeader("画面比例", leading: 10)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(82), spacing: 4), count: 3), spacing: 4) {
                ForEach(VideoAspect.allCases) { option in
                    aspectTile(option)
                }
            }
            HStack(spacing: 8) {
                Text("缩放")
                    .font(.scaled(12, weight: .medium))
                    .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                Slider(value: Binding(get: { playback.zoom }, set: { playback.setZoom($0) }), in: 1...2)
                    .frame(width: 90)
                    .accessibilityLabel("画面缩放")
                Text("\(Int((playback.zoom * 100).rounded()))%")
                    .font(.scaled(12, weight: .semibold).monospacedDigit())
                    .frame(width: 38, alignment: .trailing)
                Button {
                    playback.setAspect(.fit)
                    playback.setZoom(1)
                } label: {
                    Text("还原")
                        .font(.scaled(12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(Color.white.opacity(Theme.Opacity.faint), in: Capsule())
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("还原画面")
            }
            .padding(.horizontal, 10)
        }
        .padding(6)
    }

    private func aspectTile(_ option: VideoAspect) -> some View {
        let selected = playback.aspect == option
        return Button {
            playback.setAspect(option)
            revealControls()
        } label: {
            VStack(spacing: 6) {
                AspectGlyph(option: option)
                Text(option.title)
                    .font(.scaled(12, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Theme.accent : Color.white.opacity(Theme.Opacity.solid))
            .frame(width: 82, height: 68)
            .background(selected ? Color.white.opacity(Theme.Opacity.faint) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: 弹出层 · 更多

    private var hdrToggle: some View {
        let detail = castManager.isCasting ? "仅影响本机播放"
            : playback.hdr.status(inPictureInPicture: playback.pictureInPictureActive)
        return Toggle(isOn: Binding(
            get: { playback.hdr.automatic },
            set: { playback.setAutomaticHDR($0) }
        )) {
            HStack(spacing: 10) {
                HPIcon(icon: .brightnessHigh, size: 16)
                    .font(.scaled(16))
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动 HDR")
                        .font(.scaled(15, weight: .medium))
                    Text(detail)
                        .font(.scaled(12))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .tint(Theme.accentFill)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(minHeight: 48)
        .accessibilityLabel("自动 HDR，\(detail)")
        .accessibilityHint("开启后在支持的屏幕上播放 HDR，关闭后将 HDR 视频转换为 SDR。")
        .accessibilityIdentifier("playback.autoHDR")
    }

    /// 和系统菜单一样：解码、提前缓存、定时关闭点进去是二级页，左上角返回；最后是复制诊断信息
    private var morePopover: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let section = moreSection {
                Button {
                    withAnimation(reduceMotion ? nil : Motion.snappy) { moreSection = nil }
                } label: {
                    HStack(spacing: 8) {
                        HPIcon(assetName: AppIcon.back.name, size: 13)
                            .font(.scaled(13, weight: .bold))
                            .foregroundStyle(.white.opacity(Theme.Opacity.heavy))
                            .frame(width: 22)
                        Text(section.title)
                            .font(.scaled(15, weight: .semibold))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")
                popoverDivider
                moreOptions(section)
            } else {
                hdrToggle
                moreRow(.decoder, title: "解码", value: playback.decoding.title, id: "decoding") { openMoreSection(.decoding) }
                moreRow(.download, title: "提前缓存", value: playback.readahead.title, id: "readahead") { openMoreSection(.readahead) }
                moreRow(.sleepTimer, title: "定时关闭", value: sleepTimer.title, id: "sleep") { openMoreSection(.sleep) }
                if playback.pictureInPictureSupported {
                    HStack(spacing: 10) {
                        HPIcon(icon: .pictureInPicture, size: 16)
                            .font(.scaled(16))
                            .foregroundStyle(.white.opacity(Theme.Opacity.heavy))
                            .frame(width: 22)
                        Text("自动小窗")
                            .font(.scaled(15, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 12)
                        Toggle("回桌面自动小窗", isOn: Binding(
                            get: { playback.autoPictureInPicture },
                            set: { playback.setAutoPictureInPicture($0) }
                        ))
                        .labelsHidden()
                        .tint(Theme.accentFill)
                        .accessibilityIdentifier("playback.autoPip")
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                popoverDivider
                Button {
                    diagnosticsCopier.copy(diagnosticsText)
                } label: {
                    HStack(spacing: 10) {
                        HPIcon(assetName: AppIcon.copy.name, size: 16)
                            .font(.scaled(16))
                            .foregroundStyle(diagnosticsCopier.isCopied() ? Theme.accent : Color.white.opacity(Theme.Opacity.heavy))
                            .frame(width: 22)
                        Text(diagnosticsCopier.isCopied() ? "已复制诊断信息" : "复制播放诊断信息")
                            .font(.scaled(15, weight: .medium))
                            .foregroundStyle(diagnosticsCopier.isCopied() ? Theme.accent : Color.white)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("playback.copyDiagnostics")
            }
        }
        .padding(6)
        .frame(width: 256)
    }

    private func openMoreSection(_ section: MoreSection?) {
        withAnimation(reduceMotion ? nil : Motion.snappy) { moreSection = section }
        revealControls()
    }

    private func moreRow(_ icon: AppIcon, title: String, value: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                HPIcon(assetName: icon.name, size: 16)
                    .font(.scaled(16))
                    .foregroundStyle(.white.opacity(Theme.Opacity.heavy))
                    .frame(width: 22)
                Text(title)
                    .font(.scaled(15, weight: .medium))
                Spacer(minLength: 12)
                Text(value)
                    .font(.scaled(13))
                    .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                HPIcon(assetName: AppIcon.forward.name, size: 11)
                    .font(.scaled(11, weight: .bold))
                    .foregroundStyle(.white.opacity(Theme.Opacity.medium))
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityIdentifier("playback.more.\(id)")
    }

    @ViewBuilder
    private func moreOptions(_ section: MoreSection) -> some View {
        switch section {
        case .decoding:
            ForEach(VideoDecoding.allCases) { option in
                popoverRow(title: option.title, selected: playback.decoding == option) {
                    playback.setDecoding(option)
                    openMoreSection(nil)
                }
            }
        case .readahead:
            ForEach(ReadaheadLevel.allCases) { option in
                popoverRow(title: option.title, selected: playback.readahead == option) {
                    playback.setReadahead(option)
                    openMoreSection(nil)
                }
            }
            Divider()
                .overlay(Color.white.opacity(0.12))
                .padding(.vertical, 4)
            popoverHeader("缓存上限", leading: 14)
            ForEach(CacheStorageMode.allCases) { mode in
                popoverRow(title: mode.title, selected: playback.cacheStorageMode == mode) {
                    playback.setCacheStorageMode(mode)
                    openMoreSection(nil)
                }
                .accessibilityIdentifier("playback.more.cacheStorage.\(mode.rawValue)")
            }
            popoverNote(
                "边播边存到手机存储，最多 \(playback.cacheStorageMode == .diskLarge ? "20GB" : "2GB")（不超过剩余空间的一半），退出播放后自动清掉；用流量时最多存 1 分钟。",
                width: 218
            )
        case .sleep:
            ForEach(SleepTimer.options) { option in
                popoverRow(title: option.title, selected: sleepTimer == option) {
                    setSleepTimer(option)
                    openMoreSection(nil)
                }
            }
        }
    }

    // MARK: 弹出层里的通用部件

    private func popoverHeader(_ title: String, leading: CGFloat = 38) -> some View {
        Text(title)
            .font(.scaled(13, weight: .semibold))
            .foregroundStyle(.white.opacity(Theme.Opacity.strong))
            .padding(.leading, leading)
            .padding(.trailing, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)
    }

    /// 选项行：左边一列留给勾，选中的那行用琥珀色字加一块亮一点的玻璃底
    private func popoverRow(title: String, detail: String = "", selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                HPIcon(assetName: AppIcon.check.name, size: 13)
                    .font(.scaled(13, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(Self.clipped(title, 18))
                    .font(.scaled(15, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Theme.accent : Color.white)
                    .lineLimit(1)
                Spacer(minLength: detail.isEmpty ? 0 : 20)
                if !detail.isEmpty {
                    Text(Self.clipped(detail, 16))
                        .font(.scaled(12, weight: .medium))
                        .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                        .lineLimit(1)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? Color.white.opacity(Theme.Opacity.faint) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func popoverNote(_ text: String, width: CGFloat = 190) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.white.opacity(Theme.Opacity.strong))
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }

    private var popoverDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(Theme.Opacity.faint))
            .frame(height: 0.5)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
    }

    /// 选项文字太长时截短，弹出层不会被一个长名字撑得很宽
    private static func clipped(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    private func transportControls(spacing: CGFloat, compact: Bool = false) -> some View {
        HStack(spacing: spacing) {
            Button { move(-1) } label: {
                controlIcon(AppIcon.previous.name, label: "上一个", size: 18).background(.black.opacity(Theme.Opacity.soft), in: Circle()).glassCircle()
            }
                .accessibilityIdentifier("playback.previous")
                .disabled(previousID == nil)
                .opacity(previousID == nil ? 0.35 : 1)
            Button { playback.toggle(); revealControls() } label: {
                playPauseIcon(compact: compact)
                    .frame(height: compact ? 56 : 64).background(.black.opacity(Theme.Opacity.soft), in: Circle()).glassCircle()
            }
            .accessibilityIdentifier("playback.playPause")
            .accessibilityValue(playback.playing ? "playing" : "paused")
            Button { move(1) } label: {
                controlIcon(AppIcon.next.name, label: "下一个", size: 18).background(.black.opacity(Theme.Opacity.soft), in: Circle()).glassCircle()
            }
                .accessibilityIdentifier("playback.next")
                .disabled(nextID == nil)
                .opacity(nextID == nil ? 0.35 : 1)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func playPauseIcon(compact: Bool) -> some View {
        let name = playback.playing ? AppIcon.pause.name : AppIcon.play.name
        let label = playback.playing ? "暂停" : "播放"
        if #available(iOS 17.0, *), !reduceMotion {
            controlIcon(name, label: label, size: compact ? 25 : 29, frame: compact ? 56 : 64)
                .contentTransition(.symbolEffect(.replace))
                .animation(Motion.snappy, value: playback.playing)
        } else {
            controlIcon(name, label: label, size: compact ? 25 : 29, frame: compact ? 56 : 64)
        }
    }

    /// 拖进度条时，画面中间显示和左右滑动一样的跳转提示
    private func scrubbed(_ value: Double, positionPt: Double?) {
        dragTime = value
        guard dragging, playback.duration > 0 else { return }
        PlayerHaptics.fire(scrubberHaptics.update(
            target: value,
            duration: playback.duration,
            positionPt: positionPt
        ))
        adjustment = seekAdjustment(target: value, from: scrubStart)
    }

    private var scrubber: some View {
        PlayerScrubber(
            // 还不知道总时长时圆点停在最左边，不按当前时间乱放
            value: dragging ? dragTime : (playback.duration > 0 ? min(playback.currentTime, playback.duration) : 0),
            buffered: playback.duration > 0 ? min(max(playback.bufferedUntil, 0), playback.duration) : 0,
            upperBound: max(playback.duration, 1),
            enabled: playback.seekable && playback.duration > 0,
            onScrub: scrubbed,
            onEditingChanged: { editing, positionPt in
                if editing {
                    dragging = true
                    scrubStart = playback.currentTime
                    hideTask?.cancel()
                    adjustmentHideTask?.cancel()
                    if playback.duration > 0 {
                        PlayerHaptics.prepareForSeek()
                        PlayerHaptics.fire(scrubberHaptics.begin(
                            at: scrubStart,
                            duration: playback.duration,
                            positionPt: positionPt
                        ))
                        adjustment = seekAdjustment(target: dragTime, from: scrubStart)
                    }
                } else if dragging {
                    dragging = false
                    playback.seek(to: dragTime)
                    PlayerHaptics.fire(scrubberHaptics.end(finalTarget: dragTime))
                    hideAdjustmentSoon(revealing: true)
                }
            },
            onCommit: { value in
                playback.seek(to: value)
                revealControls()
            }
        )
    }

    // MARK: 视频层（竖屏小窗 / 横屏全屏）

    @ViewBuilder
    private func videoLayer(landscape: Bool, insets: EdgeInsets, width: CGFloat, inlineHeight: CGFloat,
                            useViewBoundsForEdges: Bool = false) -> some View {
        // 横屏顶栏下移了一行状态的高度，手势提示跟着下移，不压住正中的时间
        let hudInsets = landscape
            ? EdgeInsets(top: insets.top + Self.landscapeStatusShift, leading: insets.leading,
                         bottom: insets.bottom, trailing: insets.trailing)
            : EdgeInsets()
        let levelWidth = Self.levelHUDWidth(landscape: landscape, width: width)
        let boostWidth = (controlsVisible && !locked)
            ? topHUDWidth(landscape: landscape, insets: hudInsets, width: width)
            : min(280, max(180, width - 32))
        ZStack {
            Theme.playerBackground
            PlayerVideoSurface(playback: playback)
                .allowsHitTesting(false)
            if playback.pictureInPictureActive {
                VStack(spacing: 10) {
                    HPIcon(icon: .pictureInPicture, size: 34)
                        .font(.scaled(34, weight: .light))
                    Text("正在小窗播放")
                        .font(.scaled(14, weight: .medium))
                }
                .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                .allowsHitTesting(false)
                .accessibilityIdentifier("playback.pipPlaceholder")
            }
            if let danmaku {
                DanmakuOverlay(store: danmaku, time: playback.currentTime, playing: playback.playing,
                               rate: Double(playback.effectiveRate))
            }
            if castManager.isCasting {
                CastRemoteOverlayView(
                    castManager: castManager,
                    landscape: landscape,
                    insets: insets,
                    title: title,
                    items: items,
                    selectedID: selectedID,
                    qualities: qualities,
                    selectedQuality: selectedQuality,
                    selectedQualityID: selectedQualityID,
                    hasPrevious: previousID != nil,
                    hasNext: nextID != nil,
                    onPrevious: { move(-1) },
                    onNext: { move(1) },
                    onSelectEpisode: { onSelect($0) },
                    onOpenQuality: onOpenQuality,
                    onSelectQuality: { onQuality($0) },
                    onSwitchDevice: { openCastPicker() },
                    onRetry: {
                        Task { await castManager.retry(fallbackResolver: onResolveAirPlayStream) }
                    },
                    onExitCasting: {
                        castManager.stopCasting(resumeLocal: true)
                        revealControls()
                    },
                    onToggleOrientation: { toggleOrientation(landscape: landscape) },
                    onClosePlayer: closePlayer
                )
                .zIndex(4)
            } else {
                PlaybackGestureSurface(
                    status: gestureStatus,
                    doubleTapEnabled: gestureSettings.doubleTapAction != .off,
                    longPressEnabled: gestureSettings.longPressBoostEnabled,
                    canBeginLongPress: canBeginLongPressGesture,
                    longPressDuration: 0.30,
                    allowSimultaneousPanWithLongPress: !boostLocked && gestureSettings.longPressExtra == .slideToSeek,
                    pinchEnabled: gestureSettings.pinchAction != .off,
                    useViewBoundsForEdges: useViewBoundsForEdges,
                    onTap: handleSingleTap,
                    onDoubleTapAt: handleDoubleTap,
                    onBoost: setBoost,
                    onLongPressDrag: handleLongPressDrag,
                    panConfigurationAt: { origin, size in
                        panConfiguration(at: origin, size: size, landscape: landscape)
                    },
                    onPan: handlePan,
                    onPinch: handlePinch
                )

                if controlsVisible && !locked {
                    if landscape {
                        landscapeControls(insets: insets, width: width)
                    } else {
                        inlineControls
                    }
                } else if controlsVisible && locked {
                    HStack {
                        if landscape { Spacer() }
                        GlassIconButton(systemImage: AppIcon.lock.name, label: "解锁", diameter: 40, action: unlock)
                            .accessibilityIdentifier("playback.unlock")
                        if !landscape { Spacer() }
                    }
                    .padding(.leading, landscape ? 0 : 16)
                    .padding(.trailing, landscape ? edgeControlInset(safe: insets.trailing, width: width) : 0)
                    .transition(.opacity)
                    .zIndex(3)
                }

                if let region = doubleTapRegion, doubleTapSeconds != 0 {
                    doubleTapOverlay(region: region, seconds: doubleTapSeconds)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                        .zIndex(4)
                }

                centerStatus
                    .scaleEffect(landscape ? 1 : 0.8)
                    .zIndex(4)

                if showsBoostPill {
                    boostPill
                        .frame(maxWidth: boostWidth)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, hudInsets.top + (!landscape && controlsVisible && !locked ? 56 : Self.hudTopInset))
                        .transition(.opacity)
                        .allowsHitTesting(false)
                        .zIndex(5)
                }
            }

            hudLayer(insets: hudInsets, landscape: landscape, width: width, levelWidth: levelWidth)
                .zIndex(6)
        }
        .frame(maxWidth: .infinity, maxHeight: landscape ? .infinity : inlineHeight)
        .clipped()
    }

    /// 横屏最上面一行状态（时间、网络、电量）占的高度：顶栏按钮比原来往下挪这么多
    private static let landscapeStatusShift: CGFloat = 18

    private func landscapeControls(insets: EdgeInsets, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            // 系统状态栏在横屏时隐藏：时间在正中，网络类型、网速、电量在右上
            PlayerStatusRow(networkSpeed: statusRowNetworkSpeed)
                .allowsHitTesting(false)
                .padding(.bottom, 12 + Self.landscapeStatusShift - 6 - PlayerStatusRow.height)
            topBar(landscape: true, insets: insets, width: width)
                .opacity(topBarYieldingToHUD ? 0 : 1)
                .allowsHitTesting(!topBarYieldingToHUD)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: topBarYieldingToHUD)
            Spacer(minLength: 0)
            bottomBar(landscape: true)
        }
        .padding(.leading, max(insets.leading, 28))
        .padding(.trailing, max(insets.trailing, 28))
        // 状态行顶边 6pt；顶栏按钮的顶边 = 原来的 12pt + 18pt
        .padding(.top, max(insets.top, 6))
        .padding(.bottom, max(insets.bottom, 8))
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(Theme.Opacity.strong), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: insets.top + 120)
                .allowsHitTesting(false)
        }
        .background(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(Theme.Opacity.heavy)], startPoint: .top, endPoint: .bottom)
                .frame(height: insets.bottom + 150)
                .allowsHitTesting(false)
        }
        .overlay {
            HStack {
                Spacer()
                GlassIconButton(systemImage: AppIcon.unlock.name, label: "锁定", diameter: 40, action: lock)
                    .accessibilityIdentifier("playback.lock")
            }
            .padding(.trailing, edgeControlInset(safe: insets.trailing, width: width))
            // 弹出层打开时右侧的锁定按钮淡出，画面上只留正在用的那一层
            .opacity(popover == nil ? 1 : 0)
            .allowsHitTesting(popover == nil)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: popover)
        }
        // 所有弹出层画在整个控制层最上面
        .overlayPreferenceValue(PlayerAnchorKey.self) { anchors in
            popoverLayer(anchors, insets: insets)
        }
        .transition(.opacity)
        .zIndex(2)
    }

    /// 竖屏小窗上的控制，和横屏同一套语言：左上关闭、右上截图和「…」都是玻璃圆钮，
    /// 正中是上一集 / 播放 / 下一集，底部一行是时间、金色进度条、时间、横屏。
    private var inlineControls: some View {
        ZStack {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    // 竖屏播放页是从下往上盖上来的整页：左上用向下的箭头收起（关闭播放），和系统整页弹层一致
                    GlassIconButton(systemImage: AppIcon.expand.name, label: "关闭播放", action: closePlayer)
                        .accessibilityIdentifier("playback.close")
                    Spacer(minLength: 8)
                    GlassButtonGroup {
                        if showsCastButton {
                            GlassIconButton(systemImage: AppIcon.cast.name, label: castManager.isCasting ? "投屏中" : "投屏") { openCastPicker() }
                                .overlay(alignment: .topTrailing) {
                                    if castManager.isCasting {
                                        Circle()
                                            .fill(Theme.gold)
                                            .frame(width: 8, height: 8)
                                            .overlay { Circle().strokeBorder(Color.black.opacity(Theme.Opacity.strong), lineWidth: 1.5) }
                                            .padding(.top, 6)
                                            .padding(.trailing, 6)
                                            .allowsHitTesting(false)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .accessibilityIdentifier("playback.cast")
                        }
                        if playback.pictureInPictureSupported {
                            GlassIconButton(systemImage: pipIconName, label: pipLabel) { togglePictureInPicture() }
                                .accessibilityIdentifier("playback.pip")
                        }
                        GlassIconButton(systemImage: AppIcon.screenshot.name, label: "截图") { takeScreenshot() }
                            .accessibilityIdentifier("playback.screenshot")
                        // 菜单打开时多一圈亮边，设了定时右上角有一个金色小点
                        GlassIconButton(systemImage: AppIcon.more.name, label: "更多设置") { togglePortraitMore() }
                            .overlay {
                                if showPortraitMore {
                                    Circle()
                                        .strokeBorder(Color.white.opacity(Theme.Opacity.strong), lineWidth: 1.2)
                                        .transition(.opacity)
                                        .allowsHitTesting(false)
                                }
                            }
                            .overlay(alignment: .topTrailing) {
                                if sleepTimer != .off {
                                    Circle()
                                        .fill(Theme.gold)
                                        .frame(width: 8, height: 8)
                                        .overlay { Circle().strokeBorder(Color.black.opacity(Theme.Opacity.strong), lineWidth: 1.5) }
                                        .padding(.top, 6)
                                        .padding(.trailing, 6)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                            .accessibilityValue(sleepTimer == .off ? "" : "定时关闭，\(sleepTimer.title)")
                            .accessibilityIdentifier("playback.more")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .opacity(topBarYieldingToHUD ? 0 : 1)
                .allowsHitTesting(!topBarYieldingToHUD)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: topBarYieldingToHUD)

                Spacer(minLength: 0)

                HStack(spacing: 8) {
                    let shown = dragging ? dragTime : playback.currentTime
                    let long = max(playback.duration, shown) >= 3600
                    timeSlot(long: long, alignment: .leading) {
                        Text(timeText(shown))
                            .font(.caption.weight(.medium).monospacedDigit())
                            .accessibilityIdentifier("playback.elapsed")
                    }
                    scrubber
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                    timeSlot(long: long, alignment: .trailing) {
                        Text(playback.duration > 0 ? timeText(playback.duration) : "00:00")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                            .accessibilityLabel("总时长")
                    }
                    Button { toggleOrientation(landscape: false) } label: {
                        controlIcon(AppIcon.fullscreen.name, label: "横屏", size: 18, frame: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("playback.orientation")
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .padding(.bottom, 6)
            }

            transportControls(spacing: 16, compact: true)
        }
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(Theme.Opacity.strong), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 100)
                .allowsHitTesting(false)
        }
        .background(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(Theme.Opacity.heavy)], startPoint: .top, endPoint: .bottom)
                .frame(height: 110)
                .allowsHitTesting(false)
        }
        .transition(.opacity)
        .zIndex(2)
    }

    /// 「…」下面展开的菜单，右边和按钮对齐，开关和定时选项与横屏共享。
    /// 画在整页上面（竖屏视频区一般只有 220 左右高，放不下五行），点卡片以外的地方收起。
    private func portraitMoreMenu(insets: EdgeInsets) -> some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { closePortraitMore() }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                hdrToggle
                Divider().padding(.horizontal, 10)
                menuHeader("定时关闭")
                ForEach(SleepTimer.options) { option in
                    sleepMenuRow(option)
                }
            }
            .padding(6)
            .frame(width: 236)
            .portraitMenuSurface()
            // 视频区顶部：状态栏占位 + 上边距 6 + 按钮 42 + 间隙 8
            .padding(.top, insets.top + 6 + 42 + 8)
            .padding(.trailing, 12)
            .transition(reduceMotion ? .opacity : .asymmetric(
                insertion: .scale(scale: 0.6, anchor: .topTrailing).combined(with: .opacity),
                removal: .scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("更多设置")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sleepMenuRow(_ option: SleepTimer) -> some View {
        let selected = sleepTimer == option
        return menuRow(option.title, selected: selected, id: "playback.sleep.\(option.id)") {
            setSleepTimer(option)
            closePortraitMore()
        } content: {
            menuTitle(option.title, selected: selected)
        }
    }

    // MARK: 竖屏信息页

    /// 片名下面一行：清晰度 / HDR / 编码小描边标签，后面是时长和灰字状态（倍速、定时、节点和网速）
    @ViewBuilder
    private var infoMeta: some View {
        let tags = badges + (playback.videoCodecName.isEmpty ? [] : [playback.videoCodecName])
        let parts = ([playback.duration > 0 ? timeText(playback.duration) : ""] + [statusLine]).filter { !$0.isEmpty }
        if !tags.isEmpty || !parts.isEmpty {
            HStack(spacing: 6) {
                ForEach(tags, id: \.self) { tag in
                    Text(tag)
                        .font(.scaled(10.5, weight: .bold))
                        .tracking(0.3)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 20)
                        .overlay {
                            RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                                .strokeBorder(Theme.ruleStrong, lineWidth: 1)
                        }
                }
                if !parts.isEmpty {
                    Text(parts.joined(separator: " · "))
                        .font(.scaled(13).monospacedDigit())
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .padding(.leading, tags.isEmpty ? 0 : 2)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// 在线动漫多一行「简介 | 评论」和弹幕开关；橘汁等支持弹幕的来源展示「简介」+ 弹幕开关与设置；其它来源保持原样。
    @ViewBuilder
    private func infoPage(bottomInset: CGFloat) -> some View {
        if commentsVid != nil || danmaku != nil {
            VStack(spacing: 0) {
                PlayerInfoTabBar(selection: $infoTab, showsComments: commentsVid != nil,
                                 danmaku: danmaku, onComposeDanmaku: composeDanmaku) {
                    closeQuickMenu()
                    withAnimation(reduceMotion ? nil : Motion.smooth) { showDanmakuSettings = true }
                }
                if let commentsVid, infoTab == .comments {
                    AnimeCommentsView(vid: commentsVid, bottomInset: bottomInset, inPlayer: true)
                        .transition(.opacity)
                } else {
                    introPage(bottomInset: bottomInset)
                        .transition(.opacity)
                }
            }
            // 弹幕设置是播放页自己的底部面板，只盖住信息区：上面的画面还露着，改了马上能看到效果
            .overlay(alignment: .bottom) {
                if showDanmakuSettings, let danmaku {
                    ZStack(alignment: .bottom) {
                        Theme.HUD.scrim
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture { closeDanmakuSettings() }
                            .accessibilityHidden(true)
                            .transition(.opacity)
                        DanmakuSettingsPanel(store: danmaku, bottomInset: bottomInset) { closeDanmakuSettings() }
                            .gesture(DragGesture(minimumDistance: 12).onEnded { drag in
                                if drag.translation.height > 60 { closeDanmakuSettings() }
                            })
                            .transition(.move(edge: .bottom))
                    }
                    .zIndex(5)
                }
            }
        } else {
            introPage(bottomInset: bottomInset)
        }
    }

    private func closeDanmakuSettings() {
        withAnimation(reduceMotion ? nil : Motion.smooth) { showDanmakuSettings = false }
    }

    private func introPage(bottomInset: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.scaled(21, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    infoMeta
                }
                quickRow
                episodesSection
                nextCard
                fileInfoSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, bottomInset + 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
    }

    /// 一排五个等宽胶囊：图标 + 当前值，和首页频道、搜索范围的胶囊是同一套。
    /// 改过默认值的（倍速不是 1×、字幕开着）反白成主操作色（深色下白、浅色下墨黑），不用琥珀色。
    /// 点一下在胶囊下面弹出菜单（不是底部面板）。
    private var quickRow: some View {
        HStack(spacing: 6) {
            if !qualities.isEmpty {
                quickCell(.quality, selectedQuality.isEmpty ? "原画" : selectedQuality, "清晰度", icon: .playback, id: "playback.quality")
            }
            quickCell(.speed, "\(String(format: "%g", displayedRate))×", "倍速", icon: .speed, id: "playback.speed",
                      on: abs(displayedRate - 1) > 0.01)
            quickCell(.tracks, "字幕", "字幕", icon: .subtitle, id: "playback.tracks",
                      on: playback.selectedSubtitle != nil,
                      spokenValue: playback.selectedSubtitle == nil ? "关闭" : "已开启")
            quickCell(.aspect, playback.aspect.title, "画面比例", icon: .aspect, id: "playback.aspect")
            quickCell(.decoding, playback.decoding.title.replacingOccurrences(of: "解码", with: "解"), "解码",
                      icon: .decoder, id: "playback.decoding", spokenValue: playback.decoding.title)
        }
        .padding(.top, 18)
    }

    /// 菜单开着的那个胶囊多一块很淡的中性灰底，一眼看出菜单是从哪个按钮出来的（不用主题色）
    private func quickCell(_ menu: QuickMenu, _ value: String, _ label: String, icon: AppIcon, id: String, on: Bool = false,
                           spokenValue: String? = nil) -> some View {
        let open = quickMenu == menu
        let foreground = on ? Theme.onPrimary : Theme.textPrimary
        return Button {
            toggleQuickMenu(menu)
        } label: {
            HStack(spacing: 4) {
                HPIcon(icon: icon, size: 14)
                    .font(.scaled(14, weight: .medium))
                Text(value)
                    .font(.scaled(13, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
                Capsule().fill(on ? Theme.primaryAction : (open ? Theme.pressTint : Theme.surface))
            }
            .overlay {
                if !on { Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5) }
            }
            .contentShape(Capsule())
            .animation(reduceMotion ? nil : Motion.snappy, value: on)
        }
        .buttonStyle(.pressable(scale: 0.95))
        .quickAnchor(menu)
        .accessibilityLabel(label)
        .accessibilityValue(spokenValue ?? value)
        .accessibilityAddTraits(open ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    // MARK: 竖屏快捷菜单

    /// 菜单盖在整页上面。先铺一层点击区：点菜单以外的任何地方都收起；
    /// 再把菜单放到点开它的入口旁边：默认在入口下面，下面放不下才翻到上面。
    private func quickMenuLayer(_ anchors: [QuickMenu: Anchor<CGRect>], insets: EdgeInsets) -> some View {
        GeometryReader { proxy in
            ZStack {
                if let menu = quickMenu {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { closeQuickMenu() }
                        .accessibilityHidden(true)
                    quickMenuPanel(menu, button: anchors[menu].map { proxy[$0] }, size: proxy.size, insets: insets)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .allowsHitTesting(quickMenu != nil)
    }

    private static func quickMenuWidth(_ menu: QuickMenu) -> CGFloat {
        switch menu {
        case .quality: return 236
        case .speed: return 200
        case .tracks: return 276
        case .aspect: return 266
        case .decoding: return 248
        }
    }

    private func quickMenuPanel(_ menu: QuickMenu, button: CGRect?, size: CGSize, insets: EdgeInsets) -> some View {
        let margin: CGFloat = 12
        let gap: CGFloat = 6
        let width = Self.quickMenuWidth(menu)
        // 还没量到入口位置的第一帧，先放在信息区上部，下一帧就会贴到入口上
        let rect = button ?? CGRect(x: size.width / 2, y: insets.top + 290, width: 0, height: 56)
        let below = size.height - insets.bottom - margin - (rect.maxY + gap)
        let above = rect.minY - gap - (insets.top + margin)
        let opensBelow = below >= 260 || below >= above
        let maxHeight = max(140, opensBelow ? below : above)
        let leading = min(max(rect.midX - width / 2, margin), max(margin, size.width - margin - width))
        let offsetY = opensBelow ? rect.maxY + gap : -(size.height - rect.minY + gap)
        return quickMenuContent(menu, maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .portraitMenuSurface()
            .offset(x: leading, y: offsetY)
            .frame(width: size.width, height: size.height, alignment: opensBelow ? .topLeading : .bottomLeading)
            .transition(popoverTransition(from: rect, in: size))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Self.quickMenuName(menu))
    }

    private static func quickMenuName(_ menu: QuickMenu) -> String {
        switch menu {
        case .quality: return "清晰度"
        case .speed: return "倍速"
        case .tracks: return "字幕与音轨"
        case .aspect: return "画面比例"
        case .decoding: return "解码"
        }
    }

    @ViewBuilder
    private func quickMenuContent(_ menu: QuickMenu, maxHeight: CGFloat) -> some View {
        let width = Self.quickMenuWidth(menu)
        switch menu {
        case .quality: qualityMenu(width: width, maxHeight: maxHeight)
        case .speed: speedMenu(width: width, maxHeight: maxHeight)
        case .tracks: tracksMenu(width: width, maxHeight: maxHeight)
        case .aspect: aspectMenu(width: width)
        case .decoding: decodingMenu(width: width, maxHeight: maxHeight)
        }
    }

    /// 标题 + 选项：选项多、屏幕放不下时，标题固定，选项在里面滚动
    private func quickMenuBody<Content: View>(_ title: String, width: CGFloat, maxHeight: CGFloat,
                                              @ViewBuilder content: () -> Content) -> some View {
        let rows = VStack(alignment: .leading, spacing: 0) { content() }
            .frame(width: width - 12, alignment: .leading)
        return VStack(alignment: .leading, spacing: 0) {
            menuHeader(title)
            HuggingScroll(maxHeight: max(88, maxHeight - 48)) { rows }
        }
        .padding(6)
        .frame(width: width)
    }

    private func qualityMenu(width: CGFloat, maxHeight: CGFloat) -> some View {
        quickMenuBody(portraitQualityMenuTitle, width: width, maxHeight: maxHeight) {
            if qualities.isEmpty {
                menuRow("原画", selected: true, id: "playback.quality.original") {
                    closeQuickMenu()
                } content: {
                    menuTitle("原画", detail: originalQualityDetail, selected: true)
                }
                menuNote("这个视频只有原画，没有别的清晰度可选。")
            } else {
                ForEach(qualities) { quality in
                    menuRow(quality.title, selected: isSelectedQuality(quality), id: "playback.quality.\(quality.id)") {
                        if !isSelectedQuality(quality) { onQuality(quality.id) }
                        closeQuickMenu(after: 0.12)
                    } content: {
                        menuTitle(quality.title, detail: qualityDetail(quality), selected: isSelectedQuality(quality))
                    }
                }
            }
            if let qualityStatus { menuNote(qualityStatus) }
        }
    }

    private func speedMenu(width: CGFloat, maxHeight: CGFloat) -> some View {
        quickMenuBody("倍速", width: width, maxHeight: maxHeight) {
            ForEach(Self.speedOptions, id: \.self) { rate in
                menuRow("\(String(format: "%g", rate))×", selected: !boostLocked && abs(playback.rate - rate) < 0.001,
                        id: "playback.speed.\(String(format: "%g", rate))") {
                    if boostLocked { cancelLockedBoost(silent: true) }
                    playback.setRate(rate)
                    closeQuickMenu(after: 0.12)
                } content: {
                    menuTitle("\(String(format: "%g", rate))×", selected: !boostLocked && abs(playback.rate - rate) < 0.001)
                }
            }
            menuNote(gestureSettings.longPressExtra == .swipeUpToLock
                     ? "长按画面加速，上滑锁定，再次长按下滑取消。"
                     : "长按画面可以临时加速。")
        }
    }

    /// 字幕、音轨、字幕样式三段排在一列里；选了不收起，可以连着选
    @ViewBuilder
    private func tracksMenu(width: CGFloat, maxHeight: CGFloat) -> some View {
        if tracksSearching {
            onlineSubtitleSearchPanel(landscape: false, width: width, maxHeight: maxHeight)
                .padding(6)
                .frame(width: width)
        } else {
            quickMenuBody("字幕", width: width, maxHeight: maxHeight) {
                onlineSubtitleEntryControls(landscape: false)

                menuDivider

                menuRow("关闭字幕", selected: playback.selectedSubtitle == nil, id: "playback.subtitle.off") {
                    playback.selectSubtitle(nil)
                    revealControls()
                } content: {
                    menuTitle("关闭", selected: playback.selectedSubtitle == nil)
                }
                ForEach(playback.subtitleTracks) { track in
                    menuRow(track.title, selected: playback.selectedSubtitle == track.id, id: "playback.subtitle.\(track.id)") {
                        playback.selectSubtitle(track.id)
                        revealControls()
                    } content: {
                        menuTitle(track.title, detail: track.detail, selected: playback.selectedSubtitle == track.id, stacked: true)
                    }
                }
                if playback.subtitleTracks.isEmpty {
                    menuNote("这个视频没有内嵌字幕。可开启上方自动匹配或手动搜索在线字幕。")
                }

                if playback.selectedSubtitle != nil {
                    menuDivider
                    subtitleSyncControl(landscape: false)
                }

                menuDivider
                menuHeader("音轨")
                ForEach(playback.audioTracks) { track in
                    menuRow(track.title, selected: playback.selectedAudio == track.id, id: "playback.audio.\(track.id)") {
                        playback.selectAudio(track.id)
                        revealControls()
                    } content: {
                        menuTitle(track.title, detail: track.detail, selected: playback.selectedAudio == track.id, stacked: true)
                    }
                }
                if playback.audioTracks.isEmpty {
                    menuNote("视频加载后会在这里列出所有音轨。")
                }

                menuDivider
                menuHeader("字幕样式")
                ForEach(SubtitleStyle.allCases) { style in
                    menuRow("字幕样式：\(style.title)", selected: playback.subtitleStyle == style,
                            id: "playback.subtitleStyle.\(style.id)") {
                        playback.setSubtitleStyle(style)
                        revealControls()
                    } content: {
                        // 样式文字是白字，放在浅色菜单上要垫一块深色底才看得见
                        SubtitleStyleLabel(style: style)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(Theme.Opacity.heavy), in: RoundedRectangle(cornerRadius: Theme.Radius.poster, style: .continuous))
                    }
                }
                if selectedSubtitleKeepsOwnStyle {
                    menuNote("特效和图形字幕会保留自带的样式。")
                }
            }
        }
    }

    // MARK: 在线字幕与同步共享部件

    private static let subtitleSyncSteps: [(label: String, delta: Double)] = [
        ("-1s", -1), ("-0.5s", -0.5), ("+0.5s", 0.5), ("+1s", 1),
    ]

    private var onlineSubtitleEntryBadge: String {
        if playback.onlineSubtitleSearching { return "匹配中" }
        if playback.activeOnlineSubtitleID != nil { return "已挂载" }
        if playback.autoOnlineSubtitleEnabled && playback.hasBuiltInSubtitles { return "已自带" }
        if !playback.onlineSubtitles.isEmpty { return "\(playback.onlineSubtitles.count) 条" }
        return ""
    }

    private func enterOnlineSubtitleSearch() {
        if onlineSubtitleQueryText.isEmpty {
            onlineSubtitleQueryText = playback.onlineSubtitleSearchQuery
        }
        withAnimation(reduceMotion ? nil : Motion.snappy) { tracksSearching = true }
        if playback.onlineSubtitles.isEmpty && !playback.onlineSubtitleSearching {
            playback.searchOnlineSubtitles(query: onlineSubtitleQueryText)
        }
    }

    @ViewBuilder
    private func onlineSubtitleEntryControls(landscape: Bool) -> some View {
        let primaryColor: Color = landscape ? .white : .primary
        let actionColor: Color = landscape ? Theme.accent : Theme.accentAlt
        let badgeColor: Color = landscape ? .white.opacity(Theme.Opacity.strong) : Theme.textSecondary
        let chevronColor: Color = landscape ? .white.opacity(Theme.Opacity.medium) : Theme.textMuted

        HStack(spacing: 8) {
            if !landscape {
                HPIcon(assetName: AppIcon.autoMatch.name, size: 15)
                    .font(.scaled(15, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 18)
            }
            Text(landscape ? "自动匹配" : "自动匹配在线字幕")
                .font(.scaled(14, weight: .medium))
                .foregroundStyle(primaryColor)
                .lineLimit(1)
            Spacer(minLength: 6)
            Toggle("自动匹配在线字幕", isOn: Binding(
                get: { playback.autoOnlineSubtitleEnabled },
                set: { playback.setAutoOnlineSubtitleEnabled($0) }
            ))
            .labelsHidden()
            .tint(Theme.accentFill)
            .accessibilityIdentifier("playback.onlineSubtitle.auto")
        }
        .padding(.leading, landscape ? 12 : 8)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, minHeight: landscape ? 40 : 44)

        if landscape {
            onlineSubtitleSearchButton(landscape: true, actionColor: actionColor, badgeColor: badgeColor, chevronColor: chevronColor)
                .buttonStyle(.plain)
        } else {
            onlineSubtitleSearchButton(landscape: false, actionColor: actionColor, badgeColor: badgeColor, chevronColor: chevronColor)
                .buttonStyle(MenuRowButtonStyle())
        }
    }

    private func onlineSubtitleSearchButton(landscape: Bool, actionColor: Color, badgeColor: Color, chevronColor: Color) -> some View {
        Button {
            enterOnlineSubtitleSearch()
        } label: {
            HStack(spacing: 8) {
                HPIcon(assetName: AppIcon.search.name, size: landscape ? 14 : 15)
                    .font(.scaled(landscape ? 14 : 15, weight: .medium))
                    .foregroundStyle(actionColor)
                    .frame(width: landscape ? 16 : 18)
                Text(landscape ? "搜在线 / 换条" : "搜索 / 换一条在线字幕…")
                    .font(.scaled(14, weight: .medium))
                    .foregroundStyle(actionColor)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if !onlineSubtitleEntryBadge.isEmpty {
                    Text(onlineSubtitleEntryBadge)
                        .font(.scaled(12))
                        .foregroundStyle(badgeColor)
                        .lineLimit(1)
                }
                HPIcon(assetName: AppIcon.forward.name, size: 11)
                    .font(.scaled(11, weight: .bold))
                    .foregroundStyle(chevronColor)
            }
            .padding(.leading, landscape ? 12 : 8)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, minHeight: landscape ? 40 : 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("playback.onlineSubtitle.search")
    }

    @ViewBuilder
    private func subtitleSyncControl(landscape: Bool) -> some View {
        let hasOffset = abs(playback.subtitleDelay) >= 0.05
        let titleColor: Color = landscape ? .white : .primary
        let buttonFill: Color = landscape ? Color.white.opacity(Theme.Opacity.faint) : Theme.tileTint
        let buttonTextColor: Color = landscape ? .white : Theme.textPrimary
        let offsetColor: Color = hasOffset ? (landscape ? Theme.accent : Theme.accentAlt) : (landscape ? Color.white.opacity(Theme.Opacity.strong) : Theme.textSecondary)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("字幕同步")
                    .font(.scaled(12, weight: .semibold))
                    .foregroundStyle(landscape ? Color.white.opacity(Theme.Opacity.strong) : Theme.textSecondary)
                Spacer(minLength: 4)
                Button {
                    Haptics.select()
                    playback.resetSubtitleDelay()
                    revealControls()
                } label: {
                    Text(hasOffset ? "\(playback.subtitleDelayLabel) · 归零" : playback.subtitleDelayLabel)
                        .font(.scaled(12, weight: hasOffset ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(offsetColor)
                }
                .buttonStyle(.plain)
                .disabled(!hasOffset)
                .accessibilityIdentifier("playback.subtitle.syncReset")
            }
            HStack(spacing: 4) {
                ForEach(Self.subtitleSyncSteps, id: \.label) { step in
                    Button {
                        Haptics.select()
                        playback.nudgeSubtitleDelay(by: step.delta)
                        revealControls()
                    } label: {
                        Text(landscape ? step.label.replacingOccurrences(of: "s", with: "") : step.label)
                            .font(.scaled(12, weight: .medium).monospacedDigit())
                            .foregroundStyle(buttonTextColor)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(buttonFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("字幕同步 \(step.label)")
                    .accessibilityIdentifier("playback.subtitle.sync.\(step.label)")
                }
            }
        }
        .padding(.horizontal, landscape ? 12 : 8)
        .padding(.vertical, 6)
        .foregroundStyle(titleColor)
    }

    private func onlineSubtitleSearchPanel(landscape: Bool, width: CGFloat, maxHeight: CGFloat) -> some View {
        let primaryColor: Color = landscape ? .white : .primary
        let secondaryColor: Color = landscape ? .white.opacity(Theme.Opacity.strong) : Theme.textSecondary
        let fieldFill: Color = landscape ? Color.white.opacity(Theme.Opacity.faint) : Theme.inputFill
        let listHeight = max(88, maxHeight - 122)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : Motion.snappy) { tracksSearching = false }
                } label: {
                    HStack(spacing: 6) {
                        HPIcon(assetName: AppIcon.back.name, size: 13)
                            .font(.scaled(13, weight: .bold))
                        Text("在线字幕")
                            .font(.scaled(15, weight: .semibold))
                    }
                    .foregroundStyle(primaryColor)
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("playback.onlineSubtitle.back")
                Spacer(minLength: 4)
                if playback.onlineSubtitleSearching {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.accent)
                }
            }
            .padding(.horizontal, 8)

            HStack(spacing: 6) {
                TextField("片名 / 剧集 / AV 番号", text: $onlineSubtitleQueryText)
                    .font(.scaled(13))
                    .foregroundStyle(primaryColor)
                    .submitLabel(.search)
                    .onSubmit {
                        playback.searchOnlineSubtitles(query: onlineSubtitleQueryText)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(fieldFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    .accessibilityIdentifier("playback.onlineSubtitle.query")
                Button {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    playback.searchOnlineSubtitles(query: onlineSubtitleQueryText)
                } label: {
                    Text("搜索")
                        .font(.scaled(13, weight: .semibold))
                        .foregroundStyle(landscape ? Theme.onAccentFill : Theme.onPrimary)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(landscape ? Theme.accentFill : Theme.primaryAction,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("playback.onlineSubtitle.submit")
            }
            .padding(.horizontal, 8)

            if !playback.onlineSubtitleStatus.isEmpty {
                Text(playback.onlineSubtitleStatus)
                    .font(.scaled(12))
                    .foregroundStyle(secondaryColor)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
            }

            let innerWidth = width - 12
            HuggingScroll(maxHeight: listHeight) {
                VStack(alignment: .leading, spacing: 2) {
                    if playback.onlineSubtitles.isEmpty && !playback.onlineSubtitleSearching {
                        Text("未找到候选字幕，可尝试修改关键词（如仅输入片名或 AV 番号）。")
                            .font(.scaled(12))
                            .foregroundStyle(secondaryColor)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: innerWidth - 16, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 10)
                    } else {
                        ForEach(playback.onlineSubtitles) { candidate in
                            onlineSubtitleCandidateRow(
                                candidate,
                                selected: playback.activeOnlineSubtitleID == Optional(candidate.id),
                                landscape: landscape,
                                innerWidth: innerWidth
                            )
                        }
                    }
                }
                .frame(width: innerWidth, alignment: .leading)
            }
        }
        .frame(width: width - 12, alignment: .leading)
    }

    private func onlineSubtitleCandidateRow(
        _ candidate: OnlineSubtitleCandidate,
        selected: Bool,
        landscape: Bool,
        innerWidth: CGFloat
    ) -> some View {
        let primaryColor: Color = landscape ? .white : .primary
        let secondaryColor: Color = landscape ? .white.opacity(Theme.Opacity.strong) : Theme.textSecondary
        return Button {
            Task { await playback.applyOnlineSubtitle(candidate) }
            revealControls()
        } label: {
            HStack(spacing: 8) {
                HPIcon(assetName: AppIcon.check.name, size: 13)
                    .font(.scaled(13, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.title)
                        .font(.scaled(13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? (landscape ? Theme.accent : Theme.accentAlt) : primaryColor)
                        .lineLimit(1)
                    Text(candidate.detailLine)
                        .font(.scaled(11))
                        .foregroundStyle(secondaryColor)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .frame(width: innerWidth, alignment: .leading)
            .background(
                selected ? (landscape ? Color.white.opacity(Theme.Opacity.faint) : Theme.tileTint) : Color.clear,
                in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("playback.onlineSubtitle.candidate.\(candidate.source.rawValue)")
    }

    /// 3×2 的比例格，每格一个小图示；下面一行是缩放和还原。选了不收起，方便接着调缩放
    private func aspectMenu(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            menuHeader("画面比例")
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(82), spacing: 4), count: 3), spacing: 4) {
                ForEach(VideoAspect.allCases) { option in
                    aspectMenuTile(option)
                }
            }
            HStack(spacing: 8) {
                Text("缩放")
                    .font(.scaled(12, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                Slider(value: Binding(get: { playback.zoom }, set: { playback.setZoom($0) }), in: 1...2)
                    .accessibilityLabel("画面缩放")
                Text("\(Int((playback.zoom * 100).rounded()))%")
                    .font(.scaled(12, weight: .semibold).monospacedDigit())
                    .frame(width: 38, alignment: .trailing)
                Button {
                    playback.setAspect(.fit)
                    playback.setZoom(1)
                    revealControls()
                } label: {
                    Text("还原")
                        .font(.scaled(12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("还原画面")
                .accessibilityIdentifier("playback.aspect.reset")
            }
            .padding(.horizontal, 6)
        }
        .padding(6)
        .frame(width: width)
    }

    private func aspectMenuTile(_ option: VideoAspect) -> some View {
        let selected = playback.aspect == option
        return Button {
            playback.setAspect(option)
            revealControls()
        } label: {
            VStack(spacing: 6) {
                AspectGlyph(option: option)
                Text(option.title)
                    .font(.scaled(12, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.primary)
            .frame(width: 82, height: 68)
            .background(selected ? Color.primary.opacity(0.08) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("playback.aspect.\(option.id)")
    }

    private func decodingMenu(width: CGFloat, maxHeight: CGFloat) -> some View {
        quickMenuBody("解码", width: width, maxHeight: maxHeight) {
            ForEach(VideoDecoding.allCases) { option in
                menuRow(option.title, selected: playback.decoding == option, id: "playback.decoding.\(option.id)") {
                    playback.setDecoding(option)
                    closeQuickMenu(after: 0.12)
                } content: {
                    menuTitle(option.title, selected: playback.decoding == option)
                }
            }
            menuNote("硬解码交给手机的视频芯片，省电、不容易发热；软解码很耗电，只在硬解码画面不正常时临时换用。")
        }
    }

    // MARK: 竖屏菜单里的通用部件（定时关闭菜单和五个快捷菜单共用）

    private func menuHeader(_ title: String) -> some View {
        Text(title)
            .font(.scaled(12, weight: .semibold))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
    }

    /// 选项行：和系统菜单（「我的」页里的选择菜单）一样——选中的在左边打一个勾，文字和底色都不变色；
    /// 按下时垫一块中性灰。不用主题色当选中色。
    private func menuRow<Content: View>(_ label: String, selected: Bool, id: String,
                                        action: @escaping () -> Void,
                                        @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                HPIcon(assetName: AppIcon.check.name, size: 14)
                    .font(.scaled(14, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                content()
                Spacer(minLength: 0)
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuRowButtonStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    /// 行里的文字：标题，加上可选的说明（并排或者放在下面一行）
    @ViewBuilder
    private func menuTitle(_ title: String, detail: String = "", selected: Bool, stacked: Bool = false) -> some View {
        let titleText = Text(Self.clipped(title, stacked ? 22 : 18))
            .font(.scaled(15))
            .foregroundStyle(Color.primary)
        let detailText = Text(Self.clipped(detail, 24))
            .font(.scaled(12))
            .foregroundStyle(Theme.textSecondary)
        if stacked && !detail.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                titleText.lineLimit(1)
                detailText.lineLimit(1)
            }
        } else {
            HStack(spacing: 8) {
                titleText.lineLimit(1)
                if !detail.isEmpty { detailText.lineLimit(1) }
            }
        }
    }

    private func menuNote(_ text: String) -> some View {
        Text(text)
            .font(.scaled(12))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }

    private var menuDivider: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: 0.5)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
    }

    /// 选集：与动漫详情页、片库详情页共用 UnifiedEpisodeShelf。
    /// 收起时单行横排卡片（自动居中到正在播放的一集），点「全部」平滑展开成完整网格与排序抽屉。
    private var episodesSection: some View {
        let shelfItems = items.enumerated().map { index, item in
            let progress = item.progress
            let finished = (progress ?? 0) >= 0.92
            let spokenValue: String
            if finished {
                spokenValue = "已看完"
            } else if let progress, progress > 0.02 {
                spokenValue = "看到 \(Int((progress * 100).rounded()))%"
            } else {
                spokenValue = ""
            }
            return EpisodeShelfItem(
                id: item.id,
                shortTitle: EpisodeShelfItem.numberedTitle(index + 1),
                accessibilityTitle: item.title,
                progress: progress,
                accessibilityValue: spokenValue,
                accessibilityID: "playback.episode.\(item.id)"
            )
        }

        return UnifiedEpisodeShelf(
            items: shelfItems,
            currentID: selectedID,
            summary: "\(playMode != .off ? "\(playMode.shortTitle) · " : "")共 \(max(items.count, 1)) 集",
            isExpanded: $episodesExpanded,
            isDescending: $episodesDescending,
            showsNowPlayingOnCurrent: true,
            identifiers: EpisodeShelfIdentifiers(
                toggle: "playback.episodes.all",
                ascending: "playback.episodes.ascending",
                descending: "playback.episodes.descending",
                rangePrefix: "playback.episodes.range"
            ),
            onSelect: { item in
                onSelect(item.id)
                revealControls()
            },
            expandedFooter: {
            HStack {
                Text("播完后")
                    .font(Theme.Typo.row)
                    .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: Theme.Space.sm)
                Menu {
                    ForEach(PlaybackPlayMode.allCases) { mode in
                        Button {
                            onPlayModeChange?(mode)
                            revealControls()
                        } label: {
                            Label(mode.title, systemImage: mode == playMode ? "checkmark" : mode.icon)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: playMode.icon)
                        Text(playMode.title)
                    }
                    .font(Theme.Typo.row)
                    .foregroundStyle(playMode == .off ? Theme.textSecondary : Theme.textPrimary)
                }
                .accessibilityIdentifier("playback.episodes.playMode")
            }
            .frame(minHeight: 44)
            }
        )
        .padding(.top, Theme.Space.xl)
    }

    /// 「接下来」：左边一块画面位（下一集还没播过，没有截图，放一个中性的视频图标），
    /// 中间是灰字「接下来 · 第 N 集」和片名，右边一个主操作色的圆形播放键。
    @ViewBuilder
    private var nextCard: some View {
        if let id = nextID, let nextIndex = items.firstIndex(where: { $0.id == id }) {
            let next = items[nextIndex]
            Button {
                onSelect(id)
                revealControls()
            } label: {
                HStack(spacing: 12) {
                    HPIcon(icon: .video, size: 22)
                        .font(.scaled(22, weight: Theme.iconWeight))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 104, height: 58)
                        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Radius.poster, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(items.count > 1 ? "接下来 · 第 \(nextIndex + 1) 集" : "接下来")
                            .font(.scaled(12, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                        Text(next.title)
                            .font(.scaled(15, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if playMode == .repeatOne {
                            Text("当前为单集循环")
                                .font(.scaled(12))
                                .foregroundStyle(Theme.textTertiary)
                        } else if playMode != .off {
                            Text("本集结束后自动播放")
                                .font(.scaled(12))
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                    Spacer(minLength: 0)
                    HPIcon(icon: .play, size: 14)
                        .font(.scaled(14, weight: .semibold))
                        .foregroundStyle(Theme.onPrimary)
                        .frame(width: 36, height: 36)
                        .background(Theme.primaryAction, in: Circle())
                        .accessibilityHidden(true)
                }
                .padding(10)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable(scale: 0.98))
            .padding(.top, 18)
            .accessibilityIdentifier("playback.nextCard")
        }
    }

    private var fileRows: [(String, String)] {
        var rows: [(String, String)] = [("文件", title)]
        if playback.fileSize > 0 {
            rows.append(("大小", ByteCountFormatter.string(fromByteCount: playback.fileSize, countStyle: .file)))
        }
        let codecs = [playback.videoCodecName, playback.audioCodecName].filter { !$0.isEmpty }
        if !codecs.isEmpty { rows.append(("编码", codecs.joined(separator: " · "))) }
        if playback.duration > 0 { rows.append(("时长", timeText(playback.duration))) }
        return rows
    }

    /// 文件信息：一张卡片，行与行之间不画分隔线（全应用的列表都不要分隔线）；
    /// 已缓存放最后一行，下面一条细进度条表示缓存到了哪里。
    private var fileInfoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("文件信息")
                .font(.scaled(18, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
            VStack(spacing: 0) {
                ForEach(Array(fileRows.enumerated()), id: \.offset) { _, row in
                    fileRow(row.0, row.1)
                }
                if playback.bufferedUntil > 1 {
                    VStack(spacing: 8) {
                        fileRow("已缓存", "到 " + timeText(playback.bufferedUntil), minHeight: 0)
                        if playback.duration > 0 {
                            GeometryReader { proxy in
                                Capsule().fill(Theme.track)
                                    .overlay(alignment: .leading) {
                                        Capsule().fill(Theme.textSecondary)
                                            .frame(width: proxy.size.width * min(1, max(0, playback.bufferedUntil / playback.duration)))
                                    }
                            }
                            .frame(height: 4)
                            .accessibilityHidden(true)
                        }
                    }
                    .padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
        }
        .padding(.top, 22)
    }

    private func fileRow(_ key: String, _ value: String, minHeight: CGFloat = 44) -> some View {
        HStack(spacing: 16) {
            Text(key)
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.scaled(15).monospacedDigit())
        .frame(minHeight: minHeight)
        .accessibilityElement(children: .combine)
    }

    // MARK: 设置面板

    /// 面板右上角的关闭钮：深色沿用玻璃圆钮；浅色的白底面板上玻璃看不清，换成一块淡灰圆底
    @ViewBuilder
    private func panelClose(_ label: String, action: @escaping () -> Void) -> some View {
        if lightChrome {
            Button(action: action) {
                HPIcon(assetName: AppIcon.close.name, size: 12)
                    .font(.scaled(12, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 32, height: 32)
                    .background(Color.primary.opacity(0.06), in: Circle())
                    .overlay { Circle().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5) }
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        } else {
            GlassIconButton(systemImage: AppIcon.close.name, label: label, diameter: 32, action: action)
        }
    }

    // MARK: 播放列表

    private func playlistPanel(landscape: Bool, insets: EdgeInsets) -> some View {
        ZStack(alignment: landscape ? .trailing : .bottom) {
            Color.black.opacity(Theme.Opacity.soft)
                .contentShape(Rectangle())
                .onTapGesture { closeList() }

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("选集")
                        .font(.title2.bold())
                    Text("\(items.count)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    panelClose("关闭选集") { closeList() }
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 10)

                Text(title).font(.caption).foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 18).padding(.bottom, 12)
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            playlistRow(item, index: index)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 18)
                }
            }
            .padding(.top, landscape ? insets.top : 6)
            .padding(.trailing, landscape ? insets.trailing : 0)
            .padding(.bottom, insets.bottom)
            .frame(width: landscape ? 340 + insets.trailing : nil)
            .frame(maxWidth: landscape ? 420 : .infinity)
            .frame(maxHeight: landscape ? .infinity : 560)
            .playerPanelBackground(cornerRadius: landscape ? 0 : Theme.Radius.sheet)
            .designScreen("episodes")
        }
        .transition(.move(edge: landscape ? .trailing : .bottom).combined(with: .opacity))
    }

    private func playlistRow(_ item: PlaybackListItem, index: Int) -> some View {
        let current = item.id == selectedID
        return Button {
            closeList()
            onSelect(item.id)
            revealControls()
        } label: {
            HStack(spacing: 12) {
                Group {
                    if current {
                        HPIcon(assetName: AppIcon.audio.name, size: 13)
                            .font(.scaled(13, weight: .bold))
                            .foregroundStyle(Theme.accent)
                    } else {
                        Text("\(index + 1)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .frame(width: 26)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline.weight(current ? .semibold : .regular))
                        .foregroundStyle(current ? Theme.accentAlt : Color.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 11)
            .background(current ? Color.primary.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("playback.item.\(item.id)")
    }

    // MARK: 状态与提示

    /// 加载、缓冲和出错提示放在画面中间，控制栏隐藏时也能看到。
    @ViewBuilder
    private var centerStatus: some View {
        let message = !error.isEmpty ? error : playback.error
        if !message.isEmpty {
            errorCard(message)
                .transition(.opacity)
        } else if showBusy && (loading || playback.buffering) && adjustment == nil {
            bufferingPill
                .transition(.opacity)
        }
    }

    private func errorCard(_ text: String) -> some View {
        VStack(spacing: 12) {
            HPIcon(assetName: AppIcon.alert.name, size: 20)
                .font(.scaled(20, weight: .semibold))
                .foregroundStyle(Color(uiColor: .systemYellow))
            Text(text)
                .font(.subheadline)
                .multilineTextAlignment(.center)
            if error.isEmpty && !playback.errorDetail.isEmpty {
                // 内核给出的具体原因，截图发过来就能看出是哪一步出的错
                Text(playback.errorDetail)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(Theme.Opacity.strong))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
            Button {
                // 播放中途断掉的，从原位置重新连接；还没拿到地址的（例如 115 接口出错），重新加载
                if error.isEmpty && playback.canRetryInPlace {
                    playback.retry()
                } else {
                    onRetry()
                }
                revealControls()
            } label: {
                Text("重试")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 2)
            }
            .tint(.white)
            .glassProminentButton()
            if error.isEmpty {
                // 真机上打不开时，把内核日志复制下来发给开发者
                Button {
                    diagnosticsCopier.copy(diagnosticsText)
                } label: {
                    Text(diagnosticsCopier.isCopied() ? "已复制" : "复制诊断信息")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(Theme.Opacity.heavy))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("playback.copyDiagnostics")
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .frame(maxWidth: 320)
        .playerPanelBackground(cornerRadius: Theme.Radius.sheet)
    }

    /// 开播前 1.5 秒、播放中 0.8 秒内缓冲好了就什么都不显示；超过了才出转圈
    private func updateBusy(_ busy: Bool) {
        busyTask?.cancel()
        guard busy else {
            showBusy = false
            diagnosticsCopier.reset()
            return
        }
        let delay: UInt64 = playback.hasPlayed && !loading ? 800_000_000 : 1_500_000_000
        busyTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showBusy = true }
        }
    }

    /// 缓冲时画面中间一个转圈，下面是当前网速和已经缓存了多少秒
    private var bufferingPill: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text(bufferingText)
                .font(.footnote.weight(.semibold).monospacedDigit())
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .frame(maxWidth: 280)
        .shadow(color: .black.opacity(Theme.Opacity.strong), radius: 6, y: 1)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("playback.cacheStatus")
    }

    /// 长按快进：顶部的玻璃胶囊。未锁定长按时提示「上滑锁定 / 松手锁定」；锁定后松手隐藏，再次长按时提示「快进中 · 下滑取消」。
    private var boostPill: some View {
        let rateText = String(format: "%g", playback.effectiveRate)
        let showingUnlockHint = boostLocked && boostUnlockHolding
        let showSwipeUpHint = !showingUnlockHint && !boostLockPrimed && gestureSettings.longPressExtra == .swipeUpToLock
        let useLockGlyph = showingUnlockHint || boostLockPrimed
        return HStack(spacing: 8) {
            HPIcon(assetName: (useLockGlyph ? AppIcon.lock : AppIcon.skip).name, size: 13)
                .font(.scaled(13, weight: .bold))
                .foregroundStyle(useLockGlyph ? Theme.HUD.playerAccent : Theme.gold)
            if showingUnlockHint {
                Text("\(rateText)× 快进中")
                    .font(.scaled(13, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text("下滑取消")
                    .font(.scaled(11, weight: .medium))
                    .foregroundStyle(Theme.textSecondaryOnArtwork)
                    .lineLimit(1)
            } else if boostLockPrimed {
                Text("松手锁定 \(rateText)× 倍速")
                    .font(.scaled(13, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            } else {
                Text("\(rateText)× 快进中")
                    .font(.scaled(13, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if showSwipeUpHint {
                    Text("上滑锁定")
                        .font(.scaled(11, weight: .medium))
                        .foregroundStyle(Theme.textSecondaryOnArtwork)
                        .lineLimit(1)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 36)
        .glassCapsule()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("playback.boostHUD")
    }

    /// 分区双击左右快进/快退反馈：显示在对应半屏居中，不挡字幕和中线主体
    private func doubleTapOverlay(region: PlaybackDoubleTapRegion, seconds: Double) -> some View {
        let forward = region == .right
        let amount = Int(abs(seconds).rounded())
        let badge = HStack(spacing: 6) {
            HPIcon(assetName: (forward ? AppIcon.seek : AppIcon.seekBack).name, size: 15)
                .font(.scaled(15, weight: .bold))
                .foregroundStyle(Theme.HUD.playerAccent)
            Text("\(forward ? "+" : "-")\(amount) 秒")
                .font(.scaled(14, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
        .glassCapsule()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("playback.doubleTapHUD")

        return HStack(spacing: 0) {
            if forward {
                Spacer(minLength: 0)
                badge.frame(maxWidth: .infinity)
            } else {
                badge.frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 手势提示始终位于同一顶部位置，操作栏显隐不改变这个距离。
    private static let hudTopInset: CGFloat = 18

    /// 亮度、音量、跳转或轻提示出现在顶部时，顶栏按钮淡出让位，避免挤压胶囊长度或互相重叠；底栏保持可见。
    private var topBarYieldingToHUD: Bool {
        adjustment != nil
    }

    /// 亮度与音量提示胶囊的正常宽度：不受右上角投屏、小窗等功能图标数量挤压。
    nonisolated static func levelHUDWidth(landscape: Bool, width: CGFloat) -> CGFloat {
        let target: CGFloat = landscape ? 280 : 240
        let margin: CGFloat = landscape ? 32 : 48
        return min(target, max(180, width - margin))
    }

    /// 仅用于锁定倍速胶囊与可见顶栏共存时给两侧操作按钮留出空间（取左右单侧较大值）。
    private func topHUDWidth(landscape: Bool, insets: EdgeInsets, width: CGFloat) -> CGFloat {
        let side: CGFloat
        if landscape {
            let leadingSide = max(insets.leading, 28) + 42 + 12 + 80 + 12
            let trailingSide = max(insets.trailing, 28) + (playback.pictureInPictureSupported ? 208 : 154) + (showsCastButton ? 52 : 0) + 12
            side = max(leadingSide, trailingSide)
        } else {
            side = 4 + 128 + 12
        }
        return max(96, min(280, width - side * 2))
    }

    /// 跳转时间、亮度、音量提示共用顶部位置；顶部按钮在让位期间淡出。
    @ViewBuilder
    private func hudLayer(insets: EdgeInsets, landscape: Bool, width: CGFloat, levelWidth: CGFloat) -> some View {
        let maxNoticeWidth = max(180, width - 32)
        ZStack {
            if let adjustment {
                switch adjustment.kind {
                case .seek:
                    PlayerSeekHUD(time: timeText(adjustment.targetTime ?? 0),
                                  delta: "\(adjustment.title) \(adjustment.valueText)",
                                  progress: playback.duration > 0 ? adjustment.progress : nil,
                                  cancelled: adjustment.cancelled)
                        .frame(maxWidth: max(180, width - 32))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, insets.top + Self.hudTopInset)
                        .transition(.opacity)
                case .brightness, .volume:
                    PlayerLevelHUD(kind: adjustment.kind == .brightness ? .brightness : .volume,
                                   value: adjustment.progress, width: levelWidth)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, insets.top + Self.hudTopInset)
                        .transition(.opacity)
                case .notice:
                    PlayerNoticeHUD(text: adjustment.valueText)
                        .frame(maxWidth: min(landscape ? 360 : maxNoticeWidth, maxNoticeWidth))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, insets.top + Self.hudTopInset)
                        .transition(.opacity)
                }
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: adjustment?.kind)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playback.adjustmentHUD")
    }

    private var bufferingText: String {
        guard playback.buffering else { return loadingText }
        var parts: [String] = []
        if !speedLabel.isEmpty { parts.append(speedLabel) }
        if playback.cachedSeconds >= 1 { parts.append("已缓冲 \(Int(playback.cachedSeconds)) 秒") }
        let detail = parts.isEmpty ? "正在缓冲" : parts.joined(separator: " · ")
        // 自动重连时说明在做什么，免得以为卡死了
        guard !playback.statusNote.isEmpty else { return detail }
        return parts.isEmpty ? playback.statusNote : "\(playback.statusNote)\n\(detail)"
    }

    /// 磁力边下边播用它自己的节点和速度，其他视频用内核报告的下载速度
    private var speedLabel: String {
        if !networkStatus.isEmpty { return networkStatus }
        guard playback.downloadSpeed > 0 else { return "" }
        return Self.speedText(playback.downloadSpeed)
    }

    private static func speedText(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_048_576 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576)
        }
        return String(format: "%.0f KB/s", max(bytesPerSecond / 1024, 1))
    }

    // MARK: 小部件

    private func controlIcon(_ name: String, label: String, size: CGFloat = 20, frame: CGFloat = 44) -> some View {
        HPIcon(assetName: name, size: size)
            .font(.scaled(size, weight: .semibold))
            .frame(width: frame, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(label)
    }

    // MARK: 状态

    private var previousID: String? { adjacent(-1) }
    private var nextID: String? { adjacent(1) }
    private func adjacent(_ offset: Int) -> String? {
        guard let i = items.firstIndex(where: { $0.id == selectedID }), items.indices.contains(i + offset) else { return nil }
        return items[i + offset].id
    }
    private func move(_ offset: Int) { if let id = adjacent(offset) { onSelect(id); revealControls() } }
    private func lock() {
        locked = true
        if gestureSettings.lockDisablesAllGestures, boostLocked || boosting {
            cancelLockedBoost(silent: true)
        }
        popover = nil
        showPortraitMore = false
        quickMenu = nil
        showList = false
        revealControls()
    }
    private func unlock() {
        locked = false
        revealControls()
    }
    /// 竖屏的选集抽屉（横屏的选集是弹出层）
    private func openList() {
        hideTask?.cancel()
        quickMenu = nil
        showPortraitMore = false
        withAnimation(reduceMotion ? nil : Motion.smooth) { showList = true }
    }
    private func closeList() {
        withAnimation(reduceMotion ? nil : Motion.smooth) { showList = false }
        revealControls()
    }
    /// 竖屏右上角「…」从按钮下面展开
    private func togglePortraitMore() {
        if showPortraitMore { closePortraitMore(); return }
        hideTask?.cancel()
        quickMenu = nil
        showList = false
        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : Self.popoverSpring) { showPortraitMore = true }
    }
    private func closePortraitMore() {
        withAnimation(popoverCloseAnimation) { showPortraitMore = false }
        revealControls()
    }
    /// 竖屏快捷入口：点一下在按钮旁边弹出菜单，再点（或点菜单以外的地方）收起
    private func toggleQuickMenu(_ menu: QuickMenu) {
        if quickMenu == menu { closeQuickMenu(); return }
        hideTask?.cancel()
        popoverCloseTask?.cancel()
        showPortraitMore = false
        showList = false
        tracksSearching = false
        if menu == .tracks {
            onlineSubtitleQueryText = playback.onlineSubtitleSearchQuery
        }
        if menu == .quality { onOpenQuality() }
        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : Self.popoverSpring) { quickMenu = menu }
    }
    /// 选完一项时可以稍等一下再收，让勾先亮起来
    private func closeQuickMenu(after delay: Double = 0) {
        popoverCloseTask?.cancel()
        guard delay > 0 else {
            withAnimation(popoverCloseAnimation) { quickMenu = nil }
            tracksSearching = false
            revealControls()
            return
        }
        popoverCloseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            closeQuickMenu()
        }
    }
    private func setSleepTimer(_ option: SleepTimer) {
        sleepTimer = option
        onSleepAtEpisodeEndChanged?(option == .episodeEnd)
        sleepTask?.cancel()
        guard case .minutes(let minutes) = option else { return }
        sleepTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            if playback.playing { playback.toggle() }
            sleepTimer = .off
            showNotice("定时关闭：已暂停播放")
        }
    }
    private var pipIconName: String { playback.pictureInPictureActive ? AppIcon.pictureInPictureExit.name : AppIcon.pictureInPicture.name }
    private var pipLabel: String { playback.pictureInPictureActive ? "退出小窗" : "小窗播放" }
    private func togglePictureInPicture() {
        revealControls()
        playback.togglePictureInPicture()
    }
    private func takeScreenshot() {
        revealControls()
        Task { @MainActor in
            let saved = await playback.screenshot()
            showNotice(saved ? "截图已保存到相册" : "截图未保存，请检查相册权限或稍后重试")
        }
    }
    private func applyVolume(_ value: Double) {
        systemVolume.set(value)
        if !systemVolume.controlsSystemVolume { playback.setSoftwareVolume(value) }
        if value > 0 && playback.muted { playback.setMuted(false) }
    }
    private func timeText(_ value: Double) -> String {
        guard value.isFinite && value >= 0 else { return "00:00" }
        return PlaybackController.clock(value)
    }
    /// 发弹幕：没登录先弹登录面板
    private func composeDanmaku() {
        guard AnimeAccount.shared.isSignedIn else { showSignIn = true; return }
        popover = nil
        composer = .danmaku
    }

    /// iPhone SE 这类窄屏横过来，倍速旁边放不下输入框，只放一个图标
    private static var narrowLandscape: Bool {
        max(UIScreen.main.bounds.width, UIScreen.main.bounds.height) < 800
    }

    private func revealControls() {
        if InterfacePreview.active { controlsVisible = true; return }
        if !controlsVisible {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { controlsVisible = true }
        }
        hideTask?.cancel()
#if DEBUG
        if ProcessInfo.processInfo.environment["HPLAYER_UI_TEST_KEEP_CONTROLS_VISIBLE"] == "1" {
            return
        }
#endif
        // 没人操作满 5 秒就收起控制栏。数的过程中在缓冲、拖进度、调亮度音量、长按快进或开着面板，就从头再数。
        // 以前只在第 5 秒检查一次：那一刻正好在缓冲（打开 115 的视频常常要超过 5 秒）就再也不收起，
        // 液态玻璃的控制栏一直盖在画面上，每一帧都要重新模糊下面的视频，GPU 白白多干活、手机发烫。
        hideTask = Task { @MainActor in
            let step: UInt64 = 500_000_000
            var idle: UInt64 = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: step)
                guard !Task.isCancelled, controlsVisible else { return }
                // VoiceOver 用户要逐个摸按钮，控制栏自动收起会让按钮在手指下消失；开着 VoiceOver 时一直显示，
                // 想收起可以点一下画面。
                let busy = showList || quickMenu != nil || showPortraitMore || popover != nil || dragging || boosting || composer != nil
                    || adjustment != nil || playback.buffering || UIAccessibility.isVoiceOverRunning
                idle = busy ? 0 : idle + step
                if idle >= 5_000_000_000 {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { controlsVisible = false }
                    return
                }
            }
        }
    }
    /// 播放画面的无障碍值。界面测试靠一串内部参数检查手势效果；
    /// 正式使用时 VoiceOver 会把它读出来，所以只在界面测试里给参数，平时只读播放进度。
    private var gestureStatus: String {
        if Self.exposesDiagnosticStatus { return diagnosticStatus }
        guard playback.duration > 0 else { return loading ? loadingText : "" }
        let position = "已播放 \(timeText(playback.currentTime))，共 \(timeText(playback.duration))"
        return playback.playing ? position : "已暂停，\(position)"
    }

    private static var exposesDiagnosticStatus: Bool {
        #if DEBUG
        return isUITest
        #else
        return false
        #endif
    }

    private var diagnosticStatus: String {
        "\(lastAdjustment); brightness=\(String(format: "%.3f", brightnessLevel)); volume=\(String(format: "%.3f", systemVolume.level)); time=\(String(format: "%.3f", playback.engineTime)); rate=\(String(format: "%g", playback.effectiveRate)); avsync=\(String(format: "%.3f", playback.avSync ?? .nan)); boostAVSyncPeak=\(String(format: "%.3f", playback.boostAVSyncPeak ?? .nan)); buffering=\(playback.buffering ? 1 : 0); \(pictureDiagnostics); note=\(playback.statusNote); error=\(playback.error)"
    }

    /// 视频那一块和整块画面图层在播放区域里的位置，界面测试用它确认画面铺满了小窗
    private var pictureDiagnostics: String {
        let picture = playback.pictureFrame
        let canvas = playback.canvasFrame
        let values: [(String, CGFloat)] = [
            ("aspect", CGFloat(playback.displayAspect ?? 0)),
            ("pictureX", picture.minX), ("pictureY", picture.minY), ("pictureW", picture.width), ("pictureH", picture.height),
            ("canvasX", canvas.minX), ("canvasY", canvas.minY), ("canvasW", canvas.width), ("canvasH", canvas.height),
        ]
        return values.map { "\($0.0)=\(String(format: "%.2f", Double($0.1)))" }.joined(separator: "; ")
    }

    private func handleSingleTap() {
        toggleControls()
    }

    private func handleDoubleTap(at location: CGPoint, in size: CGSize) {
        guard !locked, !showList, quickMenu == nil, popover == nil, !closing else { return }
        switch gestureSettings.doubleTapAction {
        case .off:
            return
        case .playPause:
            hideControlsForGesture()
            playback.toggle()
        case .splitSeekAndToggle:
            let region = gestureSettings.doubleTapRegion(at: location.x, width: size.width)
            switch region {
            case .center:
                hideControlsForGesture()
                playback.toggle()
            case .left, .right:
                hideControlsForGesture()
                guard playback.seekable, playback.duration > 0 else {
                    showNotice(playback.duration > 0 ? "视频还在加载，暂时不能快进快退" : "这个视频不支持快进快退")
                    return
                }
                let step = gestureSettings.doubleTapStep.seconds
                let delta = region == .right ? step : -step
                let ceiling = max(playback.currentTime, playback.duration - 2)
                let target = min(max(playback.currentTime + delta, 0), max(0, ceiling))
                playback.seek(to: target, exact: true)
                PlayerHaptics.tap()

                let nextAccumulated = (doubleTapRegion == region ? doubleTapSeconds : 0) + delta
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    doubleTapRegion = region
                    doubleTapSeconds = nextAccumulated
                }
                let sign = nextAccumulated >= 0 ? "+" : "-"
                let verb = nextAccumulated >= 0 ? "快进" : "快退"
                lastAdjustment = "\(verb) \(sign)\(Int(abs(nextAccumulated).rounded()))s"
                doubleTapHideTask?.cancel()
                doubleTapHideTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 850_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        doubleTapRegion = nil
                        doubleTapSeconds = 0
                    }
                }
            }
        }
    }

    private func toggleControls() {
        if popover != nil { closePopover(); return }
        if showPortraitMore { closePortraitMore(); return }
        if quickMenu != nil { closeQuickMenu(); return }
        if controlsVisible {
            hideTask?.cancel()
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { controlsVisible = false }
        } else {
            revealControls()
        }
    }

    /// Screen gestures show only their HUD. Only a tap should bring the controls back.
    private func hideControlsForGesture() {
        hideTask?.cancel()
        adjustmentHideTask?.cancel()
        adjustment = nil
        if controlsVisible {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { controlsVisible = false }
        }
    }

    /// 当前是否允许触发长按倍速：暂停且未锁定倍速、或已经进入拖动时禁止长按抢占手势。
    private var canBeginLongPressGesture: Bool {
        if locked && gestureSettings.lockDisablesAllGestures { return false }
        guard gestureSettings.longPressBoostEnabled,
              !showList, quickMenu == nil, popover == nil, !closing,
              panKind == nil else { return false }
        return playback.playing || boostLocked
    }

    private func setBoost(_ enabled: Bool) {
        if enabled {
            if locked && gestureSettings.lockDisablesAllGestures { return }
            guard gestureSettings.longPressBoostEnabled,
                  !showList, quickMenu == nil, popover == nil, panKind == nil,
                  playback.playing || boostLocked else { return }
            if boostTracker.beginHold() {
                hideControlsForGesture()
                boosting = true
                playback.setBoost(true, rate: gestureSettings.longPressBoostRate.rate)
                lastAdjustment = "长按 \(String(format: "%g", playback.effectiveRate))×"
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                // 已锁定倍速：再次长按期间显示「快进中 · 下滑取消」，等待手指下滑取消锁定
                hideControlsForGesture()
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        } else {
            if boostLocked {
                boostTracker.cancelHold()
                return
            }
            boostTracker.cancelHold()
            if boosting {
                boosting = false
                playback.setBoost(false)
            }
        }
    }

    /// 长按期间的手指移动：未锁定时上滑预告锁定、松手锁定；已锁定时下滑立即取消锁定恢复原速。
    private func handleLongPressDrag(_ state: UIGestureRecognizer.State, origin: CGPoint, translation: CGPoint, size: CGSize) {
        guard boosting || boostLocked else { return }
        let allowsSwipeToLock = gestureSettings.longPressExtra == .swipeUpToLock
        switch state {
        case .changed:
            switch boostTracker.updateDrag(
                translationY: translation.y,
                surfaceHeight: size.height,
                allowsSwipeToLock: allowsSwipeToLock
            ) {
            case .primedLock:
                Haptics.select()
            case .unlocked:
                boosting = false
                playback.setBoost(false)
                lastAdjustment = "取消锁定倍速"
                Haptics.tap()
            case .none, .unprimedLock, .locked:
                break
            }
        case .ended:
            if boostTracker.endHold(allowsSwipeToLock: allowsSwipeToLock) == .locked {
                Haptics.success()
                lastAdjustment = "锁定倍速 \(String(format: "%g", playback.effectiveRate))×"
            }
        case .cancelled, .failed:
            boostTracker.cancelHold()
        default:
            break
        }
    }

    private func cancelLockedBoost(silent: Bool = false) {
        boostTracker.reset()
        if boosting {
            boosting = false
            playback.setBoost(false)
        }
        if !silent { Haptics.tap() }
    }

    /// 双指捏合画面：支持「适应 / 填充切换」与「自由缩放（1.0× – 2.0×）」
    private func handlePinch(_ state: UIGestureRecognizer.State, scale: CGFloat, velocity: CGFloat) {
        guard !locked, !showList, quickMenu == nil, popover == nil, !closing else { return }
        let mode = gestureSettings.pinchAction
        guard mode != .off else { return }

        switch state {
        case .began:
            hideControlsForGesture()
            pinchStartZoom = playback.zoom
            pinchToggleFired = false
        case .changed:
            switch mode {
            case .off:
                break
            case .toggleFill:
                guard !pinchToggleFired else { return }
                if scale >= 1.18 {
                    if playback.aspect != .fill || playback.zoom > 1.01 {
                        playback.setZoom(1)
                        playback.setAspect(.fill)
                        pinchToggleFired = true
                        Haptics.select()
                        showNotice("填充画面")
                    }
                } else if scale <= 0.85 {
                    if playback.aspect != .fit || playback.zoom > 1.01 {
                        playback.setZoom(1)
                        playback.setAspect(.fit)
                        pinchToggleFired = true
                        Haptics.select()
                        showNotice("适应画面")
                    }
                }
            case .freeZoom:
                let target = min(max(pinchStartZoom * Double(scale), 1.0), 2.0)
                playback.setZoom(target)
                showNotice("画面缩放 \(Int((target * 100).rounded()))%")
            }
        case .ended, .cancelled, .failed:
            if mode == .freeZoom, playback.zoom > 1.0, playback.zoom < 1.06 {
                playback.setZoom(1.0)
                Haptics.select()
                showNotice("画面缩放 100%")
            }
            pinchToggleFired = false
        default:
            break
        }
    }

    // MARK: 手势

    private var canPan: Bool {
        !(locked && gestureSettings.lockDisablesAllGestures)
            && !showList && quickMenu == nil && popover == nil && !closing
    }

    private func panConfiguration(at origin: CGPoint, size: CGSize, landscape: Bool) -> PlaybackPanConfiguration? {
        guard canPan, size.width > 0, size.height > 0 else { return nil }
        return PlaybackPanConfiguration(
            isLandscape: landscape,
            horizontalSeekEnabled: gestureSettings.horizontalSeekEnabled,
            verticalAction: locked ? .off : gestureSettings.verticalAction(
                at: origin.x, width: size.width, isLandscape: landscape
            )
        )
    }

    private func handlePan(_ event: PlaybackPanEvent) {
        let state = event.state
        let translation = event.translation
        let size = event.size

        if state == .cancelled || state == .failed {
            // 被系统接走了（下拉控制中心、上滑回桌面等）：已经调了的亮度 / 音量退回到起手前，不留下误调
            switch panKind {
            case .volume: applyVolume(adjustmentStartVolume)
            case .brightness:
                ScreenBrightness.screen.brightness = CGFloat(adjustmentStartBrightness)
                brightnessLevel = adjustmentStartBrightness
            default: break
            }
            endPanScrub()
            seekCancelled = false
            panKind = nil
            adjustment = nil
            return
        }
        guard canPan, size.width > 0, size.height > 0 else {
            // 横滑到一半被别的面板打断：进度条别停在半路
            if state == .ended {
                endPanScrub()
                seekCancelled = false
                panKind = nil
            }
            return
        }
        let justBegan = state == .began
        if justBegan {
            PlayerHaptics.prepareForSeek()
            if !boostLocked { setBoost(false) }
            panKind = nil
            seekCancelled = false
            hideControlsForGesture()
            switch event.drag.kind {
            case .seek:
                guard playback.seekable, playback.duration > 0 else {
                    showNotice(playback.duration > 0 ? "视频还在加载，暂时不能拖动进度" : "这个视频不支持拖动进度")
                    return
                }
                adjustmentStartTime = playback.currentTime
                panKind = .seek
                beginPanScrub(at: adjustmentStartTime)
                PlayerHaptics.fire(panSeekHaptics.begin(
                    at: adjustmentStartTime,
                    duration: playback.duration,
                    positionPt: 0
                ))
            case .brightness:
                adjustmentStartBrightness = Double(ScreenBrightness.screen.brightness)
                panKind = .brightness
            case .volume:
                adjustmentStartVolume = systemVolume.currentLevel()
                panKind = .volume
            }
        }
        guard let panKind else { return }
        adjustmentHideTask?.cancel()
        let moveX = translation.x - event.drag.base.x
        let moveY = translation.y - event.drag.base.y
        switch panKind {
        case .notice:
            break
        case .seek:
            // 滑满一屏宽能跳的时长由灵敏度决定（精准 / 标准 / 快速）
            let range = gestureSettings.seekSensitivity.seekRange(duration: playback.duration)
            // 滑过头也只停在结尾前 5 秒，不会一下跳到最后、直接播完停住
            let ceiling = max(adjustmentStartTime, playback.duration - 5)
            let maxTarget = max(0, ceiling)
            let target = min(max(adjustmentStartTime + Double(moveX / size.width) * range, 0), maxTarget)
            let shouldCancel = gestureSettings.shouldCancelSeek(translationY: moveY, surfaceHeight: size.height)
            if shouldCancel != seekCancelled {
                seekCancelled = shouldCancel
                PlayerHaptics.fire(.cancelToggle(cancelled: seekCancelled))
            }
            if !seekCancelled && !justBegan {
                PlayerHaptics.fire(panSeekHaptics.update(
                    target: target,
                    duration: playback.duration,
                    upperBound: maxTarget,
                    positionPt: Double(moveX)
                ))
            }
            adjustment = seekAdjustment(target: target, from: adjustmentStartTime, cancelled: seekCancelled)
            // 只更新跳转预览，松手才真正跳转；操作栏和进度条保持隐藏。
            dragTime = seekCancelled ? adjustmentStartTime : target
        case .brightness:
            let gain = gestureSettings.levelSensitivity.multiplier
            let value = min(max(adjustmentStartBrightness - Double(moveY / size.height) * gain, 0.02), 1)
            ScreenBrightness.screen.brightness = CGFloat(value)
            brightnessLevel = value
            brightnessAdjusted = true
            adjustment = PlaybackAdjustment(kind: .brightness, title: "亮度", valueText: "\(Int((value * 100).rounded()))%", progress: value)
        case .volume:
            let gain = gestureSettings.levelSensitivity.multiplier
            let value = min(max(adjustmentStartVolume - Double(moveY / size.height) * gain, 0), 1)
            applyVolume(value)
            adjustment = PlaybackAdjustment(kind: .volume, title: "音量", valueText: "\(Int((value * 100).rounded()))%", progress: value)
        }
        if let adjustment { lastAdjustment = "\(adjustment.title) \(adjustment.valueText)" }
        if state == .ended {
            let wasCancelled = seekCancelled
            if panKind == .seek {
                if let target = adjustment?.targetTime, !wasCancelled, abs(target - adjustmentStartTime) >= 0.05 {
                    playback.seek(to: target)
                    PlayerHaptics.fire(panSeekHaptics.end(finalTarget: target))
                } else {
                    panSeekHaptics.reset()
                }
            }
            endPanScrub()
            seekCancelled = false
            self.panKind = nil
            if wasCancelled {
                adjustment = nil
            } else {
                hideAdjustmentSoon()
            }
        }
    }

    /// 横滑更新跳转预览；操作栏已在手势开始时收起。
    private func beginPanScrub(at time: Double) {
        panScrubbing = true
        dragTime = time
        dragging = true
    }

    /// 横滑结束（松手、取消或被打断）：进度条回到跟着播放位置走。
    /// 跳转已经在松手时发出，playback.currentTime 当场就是目标位置，所以不会先弹回旧位置。
    private func endPanScrub() {
        panSeekHaptics.reset()
        guard panScrubbing else { return }
        panScrubbing = false
        dragging = false
    }

    private func seekAdjustment(target: Double, from start: Double, cancelled: Bool = false) -> PlaybackAdjustment {
        let delta = (target - start).rounded()
        return PlaybackAdjustment(
            kind: .seek,
            title: cancelled ? "取消跳转" : (delta >= 0 ? "快进" : "快退"),
            valueText: cancelled ? "松手取消" : "\(delta >= 0 ? "+" : "-") \(timeText(abs(delta)))",
            progress: playback.duration > 0 ? target / playback.duration : 0,
            detail: "\(timeText(target)) / \(timeText(playback.duration))",
            targetTime: target,
            cancelled: cancelled
        )
    }

    /// 横滑用不了时给一句提示，不要什么反应都没有。
    private func showNotice(_ text: String) {
        adjustmentHideTask?.cancel()
        adjustment = PlaybackAdjustment(kind: .notice, title: "提示", valueText: text, progress: 0)
        lastAdjustment = "提示 \(text)"
        hideAdjustmentSoon(delay: 1.6)
    }

    /// 按音量键或在控制中心调节时，同样用小提示显示当前音量。
    private func showSystemVolumeChange() {
        guard panKind == nil else { return }
        let value = systemVolume.level
        if value > 0 && playback.muted { playback.setMuted(false) }
        adjustmentHideTask?.cancel()
        adjustment = PlaybackAdjustment(kind: .volume, title: "音量", valueText: "\(Int((value * 100).rounded()))%", progress: value)
        lastAdjustment = "音量 \(Int((value * 100).rounded()))%"
        hideAdjustmentSoon(revealing: false)
    }

    private func hideAdjustmentSoon(revealing: Bool = false, delay: Double = 0.9) {
        adjustmentHideTask?.cancel()
        adjustmentHideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            adjustment = nil
            if revealing { revealControls() }
        }
    }
    private func openCastPicker() {
        guard showsCastButton else { return }
        hideTask?.cancel()
        popover = nil
        showPortraitMore = false
        quickMenu = nil
        withAnimation(Motion.snappy) {
            showCastPicker = true
        }
    }

    private func bindCastCallbacks() {
        castManager.onStartedCasting = {
            playback.pauseForCasting()
            withAnimation(Motion.snappy) { showCastPicker = false }
        }
        castManager.onPositionSync = { time, duration in
            playback.syncCastingPosition(time, duration: duration)
        }
        castManager.onStoppedCasting = { resumeLocal, finalTime in
            if resumeLocal {
                playback.resumeFromCasting(at: finalTime)
            }
        }
    }

    /// 关闭播放页：
    /// - 横屏：和系统播放器一样，画面立刻切黑，在黑屏里转回竖屏，转好以后页面从黑里淡出来（见 `PlayerWindowController.willClose`）；
    /// - 竖屏：控制栏和整个播放页一起淡出、轻轻缩小，露出下面的页面，淡出结束后关掉。
    private func closePlayer() {
        guard !closing else { return }
        closing = true
        hideTask?.cancel()
        playback.setBoost(false)
        popover = nil
        popoverCloseTask?.cancel()
        showList = false
        quickMenu = nil
        showPortraitMore = false
        showCastPicker = false
        castManager.stopCasting(resumeLocal: false)
        castManager.discovery.stopScan()
        if PlayerWindowController.shared.willClose() {
            playback.pauseForClose()
            Task { @MainActor in
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { onClose() }
            }
            return
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
            controlsVisible = false
            closeFade = true
        }
        // 停流、截「继续观看」封面放在淡出开始之后
        playback.pauseForClose()
        Task { @MainActor in
            if !reduceMotion { try? await Task.sleep(nanoseconds: 310_000_000) }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { onClose() }
        }
    }

    /// 播放内核的诊断信息，后面附上播放器窗口的转屏过程和主线程卡顿记录
    private var diagnosticsText: String {
        [playback.diagnostics, PlayerWindowController.shared.diagnostics].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// 横竖屏按钮：让播放器窗口真的转过去（系统的控制中心、录屏方向也跟着变）
    private func toggleOrientation(landscape: Bool) {
        PlayerWindowController.shared.setLandscape(!landscape)
        revealControls()
    }
}

// MARK: - 液态玻璃按钮

/// 播放页的玻璃圆钮：iOS 26 用系统的液态玻璃按钮样式（按下会有弹性和高光），低版本降级成毛玻璃圆钮
private struct GlassIconButton: View {
    let systemImage: String
    let label: String
    var diameter: CGFloat = 42
    let action: () -> Void

    var body: some View {
        if #available(iOS 26.0, *) {
            Button(action: action) {
                HPIcon(assetName: systemImage, size: diameter * 0.36)
                    .font(.scaled(diameter * 0.36, weight: .semibold))
                    .frame(width: diameter - 14, height: diameter - 14)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel(label)
        } else {
            Button(action: action) {
                HPIcon(assetName: systemImage, size: diameter * 0.36)
                    .font(.scaled(diameter * 0.36, weight: .semibold))
                    .frame(width: diameter, height: diameter)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(Theme.Opacity.faint), lineWidth: 0.5) }
                    .frame(width: max(diameter, 44), height: max(diameter, 44))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
        }
    }
}

/// 几个相邻的玻璃按钮放进同一个容器：iOS 26 上它们会像一组液态玻璃一样互相融合
private struct GlassButtonGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) { content() }
            }
        } else {
            HStack(spacing: 10) { content() }
        }
    }
}

/// 面板底：不透明，亮的 HDR 画面上也看得清。深色用播放器的深灰，浅色（竖屏跟随系统）用白色并带一点向上的阴影。
private struct PlayerPanelBackground: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let light = scheme == .light
        content.background {
            shape
                .fill(light ? Theme.surface : Theme.playerSurface)
                .shadow(color: .black.opacity(light && cornerRadius > 0 ? 0.16 : 0), radius: 20, y: -6)
        }
    }
}

/// 竖屏菜单的底：毛玻璃，透出下面的内容。iOS 26 用系统液态玻璃（Regular 款，适合放文字），
/// 低版本用很薄的磨砂材质，只压一层很淡的卡片色保证文字看得清；定时关闭和五个快捷菜单共用
private struct PortraitMenuSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous)
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .shadow(color: .black.opacity(scheme == .light ? 0.10 : 0.35), radius: 18, y: 8)
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(Theme.surface.opacity(scheme == .light ? 0.28 : 0.2))
                    }
                }
                .overlay { shape.strokeBorder(Color.white.opacity(scheme == .light ? 0.55 : 0.14), lineWidth: 0.5) }
                .shadow(color: .black.opacity(scheme == .light ? 0.12 : 0.45), radius: 18, y: 8)
        }
    }
}

private extension View {
    func playerPanelBackground(cornerRadius: CGFloat) -> some View {
        modifier(PlayerPanelBackground(cornerRadius: cornerRadius))
    }

    func portraitMenuSurface() -> some View {
        modifier(PortraitMenuSurface())
    }

    /// 竖屏信息页里的卡片：跟随主题的底色，浅色下有一圈很淡的暖色阴影
    func infoCardBackground(radius: CGFloat = Theme.Radius.card) -> some View {
        self.background(Theme.surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .shadow(color: Theme.shadow, radius: 2, y: 1)
    }

    @ViewBuilder
    func glassProminentButton() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - 屏幕亮度

/// 播放页所在屏幕：iOS 26 起不再推荐 UIScreen.main，优先用前台窗口场景的屏幕
@MainActor
private enum ScreenBrightness {
    static var screen: UIScreen {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }) { return active.screen }
        if let scene = scenes.first { return scene.screen }
        return UIScreen.main
    }
}

// MARK: - 提示视图

/// 亮度、音量：顶部一条玻璃胶囊，左边图标、中间细进度条、右边百分比
// 亮度 / 音量、快进、一句话提示的 HUD 组件统一在 HUD.swift（PlayerLevelHUD / PlayerSeekHUD / PlayerNoticeHUD）

// MARK: - 进度条

/// 圆头粗轨道：白色是已播放，浅白是已经缓存好的，最淡的是还没下载的；按住时轨道变粗、圆点放大，方便拖动。
private struct PlayerScrubber: UIViewRepresentable {
    var value: Double
    var buffered: Double
    var upperBound: Double
    var enabled: Bool
    var onScrub: (Double, Double?) -> Void
    var onEditingChanged: (Bool, Double?) -> Void
    var onCommit: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ScrubberSlider {
        let slider = ScrubberSlider()
        slider.minimumValue = 0
        slider.maximumValue = Float(max(upperBound, 1))
        slider.value = Float(value)
        slider.isContinuous = true
        slider.setThumbImage(Self.thumbImage(diameter: 12), for: .normal)
        slider.setThumbImage(Self.thumbImage(diameter: 20), for: .highlighted)
        slider.accessibilityLabel = "播放进度"
        slider.accessibilityIdentifier = "playback.scrubber"
        slider.addTarget(context.coordinator, action: #selector(Coordinator.touchDown(_:)), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.touchUp(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return slider
    }

    func updateUIView(_ slider: ScrubberSlider, context: Context) {
        context.coordinator.parent = self
        let maximum = Float(max(upperBound, 1))
        if slider.maximumValue != maximum { slider.maximumValue = maximum }
        if !context.coordinator.touching { slider.value = Float(min(max(value, 0), Double(maximum))) }
        if slider.isEnabled != enabled { slider.isEnabled = enabled }
        slider.bufferedFraction = CGFloat(min(max(buffered / Double(maximum), 0), 1))
    }

    private static func thumbImage(diameter: CGFloat) -> UIImage {
        let canvas: CGFloat = 30
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: canvas, height: canvas))
        return renderer.image { context in
            let rect = CGRect(x: (canvas - diameter) / 2, y: (canvas - diameter) / 2, width: diameter, height: diameter)
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: UIColor.black.withAlphaComponent(0.4).cgColor)
            UIColor.white.setFill()
            UIBezierPath(ovalIn: rect).fill()
        }
    }

    final class Coordinator: NSObject {
        var parent: PlayerScrubber
        var touching = false

        init(_ parent: PlayerScrubber) { self.parent = parent }

        @objc func touchDown(_ slider: UISlider) {
            touching = true
            (slider as? ScrubberSlider)?.setExpanded(true)
            let value = Double(slider.value)
            let posPt = (slider as? ScrubberSlider)?.positionPoints(for: value)
            parent.onScrub(value, posPt)
            parent.onEditingChanged(true, posPt)
        }

        @objc func valueChanged(_ slider: UISlider) {
            let value = Double(slider.value)
            if touching {
                let posPt = (slider as? ScrubberSlider)?.positionPoints(for: value)
                parent.onScrub(value, posPt)
            } else {
                // VoiceOver 上下滑动调节时没有触摸过程，直接跳转
                parent.onCommit(value)
            }
        }

        @objc func touchUp(_ slider: UISlider) {
            guard touching else { return }
            touching = false
            (slider as? ScrubberSlider)?.setExpanded(false)
            let value = Double(slider.value)
            let posPt = (slider as? ScrubberSlider)?.positionPoints(for: value)
            parent.onScrub(value, posPt)
            parent.onEditingChanged(false, posPt)
        }
    }
}

private final class ScrubberSlider: UISlider {
    private static let normalHeight: CGFloat = 5
    private static let expandedHeight: CGFloat = 9
    private var trackHeight = ScrubberSlider.normalHeight
    /// 已缓存到的位置，画在轨道下面的一段浅白色
    private let bufferedView = UIView()
    var bufferedFraction: CGFloat = 0 {
        didSet { if abs(oldValue - bufferedFraction) > 0.001 { setNeedsLayout() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUpBufferedView()
        applyTrackImages()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUpBufferedView()
        applyTrackImages()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        PlayerHaptics.prepareForSeek()
        super.touchesBegan(touches, with: event)
    }

    func positionPoints(for value: Double) -> Double? {
        let trackWidth = Double(trackRect(forBounds: bounds).width)
        let range = Double(maximumValue - minimumValue)
        guard trackWidth > 0, range > 0 else { return nil }
        let fraction = min(max((value - Double(minimumValue)) / range, 0), 1)
        return fraction * trackWidth
    }

    private func setUpBufferedView() {
        bufferedView.isUserInteractionEnabled = false
        bufferedView.backgroundColor = UIColor.white.withAlphaComponent(0.35)
        insertSubview(bufferedView, at: 0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let track = trackRect(forBounds: bounds)
        bufferedView.frame = CGRect(x: track.minX, y: track.minY, width: track.width * bufferedFraction, height: track.height)
        bufferedView.layer.cornerRadius = track.height / 2
        sendSubviewToBack(bufferedView)
    }

    override func trackRect(forBounds bounds: CGRect) -> CGRect {
        let base = super.trackRect(forBounds: bounds)
        return CGRect(x: base.minX, y: bounds.midY - trackHeight / 2, width: base.width, height: trackHeight)
    }

    /// 圆点图片四周留了透明边，系统默认让图片边缘贴着轨道两头，圆点中心就离开了起点，
    /// 0 秒时左边会多出一截白色。这里让圆点中心正好落在轨道的起点和终点之间。
    override func thumbRect(forBounds bounds: CGRect, trackRect rect: CGRect, value: Float) -> CGRect {
        let base = super.thumbRect(forBounds: bounds, trackRect: rect, value: value)
        let range = maximumValue - minimumValue
        let fraction = range > 0 ? CGFloat((value - minimumValue) / range) : 0
        let centerX = rect.minX + rect.width * min(max(fraction, 0), 1)
        return CGRect(x: centerX - base.width / 2, y: base.minY, width: base.width, height: base.height)
    }

    func setExpanded(_ expanded: Bool) {
        let height = expanded ? Self.expandedHeight : Self.normalHeight
        guard height != trackHeight else { return }
        trackHeight = height
        applyTrackImages()
        setNeedsLayout()
        UIView.animate(withDuration: 0.16) { self.layoutIfNeeded() }
    }

    /// 轨道图片和轨道一样高，两头是半圆，拉伸时只拉中间
    private func applyTrackImages() {
        setMinimumTrackImage(Self.capsule(Theme.HUD.playerAccentUIColor, height: trackHeight), for: .normal)
        setMaximumTrackImage(Self.capsule(UIColor.white.withAlphaComponent(0.22), height: trackHeight), for: .normal)
    }

    private static func capsule(_ color: UIColor, height: CGFloat) -> UIImage {
        let radius = height / 2
        let size = CGSize(width: height + 2, height: height)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: radius).fill()
        }
        return image.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: radius, bottom: 0, right: radius), resizingMode: .stretch)
    }
}


/// 竖屏菜单的选项行：按下时一块中性灰底（和系统菜单一样），松手消失
private struct MenuRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.primary.opacity(0.08) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
