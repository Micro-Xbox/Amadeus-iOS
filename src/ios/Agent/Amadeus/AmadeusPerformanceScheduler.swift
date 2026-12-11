import Foundation

private let perfLogger = AppLogger(category: "AmadeusPerf")

// MARK: - Domain Types

enum AmadeusEmotion: String, CaseIterable, Sendable {
    case normal
    case question
    case discontent
    case angry

    /// Confirmed Stage S11 Live2D `.exp3.json` expression name.
    var expressionName: String {
        switch self {
        case .normal: return "smile1"
        case .question: return "surprise"
        case .discontent: return "unhappy"
        case .angry: return "anger"
        }
    }
}

enum AmadeusMotion: String, CaseIterable, Sendable {
    case none
    case random1
    case random2
    case random3
    case random4
    case random5
    case surprise
    case neutral
}

enum AmadeusPerformKind: String, Sendable {
    case progress
    case final
}

struct AmadeusPerformSegment: Equatable, Sendable {
    let emotion: AmadeusEmotion
    let motion: AmadeusMotion
    let summary: String
}

struct AmadeusPerformRequest: Sendable {
    let performanceID: UUID
    let sessionId: String
    let turnID: UUID
    let toolCallId: String
    let kind: AmadeusPerformKind
    let segments: [AmadeusPerformSegment]
    let webGeneration: UInt64
    let alreadyHasVisibleTextInHop: Bool

    init(
        performanceID: UUID = UUID(),
        sessionId: String,
        turnID: UUID,
        toolCallId: String,
        kind: AmadeusPerformKind,
        segments: [AmadeusPerformSegment],
        webGeneration: UInt64 = 0,
        alreadyHasVisibleTextInHop: Bool = false
    ) {
        self.performanceID = performanceID
        self.sessionId = sessionId
        self.turnID = turnID
        self.toolCallId = toolCallId
        self.kind = kind
        self.segments = segments
        self.webGeneration = webGeneration
        self.alreadyHasVisibleTextInHop = alreadyHasVisibleTextInHop
    }
}

enum AmadeusPerformDispatchOutcome: Equatable, Sendable {
    case acceptedImmediate
    case acceptedQueued(droppedPendingCount: Int)
    case busySkipped(reason: String)

    var toolStatusString: String {
        switch self {
        case .acceptedImmediate: return "accepted"
        case .acceptedQueued: return "accepted_queued"
        case .busySkipped: return "busy_skipped"
        }
    }
}

struct AmadeusSynthesizedChunk: Sendable {
    let chunkIndex: Int
    let samples: [Float]
    let sampleRate: Int
    let sampleCount: Int
    let envelopeHz: Double
    let mouth: [Float]
}

struct AmadeusClockAnchorSnapshot: Sendable {
    let utteranceID: UUID
    let playedSamples: Int64
    let scheduledSamples: Int64
    let outputLatencySeconds: Double
    let isPlaying: Bool
    let isStarved: Bool
}

struct AmadeusSegmentTelemetryRecord: Equatable, Sendable {
    let fromPerformanceID: UUID
    let fromSegmentIndex: Int
    let toPerformanceID: UUID
    let toSegmentIndex: Int
    let synthesisStartedMs: Double
    let firstChunkReadyMs: Double
    let previousPlaybackEndedMs: Double
    let playbackStartedMs: Double
    let overlapMs: Double
    let interSegmentGapMs: Double
    let intentionalPauseMs: Double
}

// MARK: - Cooperative Cancellation Token

final class AmadeusCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [UUID: @Sendable () -> Void] = [:]

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        let toRun: [@Sendable () -> Void]
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        toRun = Array(handlers.values)
        handlers.removeAll()
        lock.unlock()
        for handler in toRun {
            handler()
        }
    }

    @discardableResult
    func addCancellationHandler(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        var invokeImmediately = false
        lock.lock()
        if cancelled {
            invokeImmediately = true
        } else {
            handlers[id] = handler
        }
        lock.unlock()
        if invokeImmediately {
            handler()
        }
        return id
    }

    func removeCancellationHandler(_ id: UUID) {
        lock.lock()
        handlers.removeValue(forKey: id)
        lock.unlock()
    }

    func throwIfCancelled() throws {
        if isCancelled {
            throw CancellationError()
        }
    }
}

struct AmadeusSynthesisMetrics: Equatable, Sendable {
    let lazyLoadMs: Double
    let gptMs: Double
    let sovitsMs: Double
    let firstChunkTTFAMs: Double
    let totalSynthMs: Double
    let prefillBuckets: [Int]
    let sovitsBuckets: [Int]

    static let empty = AmadeusSynthesisMetrics(
        lazyLoadMs: 0,
        gptMs: 0,
        sovitsMs: 0,
        firstChunkTTFAMs: 0,
        totalSynthMs: 0,
        prefillBuckets: [],
        sovitsBuckets: []
    )

    var diagnosticSummary: String {
        let pStr = prefillBuckets.map { "p\($0)" }.joined(separator: ",")
        let sStr = sovitsBuckets.map { "s\($0)" }.joined(separator: ",")
        let bucketsStr = [pStr, sStr].filter { !$0.isEmpty }.joined(separator: "/")
        return String(
            format: "synth ok ttfa=%.0fms lazy=%.0fms gpt=%.0fms sovits=%.0fms total=%.0fms buckets=%@",
            firstChunkTTFAMs,
            lazyLoadMs,
            gptMs,
            sovitsMs,
            totalSynthMs,
            bucketsStr.isEmpty ? "none" : bucketsStr
        )
    }
}

// MARK: - Interfaces for Production & Deterministic Tests

protocol AmadeusSynthesisWorkerInterface: AnyObject, Sendable {
    func startSynthesis(
        utteranceID: UUID,
        rawText: String,
        emotion: AmadeusEmotion,
        token: AmadeusCancelToken,
        onSynthesisStarted: (@Sendable () -> Void)?,
        onChunkReady: @escaping @Sendable (AmadeusSynthesizedChunk) throws -> Void,
        completion: @escaping @Sendable (Result<AmadeusSynthesisMetrics, Error>) -> Void
    )
}

@MainActor
protocol AmadeusAudioPlayerInterface: AnyObject {
    var isBusy: Bool { get }
    var totalScheduledFrames: Int64 { get }
    var onFirstChunkBuffered: (@Sendable (UUID) -> Void)? { get set }
    var onPlaybackStarted: (@Sendable (UUID) -> Void)? { get set }
    var onStarvationChanged: (@Sendable (UUID, Bool, Int) -> Void)? { get set }
    var onPlaybackCompleted: (@Sendable (UUID) -> Void)? { get set }
    var onMouthCloseRequired: (@Sendable (UUID) -> Void)? { get set }

    func startUtterance(_ utteranceID: UUID, cancellationToken: AmadeusCancelToken?, startPaused: Bool)
    func enqueueChunk(
        utteranceID: UUID,
        chunkIndex: Int,
        samples: [Float],
        cancellationToken: AmadeusCancelToken?,
        onPlayedBack: (@Sendable () -> Void)?
    ) throws
    func markProducerFinished(utteranceID: UUID)
    func pause()
    func resume()
    func stop()
    func currentClockAnchor() -> AmadeusClockAnchorSnapshot?
}

@MainActor
protocol AmadeusLive2DInterface: AnyObject {
    var webGeneration: UInt64 { get }
    func applyPerformanceCue(expression: String?, motionGroup: String?, expectedGeneration: UInt64?)
    func resetExpression()
    func resetMotionToNormal(expectedGeneration: UInt64?)
    func startLipSync(utteranceID: UUID, expectedGeneration: UInt64?)
    func pushLipSyncChunk(
        utteranceID: UUID,
        chunkIndex: Int,
        startSample: Int64,
        sampleRate: Int,
        sampleCount: Int,
        envelopeHz: Double,
        mouth: [Float],
        expectedGeneration: UInt64?
    )
    func updateLipSyncAnchor(_ anchor: AmadeusClockAnchorSnapshot, expectedGeneration: UInt64?)
    func stopLipSync(utteranceID: UUID?)
}

@MainActor
protocol AmadeusAudioSessionInterface: AnyObject {
    var isCapturing: Bool { get }
    func beginReplyTTS()
    func endReplyTTS()
}

// MARK: - Revocable Bounded Chunk Queue (Tier-2 Backpressure & Thread-Safe FIFO)

/// Thread-safe bounded chunk FIFO shared between the background `SerialSynthesisWorker`
/// and the `@MainActor` `AmadeusPerformanceScheduler`.
///
/// Uncommitted pre-synthesized chunks sit here under a strict sample cap; exceeding the cap
/// blocks `inferenceQueue` cleanly via `NSCondition`, and `revoke()` wakes any waiting producer
/// immediately so stop/replacement never deadlocks.
final class RevocableChunkQueue: @unchecked Sendable {
    static let defaultSampleRate: Int = 32_000
    static let defaultMaxBufferedSeconds: Int = 10

    private let condition = NSCondition()
    private let maxBufferedSamples: Int
    private let maxBufferedChunks: Int

    private var chunks: [AmadeusSynthesizedChunk] = []
    private var bufferedSamples: Int = 0
    private var everPushedChunk = false
    private var revoked = false
    private var finished = false
    private var committed = false

    init(
        maxBufferedSamples: Int = RevocableChunkQueue.defaultSampleRate * RevocableChunkQueue.defaultMaxBufferedSeconds,
        maxBufferedChunks: Int = 24
    ) {
        self.maxBufferedSamples = max(1, maxBufferedSamples)
        self.maxBufferedChunks = max(1, maxBufferedChunks)
    }

    convenience init(
        sampleRate: Int,
        maxBufferedSeconds: Int = RevocableChunkQueue.defaultMaxBufferedSeconds,
        maxBufferedChunks: Int = 24
    ) {
        let effectiveRate = sampleRate > 0 ? sampleRate : Self.defaultSampleRate
        let effectiveSeconds = max(1, maxBufferedSeconds)
        self.init(
            maxBufferedSamples: effectiveRate * effectiveSeconds,
            maxBufferedChunks: maxBufferedChunks
        )
    }

    var isRevoked: Bool {
        condition.lock()
        defer { condition.unlock() }
        return revoked
    }

    var hasPendingChunks: Bool {
        condition.lock()
        defer { condition.unlock() }
        return !revoked && !chunks.isEmpty
    }

    var firstChunkReady: Bool {
        condition.lock()
        defer { condition.unlock() }
        return !revoked && everPushedChunk
    }

    func peekFirstChunkMetadata() -> (sampleRate: Int, envelopeHz: Double)? {
        condition.lock()
        defer { condition.unlock() }
        guard !revoked, let first = chunks.first else { return nil }
        return (first.sampleRate, first.envelopeHz)
    }

    func push(_ chunk: AmadeusSynthesizedChunk, token: AmadeusCancelToken) throws {
        if token.isCancelled {
            throw CancellationError()
        }

        // Register wakeup observer BEFORE acquiring `condition.lock()` and remove it in outer `defer`
        // (which runs AFTER `condition.unlock()` due to LIFO defer order) — zero lock-order inversion,
        // and guarantees `token.cancel()` alone wakes a backpressure-blocked producer even without `revoke()`.
        let observerID = token.addCancellationHandler { [weak self] in
            guard let self else { return }
            self.condition.lock()
            self.condition.broadcast()
            self.condition.unlock()
        }
        defer {
            token.removeCancellationHandler(observerID)
        }

        condition.lock()
        defer { condition.unlock() }

        while !revoked && !token.isCancelled
            && (bufferedSamples >= maxBufferedSamples || chunks.count >= maxBufferedChunks) {
            condition.wait()
        }

        if revoked || token.isCancelled {
            throw CancellationError()
        }

        chunks.append(chunk)
        everPushedChunk = true
        bufferedSamples += chunk.sampleCount
        condition.broadcast()
    }

    func markCommitted() {
        condition.lock()
        committed = true
        condition.broadcast()
        condition.unlock()
    }

    func markFinished() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    func drain(limit: Int = Int.max) -> (chunks: [AmadeusSynthesizedChunk], isFinished: Bool, isRevoked: Bool) {
        condition.lock()
        defer { condition.unlock() }
        guard !revoked else {
            chunks.removeAll()
            bufferedSamples = 0
            return ([], finished, true)
        }
        guard !chunks.isEmpty else {
            return ([], finished, false)
        }
        let takeCount = min(limit, chunks.count)
        let taken = Array(chunks.prefix(takeCount))
        chunks.removeFirst(takeCount)
        let removedSamples = taken.reduce(0) { $0 + $1.sampleCount }
        bufferedSamples = max(0, bufferedSamples - removedSamples)
        condition.broadcast()
        return (taken, finished && chunks.isEmpty, false)
    }

    func revoke() {
        condition.lock()
        revoked = true
        chunks.removeAll()
        bufferedSamples = 0
        condition.broadcast()
        condition.unlock()
    }
}

// MARK: - Scheduler

/// Coordinates `PerformLock`, one pending performance slot, 2-tier revocable/committed audio buffering,
/// sample-accurate segment transitions, `TurnCurtainBarrier` synchronization, invalidation fences,
/// and Section 7.4 structured latency/overlap telemetry.
@MainActor
final class AmadeusPerformanceScheduler {
    nonisolated static let defaultPlayerQueueAheadLimit = 4
    nonisolated static let defaultMinInterSegmentGapMs: Double = 300.0
    nonisolated static let defaultPostPerformIdleResetDelayMs: Double = 2_000.0

    private struct IndexedPerformSegment: Sendable {
        let origin: CandidateSegmentState.Origin
        let performanceID: UUID
        let sessionId: String
        let turnID: UUID
        let kind: AmadeusPerformKind
        let segmentIndex: Int
        let segment: AmadeusPerformSegment
        let webGeneration: UInt64
    }

    private struct ActiveSegmentState {
        let performanceID: UUID
        let sessionId: String
        let turnID: UUID
        let kind: AmadeusPerformKind
        let segmentIndex: Int
        let segment: AmadeusPerformSegment
        let webGeneration: UInt64
        let synthToken: AmadeusCancelToken
        let chunkQueue: RevocableChunkQueue
        var synthCompleted: Bool
        var firstChunkQueuedToPlayer: Bool
        var lastPushedChunkIndex: Int?
        var boundaryRecorded: Bool = false
        var cueApplied: Bool
        var barrier: TurnCurtainBarrier?
        var bufferedEnvelopesWhileArmed: [AmadeusSynthesizedChunk]
        var startedPlaybackMs: Double
        var synthesisStartedMs: Double
        var firstChunkReadyMs: Double?
    }

    private struct CandidateSegmentState {
        enum Origin: Equatable, Sendable {
            case activeContinuation
            case pendingPerformance(UUID)
        }

        let origin: Origin
        let performanceID: UUID
        let sessionId: String
        let turnID: UUID
        let kind: AmadeusPerformKind
        let segmentIndex: Int
        let segment: AmadeusPerformSegment
        let webGeneration: UInt64
        let token: AmadeusCancelToken
        let chunkQueue: RevocableChunkQueue
        var synthesisStartedMs: Double
        var firstChunkReadyMs: Double?
        var synthCompleted: Bool
        var synthError: Error?
        var committedToPlayer: Bool
        var firstPlayerChunkIndex: Int?
        var lastPlayerChunkIndex: Int?
        var segmentBaseSampleOffset: Int64 = 0
    }

    private struct BoundaryTarget {
        let endChunkIndex: Int
        let performanceID: UUID
        let segmentIndex: Int
        let isFinalSegmentOfQueueHint: Bool
    }

    private struct QueuedSegmentStart {
        let firstChunkIndex: Int
        let performanceID: UUID
        let sessionId: String
        let turnID: UUID
        let kind: AmadeusPerformKind
        let segmentIndex: Int
        let segment: AmadeusPerformSegment
        let webGeneration: UInt64
        let token: AmadeusCancelToken
        let chunkQueue: RevocableChunkQueue
        let synthesisStartedMs: Double
        let firstChunkReadyMs: Double
        let intentionalPauseMs: Double
        let wasLateGap: Bool
        let explicitPreviousEndedMs: Double?
        var synthCompleted: Bool
        var lastChunkIndex: Int?
    }

    private struct StreamSession {
        /// Stable identity across player utterance rotations within one continuous `StreamSession`.
        let sessionToken: UUID = UUID()
        var streamID: UUID
        var playerCancelToken: AmadeusCancelToken
        var ownerSessionId: String
        var active: ActiveSegmentState
        /// Single owner for unprocessed continuation segments across active multi-segment beats
        /// and queued multi-segment performances, each carrying its immutable original `segmentIndex`.
        var unstartedContinuationSegments: ArraySlice<IndexedPerformSegment> = []
        var pending: AmadeusPerformRequest?
        var candidate: CandidateSegmentState?
        var unplayedPlayerChunks: Int = 0
        var nextPlayerChunkIndex: Int = 0
        var cumulativeScheduledSamples: Int64 = 0
        var queuedBoundaries: [BoundaryTarget] = []
        var queuedNextStarts: [Int: QueuedSegmentStart] = [:]
        var silencePadChunkIndices: Set<Int> = []
        var waitingForLateSegmentSinceMs: Double?
        var lastSegmentPlaybackEndedMs: Double?
        var highestPlayedChunkIndex: Int?
        var lastChunkPlayedAtMs: Double?
        var producerFinishedMarked: Bool = false
        var lipSyncStartedForCurrentStream: Bool = false
    }

    private let worker: any AmadeusSynthesisWorkerInterface
    private let player: any AmadeusAudioPlayerInterface
    private let live2D: any AmadeusLive2DInterface
    private let audioSession: any AmadeusAudioSessionInterface
    private let nowMsProvider: @MainActor () -> Double
    private let outputLatencyProvider: @MainActor () -> TimeInterval
    private let barrierSynthesisTimeout: TimeInterval
    private let playerQueueAheadLimit: Int
    private let minInterSegmentGapMs: Double
    private let postPerformIdleResetDelayMs: Double

    var multiSegmentQueueEnabled: Bool = true
    var disableBarrierTimeout: Bool = false
    var onStateChanged: (@MainActor (Bool, String?) -> Void)?
    var onDiagnostic: (@MainActor (String) -> Void)?
    var onNotice: (@MainActor (String) -> Void)?

    private(set) var isBusy: Bool = false
    private(set) var telemetryRecords: [AmadeusSegmentTelemetryRecord] = []
    private(set) var activeSampleRate: Int = RevocableChunkQueue.defaultSampleRate

    private var stream: StreamSession?
    private var schedulerGeneration: UInt64 = 0
    private var ownsAudioSessionIntent: Bool = false
    private var anchorPollTask: Task<Void, Never>?
    private var postPerformResetTask: Task<Void, Never>?

    init(
        worker: any AmadeusSynthesisWorkerInterface,
        player: any AmadeusAudioPlayerInterface,
        live2D: any AmadeusLive2DInterface,
        audioSession: any AmadeusAudioSessionInterface,
        playerQueueAheadLimit: Int = AmadeusPerformanceScheduler.defaultPlayerQueueAheadLimit,
        barrierSynthesisTimeout: TimeInterval = TurnCurtainBarrier.defaultSynthesisTimeout,
        minInterSegmentGapMs: Double = AmadeusPerformanceScheduler.defaultMinInterSegmentGapMs,
        postPerformIdleResetDelayMs: Double = AmadeusPerformanceScheduler.defaultPostPerformIdleResetDelayMs,
        outputLatencyProvider: (@MainActor () -> TimeInterval)? = nil,
        nowMsProvider: @escaping @MainActor () -> Double = {
            Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
        }
    ) {
        self.worker = worker
        self.player = player
        self.live2D = live2D
        self.audioSession = audioSession
        self.playerQueueAheadLimit = max(1, playerQueueAheadLimit)
        self.barrierSynthesisTimeout = barrierSynthesisTimeout
        self.minInterSegmentGapMs = max(0, minInterSegmentGapMs)
        self.postPerformIdleResetDelayMs = max(0, postPerformIdleResetDelayMs)
        self.outputLatencyProvider = outputLatencyProvider ?? { 0 }
        self.nowMsProvider = nowMsProvider

        wirePlayerCallbacks()
    }

    deinit {
        anchorPollTask?.cancel()
        postPerformResetTask?.cancel()
    }

    var currentOwnerSessionId: String? {
        stream?.ownerSessionId
    }

    var activeTurnCurtainBarrier: TurnCurtainBarrier? {
        stream?.active.barrier
    }

    func updateSampleRate(_ sampleRate: Int) {
        guard sampleRate > 0 else { return }
        activeSampleRate = sampleRate
    }

    // MARK: - Public Control API

    /// Submit a parsed `amadeus_perform` request.
    ///
    /// Returns `.acceptedImmediate` (with an armed `TurnCurtainBarrier` iff `kind == .final`) when idle,
    /// `.acceptedQueued` when placed into the pending slot behind active playback (`multiSegmentQueueEnabled`),
    /// or `.busySkipped` when voice input is capturing or queuing is disabled / disallowed.
    func submit(
        _ request: AmadeusPerformRequest,
        noticeHandler: (@MainActor (String) -> Void)? = nil
    ) -> (outcome: AmadeusPerformDispatchOutcome, barrier: TurnCurtainBarrier?) {
        if audioSession.isCapturing {
            emitDiagnostic("submit skipped (mic capture active) kind=\(request.kind.rawValue)")
            return (.busySkipped(reason: "mic_capturing"), nil)
        }
        guard !request.segments.isEmpty else {
            return (.busySkipped(reason: "empty_segments"), nil)
        }

        if let noticeHandler {
            self.onNotice = noticeHandler
        }

        if var current = stream {
            // Single-shot mode (`multiSegmentQueueEnabled == false`) strictly enforces Rule #6 busy degradation.
            guard multiSegmentQueueEnabled else {
                emitDiagnostic("submit busy_skipped (single-shot lock held)")
                return (.busySkipped(reason: "perform_lock_busy"), nil)
            }

            // Check active, pending, candidate, and already-committed queuedNextStarts before
            // accepting or revoking tails so an in-flight `final` is never displaced.
            if request.kind == .progress {
                if hasInFlightFinal(in: current, matchingTurnID: nil) {
                    emitDiagnostic("submit busy_skipped (final already in flight)")
                    return (.busySkipped(reason: "final_in_flight"), nil)
                }
            } else {
                if hasInFlightFinal(in: current, matchingTurnID: request.turnID) {
                    emitDiagnostic("submit busy_skipped (same-turn final already in flight)")
                    return (.busySkipped(reason: "same_turn_final_in_flight"), nil)
                }
            }

            // Revoke any uncommitted tail of the active performance & supersede prior pending slot.
            var dropped = 0
            if current.pending != nil {
                dropped += 1
            } else if let cand = current.candidate, !cand.committedToPlayer,
                      case .pendingPerformance = cand.origin {
                dropped += 1
            } else if current.unstartedContinuationSegments.contains(where: {
                if case .pendingPerformance = $0.origin { return true }
                return false
            }) {
                dropped += 1
            }
            revokeUncommittedTailsLocked(in: &current, reason: "replaced_by_\(request.kind.rawValue)")
            cancelPostPerformResetTask()
            current.pending = request
            current.ownerSessionId = request.sessionId
            if current.producerFinishedMarked {
                // Race #1 fix: A's final chunk already played and closed `oldStreamID` on the player,
                // with `onPlaybackCompleted(oldStreamID)` still in flight. Rotate onto a fresh player
                // utterance BEFORE starting B's synthesis so B never targets the closed utterance and
                // A's late completion callback cleanly ignores the rotated stream.
                reopenPlayerUtteranceForContinuation(in: &current)
            }
            stream = current
            emitDiagnostic("queued \(request.kind.rawValue) segments=\(request.segments.count) droppedPending=\(dropped)")
            scheduleCandidateSynthesisIfIdle()
            return (.acceptedQueued(droppedPendingCount: dropped), nil)
        }

        // Idle -> acquire PerformLock immediately!
        return startFreshStream(with: request)
    }

    /// Section 7.2 Soft Invalidation when the user sends a new prompt (`S_N+1`).
    ///
    /// Keeps the active committed sentence finishing smoothly without clipping mid-word, while immediately
    /// invalidating any pending slot and revocable Tier-2 pre-synthesized segments from older turns.
    func onNewUserTurnStarted(sessionId: String?, turnID: UUID) {
        guard var current = stream else { return }
        if let sessionId, current.ownerSessionId != sessionId {
            // Different session: handled by session switch / hard stop if visible changes.
            return
        }

        // If an older turn never opened its armed barrier (safety check), cancel it cleanly.
        if current.active.turnID != turnID,
           let barrier = current.active.barrier,
           barrier.state == .armed {
            stopAll(reason: "new_turn_while_old_barrier_armed")
            return
        }

        var changed = false
        if let pending = current.pending, pending.turnID != turnID {
            current.pending = nil
            changed = true
        }
        let prevUnstartedCount = current.unstartedContinuationSegments.count
        current.unstartedContinuationSegments.removeAll { $0.turnID != turnID }
        if current.unstartedContinuationSegments.count != prevUnstartedCount {
            changed = true
        }
        if let cand = current.candidate, cand.turnID != turnID, !cand.committedToPlayer {
            cand.token.cancel()
            cand.chunkQueue.revoke()
            current.candidate = nil
            changed = true
        }

        if changed {
            stream = current
            emitDiagnostic("soft invalidation on new turn=\(turnID.uuidString.prefix(8))")
            checkIfWaitingStreamNowEmpty()
        }
    }

    /// Hard stop only if owned by `sessionId`.
    func stopIfOwnedBy(sessionId: String?, reason: String) {
        guard let sessionId, let current = stream, current.ownerSessionId == sessionId else { return }
        stopAll(reason: reason)
    }

    /// Immediately tear down active + pending performances, cancel workers, stop audio, reset Live2D mouth,
    /// and release `AudioSessionCoordinator` + `PerformLock`. Idempotent across all racing states.
    func stopAll(reason: String) {
        anchorPollTask?.cancel()
        anchorPollTask = nil
        cancelPostPerformResetTask()

        schedulerGeneration &+= 1
        let existing = stream
        stream = nil

        if let existing {
            existing.playerCancelToken.cancel()
            existing.active.synthToken.cancel()
            existing.active.chunkQueue.revoke()
            if let barrier = existing.active.barrier, barrier.state == .armed {
                barrier.cancel()
            }
            if let cand = existing.candidate {
                cand.token.cancel()
                cand.chunkQueue.revoke()
            }
        }

        player.stop()
        live2D.stopLipSync(utteranceID: existing?.streamID)
        live2D.resetExpression()
        releaseAudioSessionIfOwned()
        updateBusyState(false, note: "停止（\(reason)）")
        emitDiagnostic("stopAll reason=\(reason)")
    }

    // MARK: - Fresh Stream Acquisition

    private func startFreshStream(
        with request: AmadeusPerformRequest
    ) -> (outcome: AmadeusPerformDispatchOutcome, barrier: TurnCurtainBarrier?) {
        cancelPostPerformResetTask()
        schedulerGeneration &+= 1
        let generation = schedulerGeneration

        let firstSegment = request.segments[0]
        let remaining = request.segments.dropFirst()
        let streamID = UUID()
        let playerCancel = AmadeusCancelToken()
        let synthToken = AmadeusCancelToken()
        let queue = RevocableChunkQueue(sampleRate: activeSampleRate)

        ownsAudioSessionIntent = true
        audioSession.beginReplyTTS()

        let startPaused = (request.kind == .final)
        player.startUtterance(streamID, cancellationToken: playerCancel, startPaused: startPaused)

        var barrier: TurnCurtainBarrier?
        if request.kind == .final {
            let effectiveTimeout: TimeInterval = disableBarrierTimeout ? 0 : barrierSynthesisTimeout
            barrier = TurnCurtainBarrier(
                turnID: request.turnID,
                synthesisTimeout: effectiveTimeout,
                alreadyHasVisibleText: request.alreadyHasVisibleTextInHop,
                outputLatencyProvider: outputLatencyProvider,
                onStartAudioPlayback: { [weak self] in
                    self?.handleBarrierStartAudioPlayback(streamID: streamID, generation: generation)
                },
                onOpen: { [weak self] in
                    self?.handleBarrierOpened(streamID: streamID, generation: generation)
                },
                onFailOrTimeout: { [weak self] reason in
                    self?.handleBarrierFailedOrTimedOut(streamID: streamID, generation: generation, reason: reason)
                },
                onCancel: { [weak self] in
                    self?.handleBarrierCancelled(streamID: streamID, generation: generation)
                }
            )
            // Timeout watchdog is NOT started at queue submission time; it arms inside
            // `handleActiveSynthesisStarted` only after ahead-of-line preload/warmup finishes.
        }

        let nowMs = nowMsProvider()
        let activeState = ActiveSegmentState(
            performanceID: request.performanceID,
            sessionId: request.sessionId,
            turnID: request.turnID,
            kind: request.kind,
            segmentIndex: 0,
            segment: firstSegment,
            webGeneration: request.webGeneration,
            synthToken: synthToken,
            chunkQueue: queue,
            synthCompleted: false,
            firstChunkQueuedToPlayer: false,
            lastPushedChunkIndex: nil,
            cueApplied: false,
            barrier: barrier,
            bufferedEnvelopesWhileArmed: [],
            startedPlaybackMs: nowMs,
            synthesisStartedMs: nowMs,
            firstChunkReadyMs: nil
        )

        let continuationSegments: [IndexedPerformSegment] = remaining.enumerated().map { offset, seg in
            IndexedPerformSegment(
                origin: .activeContinuation,
                performanceID: request.performanceID,
                sessionId: request.sessionId,
                turnID: request.turnID,
                kind: request.kind,
                segmentIndex: offset + 1,
                segment: seg,
                webGeneration: request.webGeneration
            )
        }

        stream = StreamSession(
            streamID: streamID,
            playerCancelToken: playerCancel,
            ownerSessionId: request.sessionId,
            active: activeState,
            unstartedContinuationSegments: continuationSegments[...],
            pending: nil,
            candidate: nil
        )

        updateBusyState(true, note: "正在合成（\(request.kind.rawValue)）")
        emitDiagnostic("startImmediate kind=\(request.kind.rawValue) segs=\(request.segments.count) paused=\(startPaused)")

        let workerSynthID = UUID()
        worker.startSynthesis(
            utteranceID: workerSynthID,
            rawText: firstSegment.summary,
            emotion: firstSegment.emotion,
            token: synthToken,
            onSynthesisStarted: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleActiveSynthesisStarted(
                        streamID: streamID,
                        generation: generation,
                        synthToken: synthToken
                    )
                }
            },
            onChunkReady: { [weak self] chunk in
                try queue.push(chunk, token: synthToken)
                Task { @MainActor [weak self] in
                    self?.drainActiveSegmentQueue(
                        streamID: streamID,
                        generation: generation,
                        expectedSynthToken: synthToken
                    )
                }
            },
            completion: { [weak self] result in
                queue.markFinished()
                Task { @MainActor [weak self] in
                    self?.handleActiveSynthesisCompleted(
                        streamID: streamID,
                        generation: generation,
                        synthToken: synthToken,
                        result: result
                    )
                }
            }
        )

        return (.acceptedImmediate, barrier)
    }

    // MARK: - Active Segment Draining & Barrier Rendezvous

    private func drainActiveSegmentQueue(
        streamID: UUID,
        generation: UInt64,
        expectedSynthToken: AmadeusCancelToken? = nil
    ) {
        guard schedulerGeneration == generation, var current = stream, current.streamID == streamID else { return }
        if let expectedSynthToken, current.active.synthToken !== expectedSynthToken { return }
        if let cand = current.candidate,
           cand.performanceID == current.active.performanceID,
           cand.segmentIndex == current.active.segmentIndex {
            // Active was promoted from this committed candidate while its queue/synthesis
            // is still managed by `drainCommittedCandidateIfNeeded`; avoid double-draining.
            return
        }
        guard current.active.chunkQueue.hasPendingChunks else {
            if current.active.synthCompleted, let endIdx = current.active.lastPushedChunkIndex {
                recordBoundaryHintIfNeeded(in: &current, endChunkIndex: endIdx)
                stream = current
            }
            tryCommitCandidateOrFinishIfNeeded()
            return
        }

        let availableRoom = max(0, playerQueueAheadLimit - current.unplayedPlayerChunks)
        guard availableRoom > 0 else { return }

        let drained = current.active.chunkQueue.drain(limit: availableRoom)
        guard !drained.isRevoked else { return }

        for chunk in drained.chunks {
            let playerChunkIdx = current.nextPlayerChunkIndex
            let startSample = current.cumulativeScheduledSamples
            let isFirstChunk = !current.active.firstChunkQueuedToPlayer

            do {
                try player.enqueueChunk(
                    utteranceID: streamID,
                    chunkIndex: playerChunkIdx,
                    samples: chunk.samples,
                    cancellationToken: current.playerCancelToken,
                    onPlayedBack: { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.handlePlayerChunkPlayedBack(
                                streamID: streamID,
                                chunkIndex: playerChunkIdx,
                                generation: generation
                            )
                        }
                    }
                )
            } catch {
                if error is CancellationError || current.playerCancelToken.isCancelled || schedulerGeneration != generation {
                    if schedulerGeneration == generation, stream?.streamID == streamID {
                        stream = current
                    }
                    return
                }
                perfLogger.error("[Perf] active player.enqueueChunk failed: \(error)")
                emitDiagnostic("player enqueueChunk error: \(error.localizedDescription)")
                stream = current
                if let barrier = current.active.barrier, barrier.state == .armed {
                    barrier.markFailedOrTimedOut(reason: "音频播放启动失败：\(error.localizedDescription)")
                } else {
                    onNotice?("音频播放异常，已降级为纯文本：\(error.localizedDescription)")
                    stopAll(reason: "player_enqueue_failed")
                }
                return
            }

            current.nextPlayerChunkIndex += 1
            current.cumulativeScheduledSamples += Int64(chunk.sampleCount)
            current.unplayedPlayerChunks += 1
            current.active.lastPushedChunkIndex = playerChunkIdx
            current.active.firstChunkQueuedToPlayer = true

            if current.active.firstChunkReadyMs == nil {
                current.active.firstChunkReadyMs = nowMsProvider()
            }

            let rebasedChunk = AmadeusSynthesizedChunk(
                chunkIndex: playerChunkIdx,
                samples: chunk.samples,
                sampleRate: chunk.sampleRate,
                sampleCount: chunk.sampleCount,
                envelopeHz: chunk.envelopeHz,
                mouth: chunk.mouth
            )

            if current.active.barrier?.state == .armed {
                current.active.bufferedEnvelopesWhileArmed.append(rebasedChunk)
            } else {
                ensureLipSyncStarted(in: &current, webGeneration: current.active.webGeneration)
                live2D.pushLipSyncChunk(
                    utteranceID: streamID,
                    chunkIndex: playerChunkIdx,
                    startSample: startSample,
                    sampleRate: rebasedChunk.sampleRate,
                    sampleCount: rebasedChunk.sampleCount,
                    envelopeHz: rebasedChunk.envelopeHz,
                    mouth: rebasedChunk.mouth,
                    expectedGeneration: current.active.webGeneration
                )
            }

            if isFirstChunk && current.active.barrier == nil && !current.active.cueApplied {
                // Progress performance without barrier opens Live2D + anchor loop immediately on Chunk 0.
                current.active.cueApplied = true
                live2D.applyPerformanceCue(
                    expression: current.active.segment.emotion.expressionName,
                    motionGroup: current.active.segment.motion.rawValue,
                    expectedGeneration: current.active.webGeneration
                )
                startAnchorPollingIfNeeded(streamID: streamID, generation: generation)
            }
        }

        if current.active.synthCompleted && !current.active.chunkQueue.hasPendingChunks,
           let endIdx = current.active.lastPushedChunkIndex {
            recordBoundaryHintIfNeeded(in: &current, endChunkIndex: endIdx)
        }

        stream = current
        tryCommitCandidateOrFinishIfNeeded()
    }

    private func handleActiveSynthesisStarted(
        streamID: UUID,
        generation: UInt64,
        synthToken: AmadeusCancelToken
    ) {
        guard schedulerGeneration == generation,
              let current = stream,
              current.streamID == streamID,
              current.active.synthToken === synthToken else { return }
        let queueWaitMs = max(0, Int(nowMsProvider() - current.active.synthesisStartedMs))
        emitDiagnostic("synth started seg[\(current.active.segmentIndex)] queueWaitMs=\(queueWaitMs)")
        if !disableBarrierTimeout {
            current.active.barrier?.startSynthesisTimeoutIfNeeded()
        }
    }

    private func handleActiveSynthesisCompleted(
        streamID: UUID,
        generation: UInt64,
        synthToken: AmadeusCancelToken,
        result: Result<AmadeusSynthesisMetrics, Error>
    ) {
        guard schedulerGeneration == generation,
              var current = stream,
              current.streamID == streamID,
              current.active.synthToken === synthToken else { return }

        // Drain anything already pushed before completion.
        stream = current
        drainActiveSegmentQueue(streamID: streamID, generation: generation, expectedSynthToken: synthToken)
        guard schedulerGeneration == generation,
              let refreshed = stream,
              refreshed.streamID == streamID,
              refreshed.active.synthToken === synthToken else { return }
        current = refreshed

        switch result {
        case .success(let metrics):
            emitDiagnostic("seg[\(current.active.segmentIndex)] \(metrics.diagnosticSummary)")
            perfLogger.info("[Perf] seg[\(current.active.segmentIndex)] \(metrics.diagnosticSummary)")
            current.active.synthCompleted = true
            if !current.active.chunkQueue.hasPendingChunks {
                if let endIdx = current.active.lastPushedChunkIndex {
                    recordBoundaryHintIfNeeded(in: &current, endChunkIndex: endIdx)
                } else {
                    // Edge case: synthesis succeeded with 0 samples -> advance or finalize immediately.
                    if let barrier = current.active.barrier, barrier.state == .armed {
                        barrier.markFailedOrTimedOut(reason: "本地语音合成返回空音频")
                        return
                    }
                    stream = current
                    advanceOrFinishAfterZeroSamples(streamID: streamID, generation: generation)
                    return
                }
            }
            stream = current
            // Active synthesis finished on worker -> worker is now free to pre-synthesize next candidate!
            scheduleCandidateSynthesisIfIdle()
            tryCommitCandidateOrFinishIfNeeded()

        case .failure(let error):
            if error is CancellationError || current.active.synthToken.isCancelled {
                return
            }
            perfLogger.error("[Perf] active synthesis failed: \(error)")
            if let barrier = current.active.barrier, barrier.state == .armed {
                barrier.markFailedOrTimedOut(reason: "本地语音合成异常：\(error.localizedDescription)")
                return
            }
            current.active.synthCompleted = true
            if let endIdx = current.active.lastPushedChunkIndex {
                recordBoundaryHintIfNeeded(in: &current, endChunkIndex: endIdx)
                stream = current
                onNotice?("本地语音合成中断：\(error.localizedDescription)")
                scheduleCandidateSynthesisIfIdle()
                tryCommitCandidateOrFinishIfNeeded()
            } else {
                onNotice?("本地语音合成失败：\(error.localizedDescription)")
                let hasSurvivingWork = current.candidate != nil
                    || !current.unstartedContinuationSegments.isEmpty
                    || current.pending != nil
                if hasSurvivingWork {
                    // Bug #2 fix: keep PerformLock & AudioSession alive and advance directly to the
                    // queued next segment (e.g. `final`) without inserting an artificial silence pad
                    // when zero samples were ever scheduled on this utterance.
                    advanceAfterZeroSampleActiveSegment(in: &current, generation: generation)
                } else {
                    stream = current
                    stopAll(reason: "active_synthesis_error_before_chunk0")
                }
            }
        }
    }

    // MARK: - TurnCurtainBarrier Handlers

    private func handleBarrierStartAudioPlayback(streamID: UUID, generation: UInt64) {
        guard schedulerGeneration == generation, let current = stream, current.streamID == streamID else { return }
        // Start audio hardware pipeline immediately at t=0; Live2D cue + subtitle flush follow
        // after clamped `outputLatency` inside `handleBarrierOpened`.
        player.resume()
        startAnchorPollingIfNeeded(streamID: streamID, generation: generation)
    }

    private func handleBarrierOpened(streamID: UUID, generation: UInt64) {
        guard schedulerGeneration == generation, var current = stream, current.streamID == streamID else { return }
        guard !current.active.cueApplied else { return }
        current.active.cueApplied = true
        current.active.startedPlaybackMs = nowMsProvider()

        let envelopes = current.active.bufferedEnvelopesWhileArmed
        current.active.bufferedEnvelopesWhileArmed.removeAll()
        let webGen = current.active.webGeneration
        current.lipSyncStartedForCurrentStream = true
        stream = current

        live2D.applyPerformanceCue(
            expression: current.active.segment.emotion.expressionName,
            motionGroup: current.active.segment.motion.rawValue,
            expectedGeneration: webGen
        )
        live2D.startLipSync(utteranceID: streamID, expectedGeneration: webGen)

        var sampleCursor: Int64 = 0
        for env in envelopes {
            live2D.pushLipSyncChunk(
                utteranceID: streamID,
                chunkIndex: env.chunkIndex,
                startSample: sampleCursor,
                sampleRate: env.sampleRate,
                sampleCount: env.sampleCount,
                envelopeHz: env.envelopeHz,
                mouth: env.mouth,
                expectedGeneration: webGen
            )
            sampleCursor += Int64(env.sampleCount)
        }
        if let anchor = player.currentClockAnchor() {
            live2D.updateLipSyncAnchor(anchor, expectedGeneration: webGen)
        }
        startAnchorPollingIfNeeded(streamID: streamID, generation: generation)
        updateBusyState(true, note: "正在播报（已同步开闸）")
        emitDiagnostic("barrier opened stream=\(streamID.uuidString.prefix(8)) envelopes=\(envelopes.count)")
        tryCommitCandidateOrFinishIfNeeded()
    }

    private func handleBarrierFailedOrTimedOut(streamID: UUID, generation: UInt64, reason: String) {
        guard schedulerGeneration == generation, let current = stream, current.streamID == streamID else { return }
        // Strict Rule #5: raise notice, NEVER dispatch Live2D cue, cancel audio, release PerformLock!
        onNotice?(reason)
        if current.pending == nil && current.unstartedContinuationSegments.isEmpty {
            stopAll(reason: "barrier_failed_or_timeout")
            return
        }
        // Even if queued items existed, a failed/timed-out final turn aborts its own unplayed audio cleanly.
        stopAll(reason: "barrier_failed_or_timeout")
    }

    private func handleBarrierCancelled(streamID: UUID, generation: UInt64) {
        guard schedulerGeneration == generation, let current = stream, current.streamID == streamID else { return }
        stopAll(reason: "barrier_cancelled")
    }

    // MARK: - Tier-2 Candidate Pre-Synthesis & Seamless Promotion

    private func revokeUncommittedTailsLocked(in current: inout StreamSession, reason: String) {
        if !current.unstartedContinuationSegments.isEmpty {
            current.unstartedContinuationSegments.removeAll()
        }
        if let cand = current.candidate, !cand.committedToPlayer {
            cand.token.cancel()
            cand.chunkQueue.revoke()
            current.candidate = nil
            emitDiagnostic("revoked tier2 candidate reason=\(reason)")
        }
    }

    private func popNextCandidateDescriptor(in current: inout StreamSession) -> IndexedPerformSegment? {
        if !current.unstartedContinuationSegments.isEmpty {
            return current.unstartedContinuationSegments.removeFirst()
        }
        if let pending = current.pending {
            current.pending = nil
            let indexed = pending.segments.enumerated().map { idx, seg in
                IndexedPerformSegment(
                    origin: .pendingPerformance(pending.performanceID),
                    performanceID: pending.performanceID,
                    sessionId: pending.sessionId,
                    turnID: pending.turnID,
                    kind: pending.kind,
                    segmentIndex: idx,
                    segment: seg,
                    webGeneration: pending.webGeneration
                )
            }
            guard let first = indexed.first else { return nil }
            if indexed.count > 1 {
                current.unstartedContinuationSegments.append(contentsOf: indexed.dropFirst())
            }
            return first
        }
        return nil
    }

    private func scheduleCandidateSynthesisIfIdle() {
        guard var current = stream else { return }
        guard current.active.synthCompleted else { return }
        guard current.candidate == nil else { return }
        guard let desc = popNextCandidateDescriptor(in: &current) else { return }

        let token = AmadeusCancelToken()
        let queue = RevocableChunkQueue(sampleRate: activeSampleRate)
        let nowMs = nowMsProvider()
        let candState = CandidateSegmentState(
            origin: desc.origin,
            performanceID: desc.performanceID,
            sessionId: desc.sessionId,
            turnID: desc.turnID,
            kind: desc.kind,
            segmentIndex: desc.segmentIndex,
            segment: desc.segment,
            webGeneration: desc.webGeneration,
            token: token,
            chunkQueue: queue,
            synthesisStartedMs: nowMs,
            firstChunkReadyMs: nil,
            synthCompleted: false,
            synthError: nil,
            committedToPlayer: false
        )
        current.candidate = candState
        let generation = schedulerGeneration
        let sessionToken = current.sessionToken
        let candPerfID = desc.performanceID
        let candSegIdx = desc.segmentIndex
        stream = current

        emitDiagnostic("B_synthesis_started perf=\(candPerfID.uuidString.prefix(8)) seg=\(candSegIdx)")

        let workerSynthID = UUID()
        worker.startSynthesis(
            utteranceID: workerSynthID,
            rawText: desc.segment.summary,
            emotion: desc.segment.emotion,
            token: token,
            onSynthesisStarted: nil,
            onChunkReady: { [weak self] chunk in
                try queue.push(chunk, token: token)
                Task { @MainActor [weak self] in
                    self?.handleCandidateChunkReady(
                        sessionToken: sessionToken,
                        generation: generation,
                        performanceID: candPerfID,
                        segmentIndex: candSegIdx
                    )
                }
            },
            completion: { [weak self] result in
                queue.markFinished()
                Task { @MainActor [weak self] in
                    self?.handleCandidateSynthesisCompleted(
                        sessionToken: sessionToken,
                        generation: generation,
                        performanceID: candPerfID,
                        segmentIndex: candSegIdx,
                        result: result
                    )
                }
            }
        )
    }

    private func handleCandidateChunkReady(
        sessionToken: UUID,
        generation: UInt64,
        performanceID: UUID,
        segmentIndex: Int
    ) {
        guard schedulerGeneration == generation, var current = stream, current.sessionToken == sessionToken else { return }
        guard var cand = current.candidate,
              cand.performanceID == performanceID,
              cand.segmentIndex == segmentIndex,
              !cand.token.isCancelled,
              !cand.chunkQueue.isRevoked else { return }

        if cand.firstChunkReadyMs == nil {
            let t = nowMsProvider()
            cand.firstChunkReadyMs = t
            current.candidate = cand
            stream = current
            emitDiagnostic("B_first_chunk_ready perf=\(performanceID.uuidString.prefix(8)) seg=\(segmentIndex)")
        }

        tryCommitCandidateOrFinishIfNeeded()
        if let activeStreamID = stream?.streamID {
            drainCommittedCandidateIfNeeded(streamID: activeStreamID, generation: generation)
        }
    }

    private func handleCandidateSynthesisCompleted(
        sessionToken: UUID,
        generation: UInt64,
        performanceID: UUID,
        segmentIndex: Int,
        result: Result<AmadeusSynthesisMetrics, Error>
    ) {
        guard schedulerGeneration == generation, var current = stream, current.sessionToken == sessionToken else { return }
        guard var cand = current.candidate,
              cand.performanceID == performanceID,
              cand.segmentIndex == segmentIndex,
              !cand.token.isCancelled else { return }

        cand.synthCompleted = true
        switch result {
        case .success(let metrics):
            emitDiagnostic("seg[\(segmentIndex)] \(metrics.diagnosticSummary)")
            perfLogger.info("[Perf] seg[\(segmentIndex)] \(metrics.diagnosticSummary)")
        case .failure(let err):
            if !(err is CancellationError) {
                cand.synthError = err
                perfLogger.error("[Perf] candidate synthesis failed: \(err)")
                onNotice?("后续分段语音合成异常：\(err.localizedDescription)")
            }
        }
        current.candidate = cand
        let activeStreamID = current.streamID
        stream = current

        drainCommittedCandidateIfNeeded(streamID: activeStreamID, generation: generation)
        tryCommitCandidateOrFinishIfNeeded()
        checkIfWaitingStreamNowEmpty()
    }

    private func tryCommitCandidateOrFinishIfNeeded() {
        guard let current = stream else { return }
        let generation = schedulerGeneration
        let streamID = current.streamID

        // Never commit Tier-2 ahead of an armed barrier.
        if current.active.barrier?.state == .armed { return }

        // If candidate exists and is ready to commit:
        if let cand = current.candidate {
            if cand.committedToPlayer {
                drainCommittedCandidateIfNeeded(streamID: streamID, generation: generation)
                return
            }

            // If candidate failed before producing any chunks (or finished with 0 chunks), discard candidate & move on.
            if cand.synthCompleted, !cand.chunkQueue.firstChunkReady {
                var updated = current
                updated.candidate = nil
                stream = updated
                scheduleCandidateSynthesisIfIdle()
                checkIfWaitingStreamNowEmpty()
                return
            }

            let nearTail = current.active.synthCompleted
                && !current.active.chunkQueue.hasPendingChunks
                && (current.unplayedPlayerChunks <= 1 || current.waitingForLateSegmentSinceMs != nil)
            if nearTail && cand.chunkQueue.firstChunkReady {
                commitCandidateIntoPlayer(streamID: streamID, generation: generation)
            }
            return
        }

        // No candidate right now; if active finished playing and nothing else queued, close producer!
        checkIfWaitingStreamNowEmpty()
    }

    private func commitCandidateIntoPlayer(streamID: UUID, generation: UInt64) {
        guard schedulerGeneration == generation, var current = stream, current.streamID == streamID else { return }
        guard var cand = current.candidate, !cand.committedToPlayer else { return }

        let nowMs = nowMsProvider()
        let lateEndedMs = current.waitingForLateSegmentSinceMs
        let wasLateGap = (lateEndedMs != nil)
        let naturalGapMs = lateEndedMs.map { max(0.0, nowMs - $0) } ?? 0.0
        let padMs = max(0.0, minInterSegmentGapMs - naturalGapMs)
        let metadata = cand.chunkQueue.peekFirstChunkMetadata() ?? (sampleRate: activeSampleRate, envelopeHz: 30.0)
        let padSampleCount = padMs > 0 ? Int(((padMs / 1000.0) * Double(metadata.sampleRate)).rounded()) : 0

        if padSampleCount > 0 {
            let padChunkIdx = current.nextPlayerChunkIndex
            let padStartSample = current.cumulativeScheduledSamples
            let padSamples = [Float](repeating: 0.0, count: padSampleCount)
            let padMouthCount = max(1, Int(((padMs / 1000.0) * metadata.envelopeHz).rounded()))
            let padMouth = [Float](repeating: 0.0, count: padMouthCount)

            do {
                try player.enqueueChunk(
                    utteranceID: streamID,
                    chunkIndex: padChunkIdx,
                    samples: padSamples,
                    cancellationToken: current.playerCancelToken,
                    onPlayedBack: { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.handlePlayerChunkPlayedBack(
                                streamID: streamID,
                                chunkIndex: padChunkIdx,
                                generation: generation
                            )
                        }
                    }
                )
            } catch {
                if error is CancellationError || current.playerCancelToken.isCancelled || schedulerGeneration != generation {
                    if schedulerGeneration == generation, stream?.streamID == streamID {
                        stream = current
                    }
                    return
                }
                perfLogger.error("[Perf] silence pad player.enqueueChunk failed: \(error)")
                emitDiagnostic("silence pad enqueueChunk error: \(error.localizedDescription)")
                stream = current
                onNotice?("音频播放异常，已降级为纯文本：\(error.localizedDescription)")
                stopAll(reason: "player_enqueue_failed")
                return
            }

            current.nextPlayerChunkIndex += 1
            current.cumulativeScheduledSamples += Int64(padSampleCount)
            current.unplayedPlayerChunks += 1
            current.silencePadChunkIndices.insert(padChunkIdx)

            ensureLipSyncStarted(in: &current, webGeneration: cand.webGeneration)
            live2D.pushLipSyncChunk(
                utteranceID: streamID,
                chunkIndex: padChunkIdx,
                startSample: padStartSample,
                sampleRate: metadata.sampleRate,
                sampleCount: padSampleCount,
                envelopeHz: metadata.envelopeHz,
                mouth: padMouth,
                expectedGeneration: cand.webGeneration
            )
            emitDiagnostic(String(format: "inserted %.1fms silence pad (%d samples @ %dHz)", padMs, padSampleCount, metadata.sampleRate))
        }

        cand.committedToPlayer = true
        cand.chunkQueue.markCommitted()
        cand.firstPlayerChunkIndex = current.nextPlayerChunkIndex
        cand.segmentBaseSampleOffset = current.cumulativeScheduledSamples

        let startChunkIdx = current.nextPlayerChunkIndex
        let readyAtMs = cand.firstChunkReadyMs ?? nowMs
        let transition = QueuedSegmentStart(
            firstChunkIndex: startChunkIdx,
            performanceID: cand.performanceID,
            sessionId: cand.sessionId,
            turnID: cand.turnID,
            kind: cand.kind,
            segmentIndex: cand.segmentIndex,
            segment: cand.segment,
            webGeneration: cand.webGeneration,
            token: cand.token,
            chunkQueue: cand.chunkQueue,
            synthesisStartedMs: cand.synthesisStartedMs,
            firstChunkReadyMs: readyAtMs,
            intentionalPauseMs: padSampleCount > 0 ? padMs : 0.0,
            wasLateGap: wasLateGap,
            explicitPreviousEndedMs: lateEndedMs,
            synthCompleted: cand.synthCompleted
        )

        current.candidate = cand

        if wasLateGap && padSampleCount == 0 {
            // Full Late B (`elapsedMs >= minInterSegmentGapMs`): promote & start B immediately with zero pad.
            let endedMs = lateEndedMs ?? nowMs
            current.waitingForLateSegmentSinceMs = nil
            stream = current
            promoteQueuedSegmentStart(transition, endedMs: endedMs, lateGap: true)
        } else {
            // Early B or Partial Late B: hold promotion until preceding speech/pad chunk finishes playing.
            current.waitingForLateSegmentSinceMs = nil
            current.queuedNextStarts[startChunkIdx] = transition
            stream = current
        }

        drainCommittedCandidateIfNeeded(streamID: streamID, generation: generation)
    }

    private func drainCommittedCandidateIfNeeded(streamID: UUID, generation: UInt64) {
        guard schedulerGeneration == generation, var current = stream, current.streamID == streamID else { return }
        guard var cand = current.candidate, cand.committedToPlayer else { return }

        let availableRoom = max(0, playerQueueAheadLimit - current.unplayedPlayerChunks)
        if availableRoom > 0 && cand.chunkQueue.hasPendingChunks {
            let drained = cand.chunkQueue.drain(limit: availableRoom)
            guard !drained.isRevoked else { return }

            for chunk in drained.chunks {
                let playerChunkIdx = current.nextPlayerChunkIndex
                let startSample = current.cumulativeScheduledSamples

                do {
                    try player.enqueueChunk(
                        utteranceID: streamID,
                        chunkIndex: playerChunkIdx,
                        samples: chunk.samples,
                        cancellationToken: current.playerCancelToken,
                        onPlayedBack: { [weak self] in
                            Task { @MainActor [weak self] in
                                self?.handlePlayerChunkPlayedBack(
                                    streamID: streamID,
                                    chunkIndex: playerChunkIdx,
                                    generation: generation
                                )
                            }
                        }
                    )
                } catch {
                    if error is CancellationError || current.playerCancelToken.isCancelled || schedulerGeneration != generation {
                        if schedulerGeneration == generation, stream?.streamID == streamID {
                            stream = current
                        }
                        return
                    }
                    perfLogger.error("[Perf] candidate player.enqueueChunk failed: \(error)")
                    emitDiagnostic("candidate enqueueChunk error: \(error.localizedDescription)")
                    stream = current
                    onNotice?("音频播放异常，已降级为纯文本：\(error.localizedDescription)")
                    stopAll(reason: "player_enqueue_failed")
                    return
                }

                current.nextPlayerChunkIndex += 1
                current.cumulativeScheduledSamples += Int64(chunk.sampleCount)
                current.unplayedPlayerChunks += 1
                cand.lastPlayerChunkIndex = playerChunkIdx

                ensureLipSyncStarted(in: &current, webGeneration: cand.webGeneration)
                live2D.pushLipSyncChunk(
                    utteranceID: streamID,
                    chunkIndex: playerChunkIdx,
                    startSample: startSample,
                    sampleRate: chunk.sampleRate,
                    sampleCount: chunk.sampleCount,
                    envelopeHz: chunk.envelopeHz,
                    mouth: chunk.mouth,
                    expectedGeneration: cand.webGeneration
                )
            }
        }

        let finishedDrainingCandidate = cand.synthCompleted && !cand.chunkQueue.hasPendingChunks
        if finishedDrainingCandidate {
            let isAlreadyActive = (current.active.performanceID == cand.performanceID
                && current.active.segmentIndex == cand.segmentIndex)
            if let endIdx = cand.lastPlayerChunkIndex {
                if isAlreadyActive,
                   let highestPlayed = current.highestPlayedChunkIndex,
                   highestPlayed >= endIdx {
                    if !current.active.boundaryRecorded {
                        current.active.boundaryRecorded = true
                        let endedMs = current.lastChunkPlayedAtMs ?? nowMsProvider()
                        current.lastSegmentPlaybackEndedMs = endedMs
                        current.waitingForLateSegmentSinceMs = endedMs
                        emitDiagnostic("A_playback_ended perf=\(cand.performanceID.uuidString.prefix(8)) seg=\(cand.segmentIndex)")
                    }
                } else {
                    current.queuedBoundaries.append(BoundaryTarget(
                        endChunkIndex: endIdx,
                        performanceID: cand.performanceID,
                        segmentIndex: cand.segmentIndex,
                        isFinalSegmentOfQueueHint: false
                    ))
                    if isAlreadyActive {
                        current.active.boundaryRecorded = true
                    }
                }
            }
            // If `cand` already became `active` (promoted on late gap or after pad), sync its `synthCompleted` + `lastPushedChunkIndex`.
            if isAlreadyActive {
                current.active.synthCompleted = true
                current.active.lastPushedChunkIndex = cand.lastPlayerChunkIndex
            } else if var queuedStart = cand.firstPlayerChunkIndex.flatMap({ current.queuedNextStarts[$0] }) {
                queuedStart.synthCompleted = true
                queuedStart.lastChunkIndex = cand.lastPlayerChunkIndex
                current.queuedNextStarts[queuedStart.firstChunkIndex] = queuedStart
            }
            current.candidate = nil
            stream = current
            // Candidate fully pushed to player -> worker can immediately start synthesizing the segment after it!
            promoteNextFromFinishedCandidateOrSchedule(streamID: streamID, generation: generation)
        } else {
            current.candidate = cand
            stream = current
        }
    }

    private func promoteNextFromFinishedCandidateOrSchedule(streamID: UUID, generation: UInt64) {
        guard schedulerGeneration == generation, let current = stream, current.streamID == streamID else { return }
        if !current.unstartedContinuationSegments.isEmpty || current.pending != nil {
            scheduleCandidateSynthesisIfIdle()
        }
    }

    private func promoteQueuedSegmentStart(_ next: QueuedSegmentStart, endedMs: Double, lateGap: Bool) {
        guard var current = stream else { return }
        let startMs = nowMsProvider()
        let overlapMs = lateGap ? 0.0 : max(0.0, endedMs - next.firstChunkReadyMs)
        let padMs = next.intentionalPauseMs
        let gapMs = lateGap ? max(0.0, (startMs - endedMs) - padMs) : 0.0

        let record = AmadeusSegmentTelemetryRecord(
            fromPerformanceID: current.active.performanceID,
            fromSegmentIndex: current.active.segmentIndex,
            toPerformanceID: next.performanceID,
            toSegmentIndex: next.segmentIndex,
            synthesisStartedMs: next.synthesisStartedMs,
            firstChunkReadyMs: next.firstChunkReadyMs,
            previousPlaybackEndedMs: endedMs,
            playbackStartedMs: startMs,
            overlapMs: overlapMs,
            interSegmentGapMs: gapMs,
            intentionalPauseMs: padMs
        )
        telemetryRecords.append(record)

        let diagLine = String(
            format: "seg %d->%d B_synthesis_started=%.1f B_first_chunk_ready=%.1f A_playback_ended=%.1f B_playback_started=%.1f overlap_ms=%.1f inter_segment_gap_ms=%.1f intentional_pause_ms=%.1f",
            current.active.segmentIndex,
            next.segmentIndex,
            next.synthesisStartedMs,
            next.firstChunkReadyMs,
            endedMs,
            startMs,
            overlapMs,
            gapMs,
            padMs
        )
        emitDiagnostic(diagLine)
        perfLogger.info("[Perf] \(diagLine)")

        let newActive = ActiveSegmentState(
            performanceID: next.performanceID,
            sessionId: next.sessionId,
            turnID: next.turnID,
            kind: next.kind,
            segmentIndex: next.segmentIndex,
            segment: next.segment,
            webGeneration: next.webGeneration,
            synthToken: next.token,
            chunkQueue: next.chunkQueue,
            synthCompleted: next.synthCompleted,
            firstChunkQueuedToPlayer: true,
            lastPushedChunkIndex: current.candidate?.lastPlayerChunkIndex ?? next.lastChunkIndex,
            cueApplied: true,
            barrier: nil,
            bufferedEnvelopesWhileArmed: [],
            startedPlaybackMs: startMs,
            synthesisStartedMs: next.synthesisStartedMs,
            firstChunkReadyMs: next.firstChunkReadyMs
        )

        current.active = newActive
        current.ownerSessionId = next.sessionId
        live2D.applyPerformanceCue(
            expression: next.segment.emotion.expressionName,
            motionGroup: next.segment.motion.rawValue,
            expectedGeneration: next.webGeneration
        )
        ensureLipSyncStarted(in: &current, webGeneration: next.webGeneration)
        stream = current
        if let anchor = player.currentClockAnchor() {
            live2D.updateLipSyncAnchor(anchor, expectedGeneration: next.webGeneration)
        }
        startAnchorPollingIfNeeded(streamID: current.streamID, generation: schedulerGeneration)
    }

    // MARK: - Player Callbacks

    private func handlePlayerChunkPlayedBack(streamID: UUID, chunkIndex: Int, generation: UInt64) {
        guard schedulerGeneration == generation, var current = stream, current.streamID == streamID else { return }

        current.unplayedPlayerChunks = max(0, current.unplayedPlayerChunks - 1)
        let callbackNowMs = nowMsProvider()
        if current.highestPlayedChunkIndex.map({ chunkIndex > $0 }) ?? true {
            current.highestPlayedChunkIndex = chunkIndex
            current.lastChunkPlayedAtMs = callbackNowMs
        }

        // Check if this chunk ended the active segment.
        let endedIdx = current.queuedBoundaries.firstIndex {
            $0.endChunkIndex == chunkIndex
                && $0.performanceID == current.active.performanceID
                && $0.segmentIndex == current.active.segmentIndex
        }

        if let endedIdx {
            current.queuedBoundaries.remove(at: endedIdx)
            current.active.boundaryRecorded = true
            let endedMs = callbackNowMs
            current.lastSegmentPlaybackEndedMs = endedMs
            emitDiagnostic("A_playback_ended perf=\(current.active.performanceID.uuidString.prefix(8)) seg=\(current.active.segmentIndex)")

            if let queuedNext = current.queuedNextStarts.removeValue(forKey: chunkIndex + 1) {
                stream = current
                let anchorEndedMs = queuedNext.explicitPreviousEndedMs ?? endedMs
                promoteQueuedSegmentStart(queuedNext, endedMs: anchorEndedMs, lateGap: queuedNext.wasLateGap)
            } else if current.silencePadChunkIndices.contains(chunkIndex + 1) {
                // Silence pad chunk plays immediately after A; defer B promotion until the pad finishes.
                stream = current
            } else {
                // Next segment was not yet committed to player before A finished.
                current.waitingForLateSegmentSinceMs = endedMs
                stream = current
            }
        } else if current.silencePadChunkIndices.remove(chunkIndex) != nil,
                  let queuedNext = current.queuedNextStarts.removeValue(forKey: chunkIndex + 1) {
            let anchorEndedMs = queuedNext.explicitPreviousEndedMs ?? current.lastSegmentPlaybackEndedMs ?? callbackNowMs
            stream = current
            promoteQueuedSegmentStart(queuedNext, endedMs: anchorEndedMs, lateGap: queuedNext.wasLateGap)
        } else {
            stream = current
        }

        // Drain more chunks into player if queue room freed up.
        if let updated = stream {
            let candidateOwnsActive = updated.candidate.map {
                $0.performanceID == updated.active.performanceID && $0.segmentIndex == updated.active.segmentIndex
            } ?? false
            if !candidateOwnsActive,
               !updated.active.synthCompleted || updated.active.chunkQueue.hasPendingChunks {
                drainActiveSegmentQueue(streamID: streamID, generation: generation)
            }
            if stream?.candidate?.committedToPlayer == true {
                drainCommittedCandidateIfNeeded(streamID: streamID, generation: generation)
            }
        }
        tryCommitCandidateOrFinishIfNeeded()
    }

    private func wirePlayerCallbacks() {
        player.onFirstChunkBuffered = { [weak self] utteranceID in
            Task { @MainActor [weak self] in
                guard let self, let current = self.stream, current.streamID == utteranceID else { return }
                current.active.barrier?.markAudioChunk0Buffered()
            }
        }

        player.onPlaybackStarted = { [weak self] utteranceID in
            Task { @MainActor [weak self] in
                guard let self, let current = self.stream, current.streamID == utteranceID else { return }
                self.emitDiagnostic("player onPlaybackStarted stream=\(utteranceID.uuidString.prefix(8))")
            }
        }

        player.onStarvationChanged = { [weak self] utteranceID, isStarved, _ in
            Task { @MainActor [weak self] in
                guard let self, let current = self.stream, current.streamID == utteranceID else { return }
                if let anchor = self.player.currentClockAnchor() {
                    self.live2D.updateLipSyncAnchor(anchor, expectedGeneration: current.active.webGeneration)
                }
                if isStarved {
                    self.emitDiagnostic("player entered inter-segment starvation")
                }
            }
        }

        player.onMouthCloseRequired = { [weak self] utteranceID in
            Task { @MainActor [weak self] in
                guard let self, let current = self.stream, current.streamID == utteranceID else { return }
                if let anchor = self.player.currentClockAnchor() {
                    self.live2D.updateLipSyncAnchor(anchor, expectedGeneration: current.active.webGeneration)
                }
            }
        }

        player.onPlaybackCompleted = { [weak self] utteranceID in
            Task { @MainActor [weak self] in
                self?.handlePlayerPlaybackCompleted(utteranceID: utteranceID)
            }
        }
    }

    private func handlePlayerPlaybackCompleted(utteranceID: UUID) {
        guard var current = stream, current.streamID == utteranceID else {
            // Idempotent guard: already stopped or replaced; never double-end audio session.
            return
        }

        // Race #1 defensive guard: if surviving queued/candidate work exists when the player's
        // utterance completion callback arrives, hand over onto a fresh player utterance instead
        // of clearing `stream` and leaking the candidate's synthesis token.
        let hasSurvivingWork = current.candidate != nil
            || current.pending != nil
            || !current.unstartedContinuationSegments.isEmpty
            || !current.queuedNextStarts.isEmpty
        if hasSurvivingWork {
            reopenPlayerUtteranceForContinuation(in: &current)
            stream = current
            scheduleCandidateSynthesisIfIdle()
            tryCommitCandidateOrFinishIfNeeded()
            return
        }

        let expectedWebGen = current.active.webGeneration
        let capturedGeneration = schedulerGeneration

        // Defensively cancel any remaining synthesis tokens so no worker token can ever leak.
        current.active.synthToken.cancel()
        current.candidate?.token.cancel()

        anchorPollTask?.cancel()
        anchorPollTask = nil
        stream = nil

        live2D.stopLipSync(utteranceID: utteranceID)
        releaseAudioSessionIfOwned()
        updateBusyState(false, note: "就绪")
        emitDiagnostic("onPlaybackCompleted stream=\(utteranceID.uuidString.prefix(8)) -> PerformLock released")

        schedulePostPerformIdleReset(
            expectedGeneration: capturedGeneration,
            expectedWebGen: expectedWebGen
        )
    }

    private func cancelPostPerformResetTask() {
        postPerformResetTask?.cancel()
        postPerformResetTask = nil
    }

    private func schedulePostPerformIdleReset(expectedGeneration: UInt64, expectedWebGen: UInt64) {
        cancelPostPerformResetTask()
        let delayMs = postPerformIdleResetDelayMs
        postPerformResetTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  let self,
                  self.schedulerGeneration == expectedGeneration,
                  self.stream == nil,
                  !self.isBusy else { return }
            self.postPerformResetTask = nil
            self.live2D.resetMotionToNormal(expectedGeneration: expectedWebGen)
            self.emitDiagnostic("postPerform idle reset -> motion=neutral")
        }
    }

    // MARK: - Helpers

    private func recordBoundaryHintIfNeeded(in current: inout StreamSession, endChunkIndex: Int) {
        guard !current.active.boundaryRecorded else { return }
        let alreadyRecorded = current.queuedBoundaries.contains {
            $0.endChunkIndex == endChunkIndex
                && $0.performanceID == current.active.performanceID
                && $0.segmentIndex == current.active.segmentIndex
        }
        guard !alreadyRecorded else {
            current.active.boundaryRecorded = true
            return
        }
        current.active.boundaryRecorded = true
        if let highestPlayed = current.highestPlayedChunkIndex, highestPlayed >= endChunkIndex {
            let endedMs = current.lastChunkPlayedAtMs ?? nowMsProvider()
            current.lastSegmentPlaybackEndedMs = endedMs
            current.waitingForLateSegmentSinceMs = endedMs
            emitDiagnostic("A_playback_ended perf=\(current.active.performanceID.uuidString.prefix(8)) seg=\(current.active.segmentIndex)")
            return
        }
        current.queuedBoundaries.append(BoundaryTarget(
            endChunkIndex: endChunkIndex,
            performanceID: current.active.performanceID,
            segmentIndex: current.active.segmentIndex,
            isFinalSegmentOfQueueHint: false
        ))
    }

    private func checkIfWaitingStreamNowEmpty() {
        guard var current = stream, !current.producerFinishedMarked else { return }
        let activeDone = current.active.synthCompleted && !current.active.chunkQueue.hasPendingChunks
        let nothingQueuedBehind = current.unstartedContinuationSegments.isEmpty
            && current.pending == nil
            && current.candidate == nil
            && current.queuedNextStarts.isEmpty
            && current.silencePadChunkIndices.isEmpty

        if activeDone && nothingQueuedBehind && current.unplayedPlayerChunks == 0 {
            current.producerFinishedMarked = true
            stream = current
            player.markProducerFinished(utteranceID: current.streamID)
        }
    }

    private func hasInFlightFinal(in current: StreamSession, matchingTurnID: UUID?) -> Bool {
        func matches(_ kind: AmadeusPerformKind, _ turnID: UUID) -> Bool {
            guard kind == .final else { return false }
            if let matchingTurnID { return turnID == matchingTurnID }
            return true
        }
        if !current.producerFinishedMarked, matches(current.active.kind, current.active.turnID) { return true }
        if let pending = current.pending, matches(pending.kind, pending.turnID) { return true }
        if current.unstartedContinuationSegments.contains(where: { matches($0.kind, $0.turnID) }) {
            return true
        }
        if let cand = current.candidate, !cand.token.isCancelled, !cand.chunkQueue.isRevoked,
           matches(cand.kind, cand.turnID) {
            return true
        }
        if current.queuedNextStarts.values.contains(where: { matches($0.kind, $0.turnID) }) {
            return true
        }
        return false
    }

    private func ensureLipSyncStarted(in current: inout StreamSession, webGeneration: UInt64) {
        guard !current.lipSyncStartedForCurrentStream else { return }
        current.lipSyncStartedForCurrentStream = true
        live2D.startLipSync(utteranceID: current.streamID, expectedGeneration: webGeneration)
    }

    private func reopenPlayerUtteranceForContinuation(in current: inout StreamSession) {
        let oldStreamID = current.streamID
        let oldCancelToken = current.playerCancelToken
        anchorPollTask?.cancel()
        anchorPollTask = nil
        live2D.stopLipSync(utteranceID: oldStreamID)
        oldCancelToken.cancel()

        let newStreamID = UUID()
        let newPlayerCancel = AmadeusCancelToken()
        current.streamID = newStreamID
        current.playerCancelToken = newPlayerCancel
        current.producerFinishedMarked = false
        current.nextPlayerChunkIndex = 0
        current.cumulativeScheduledSamples = 0
        current.unplayedPlayerChunks = 0
        current.highestPlayedChunkIndex = nil
        current.lastChunkPlayedAtMs = nil
        current.queuedBoundaries.removeAll()
        current.queuedNextStarts.removeAll()
        current.silencePadChunkIndices.removeAll()
        current.lipSyncStartedForCurrentStream = false
        if current.waitingForLateSegmentSinceMs == nil {
            current.waitingForLateSegmentSinceMs = current.lastSegmentPlaybackEndedMs ?? nowMsProvider()
        }
        if var cand = current.candidate, cand.committedToPlayer {
            cand.committedToPlayer = false
            current.candidate = cand
        }

        player.startUtterance(newStreamID, cancellationToken: newPlayerCancel, startPaused: false)
        emitDiagnostic("reopened player utterance \(oldStreamID.uuidString.prefix(8)) -> \(newStreamID.uuidString.prefix(8)) for continuation")
    }

    private func advanceAfterZeroSampleActiveSegment(in current: inout StreamSession, generation: UInt64) {
        if current.cumulativeScheduledSamples == 0,
           current.candidate == nil,
           let nextDesc = popNextCandidateDescriptor(in: &current) {
            startActiveSegmentOnOpenStream(in: &current, descriptor: nextDesc, generation: generation)
            return
        }
        current.active.synthCompleted = true
        if current.cumulativeScheduledSamples == 0 {
            current.waitingForLateSegmentSinceMs = nowMsProvider() - minInterSegmentGapMs
        } else if current.waitingForLateSegmentSinceMs == nil {
            current.waitingForLateSegmentSinceMs = current.lastSegmentPlaybackEndedMs ?? nowMsProvider()
        }
        stream = current
        scheduleCandidateSynthesisIfIdle()
        tryCommitCandidateOrFinishIfNeeded()
        checkIfWaitingStreamNowEmpty()
    }

    private func startActiveSegmentOnOpenStream(
        in current: inout StreamSession,
        descriptor desc: IndexedPerformSegment,
        generation: UInt64
    ) {
        if current.producerFinishedMarked {
            reopenPlayerUtteranceForContinuation(in: &current)
        }
        let synthToken = AmadeusCancelToken()
        let queue = RevocableChunkQueue(sampleRate: activeSampleRate)
        let nowMs = nowMsProvider()
        let activeState = ActiveSegmentState(
            performanceID: desc.performanceID,
            sessionId: desc.sessionId,
            turnID: desc.turnID,
            kind: desc.kind,
            segmentIndex: desc.segmentIndex,
            segment: desc.segment,
            webGeneration: desc.webGeneration,
            synthToken: synthToken,
            chunkQueue: queue,
            synthCompleted: false,
            firstChunkQueuedToPlayer: false,
            lastPushedChunkIndex: nil,
            boundaryRecorded: false,
            cueApplied: false,
            barrier: nil,
            bufferedEnvelopesWhileArmed: [],
            startedPlaybackMs: nowMs,
            synthesisStartedMs: nowMs,
            firstChunkReadyMs: nil
        )
        current.active = activeState
        current.ownerSessionId = desc.sessionId
        current.waitingForLateSegmentSinceMs = nil
        let streamID = current.streamID
        stream = current

        emitDiagnostic("promoted queued seg[\(desc.segmentIndex)] kind=\(desc.kind.rawValue) directly onto open stream (0 scheduled samples)")

        let workerSynthID = UUID()
        worker.startSynthesis(
            utteranceID: workerSynthID,
            rawText: desc.segment.summary,
            emotion: desc.segment.emotion,
            token: synthToken,
            onSynthesisStarted: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleActiveSynthesisStarted(
                        streamID: streamID,
                        generation: generation,
                        synthToken: synthToken
                    )
                }
            },
            onChunkReady: { [weak self] chunk in
                try queue.push(chunk, token: synthToken)
                Task { @MainActor [weak self] in
                    self?.drainActiveSegmentQueue(
                        streamID: streamID,
                        generation: generation,
                        expectedSynthToken: synthToken
                    )
                }
            },
            completion: { [weak self] result in
                queue.markFinished()
                Task { @MainActor [weak self] in
                    self?.handleActiveSynthesisCompleted(
                        streamID: streamID,
                        generation: generation,
                        synthToken: synthToken,
                        result: result
                    )
                }
            }
        )
    }

    private func advanceOrFinishAfterZeroSamples(streamID: UUID, generation: UInt64) {
        guard schedulerGeneration == generation, var current = stream, current.streamID == streamID else { return }
        let hasSurvivingWork = current.candidate != nil
            || !current.unstartedContinuationSegments.isEmpty
            || current.pending != nil
        if hasSurvivingWork {
            advanceAfterZeroSampleActiveSegment(in: &current, generation: generation)
            return
        }
        current.active.synthCompleted = true
        current.waitingForLateSegmentSinceMs = nowMsProvider()
        stream = current
        scheduleCandidateSynthesisIfIdle()
        tryCommitCandidateOrFinishIfNeeded()
        checkIfWaitingStreamNowEmpty()
    }

    private func startAnchorPollingIfNeeded(streamID: UUID, generation: UInt64) {
        guard anchorPollTask == nil else { return }
        anchorPollTask = Task { [weak self] in
            while !Task.isCancelled {
                // Spec Section 2.3/3.2: push lipSyncAnchor at ~5 Hz (WebScene interpolates locally at 30 FPS).
                try? await Task.sleep(for: .milliseconds(200))
                guard let self,
                      self.schedulerGeneration == generation,
                      let current = self.stream,
                      current.streamID == streamID else { break }
                if let anchor = self.player.currentClockAnchor() {
                    self.live2D.updateLipSyncAnchor(anchor, expectedGeneration: current.active.webGeneration)
                }
            }
        }
    }

    private func releaseAudioSessionIfOwned() {
        guard ownsAudioSessionIntent else { return }
        ownsAudioSessionIntent = false
        audioSession.endReplyTTS()
    }

    private func updateBusyState(_ busy: Bool, note: String?) {
        isBusy = busy
        onStateChanged?(busy, note)
    }

    private func emitDiagnostic(_ line: String) {
        onDiagnostic?(line)
    }
}
