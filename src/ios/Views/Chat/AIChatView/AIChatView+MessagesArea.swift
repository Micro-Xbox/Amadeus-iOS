//
//  AIChatView+MessagesArea.swift
//  Minis - chat page (AIChatView)
//
//  AIChatView, message area: the message list container with its top inset,
//  scroll-to-top / bottom buttons, the floating tool preview, and the content
//  width cap for regular size classes.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import AVFoundation
import AVKit
import Combine
import GameController
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

extension AIChatView {
    // MARK: - Messages

    /// [T-scheduled-banner] On iOS 26 the content runs behind the navigation
    /// bar and the top banners, so the list adds their height to its top
    /// inset; earlier iOS lays the list out below both.
    static func listTopInset(forTopBanners height: CGFloat) -> CGFloat {
        if #available(iOS 26, *) { return height }
        return 0
    }

    // MARK: - [Amadeus §4.4] Immutable Lower Stage (40% + 20pt chin-aligned feather + keyboard avoidance)

    /// Fixed height for the immutable Amadeus lower transcript container:
    /// `40% + lowerStageExtraLiftPoints` (20pt, placing the top feather band across
    /// Kurisu's chin while yielding extra reading room), floored at
    /// `minCollapsedStageHeight` / composer clearance and capped at `amadeusStageHeight`.
    var amadeusImmutableStageHeight: CGFloat? {
        guard amadeusStageHeight > 0 else { return nil }
        let minReadableHeight = max(
            AmadeusStageLayoutConfig.minCollapsedStageHeight,
            inputBarHeight + floatingBarHeight + 56
        )
        let desiredHeight = amadeusStageHeight * AmadeusStageLayoutConfig.lowerTextRatio
            + AmadeusStageLayoutConfig.lowerStageExtraLiftPoints
        return min(amadeusStageHeight, max(desiredHeight, minReadableHeight))
    }

    /// True when a docked software keyboard is visibly raising the foreground stage
    /// above the hardware bottom safe area (`UIWindow.safeAreaInsets.bottom`).
    var isAmadeusKeyboardCoveringBottom: Bool {
        guard amadeusStageMaxY > 0 else { return false }
        let metrics = AmadeusStageLayoutConfig.activeKeyWindowMetrics()
        guard metrics.bounds.height > 0 else { return false }
        let bottomGap = metrics.bounds.maxY - amadeusStageMaxY
        return bottomGap > metrics.hardwareBottomSafeArea + 4
    }

    /// Hardware bottom safe-area penetration (e.g. `34pt` Home Indicator band on Face ID
    /// iPhones) applied ONLY to the Amadeus message list when the keyboard is hidden;
    /// drops immediately to `0pt` when the keyboard is covering the bottom edge.
    var amadeusCollapsedBottomPenetration: CGFloat {
        guard isLive2DBackgroundActive, !isAmadeusKeyboardCoveringBottom else { return 0 }
        return AmadeusStageLayoutConfig.activeKeyWindowMetrics().hardwareBottomSafeArea
    }

    /// Full-screen normalized Y coordinate (`0…1`) where `AmadeusBackdropScrimView`
    /// places its upper split edge:
    /// - Keyboard closed: pinned at `restingScrimSplitRatio` (`0.58`, matching the
    ///   +20pt chin-aligned list feather end `~508pt / 874pt`, identical to static `scrimStops`).
    /// - Keyboard open: rises smoothly with `.easeOut` to track the live top edge
    ///   (`(amadeusStageMaxY - stageHeight) / windowHeight`).
    var amadeusScrimSplitRatio: CGFloat {
        guard isLive2DBackgroundActive,
              isAmadeusKeyboardCoveringBottom,
              let stageHeight = amadeusImmutableStageHeight,
              amadeusStageMaxY > 0 else {
            return AmadeusStageLayoutConfig.restingScrimSplitRatio
        }
        let windowHeight = AmadeusStageLayoutConfig.activeKeyWindowMetrics().bounds.height
        guard windowHeight > 0 else { return AmadeusStageLayoutConfig.restingScrimSplitRatio }
        let listTopGlobalY = max(0, amadeusStageMaxY - stageHeight)
        return min(AmadeusStageLayoutConfig.restingScrimSplitRatio, listTopGlobalY / windowHeight)
    }

    /// Normalized top-feather location for the list mask: capped at
    /// `stageListTopFeatherMaxPoints` (`24pt`) so the feather sits cleanly across
    /// Kurisu's chin without washing out visible messages below it.
    private var amadeusListTopFeatherLocation: CGFloat {
        guard let stageHeight = amadeusImmutableStageHeight, stageHeight > 0 else {
            return AmadeusStageLayoutConfig.stageListTopFeatherLocation
        }
        let totalMaskedHeight = stageHeight + amadeusCollapsedBottomPenetration
        guard totalMaskedHeight > 0 else { return AmadeusStageLayoutConfig.stageListTopFeatherLocation }
        return min(
            AmadeusStageLayoutConfig.stageListTopFeatherLocation,
            AmadeusStageLayoutConfig.stageListTopFeatherMaxPoints / totalMaskedHeight
        )
    }

    /// Immutable lower transcript container of the Live2D stage (`40% + 20pt`
    /// with top feather + smooth keyboard avoidance; no `.sheet` or drag handle).
    ///
    /// Hosted inside an independent `.overlay(alignment: .bottom)` on the elastic
    /// foreground `Color.clear` anchor: its height is strictly pinned to
    /// `amadeusImmutableStageHeight`, while the inner `CollectionViewMessageListV3`
    /// + `.mask` penetrates downward by `amadeusCollapsedBottomPenetration`
    /// (`34pt` closed, `0pt` keyboard open).
    @ViewBuilder
    var amadeusStageMessagesContainer: some View {
        if isLive2DBackgroundActive {
            messagesArea
                .frame(maxWidth: .infinity)
                .frame(height: amadeusImmutableStageHeight)
                .animation(
                    .easeOut(duration: AmadeusStageLayoutConfig.scrimKeyboardTransitionDuration),
                    value: isAmadeusKeyboardCoveringBottom
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        } else {
            messagesArea
        }
    }

    /// The single-instance message list with its floating scroll / download buttons.
    var messagesArea: some View {
        let onAmadeusStage = isLive2DBackgroundActive
        return ZStack {
            CollectionViewMessageListV3(
                vm: vm,
                inputFocused: inputFocused,
                onRetryMessage: { vm.retryFromMessage($0); vm.forceScrollToBottom.send() },
                onRetryLast: { vm.retry(); vm.forceScrollToBottom.send() },
                // [T-ios-assistant-header-open-soul] Routed through the same
                // handler every `minis://` link in the transcript uses, so the
                // identity row and an agent-authored
                // `[Soul](minis://settings/soul)` link land identically —
                // no second navigation path to keep in sync.
                onOpenSoulSettings: {
                    guard let url = URL(string: "minis://settings/soul") else { return }
                    _ = handleMinisURLTap(url)
                },
                onEdit: { [self] msgId in
                    vm.editMessage(msgId)
                    inputFocused = true
                },
                onDeleteFrom: { vm.deleteFromMessage($0) },
                onWithdraw: { vm.withdrawQueuedMessage($0) },
                onResume: { vm.resume(); vm.forceScrollToBottom.send() },
                onStop: { vm.stopCurrentCommand() },
                onBrowserTakeover: { vm.browserTakeoverActive = true },
                onTakeoverDone: { vm.resumeFromBrowserTakeover() },
                onCompact: { msgId in compactConfirmMessageId = msgId },
                onRevertCompact: { Task { await vm.revertCompact() } },
                onForceSync: { [self] in
                    guard let sid = vm.sessionId else { return }
                    Task {
                        let count = await ChatStore.shared.forceSyncSession(sid)
                        if #available(iOS 17.0, *), count > 0 {
                            SyncCore.shared.scheduleSend(delay: 1)
                        }
                    }
                },
                onShareMessages: { messageId in openSharePicker(selecting: messageId) },
                maxContentWidth: maxContentWidth ?? 0,
                floatingBarHeight: floatingBarHeight,
                inputBarHeight: inputBarHeight,
                extraTopInset: Self.listTopInset(forTopBanners: topBannersHeight),
                composerLiveHeight: composerLiveHeight,
                forceDarkAppearance: onAmadeusStage,
                suppressExtraTopInset: onAmadeusStage,
                amadeusPullBarTopClearance: onAmadeusStage ? AmadeusStageLayoutConfig.stageListTopFeatherClearance : 0,
                // Lower stage is strictly immutable; no pull-to-expand gestures.
                onPullDownAtTop: nil,
                onPullUpAtBottom: nil,
                ownsViewModelState: true
            )
            .mask {
                if onAmadeusStage {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: amadeusListTopFeatherLocation),
                            .init(color: .black, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    Color.black
                        .ignoresSafeArea(.container, edges: .bottom)
                }
            }
            .padding(.bottom, onAmadeusStage ? -amadeusCollapsedBottomPenetration : 0)
            .ignoresSafeArea(.container, edges: onAmadeusStage ? [] : .bottom)
            // Empty/loading overlay for tap-to-dismiss-keyboard.
            // Placed BEFORE the directory timeline in the ZStack so the
            // timeline can sit on top and receive its own taps (folder-card
            // arrow buttons). Taps that miss the timeline content fall
            // through to this background overlay.
            if vm.messages.isEmpty || vm.isLoadingSession {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { inputFocused = false }
            }
            // Empty-chat onboarding tip: a single card explaining the
            // per-session vs cross-session /var/minis/ layout. Only shown
            // on a true draft (vm.sessionId == nil) — opening an existing
            // session would otherwise flash the card during the brief
            // window before its messages load. Returning users with any
            // prior chat skip the tip even on a fresh draft (so it's a
            // genuine first-launch hint).
            if vm.sessionId == nil
                && vm.messages.isEmpty
                && !vm.isLoadingSession
                && (totalSessionCount ?? Int.max) == 0
                && !(onAmadeusStage && !isAmadeusLowerMaskRevealed) {
                EmptyChatDirectoryTimeline(onBrowse: { showFileBrowser = true })
                    .padding(.horizontal, 24)
            }
        }
        .overlay(alignment: .bottom) {
            // Open the overlay only when at least one button will actually
            // render — i.e. the gate is the OR of the two buttons' own
            // conditions. Otherwise an in-between state (e.g. far from top but
            // within one screen of the bottom, at rest) would mount an empty
            // VStack.
            if !vm.messages.isEmpty && !vm.isNearBottom {
                VStack(spacing: 10) {
                    // Up-button: walk back one user turn at a time. Visible when
                    // off the bottom AND there's still an earlier turn to jump to
                    // (isAtFirstTurn == false). Once the user has walked all the
                    // way up to the first turn, it hides — nothing further up.
                    if !vm.isAtFirstTurn {
                        Button {
                            vm.forceScrollToTop.send()
                        } label: {
                            // arrow.up.to.line: "jump to a top anchor" reads truer
                            // for the turn-walk / scroll-to-top action than a plain
                            // chevron, and distinguishes it from the down button's
                            // chevron.down. Available since iOS 16 (both our legacy
                            // and iOS 26 floors).
                            scrollFloatingButtonLabel("arrow.up.to.line")
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                    // Scroll to bottom — ORIGINAL behavior: shown whenever not
                    // near the bottom (within the 20pt nearBottom threshold), so
                    // it appears as soon as you leave the bottom.
                    Button {
                        vm.forceScrollToBottom.send()
                    } label: {
                        scrollFloatingButtonLabel("chevron.down")
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                .padding(.trailing, 4)
                .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
                .padding(.horizontal, 12)
                .padding(.bottom, inputBarHeight + (hasFloatingPreview ? 80 : 12))
                .animation(.easeInOut(duration: 0.2), value: vm.isNearBottom)
                .animation(.easeInOut(duration: 0.2), value: vm.isAtFirstTurn)
                .animation(.easeInOut(duration: 0.2), value: hasFloatingPreview)
                // The capsule must not cover these floating scroll-jump buttons.
                .capsuleProtectedFrame("scrollButtons")
            }
        }
        // [T-browser-download-ux-v2] Floating download button — same visual
        // family as the scroll buttons, stacked ABOVE their slot (the scroll
        // group can show up to two 36pt buttons + spacing, so offset by 92pt)
        // so the two never overlap regardless of scroll state. Hidden while
        // the session has no download records.
        .overlay(alignment: .bottom) {
            BrowserDownloadFloatingButton(sessionId: vm.sessionId ?? "") {
                showDownloadsPanel = true
            }
            .padding(.trailing, 4)
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
            .padding(.bottom, inputBarHeight + (hasFloatingPreview ? 80 : 12) + 92)
            .animation(.easeInOut(duration: 0.2), value: hasFloatingPreview)
            .capsuleProtectedFrame("downloadButton")
        }
    }

    /// Shared label style for the floating scroll buttons (up / down).
    /// Surface lives in `FloatingCircleButtonSurface` (glass on iOS 26+).
    private func scrollFloatingButtonLabel(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(FloatingCircleButtonSurface.glyphStyle)
            .frame(width: 36, height: 36)
            .modifier(FloatingCircleButtonSurface())
    }

    // MARK: - Floating Tool Preview

    @ViewBuilder
    var floatingToolPreview: some View {
        let allToolBlocks = vm.messages
            .filter { $0.role == .assistant && !$0.isCompactedHistory }
            .flatMap { $0.blocks.filter(isVisibleInFloatingToolBar) }
        if !allToolBlocks.isEmpty {
            // [T-ios-crash-objectdestroy-composer-uaf] Capture `vm` itself, not
            // `self`: these closures are stored in FloatingToolBar, and a
            // captured AIChatView copy crashed in `destroy for FloatingToolBar`
            // (build 25, iOS 16.6).
            let vm = self.vm
            FloatingToolBar(toolBlocks: allToolBlocks, toolSnapshots: vm.toolSnapshots, browserPool: vm.browserTabPool, onBrowserTakeover: { [vm] in
                vm.browserTakeoverActive = true
            }, onTakeoverDone: { [vm] in
                vm.resumeFromBrowserTakeover()
            })
                .frame(maxWidth: maxContentWidth)
                // Match `inputBar` outer horizontal padding (24pt) so the tool
                // bar capsule aligns 1:1 with the glass input bar below it.
                .padding(.horizontal, AmadeusStageLayoutConfig.capsuleOuterHorizontalPadding)
                // [T-ios-geometry-observer-crash] onGeometryChange replaces the
                // GeometryReader+onAppear+onChange scaffold: writing state from
                // onChange(of: geo.*) inside the geometry-observer path re-drives
                // layout and trips a precondition on the iOS 18 async renderer
                // (ViewGraphGeometryObservers.needsUpdate SIGTRAP). The action
                // also fires with the initial value, covering the old onAppear.
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newH in
                    floatingBarHeight = newH
                }
                .onDisappear {
                    if !hasAnyToolBlocks {
                        floatingBarHeight = 0
                    }
                }
        }
    }

    /// Whether the floating tool preview is visible.
    private var hasAnyToolBlocks: Bool {
        vm.messages.contains(where: {
            $0.role == .assistant && !$0.isCompactedHistory && $0.blocks.contains(where: isVisibleInFloatingToolBar)
        })
    }

    private func isVisibleInFloatingToolBar(_ block: AssistantBlock) -> Bool {
        guard block.toolStatus != nil else { return false }
        if case .amadeusPerformTool = block.kind { return false }
        return true
    }

    // MARK: - Floating Speech Button

    /// Floating read-replies player control (compact ↔ expanded capsule), shown
    /// only when read-replies is enabled.
    @ViewBuilder
    // The read-replies speech capsule is now a SINGLE app-root instance (mounted
    // in MinisApp beside AudioPiPCapsule) so it persists across chat → home. No
    // per-session copy is rendered here anymore.
    var floatingSpeechButton: some View { EmptyView() }

    /// Height the floating scroll-jump button stack occupies right now (0 when
    /// hidden), used to lift the speech control so the two never overlap. Mirrors
    /// the visibility conditions of the jump-button overlay above.
    private var scrollJumpButtonsHeight: CGFloat {
        guard !vm.messages.isEmpty else { return 0 }
        // Up and down buttons now share one condition (!isNearBottom): both are
        // present together or both hidden.
        guard !vm.isNearBottom else { return 0 }
        // Sized for the TALLEST case (both buttons: 2×36 + 10 spacing = 82pt). The
        // control already rests +48pt above the buttons' baseline, so lift the
        // excess over that head start, plus a 10pt gap.
        let maxStack: CGFloat = 2 * 36 + 10
        return max(0, maxStack + 10 - 48)
    }

    /// Whether the floating tool preview is visible.
    private var hasFloatingPreview: Bool {
        hasAnyToolBlocks
    }

    /// Max content width — unconstrained in compact (portrait iPhone),
    /// capped in regular (landscape / iPad) for readability.
    var maxContentWidth: CGFloat? {
        hSizeClass == .regular ? 900 : nil
    }
}
