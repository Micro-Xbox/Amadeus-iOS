//
//  AmadeusStageSupport.swift
//  Minis - chat page (AIChatView)
//
//  Centralized, hand-tunable configuration, cool-toned dark-slate gradient
//  scrim, and identity-stable dark-scheme modifier for the Amadeus v2
//  immutable lower Live2D stage layout.
//
//  Spec: docs/specs/amadeus-architecture.md §4.4.
//

import SwiftUI
import UIKit

// MARK: - 手调布局与动效参数配置

enum AmadeusStageLayoutConfig {
    /// 上六（Live2D 舞台基准占比）
    static let upperStageRatio: CGFloat = 0.60
    /// 下四（默认文本区基准占比）
    static let lowerTextRatio: CGFloat = 0.40
    /// 在默认 40% 高度基础上向上额外抬升 20pt，使顶部羽化区恰好落在红莉栖下巴 `y ≈ 488pt` 处，
    /// 同时为底部消息列表多留出阅读空间
    static let lowerStageExtraLiftPoints: CGFloat = 20
    /// 键盘弹出时底部文本区的最小可读高度 (pt)，避免空间被过度挤压
    static let minCollapsedStageHeight: CGFloat = 180
    /// 文本容器顶部羽化：列表自身 mask 从透明到不透明的归一化终点上限
    static let stageListTopFeatherLocation: CGFloat = 0.08
    /// 文本容器顶部羽化最大物理高度 (pt)：配合抬升 20pt 后的顶边（`y ≈ 484 → 508pt`）正中穿过下巴
    static let stageListTopFeatherMaxPoints: CGFloat = 24
    /// 列表顶部为羽化带预留的净内容间距 (pt)，防止滚到最顶时首条消息被羽化虚掉
    static let stageListTopFeatherClearance: CGFloat = 20

    // MARK: 冷调深灰渐变 scrim（压暗红莉栖白大褂）

    /// scrim 颜色 R 分量 —— 冷调蓝灰深石板色 RGB(18, 23, 33)
    static let scrimRed: Double = 18.0 / 255.0
    /// scrim 颜色 G 分量
    static let scrimGreen: Double = 23.0 / 255.0
    /// scrim 颜色 B 分量（蓝分量最高 → 偏冷，中和 #EEF1F6 白大褂的高亮）
    static let scrimBlue: Double = 33.0 / 255.0
    /// scrim 基色（sRGB）
    static var scrimColor: Color { Color(red: scrimRed, green: scrimGreen, blue: scrimBlue) }

    /// 一个渐变节点：`y` 为全屏归一化纵坐标（0 = 屏幕顶，1 = 屏幕最底像素），
    /// `opacity` 为 scrim 在该处的不透明度（Send 之后的最终值）。
    struct ScrimStop {
        let y: CGFloat
        let opacity: Double
    }

    /// 键盘收起态冷灰 scrim 的分界纵坐标（对应抬升 20pt 后列表羽化终点 `~508pt / 874pt ≈ 0.58`）
    static let restingScrimSplitRatio: CGFloat = 0.58

    /// scrim 渐变节点（全屏归一化坐标，可逐点手调）：
    /// - `0.00 … 0.48`：完全透明 —— 脸、头发、五官零遮挡；
    /// - `0.48 → 0.61`：平滑羽化过渡，在 `0.58`（列表顶部羽化终点）处已达 `0.56`，
    ///   确保文本容器首行即压在已压暗的背景上；
    /// - `0.745`：中下部 `0.76`；`0.875`：接近底部 `0.88`；
    /// - `1.00`：连续填充至屏幕最底像素（Liquid Glass 输入胶囊后方同样压暗）。
    static let scrimStops: [ScrimStop] = [
        ScrimStop(y: 0.000, opacity: 0.00),
        ScrimStop(y: 0.480, opacity: 0.00),
        ScrimStop(y: 0.510, opacity: 0.14),
        ScrimStop(y: 0.545, opacity: 0.36),
        ScrimStop(y: 0.580, opacity: 0.56),
        ScrimStop(y: 0.610, opacity: 0.66),
        ScrimStop(y: 0.745, opacity: 0.76),
        ScrimStop(y: 0.875, opacity: 0.88),
        ScrimStop(y: 1.000, opacity: 0.90),
    ]

    /// 首轮点击 Send 后 scrim 浮现的 easeOut 时长 (s)；发送前空白启动页 scrim 为 0%
    static let firstSendMaskEaseOutDuration: Double = 0.38
    /// 键盘弹出/收起时底部列表与 scrim 平滑上延/回落的 easeOut 时长 (s)
    static let scrimKeyboardTransitionDuration: Double = 0.25
    /// scrim 羽化起点相对列表顶边（分界线 `splitRatio`）向上延伸的归一化跨度（默认 0.10 ≈ 87pt，
    /// 与收起态 0.48 → 0.58 羽化段完全一致）
    static let scrimFeatherLeadRatio: CGFloat = 0.10
    /// 键盘弹出将列表顶边推高至屏幕上部（`y ≈ 0.14` 极值）时的冷灰压暗不透明度上限
    static let scrimExpandedSplitOpacity: Double = 0.82
    /// 键盘推高时分界线下方肩部（`splitRatio + 0.03`）的不透明度上限
    static let scrimExpandedShoulderOpacity: Double = 0.88

    /// 按当前底部列表顶边所在的全屏归一化纵坐标 `splitRatio`（键盘收起态为 `restingScrimSplitRatio = 0.58`，
    /// 键盘弹出时随列表顶边上移至如 `~0.35`）生成单调递增的 scrim 渐变节点：
    /// - `splitRatio == 0.58` 时与静态 `scrimStops` 逐点完全一致；
    /// - 键盘弹出 `splitRatio < 0.58` 时，羽化段整体上移至 `splitRatio - scrimFeatherLeadRatio → splitRatio`，
    ///   并随上移幅度平滑加深上部不透明度，保证文字抬升至高亮角色面部/发丝区域时仍清晰可读，
    ///   同时连续衔接至屏幕最底 `y = 1.0`。
    static func scrimStops(forSplitRatio splitRatio: CGFloat) -> [ScrimStop] {
        let clampedSplit = min(max(splitRatio, 0), 1)
        if abs(clampedSplit - restingScrimSplitRatio) < 0.0005 {
            return scrimStops
        }
        let expandSpan = max(0.01, restingScrimSplitRatio - 0.14)
        let expansionProgress = Double(min(1, max(0, (restingScrimSplitRatio - clampedSplit) / expandSpan)))

        let splitOpacity = 0.56 + (scrimExpandedSplitOpacity - 0.56) * expansionProgress
        let shoulderOpacity = 0.66 + (scrimExpandedShoulderOpacity - 0.66) * expansionProgress
        let midLower1Opacity = max(shoulderOpacity, 0.76 + (0.88 - 0.76) * expansionProgress)
        let midLower2Opacity = max(midLower1Opacity, 0.88 + (0.90 - 0.88) * expansionProgress)
        let bottomOpacity = max(midLower2Opacity, 0.90 + (0.92 - 0.90) * expansionProgress)
        let featherMid1Opacity = splitOpacity * 0.25
        let featherMid2Opacity = splitOpacity * 0.64

        let lead = scrimFeatherLeadRatio
        let featherStart = max(0, clampedSplit - lead)
        let featherMid1 = max(featherStart, clampedSplit - lead * 0.70)
        let featherMid2 = max(featherMid1, clampedSplit - lead * 0.35)
        let shoulder = min(1, max(clampedSplit, clampedSplit + 0.030))
        let tailSpan = max(0, 1.0 - shoulder)
        let midLower1 = min(1, shoulder + tailSpan * (0.135 / 0.39))
        let midLower2 = min(1, shoulder + tailSpan * (0.265 / 0.39))

        var stops: [ScrimStop] = [
            ScrimStop(y: 0.000, opacity: 0.00),
            ScrimStop(y: featherStart, opacity: 0.00),
            ScrimStop(y: featherMid1, opacity: featherMid1Opacity),
            ScrimStop(y: featherMid2, opacity: featherMid2Opacity),
            ScrimStop(y: clampedSplit, opacity: splitOpacity),
            ScrimStop(y: shoulder, opacity: shoulderOpacity),
            ScrimStop(y: midLower1, opacity: midLower1Opacity),
            ScrimStop(y: midLower2, opacity: midLower2Opacity),
            ScrimStop(y: 1.000, opacity: bottomOpacity),
        ]
        // 保证极端矮屏（如横屏/分屏+键盘）下节点单调不减
        for i in 1..<stops.count where stops[i].y < stops[i - 1].y {
            stops[i] = ScrimStop(y: stops[i - 1].y, opacity: stops[i].opacity)
        }
        return stops
    }

    /// 读取当前活跃 key `UIWindow` 的纯硬件安全区与窗口尺寸：
    /// `window.safeAreaInsets.bottom` 仅包含物理设备底部安全区（Face ID 机型 34pt、SE/iPad 0pt），
    /// 绝不混入软件键盘高度，供键盘收起态底部文字穿透判定与 scrim 归一化坐标换算使用。
    @MainActor
    static func activeKeyWindowMetrics() -> (bounds: CGRect, hardwareBottomSafeArea: CGFloat) {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        let window = windows.first(where: \.isKeyWindow) ?? windows.first
        guard let window else {
            return (UIScreen.main.bounds, 0)
        }
        return (window.bounds, window.safeAreaInsets.bottom)
    }

    // MARK: ChatGPT 风格窄长 Liquid Glass 输入胶囊

    /// 胶囊圆角半径 (pt)：单行时高度 ≈ 44 → 等效全圆角胶囊；多行/附件时保持 24pt 连续圆角
    static let capsuleCornerRadius: CGFloat = 24
    /// 胶囊外侧左右留白 (pt)：越大胶囊越窄（原 12pt）；同时供上方 `floatingToolPreview` 1:1 等宽对齐
    static let capsuleOuterHorizontalPadding: CGFloat = 24
    /// 胶囊外侧顶部留白 (pt)
    static let capsuleOuterTopPadding: CGFloat = 4
    /// 胶囊外侧底部留白 (pt)：越小胶囊越贴近底部安全区（原 8pt）
    static let capsuleOuterBottomPadding: CGFloat = 2
    /// iOS 26+ Live2D 舞台下 Liquid Glass 胶囊的冷调深灰 tint 不透明度（`.regular.tint(...)`，
    /// 仍是原生 Glass API）：保证发送前 scrim 为 0% 时，占位符与裸 SF Symbol 浮在白大褂上也清晰
    static let capsuleGlassTintOpacity: Double = 0.40
    /// 仅 iOS 18 兜底：Live2D 背景下胶囊暗色烟熏叠加透明度（iOS 26+ 一律原生 Liquid Glass）
    static let capsuleSmokedTintOpacity: Double = 0.36
    /// 仅 iOS 18 兜底：Live2D 背景下胶囊微光描边透明度
    static let capsuleBorderOpacity: Double = 0.16
}

// MARK: - Cool Dark-Slate Gradient Scrim

/// Full-screen cool-toned dark-slate gradient that suppresses Kurisu's white
/// lab coat behind the immutable lower transcript (`40% + 20pt`).
///
/// - Pre-send empty launch (`revealed == false`): 0% — the Live2D stage is
///   100% unobstructed.
/// - After the first Send: the caller flips `revealed` inside
///   `withAnimation(.easeOut)`, so the whole gradient fades in with one
///   compositor-side opacity animation (no per-frame gradient rebuild).
/// - Geometry: transparent above `0.48`, feathered across `0.48 … 0.61`, then
///   continuously filled down to `y = 1.0` (the very bottom pixel of the
///   screen, behind the Liquid Glass input capsule too). All stops live in
///   `AmadeusStageLayoutConfig.scrimStops`.
///
/// Must be mounted with `.ignoresSafeArea(.all)` so the gradient's unit space
/// is the full screen. Conforms to `Animatable` on `splitRatio` so keyboard
/// show/hide smoothly lifts and lowers the upper feather alongside the lower
/// message list while keeping the first-Send `revealed` opacity fade
/// independent.
struct AmadeusBackdropScrimView: View, Animatable {
    let revealed: Bool
    var splitRatio: CGFloat = AmadeusStageLayoutConfig.restingScrimSplitRatio

    var animatableData: CGFloat {
        get { splitRatio }
        set { splitRatio = newValue }
    }

    var body: some View {
        let stops = AmadeusStageLayoutConfig.scrimStops(forSplitRatio: splitRatio)
        LinearGradient(
            stops: stops.map { stop in
                .init(
                    color: AmadeusStageLayoutConfig.scrimColor.opacity(stop.opacity),
                    location: stop.y
                )
            },
            startPoint: .top,
            endPoint: .bottom
        )
        .opacity(revealed ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Identity-Stable Foreground Dark Theme

/// Forces the dark colour scheme on the chat foreground while the Live2D
/// stage is active.
///
/// MUST NOT branch on `active` with `if/else` around `content`: that wraps the
/// whole page (including `ChatNavMenuBarItemInstaller`) in a
/// `_ConditionalContent`, and flipping `active` would rebuild the subtree with
/// a NEW identity — a second installer coordinator then prepended a second
/// "..." bar item next to the first (duplicate `[ ... ... ]` capsule). The
/// modifier therefore always applies `.environment(\.colorScheme, …)` and only
/// the VALUE changes: dark while active, the inherited scheme otherwise.
struct AmadeusForegroundColorSchemeModifier: ViewModifier {
    let active: Bool

    @Environment(\.colorScheme) private var parentColorScheme

    func body(content: Content) -> some View {
        content.environment(\.colorScheme, active ? .dark : parentColorScheme)
    }
}
