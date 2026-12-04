@preconcurrency import AVFoundation
import Foundation

/// Output backend selected by ``AmadeusAudioStreamPlayer``.
enum AudioPlaybackMode: String, Sendable, Equatable {
    /// Real hardware ``AVAudioEngine`` output via ``mainMixerNode`` and device speakers/headphones.
    case hardwareEngine
    /// Offline manual rendering mode for headless environments lacking an audio output device.
    case manualRender
}

/// Hardware-anchored playback timeline snapshot exposed to ``MouthTimelineSampler`` and Live2D WebView.
struct PlaybackClockAnchor: Sendable, Equatable {
    let utteranceID: UUID
    let playedSamples: Int64
    let scheduledSamples: Int64
    let completedSamples: Int64
    let sampleRate: Int
    let hostTimeSeconds: Double
    let outputLatencySeconds: Double
    let isPlaying: Bool
    let isStarved: Bool
    let starvationCount: Int
}

/// Host audio playback & envelope errors for Amadeus offline TTS.
enum AmadeusAudioError: Error, LocalizedError, Sendable, Equatable {
    case invalidFormat(sampleRate: Double)
    case engineStartFailed(String)
    case bufferAllocationFailed
    case manualRenderFailed(String)
    case nonFiniteAudio

    var errorDescription: String? {
        switch self {
        case .invalidFormat(let sampleRate):
            return "Failed to construct \(Int(sampleRate.rounded())) Hz mono Float32 AVAudioFormat"
        case .engineStartFailed(let detail):
            return "Failed to start AVAudioEngine: \(detail)"
        case .bufferAllocationFailed:
            return "Failed to allocate AVAudioPCMBuffer for streaming audio chunk"
        case .manualRenderFailed(let detail):
            return "AVAudioEngine manual render failed: \(detail)"
        case .nonFiniteAudio:
            return "Generated audio contains NaN or infinite samples"
        }
    }
}

/// Thread-safe mono ``AVAudioEngine`` streaming audio player with bounded cancellable backpressure.
///
/// Architectural guarantees:
/// - Connects ``AVAudioPlayerNode`` at the active VoiceBundle's `sampleRate` (default ``32,000 Hz``)
///   mono Float32 directly to ``engine.mainMixerNode``, letting CoreAudio resample cleanly to
///   ``44.1/48 kHz`` speakers, wired headphones, or Bluetooth routes without installing any ``installTap``.
/// - Enforces strict lock ordering (``controlLock -> stateCondition``) so ``AVAudioPlayerNode`` completion
///   callbacks (``.dataPlayedBack``) never deadlock with ``stop()`` or ``shutdownEngine()`` and never block
///   ``MainActor`` or CoreAudio's real-time render thread.
/// - Enforces ``maxPendingChunks >= AmadeusPerformanceScheduler.defaultPlayerQueueAheadLimit + 4`` so
///   ``@MainActor`` paused-enqueue calls never enter ``stateCondition.wait()`` and trigger a watchdog deadlock.
/// - Filters stale ``.dataPlayedBack`` completions by ``utteranceID`` and compensates hardware timeline drift
///   across buffer underrun (starvation) pauses.
final class AmadeusAudioStreamPlayer: @unchecked Sendable {
    static let defaultSampleRate: Double = 32_000.0
    static let defaultSampleRateInt: Int = 32_000

    /// Hard floor above `playerQueueAheadLimit` (+ silence pad headroom) to prevent
    /// `@MainActor` paused-enqueue deadlock inside `AmadeusPerformanceScheduler`.
    static let minimumSafeMaxPendingChunks: Int = AmadeusPerformanceScheduler.defaultPlayerQueueAheadLimit + 4

    let sampleRate: Double
    let sampleRateInt: Int
    let requestedMode: AudioPlaybackMode
    private(set) var activeMode: AudioPlaybackMode
    let maxPendingChunks: Int
    let manageAudioSession: Bool
    let pcmFormat: AVAudioFormat

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()

    // Strict lock hierarchy: always acquire controlLock BEFORE stateCondition; never the reverse.
    // .dataPlayedBack callbacks acquire ONLY stateCondition so synchronous callbacks inside
    // AVAudioPlayerNode.stop() can never deadlock against controlLock.
    private let controlLock = NSLock()
    private let stateCondition = NSCondition()
    private let callbackLock = NSLock()

    private let controlDispatchQueue = DispatchQueue(
        label: "amadeus.tts.player.control",
        qos: .userInitiated
    )
    private let callbackQueue = DispatchQueue(
        label: "amadeus.tts.player.callbacks",
        qos: .userInitiated
    )

    // Mutable playback state guarded by stateCondition.
    private var activeUtteranceID: UUID?
    private var activeCancellationToken: AmadeusCancelToken?
    private var activeCancellationObserverID: UUID?
    private var pendingBufferCount: Int = 0
    private var pendingSamples: Int64 = 0
    private var scheduledSamples: Int64 = 0
    private var completedSamples: Int64 = 0
    private var lastReportedPlayedSamples: Int64 = 0
    private var timelineBiasSamples: Int64 = 0
    private var producerFinished: Bool = false
    private var isPlaying: Bool = false
    private var isStarved: Bool = false
    private var userPaused: Bool = false
    private var starvationCount: Int = 0
    private var startedNotified: Bool = false
    private var firstChunkBufferedNotified: Bool = false

    // User-supplied event closures guarded by callbackLock.
    private var _onFirstChunkBuffered: (@Sendable (UUID) -> Void)?
    private var _onPlaybackStarted: (@Sendable (UUID) -> Void)?
    private var _onStarvationChanged: (@Sendable (UUID, Bool, Int) -> Void)?
    private var _onPlaybackCompleted: (@Sendable (UUID) -> Void)?
    private var _onMouthCloseRequired: (@Sendable (UUID) -> Void)?

    /// Optional callback fired once per utterance immediately after chunk 0 is physically scheduled on ``playerNode``.
    var onFirstChunkBuffered: (@Sendable (UUID) -> Void)? {
        get { callbackLock.withLock { _onFirstChunkBuffered } }
        set { callbackLock.withLock { _onFirstChunkBuffered = newValue } }
    }

    /// Optional callback fired when the first chunk of an utterance starts playing.
    var onPlaybackStarted: (@Sendable (UUID) -> Void)? {
        get { callbackLock.withLock { _onPlaybackStarted } }
        set { callbackLock.withLock { _onPlaybackStarted = newValue } }
    }

    /// Optional callback fired when buffer underrun starvation begins or recovers: ``(utteranceID, isStarved, count)``.
    var onStarvationChanged: (@Sendable (UUID, Bool, Int) -> Void)? {
        get { callbackLock.withLock { _onStarvationChanged } }
        set { callbackLock.withLock { _onStarvationChanged = newValue } }
    }

    /// Optional callback fired once when all chunks of ``utteranceID`` have completed via ``.dataPlayedBack``.
    var onPlaybackCompleted: (@Sendable (UUID) -> Void)? {
        get { callbackLock.withLock { _onPlaybackCompleted } }
        set { callbackLock.withLock { _onPlaybackCompleted = newValue } }
    }

    /// Optional callback fired immediately when ``stop()`` halts playback and requires mouth closure.
    var onMouthCloseRequired: (@Sendable (UUID) -> Void)? {
        get { callbackLock.withLock { _onMouthCloseRequired } }
        set { callbackLock.withLock { _onMouthCloseRequired = newValue } }
    }

    /// Initialize the native ``AVAudioEngine`` streaming player.
    ///
    /// - Parameters:
    ///   - sampleRate: Output PCM sample rate in Hz (default ``32,000``; supplied from active `.gsvbundle` manifest).
    ///   - mode: Requested audio backend (``.hardwareEngine`` by default; ``.manualRender`` for headless tests).
    ///   - maxPendingChunks: Bounded backpressure queue limit in chunks; must satisfy
    ///     `>= AmadeusPerformanceScheduler.defaultPlayerQueueAheadLimit + 4` to prevent `@MainActor` paused-enqueue deadlock.
    ///   - allowManualFallback: If ``true`` and hardware audio device startup fails in headless CI, fall back
    ///     to ``.manualRender`` offline mode automatically (default ``true``).
    ///   - manageAudioSession: Set ``false`` when host ``AudioSessionCoordinator`` owns ``AVAudioSession`` (default ``true``);
    ///     defers ``engine.start()`` until the first ``enqueueChunk(...)`` call after host session activation.
    /// - Throws: ``AmadeusAudioError`` if audio format or engine initialization fails.
    init(
        sampleRate: Double = AmadeusAudioStreamPlayer.defaultSampleRate,
        mode: AudioPlaybackMode = .hardwareEngine,
        maxPendingChunks: Int = max(16, AmadeusAudioStreamPlayer.minimumSafeMaxPendingChunks),
        allowManualFallback: Bool = true,
        manageAudioSession: Bool = true
    ) throws {
        // Hard guard: `AmadeusPerformanceScheduler` calls `enqueueChunk` synchronously on `@MainActor`
        // with up to `defaultPlayerQueueAheadLimit` chunks plus optional inter-segment silence padding.
        // Keeping `maxPendingChunks >= defaultPlayerQueueAheadLimit + 4` guarantees `@MainActor` never
        // blocks inside `stateCondition.wait()` while paused (preventing 0x8BADF00D watchdog kills).
        precondition(
            maxPendingChunks >= Self.minimumSafeMaxPendingChunks,
            "maxPendingChunks (\(maxPendingChunks)) must be >= \(Self.minimumSafeMaxPendingChunks) (playerQueueAheadLimit + 4) to prevent @MainActor paused-enqueue deadlock"
        )
        guard sampleRate.isFinite,
              sampleRate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw AmadeusAudioError.invalidFormat(sampleRate: sampleRate)
        }
        self.sampleRate = sampleRate
        self.sampleRateInt = Int(sampleRate.rounded())
        self.requestedMode = mode
        self.maxPendingChunks = max(Self.minimumSafeMaxPendingChunks, maxPendingChunks)
        self.manageAudioSession = manageAudioSession
        self.pcmFormat = format

        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)

        switch mode {
        case .hardwareEngine:
            if manageAudioSession {
                do {
                    try Self.configureAudioSessionIfNeeded()
                    engine.prepare()
                    try engine.start()
                    self.activeMode = .hardwareEngine
                } catch {
                    guard allowManualFallback else {
                        throw AmadeusAudioError.engineStartFailed(error.localizedDescription)
                    }
                    engine.stop()
                    do {
                        try engine.enableManualRenderingMode(
                            .offline,
                            format: format,
                            maximumFrameCount: 4096
                        )
                        try engine.start()
                        self.activeMode = .manualRender
                    } catch let fallbackError {
                        throw AmadeusAudioError.engineStartFailed(fallbackError.localizedDescription)
                    }
                }
            } else {
                // Host AudioSessionCoordinator manages AVAudioSession; prepare the graph in hardware mode
                // and defer engine.start() until enqueueChunk(...) runs with an active session.
                engine.prepare()
                self.activeMode = .hardwareEngine
            }
        case .manualRender:
            do {
                try engine.enableManualRenderingMode(
                    .offline,
                    format: format,
                    maximumFrameCount: 4096
                )
                try engine.start()
                self.activeMode = .manualRender
            } catch {
                throw AmadeusAudioError.engineStartFailed(error.localizedDescription)
            }
        }
    }

    deinit {
        shutdownEngine()
    }

    /// Configure ``AVAudioSession`` on iOS; no-op on macOS where ``AVAudioSession`` is unavailable.
    private static func configureAudioSessionIfNeeded() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
        #endif
    }

    /// Wake any producer blocked in ``enqueueChunk(...)`` when its cancellation token fires.
    private func wakeBackpressureWaiters() {
        stateCondition.lock()
        stateCondition.broadcast()
        stateCondition.unlock()
    }

    /// Atomically report whether an utterance is currently active, paused/buffering, or draining playback.
    /// Preserves the `!producerFinished` guard so an utterance waiting for its first chunk still reports busy.
    var isBusy: Bool {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return activeUtteranceID != nil && (isPlaying || pendingBufferCount > 0 || !producerFinished)
    }

    /// Cumulative number of PCM frames scheduled so far for the active utterance.
    var totalScheduledFrames: Int64 {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return activeUtteranceID != nil ? scheduledSamples : 0
    }

    /// Return the current hardware-anchored playback sample frame for the active utterance, or ``nil`` when idle.
    func currentPlaybackSampleFrame() -> Int64? {
        currentClockAnchor()?.playedSamples
    }

    /// Begin a new active utterance, immediately preempting and clearing any prior utterance buffers.
    func startUtterance(
        _ utteranceID: UUID,
        cancellationToken: AmadeusCancelToken? = nil,
        startPaused: Bool = false
    ) {
        var oldTokenToCancel: AmadeusCancelToken?
        var oldObserverToRemove: UUID?
        var stoppedUtteranceID: UUID?

        controlLock.lock()
        // Update stateCondition BEFORE playerNode.stop() so any synchronous .dataPlayedBack callbacks
        // emitted during playerNode.stop() immediately observe the new utteranceID and self-ignore.
        stateCondition.lock()
        oldTokenToCancel = activeCancellationToken
        oldObserverToRemove = activeCancellationObserverID
        if activeUtteranceID != nil && activeUtteranceID != utteranceID {
            stoppedUtteranceID = activeUtteranceID
        }
        activeUtteranceID = utteranceID
        activeCancellationToken = cancellationToken
        activeCancellationObserverID = nil
        pendingBufferCount = 0
        pendingSamples = 0
        scheduledSamples = 0
        completedSamples = 0
        lastReportedPlayedSamples = 0
        timelineBiasSamples = 0
        producerFinished = false
        isPlaying = false
        isStarved = false
        userPaused = startPaused
        starvationCount = 0
        startedNotified = false
        firstChunkBufferedNotified = false
        stateCondition.broadcast()
        stateCondition.unlock()

        playerNode.stop()
        controlLock.unlock()

        if let oldObs = oldObserverToRemove {
            oldTokenToCancel?.removeCancellationHandler(oldObs)
        }
        oldTokenToCancel?.cancel()

        // Wire cancellation observer so token.cancel() wakes any blocked producer immediately.
        if let token = cancellationToken {
            let obsID = token.addCancellationHandler { [weak self] in
                self?.wakeBackpressureWaiters()
            }
            stateCondition.lock()
            if activeUtteranceID == utteranceID {
                activeCancellationObserverID = obsID
            } else {
                stateCondition.unlock()
                token.removeCancellationHandler(obsID)
                return
            }
            stateCondition.unlock()
        }

        if let prevID = stoppedUtteranceID, let cb = onMouthCloseRequired {
            callbackQueue.async { cb(prevID) }
        }
    }

    /// Enqueue one mono PCM chunk, blocking the caller under bounded backpressure if full.
    func enqueueChunk(
        utteranceID: UUID,
        chunkIndex: Int,
        samples: [Float],
        cancellationToken: AmadeusCancelToken? = nil,
        onPlayedBack: (@Sendable () -> Void)? = nil
    ) throws {
        _ = chunkIndex
        try cancellationToken?.throwIfCancelled()
        if samples.isEmpty {
            if let onPlayedBack {
                stateCondition.lock()
                let isStillActive = (activeUtteranceID == utteranceID)
                    && !producerFinished
                    && (cancellationToken?.isCancelled != true)
                stateCondition.unlock()
                if isStillActive {
                    callbackQueue.async { onPlayedBack() }
                }
            }
            return
        }
        for sample in samples where !sample.isFinite {
            throw AmadeusAudioError.nonFiniteAudio
        }

        // Register a scoped cancellation observer around the wait so token.cancel() wakes this
        // producer unconditionally even if startUtterance(_:cancellationToken:) received nil.
        let scopedObserverID = cancellationToken?.addCancellationHandler { [weak self] in
            self?.wakeBackpressureWaiters()
        }
        defer {
            if let obsID = scopedObserverID {
                cancellationToken?.removeCancellationHandler(obsID)
            }
        }

        // Wait on stateCondition WITHOUT holding controlLock so stop() and .dataPlayedBack never block.
        stateCondition.lock()
        while activeUtteranceID == utteranceID && !producerFinished && pendingBufferCount >= maxPendingChunks {
            if cancellationToken?.isCancelled == true {
                stateCondition.unlock()
                throw CancellationError()
            }
            stateCondition.wait()
        }
        let stillValid = (activeUtteranceID == utteranceID)
            && !producerFinished
            && (cancellationToken?.isCancelled != true)
        stateCondition.unlock()

        guard stillValid else {
            throw CancellationError()
        }

        let frameCount = AVAudioFrameCount(samples.count)
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount) else {
            throw AmadeusAudioError.bufferAllocationFailed
        }
        pcmBuffer.frameLength = frameCount
        guard let channelData = pcmBuffer.floatChannelData?[0] else {
            throw AmadeusAudioError.bufferAllocationFailed
        }
        samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            channelData.update(from: base, count: samples.count)
        }

        var notifyFirstBuffered = false
        var notifyStarted = false
        var notifyStarvationCleared: Int? = nil

        controlLock.lock()
        if !engine.isRunning {
            do {
                if manageAudioSession {
                    try Self.configureAudioSessionIfNeeded()
                }
                engine.prepare()
                try engine.start()
            } catch {
                controlLock.unlock()
                throw AmadeusAudioError.engineStartFailed(error.localizedDescription)
            }
        }

        stateCondition.lock()
        guard activeUtteranceID == utteranceID,
              !producerFinished,
              cancellationToken?.isCancelled != true,
              pendingBufferCount < maxPendingChunks else {
            stateCondition.unlock()
            controlLock.unlock()
            throw CancellationError()
        }

        pendingBufferCount += 1
        pendingSamples += Int64(samples.count)
        scheduledSamples += Int64(samples.count)

        if !firstChunkBufferedNotified {
            firstChunkBufferedNotified = true
            notifyFirstBuffered = true
        }

        let wasStarved = isStarved
        if wasStarved {
            // Capture any residual playerTime drift that ticked before pause() took effect.
            if let rawSample = readRawPlayerSampleTimeLocked() {
                timelineBiasSamples = max(timelineBiasSamples, rawSample - completedSamples)
            }
            isStarved = false
            notifyStarvationCleared = starvationCount
        }

        let shouldStartPlay = !userPaused && (!isPlaying || wasStarved)
        if !userPaused {
            isPlaying = true
        }
        if !startedNotified && !userPaused {
            startedNotified = true
            notifyStarted = true
        }
        stateCondition.unlock()

        // Use .dataPlayedBack on real hardware output so completion waits for speaker/mixer drain,
        // and .dataConsumed in .manualRender offline mode where no hardware AudioUnit render clock exists.
        let completionType: AVAudioPlayerNodeCompletionCallbackType =
            (activeMode == .hardwareEngine) ? .dataPlayedBack : .dataConsumed
        playerNode.scheduleBuffer(
            pcmBuffer,
            at: nil,
            options: [],
            completionCallbackType: completionType
        ) { [weak self] _ in
            self?.handleBufferPlayedBack(
                utteranceID: utteranceID,
                sampleCount: Int64(samples.count),
                onPlayedBack: onPlayedBack
            )
        }

        if shouldStartPlay {
            playerNode.play()
        }
        controlLock.unlock()

        if notifyFirstBuffered, let cb = onFirstChunkBuffered {
            callbackQueue.async { cb(utteranceID) }
        }
        if notifyStarted, let cb = onPlaybackStarted {
            callbackQueue.async { cb(utteranceID) }
        }
        if let starvCount = notifyStarvationCleared, let cb = onStarvationChanged {
            callbackQueue.async { cb(utteranceID, false, starvCount) }
        }
    }

    /// Mark that the producer has finished enqueuing all chunks for ``utteranceID``.
    ///
    /// If all buffers had already drained before this call arrived, triggers ``onPlaybackCompleted`` immediately.
    func markProducerFinished(utteranceID: UUID) {
        var shouldComplete = false
        var observerToRemove: UUID?
        var tokenForObserver: AmadeusCancelToken?

        stateCondition.lock()
        guard activeUtteranceID == utteranceID else {
            stateCondition.unlock()
            return
        }
        producerFinished = true
        if pendingBufferCount == 0 {
            isPlaying = false
            isStarved = false
            shouldComplete = true
            observerToRemove = activeCancellationObserverID
            tokenForObserver = activeCancellationToken
            activeCancellationObserverID = nil
        }
        stateCondition.broadcast()
        stateCondition.unlock()

        if let obs = observerToRemove {
            tokenForObserver?.removeCancellationHandler(obs)
        }
        if shouldComplete, let cb = onPlaybackCompleted {
            callbackQueue.async { cb(utteranceID) }
        }
    }

    /// Pause playback while preserving currently scheduled buffers.
    func pause() {
        controlLock.lock()
        stateCondition.lock()
        guard activeUtteranceID != nil, !userPaused else {
            stateCondition.unlock()
            controlLock.unlock()
            return
        }
        userPaused = true
        if let rawSample = readRawPlayerSampleTimeLocked() {
            let currentPlayed = max(completedSamples, rawSample - timelineBiasSamples)
            lastReportedPlayedSamples = min(max(lastReportedPlayedSamples, currentPlayed), scheduledSamples)
        }
        stateCondition.unlock()
        playerNode.pause()
        controlLock.unlock()
    }

    /// Resume playback after ``pause()`` or ``startUtterance(..., startPaused: true)`` if an active
    /// non-starved utterance has pending buffers.
    func resume() {
        var notifyStartedID: UUID? = nil
        controlLock.lock()
        stateCondition.lock()
        guard let uid = activeUtteranceID, userPaused else {
            stateCondition.unlock()
            controlLock.unlock()
            return
        }
        let needsPlay = pendingBufferCount > 0 && !isStarved
        stateCondition.unlock()

        if needsPlay && !engine.isRunning {
            do {
                if manageAudioSession {
                    try Self.configureAudioSessionIfNeeded()
                }
                engine.prepare()
                try engine.start()
            } catch {
                controlLock.unlock()
                return
            }
        }

        stateCondition.lock()
        guard activeUtteranceID == uid, userPaused else {
            stateCondition.unlock()
            controlLock.unlock()
            return
        }
        userPaused = false
        let shouldPlay = pendingBufferCount > 0 && !isStarved
        if shouldPlay {
            isPlaying = true
            if !startedNotified {
                startedNotified = true
                notifyStartedID = uid
            }
        }
        stateCondition.unlock()
        if shouldPlay {
            playerNode.play()
        }
        controlLock.unlock()

        if let uid = notifyStartedID, let cb = onPlaybackStarted {
            callbackQueue.async { cb(uid) }
        }
    }

    /// Immediately halt playback, flush all scheduled buffers, cancel the active token, and wake waiting producers.
    func stop() {
        clearActivePlayback(onlyIfMatches: nil)
    }

    /// Fully tear down the underlying ``AVAudioEngine`` (stops playback, calls ``engine.stop()`` and ``engine.reset()``)
    /// under strict ``controlLock -> stateCondition`` ordering so hardware audio resources are released on disable,
    /// app backgrounding, idle memory warning, or sample-rate switch.
    ///
    /// - Parameter cancelActiveToken: Pass ``false`` only when detaching an unused pre-chunk-0 engine for a
    ///   sample-rate switch so the in-flight utterance's ``AmadeusCancelToken`` remains valid.
    func shutdownEngine(cancelActiveToken: Bool = true) {
        clearActivePlayback(onlyIfMatches: nil, cancelActiveToken: cancelActiveToken)
        controlLock.lock()
        engine.stop()
        engine.reset()
        controlLock.unlock()
    }

    /// Atomically stop playback if and only if ``utteranceID`` is still the active utterance.
    func cancelIfActive(utteranceID: UUID) {
        clearActivePlayback(onlyIfMatches: utteranceID, cancelActiveToken: true)
    }

    /// Shared teardown helper obeying ``controlLock -> stateCondition``.
    private func clearActivePlayback(onlyIfMatches expectedID: UUID?, cancelActiveToken: Bool = true) {
        var tokenToCancel: AmadeusCancelToken?
        var observerToRemove: UUID?
        var stoppedID: UUID?

        controlLock.lock()
        stateCondition.lock()
        if let expectedID, activeUtteranceID != expectedID {
            stateCondition.unlock()
            controlLock.unlock()
            return
        }
        stoppedID = activeUtteranceID
        tokenToCancel = activeCancellationToken
        observerToRemove = activeCancellationObserverID
        activeUtteranceID = nil
        activeCancellationToken = nil
        activeCancellationObserverID = nil
        pendingBufferCount = 0
        pendingSamples = 0
        scheduledSamples = 0
        completedSamples = 0
        lastReportedPlayedSamples = 0
        timelineBiasSamples = 0
        producerFinished = false
        isPlaying = false
        isStarved = false
        userPaused = false
        startedNotified = false
        firstChunkBufferedNotified = false
        stateCondition.broadcast()
        stateCondition.unlock()

        playerNode.stop()
        controlLock.unlock()

        if let obs = observerToRemove {
            tokenToCancel?.removeCancellationHandler(obs)
        }
        if cancelActiveToken {
            tokenToCancel?.cancel()
            if let stopped = stoppedID, let cb = onMouthCloseRequired {
                callbackQueue.async { cb(stopped) }
            }
        }
    }

    /// Read the hardware-anchored playback position using ``lastRenderTime`` and ``playerTime(forNodeTime:)``.
    func currentClockAnchor() -> PlaybackClockAnchor? {
        controlLock.lock()
        stateCondition.lock()
        defer {
            stateCondition.unlock()
            controlLock.unlock()
        }
        guard let uid = activeUtteranceID else {
            return nil
        }

        let outputLatency = Self.currentOutputLatency(engine: engine, mode: activeMode)
        var renderTime: AVAudioTime? = nil
        var playerTime: AVAudioTime? = nil

        // Only query playerNode render timestamps while engine and playerNode are actively running;
        // AVAudioPlayerNode.playerTime(forNodeTime:) throws an Objective-C NSException otherwise.
        if !isStarved,
           isPlaying,
           !userPaused,
           engine.isRunning,
           playerNode.engine != nil,
           playerNode.isPlaying {
            let rt = playerNode.lastRenderTime
            renderTime = rt
            if let validRT = rt, validRT.isSampleTimeValid || validRT.isHostTimeValid {
                playerTime = playerNode.playerTime(forNodeTime: validRT)
            }
        }

        let hostSeconds: Double
        if let rt = renderTime, rt.isHostTimeValid {
            hostSeconds = AVAudioTime.seconds(forHostTime: rt.hostTime)
        } else {
            hostSeconds = ProcessInfo.processInfo.systemUptime
        }

        let played: Int64
        if isStarved || !isPlaying || userPaused {
            // Freeze cursor at confirmed/last monotonic sample so mouth never drifts during silence gaps.
            played = min(max(completedSamples, lastReportedPlayedSamples), scheduledSamples)
        } else if let pt = playerTime, pt.isSampleTimeValid, pt.sampleRate > 0 {
            let rawSamples = Int64((Double(pt.sampleTime) * Double(sampleRateInt) / pt.sampleRate).rounded())
            let adjusted = rawSamples - timelineBiasSamples
            let lowerBound = max(completedSamples, lastReportedPlayedSamples)
            played = min(max(lowerBound, adjusted), scheduledSamples)
            lastReportedPlayedSamples = played
        } else {
            played = min(max(completedSamples, lastReportedPlayedSamples), scheduledSamples)
        }

        return PlaybackClockAnchor(
            utteranceID: uid,
            playedSamples: played,
            scheduledSamples: scheduledSamples,
            completedSamples: completedSamples,
            sampleRate: sampleRateInt,
            hostTimeSeconds: hostSeconds,
            outputLatencySeconds: outputLatency,
            isPlaying: isPlaying && !userPaused && engine.isRunning,
            isStarved: isStarved,
            starvationCount: starvationCount
        )
    }

    /// Return current pending queued buffer count and starvation counter for diagnostics and tests.
    func diagnosticsSnapshot() -> (pendingChunks: Int, starvationCount: Int, isStarved: Bool) {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return (pendingBufferCount, starvationCount, isStarved)
    }

    /// Expose ``engine.isRunning`` internally so tests can verify deferred start and ``shutdownEngine()`` behavior.
    internal var isEngineRunningForTesting: Bool {
        controlLock.lock()
        defer { controlLock.unlock() }
        return engine.isRunning
    }

    /// Pull ``frameCount`` samples synchronously in ``.manualRender`` mode for headless deterministic testing.
    func renderManualFrames(_ frameCount: AVAudioFrameCount) throws -> [Float] {
        guard activeMode == .manualRender else {
            throw AmadeusAudioError.manualRenderFailed("Player is not configured in .manualRender mode")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount) else {
            throw AmadeusAudioError.bufferAllocationFailed
        }
        controlLock.lock()
        defer { controlLock.unlock() }
        var outSamples = [Float](repeating: 0.0, count: Int(frameCount))
        let status = try engine.renderOffline(frameCount, to: buffer)
        switch status {
        case .success:
            if let ch = buffer.floatChannelData?[0] {
                let count = min(Int(buffer.frameLength), Int(frameCount))
                for i in 0..<count {
                    outSamples[i] = ch[i]
                }
            }
            return outSamples
        case .insufficientDataFromInputNode, .cannotDoInCurrentContext, .error:
            throw AmadeusAudioError.manualRenderFailed("renderOffline returned status \(status.rawValue)")
        @unknown default:
            throw AmadeusAudioError.manualRenderFailed("renderOffline returned unknown status")
        }
    }

    // MARK: - Internal Buffer Completion & Timeline Helpers

    /// Read ``playerNode``'s raw sample timeline converted to `sampleRateInt` (caller must hold ``controlLock``).
    private func readRawPlayerSampleTimeLocked() -> Int64? {
        guard engine.isRunning,
              playerNode.engine != nil,
              playerNode.isPlaying,
              let rt = playerNode.lastRenderTime,
              rt.isSampleTimeValid || rt.isHostTimeValid,
              let pt = playerNode.playerTime(forNodeTime: rt),
              pt.isSampleTimeValid,
              pt.sampleRate > 0 else {
            return nil
        }
        return Int64((Double(pt.sampleTime) * Double(sampleRateInt) / pt.sampleRate).rounded())
    }

    /// Return platform-appropriate hardware output latency in seconds.
    private static func currentOutputLatency(engine: AVAudioEngine, mode: AudioPlaybackMode) -> Double {
        guard mode == .hardwareEngine, engine.isRunning else { return 0.0 }
        #if os(iOS)
        return AVAudioSession.sharedInstance().outputLatency
        #else
        return engine.outputNode.presentationLatency
        #endif
    }

    /// Handle ``.dataPlayedBack`` completion on AVFoundation's callback queue without acquiring ``controlLock``.
    private func handleBufferPlayedBack(
        utteranceID: UUID,
        sampleCount: Int64,
        onPlayedBack: (@Sendable () -> Void)? = nil
    ) {
        var starvationTriggeredCount: Int? = nil
        var playbackCompleted = false
        var observerToRemove: UUID?
        var tokenForObserver: AmadeusCancelToken?

        stateCondition.lock()
        // Ignore stale .dataPlayedBack callbacks from cancelled or preempted utterances.
        guard activeUtteranceID == utteranceID else {
            stateCondition.unlock()
            return
        }

        pendingBufferCount = max(0, pendingBufferCount - 1)
        pendingSamples = max(0, pendingSamples - sampleCount)
        completedSamples += sampleCount
        lastReportedPlayedSamples = max(lastReportedPlayedSamples, min(completedSamples, scheduledSamples))

        if pendingBufferCount == 0 {
            if producerFinished {
                isPlaying = false
                isStarved = false
                playbackCompleted = true
                observerToRemove = activeCancellationObserverID
                tokenForObserver = activeCancellationToken
                activeCancellationObserverID = nil
            } else if !userPaused {
                isStarved = true
                starvationCount += 1
                starvationTriggeredCount = starvationCount
            }
        }
        stateCondition.broadcast()
        stateCondition.unlock()

        if let obs = observerToRemove {
            tokenForObserver?.removeCancellationHandler(obs)
        }

        // Dispatch per-chunk completion strictly before onPlaybackCompleted on the serial callbackQueue.
        if let onPlayedBack {
            callbackQueue.async { onPlayedBack() }
        }

        if let count = starvationTriggeredCount {
            // Pause playerNode asynchronously on controlDispatchQueue to freeze hardware sampleTime
            // without violating the controlLock -> stateCondition hierarchy inside .dataPlayedBack.
            controlDispatchQueue.async { [weak self] in
                self?.pausePlayerOnStarvationIfStillStarved(utteranceID: utteranceID)
            }
            if let cb = onStarvationChanged {
                callbackQueue.async { cb(utteranceID, true, count) }
            }
        }

        if playbackCompleted, let cb = onPlaybackCompleted {
            callbackQueue.async { cb(utteranceID) }
        }
    }

    /// Freeze ``playerNode`` during buffer starvation so hardware ``sampleTime`` does not advance during silence.
    private func pausePlayerOnStarvationIfStillStarved(utteranceID: UUID) {
        controlLock.lock()
        stateCondition.lock()
        let shouldPause = (activeUtteranceID == utteranceID) && isStarved
        if shouldPause, let rawSample = readRawPlayerSampleTimeLocked() {
            timelineBiasSamples = max(timelineBiasSamples, rawSample - completedSamples)
        }
        stateCondition.unlock()
        if shouldPause {
            playerNode.pause()
        }
        controlLock.unlock()
    }
}
