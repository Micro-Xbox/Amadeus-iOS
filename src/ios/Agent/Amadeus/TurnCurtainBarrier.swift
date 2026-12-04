#if os(iOS)
import AVFAudio
#endif
import Foundation

/// Bidirectional rendezvous gate coordinating Hop-2 `.textDelta` visibility with local TTS Chunk 0 readiness.
///
/// Implements the Section 3.2/3.3 one-way `.opened` latch and strict Rule #5 degradation:
/// - **Armed** only when a `final` `amadeus_perform` call immediately acquires `PerformLock`.
/// - **Rendezvous** (`isAudioChunk0Buffered && hasVisibleText`): compensates clamped `outputLatency` (`0...250ms`),
///   then on the same `@MainActor` turn triggers speaker unpause + Live2D expression/motion/lip-sync + text flush.
/// - **TTS failure / `>30.0s` synthesis timeout (Rule #5)**: shows a `transientNotice`, flushes buffered text ONLY,
///   NEVER dispatches the pending `(emotion, motion)` cue to Live2D, cancels audio, and releases `PerformLock`.
@MainActor
final class TurnCurtainBarrier {
    enum State: Equatable, Sendable {
        case armed
        case opened
        case failedOrTimedOut
        case cancelled
    }

    nonisolated static let defaultSynthesisTimeout: TimeInterval = 30.0
    nonisolated static let maxOutputLatencyCompensation: TimeInterval = 0.250

    private static let logger = AppLogger(category: "AmadeusBarrier")

    let turnID: UUID?

    private(set) var state: State = .armed
    private(set) var isAudioChunk0Buffered = false
    private(set) var hasVisibleText = false
    private(set) var alreadyHasVisibleText = false

    private var bufferedText = ""
    private var latestFlush: (@MainActor (String) -> Void)?
    private var synthesisTimeoutTask: Task<Void, Never>?
    private var openDelayTask: Task<Void, Never>?
    private var settledContinuations: [CheckedContinuation<Void, Never>] = []
    private var didStartAudioPlayback = false

    private let synthesisTimeout: TimeInterval
    private let outputLatencyProvider: @MainActor () -> TimeInterval
    private let onStartAudioPlayback: (@MainActor () -> Void)?
    private let onOpen: @MainActor () -> Void
    private let onFailOrTimeout: @MainActor (String) -> Void
    private let onCancel: @MainActor () -> Void

    init(
        turnID: UUID? = nil,
        synthesisTimeout: TimeInterval = TurnCurtainBarrier.defaultSynthesisTimeout,
        alreadyHasVisibleText: Bool = false,
        outputLatencyProvider: @escaping @MainActor () -> TimeInterval = {
            #if os(iOS)
            AVAudioSession.sharedInstance().outputLatency
            #else
            0
            #endif
        },
        onStartAudioPlayback: (@MainActor () -> Void)? = nil,
        onOpen: @escaping @MainActor () -> Void,
        onFailOrTimeout: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.turnID = turnID
        self.synthesisTimeout = synthesisTimeout
        self.alreadyHasVisibleText = alreadyHasVisibleText
        self.hasVisibleText = alreadyHasVisibleText
        self.outputLatencyProvider = outputLatencyProvider
        self.onStartAudioPlayback = onStartAudioPlayback
        self.onOpen = onOpen
        self.onFailOrTimeout = onFailOrTimeout
        self.onCancel = onCancel
    }

    deinit {
        synthesisTimeoutTask?.cancel()
        openDelayTask?.cancel()
    }

    /// True ONLY while the barrier is still `.armed` and waiting to flush post-`final` text deltas.
    var isHoldingText: Bool {
        state == .armed && !alreadyHasVisibleText
    }

    /// Start the synthesis timeout watchdog once active synthesis actually begins.
    /// No-op if disabled (`synthesisTimeout <= 0`), Chunk 0 is already buffered, or the barrier already settled.
    func startSynthesisTimeoutIfNeeded() {
        guard state == .armed, !isAudioChunk0Buffered, synthesisTimeout > 0, synthesisTimeoutTask == nil else { return }
        let timeoutSeconds = synthesisTimeout
        synthesisTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeoutSeconds))
            } catch {
                return
            }
            self?.handleSynthesisTimeout()
        }
    }

    /// Receive a streaming `.textDelta` from Hop 2 while `isHoldingText == true`.
    func submitTextDelta(_ delta: String, onFlush: @escaping @MainActor (String) -> Void) {
        guard !delta.isEmpty else { return }
        guard state == .armed else {
            // One-way latch already settled: stream directly.
            onFlush(delta)
            return
        }

        latestFlush = onFlush
        if alreadyHasVisibleText {
            onFlush(delta)
            return
        }

        bufferedText += delta
        if !bufferedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hasVisibleText = true
            tryScheduleOpenIfReady()
        }
    }

    /// Signal that local synthesis buffered Chunk 0 silently in `AmadeusAudioStreamPlayer`.
    /// Cancels the synthesis timeout immediately so long Thinking blocks never falsely time out TTS.
    func markAudioChunk0Buffered() {
        guard state == .armed, !isAudioChunk0Buffered else { return }
        isAudioChunk0Buffered = true
        synthesisTimeoutTask?.cancel()
        synthesisTimeoutTask = nil
        tryScheduleOpenIfReady()
    }

    /// Rule #5: Local TTS synthesis failed or timed out before Chunk 0 opened the curtain.
    func markFailedOrTimedOut(reason: String) {
        guard state == .armed else { return }
        synthesisTimeoutTask?.cancel()
        synthesisTimeoutTask = nil
        openDelayTask?.cancel()
        openDelayTask = nil

        state = .failedOrTimedOut
        let flushed = bufferedText
        bufferedText = ""
        let flushCallback = latestFlush
        latestFlush = nil

        Self.logger.warning("[Barrier] failed/timeout reason=\(reason) flushedChars=\(flushed.count)")
        // Strict Rule #5 order: raise notice, cancel audio & drop Live2D cue, flush text ONLY.
        onFailOrTimeout(reason)
        if !flushed.isEmpty {
            flushCallback?(flushed)
        }
        resumeWaiters()
    }

    /// Rule #3 / hard stop while still `.armed`: silently discard text & audio without touching Live2D.
    /// Once `.opened`, this is a strict no-op (one-way latch decouples speech playback from loop exit/retry).
    func cancel() {
        guard state == .armed else { return }
        synthesisTimeoutTask?.cancel()
        synthesisTimeoutTask = nil
        openDelayTask?.cancel()
        openDelayTask = nil

        state = .cancelled
        bufferedText = ""
        latestFlush = nil
        Self.logger.info("[Barrier] cancelled while armed")
        onCancel()
        resumeWaiters()
    }

    /// Suspends at `.done` of Hop 2 until the curtain opens, times out, or cancels.
    /// If Hop 2 produced zero visible characters (`bufferedText` blank), immediately cancels per Rule #3.
    func waitUntilSettled() async {
        guard state == .armed, !alreadyHasVisibleText else { return }
        if bufferedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cancel()
            return
        }
        hasVisibleText = true
        tryScheduleOpenIfReady()
        guard state == .armed else { return }
        await withCheckedContinuation { continuation in
            settledContinuations.append(continuation)
        }
    }

    // MARK: - Internals

    private func handleSynthesisTimeout() {
        guard state == .armed, !isAudioChunk0Buffered else { return }
        markFailedOrTimedOut(reason: "本地语音合成超时（>\(String(format: "%.1f", synthesisTimeout))s）")
    }

    private func tryScheduleOpenIfReady() {
        guard state == .armed, isAudioChunk0Buffered, hasVisibleText, openDelayTask == nil else { return }
        synthesisTimeoutTask?.cancel()
        synthesisTimeoutTask = nil

        // Trigger audio pipeline at t=0 so hardware/Bluetooth outputLatency runs concurrently
        // ahead of the visual/subtitle curtain opening.
        if !didStartAudioPlayback {
            didStartAudioPlayback = true
            onStartAudioPlayback?()
        }

        let rawLatency = outputLatencyProvider()
        let clampedLatency = min(max(rawLatency, 0), Self.maxOutputLatencyCompensation)

        if clampedLatency <= 0.001 {
            performOpen()
            return
        }

        openDelayTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(clampedLatency))
            } catch {
                return
            }
            self?.performOpen()
        }
    }

    private func performOpen() {
        openDelayTask = nil
        guard state == .armed else { return }
        synthesisTimeoutTask?.cancel()
        synthesisTimeoutTask = nil

        // Flip latch BEFORE calling closures so callbacks immediately observe `isHoldingText == false`.
        state = .opened
        let flushed = bufferedText
        bufferedText = ""
        let flushCallback = latestFlush
        latestFlush = nil

        onOpen()
        if !flushed.isEmpty {
            flushCallback?(flushed)
        }
        resumeWaiters()
    }

    private func resumeWaiters() {
        let waiters = settledContinuations
        settledContinuations.removeAll()
        for continuation in waiters {
            continuation.resume()
        }
    }
}
