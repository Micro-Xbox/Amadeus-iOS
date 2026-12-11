import Combine
import Foundation
import WebKit

/// Minimal web target abstraction so `Live2DController` drives real `WKWebView` in app builds
/// and pure headless doubles in standalone Swift 6 tests.
@MainActor
protocol Live2DWebTarget: AnyObject {
    func loadScene(url: URL)
    func evaluateJavaScriptCommand(_ script: String)
}

extension WKWebView: Live2DWebTarget {
    func loadScene(url: URL) {
        load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func evaluateJavaScriptCommand(_ script: String) {
        evaluateJavaScript(script, completionHandler: nil)
    }
}

/// Bridge between SwiftUI/scheduler state and the Cubism 4 WebScene running inside ``WKWebView``.
///
/// Tracks WebScene readiness, bare-shell vs character-loaded state (`hasCharacter`), available
/// expressions/motions and facial metrics (`chinYRatio`, `collarboneYRatio`), bounded recovery on
/// WebContent process termination, and fences performance cues with `webGeneration` so stale
/// callbacks never mutate a newly attached scene.
@MainActor
final class Live2DController: ObservableObject {
    static let messageHandlerName = "amadeus"
    private static let logger = AppLogger(category: "AmadeusLive2D")
    static let terminationWindowSeconds: TimeInterval = 10.0
    static let maxAutoReloadsPerWindow: Int = 2
    static let webProcessTerminatedLoopError = "Live2D 渲染进程多次异常终止，已停止自动重载"

    static let frameRates = [30, 60, 120]
    private static let frameRateKey = "amadeus.live2d.frameRate"
    @Published private(set) var frameRate: Int = {
        let saved = UserDefaults.standard.integer(forKey: Live2DController.frameRateKey)
        return Live2DController.frameRates.contains(saved) ? saved : 60
    }()

    func setFrameRate(_ value: Int) {
        guard Self.frameRates.contains(value), value != frameRate else { return }
        frameRate = value
        UserDefaults.standard.set(value, forKey: Self.frameRateKey)
        if isReady { dispatchCommand(["type": "setFrameRate", "fps": value]) }
    }

    @Published private(set) var isReady = false
    @Published private(set) var hasCharacter = false
    @Published private(set) var isActive = true
    @Published private(set) var isOverlayPaused = false
    @Published private(set) var lastError: String?
    @Published private(set) var expressions: [String] = []
    @Published private(set) var motionGroups: [String: Int] = [:]
    @Published private(set) var chinYRatio: Double?
    @Published private(set) var collarboneYRatio: Double?
    @Published private(set) var webGeneration: UInt64 = 0
    @Published private(set) var currentExpression: String? = nil
    @Published private(set) var currentMotionGroup: String = "neutral"

    var isAtDefaultEmotionAndMotion: Bool {
        currentExpression == nil && currentMotionGroup == "neutral"
    }

    var onSceneInterrupted: (() -> Void)?
    var onReadyChanged: ((Bool) -> Void)?
    var onMetricsChanged: ((Double, Double) -> Void)?
    /// Invoked right before reloading for a Live2D pack hot-swap so `LocalWebResources` can
    /// acquire the latest `PackLease` and release the superseded lease outside locks.
    var onRefreshLive2DPack: (() -> Void)?

    /// Injectable clock & delay hooks for deterministic standalone unit testing.
    var nowProvider: () -> Date = { Date() }
    var terminationReloadDelay: Duration = .milliseconds(300)

    private weak var webTarget: (any Live2DWebTarget)?
    private var ownedWebTarget: (any Live2DWebTarget)?
    private var teardownOwnedTarget: ((any Live2DWebTarget) -> Void)?
    private weak var activeHost: AnyObject?
    private var loadTimeoutTask: Task<Void, Never>?
    private var terminationReloadTask: Task<Void, Never>?
    private var terminationTimestamps: [Date] = []

    var hasWarmWebTarget: Bool {
        ownedWebTarget != nil
    }

    var currentHost: AnyObject? {
        activeHost
    }

    func attach(webView: WKWebView) {
        attachTarget(webView)
    }

    func detach(webView: WKWebView) {
        detachTarget(webView)
    }

    /// Attach a stage host container to the single warm reusable web target.
    ///
    /// - Cold start (or after `destroySharedWebView()`): creates the target via `ensureTarget`,
    ///   retains it strongly in `ownedWebTarget`, increments `webGeneration`, and loads `index.html`.
    /// - Warm re-entry / session switch: keeps the existing `ownedWebTarget` alive without
    ///   reloading `index.html` or resetting `isReady` / `webGeneration`.
    @discardableResult
    func attachHost(
        _ host: AnyObject,
        ensureTarget: () -> (target: any Live2DWebTarget, teardown: (any Live2DWebTarget) -> Void)
    ) -> any Live2DWebTarget {
        let isHostReattach = (activeHost !== host)
        activeHost = host
        if let existing = ownedWebTarget {
            if self.webTarget !== existing {
                self.webTarget = existing
            }
            if isHostReattach,
               !isReady,
               loadTimeoutTask == nil,
               terminationReloadTask == nil,
               lastError != Self.webProcessTerminatedLoopError {
                Self.logger.warning("[Live2D] warm webView not ready on host re-attach; triggering self-heal reload")
                reload()
            } else {
                Self.logger.info("[Live2D] reused warm webView gen=\(webGeneration) ready=\(isReady) hasCharacter=\(hasCharacter)")
            }
            return existing
        }
        let created = ensureTarget()
        ownedWebTarget = created.target
        teardownOwnedTarget = created.teardown
        attachTarget(created.target)
        return created.target
    }

    /// Detach a stage host container without destroying or reloading the warm shared web target.
    /// A stale host leaving after another host has already claimed ownership is ignored.
    func detachHost(_ host: AnyObject) {
        guard activeHost === host else { return }
        activeHost = nil
        Self.logger.info("[Live2D] detached stage host gen=\(webGeneration) (keeping warm webView)")
    }

    /// Explicitly tear down the warm shared web target (e.g. Amadeus disabled, memory warning
    /// while no chat view is visible, or repeated WebContent crash) so WebGL/WebContent memory
    /// is reclaimed cleanly.
    func destroySharedWebView() {
        destroySharedWebView(error: nil)
    }

    private func destroySharedWebView(error: String?) {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
        terminationReloadTask?.cancel()
        terminationReloadTask = nil
        activeHost = nil
        guard let target = ownedWebTarget else {
            if let error {
                resetSceneMetadata(ready: false, hasCharacter: false, error: error)
            }
            return
        }
        let teardown = teardownOwnedTarget
        ownedWebTarget = nil
        teardownOwnedTarget = nil
        if self.webTarget === target {
            self.webTarget = nil
        }
        teardown?(target)
        resetSceneMetadata(ready: false, hasCharacter: false, error: error)
        onSceneInterrupted?()
        Self.logger.info("[Live2D] destroyed shared warm webView gen=\(webGeneration)")
    }

    func attachTarget(_ target: any Live2DWebTarget) {
        if self.webTarget === target { return }
        terminationReloadTask?.cancel()
        terminationReloadTask = nil
        webGeneration &+= 1
        self.webTarget = target
        resetSceneMetadata(ready: false, hasCharacter: false, error: nil)
        armLoadTimeout(expectedGeneration: webGeneration)
        target.loadScene(url: LocalWebResources.pageURL)
        Self.logger.info("[Live2D] attached webView gen=\(webGeneration)")
    }

    func detachTarget(_ target: any Live2DWebTarget) {
        guard self.webTarget === target else { return }
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
        terminationReloadTask?.cancel()
        terminationReloadTask = nil
        self.webTarget = nil
        resetSceneMetadata(ready: false, hasCharacter: false, error: lastError)
        onSceneInterrupted?()
        Self.logger.info("[Live2D] detached webView gen=\(webGeneration)")
    }

    func reload() {
        guard let webTarget else { return }
        terminationReloadTask?.cancel()
        terminationReloadTask = nil
        webGeneration &+= 1
        resetSceneMetadata(ready: false, hasCharacter: false, error: nil)
        armLoadTimeout(expectedGeneration: webGeneration)
        webTarget.loadScene(url: LocalWebResources.pageURL)
        Self.logger.info("[Live2D] reloading scene gen=\(webGeneration)")
    }

    /// Refresh the underlying `LocalWebResources` pack lease and reload the active WebScene
    /// when a Live2D character pack is imported, replaced, or removed at runtime.
    func reloadForPackChange() {
        onRefreshLive2DPack?()
        terminationTimestamps.removeAll()
        if webTarget != nil {
            reload()
        } else if lastError == Self.webProcessTerminatedLoopError {
            lastError = nil
        }
    }

    func setActive(_ active: Bool) {
        isActive = active
        guard isReady else { return }
        dispatchCommand(["type": active ? "resume" : "pause"])
        if !active {
            stopLipSync(utteranceID: nil)
        }
    }

    /// Pause/resume WebGL rendering while fullscreen chat text covers Live2D without tearing down
    /// active expression, motion, or speech lip-sync buffering.
    func setOverlayPaused(_ paused: Bool) {
        isOverlayPaused = paused
        guard isReady else { return }
        dispatchCommand(["type": paused ? "pauseRender" : "resumeRender"])
    }

    func handleMessage(_ body: Any) {
        guard let payload = body as? [String: Any],
              let type = payload["type"] as? String else { return }

        switch type {
        case "ready":
            loadTimeoutTask?.cancel()
            loadTimeoutTask = nil
            terminationReloadTask?.cancel()
            terminationReloadTask = nil
            let parsedExpressions = payload["expressions"] as? [String] ?? []
            var parsedMotions: [String: Int] = [:]
            if let groups = payload["motions"] as? [[String: Any]] {
                for group in groups {
                    if let name = group["group"] as? String,
                       let count = group["count"] as? Int,
                       count > 0 {
                        parsedMotions[name] = count
                    }
                }
            }
            let reportedHasCharacter = (payload["hasCharacter"] as? Bool) ?? !parsedExpressions.isEmpty
            expressions = parsedExpressions
            motionGroups = parsedMotions
            hasCharacter = reportedHasCharacter
            currentExpression = nil
            currentMotionGroup = "neutral"
            lastError = nil
            isReady = true
            dispatchCommand(["type": "setFrameRate", "fps": frameRate])
            onReadyChanged?(true)
            setActive(isActive)
            if isOverlayPaused {
                dispatchCommand(["type": "pauseRender"])
            }
            Self.logger.info(
                "[Live2D] ready gen=\(webGeneration) hasCharacter=\(reportedHasCharacter) expressions=\(parsedExpressions.count) motions=\(parsedMotions.count)"
            )

        case "characterError":
            let message = (payload["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedMessage = (message?.isEmpty == false) ? message! : "Live2D 角色包加载失败"
            hasCharacter = false
            expressions = []
            motionGroups = [:]
            currentExpression = nil
            currentMotionGroup = "neutral"
            chinYRatio = nil
            collarboneYRatio = nil
            lastError = resolvedMessage
            // Keep `isReady == true` so the procedural dynamic background stays alive.
            Self.logger.warning("[Live2D] characterError (bare background active): \(resolvedMessage)")

        case "metrics":
            if let chin = payload["chinYRatio"] as? Double,
               let collar = payload["collarboneYRatio"] as? Double {
                chinYRatio = chin
                collarboneYRatio = collar
                onMetricsChanged?(chin, collar)
            }

        case "error":
            let message = (payload["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            fail(message?.isEmpty == false ? message! : "Live2D 网页场景发生未知错误。")

        default:
            break
        }
    }

    func handleNavigationFailure(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        fail("Live2D 场景加载失败：\(error.localizedDescription)")
        onSceneInterrupted?()
    }

    /// Bounded crash recovery when iOS jetsam or WebKit terminates the WebContent process:
    /// - Inactive / detached host: tear down immediately so next chat entry creates a fresh WebView.
    /// - Active host: bump `webGeneration`, interrupt active speech/lip-sync, and schedule a 300ms
    ///   reload if `<= 2` terminations occurred within the last 10s; otherwise destroy & break loop.
    func handleWebProcessTerminated() {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
        terminationReloadTask?.cancel()
        terminationReloadTask = nil

        guard isActive, activeHost != nil else {
            Self.logger.warning("[Live2D] WebContent terminated while inactive/detached; destroying shared webView")
            destroySharedWebView()
            return
        }

        let now = nowProvider()
        terminationTimestamps.removeAll { now.timeIntervalSince($0) > Self.terminationWindowSeconds }
        terminationTimestamps.append(now)

        webGeneration &+= 1

        if terminationTimestamps.count > Self.maxAutoReloadsPerWindow {
            Self.logger.error(
                "[Live2D] WebContent terminated \(terminationTimestamps.count) times within \(Int(Self.terminationWindowSeconds))s; destroying shared webView and halting auto-reload"
            )
            destroySharedWebView(error: Self.webProcessTerminatedLoopError)
            return
        }

        let scheduledGeneration = webGeneration
        resetSceneMetadata(ready: false, hasCharacter: false, error: "Live2D 渲染进程异常终止，正在恢复…")
        onSceneInterrupted?()
        Self.logger.warning(
            "[Live2D] WebContent terminated (\(terminationTimestamps.count)/\(Self.maxAutoReloadsPerWindow)); scheduling reload gen=\(scheduledGeneration)"
        )

        let delay = terminationReloadDelay
        terminationReloadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.webGeneration == scheduledGeneration else {
                return
            }
            guard self.isActive, self.activeHost != nil else {
                Self.logger.warning("[Live2D] chat closed/deactivated during termination backoff; destroying dead webView")
                self.destroySharedWebView()
                return
            }
            self.reload()
        }
    }

    // MARK: - Character Expressions, Motions & Lip-Sync Commands

    func resetExpression() {
        guard isReady else { return }
        currentExpression = nil
        dispatchCommand(["type": "resetExpression"])
    }

    func setExpression(_ name: String) {
        guard isReady, isActive, expressions.contains(name) else { return }
        currentExpression = name
        dispatchCommand(["type": "expression", "name": name])
    }

    func playMotion(group: String, index: Int = 0) {
        guard isReady, isActive,
              let count = motionGroups[group],
              index >= 0, index < count else { return }
        currentMotionGroup = group
        dispatchCommand([
            "type": "motion",
            "group": group,
            "index": index
        ])
    }

    /// Reset body motion back to idle (`"neutral"`) after a post-perform idle delay
    /// without altering the active facial expression.
    func resetMotionToNormal(expectedGeneration: UInt64? = nil) {
        if let expectedGeneration, expectedGeneration != webGeneration {
            Self.logger.info("[Live2D] drop stale motion reset expectedGen=\(expectedGeneration) currentGen=\(webGeneration)")
            return
        }
        guard isReady, isActive else { return }
        playMotion(group: "neutral", index: 0)
    }

    /// When entering a new session, if either emotion (`currentExpression != nil`) or
    /// motion (`currentMotionGroup != "neutral"`) differs from default, reset BOTH to default.
    func resetToDefaultIfNeeded() {
        guard isReady, isActive else { return }
        guard !isAtDefaultEmotionAndMotion else { return }
        resetExpression()
        playMotion(group: "neutral", index: 0)
    }

    /// Atomically apply an emotion expression + optional motion preset if `expectedGeneration` still matches.
    func applyPerformanceCue(expression: String?, motionGroup: String?, expectedGeneration: UInt64? = nil) {
        if let expectedGeneration, expectedGeneration != webGeneration {
            Self.logger.info("[Live2D] drop stale cue expectedGen=\(expectedGeneration) currentGen=\(webGeneration)")
            return
        }
        guard isReady, isActive else { return }
        resetExpression()
        if let expression, !expression.isEmpty {
            setExpression(expression)
        }
        if let motionGroup, !motionGroup.isEmpty, motionGroup != "none" {
            playMotion(group: motionGroup, index: 0)
        }
    }

    func startLipSync(utteranceID: UUID, expectedGeneration: UInt64? = nil) {
        if let expectedGeneration, expectedGeneration != webGeneration { return }
        guard isReady, isActive else { return }
        dispatchCommand([
            "type": "lipSyncStart",
            "utteranceId": utteranceID.uuidString
        ])
    }

    func pushLipSyncChunk(
        utteranceID: UUID,
        chunkIndex: Int,
        startSample: Int64,
        sampleRate: Int,
        sampleCount: Int,
        envelopeHz: Double,
        mouth: [Float],
        expectedGeneration: UInt64? = nil
    ) {
        if let expectedGeneration, expectedGeneration != webGeneration { return }
        guard isReady, isActive else { return }
        dispatchCommand([
            "type": "lipSyncChunk",
            "utteranceId": utteranceID.uuidString,
            "chunkIndex": chunkIndex,
            "startSample": startSample,
            "sampleRate": sampleRate,
            "sampleCount": sampleCount,
            "envelopeHz": envelopeHz,
            "mouth": mouth.map { Double($0) }
        ])
    }

    func pushLipSyncChunk(_ chunk: MouthEnvelopeChunk, expectedGeneration: UInt64? = nil) {
        pushLipSyncChunk(
            utteranceID: chunk.utteranceID,
            chunkIndex: chunk.chunkIndex,
            startSample: chunk.startSample,
            sampleRate: chunk.sampleRate,
            sampleCount: chunk.sampleCount,
            envelopeHz: chunk.envelopeHz,
            mouth: chunk.mouth,
            expectedGeneration: expectedGeneration
        )
    }

    func updateLipSyncAnchor(_ anchor: PlaybackClockAnchor, expectedGeneration: UInt64? = nil) {
        updateLipSyncAnchor(
            utteranceID: anchor.utteranceID,
            playedSamples: anchor.playedSamples,
            scheduledSamples: anchor.scheduledSamples,
            outputLatencySeconds: anchor.outputLatencySeconds,
            isPlaying: anchor.isPlaying,
            isStarved: anchor.isStarved,
            expectedGeneration: expectedGeneration
        )
    }

    func updateLipSyncAnchor(
        utteranceID: UUID,
        playedSamples: Int64,
        scheduledSamples: Int64,
        outputLatencySeconds: Double,
        isPlaying: Bool,
        isStarved: Bool,
        expectedGeneration: UInt64? = nil
    ) {
        if let expectedGeneration, expectedGeneration != webGeneration { return }
        guard isReady, isActive else { return }
        dispatchCommand([
            "type": "lipSyncAnchor",
            "utteranceId": utteranceID.uuidString,
            "playedSamples": playedSamples,
            "scheduledSamples": scheduledSamples,
            "outputLatencySec": outputLatencySeconds,
            "isPlaying": isPlaying,
            "isStarved": isStarved
        ])
    }

    func stopLipSync(utteranceID: UUID?) {
        guard isReady else { return }
        var command: [String: Any] = ["type": "lipSyncStop"]
        if let utteranceID {
            command["utteranceId"] = utteranceID.uuidString
        }
        dispatchCommand(command)
    }

    // MARK: - Internals

    private func resetSceneMetadata(ready: Bool, hasCharacter: Bool, error: String?) {
        let wasReady = isReady
        isReady = ready
        self.hasCharacter = hasCharacter
        lastError = error
        expressions = []
        motionGroups = [:]
        currentExpression = nil
        currentMotionGroup = "neutral"
        chinYRatio = nil
        collarboneYRatio = nil
        if wasReady != ready {
            onReadyChanged?(ready)
        }
    }

    private func armLoadTimeout(expectedGeneration: UInt64) {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                return
            }
            guard let self, self.webGeneration == expectedGeneration, !self.isReady else { return }
            self.fail("Live2D 场景加载超时（请检查 WebResources 资源挂载）")
        }
    }

    private func fail(_ message: String) {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
        terminationReloadTask?.cancel()
        terminationReloadTask = nil
        resetSceneMetadata(ready: false, hasCharacter: false, error: message)
        Self.logger.error("[Live2D] error=\(message)")
    }

    private func dispatchCommand(_ payload: [String: Any]) {
        guard let webTarget,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        let script = "window.amadeus?.dispatch(\(json));"
        webTarget.evaluateJavaScriptCommand(script)
    }
}
