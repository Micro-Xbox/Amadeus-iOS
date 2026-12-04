import AVFAudio
import Combine
import Foundation
import GSVBackendCoreML
import GSVFamilyVITS
import GSVFrontendJA
import GSVRuntime
import os
import UIKit

private let serviceLogger = AppLogger(category: "AmadeusService")

private typealias AmadeusVITSPipeline = VITSPipeline<InstrumentedCoreMLBackend, AmadeusJapaneseFrontend>
private typealias AmadeusGSVWorker = SerialSynthesisWorker<AmadeusVITSPipeline>

// BEGIN AmadeusTelemetryAndWarmupHelpers
/// Per-utterance timing & model-load accumulator guarded by a leaf `OSAllocatedUnfairLock`.
/// Only records while an utterance is actively executing (`beginUtteranceTelemetry()` ..
/// `finishUtteranceTelemetry()`), so background warmup loads never pollute utterance metrics.
final class UtteranceTelemetryTracker: @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        let loadMs: Double
        let loadedFunctions: [String]
        let prefillMs: Double
        let prefillBuckets: [Int]
        let stepMs: Double
        let stepCount: Int
        let priorMs: Double
        let flowMs: Double
        let sovitsBuckets: [Int]
        let vocoderWin0Ms: Double
        let vocoderRestMs: Double
        let vocoderCalls: Int

        static let empty = Snapshot(
            loadMs: 0,
            loadedFunctions: [],
            prefillMs: 0,
            prefillBuckets: [],
            stepMs: 0,
            stepCount: 0,
            priorMs: 0,
            flowMs: 0,
            sovitsBuckets: [],
            vocoderWin0Ms: 0,
            vocoderRestMs: 0,
            vocoderCalls: 0
        )
    }

    private struct State: Sendable {
        var isRecording: Bool = false
        var loadMs: Double = 0
        var loadedFunctions: [String] = []
        var prefillMs: Double = 0
        var prefillBuckets: [Int] = []
        var stepMs: Double = 0
        var stepCount: Int = 0
        var priorMs: Double = 0
        var flowMs: Double = 0
        var sovitsBuckets: [Int] = []
        var vocoderWin0Ms: Double = 0
        var vocoderRestMs: Double = 0
        var vocoderCalls: Int = 0
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    func beginUtteranceTelemetry() {
        stateLock.withLock { state in
            state = State(isRecording: true)
        }
    }

    func finishUtteranceTelemetry() -> Snapshot {
        stateLock.withLock { state in
            let snap = Snapshot(
                loadMs: state.loadMs,
                loadedFunctions: state.loadedFunctions,
                prefillMs: state.prefillMs,
                prefillBuckets: state.prefillBuckets,
                stepMs: state.stepMs,
                stepCount: state.stepCount,
                priorMs: state.priorMs,
                flowMs: state.flowMs,
                sovitsBuckets: state.sovitsBuckets,
                vocoderWin0Ms: state.vocoderWin0Ms,
                vocoderRestMs: state.vocoderRestMs,
                vocoderCalls: state.vocoderCalls
            )
            state = State(isRecording: false)
            return snap
        }
    }

    func recordLoad(functionName: String, elapsedMs: Double) {
        stateLock.withLock { state in
            guard state.isRecording else { return }
            state.loadMs += elapsedMs
            state.loadedFunctions.append(functionName)
        }
    }

    func recordInvoke(functionName: String, elapsedMs: Double) {
        stateLock.withLock { state in
            guard state.isRecording else { return }
            if functionName.hasPrefix("prefill") {
                state.prefillMs += elapsedMs
                if let bucket = Self.trailingBucketSize(in: functionName) {
                    state.prefillBuckets.append(bucket)
                }
            } else if functionName == "step" || functionName.hasPrefix("step_") {
                state.stepMs += elapsedMs
                state.stepCount += 1
            } else if functionName.hasPrefix("prior") {
                state.priorMs += elapsedMs
                if let bucket = Self.trailingBucketSize(in: functionName) {
                    state.sovitsBuckets.append(bucket)
                }
            } else if functionName.hasPrefix("flow") {
                state.flowMs += elapsedMs
            } else {
                if state.vocoderCalls == 0 {
                    state.vocoderWin0Ms += elapsedMs
                } else {
                    state.vocoderRestMs += elapsedMs
                }
                state.vocoderCalls += 1
            }
        }
    }

    private static func trailingBucketSize(in functionName: String) -> Int? {
        guard let sep = functionName.lastIndex(of: "_") else { return nil }
        let suffix = functionName[functionName.index(after: sep)...]
        return Int(suffix)
    }
}

/// Thread-safe holder for the currently active warmup `AmadeusCancelToken` so real synthesis,
/// disable, backgrounding, or memory warnings can preempt speculative warmup immediately.
final class WarmupCancellationController: @unchecked Sendable {
    private let lock = NSLock()
    private var currentToken: AmadeusCancelToken?

    func beginNewToken() -> AmadeusCancelToken {
        let next = AmadeusCancelToken()
        let previous: AmadeusCancelToken?
        lock.lock()
        previous = currentToken
        currentToken = next
        lock.unlock()
        previous?.cancel()
        return next
    }

    func cancelCurrent() {
        let active: AmadeusCancelToken?
        lock.lock()
        active = currentToken
        currentToken = nil
        lock.unlock()
        active?.cancel()
    }
}

/// Pure bucket-selection rules for Phase W2 optional common-bucket warmup.
enum AmadeusWarmupPlanSelector: Sendable {
    static let minimumAvailableMemoryBytesForW2: UInt64 = 500 * 1024 * 1024

    static func selectPrefillBucket(from available: [Int]) -> Int? {
        let sorted = available.sorted()
        if sorted.contains(384) {
            return 384
        }
        if let smallestGE384 = sorted.first(where: { $0 >= 384 }) {
            return smallestGE384
        }
        return sorted.first
    }

    static func selectAcousticBuckets(from available: [Int]) -> [Int] {
        let availableSet = Set(available)
        return [128, 192].filter { availableSet.contains($0) }
    }
}

/// Pure gating rules ensuring full 3-module independence across all 2^3 pack combinations:
/// - Stage backdrop (`Live2DWebView` / bare procedural WebScene) depends ONLY on `live2DBackgroundEnabled`
///   plus scene/chat visibility, never on Voice TTS `enabled`.
/// - `amadeus_perform` tool exposure depends on `enabled` AND an actually mounted or actively-loading
///   installed `.gsvbundle` (strictly `false` when no pack is installed or after a load failure).
enum AmadeusStageBackdropGate: Sendable {
    static func shouldBeActive(
        live2DBackgroundEnabled: Bool,
        isSceneActive: Bool,
        isChatVisible: Bool
    ) -> Bool {
        live2DBackgroundEnabled && isSceneActive && isChatVisible
    }
}

enum AmadeusVoiceAvailabilityGate: Sendable {
    static func isAvailable(
        enabled: Bool,
        hasLoadedWorker: Bool,
        isLoadPending: Bool,
        hasInstalledPackOnDisk: Bool
    ) -> Bool {
        guard enabled else { return false }
        if hasLoadedWorker { return true }
        return isLoadPending && hasInstalledPackOnDisk
    }
}
// END AmadeusTelemetryAndWarmupHelpers

// MARK: - Instrumented CoreML Backend Wrapper

private final class InstrumentedCoreMLFunction: CompiledFunction, @unchecked Sendable {
    typealias Tensor = CoreMLTensor
    typealias State = CoreMLKVState

    private let inner: CoreMLCompiledFunction
    private let tracker: UtteranceTelemetryTracker

    init(inner: CoreMLCompiledFunction, tracker: UtteranceTelemetryTracker) {
        self.inner = inner
        self.tracker = tracker
    }

    var functionName: String { inner.functionName }
    var estimatedMemoryBytes: Int { inner.estimatedMemoryBytes }

    func invoke(inputs: borrowing [CoreMLTensor], state: CoreMLKVState?, outputs: inout [CoreMLTensor]) throws {
        let startNs = DispatchTime.now().uptimeNanoseconds
        defer {
            let endNs = DispatchTime.now().uptimeNanoseconds
            let elapsedMs = endNs >= startNs ? Double(endNs - startNs) / 1_000_000.0 : 0.0
            tracker.recordInvoke(functionName: inner.functionName, elapsedMs: elapsedMs)
        }
        try inner.invoke(inputs: inputs, state: state, outputs: &outputs)
    }
}

private final class InstrumentedCoreMLBackend: InferenceBackend, @unchecked Sendable {
    typealias Tensor = CoreMLTensor
    typealias State = CoreMLKVState
    typealias Function = InstrumentedCoreMLFunction

    static var backendID: BackendID { CoreMLBackend.backendID }
    static var capabilities: BackendCapabilities { CoreMLBackend.capabilities }

    private let inner = CoreMLBackend()
    let telemetry = UtteranceTelemetryTracker()

    init() {}

    func loadFunction(
        artifact: VoiceBundleManifest.ArtifactSpec,
        bundleURL: URL,
        functionName: String,
        computeUnits: ComputeUnitPreference
    ) throws -> InstrumentedCoreMLFunction {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let fn = try inner.loadFunction(
            artifact: artifact,
            bundleURL: bundleURL,
            functionName: functionName,
            computeUnits: computeUnits
        )
        let endNs = DispatchTime.now().uptimeNanoseconds
        let elapsedMs = endNs >= startNs ? Double(endNs - startNs) / 1_000_000.0 : 0.0
        telemetry.recordLoad(functionName: functionName, elapsedMs: elapsedMs)
        return InstrumentedCoreMLFunction(inner: fn, tracker: telemetry)
    }

    func makeState(
        artifact: VoiceBundleManifest.ArtifactSpec,
        bundleURL: URL,
        capacity: Int,
        dtype: StateDType
    ) throws -> CoreMLKVState {
        try inner.makeState(artifact: artifact, bundleURL: bundleURL, capacity: capacity, dtype: dtype)
    }

    func makeTensor(shape: [Int], dtype: TensorDType) throws -> CoreMLTensor {
        try inner.makeTensor(shape: shape, dtype: dtype)
    }

    func makeTensorWrappingHostBuffer(
        shape: [Int],
        dtype: TensorDType,
        baseAddress: UnsafeMutableRawPointer,
        byteCount: Int
    ) throws -> CoreMLTensor {
        try inner.makeTensorWrappingHostBuffer(
            shape: shape,
            dtype: dtype,
            baseAddress: baseAddress,
            byteCount: byteCount
        )
    }

    func writeInt32(_ source: UnsafeBufferPointer<Int32>, into tensor: inout CoreMLTensor) throws {
        try inner.writeInt32(source, into: &tensor)
    }

    func writeFloat32(_ source: UnsafeBufferPointer<Float>, into tensor: inout CoreMLTensor) throws {
        try inner.writeFloat32(source, into: &tensor)
    }

    func readFloat32(from tensor: CoreMLTensor, into destination: UnsafeMutableBufferPointer<Float>) throws -> Int {
        try inner.readFloat32(from: tensor, into: destination)
    }

    func copyFrameWindow(
        from source: CoreMLTensor,
        axis: Int,
        startFrame: Int,
        frameCount: Int,
        into destination: inout CoreMLTensor
    ) throws {
        try inner.copyFrameWindow(
            from: source,
            axis: axis,
            startFrame: startFrame,
            frameCount: frameCount,
            into: &destination
        )
    }

    func purgeExpiredCaches() {
        inner.purgeExpiredCaches()
    }
}

// MARK: - Bundle Validation Errors

private enum AmadeusBundleLoadError: Error, LocalizedError {
    case openJTalkUnavailable
    case dictionaryNotFound(URL)
    case emptyVoiceCatalog
    case insufficientTargetPhoneBudget(voiceName: String, pBundle: Int, minimum: Int)

    var errorDescription: String? {
        switch self {
        case .openJTalkUnavailable:
            return "未链接 OpenJTalk 原生前端库（COpenJTalk）"
        case .dictionaryNotFound(let bundleURL):
            return "语音包 \(bundleURL.lastPathComponent) 缺少 OpenJTalk 词典（frontend/open_jtalk_dic*）"
        case .emptyVoiceCatalog:
            return "语音包未包含任何可用音色（voices.prompts 为空）"
        case .insufficientTargetPhoneBudget(let voiceName, let pBundle, let minimum):
            return "参考音频过长（音色 \(voiceName) 仅剩 P_bundle=\(pBundle) < 安全下限 \(minimum)），已拒绝激活该语音包"
        }
    }
}

// MARK: - GSVKit Adapters

private final class GSVSynthesisWorkerAdapter: AmadeusSynthesisWorkerInterface, @unchecked Sendable {
    private let worker: AmadeusGSVWorker
    private let onBeforeSynthesis: (@Sendable () -> Void)?
    private let diagnosticSink: (@Sendable (String) -> Void)?

    init(
        worker: AmadeusGSVWorker,
        onBeforeSynthesis: (@Sendable () -> Void)? = nil,
        diagnosticSink: (@Sendable (String) -> Void)? = nil
    ) {
        self.worker = worker
        self.onBeforeSynthesis = onBeforeSynthesis
        self.diagnosticSink = diagnosticSink
    }

    static func resolveVoiceName(for emotion: AmadeusEmotion, manifest: VoiceBundleManifest) -> String {
        var lowercaseToCanonical: [String: String] = [:]
        for key in manifest.voices.prompts.keys.sorted() {
            let lowered = key.lowercased()
            if lowercaseToCanonical[lowered] == nil {
                lowercaseToCanonical[lowered] = key
            }
        }

        let candidates: [String]
        switch emotion {
        case .normal:
            candidates = ["normal", "neutral", "default"]
        case .question:
            candidates = ["question", "curious", "surprise"]
        case .discontent:
            candidates = ["discontent", "unhappy", "sad", "annoyed"]
        case .angry:
            candidates = ["angry", "anger", "mad"]
        }

        for candidate in candidates {
            if let match = lowercaseToCanonical[candidate] {
                return match
            }
        }
        return manifest.voices.defaultVoice
    }

    func startSynthesis(
        utteranceID: UUID,
        rawText: String,
        emotion: AmadeusEmotion,
        token: AmadeusCancelToken,
        onSynthesisStarted: (@Sendable () -> Void)?,
        onChunkReady: @escaping @Sendable (AmadeusSynthesizedChunk) throws -> Void,
        completion: @escaping @Sendable (Result<AmadeusSynthesisMetrics, Error>) -> Void
    ) {
        // Preempt any queued speculative warmup immediately before enqueuing real synthesis.
        onBeforeSynthesis?()

        let gsvToken = GSVCancellationToken()
        let observerID = token.addCancellationHandler {
            gsvToken.cancel()
        }

        let manifest = worker.pipeline.manifest
        let voiceName = Self.resolveVoiceName(for: emotion, manifest: manifest)
        let sampleRate = manifest.audio.sampleRate
        let envelopeBox = OSAllocatedUnfairLock(
            initialState: MouthEnvelopeGenerator(
                utteranceID: utteranceID,
                sampleRate: sampleRate,
                envelopeHz: 30.0
            )
        )
        struct SynthesisRunState: Sendable {
            var startNs: UInt64?
            var firstChunkTTFAMs: Double?
            var beforeSnap: MemoryBudgetMetrics?
            var telemetryActive: Bool = false
        }
        let timingState = OSAllocatedUnfairLock(initialState: SynthesisRunState())
        let diagnosticSink = self.diagnosticSink
        let activeWorker = self.worker

        worker.enqueueSynthesis(
            text: rawText,
            voiceName: voiceName,
            utteranceID: utteranceID,
            seed: nil,
            noiseSeed: nil,
            cancellationToken: gsvToken,
            onSynthesisStarted: {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let beforeSnap = activeWorker.pipeline.memoryManager.metricsSnapshot()
                activeWorker.pipeline.backend.telemetry.beginUtteranceTelemetry()
                timingState.withLock { state in
                    state.startNs = nowNs
                    state.beforeSnap = beforeSnap
                    state.telemetryActive = true
                }
                onSynthesisStarted?()
            },
            onChunkReady: { audioChunk in
                dispatchPrecondition(condition: .notOnQueue(.main))
                let nowNs = DispatchTime.now().uptimeNanoseconds
                timingState.withLock { state in
                    if state.firstChunkTTFAMs == nil, let startNs = state.startNs, nowNs >= startNs {
                        state.firstChunkTTFAMs = Double(nowNs - startNs) / 1_000_000.0
                    }
                }
                let envelope = try envelopeBox.withLock { generator in
                    try generator.processChunk(chunkIndex: audioChunk.index, samples: audioChunk.samples)
                }
                let synthesized = AmadeusSynthesizedChunk(
                    chunkIndex: audioChunk.index,
                    samples: audioChunk.samples,
                    sampleRate: envelope.sampleRate,
                    sampleCount: envelope.sampleCount,
                    envelopeHz: envelope.envelopeHz,
                    mouth: envelope.mouth
                )
                try onChunkReady(synthesized)
            },
            completion: { result in
                token.removeCancellationHandler(observerID)
                let runState = timingState.withLock { state -> SynthesisRunState in
                    let copy = state
                    state.telemetryActive = false
                    return copy
                }
                let tel: UtteranceTelemetryTracker.Snapshot = runState.telemetryActive
                    ? activeWorker.pipeline.backend.telemetry.finishUtteranceTelemetry()
                    : .empty

                switch result {
                case .success(let synthResult):
                    let measuredTTFA = runState.firstChunkTTFAMs
                        ?? (synthResult.elapsedSeconds * 1_000.0)
                    let totalSynthMs = synthResult.elapsedSeconds * 1_000.0
                    let afterSnap = activeWorker.pipeline.memoryManager.metricsSnapshot()
                    let dHit = afterSnap.hitCount - (runState.beforeSnap?.hitCount ?? afterSnap.hitCount)
                    let dMiss = afterSnap.missCount - (runState.beforeSnap?.missCount ?? afterSnap.missCount)
                    let dEvict = afterSnap.evictionCount - (runState.beforeSnap?.evictionCount ?? afterSnap.evictionCount)
                    let dPDrain = afterSnap.pressureDrainCount - (runState.beforeSnap?.pressureDrainCount ?? afterSnap.pressureDrainCount)
                    let fpMB = Double(MemoryPressureMonitor.currentResidentMemoryBytes()) / (1024.0 * 1024.0)
                    let availMB = Double(activeWorker.pipeline.memoryManager.monitor.availableMemoryBytes()) / (1024.0 * 1024.0)
                    let loadedStr = tel.loadedFunctions.isEmpty ? "none" : tel.loadedFunctions.joined(separator: ",")

                    let metrics = AmadeusSynthesisMetrics(
                        lazyLoadMs: tel.loadMs,
                        gptMs: tel.prefillMs + tel.stepMs,
                        sovitsMs: tel.priorMs + tel.flowMs + tel.vocoderWin0Ms,
                        firstChunkTTFAMs: measuredTTFA,
                        totalSynthMs: totalSynthMs,
                        prefillBuckets: tel.prefillBuckets,
                        sovitsBuckets: tel.sovitsBuckets
                    )
                    let summary = String(
                        format: "GSVKit synth ok voice=%@ sr=%dHz chunks=%d segs=%d dur=%.2fs elapsed=%.0fms ttfa=%.0fms rtf=%.2fx trunc=%d | load=%.0fms(%@) prefill=%.0fms step=%.0fms(%dx) prior=%.0fms flow=%.0fms voc0=%.0fms | cache dHit=%d dMiss=%d dEvict=%d dPDrain=%d fp=%.1fMB avail=%.0fMB",
                        voiceName,
                        synthResult.sampleRate,
                        synthResult.totalChunks,
                        synthResult.segmentCount,
                        synthResult.audioDurationSeconds,
                        totalSynthMs,
                        measuredTTFA,
                        synthResult.realTimeFactor,
                        synthResult.truncatedSegmentCount,
                        tel.loadMs,
                        loadedStr,
                        tel.prefillMs,
                        tel.stepMs,
                        tel.stepCount,
                        tel.priorMs,
                        tel.flowMs,
                        tel.vocoderWin0Ms,
                        dHit,
                        dMiss,
                        dEvict,
                        dPDrain,
                        fpMB,
                        availMB
                    )
                    serviceLogger.info("[Amadeus] \(summary)")
                    diagnosticSink?(summary)
                    if synthResult.hitMaxStepsWithoutEOS {
                        let warning = "synthesis hitMaxStepsWithoutEOS truncated=\(synthResult.truncatedSegmentCount)/\(synthResult.segmentCount) voice=\(voiceName)"
                        serviceLogger.warning("[Amadeus] \(warning)")
                        diagnosticSink?(warning)
                    }
                    completion(.success(metrics))

                case .failure(let error):
                    if let gsvError = error as? GSVError, gsvError == .cancelled {
                        completion(.failure(CancellationError()))
                    } else if error is CancellationError || token.isCancelled {
                        completion(.failure(CancellationError()))
                    } else {
                        completion(.failure(error))
                    }
                }
            }
        )
    }
}

// BEGIN AmadeusPendingBundleLoadAdapter
/// Thread-safe one-shot latch allowing `PendingBundleLoadWorkerAdapter` to wait off `@MainActor`
/// for an in-flight bundle preload to finish while waking immediately on `AmadeusCancelToken.cancel()`.
final class PendingBundleLoadLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private var waiters: [UUID: @Sendable () -> Void] = [:]

    func resolve() {
        let toNotify: [@Sendable () -> Void]
        lock.lock()
        if resolved {
            lock.unlock()
            return
        }
        resolved = true
        toNotify = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for handler in toNotify {
            handler()
        }
    }

    @discardableResult
    func addWaiter(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let runNow: Bool
        lock.lock()
        if resolved {
            runNow = true
        } else {
            waiters[id] = handler
            runNow = false
        }
        lock.unlock()
        if runNow {
            handler()
        }
        return id
    }

    func removeWaiter(_ id: UUID) {
        lock.lock()
        waiters.removeValue(forKey: id)
        lock.unlock()
    }
}

/// Adapter installed into `DynamicWorkerBox` while `reconcileResources()` is asynchronously loading
/// and validating a `.gsvbundle` off `@MainActor`. Early `submitPerformance()` requests wait here
/// (before `onSynthesisStarted` arms the 30s barrier timeout), wake immediately on cancellation,
/// and forward to the resolved concrete adapter once preload settles.
final class PendingBundleLoadWorkerAdapter: AmadeusSynthesisWorkerInterface, @unchecked Sendable {
    private let latch: PendingBundleLoadLatch
    private let resolveNext: @Sendable () -> any AmadeusSynthesisWorkerInterface

    init(
        latch: PendingBundleLoadLatch,
        resolveNext: @escaping @Sendable () -> any AmadeusSynthesisWorkerInterface
    ) {
        self.latch = latch
        self.resolveNext = resolveNext
    }

    func startSynthesis(
        utteranceID: UUID,
        rawText: String,
        emotion: AmadeusEmotion,
        token: AmadeusCancelToken,
        onSynthesisStarted: (@Sendable () -> Void)?,
        onChunkReady: @escaping @Sendable (AmadeusSynthesizedChunk) throws -> Void,
        completion: @escaping @Sendable (Result<AmadeusSynthesisMetrics, Error>) -> Void
    ) {
        if token.isCancelled {
            DispatchQueue.global(qos: .userInitiated).async {
                completion(.failure(CancellationError()))
            }
            return
        }

        final class OnceHandoff: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            private var waiterID: UUID?
            private var cancelObserverID: UUID?

            func register(waiterID: UUID, cancelObserverID: UUID) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if fired {
                    return true
                }
                self.waiterID = waiterID
                self.cancelObserverID = cancelObserverID
                return false
            }

            func claim() -> (claimed: Bool, waiterID: UUID?, cancelObserverID: UUID?) {
                lock.lock()
                defer { lock.unlock() }
                if fired { return (false, nil, nil) }
                fired = true
                let ids = (waiterID, cancelObserverID)
                waiterID = nil
                cancelObserverID = nil
                return (true, ids.0, ids.1)
            }
        }

        let once = OnceHandoff()
        let latch = self.latch
        let resolveNext = self.resolveNext

        let trigger: @Sendable (Bool) -> Void = { [weak self] wasCancelled in
            let handoff = once.claim()
            guard handoff.claimed else { return }
            if let wid = handoff.waiterID {
                latch.removeWaiter(wid)
            }
            if let cid = handoff.cancelObserverID {
                token.removeCancellationHandler(cid)
            }

            DispatchQueue.global(qos: .userInitiated).async {
                if wasCancelled || token.isCancelled {
                    completion(.failure(CancellationError()))
                    return
                }
                let next = resolveNext()
                // Guard against self-recursion if the box still points to this pending adapter.
                if let self, next === self {
                    completion(.failure(NSError(
                        domain: "AmadeusSpeechService",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "语音包仍在初始化，未能完成加载"]
                    )))
                    return
                }
                next.startSynthesis(
                    utteranceID: utteranceID,
                    rawText: rawText,
                    emotion: emotion,
                    token: token,
                    onSynthesisStarted: onSynthesisStarted,
                    onChunkReady: onChunkReady,
                    completion: completion
                )
            }
        }

        let cancelObserverID = token.addCancellationHandler {
            trigger(true)
        }
        let waiterID = latch.addWaiter {
            trigger(false)
        }
        if once.register(waiterID: waiterID, cancelObserverID: cancelObserverID) {
            latch.removeWaiter(waiterID)
            token.removeCancellationHandler(cancelObserverID)
        }
    }
}

final class MissingBundleWorkerAdapter: AmadeusSynthesisWorkerInterface, @unchecked Sendable {
    let errorDescription: String

    init(errorDescription: String) {
        self.errorDescription = errorDescription
    }

    func startSynthesis(
        utteranceID: UUID,
        rawText: String,
        emotion: AmadeusEmotion,
        token: AmadeusCancelToken,
        onSynthesisStarted: (@Sendable () -> Void)?,
        onChunkReady: @escaping @Sendable (AmadeusSynthesizedChunk) throws -> Void,
        completion: @escaping @Sendable (Result<AmadeusSynthesisMetrics, Error>) -> Void
    ) {
        let message = errorDescription
        DispatchQueue.global(qos: .userInitiated).async {
            if token.isCancelled {
                completion(.failure(CancellationError()))
                return
            }
            completion(.failure(NSError(
                domain: "AmadeusSpeechService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )))
        }
    }
}

final class DynamicWorkerBox: AmadeusSynthesisWorkerInterface, @unchecked Sendable {
    private let lock = NSLock()
    private var inner: any AmadeusSynthesisWorkerInterface

    init(initial: any AmadeusSynthesisWorkerInterface) {
        self.inner = initial
    }

    func currentInner() -> any AmadeusSynthesisWorkerInterface {
        lock.lock()
        defer { lock.unlock() }
        return inner
    }

    func replace(_ next: any AmadeusSynthesisWorkerInterface) {
        lock.lock()
        inner = next
        lock.unlock()
    }

    func startSynthesis(
        utteranceID: UUID,
        rawText: String,
        emotion: AmadeusEmotion,
        token: AmadeusCancelToken,
        onSynthesisStarted: (@Sendable () -> Void)?,
        onChunkReady: @escaping @Sendable (AmadeusSynthesizedChunk) throws -> Void,
        completion: @escaping @Sendable (Result<AmadeusSynthesisMetrics, Error>) -> Void
    ) {
        let current = currentInner()
        current.startSynthesis(
            utteranceID: utteranceID,
            rawText: rawText,
            emotion: emotion,
            token: token,
            onSynthesisStarted: onSynthesisStarted,
            onChunkReady: onChunkReady,
            completion: completion
        )
    }
}
// END AmadeusPendingBundleLoadAdapter

// BEGIN AmadeusCoreAudioPlayerAdapter
@MainActor
final class CoreAudioPlayerAdapter: AmadeusAudioPlayerInterface {
    private struct ActiveUtteranceState {
        let utteranceID: UUID
        let cancellationToken: AmadeusCancelToken?
        var startPaused: Bool
        var hasEnqueuedChunk: Bool
    }

    typealias PlayerFactory = @MainActor (_ sampleRate: Double, _ maxPendingChunks: Int) throws -> AmadeusAudioStreamPlayer

    private let playerFactory: PlayerFactory
    private var player: AmadeusAudioStreamPlayer?
    private(set) var sampleRate: Double = AmadeusAudioStreamPlayer.defaultSampleRate
    private var pendingSampleRate: Double?
    private var activeUtterance: ActiveUtteranceState?
    private var needsPlayerStartForActiveUtterance: Bool = false

    var onFirstChunkBuffered: (@Sendable (UUID) -> Void)? {
        didSet { player?.onFirstChunkBuffered = onFirstChunkBuffered }
    }

    var onPlaybackStarted: (@Sendable (UUID) -> Void)? {
        didSet { player?.onPlaybackStarted = onPlaybackStarted }
    }

    var onStarvationChanged: (@Sendable (UUID, Bool, Int) -> Void)? {
        didSet { player?.onStarvationChanged = onStarvationChanged }
    }

    var onPlaybackCompleted: (@Sendable (UUID) -> Void)? {
        didSet { player?.onPlaybackCompleted = onPlaybackCompleted }
    }

    var onMouthCloseRequired: (@Sendable (UUID) -> Void)? {
        didSet { player?.onMouthCloseRequired = onMouthCloseRequired }
    }

    var isBusy: Bool {
        player?.isBusy ?? false
    }

    var totalScheduledFrames: Int64 {
        player?.totalScheduledFrames ?? 0
    }

    init(playerFactory: PlayerFactory? = nil) {
        self.playerFactory = playerFactory ?? { sampleRate, safePendingChunks in
            // Hardware engine ONLY (never .manualRender fallback in App), with AVAudioSession
            // lifecycle strictly delegated to AudioSessionCoordinator, and maxPendingChunks locked
            // above defaultPlayerQueueAheadLimit + 4 to prevent @MainActor paused-enqueue deadlock.
            try AmadeusAudioStreamPlayer(
                sampleRate: sampleRate,
                mode: .hardwareEngine,
                maxPendingChunks: safePendingChunks,
                allowManualFallback: false,
                manageAudioSession: false
            )
        }
    }

    func configureSampleRate(_ newSampleRate: Double) {
        guard newSampleRate.isFinite, newSampleRate > 0 else { return }
        if abs(newSampleRate - sampleRate) <= 0.5 {
            pendingSampleRate = nil
            return
        }

        if let active = activeUtterance, active.hasEnqueuedChunk, player?.isBusy == true {
            // Audio is actively playing/draining: defer sample-rate switch until next stop()/startUtterance()/teardownEngine().
            pendingSampleRate = newSampleRate
            return
        }

        pendingSampleRate = nil
        sampleRate = newSampleRate

        if let active = activeUtterance, !active.hasEnqueuedChunk {
            // Utterance was started (e.g. `startPaused == true`) before Chunk 0 arrived: detach the unused
            // engine WITHOUT cancelling `active.cancellationToken`, and preserve `startPaused` so Chunk 0
            // recreates the player at `newSampleRate` cleanly.
            player?.shutdownEngine(cancelActiveToken: false)
            player = nil
            needsPlayerStartForActiveUtterance = true
            return
        }

        activeUtterance = nil
        needsPlayerStartForActiveUtterance = false
        if player != nil {
            player?.shutdownEngine(cancelActiveToken: true)
            player = nil
        }
    }

    func startUtterance(_ utteranceID: UUID, cancellationToken: AmadeusCancelToken?, startPaused: Bool) {
        if let nextRate = pendingSampleRate {
            pendingSampleRate = nil
            if abs(nextRate - sampleRate) > 0.5 {
                sampleRate = nextRate
                player?.shutdownEngine(cancelActiveToken: true)
                player = nil
            }
        }

        activeUtterance = ActiveUtteranceState(
            utteranceID: utteranceID,
            cancellationToken: cancellationToken,
            startPaused: startPaused,
            hasEnqueuedChunk: false
        )
        needsPlayerStartForActiveUtterance = true

        // Lazily initialize hardware engine; if AVAudioSession / hardware fails now, enqueueChunk
        // retries and throws cleanly to trigger single-turn plain-text fallback.
        if let activePlayer = try? ensurePlayer() {
            needsPlayerStartForActiveUtterance = false
            activePlayer.startUtterance(utteranceID, cancellationToken: cancellationToken, startPaused: startPaused)
        }
    }

    func enqueueChunk(
        utteranceID: UUID,
        chunkIndex: Int,
        samples: [Float],
        cancellationToken: AmadeusCancelToken?,
        onPlayedBack: (@Sendable () -> Void)?
    ) throws {
        let needsStart = (player == nil) || needsPlayerStartForActiveUtterance
        let activePlayer = try ensurePlayer()
        if needsStart {
            let matching = (activeUtterance?.utteranceID == utteranceID) ? activeUtterance : nil
            let startPaused = matching?.startPaused ?? false
            let startToken = matching?.cancellationToken ?? cancellationToken
            needsPlayerStartForActiveUtterance = false
            activePlayer.startUtterance(utteranceID, cancellationToken: startToken, startPaused: startPaused)
        }
        do {
            try activePlayer.enqueueChunk(
                utteranceID: utteranceID,
                chunkIndex: chunkIndex,
                samples: samples,
                cancellationToken: cancellationToken,
                onPlayedBack: onPlayedBack
            )
            if var active = activeUtterance, active.utteranceID == utteranceID {
                active.hasEnqueuedChunk = true
                activeUtterance = active
            } else {
                activeUtterance = ActiveUtteranceState(
                    utteranceID: utteranceID,
                    cancellationToken: cancellationToken,
                    startPaused: false,
                    hasEnqueuedChunk: true
                )
            }
        } catch {
            if !(error is CancellationError), cancellationToken?.isCancelled != true {
                // Drop broken hardware engine instance so future turns recover automatically.
                activePlayer.shutdownEngine(cancelActiveToken: true)
                player = nil
                activeUtterance = nil
                needsPlayerStartForActiveUtterance = false
            }
            throw error
        }
    }

    func markProducerFinished(utteranceID: UUID) {
        if activeUtterance?.utteranceID == utteranceID {
            needsPlayerStartForActiveUtterance = false
        }
        if let player {
            player.markProducerFinished(utteranceID: utteranceID)
        } else {
            if activeUtterance?.utteranceID == utteranceID {
                activeUtterance = nil
            }
            if let cb = onPlaybackCompleted {
                Task { @MainActor in cb(utteranceID) }
            }
        }
    }

    func pause() {
        if var active = activeUtterance, !active.hasEnqueuedChunk {
            active.startPaused = true
            activeUtterance = active
        }
        player?.pause()
    }

    func resume() {
        if var active = activeUtterance, !active.hasEnqueuedChunk {
            active.startPaused = false
            activeUtterance = active
        }
        player?.resume()
    }

    func stop() {
        activeUtterance = nil
        needsPlayerStartForActiveUtterance = false
        if let nextRate = pendingSampleRate {
            pendingSampleRate = nil
            if abs(nextRate - sampleRate) > 0.5 {
                sampleRate = nextRate
                player?.shutdownEngine(cancelActiveToken: true)
                player = nil
                return
            }
        }
        player?.stop()
    }

    func teardownEngine() {
        activeUtterance = nil
        needsPlayerStartForActiveUtterance = false
        if let nextRate = pendingSampleRate {
            pendingSampleRate = nil
            sampleRate = nextRate
        }
        player?.shutdownEngine(cancelActiveToken: true)
        player = nil
    }

    func resetForMediaServicesReset() {
        teardownEngine()
    }

    func currentClockAnchor() -> AmadeusClockAnchorSnapshot? {
        guard let anchor = player?.currentClockAnchor() else { return nil }
        return AmadeusClockAnchorSnapshot(
            utteranceID: anchor.utteranceID,
            playedSamples: anchor.playedSamples,
            scheduledSamples: anchor.scheduledSamples,
            outputLatencySeconds: anchor.outputLatencySeconds,
            isPlaying: anchor.isPlaying,
            isStarved: anchor.isStarved
        )
    }

    private func ensurePlayer() throws -> AmadeusAudioStreamPlayer {
        if let player { return player }
        let safePendingChunks = max(16, AmadeusPerformanceScheduler.defaultPlayerQueueAheadLimit + 4)
        let created = try playerFactory(sampleRate, safePendingChunks)
        created.onFirstChunkBuffered = onFirstChunkBuffered
        created.onPlaybackStarted = onPlaybackStarted
        created.onStarvationChanged = onStarvationChanged
        created.onPlaybackCompleted = onPlaybackCompleted
        created.onMouthCloseRequired = onMouthCloseRequired
        self.player = created
        return created
    }
}
// END AmadeusCoreAudioPlayerAdapter

@MainActor
private final class Live2DControllerAdapter: AmadeusLive2DInterface {
    private let controller: Live2DController

    init(controller: Live2DController) {
        self.controller = controller
    }

    var webGeneration: UInt64 { controller.webGeneration }

    func applyPerformanceCue(expression: String?, motionGroup: String?, expectedGeneration: UInt64?) {
        controller.applyPerformanceCue(expression: expression, motionGroup: motionGroup, expectedGeneration: expectedGeneration)
    }

    func resetExpression() {
        controller.resetExpression()
    }

    func resetMotionToNormal(expectedGeneration: UInt64?) {
        controller.resetMotionToNormal(expectedGeneration: expectedGeneration)
    }

    func startLipSync(utteranceID: UUID, expectedGeneration: UInt64?) {
        controller.startLipSync(utteranceID: utteranceID, expectedGeneration: expectedGeneration)
    }

    func pushLipSyncChunk(
        utteranceID: UUID,
        chunkIndex: Int,
        startSample: Int64,
        sampleRate: Int,
        sampleCount: Int,
        envelopeHz: Double,
        mouth: [Float],
        expectedGeneration: UInt64?
    ) {
        controller.pushLipSyncChunk(
            utteranceID: utteranceID,
            chunkIndex: chunkIndex,
            startSample: startSample,
            sampleRate: sampleRate,
            sampleCount: sampleCount,
            envelopeHz: envelopeHz,
            mouth: mouth,
            expectedGeneration: expectedGeneration
        )
    }

    func updateLipSyncAnchor(_ anchor: AmadeusClockAnchorSnapshot, expectedGeneration: UInt64?) {
        controller.updateLipSyncAnchor(
            utteranceID: anchor.utteranceID,
            playedSamples: anchor.playedSamples,
            scheduledSamples: anchor.scheduledSamples,
            outputLatencySeconds: anchor.outputLatencySeconds,
            isPlaying: anchor.isPlaying,
            isStarved: anchor.isStarved,
            expectedGeneration: expectedGeneration
        )
    }

    func stopLipSync(utteranceID: UUID?) {
        controller.stopLipSync(utteranceID: utteranceID)
    }
}

@MainActor
private final class AudioSessionCoordinatorAdapter: AmadeusAudioSessionInterface {
    var isCapturing: Bool { AudioSessionCoordinator.shared.isCapturing }
    func beginReplyTTS() { AudioSessionCoordinator.shared.begin(.replyTTS) }
    func endReplyTTS() { AudioSessionCoordinator.shared.end(.replyTTS) }
}

// MARK: - Detached Bundle Loader Result

private struct LoadedGSVBundle: @unchecked Sendable {
    let bundleURL: URL
    let manifest: VoiceBundleManifest
    let worker: AmadeusGSVWorker
    let pBundle: Int
    let worstCaseVoice: String
    let headroomWarning: String?
}

// MARK: - App-Level Service

/// Singleton coordinator owning Amadeus offline Japanese TTS (`GSVKit`), Live2D WebScene,
/// `PerformLock` scheduling, `AudioSessionCoordinator` arbitration, and memory/background lifecycle.
@MainActor
final class AmadeusSpeechService: ObservableObject {
    static let shared = AmadeusSpeechService()

    static let enabledPreferenceKey = "amadeus.speech.enabled"
    static let live2DBackgroundPreferenceKey = "amadeus.live2d.background.enabled"

    private static let maxDiagnosticLines = 40
    private nonisolated static let recommendedSafeTargetPhones = 48

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledPreferenceKey)
            registerSystemObservers()
            reconcileResources()
        }
    }

    @Published var live2DBackgroundEnabled: Bool {
        didSet {
            guard live2DBackgroundEnabled != oldValue else { return }
            UserDefaults.standard.set(live2DBackgroundEnabled, forKey: Self.live2DBackgroundPreferenceKey)
            registerSystemObservers()
            if !live2DBackgroundEnabled {
                live2DController.destroySharedWebView()
            }
            reconcileLive2DActiveState()
        }
    }

    /// Always-on in production: multi-segment `amadeus_perform` queuing has replaced the legacy toggle.
    let multiSegmentQueueEnabled: Bool = true
    /// Disabled by default in production so `TurnCurtainBarrier` enforces the 30.0s synthesis timeout.
    let disableBarrierTimeout: Bool = false

    @Published private(set) var isBusy: Bool = false
    @Published private(set) var statusText: String = "未启用"
    @Published private(set) var isVoicePerformanceAvailable: Bool = false
    @Published private(set) var isWebSceneReady: Bool = false
    @Published private(set) var isPausedByFullscreenOverlay: Bool = false
    @Published private(set) var recentDiagnostics: [String] = []

    let live2DController = Live2DController()

    private var worker: AmadeusGSVWorker?
    private var loadedBundleURL: URL?
    private var activeVoicePackLease: PackLease?
    private var workerBox: DynamicWorkerBox?
    private var coreAudioPlayerAdapter: CoreAudioPlayerAdapter?
    private var scheduler: AmadeusPerformanceScheduler?
    private var lifecycleTask: Task<Void, Never>?
    private var activeLoadTask: Task<LoadedGSVBundle, Error>?
    private var pendingLoadLatch: PendingBundleLoadLatch?
    private var reconcileGeneration: UInt64 = 0
    private let warmupController = WarmupCancellationController()
    private var cancellables: Set<AnyCancellable> = []
    private var observersRegistered = false
    private var started = false
    private var isSceneActive = true
    private var isChatVisible = false
    private var visibleSessionId: String?
    private var visibleDraftId: String?
    private var lastConversationIdentity: String?

    private init() {
        let defaults = UserDefaults.standard
        self.enabled = defaults.bool(forKey: Self.enabledPreferenceKey)
        if defaults.object(forKey: Self.live2DBackgroundPreferenceKey) != nil {
            self.live2DBackgroundEnabled = defaults.bool(forKey: Self.live2DBackgroundPreferenceKey)
        } else {
            self.live2DBackgroundEnabled = true
        }

        if !self.enabled {
            self.statusText = "未启用"
            self.isVoicePerformanceAvailable = false
        } else {
            let hasPack = Self.hasInstalledVoicePackOnDisk()
            self.isVoicePerformanceAvailable = hasPack
            if !hasPack {
                self.statusText = "已开启 · 未导入 .gsvbundle 语音包（当前对话不触发语音）"
            }
        }

        wireControllerCallbacks()
    }

    func setEnabled(_ value: Bool) {
        enabled = value
    }

    func setLive2DBackgroundEnabled(_ value: Bool) {
        live2DBackgroundEnabled = value
    }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        registerSystemObservers()
        if enabled {
            reconcileResources()
        }
    }

    // MARK: - Scene, Chat View & Session Lifecycle

    func handleSceneActiveChanged(_ active: Bool) {
        let wasActive = isSceneActive
        isSceneActive = active
        if wasActive, !active {
            handleAppBackgrounded(reason: "app_background")
        } else if !wasActive, active, enabled, !isBusy, let activeWorker = worker {
            scheduleWarmup(for: activeWorker, reason: "foreground_return", reconcileGen: reconcileGeneration)
        }
        reconcileLive2DActiveState()
    }

    func setFullscreenOverlayPaused(_ paused: Bool) {
        guard paused != isPausedByFullscreenOverlay else { return }
        isPausedByFullscreenOverlay = paused
        appendDiagnostic("fullscreen overlay pause=\(paused)")
        reconcileLive2DActiveState()
    }

    func handleChatViewVisibilityChanged(sessionId: String?, draftId: String? = nil, isVisible: Bool) {
        var shouldResetCharacter = false
        if isVisible {
            if let prev = visibleSessionId, prev != sessionId {
                stopIfOwnedBy(sessionId: prev, reason: "session_switched")
            }
            isChatVisible = true
            visibleSessionId = sessionId
            visibleDraftId = draftId
            let newIdentity = sessionId ?? draftId
            if sessionId == nil {
                // Opening a new draft session (e.g. New Chat from Home or "..." menu).
                shouldResetCharacter = true
            } else if newIdentity != lastConversationIdentity {
                // Switching to a different persisted session.
                shouldResetCharacter = true
            }
            lastConversationIdentity = newIdentity
        } else {
            if let sid = sessionId {
                stopIfOwnedBy(sessionId: sid, reason: "chat_view_disappeared")
            }
            let matchesCurrent: Bool
            if let sid = sessionId {
                matchesCurrent = (visibleSessionId == sid) || (visibleSessionId == nil && visibleDraftId == nil)
            } else {
                matchesCurrent = (visibleSessionId == nil) && (visibleDraftId == nil || visibleDraftId == draftId)
            }
            if matchesCurrent {
                isChatVisible = false
                isPausedByFullscreenOverlay = false
                visibleSessionId = nil
                visibleDraftId = nil
            }
        }
        reconcileLive2DActiveState()
        if shouldResetCharacter {
            live2DController.resetToDefaultIfNeeded()
        }
    }

    func handleSessionIdChanged(from oldSessionId: String?, to newSessionId: String?) {
        guard oldSessionId != newSessionId else { return }
        stopIfOwnedBy(sessionId: oldSessionId, reason: "session_switched")
        if oldSessionId == nil, let newSessionId {
            // Draft-to-real-session promotion on first Send: same conversation being persisted.
            // Only update identity when the currently visible chat is a draft so incoming views'
            // pre-appear VM setup never masks a real session switch.
            if isChatVisible && visibleSessionId == nil {
                visibleSessionId = newSessionId
                lastConversationIdentity = newSessionId
            }
            return
        }
        if isChatVisible {
            visibleSessionId = newSessionId
        }
        if let newSessionId, newSessionId != lastConversationIdentity {
            lastConversationIdentity = newSessionId
            if isChatVisible {
                live2DController.resetToDefaultIfNeeded()
            }
        }
    }

    func resetCharacterToDefaultIfNeeded() {
        live2DController.resetToDefaultIfNeeded()
    }

    func onNewUserTurnStarted(sessionId: String?, turnID: UUID) {
        scheduler?.onNewUserTurnStarted(sessionId: sessionId, turnID: turnID)
    }

    func stopIfOwnedBy(sessionId: String?, reason: String = "session_cancelled") {
        scheduler?.stopIfOwnedBy(sessionId: sessionId, reason: reason)
    }

    func stopAll(reason: String = "manual_stop") {
        scheduler?.stopAll(reason: reason)
    }

    func unloadCachesManually() {
        warmupController.cancelCurrent()
        let activeWorker = worker
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let activeWorker {
                await activeWorker.evictIdleCaches(level: .softBuckets(releaseKVState: true))
                let snapshot = activeWorker.pipeline.memoryManager.metricsSnapshot()
                self.appendDiagnostic(
                    "manual softBuckets evict -> residentBuckets=\(snapshot.residentBucketCount) kvResident=\(snapshot.hasResidentKVState)"
                )
                serviceLogger.info(
                    "[Amadeus] manual softBuckets cache eviction completed residentBuckets=\(snapshot.residentBucketCount) kvResident=\(snapshot.hasResidentKVState)"
                )
            } else {
                self.appendDiagnostic("manual evictIdleCaches (worker idle)")
            }
        }
    }

    // MARK: - Turn Scheduling Entry

    func submitPerformance(
        _ request: AmadeusPerformRequest,
        noticeHandler: @escaping @MainActor (String) -> Void
    ) -> (outcome: AmadeusPerformDispatchOutcome, barrier: TurnCurtainBarrier?) {
        startIfNeeded()
        ensureSchedulerInitialized()
        // Hop 0 -> Hop 1 peak-shaving: if RAG E5 model is resident and available headroom drops below
        // 600 MiB right before TTS synthesis, evict idle RAG to `.standby` so GSVKit + Core ML never spike jetsam.
        if os_proc_available_memory() < 600 * 1024 * 1024,
           CharacterRAGService.shared.state == .ready {
            appendDiagnostic("low memory headroom (<600 MiB) before TTS -> requesting RAG idle eviction")
            CharacterRAGService.shared.requestIdleEvictionIfNeeded(reason: "tts_headroom")
        }
        guard let scheduler else {
            return (.busySkipped(reason: "scheduler_unavailable"), nil)
        }
        return scheduler.submit(request, noticeHandler: noticeHandler)
    }

    // MARK: - Setup & Resource Management

    private func ensureSchedulerInitialized() {
        if scheduler != nil { return }

        let placeholder = MissingBundleWorkerAdapter(
            errorDescription: enabled
                ? "正在加载本地语音包（.gsvbundle），请稍候"
                : "Amadeus 语音已关闭"
        )
        let box = DynamicWorkerBox(initial: placeholder)
        if let existingWorker = worker {
            box.replace(makeWorkerAdapter(for: existingWorker))
        } else if enabled, let latch = pendingLoadLatch {
            box.replace(PendingBundleLoadWorkerAdapter(latch: latch) {
                box.currentInner()
            })
        }
        self.workerBox = box

        let playerAdapter = CoreAudioPlayerAdapter()
        if let existingWorker = worker {
            playerAdapter.configureSampleRate(Double(existingWorker.pipeline.manifest.audio.sampleRate))
        }
        self.coreAudioPlayerAdapter = playerAdapter

        let sched = AmadeusPerformanceScheduler(
            worker: box,
            player: playerAdapter,
            live2D: Live2DControllerAdapter(controller: live2DController),
            audioSession: AudioSessionCoordinatorAdapter(),
            barrierSynthesisTimeout: TurnCurtainBarrier.defaultSynthesisTimeout,
            minInterSegmentGapMs: AmadeusPerformanceScheduler.defaultMinInterSegmentGapMs,
            postPerformIdleResetDelayMs: AmadeusPerformanceScheduler.defaultPostPerformIdleResetDelayMs,
            outputLatencyProvider: { AVAudioSession.sharedInstance().outputLatency }
        )
        if let existingWorker = worker {
            sched.updateSampleRate(existingWorker.pipeline.manifest.audio.sampleRate)
        }
        sched.multiSegmentQueueEnabled = multiSegmentQueueEnabled
        sched.disableBarrierTimeout = disableBarrierTimeout
        sched.onStateChanged = { [weak self] busy, note in
            guard let self else { return }
            self.isBusy = busy
            if let note {
                self.statusText = self.enabled ? note : "未启用"
            }
        }
        sched.onDiagnostic = { [weak self] line in
            self?.appendDiagnostic(line)
        }
        self.scheduler = sched
    }

    private func makeWorkerAdapter(for synthWorker: AmadeusGSVWorker) -> GSVSynthesisWorkerAdapter {
        GSVSynthesisWorkerAdapter(
            worker: synthWorker,
            onBeforeSynthesis: { [warmupController] in
                warmupController.cancelCurrent()
            },
            diagnosticSink: { [weak self] line in
                Task { @MainActor [weak self] in
                    self?.appendDiagnostic(line)
                }
            }
        )
    }

    private func settlePendingLoadLatch(_ latch: PendingBundleLoadLatch?) {
        guard let latch else { return }
        if pendingLoadLatch === latch {
            pendingLoadLatch = nil
        }
        latch.resolve()
        refreshVoicePerformanceAvailability()
    }

    private func refreshVoicePerformanceAvailability() {
        let next = AmadeusVoiceAvailabilityGate.isAvailable(
            enabled: enabled,
            hasLoadedWorker: worker != nil,
            isLoadPending: pendingLoadLatch != nil,
            hasInstalledPackOnDisk: Self.hasInstalledVoicePackOnDisk()
        )
        if isVoicePerformanceAvailable != next {
            isVoicePerformanceAvailable = next
        }
    }

    private func reconcileResources() {
        reconcileLive2DActiveState()
        reconcileGeneration &+= 1
        let myGeneration = reconcileGeneration

        let myLatch: PendingBundleLoadLatch?
        if !enabled {
            warmupController.cancelCurrent()
            activeLoadTask?.cancel()
            activeLoadTask = nil
            stopAll(reason: "service_disabled")
            coreAudioPlayerAdapter?.teardownEngine()
            workerBox?.replace(MissingBundleWorkerAdapter(errorDescription: "Amadeus 语音已关闭"))
            let oldLatch = pendingLoadLatch
            pendingLoadLatch = nil
            oldLatch?.resolve()
            myLatch = nil
            statusText = "未启用"
            refreshVoicePerformanceAvailability()
        } else {
            // Always guard `workerBox` behind `PendingBundleLoadWorkerAdapter` until `lifecycleTask`
            // confirms `existingWorker` or completes loading and settles `myLatch` (prevents a rapid
            // `true -> false -> true` toggle from leaving `"Amadeus 语音已关闭"` in `workerBox`).
            let latch = pendingLoadLatch ?? PendingBundleLoadLatch()
            pendingLoadLatch = latch
            if let box = workerBox {
                box.replace(PendingBundleLoadWorkerAdapter(latch: latch) {
                    box.currentInner()
                })
            }
            myLatch = latch
            refreshVoicePerformanceAvailability()
        }

        let previous = lifecycleTask
        lifecycleTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else {
                myLatch?.resolve()
                return
            }

            // If superseded by a newer reconcileResources() call, let the latest generation own settlement.
            guard self.reconcileGeneration == myGeneration else {
                if let myLatch, self.pendingLoadLatch !== myLatch {
                    myLatch.resolve()
                }
                return
            }

            if !self.enabled {
                self.coreAudioPlayerAdapter?.teardownEngine()
                if let currentWorker = self.worker {
                    self.worker = nil
                    self.loadedBundleURL = nil
                    self.workerBox?.replace(MissingBundleWorkerAdapter(errorDescription: "Amadeus 语音已关闭"))
                    await currentWorker.shutdownAndDrain()
                    self.activeVoicePackLease?.release()
                    self.activeVoicePackLease = nil
                    self.appendDiagnostic("GSVKit worker shutdownAndDrain completed (disabled)")
                    guard self.reconcileGeneration == myGeneration else {
                        if let myLatch, self.pendingLoadLatch !== myLatch {
                            myLatch.resolve()
                        }
                        return
                    }
                } else {
                    self.activeVoicePackLease?.release()
                    self.activeVoicePackLease = nil
                    self.workerBox?.replace(MissingBundleWorkerAdapter(errorDescription: "Amadeus 语音已关闭"))
                }
                self.coreAudioPlayerAdapter?.teardownEngine()
                self.statusText = "未启用"
                self.settlePendingLoadLatch(myLatch)
                return
            }

            self.ensureSchedulerInitialized()

            guard let resolvedSource = Self.resolveGSVBundleSource() else {
                if let oldWorker = self.worker {
                    self.stopAll(reason: "voice_pack_changed")
                    self.coreAudioPlayerAdapter?.teardownEngine()
                    self.worker = nil
                    self.loadedBundleURL = nil
                    await oldWorker.shutdownAndDrain()
                    self.activeVoicePackLease?.release()
                    self.activeVoicePackLease = nil
                    guard self.reconcileGeneration == myGeneration else {
                        if let myLatch, self.pendingLoadLatch !== myLatch {
                            myLatch.resolve()
                        }
                        return
                    }
                } else {
                    self.activeVoicePackLease?.release()
                    self.activeVoicePackLease = nil
                }
                let missingMessage = "未找到 .gsvbundle 语音包（请在设置中导入语音包）"
                self.workerBox?.replace(MissingBundleWorkerAdapter(errorDescription: missingMessage))
                self.statusText = "已开启 · 未导入 .gsvbundle 语音包（当前对话不触发语音）"
                self.appendDiagnostic("missing .gsvbundle directory")
                self.settlePendingLoadLatch(myLatch)
                return
            }

            let bundleURL = resolvedSource.bundleURL
            let candidateLease = resolvedSource.lease

            // Already mounted on the same bundle URL and active.
            if let existingWorker = self.worker, self.loadedBundleURL == bundleURL {
                candidateLease?.release()
                let manifest = existingWorker.pipeline.manifest
                self.coreAudioPlayerAdapter?.configureSampleRate(Double(manifest.audio.sampleRate))
                self.scheduler?.updateSampleRate(manifest.audio.sampleRate)
                self.workerBox?.replace(self.makeWorkerAdapter(for: existingWorker))
                self.settlePendingLoadLatch(myLatch)
                if !self.isBusy,
                   existingWorker.pipeline.memoryManager.metricsSnapshot().residentBucketCount == 0 {
                    self.scheduleWarmup(for: existingWorker, reason: "remount", reconcileGen: myGeneration)
                }
                return
            }

            // Drain the previous worker and release its lease BEFORE launching `loadTask` for the
            // incoming bundle so we never hold 2x GSVKit workers in RAM simultaneously and never kill
            // new turns waiting on `myLatch` for the incoming bundle.
            if let previousWorker = self.worker {
                self.stopAll(reason: "voice_pack_changed")
                self.coreAudioPlayerAdapter?.teardownEngine()
                self.worker = nil
                self.loadedBundleURL = nil
                await previousWorker.shutdownAndDrain()
                self.activeVoicePackLease?.release()
                self.activeVoicePackLease = nil
                guard self.enabled, self.reconcileGeneration == myGeneration else {
                    candidateLease?.release()
                    self.appendDiagnostic("aborted bundle load after disable/supersede during previousWorker drain")
                    if let myLatch, self.pendingLoadLatch !== myLatch {
                        myLatch.resolve()
                    }
                    return
                }
            } else if let staleLease = self.activeVoicePackLease {
                self.activeVoicePackLease = nil
                staleLease.release()
            }

            if let box = self.workerBox, let myLatch {
                box.replace(PendingBundleLoadWorkerAdapter(latch: myLatch) {
                    box.currentInner()
                })
            }

            let displayLabel = candidateLease?.descriptor.displayName ?? bundleURL.lastPathComponent
            self.statusText = "正在加载本地语音包（\(displayLabel)）…"
            let start = Date()
            let loadTask = Task.detached(priority: .userInitiated) {
                try await Self.loadAndValidateBundleOffMainActor(bundleURL: bundleURL)
            }
            self.activeLoadTask = loadTask

            do {
                let loaded = try await loadTask.value
                self.activeLoadTask = nil

                // Race guard: if user disabled Amadeus or superseded this load mid-flight,
                // immediately drain the new worker so nothing leaks, then release its lease.
                guard self.enabled, self.reconcileGeneration == myGeneration else {
                    await loaded.worker.shutdownAndDrain()
                    candidateLease?.release()
                    self.appendDiagnostic("discarded loaded GSVKit worker after disable/supersede race")
                    if let myLatch, self.pendingLoadLatch !== myLatch {
                        myLatch.resolve()
                    }
                    return
                }

                let sampleRate = loaded.manifest.audio.sampleRate
                self.activeVoicePackLease = candidateLease
                self.worker = loaded.worker
                self.loadedBundleURL = loaded.bundleURL
                self.coreAudioPlayerAdapter?.configureSampleRate(Double(sampleRate))
                self.scheduler?.updateSampleRate(sampleRate)
                self.workerBox?.replace(self.makeWorkerAdapter(for: loaded.worker))
                self.settlePendingLoadLatch(myLatch)

                let elapsedMs = Int(Date().timeIntervalSince(start) * 1_000)
                let label = loaded.manifest.displayName ?? loaded.manifest.bundleID
                if !self.isBusy {
                    self.statusText = "就绪（\(label) · \(sampleRate)Hz · \(elapsedMs) ms）"
                }
                self.appendDiagnostic(
                    "GSVKit bundle ready: \(loaded.bundleURL.lastPathComponent) sr=\(sampleRate)Hz voices=\(loaded.manifest.voices.prompts.count) P_bundle=\(loaded.pBundle) (worst=\(loaded.worstCaseVoice)) in \(elapsedMs) ms"
                )
                serviceLogger.info(
                    "[Amadeus] GSVKit bundle ready id=\(loaded.manifest.bundleID) sr=\(sampleRate) P_bundle=\(loaded.pBundle) elapsed_ms=\(elapsedMs)"
                )
                if let warning = loaded.headroomWarning {
                    self.appendDiagnostic(warning)
                    serviceLogger.warning("[Amadeus] \(warning)")
                }
                if !self.isBusy {
                    self.scheduleWarmup(for: loaded.worker, reason: "startup", reconcileGen: myGeneration)
                }
            } catch {
                self.activeLoadTask = nil
                candidateLease?.release()
                if !self.enabled || error is CancellationError || self.reconcileGeneration != myGeneration {
                    if let myLatch, self.pendingLoadLatch !== myLatch {
                        myLatch.resolve()
                    }
                    return
                }
                if let oldWorker = self.worker {
                    self.stopAll(reason: "voice_pack_changed")
                    self.coreAudioPlayerAdapter?.teardownEngine()
                    self.worker = nil
                    self.loadedBundleURL = nil
                    await oldWorker.shutdownAndDrain()
                    self.activeVoicePackLease?.release()
                    self.activeVoicePackLease = nil
                    guard self.reconcileGeneration == myGeneration else {
                        if let myLatch, self.pendingLoadLatch !== myLatch {
                            myLatch.resolve()
                        }
                        return
                    }
                }
                let reason = error.localizedDescription
                self.workerBox?.replace(MissingBundleWorkerAdapter(errorDescription: reason))
                self.statusText = "语音包加载失败：\(reason)"
                self.appendDiagnostic("GSVKit bundle load failed: \(reason)")
                serviceLogger.error("[Amadeus] GSVKit bundle load failed: \(error)")
                self.settlePendingLoadLatch(myLatch)
            }
        }
    }

    nonisolated private static func loadAndValidateBundleOffMainActor(bundleURL: URL) async throws -> LoadedGSVBundle {
        try Task.checkCancellation()

        let manifestURL = bundleURL.appendingPathComponent("bundle_manifest.json", isDirectory: false)
        let manifest = try VoiceBundleManifest.load(from: manifestURL)
        try Task.checkCancellation()

        guard !manifest.voices.prompts.isEmpty else {
            throw AmadeusBundleLoadError.emptyVoiceCatalog
        }

        let voiceStore = VoicePromptStore(bundleURL: bundleURL, manifest: manifest)
        var pBundle = Int.max
        var worstVoice = manifest.voices.defaultVoice

        // Inspect ALL voices in the bundle and enforce P_bundle = min_v safeMaxTargetPhones(v).
        for voiceName in manifest.voices.prompts.keys.sorted() {
            try Task.checkCancellation()
            let prompt = try voiceStore.loadPrompt(named: voiceName)
            let promptPhoneCount = try prompt.withInt32Tensor("prompt_phone_ids") { buf, _ in buf.count }
            let promptCodeCount = try prompt.withInt32Tensor("prompt_codes") { buf, _ in buf.count }
            let pSafe = AmadeusVITSPipeline.safeMaxTargetPhones(
                manifest: manifest,
                promptPhoneCount: promptPhoneCount,
                promptCodeCount: promptCodeCount
            )
            if pSafe < pBundle {
                pBundle = pSafe
                worstVoice = voiceName
            }
        }

        let minimumSafe = AmadeusVITSPipeline.minimumSafeTargetPhones
        guard pBundle >= minimumSafe else {
            throw AmadeusBundleLoadError.insufficientTargetPhoneBudget(
                voiceName: worstVoice,
                pBundle: pBundle,
                minimum: minimumSafe
            )
        }

        let headroomWarning: String?
        if pBundle < Self.recommendedSafeTargetPhones {
            headroomWarning = "警告：语音包参考音频偏长（音色 \(worstVoice) P_bundle=\(pBundle) < 推荐值 \(Self.recommendedSafeTargetPhones)），长句将被更频繁分段"
        } else {
            headroomWarning = nil
        }

        guard OpenJTalkLabelProvider.isNativeBackendAvailable else {
            throw AmadeusBundleLoadError.openJTalkUnavailable
        }
        guard let dictionaryURL = Self.locateOpenJTalkDictionary(bundleURL: bundleURL, manifest: manifest) else {
            throw AmadeusBundleLoadError.dictionaryNotFound(bundleURL)
        }
        let userDictURL = Self.locateUserDictionary(bundleURL: bundleURL)

        try Task.checkCancellation()
        let backend = InstrumentedCoreMLBackend()
        let frontend = try AmadeusJapaneseFrontend(
            dictionaryURL: dictionaryURL,
            userDictionaryURL: userDictURL,
            maxTargetPhones: pBundle
        )
        let hostMemoryPolicy = Self.makeHostMemoryPolicy(from: manifest.memoryPolicy)
        let memoryManager = MemoryBudgetManager<InstrumentedCoreMLBackend>(policy: hostMemoryPolicy)
        let pipeline = try AmadeusVITSPipeline(
            manifest: manifest,
            bundleURL: bundleURL,
            backend: backend,
            frontend: frontend,
            memoryManager: memoryManager,
            voiceStore: voiceStore
        )
        let synthWorker = SerialSynthesisWorker(pipeline: pipeline)

        if Task.isCancelled {
            await synthWorker.shutdownAndDrain()
            throw CancellationError()
        }

        do {
            try await synthWorker.preloadVoice()
        } catch {
            await synthWorker.shutdownAndDrain()
            throw error
        }

        if Task.isCancelled {
            await synthWorker.shutdownAndDrain()
            throw CancellationError()
        }

        return LoadedGSVBundle(
            bundleURL: bundleURL,
            manifest: manifest,
            worker: synthWorker,
            pBundle: pBundle,
            worstCaseVoice: worstVoice,
            headroomWarning: headroomWarning
        )
    }

    /// Construct the host-overridden `MemoryPolicySpec`:
    /// - Disables `VITSPipeline`'s speculative `prewarmQueue` (`prewarm.enabled = false`) so
    ///   `MemoryBudgetManager.canPrewarmNextBucket()` returns `false` before spawning any `InFlightLoad`
    ///   (eliminating misprediction Core ML loader serialization and GPU `step` contention).
    /// - Raises `maxResidentBuckets` to at least `3` to eliminate `128/192/256` LRU bucket thrashing.
    nonisolated private static func makeHostMemoryPolicy(
        from base: VoiceBundleManifest.MemoryPolicySpec
    ) -> VoiceBundleManifest.MemoryPolicySpec {
        struct PolicyOverride: Encodable {
            struct PrewarmOverride: Encodable {
                let enabled: Bool
                let strategy: String?
                let min_available_mb: Int?
            }

            let max_resident_buckets: Int
            let prewarm: PrewarmOverride
            let kv_state: VoiceBundleManifest.MemoryPolicySpec.KVStateSpec
            let scratch_pool_max_mb: Int?
            let pressure_response: VoiceBundleManifest.MemoryPolicySpec.PressureResponseSpec
        }

        let override = PolicyOverride(
            max_resident_buckets: max(3, base.maxResidentBuckets),
            prewarm: .init(
                enabled: false,
                strategy: base.prewarm.strategy,
                min_available_mb: base.prewarm.minAvailableMB
            ),
            kv_state: base.kvState,
            scratch_pool_max_mb: base.scratchPoolMaxMB,
            pressure_response: base.pressureResponse
        )
        guard let data = try? JSONEncoder().encode(override),
              let decoded = try? JSONDecoder().decode(VoiceBundleManifest.MemoryPolicySpec.self, from: data) else {
            return base
        }
        return decoded
    }

    // MARK: - Cooperatively-Cancellable Base & Bucket Warmup

    /// Schedule granular, cooperatively-cancellable warmup on `worker.inferenceQueue` split into
    /// individual async work items so any incoming real synthesis, disable, backgrounding, or memory
    /// warning preempts immediately between models/buckets:
    /// - **Phase W1 (`.pinnedBase`)**: `semantic_step` (+ KV state allocation) and `vocoder` (~4s ANE cold load).
    /// - **Phase W2 (`.bucketed`, gated on `>= 500 MiB` headroom)**: best prefill bucket (prefer `384`)
    ///   and common acoustic buckets (`128`, `192` intersected with manifest).
    private func scheduleWarmup(
        for targetWorker: AmadeusGSVWorker,
        reason: String,
        reconcileGen: UInt64
    ) {
        let manifest = targetWorker.pipeline.manifest
        guard case .vits(let vitsConfig) = manifest.pipeline,
              let semanticArtifact = manifest.artifacts[vitsConfig.semantic.artifact],
              let acousticArtifact = manifest.artifacts[vitsConfig.acoustic.artifact],
              let vocoderArtifact = manifest.artifacts[vitsConfig.vocoder.artifact] else {
            return
        }

        let token = warmupController.beginNewToken()
        let startNs = DispatchTime.now().uptimeNanoseconds
        let bundleURL = targetWorker.pipeline.bundleURL
        let stepFnName = vitsConfig.semantic.functions.step
        let vocoderFnName = vitsConfig.vocoder.function ?? "main"
        let kvCapacity = semanticArtifact.state?.kvCapacity ?? 1024
        let kvDType = semanticArtifact.state?.dtype ?? .fp16

        let prefillBucket = AmadeusWarmupPlanSelector.selectPrefillBucket(from: vitsConfig.semantic.prefillBuckets)
        let acousticBuckets = AmadeusWarmupPlanSelector.selectAcousticBuckets(from: vitsConfig.acoustic.buckets)

        if reason == "startup", !isBusy {
            statusText = "正在预热核心模型…"
        }

        final class WarmupProgress: @unchecked Sendable {
            private let lock = NSLock()
            private var loadedItems: [String] = []
            private var skippedW2: Bool = false

            func recordLoaded(_ name: String) {
                lock.lock()
                loadedItems.append(name)
                lock.unlock()
            }

            func markSkippedW2() {
                lock.lock()
                skippedW2 = true
                lock.unlock()
            }

            func snapshot() -> (loaded: [String], skippedW2: Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (loadedItems, skippedW2)
            }
        }

        let progress = WarmupProgress()
        let queue = targetWorker.inferenceQueue

        // Phase W1a: semantic_step (.pinnedBase) + optional KV state allocation (uses cached step MLModel).
        queue.async { [weak targetWorker] in
            guard let targetWorker, !token.isCancelled else { return }
            let mm = targetWorker.pipeline.memoryManager
            guard !mm.monitor.hasPendingPressure else { return }
            // Clear any stale `pendingReleaseAll` flag (e.g. from `low_memory_iphone`'s
            // `release_all_models` background/critical action) before pinning/unpinning warmup buckets.
            mm.beginUtterance()
            let backend = targetWorker.pipeline.backend
            let wasResident = mm.isResident(stageID: "semantic_step", functionName: stepFnName)
            do {
                try MemoryBudgetManager<InstrumentedCoreMLBackend>.withAutoreleasePool {
                    try mm.withPinnedBucket(
                        stageID: "semantic_step",
                        artifact: semanticArtifact,
                        bundleURL: bundleURL,
                        functionName: stepFnName,
                        computeUnits: semanticArtifact.computeUnits,
                        backend: backend,
                        residency: .pinnedBase
                    ) { _ in
                        if !token.isCancelled, mm.policy.kvState.retainBetweenUtterances {
                            try mm.withPinnedKVState(
                                artifact: semanticArtifact,
                                bundleURL: bundleURL,
                                capacity: kvCapacity,
                                dtype: kvDType,
                                backend: backend
                            ) { _ in }
                        }
                    }
                }
                if !wasResident {
                    progress.recordLoaded(stepFnName)
                }
            } catch {
                serviceLogger.warning("[Amadeus] warmup(\(reason)) \(stepFnName) failed: \(error.localizedDescription)")
            }
        }

        // Phase W1b: vocoder (.pinnedBase) — eliminates ~4.0s ANE cold load from Utterance #1.
        queue.async { [weak targetWorker] in
            guard let targetWorker, !token.isCancelled else { return }
            let mm = targetWorker.pipeline.memoryManager
            guard !mm.monitor.hasPendingPressure else { return }
            let backend = targetWorker.pipeline.backend
            let wasResident = mm.isResident(stageID: "vocoder", functionName: vocoderFnName)
            do {
                try MemoryBudgetManager<InstrumentedCoreMLBackend>.withAutoreleasePool {
                    try mm.withPinnedBucket(
                        stageID: "vocoder",
                        artifact: vocoderArtifact,
                        bundleURL: bundleURL,
                        functionName: vocoderFnName,
                        computeUnits: vocoderArtifact.computeUnits,
                        backend: backend,
                        residency: .pinnedBase
                    ) { _ in }
                }
                if !wasResident {
                    progress.recordLoaded("vocoder")
                }
            } catch {
                serviceLogger.warning("[Amadeus] warmup(\(reason)) vocoder failed: \(error.localizedDescription)")
            }
        }

        // Phase W2: Optional common buckets (.bucketed), each an individual cancellable item gated on >= 500 MiB headroom.
        var w2Steps: [(stageID: String, artifact: VoiceBundleManifest.ArtifactSpec, fnName: String)] = []
        if let prefillBucket {
            let fnName = VoiceBundleManifest.resolveBucketTemplate(vitsConfig.semantic.functions.prefill, bucket: prefillBucket)
            w2Steps.append(("semantic_prefill", semanticArtifact, fnName))
        }
        for bucket in acousticBuckets {
            let priorFn = VoiceBundleManifest.resolveBucketTemplate(vitsConfig.acoustic.functions.prior, bucket: bucket)
            let flowFn = VoiceBundleManifest.resolveBucketTemplate(vitsConfig.acoustic.functions.flow, bucket: bucket)
            w2Steps.append(("acoustic_prior", acousticArtifact, priorFn))
            w2Steps.append(("acoustic_flow", acousticArtifact, flowFn))
        }

        for step in w2Steps {
            queue.async { [weak targetWorker] in
                guard let targetWorker, !token.isCancelled else { return }
                let mm = targetWorker.pipeline.memoryManager
                guard !mm.monitor.hasPendingPressure else {
                    progress.markSkippedW2()
                    return
                }
                let avail = mm.monitor.availableMemoryBytes()
                guard avail >= AmadeusWarmupPlanSelector.minimumAvailableMemoryBytesForW2 else {
                    progress.markSkippedW2()
                    return
                }
                let backend = targetWorker.pipeline.backend
                let wasResident = mm.isResident(stageID: step.stageID, functionName: step.fnName)
                do {
                    try MemoryBudgetManager<InstrumentedCoreMLBackend>.withAutoreleasePool {
                        try mm.withPinnedBucket(
                            stageID: step.stageID,
                            artifact: step.artifact,
                            bundleURL: bundleURL,
                            functionName: step.fnName,
                            computeUnits: step.artifact.computeUnits,
                            backend: backend,
                            residency: .bucketed
                        ) { _ in }
                    }
                    if !wasResident {
                        progress.recordLoaded(step.fnName)
                    }
                } catch {
                    serviceLogger.warning("[Amadeus] warmup(\(reason)) \(step.fnName) failed: \(error.localizedDescription)")
                }
            }
        }

        // Final telemetry & status update once all scheduled warmup items complete.
        queue.async { [weak self, weak targetWorker] in
            guard let targetWorker else { return }
            let endNs = DispatchTime.now().uptimeNanoseconds
            let elapsedMs = endNs >= startNs ? Int((endNs - startNs) / 1_000_000) : 0
            let wasCancelled = token.isCancelled
            let snap = targetWorker.pipeline.memoryManager.metricsSnapshot()
            let fpMB = Double(MemoryPressureMonitor.currentResidentMemoryBytes()) / (1024.0 * 1024.0)
            let availMB = Double(targetWorker.pipeline.memoryManager.monitor.availableMemoryBytes()) / (1024.0 * 1024.0)
            let prog = progress.snapshot()
            let loadedDesc = prog.loaded.isEmpty ? "cached" : prog.loaded.joined(separator: ",")
            let label = manifest.displayName ?? manifest.bundleID
            let sampleRate = manifest.audio.sampleRate

            Task { @MainActor [weak self] in
                guard let self,
                      self.enabled,
                      self.worker === targetWorker,
                      self.reconcileGeneration == reconcileGen else {
                    return
                }
                let line = String(
                    format: "warmup(%@) %@ in %dms loaded=[%@] skippedW2=%@ resident=%d kv=%@ fp=%.1fMB avail=%.0fMB",
                    reason,
                    wasCancelled ? "preempted" : "ok",
                    elapsedMs,
                    loadedDesc,
                    prog.skippedW2 ? "true" : "false",
                    snap.residentBucketCount,
                    snap.hasResidentKVState ? "true" : "false",
                    fpMB,
                    availMB
                )
                self.appendDiagnostic(line)
                serviceLogger.info("[Amadeus] \(line)")
                if !wasCancelled, !self.isBusy {
                    self.statusText = "就绪（\(label) · \(sampleRate)Hz · 预热 \(elapsedMs) ms）"
                }
            }
        }
    }

    // MARK: - Bundle & OpenJTalk Dictionary Discovery

    /// Fast, non-leasing check for whether any `.gsvbundle` exists in PackStore, Documents, or Bundle.main.
    nonisolated private static func hasInstalledVoicePackOnDisk() -> Bool {
        let fm = FileManager.default
        if let desc = AmadeusPackStore.shared.activeDescriptor(for: .voice) {
            let root = AmadeusPackStore.shared.kindDirectory(for: .voice)
                .appendingPathComponent(desc.relativePath, isDirectory: true)
            if hasBundleManifest(in: root, fileManager: fm) || findGSVBundle(in: root, fileManager: fm) != nil {
                return true
            }
        }
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           findGSVBundle(in: docs, fileManager: fm) != nil {
            return true
        }
        if let resourceURL = Bundle.main.resourceURL,
           findGSVBundle(in: resourceURL, fileManager: fm) != nil {
            return true
        }
        if findGSVBundle(in: Bundle.main.bundleURL, fileManager: fm) != nil {
            return true
        }
        return false
    }

    /// Discover an active `.gsvbundle` directory (containing `bundle_manifest.json`) in strict priority order:
    /// 1. `AmadeusPackStore.shared.acquireActiveLease(for: .voice)` (pinned with a `PackLease`),
    /// 2. `Documents/*.gsvbundle` (preferring `Amadeus.gsvbundle` / `AmadeusVoice.gsvbundle`, then sorted),
    /// 3. `Bundle.main` (`*.gsvbundle` in `resourceURL` / `bundleURL`).
    nonisolated private static func resolveGSVBundleSource() -> (bundleURL: URL, lease: PackLease?)? {
        let fm = FileManager.default
        if let lease = AmadeusPackStore.shared.acquireActiveLease(for: .voice) {
            if hasBundleManifest(in: lease.rootURL, fileManager: fm) {
                return (lease.rootURL.standardizedFileURL, lease)
            }
            if let nested = findGSVBundle(in: lease.rootURL, fileManager: fm) {
                return (nested.standardizedFileURL, lease)
            }
            lease.release()
        }
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           let docsBundle = findGSVBundle(in: docs, fileManager: fm) {
            return (docsBundle, nil)
        }
        if let resourceURL = Bundle.main.resourceURL,
           let mainResBundle = findGSVBundle(in: resourceURL, fileManager: fm) {
            return (mainResBundle, nil)
        }
        if let mainBundle = findGSVBundle(in: Bundle.main.bundleURL, fileManager: fm) {
            return (mainBundle, nil)
        }
        return nil
    }

    nonisolated private static func findGSVBundle(in directory: URL, fileManager fm: FileManager) -> URL? {
        let preferredNames = ["Amadeus.gsvbundle", "AmadeusVoice.gsvbundle"]
        for name in preferredNames {
            let candidate = directory.appendingPathComponent(name, isDirectory: true)
            if hasBundleManifest(in: candidate, fileManager: fm) {
                return candidate.standardizedFileURL
            }
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for entry in sorted where entry.pathExtension == "gsvbundle" {
            if hasBundleManifest(in: entry, fileManager: fm) {
                return entry.standardizedFileURL
            }
        }
        return nil
    }

    nonisolated private static func hasBundleManifest(in directory: URL, fileManager fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let manifestPath = directory.appendingPathComponent("bundle_manifest.json", isDirectory: false).path
        return fm.fileExists(atPath: manifestPath)
    }

    nonisolated static func locateOpenJTalkDictionary(
        bundleURL: URL,
        manifest: VoiceBundleManifest
    ) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        // 1. Paths declared in manifest.frontend.assets (file or directory containing sys.dic).
        if let assets = manifest.frontend.assets {
            for asset in assets {
                let assetURL = bundleURL.appendingPathComponent(asset.path).standardizedFileURL
                if asset.path.hasSuffix("/sys.dic") || asset.path == "sys.dic" {
                    candidates.append(assetURL.deletingLastPathComponent())
                } else if asset.path.contains("open_jtalk_dic") {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: assetURL.path, isDirectory: &isDir) {
                        candidates.append(isDir.boolValue ? assetURL : assetURL.deletingLastPathComponent())
                    }
                }
            }
        }

        // 2. Standard frontend/open_jtalk_dic_utf_8-1.11 and open_jtalk_dic* directories inside .gsvbundle.
        let frontendDir = bundleURL.appendingPathComponent("frontend", isDirectory: true)
        candidates.append(frontendDir.appendingPathComponent("open_jtalk_dic_utf_8-1.11", isDirectory: true))
        if let frontendEntries = try? fm.contentsOfDirectory(
            at: frontendDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in frontendEntries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where entry.lastPathComponent.hasPrefix("open_jtalk_dic") {
                candidates.append(entry)
            }
        }
        candidates.append(bundleURL.appendingPathComponent("open_jtalk_dic_utf_8-1.11", isDirectory: true))
        if let rootEntries = try? fm.contentsOfDirectory(
            at: bundleURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in rootEntries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where entry.lastPathComponent.hasPrefix("open_jtalk_dic") {
                candidates.append(entry)
            }
        }

        // 3. Fallback locations in Documents or Bundle.main.
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            candidates.append(docs.appendingPathComponent("open_jtalk_dic_utf_8-1.11", isDirectory: true))
        }
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("open_jtalk_dic_utf_8-1.11", isDirectory: true))
        }

        for dir in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir.path, isDirectory: &isDir),
               isDir.boolValue,
               fm.fileExists(atPath: dir.appendingPathComponent("sys.dic").path) {
                return dir
            }
        }
        return nil
    }

    nonisolated private static func locateUserDictionary(bundleURL: URL) -> URL? {
        let fm = FileManager.default
        let candidates: [URL] = [
            bundleURL.appendingPathComponent("frontend/user.dict", isDirectory: false),
            bundleURL.appendingPathComponent("user.dict", isDirectory: false),
        ]
        for candidate in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Live2D & System Lifecycle

    private func reconcileLive2DActiveState() {
        let shouldBeActive = AmadeusStageBackdropGate.shouldBeActive(
            live2DBackgroundEnabled: live2DBackgroundEnabled,
            isSceneActive: isSceneActive,
            isChatVisible: isChatVisible
        )
        live2DController.setActive(shouldBeActive)
        live2DController.setOverlayPaused(shouldBeActive && isPausedByFullscreenOverlay)
    }

    private func wireControllerCallbacks() {
        live2DController.onReadyChanged = { [weak self] ready in
            guard let self else { return }
            self.isWebSceneReady = ready
            self.appendDiagnostic("WebScene ready=\(ready)")
            self.reconcileLive2DActiveState()
        }
        live2DController.onSceneInterrupted = { [weak self] in
            self?.stopAll(reason: "web_scene_interrupted")
        }
        live2DController.onMetricsChanged = { [weak self] chin, collar in
            self?.appendDiagnostic(String(format: "WebScene metrics chin=%.2f collarbone=%.2f", chin, collar))
        }
    }

    private func registerSystemObservers() {
        guard !observersRegistered else { return }
        observersRegistered = true

        VoiceModePreference.shared.$isCapturing
            .removeDuplicates()
            .sink { [weak self] capturing in
                if capturing {
                    self?.stopAll(reason: "mic_capture_preempted")
                }
            }
            .store(in: &cancellables)

        let nc = NotificationCenter.default
        nc.publisher(for: AudioSessionCoordinator.replyTTSPreemptedNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.stopAll(reason: "audio_session_preempted")
                }
            }
            .store(in: &cancellables)

        nc.publisher(for: AVAudioSession.interruptionNotification)
            .sink { [weak self] note in
                let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let type = typeRaw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                if type == .began {
                    Task { @MainActor [weak self] in
                        self?.stopAll(reason: "audio_interruption_began")
                    }
                }
            }
            .store(in: &cancellables)

        nc.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { [weak self] note in
                let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let reason = reasonRaw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                if reason == .oldDeviceUnavailable {
                    Task { @MainActor [weak self] in
                        self?.stopAll(reason: "audio_route_unavailable")
                    }
                }
            }
            .store(in: &cancellables)

        nc.publisher(for: AVAudioSession.mediaServicesWereResetNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.stopAll(reason: "media_services_reset")
                    self?.coreAudioPlayerAdapter?.resetForMediaServicesReset()
                }
            }
            .store(in: &cancellables)

        nc.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isSceneActive else { return }
                    self.handleSceneActiveChanged(false)
                }
            }
            .store(in: &cancellables)

        nc.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleMemoryWarning()
                }
            }
            .store(in: &cancellables)

        nc.publisher(for: AmadeusPackStore.packDidChangeNotification)
            .sink { [weak self] note in
                guard let rawKind = note.userInfo?[AmadeusPackStore.packKindUserInfoKey] as? String,
                      let kind = AmadeusPackKind(rawValue: rawKind) else {
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch kind {
                    case .voice:
                        self.appendDiagnostic("voice pack changed -> reconciling GSVKit bundle")
                        if self.enabled {
                            self.warmupController.cancelCurrent()
                            self.activeLoadTask?.cancel()
                            self.activeLoadTask = nil
                            self.stopAll(reason: "voice_pack_changed")
                            self.reconcileResources()
                        }
                    case .live2d:
                        self.appendDiagnostic("live2d pack changed -> reloading WebScene")
                        self.live2DController.reloadForPackChange()
                    case .rag:
                        break
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func handleAppBackgrounded(reason: String) {
        warmupController.cancelCurrent()
        stopAll(reason: reason)
        coreAudioPlayerAdapter?.teardownEngine()
        if let activeWorker = worker {
            activeWorker.pipeline.memoryManager.monitor.handleDidEnterBackground()
            Task { @MainActor [weak self] in
                guard let self, !self.isSceneActive else { return }
                await activeWorker.evictIdleCaches(level: .fullUnload)
            }
            appendDiagnostic("\(reason) -> teardownEngine + fullUnload")
            serviceLogger.info("[Amadeus] \(reason) -> teardownEngine + evictIdleCaches(.fullUnload)")
        }
    }

    private func handleMemoryWarning() {
        warmupController.cancelCurrent()
        appendDiagnostic("didReceiveMemoryWarning -> notifying GSVKit memoryManager (chatVisible=\(isChatVisible) busy=\(isBusy))")
        serviceLogger.warning("[Amadeus] didReceiveMemoryWarning chatVisible=\(isChatVisible) busy=\(isBusy)")
        if let activeWorker = worker {
            activeWorker.pipeline.memoryManager.monitor.handleMemoryWarning()
            if !isChatVisible {
                Task {
                    await activeWorker.evictIdleCaches(level: .fullUnload)
                }
            } else if !isBusy {
                Task {
                    await activeWorker.evictIdleCaches(level: .softBuckets(releaseKVState: true))
                }
            }
        }
        if !isChatVisible {
            live2DController.destroySharedWebView()
        }
        if !isBusy {
            coreAudioPlayerAdapter?.teardownEngine()
        }
    }

    private func appendDiagnostic(_ message: String) {
        let ts = Date().formatted(.dateTime.hour().minute().second())
        let line = "[\(ts)] \(message)"
        recentDiagnostics.append(line)
        if recentDiagnostics.count > Self.maxDiagnosticLines {
            recentDiagnostics.removeFirst(recentDiagnostics.count - Self.maxDiagnosticLines)
        }
    }
}
