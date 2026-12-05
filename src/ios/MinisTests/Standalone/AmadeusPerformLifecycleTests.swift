#!/usr/bin/env swift
// Compiles & executes the real `TurnCurtainBarrier`, `AmadeusPerformanceScheduler`, and
// `AmadeusPerformToolParsing` implementations against deterministic controllable synthesis/audio doubles
// covering Sections 3.3 (#1-#6), 7.1-7.4 (#1-#3), and static safety guards.
//
// Run: swift src/ios/MinisTests/Standalone/AmadeusPerformLifecycleTests.swift

import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let barrierSrc = source("Agent/Amadeus/TurnCurtainBarrier.swift")
let schedulerSrc = source("Agent/Amadeus/AmadeusPerformanceScheduler.swift")
let performSrc = source("Agent/Amadeus/AIChatViewModel+AmadeusPerform.swift")
let serviceSrc = source("Agent/Amadeus/AmadeusSpeechService.swift")
let webViewSrc = source("Agent/Amadeus/Live2DWebView.swift")
let controllerSrc = source("Agent/Amadeus/Live2DController.swift")
let playerSrc = source("Agent/Amadeus/AmadeusAudioStreamPlayer.swift")
let lipSyncSrc = source("Agent/Amadeus/RMSLipSyncEnvelope.swift")
let frontendSrc = source("Agent/Amadeus/AmadeusJapaneseFrontend.swift")

guard !barrierSrc.isEmpty,
      !schedulerSrc.isEmpty,
      !playerSrc.isEmpty,
      !lipSyncSrc.isEmpty,
      !frontendSrc.isEmpty,
      let parsingBlock = between(performSrc, "// BEGIN AmadeusPerformToolParsing", "// END AmadeusPerformToolParsing"),
      let normalizerBlock = between(frontendSrc, "// BEGIN AmadeusHostPreNormalization", "// END AmadeusHostPreNormalization"),
      let telemetryWarmupBlock = between(serviceSrc, "// BEGIN AmadeusTelemetryAndWarmupHelpers", "// END AmadeusTelemetryAndWarmupHelpers"),
      let pendingAdapterBlock = between(serviceSrc, "// BEGIN AmadeusPendingBundleLoadAdapter", "// END AmadeusPendingBundleLoadAdapter"),
      let corePlayerAdapterBlock = between(serviceSrc, "// BEGIN AmadeusCoreAudioPlayerAdapter", "// END AmadeusCoreAudioPlayerAdapter") else {
    print("❌ Failed to locate Agent/Amadeus source files")
    exit(1)
}

let strippedPlayerSrc = playerSrc
    .replacingOccurrences(of: "@preconcurrency import AVFoundation\n", with: "")
    .replacingOccurrences(of: "import Foundation\n", with: "")

let strippedControllerSrc = controllerSrc
    .replacingOccurrences(of: "import Combine\n", with: "")
    .replacingOccurrences(of: "import Foundation\n", with: "")
    .replacingOccurrences(of: "import WebKit\n", with: "")

let harness = #"""
@preconcurrency import AVFoundation
import Combine
import Foundation
import os
import WebKit

struct AppLogger {
    let category: String
    func debug(_ m: @autoclosure () -> String) {}
    func verbose(_ m: @autoclosure () -> String) {}
    func info(_ m: String) {}
    func notice(_ m: String) {}
    func warning(_ m: String) {}
    func error(_ m: String) {}
}

enum LocalWebResources {
    static let pageURL = URL(string: "amadeus://scene/index.html")!
}

struct MouthEnvelopeChunk: Sendable {
    let utteranceID: UUID
    let chunkIndex: Int
    let startSample: Int64
    let sampleRate: Int
    let sampleCount: Int
    let envelopeHz: Double
    let mouth: [Float]
}

// MARK: - Spliced Production Components
"""# + "\n" + barrierSrc + "\n" + schedulerSrc + "\n" + strippedPlayerSrc + "\n" + telemetryWarmupBlock + "\n" + pendingAdapterBlock + "\n" + corePlayerAdapterBlock + "\n" + parsingBlock + "\n" + normalizerBlock + "\n" + strippedControllerSrc + "\n" + #"""

// MARK: - Deterministic Doubles

enum TestStats {
    @MainActor static var fails = 0
}
@MainActor func CHECK(_ label: String, _ ok: Bool) {
    print("  \(ok ? "✅" : "❌") \(label)")
    if !ok { TestStats.fails += 1 }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Double = 1000.0
    func current() -> Double {
        lock.lock(); defer { lock.unlock() }
        return now
    }
    func advance(by ms: Double) {
        lock.lock(); now += ms; lock.unlock()
    }
}

final class FakeSynthesisWorker: AmadeusSynthesisWorkerInterface, @unchecked Sendable {
    struct Job: @unchecked Sendable {
        let utteranceID: UUID
        let rawText: String
        let emotion: AmadeusEmotion
        let token: AmadeusCancelToken
        let onSynthesisStarted: (@Sendable () -> Void)?
        let onChunkReady: @Sendable (AmadeusSynthesizedChunk) throws -> Void
        let completion: @Sendable (Result<AmadeusSynthesisMetrics, Error>) -> Void
    }

    private let lock = NSLock()
    var jobs: [Job] = []
    var startedTexts: [String] = []
    var autoStartSynthesis = true
    var blockedOnBackpressure = false
    var backpressureExited = false

    func startSynthesis(
        utteranceID: UUID,
        rawText: String,
        emotion: AmadeusEmotion,
        token: AmadeusCancelToken,
        onSynthesisStarted: (@Sendable () -> Void)?,
        onChunkReady: @escaping @Sendable (AmadeusSynthesizedChunk) throws -> Void,
        completion: @escaping @Sendable (Result<AmadeusSynthesisMetrics, Error>) -> Void
    ) {
        lock.lock()
        startedTexts.append(rawText)
        jobs.append(Job(
            utteranceID: utteranceID,
            rawText: rawText,
            emotion: emotion,
            token: token,
            onSynthesisStarted: onSynthesisStarted,
            onChunkReady: onChunkReady,
            completion: completion
        ))
        let shouldAutoStart = autoStartSynthesis
        lock.unlock()
        if shouldAutoStart {
            onSynthesisStarted?()
        }
    }

    func triggerSynthesisStarted(jobIndex: Int) {
        lock.lock()
        let job = jobs[jobIndex]
        lock.unlock()
        job.onSynthesisStarted?()
    }

    func emitChunk(jobIndex: Int, chunkIndex: Int, sampleCount: Int = 12000, sampleRate: Int = 24000) throws {
        lock.lock()
        let job = jobs[jobIndex]
        lock.unlock()
        let chunk = AmadeusSynthesizedChunk(
            chunkIndex: chunkIndex,
            samples: Array(repeating: 0.1, count: sampleCount),
            sampleRate: sampleRate,
            sampleCount: sampleCount,
            envelopeHz: 30,
            mouth: Array(repeating: 0.5, count: 15)
        )
        try job.onChunkReady(chunk)
    }

    func emitChunk(forSummary summary: String, chunkIndex: Int, sampleCount: Int = 12000, sampleRate: Int = 24000) throws {
        guard let idx = jobIndex(forSummary: summary) else {
            throw NSError(domain: "FakeWorker", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing job for \(summary)"])
        }
        try emitChunk(jobIndex: idx, chunkIndex: chunkIndex, sampleCount: sampleCount, sampleRate: sampleRate)
    }

    func finishJob(jobIndex: Int, result: Result<AmadeusSynthesisMetrics, Error> = .success(.empty)) {
        lock.lock()
        let job = jobs[jobIndex]
        lock.unlock()
        job.completion(result)
    }

    func finishJob(forSummary summary: String, result: Result<AmadeusSynthesisMetrics, Error> = .success(.empty)) {
        guard let idx = jobIndex(forSummary: summary) else { return }
        finishJob(jobIndex: idx, result: result)
    }

    func jobIndex(forSummary summary: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return jobs.lastIndex { $0.rawText == summary }
    }

    func job(forSummary summary: String) -> Job? {
        lock.lock(); defer { lock.unlock() }
        return jobs.last { $0.rawText == summary }
    }
}

@MainActor
final class FakeAudioPlayer: AmadeusAudioPlayerInterface {
    struct EnqueuedItem {
        let utteranceID: UUID
        let chunkIndex: Int
        let sampleCount: Int
        let onPlayedBack: (@Sendable () -> Void)?
    }

    var isBusy: Bool = false
    var totalScheduledFrames: Int64 = 0
    var onFirstChunkBuffered: (@Sendable (UUID) -> Void)?
    var onPlaybackStarted: (@Sendable (UUID) -> Void)?
    var onStarvationChanged: (@Sendable (UUID, Bool, Int) -> Void)?
    var onPlaybackCompleted: (@Sendable (UUID) -> Void)?
    var onMouthCloseRequired: (@Sendable (UUID) -> Void)?

    var startUtteranceCalls: [(id: UUID, startPaused: Bool)] = []
    var resumeCount = 0
    var stopCount = 0
    var activeStreamID: UUID?
    var isPaused = false
    var producerFinished = false
    var enqueued: [EnqueuedItem] = []
    var playedSamples: Int64 = 0
    var enqueuedSamplesTotal: Int = 0
    var playedSamplesTotal: Int = 0
    var speechSamplesEnqueued: Int = 0
    var padChunksEnqueued: [Int] = []
    var rejectEnqueueError: Error?
    var rejectOnChunkIndex: Int?
    var firstChunkNotifiedFor: Set<UUID> = []
    var deferPlaybackCompleted = false
    var deferredCompletedIDs: [UUID] = []

    func startUtterance(_ utteranceID: UUID, cancellationToken: AmadeusCancelToken?, startPaused: Bool) {
        startUtteranceCalls.append((utteranceID, startPaused))
        activeStreamID = utteranceID
        isPaused = startPaused
        isBusy = true
        producerFinished = false
        totalScheduledFrames = 0
        playedSamples = 0
        enqueuedSamplesTotal = 0
        playedSamplesTotal = 0
        speechSamplesEnqueued = 0
        padChunksEnqueued.removeAll()
        enqueued.removeAll()
        firstChunkNotifiedFor.removeAll()
    }

    func enqueueChunk(
        utteranceID: UUID,
        chunkIndex: Int,
        samples: [Float],
        cancellationToken: AmadeusCancelToken?,
        onPlayedBack: (@Sendable () -> Void)?
    ) throws {
        guard activeStreamID == utteranceID, !producerFinished else { throw CancellationError() }
        if cancellationToken?.isCancelled == true { throw CancellationError() }
        if let err = rejectEnqueueError, (rejectOnChunkIndex == nil || rejectOnChunkIndex == chunkIndex) {
            throw err
        }
        enqueued.append(EnqueuedItem(
            utteranceID: utteranceID,
            chunkIndex: chunkIndex,
            sampleCount: samples.count,
            onPlayedBack: onPlayedBack
        ))
        totalScheduledFrames += Int64(samples.count)
        enqueuedSamplesTotal += samples.count
        if !samples.isEmpty && samples.allSatisfy({ $0 == 0 }) {
            padChunksEnqueued.append(samples.count)
        } else {
            speechSamplesEnqueued += samples.count
        }
        if !firstChunkNotifiedFor.contains(utteranceID) {
            firstChunkNotifiedFor.insert(utteranceID)
            onFirstChunkBuffered?(utteranceID)
        }
    }

    func markProducerFinished(utteranceID: UUID) {
        guard activeStreamID == utteranceID else { return }
        producerFinished = true
        if enqueued.isEmpty {
            isBusy = false
            activeStreamID = nil
            if deferPlaybackCompleted {
                deferredCompletedIDs.append(utteranceID)
            } else {
                onPlaybackCompleted?(utteranceID)
            }
        }
    }

    func deliverDeferredPlaybackCompleted() {
        let ids = deferredCompletedIDs
        deferredCompletedIDs.removeAll()
        for id in ids {
            onPlaybackCompleted?(id)
        }
    }

    func pause() { isPaused = true }

    func resume() {
        guard let sid = activeStreamID else { return }
        isPaused = false
        resumeCount += 1
        if !enqueued.isEmpty {
            onPlaybackStarted?(sid)
        }
    }

    func stop() {
        stopCount += 1
        activeStreamID = nil
        isBusy = false
        isPaused = false
        producerFinished = false
        enqueued.removeAll()
    }

    func currentClockAnchor() -> AmadeusClockAnchorSnapshot? {
        guard let sid = activeStreamID else { return nil }
        return AmadeusClockAnchorSnapshot(
            utteranceID: sid,
            playedSamples: playedSamples,
            scheduledSamples: totalScheduledFrames,
            outputLatencySeconds: 0.02,
            isPlaying: isBusy && !isPaused,
            isStarved: enqueued.isEmpty && !producerFinished
        )
    }

    func simulateFinishNextChunk() {
        guard !enqueued.isEmpty, let sid = activeStreamID else { return }
        let next = enqueued.removeFirst()
        playedSamples += Int64(next.sampleCount)
        playedSamplesTotal += next.sampleCount
        next.onPlayedBack?()
        if enqueued.isEmpty && !producerFinished {
            onMouthCloseRequired?(sid)
            onStarvationChanged?(sid, true, 0)
        } else if enqueued.isEmpty && producerFinished {
            isBusy = false
            activeStreamID = nil
            if deferPlaybackCompleted {
                deferredCompletedIDs.append(sid)
            } else {
                onPlaybackCompleted?(sid)
            }
        }
    }
}

@MainActor
final class RecordingLive2D: AmadeusLive2DInterface {
    var webGeneration: UInt64 = 1
    var cuesApplied: [(expression: String?, motion: String?, gen: UInt64?)] = []
    var resetCount = 0
    var motionResets: [UInt64?] = []
    var lipSyncStarts: [UUID] = []
    var lipSyncStops: [UUID?] = []
    var pushedChunks: [(utteranceID: UUID, chunkIndex: Int, startSample: Int64)] = []

    func applyPerformanceCue(expression: String?, motionGroup: String?, expectedGeneration: UInt64?) {
        if let expectedGeneration, expectedGeneration != webGeneration { return }
        resetExpression()
        cuesApplied.append((expression, motionGroup, expectedGeneration))
    }
    func resetExpression() { resetCount += 1 }
    func resetMotionToNormal(expectedGeneration: UInt64?) {
        if let expectedGeneration, expectedGeneration != webGeneration { return }
        motionResets.append(expectedGeneration)
    }
    func startLipSync(utteranceID: UUID, expectedGeneration: UInt64?) {
        if let expectedGeneration, expectedGeneration != webGeneration { return }
        lipSyncStarts.append(utteranceID)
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
        if let expectedGeneration, expectedGeneration != webGeneration { return }
        pushedChunks.append((utteranceID, chunkIndex, startSample))
    }
    func updateLipSyncAnchor(_ anchor: AmadeusClockAnchorSnapshot, expectedGeneration: UInt64?) {}
    func stopLipSync(utteranceID: UUID?) { lipSyncStops.append(utteranceID) }
}

@MainActor
final class RecordingWebTarget: Live2DWebTarget {
    var loadedURLs: [URL] = []
    var dispatchedCommands: [[String: Any]] = []
    var commandTypes: [String] {
        dispatchedCommands.compactMap { $0["type"] as? String }
    }

    func loadScene(url: URL) {
        loadedURLs.append(url)
    }

    func evaluateJavaScriptCommand(_ script: String) {
        if let start = script.range(of: "window.amadeus?.dispatch("),
           let end = script.range(of: ");", range: start.upperBound..<script.endIndex) {
            let json = String(script[start.upperBound..<end.lowerBound])
            if let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                dispatchedCommands.append(obj)
            }
        }
    }
}

@MainActor
final class Live2DControllerBridge: AmadeusLive2DInterface {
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
final class RecordingAudioSession: AmadeusAudioSessionInterface {
    var isCapturing = false
    var beginCount = 0
    var endCount = 0
    var activeBalance: Int { beginCount - endCount }
    func beginReplyTTS() { beginCount += 1 }
    func endReplyTTS() { endCount += 1 }
}

@MainActor
func flushMainActorQueue(rounds: Int = 6) async {
    for _ in 0..<rounds {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(8))
    }
}

@MainActor
func runAllTests() async {
    print("[A] Parser, ingress legacy mapping, Japanese/length guards & dedup")
    do {
        let legacy: [String: Any] = [
            "emotion": "discontent",
            "motion": "random2",
            "summary": "ちょっと待ちなさい、岡部。そのコードは変よ。"
        ]
        if case .success(let p) = AmadeusPerformParser.parse(arguments: legacy) {
            CHECK("legacy mapped to kind=.final", p.kind == .final)
            CHECK("legacy 1 segment emotion=discontent motion=random2", p.segments.count == 1 && p.segments[0].emotion == .discontent && p.segments[0].motion == .random2)
        } else {
            CHECK("legacy valid parse", false)
        }

        let extended: [String: Any] = [
            "kind": "progress",
            "segments": [
                ["emotion": "question", "motion": "surprise", "summary": "えっ、本当にその仮説で合ってるの？"],
                ["emotion": "normal", "summary": "すぐ調べてみるわ。"]
            ]
        ]
        if case .success(let p) = AmadeusPerformParser.parse(arguments: extended) {
            CHECK("extended progress 2 segments default motion=.none", p.kind == .progress && p.segments.count == 2 && p.segments[1].motion == .none)
        } else {
            CHECK("extended valid parse", false)
        }

        let chineseOnly: [String: Any] = ["emotion": "normal", "summary": "请稍等一下，我帮你查一下。"]
        CHECK("rejects Chinese-only summary without kana", { if case .failure = AmadeusPerformParser.parse(arguments: chineseOnly) { return true }; return false }())

        let stageNote: [String: Any] = ["emotion": "normal", "summary": "(微笑) ちょっと待ってね"]
        CHECK("rejects parenthetical stage note", { if case .failure = AmadeusPerformParser.parse(arguments: stageNote) { return true }; return false }())

        let emojiNote: [String: Any] = ["emotion": "normal", "summary": "ちょっと待ってね😊"]
        CHECK("rejects emoji in summary", { if case .failure = AmadeusPerformParser.parse(arguments: emojiNote) { return true }; return false }())

        let tooLong: [String: Any] = ["emotion": "normal", "summary": String(repeating: "あ", count: 86)]
        CHECK("rejects >85 char segment summary", { if case .failure = AmadeusPerformParser.parse(arguments: tooLong) { return true }; return false }())

        var turnState = AmadeusTurnState(turnID: UUID(), sessionID: "s1", enabled: true)
        turnState.recordResult(toolCallId: "call:1/a", output: "{\"status\":\"accepted\"}", isError: false, isAcceptedFinalCall: true)
        CHECK("dedup replay normalizes callId", turnState.cachedResult(for: "call-1-a")?.output == "{\"status\":\"accepted\"}" && turnState.isAcceptedFinal(toolCallId: "call:1/a"))
    }

    print("[B1] Rule #1: text arrives before Chunk 0 + short reply waitUntilSettled + clamped latency")
    do {
        let clock = TestClock()
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker, player: player, live2D: live2D, audioSession: session,
            barrierSynthesisTimeout: 2.0,
            outputLatencyProvider: { 0.45 }, // exceeds 250ms, clamped to 250ms!
            nowMsProvider: { clock.current() }
        )
        var notices: [String] = []
        let req = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t1", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "なるほど、そういうことなのね。")],
            webGeneration: 1
        )
        let (outcome, barrier) = sched.submit(req) { notices.append($0) }
        CHECK("final acquired PerformLock immediately", outcome == .acceptedImmediate && barrier != nil)
        CHECK("isHoldingText starts true", barrier?.isHoldingText == true)

        var flushedText = ""
        barrier?.submitTextDelta("确实") { flushedText += $0 }
        barrier?.submitTextDelta("如此。") { flushedText += $0 }
        CHECK("text held before Chunk 0", flushedText.isEmpty && barrier?.isHoldingText == true)
        CHECK("player paused and Live2D idle before Chunk 0", player.isPaused && player.resumeCount == 0 && live2D.cuesApplied.isEmpty)

        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0)
        worker.finishJob(jobIndex: 0)
        await flushMainActorQueue(rounds: 2)
        CHECK("before 250ms clamped latency expires, player.resume() already started while visual/text still waits",
              player.resumeCount == 1 && barrier?.state == .armed && flushedText.isEmpty && live2D.cuesApplied.isEmpty)
        // Wait past clamped 250ms latency (definitely < 450ms raw)
        try? await Task.sleep(for: .milliseconds(320))
        await barrier?.waitUntilSettled()

        CHECK("barrier opened -> text flushed + audio resumed + Live2D cue fired", flushedText == "确实如此。" && player.resumeCount == 1 && live2D.cuesApplied.count == 1 && live2D.cuesApplied[0].expression == "smile1")
        CHECK("no error notices on Rule #1", notices.isEmpty)

        // Finish playback -> PerformLock releases cleanly
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("PerformLock released on completion", !sched.isBusy && session.activeBalance == 0)
    }

    print("[B1b] outputLatency = 0.22s: player.resume() fires at t=0 BEFORE Live2D cue & text flush (~220ms later)")
    do {
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker, player: player, live2D: live2D, audioSession: session,
            barrierSynthesisTimeout: 2.0,
            outputLatencyProvider: { 0.22 }
        )
        let req = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t1b", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "レイテンシ補正テストよ。")],
            webGeneration: 1
        )
        let (_, barrier) = sched.submit(req)
        var flushed = ""
        barrier?.submitTextDelta("音频先行，画面对齐。") { flushed += $0 }
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0)
        worker.finishJob(jobIndex: 0)
        // Flush a couple of ticks (well before 220ms outputLatency expires)
        await flushMainActorQueue(rounds: 2)
        CHECK("before 220ms latency expires: player.resume() fired at t=0 while Live2D/text stay held",
              player.resumeCount == 1 && barrier?.state == .armed && live2D.cuesApplied.isEmpty && flushed.isEmpty)

        try? await Task.sleep(for: .milliseconds(300))
        await barrier?.waitUntilSettled()
        CHECK("after 220ms: barrier opened, Live2D cue & subtitle flush land together",
              barrier?.state == .opened && live2D.cuesApplied.count == 1 && flushed == "音频先行，画面对齐。" && player.resumeCount == 1)
        sched.stopAll(reason: "cleanup")
    }

    print("[B2] Rule #2: Chunk 0 arrives before first text (Thinking block never triggers TTS timeout)")
    do {
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker, player: player, live2D: live2D, audioSession: session,
            barrierSynthesisTimeout: 0.08,
            outputLatencyProvider: { 0.0 }
        )
        var notices: [String] = []
        let req = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t2", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .question, motion: .surprise, summary: "ちょっと、それ本当なの？")],
            webGeneration: 1
        )
        let (_, barrier) = sched.submit(req) { notices.append($0) }
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0)
        await flushMainActorQueue()

        // Sleep longer than 0.08s timeout while model is still emitting Thinking (no textDelta yet)
        try? await Task.sleep(for: .milliseconds(160))
        CHECK("Chunk 0 ready cancels TTS timeout while waiting for text", barrier?.state == .armed && notices.isEmpty && player.resumeCount == 0 && live2D.cuesApplied.isEmpty)

        var flushed = ""
        barrier?.submitTextDelta("真的吗？") { flushed += $0 }
        await flushMainActorQueue()
        CHECK("first visible textDelta immediately opens speaker+Live2D+text", barrier?.state == .opened && flushed == "真的吗？" && player.resumeCount == 1 && live2D.cuesApplied.first?.expression == "surprise")
        sched.stopAll(reason: "cleanup")
    }

    print("[B3] Rule #3: Hop 2 fails with 0 text -> silently discard audio, no Live2D, release lock")
    do {
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker, player: player, live2D: live2D, audioSession: session,
            barrierSynthesisTimeout: 1.0,
            outputLatencyProvider: { 0.0 }
        )
        let req = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t3", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .angry, motion: .none, summary: "ふざけないでよ。")],
            webGeneration: 1
        )
        let (_, barrier) = sched.submit(req) { _ in }
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0)
        await flushMainActorQueue()
        await barrier?.waitUntilSettled() // 0 visible text -> cancels immediately
        await flushMainActorQueue()
        CHECK("0-text stream end cancels barrier + stops player + skips Live2D + frees lock",
              barrier?.state == .cancelled && player.stopCount >= 1 && live2D.cuesApplied.isEmpty && !sched.isBusy && session.activeBalance == 0)
    }

    print("[B4] Rule #4: Once .opened, one-way latch decouples retry/loop exit from speech")
    do {
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker, player: player, live2D: live2D, audioSession: session,
            barrierSynthesisTimeout: 1.0,
            outputLatencyProvider: { 0.0 }
        )
        let req = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t4", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "そのまま最後まで聞くわ。")],
            webGeneration: 1
        )
        let (_, barrier) = sched.submit(req) { _ in }
        var flushed = ""
        barrier?.submitTextDelta("部分") { flushed += $0 }
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0)
        worker.finishJob(jobIndex: 0)
        await flushMainActorQueue()
        CHECK("barrier opened", barrier?.state == .opened && player.resumeCount == 1)

        // Mid-stream retry / loop exit tries to cancel barrier -> MUST be no-op!
        barrier?.cancel()
        barrier?.markFailedOrTimedOut(reason: "should ignore")
        await flushMainActorQueue()
        CHECK("barrier remains opened and audio stays busy after cancel/fail attempts", barrier?.state == .opened && sched.isBusy && player.stopCount == 0)

        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("speech finishes normally -> releases PerformLock", !sched.isBusy && session.activeBalance == 0)
    }

    print("[B5] Rule #5: TTS error & >30.0s default synthesis timeout -> transientNotice, flush text ONLY, NEVER touch Live2D cue")
    do {
        CHECK("TurnCurtainBarrier.defaultSynthesisTimeout == 30.0",
              TurnCurtainBarrier.defaultSynthesisTimeout == 30.0)

        // 5a: Synthesis error before Chunk 0
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker, player: player, live2D: live2D, audioSession: session,
            barrierSynthesisTimeout: 2.0,
            outputLatencyProvider: { 0.0 }
        )
        CHECK("Scheduler defaults: disableBarrierTimeout == false & multiSegmentQueueEnabled == true",
              !sched.disableBarrierTimeout && sched.multiSegmentQueueEnabled)
        var notices: [String] = []
        let req = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t5a", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "エラーになるはずよ。")],
            webGeneration: 1
        )
        let (_, barrier) = sched.submit(req) { notices.append($0) }
        var flushed = ""
        barrier?.submitTextDelta("这是降级文本。") { flushed += $0 }
        worker.finishJob(jobIndex: 0, result: .failure(NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "CoreML Boom"])))
        await flushMainActorQueue()
        CHECK("5a error sets notice, flushes text ONLY, discards Live2D cue, frees lock",
              notices.count == 1 && flushed == "这是降级文本。" && live2D.cuesApplied.isEmpty && player.resumeCount == 0 && !sched.isBusy && session.activeBalance == 0)

        // 5b: Synthesis timeout >4.5s when timeout is enabled (`disableBarrierTimeout = false`)
        let worker2 = FakeSynthesisWorker()
        let player2 = FakeAudioPlayer()
        let live2D2 = RecordingLive2D()
        let session2 = RecordingAudioSession()
        let sched2 = AmadeusPerformanceScheduler(
            worker: worker2, player: player2, live2D: live2D2, audioSession: session2,
            barrierSynthesisTimeout: 0.08,
            outputLatencyProvider: { 0.0 }
        )
        sched2.disableBarrierTimeout = false
        var notices2: [String] = []
        let req2 = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t5b", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .discontent, motion: .random1, summary: "タイムアウトのテストよ。")],
            webGeneration: 1
        )
        let (_, barrier2) = sched2.submit(req2) { notices2.append($0) }
        var flushed2 = ""
        barrier2?.submitTextDelta("超时文本。") { flushed2 += $0 }
        try? await Task.sleep(for: .milliseconds(220))
        await flushMainActorQueue()
        CHECK("5b timeout sets notice, flushes text ONLY, discards Live2D cue, frees lock",
              notices2.count == 1 && flushed2 == "超时文本。" && live2D2.cuesApplied.isEmpty && player2.resumeCount == 0 && !sched2.isBusy && session2.activeBalance == 0)

        // 5c: Watchdog gated strictly by `onSynthesisStarted` (queue wait ahead of preload/warmup does NOT timeout)
        let worker3 = FakeSynthesisWorker()
        worker3.autoStartSynthesis = false
        let player3 = FakeAudioPlayer()
        let live2D3 = RecordingLive2D()
        let session3 = RecordingAudioSession()
        let sched3 = AmadeusPerformanceScheduler(
            worker: worker3, player: player3, live2D: live2D3, audioSession: session3,
            barrierSynthesisTimeout: 0.08,
            outputLatencyProvider: { 0.0 }
        )
        sched3.disableBarrierTimeout = false
        var notices3: [String] = []
        let req3 = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t5c", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "キュー待機のテストよ。")],
            webGeneration: 1
        )
        let (_, barrier3) = sched3.submit(req3) { notices3.append($0) }
        var flushed3 = ""
        barrier3?.submitTextDelta("排队文本。") { flushed3 += $0 }
        try? await Task.sleep(for: .milliseconds(200))
        await flushMainActorQueue()
        CHECK("5c queue-wait before onSynthesisStarted does NOT trigger timeout",
              barrier3?.state == .armed && notices3.isEmpty && flushed3.isEmpty && sched3.isBusy)

        worker3.triggerSynthesisStarted(jobIndex: 0)
        try? await Task.sleep(for: .milliseconds(220))
        await flushMainActorQueue()
        CHECK("5c after onSynthesisStarted fires, synthesis timeout enforces Rule #5",
              notices3.count == 1 && flushed3 == "排队文本。" && live2D3.cuesApplied.isEmpty && !sched3.isBusy)

        // 5d: Explicit `disableBarrierTimeout == true` override waits without timeout until Chunk 0 arrives
        let worker4 = FakeSynthesisWorker()
        let player4 = FakeAudioPlayer()
        let live2D4 = RecordingLive2D()
        let session4 = RecordingAudioSession()
        let sched4 = AmadeusPerformanceScheduler(
            worker: worker4, player: player4, live2D: live2D4, audioSession: session4,
            barrierSynthesisTimeout: 0.06,
            outputLatencyProvider: { 0.0 }
        )
        sched4.disableBarrierTimeout = true
        var diags4: [String] = []
        sched4.onDiagnostic = { diags4.append($0) }
        var notices4: [String] = []
        let req4 = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "t5d", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "無効化タイムアウトテストよ。")],
            webGeneration: 1
        )
        let (_, barrier4) = sched4.submit(req4) { notices4.append($0) }
        var flushed4 = ""
        barrier4?.submitTextDelta("长时合成依然正常开闸。") { flushed4 += $0 }
        try? await Task.sleep(for: .milliseconds(160))
        await flushMainActorQueue()
        CHECK("5d disableBarrierTimeout=true waits indefinitely past 60ms without failing",
              sched4.disableBarrierTimeout && barrier4?.state == .armed && notices4.isEmpty && flushed4.isEmpty)

        try! worker4.emitChunk(jobIndex: 0, chunkIndex: 0)
        worker4.finishJob(jobIndex: 0, result: .success(AmadeusSynthesisMetrics(
            lazyLoadMs: 120, gptMs: 910, sovitsMs: 820, firstChunkTTFAMs: 1850,
            totalSynthMs: 1860, prefillBuckets: [256], sovitsBuckets: [192]
        )))
        await flushMainActorQueue()
        CHECK("5d Chunk 0 opens cleanly and logs timing breakdown",
              barrier4?.state == .opened && flushed4 == "长时合成依然正常开闸。" && player4.resumeCount == 1
              && diags4.contains { $0.contains("ttfa=1850ms") && $0.contains("buckets=p256/s192") })
        sched4.stopAll(reason: "cleanup")
    }

    print("[B6] Rule #6: Single-shot busy_skipped when multiSegmentQueueEnabled == false")
    do {
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(worker: worker, player: player, live2D: live2D, audioSession: session)
        sched.multiSegmentQueueEnabled = false

        let r1 = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "b1", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "最初のターンよ。")]
        )
        let (o1, b1) = sched.submit(r1)
        CHECK("Turn 1 acquired", o1 == .acceptedImmediate && b1 != nil)

        let r2 = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "b2", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .angry, motion: .none, summary: "二番目のターンよ。")]
        )
        let (o2, b2) = sched.submit(r2)
        CHECK("Turn 2 busy_skipped with no barrier", o2 == .busySkipped(reason: "perform_lock_busy") && b2 == nil && worker.jobs.count == 1)

        var text1 = ""
        b1?.submitTextDelta("第一轮。") { text1 += $0 }
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0)
        worker.finishJob(jobIndex: 0)
        await flushMainActorQueue()
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("Turn 1 complete -> Turn 3 succeeds", !sched.isBusy && sched.submit(r2).outcome == .acceptedImmediate)
        sched.stopAll(reason: "cleanup")
    }

    print("[C1] Section 7.4 #1: P1->P2->P3->F replacement & revocation (before and after P3 starts) + Soft Invalidation")
    do {
        // Case A: P1 (2 segs) active -> P2 queued -> P3 replaces P2 (revokes P1 seg[1]) -> F replaces P3 BEFORE P3 starts
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(worker: worker, player: player, live2D: live2D, audioSession: session, outputLatencyProvider: { 0 })
        let turnID = UUID()

        let p1 = AmadeusPerformRequest(
            sessionId: "s1", turnID: turnID, toolCallId: "p1", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "P1の最初よ。"),
                AmadeusPerformSegment(emotion: .question, motion: .none, summary: "P1の後半よ。")
            ],
            webGeneration: 1
        )
        _ = sched.submit(p1)
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0)
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 1)
        worker.finishJob(jobIndex: 0)
        await flushMainActorQueue()
        // Worker immediately starts pre-synthesizing P1 seg[1] in job[1]!
        CHECK("P1 seg[1] started pre-synthesis", worker.jobs.count == 2 && worker.startedTexts[1] == "P1の後半よ。")

        let p2 = AmadeusPerformRequest(sessionId: "s1", turnID: turnID, toolCallId: "p2", kind: .progress,
                                       segments: [AmadeusPerformSegment(emotion: .discontent, motion: .none, summary: "P2よ。")], webGeneration: 1)
        let (oP2, _) = sched.submit(p2)
        let p3 = AmadeusPerformRequest(sessionId: "s1", turnID: turnID, toolCallId: "p3", kind: .progress,
                                       segments: [AmadeusPerformSegment(emotion: .angry, motion: .none, summary: "P3よ。")], webGeneration: 1)
        let (oP3, _) = sched.submit(p3)
        let f = AmadeusPerformRequest(sessionId: "s1", turnID: turnID, toolCallId: "f", kind: .final,
                                      segments: [AmadeusPerformSegment(emotion: .normal, motion: .surprise, summary: "最終のFよ。")], webGeneration: 1)
        let (oF, bF) = sched.submit(f)

        CHECK("P2 queued, P3 replaced P2, F replaced P3 & armed no blocking barrier",
              oP2 == .acceptedQueued(droppedPendingCount: 0)
              && oP3 == .acceptedQueued(droppedPendingCount: 1)
              && oF == .acceptedQueued(droppedPendingCount: 1)
              && bF == nil)
        CHECK("P1 seg[1], P2, P3 cancelled cleanly before playback",
              worker.job(forSummary: "P1の後半よ。")?.token.isCancelled == true
              && worker.job(forSummary: "P2よ。")?.token.isCancelled == true
              && worker.job(forSummary: "P3よ。")?.token.isCancelled == true
              && player.enqueued.count == 2)

        // Worker emits F before P1 finishes!
        CHECK("F promoted to candidate synthesis cleanly", worker.startedTexts.last == "最終のFよ。")

        // Protection check #1: while F sits in `candidate` (`pending == nil`), late progress & duplicate same-turn final MUST be rejected!
        let latePWhileCandidate = AmadeusPerformRequest(sessionId: "s1", turnID: turnID, toolCallId: "lateP1", kind: .progress,
                                                        segments: [AmadeusPerformSegment(emotion: .angry, motion: .none, summary: "割り込みP1よ。")], webGeneration: 1)
        let dupFWhileCandidate = AmadeusPerformRequest(sessionId: "s1", turnID: turnID, toolCallId: "dupF1", kind: .final,
                                                       segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "重複F1よ。")], webGeneration: 1)
        CHECK("F protected in candidate against late progress & duplicate final",
              sched.submit(latePWhileCandidate).outcome == .busySkipped(reason: "final_in_flight")
              && sched.submit(dupFWhileCandidate).outcome == .busySkipped(reason: "same_turn_final_in_flight")
              && worker.job(forSummary: "最終のFよ。")?.token.isCancelled == false)

        try! worker.emitChunk(forSummary: "最終のFよ。", chunkIndex: 0)
        worker.finishJob(forSummary: "最終のFよ。")
        await flushMainActorQueue()

        // P1 plays chunk 0 -> unplayedPlayerChunks drops to 1 -> F commits into `queuedNextStarts` (`candidate == nil`)!
        player.simulateFinishNextChunk()
        await flushMainActorQueue()

        // Protection check #2: while F is in `queuedNextStarts` (`pending == nil && candidate == nil`), late progress & duplicate same-turn final MUST ALSO be rejected!
        let latePWhileQueued = AmadeusPerformRequest(sessionId: "s1", turnID: turnID, toolCallId: "lateP2", kind: .progress,
                                                     segments: [AmadeusPerformSegment(emotion: .angry, motion: .none, summary: "割り込みP2よ。")], webGeneration: 1)
        let dupFWhileQueued = AmadeusPerformRequest(sessionId: "s1", turnID: turnID, toolCallId: "dupF2", kind: .final,
                                                    segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "重複F2よ。")], webGeneration: 1)
        CHECK("F protected in queuedNextStarts against late progress & duplicate final",
              sched.submit(latePWhileQueued).outcome == .busySkipped(reason: "final_in_flight")
              && sched.submit(dupFWhileQueued).outcome == .busySkipped(reason: "same_turn_final_in_flight"))

        player.simulateFinishNextChunk() // finish P1 chunk 1 -> pad plays
        await flushMainActorQueue()
        player.simulateFinishNextChunk() // finish 300ms pad -> F starts!
        await flushMainActorQueue()
        CHECK("after P1 committed sentence + 300ms pad, F started with surprise cue", live2D.cuesApplied.last?.motion == "surprise")
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("all done -> idle", !sched.isBusy && session.activeBalance == 0)

        // Case B: P1->P2->P3 (P3 promoted & playing!), THEN F arrives AFTER P3 starts playing!
        let turnB = UUID()
        _ = sched.submit(AmadeusPerformRequest(sessionId: "s1", turnID: turnB, toolCallId: "b_p1", kind: .progress,
                                               segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "B_P1よ。")], webGeneration: 1))
        try! worker.emitChunk(forSummary: "B_P1よ。", chunkIndex: 0)
        worker.finishJob(forSummary: "B_P1よ。")
        await flushMainActorQueue()
        _ = sched.submit(AmadeusPerformRequest(sessionId: "s1", turnID: turnB, toolCallId: "b_p2", kind: .progress,
                                               segments: [AmadeusPerformSegment(emotion: .discontent, motion: .none, summary: "B_P2よ。")], webGeneration: 1))
        _ = sched.submit(AmadeusPerformRequest(sessionId: "s1", turnID: turnB, toolCallId: "b_p3", kind: .progress,
                                               segments: [AmadeusPerformSegment(emotion: .question, motion: .random2, summary: "B_P3よ。")], webGeneration: 1))
        try! worker.emitChunk(forSummary: "B_P3よ。", chunkIndex: 0)
        worker.finishJob(forSummary: "B_P3よ。")
        await flushMainActorQueue()
        // Finish B_P1 + pad -> B_P3 starts playing!
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("B_P3 started playing cleanly", live2D.cuesApplied.last?.motion == "random2")
        // Now F arrives AFTER P3 started playing!
        let (oFLate, _) = sched.submit(AmadeusPerformRequest(sessionId: "s1", turnID: turnB, toolCallId: "b_f", kind: .final,
                                                            segments: [AmadeusPerformSegment(emotion: .normal, motion: .random3, summary: "B_F遅着よ。")], webGeneration: 1))
        CHECK("F after P3 starts queues cleanly", oFLate == .acceptedQueued(droppedPendingCount: 0))
        try! worker.emitChunk(forSummary: "B_F遅着よ。", chunkIndex: 0)
        worker.finishJob(forSummary: "B_F遅着よ。")
        await flushMainActorQueue()
        player.simulateFinishNextChunk() // finish B_P3 -> pad
        await flushMainActorQueue()
        player.simulateFinishNextChunk() // finish pad -> B_F starts!
        await flushMainActorQueue()
        CHECK("B_F plays after B_P3 completes", live2D.cuesApplied.last?.motion == "random3")
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("Case B idle after B_F", !sched.isBusy && session.activeBalance == 0)

        // Case C: Soft invalidation test (S_N -> S_N+1)
        let turnOld = UUID()
        let oldReq = AmadeusPerformRequest(
            sessionId: "s1", turnID: turnOld, toolCallId: "old", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "前の文1よ。"),
                AmadeusPerformSegment(emotion: .discontent, motion: .none, summary: "前の文2よ。")
            ],
            webGeneration: 1
        )
        _ = sched.submit(oldReq)
        try! worker.emitChunk(forSummary: "前の文1よ。", chunkIndex: 0)
        try! worker.emitChunk(forSummary: "前の文1よ。", chunkIndex: 1)
        worker.finishJob(forSummary: "前の文1よ。")
        await flushMainActorQueue()
        let newTurn = UUID()
        sched.onNewUserTurnStarted(sessionId: "s1", turnID: newTurn)
        await flushMainActorQueue()
        CHECK("onNewUserTurnStarted revokes S_N seg[1] while letting S_N seg[0] finish", worker.job(forSummary: "前の文2よ。")?.token.isCancelled == true && sched.isBusy)
        player.simulateFinishNextChunk()
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("S_N seg[0] finishes cleanly -> idle without seg[1]", !sched.isBusy && live2D.cuesApplied.last?.expression != "unhappy")
    }

    print("[C2] Section 7.4 #2: Stop / session-switch at 4 critical boundaries (incl. backpressure deadlock check)")
    do {
        // Point 1: Stop after Chunk 0 buffered behind armed barrier
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(worker: worker, player: player, live2D: live2D, audioSession: session, outputLatencyProvider: { 0 })
        let req1 = AmadeusPerformRequest(sessionId: "s1", turnID: UUID(), toolCallId: "s1c", kind: .final,
                                         segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "一点目のテストよ。")])
        _ = sched.submit(req1)
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0)
        await flushMainActorQueue()
        sched.stopIfOwnedBy(sessionId: "s1", reason: "session_switched")
        CHECK("Point 1 stop releases lock & session cleanly", !sched.isBusy && session.activeBalance == 0)

        // Point 2: Stop while worker thread is blocked in Tier-2 backpressure wait (MUST wake without deadlock!)
        let queuePerf = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "bp", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "バックプレッシャー1。"),
                AmadeusPerformSegment(emotion: .question, motion: .none, summary: "バックプレッシャー2。")
            ]
        )
        _ = sched.submit(queuePerf)
        // Produce 2 chunks for Seg 0 so player holds >=2 (keeps Seg 1 uncommitted in Tier-2)
        try! worker.emitChunk(jobIndex: 1, chunkIndex: 0)
        try! worker.emitChunk(jobIndex: 1, chunkIndex: 1)
        try! worker.emitChunk(jobIndex: 1, chunkIndex: 2)
        worker.finishJob(jobIndex: 1)
        await flushMainActorQueue()

        final class BackpressureMonitor: @unchecked Sendable {
            private let lock = NSLock()
            private var _hit = false
            private var _exited = false
            func markHit() { lock.withLock { _hit = true } }
            func markExited() { lock.withLock { _exited = true } }
            var hit: Bool { lock.withLock { _hit } }
            var exited: Bool { lock.withLock { _exited } }
        }
        let bp = BackpressureMonitor()
        DispatchQueue.global().async {
            for idx in 0..<30 {
                if idx == 20 { bp.markHit() }
                do {
                    try worker.emitChunk(forSummary: "バックプレッシャー2。", chunkIndex: idx, sampleCount: 12000)
                } catch {
                    bp.markExited()
                    return
                }
            }
        }
        for _ in 0..<100 {
            if bp.hit { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        CHECK("Tier-2 worker entered bounded backpressure wait", bp.hit)
        sched.stopAll(reason: "stop_during_backpressure")
        for _ in 0..<100 {
            if bp.exited { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        CHECK("Point 2 stop woke blocked Tier-2 worker immediately (no deadlock) & freed lock", bp.exited && !sched.isBusy && session.activeBalance == 0)

        // Point 3: Stop in inter-segment gap after A ended before late B produces Chunk 0, then late B callback arrives!
        let gapReq = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "gap", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "ギャップ前よ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .none, summary: "ギャップ後よ。")
            ]
        )
        _ = sched.submit(gapReq)
        try! worker.emitChunk(jobIndex: 3, chunkIndex: 0)
        worker.finishJob(jobIndex: 3)
        await flushMainActorQueue()
        player.simulateFinishNextChunk() // A ends BEFORE late B produces Chunk 0!
        await flushMainActorQueue()
        sched.stopIfOwnedBy(sessionId: "s1", reason: "session_switch_in_gap")
        let cuesBeforeStale = live2D.cuesApplied.count
        worker.finishJob(jobIndex: 4, result: .success(.empty))
        await flushMainActorQueue()
        CHECK("Point 3 stale B callbacks ignored cleanly after gap stop", !sched.isBusy && session.activeBalance == 0 && live2D.cuesApplied.count == cuesBeforeStale && player.activeStreamID == nil)

        // Point 4: Stop racing with final onPlaybackCompleted callback -> balanced AudioSession
        let raceReq = AmadeusPerformRequest(sessionId: "s1", turnID: UUID(), toolCallId: "race", kind: .progress,
                                            segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "レーステストよ。")])
        _ = sched.submit(raceReq)
        try! worker.emitChunk(jobIndex: 5, chunkIndex: 0)
        worker.finishJob(jobIndex: 5)
        await flushMainActorQueue()
        let savedID = player.activeStreamID!
        sched.stopAll(reason: "stop_race")
        player.onPlaybackCompleted?(savedID)
        await flushMainActorQueue()
        CHECK("Point 4 stop + duplicate onPlaybackCompleted never double-decrements AudioSession", !sched.isBusy && session.activeBalance == 0 && session.beginCount == session.endCount)
    }

    print("[C3] Section 7.4 #3: Early B overlap & Late B gap telemetry + continuous stream + re-based startSample")
    do {
        let clock = TestClock()
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker, player: player, live2D: live2D, audioSession: session,
            minInterSegmentGapMs: 0.0,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock.current() }
        )

        // Early B: B chunk 0 arrives 200ms before A finishes playing
        let earlyReq = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "early", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "セグメントAよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "セグメントBよ。")
            ],
            webGeneration: 1
        )
        _ = sched.submit(earlyReq)
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 0, sampleCount: 12000)
        try! worker.emitChunk(jobIndex: 0, chunkIndex: 1, sampleCount: 12000)
        worker.finishJob(jobIndex: 0)
        await flushMainActorQueue()

        clock.advance(by: 50)
        try! worker.emitChunk(jobIndex: 1, chunkIndex: 0, sampleCount: 12000) // B ready!
        worker.finishJob(jobIndex: 1)
        await flushMainActorQueue()

        clock.advance(by: 200)
        player.simulateFinishNextChunk() // A chunk 0 finishes -> B promoted to player while A chunk 1 still playing!
        await flushMainActorQueue()

        clock.advance(by: 250)
        player.simulateFinishNextChunk() // A chunk 1 (final) finishes -> B starts gaplessly!
        await flushMainActorQueue()

        CHECK("Early B uses 1 continuous stream (no teardown, 1 lipSyncStart)",
              player.startUtteranceCalls.count == 1 && live2D.lipSyncStarts.count == 1)
        CHECK("Early B re-bases lipSync startSample continuously (0, 12000, 24000)",
              live2D.pushedChunks.map(\.startSample) == [0, 12000, 24000])
        if let rec = sched.telemetryRecords.last {
            CHECK("Early B telemetry: overlapMs > 0 and interSegmentGapMs == 0", rec.overlapMs >= 440 && rec.interSegmentGapMs == 0)
        } else {
            CHECK("Early B telemetry recorded", false)
        }
        CHECK("Early B switched Live2D cue to anger/surprise", live2D.cuesApplied.last?.expression == "anger" && live2D.cuesApplied.last?.motion == "surprise")
        player.simulateFinishNextChunk()
        await flushMainActorQueue()

        // Late B: B chunk 0 arrives 180ms AFTER A ended playback
        let lateReq = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "late", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "遅延前のAよ。"),
                AmadeusPerformSegment(emotion: .discontent, motion: .neutral, summary: "遅延後のBよ。")
            ],
            webGeneration: 1
        )
        _ = sched.submit(lateReq)
        try! worker.emitChunk(jobIndex: 2, chunkIndex: 0, sampleCount: 10000)
        worker.finishJob(jobIndex: 2)
        await flushMainActorQueue()

        clock.advance(by: 100)
        player.simulateFinishNextChunk() // A ends BEFORE B produces chunk 0!
        await flushMainActorQueue()
        CHECK("Late B keeps continuous stream open across gap", player.startUtteranceCalls.count == 2 && player.activeStreamID != nil)

        clock.advance(by: 180)
        try! worker.emitChunk(jobIndex: 3, chunkIndex: 0, sampleCount: 10000)
        worker.finishJob(jobIndex: 3)
        await flushMainActorQueue()

        if let rec = sched.telemetryRecords.last {
            CHECK("Late B telemetry: overlapMs == 0 and interSegmentGapMs > 0", rec.overlapMs == 0 && rec.interSegmentGapMs >= 170)
        } else {
            CHECK("Late B telemetry recorded", false)
        }
        CHECK("Late B switched expression to unhappy/neutral", live2D.cuesApplied.last?.expression == "unhappy" && live2D.cuesApplied.last?.motion == "neutral")
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("Late B cleans up PerformLock cleanly", !sched.isBusy && session.activeBalance == 0)
    }

    print("[C4] P1 #1: 3-segment (A,B,C) & 4-segment (A,B,C,D) fast pre-synthesis without duplicate/missed index")
    do {
        // 3 segments (100 samples each = 300 total)
        let worker3 = FakeSynthesisWorker()
        let player3 = FakeAudioPlayer()
        let live2D3 = RecordingLive2D()
        let session3 = RecordingAudioSession()
        let sched3 = AmadeusPerformanceScheduler(
            worker: worker3, player: player3, live2D: live2D3, audioSession: session3,
            outputLatencyProvider: { 0 }
        )
        let req3 = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "seg3", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "三段Aよ。"),
                AmadeusPerformSegment(emotion: .question, motion: .random2, summary: "三段Bよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "三段Cよ。")
            ],
            webGeneration: 1
        )
        _ = sched3.submit(req3)
        try! worker3.emitChunk(forSummary: "三段Aよ。", chunkIndex: 0, sampleCount: 100)
        worker3.finishJob(forSummary: "三段Aよ。")
        await flushMainActorQueue()
        try! worker3.emitChunk(forSummary: "三段Bよ。", chunkIndex: 0, sampleCount: 100)
        worker3.finishJob(forSummary: "三段Bよ。")
        await flushMainActorQueue()
        // Notice C starts pre-synthesizing BEFORE A finishes onPlayedBack!
        try! worker3.emitChunk(forSummary: "三段Cよ。", chunkIndex: 0, sampleCount: 100)
        worker3.finishJob(forSummary: "三段Cよ。")
        await flushMainActorQueue()

        while !player3.enqueued.isEmpty {
            player3.simulateFinishNextChunk()
            await flushMainActorQueue()
        }

        let segIndices3 = sched3.telemetryRecords.map { ($0.fromSegmentIndex, $0.toSegmentIndex) }
        CHECK("3-seg synthesized exactly once per segment", worker3.startedTexts == ["三段Aよ。", "三段Bよ。", "三段Cよ。"])
        CHECK("3-seg played all 300 speech samples + 2 pads and exited busy cleanly",
              player3.speechSamplesEnqueued == 300 && player3.padChunksEnqueued.count == 2
              && player3.playedSamplesTotal == player3.enqueuedSamplesTotal
              && !sched3.isBusy && session3.activeBalance == 0)
        CHECK("3-seg telemetry indices strictly 0->1, 1->2",
              segIndices3.count == 2 && segIndices3[0] == (0, 1) && segIndices3[1] == (1, 2))

        // 4 segments (100 samples each = 400 total)
        let worker4 = FakeSynthesisWorker()
        let player4 = FakeAudioPlayer()
        let live2D4 = RecordingLive2D()
        let session4 = RecordingAudioSession()
        let sched4 = AmadeusPerformanceScheduler(
            worker: worker4, player: player4, live2D: live2D4, audioSession: session4,
            outputLatencyProvider: { 0 }
        )
        let req4 = AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "seg4", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "四段Aよ。"),
                AmadeusPerformSegment(emotion: .question, motion: .none, summary: "四段Bよ。"),
                AmadeusPerformSegment(emotion: .discontent, motion: .none, summary: "四段Cよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "四段Dよ。")
            ],
            webGeneration: 1
        )
        _ = sched4.submit(req4)
        try! worker4.emitChunk(forSummary: "四段Aよ。", chunkIndex: 0, sampleCount: 100)
        worker4.finishJob(forSummary: "四段Aよ。")
        await flushMainActorQueue()
        try! worker4.emitChunk(forSummary: "四段Bよ。", chunkIndex: 0, sampleCount: 100)
        worker4.finishJob(forSummary: "四段Bよ。")
        await flushMainActorQueue()
        try! worker4.emitChunk(forSummary: "四段Cよ。", chunkIndex: 0, sampleCount: 100)
        worker4.finishJob(forSummary: "四段Cよ。")
        await flushMainActorQueue()

        player4.simulateFinishNextChunk() // A ends -> pad plays
        await flushMainActorQueue()
        player4.simulateFinishNextChunk() // pad ends -> B active, C commits, D starts synth
        await flushMainActorQueue()
        try! worker4.emitChunk(forSummary: "四段Dよ。", chunkIndex: 0, sampleCount: 100)
        worker4.finishJob(forSummary: "四段Dよ。")
        await flushMainActorQueue()

        while !player4.enqueued.isEmpty {
            player4.simulateFinishNextChunk()
            await flushMainActorQueue()
        }

        let segIndices4 = sched4.telemetryRecords.map { ($0.fromSegmentIndex, $0.toSegmentIndex) }
        CHECK("4-seg synthesized exactly once per segment", worker4.startedTexts == ["四段Aよ。", "四段Bよ。", "四段Cよ。", "四段Dよ。"])
        CHECK("4-seg played all 400 speech samples + 3 pads and exited busy cleanly",
              player4.speechSamplesEnqueued == 400 && player4.padChunksEnqueued.count == 3
              && player4.playedSamplesTotal == player4.enqueuedSamplesTotal
              && !sched4.isBusy && session4.activeBalance == 0)
        CHECK("4-seg telemetry indices strictly 0->1, 1->2, 2->3",
              segIndices4.count == 3 && segIndices4[0] == (0, 1) && segIndices4[1] == (1, 2) && segIndices4[2] == (2, 3))
    }

    print("[C5] P1 #2/#3: enqueueChunk hardware failure -> clean plain-text fallback + next-turn recovery")
    do {
        struct HardwareStartFailure: Error, LocalizedError {
            var errorDescription: String? { "HardwareEngineStartFailed(-10851)" }
        }
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker, player: player, live2D: live2D, audioSession: session,
            outputLatencyProvider: { 0 }
        )

        // Subcase 5a: Active `final` (armed barrier) rejects Chunk 0
        player.rejectEnqueueError = HardwareStartFailure()
        var noticesA: [String] = []
        let (_, barrierA) = sched.submit(
            AmadeusPerformRequest(sessionId: "s1", turnID: UUID(), toolCallId: "fail_final", kind: .final,
                                  segments: [AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "失敗最終よ。")], webGeneration: 1),
            noticeHandler: { noticesA.append($0) }
        )
        var flushedA = ""
        barrierA?.submitTextDelta("硬件不可用时文本照常展示。") { flushedA += $0 }
        try? worker.emitChunk(forSummary: "失敗最終よ。", chunkIndex: 0, sampleCount: 100)
        await flushMainActorQueue()
        CHECK("5a final enqueue failure notifies, flushes text ONLY, skips Live2D, frees lock/session",
              noticesA.count == 1 && flushedA == "硬件不可用时文本照常展示。" && live2D.cuesApplied.isEmpty
              && player.enqueuedSamplesTotal == 0 && !sched.isBusy && session.activeBalance == 0)

        // Subcase 5b: Active `progress` rejects Chunk 0
        var noticesB: [String] = []
        _ = sched.submit(
            AmadeusPerformRequest(sessionId: "s1", turnID: UUID(), toolCallId: "fail_prog", kind: .progress,
                                  segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "失敗進行よ。")], webGeneration: 1),
            noticeHandler: { noticesB.append($0) }
        )
        try? worker.emitChunk(forSummary: "失敗進行よ。", chunkIndex: 0, sampleCount: 100)
        await flushMainActorQueue()
        CHECK("5b progress enqueue failure notifies and releases lock/session cleanly",
              noticesB.count == 1 && player.enqueuedSamplesTotal == 0 && !sched.isBusy && session.activeBalance == 0)

        // Subcase 5c: Candidate chunk rejected after Segment A chunk 0 succeeded
        player.rejectEnqueueError = HardwareStartFailure()
        player.rejectOnChunkIndex = 1
        var noticesC: [String] = []
        _ = sched.submit(
            AmadeusPerformRequest(sessionId: "s1", turnID: UUID(), toolCallId: "fail_cand", kind: .progress,
                                  segments: [
                                    AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "候補前Aよ。"),
                                    AmadeusPerformSegment(emotion: .discontent, motion: .none, summary: "候補後Bよ。")
                                  ], webGeneration: 1),
            noticeHandler: { noticesC.append($0) }
        )
        try! worker.emitChunk(forSummary: "候補前Aよ。", chunkIndex: 0, sampleCount: 100)
        worker.finishJob(forSummary: "候補前Aよ。")
        await flushMainActorQueue()
        try? worker.emitChunk(forSummary: "候補後Bよ。", chunkIndex: 0, sampleCount: 100)
        await flushMainActorQueue()
        CHECK("5c candidate enqueue failure leaves only prior 100 samples, notifies, frees lock/session",
              noticesC.count == 1 && player.enqueuedSamplesTotal == 100 && !sched.isBusy && session.activeBalance == 0)

        // Subcase 5d: Next turn recovers completely once hardware recovers!
        player.rejectEnqueueError = nil
        player.rejectOnChunkIndex = nil
        var noticesD: [String] = []
        let (oD, bD) = sched.submit(
            AmadeusPerformRequest(sessionId: "s1", turnID: UUID(), toolCallId: "recover", kind: .final,
                                  segments: [AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "復帰テストよ。")], webGeneration: 1),
            noticeHandler: { noticesD.append($0) }
        )
        var flushedD = ""
        bD?.submitTextDelta("下一轮硬件恢复正常。") { flushedD += $0 }
        try! worker.emitChunk(forSummary: "復帰テストよ。", chunkIndex: 0, sampleCount: 100)
        worker.finishJob(forSummary: "復帰テストよ。")
        await flushMainActorQueue()
        CHECK("5d recovery turn opens barrier & plays cleanly",
              oD == .acceptedImmediate && bD?.state == .opened && noticesD.isEmpty && flushedD == "下一轮硬件恢复正常。" && player.enqueuedSamplesTotal == 100)
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("5d recovery turn releases PerformLock cleanly", !sched.isBusy && session.activeBalance == 0)
    }

    print("[C6] P2 #4: Ownership-fenced endAmadeusTurnOnLoopExit prevents stale turn clobbering")
    do {
        @MainActor
        final class SimulatedTurnHost {
            var amadeusTurn: AmadeusTurnState?
            var turnCurtainBarrier: TurnCurtainBarrier?

            func prepare(eligible: Bool = true) -> UUID? {
                guard eligible else { return nil }
                if let prior = turnCurtainBarrier, prior.state == .armed { prior.cancel() }
                turnCurtainBarrier = nil
                let tid = UUID()
                amadeusTurn = AmadeusTurnState(turnID: tid, sessionID: "s1", enabled: true)
                return tid
            }

            func endOnExit(ownedTurnID: UUID?) {
                guard let ownedTurnID else { return }
                if let barrier = turnCurtainBarrier, barrier.turnID == ownedTurnID {
                    if !barrier.alreadyHasVisibleText { barrier.cancel() }
                    turnCurtainBarrier = nil
                }
                if amadeusTurn?.turnID == ownedTurnID {
                    amadeusTurn = nil
                }
            }
        }

        let host = SimulatedTurnHost()
        let oldTurn = host.prepare(eligible: true)!
        host.turnCurtainBarrier = TurnCurtainBarrier(turnID: oldTurn, onOpen: {}, onFailOrTimeout: { _ in }, onCancel: {})

        let newTurn = host.prepare(eligible: true)!
        let newBarrier = TurnCurtainBarrier(turnID: newTurn, onOpen: {}, onFailOrTimeout: { _ in }, onCancel: {})
        host.turnCurtainBarrier = newBarrier
        host.amadeusTurn?.recordResult(toolCallId: "new-call", output: "{\"status\":\"accepted\"}", isError: false, isAcceptedFinalCall: true)

        // Late exit of oldTurn AND exit of an ineligible helper (`nil`) MUST leave newTurn intact!
        host.endOnExit(ownedTurnID: oldTurn)
        host.endOnExit(ownedTurnID: nil)
        CHECK("stale oldTurn & nil exits preserve newTurn barrier + hasFinalCall + dedup cache",
              host.turnCurtainBarrier === newBarrier
              && newBarrier.state == .armed
              && host.amadeusTurn?.turnID == newTurn
              && host.amadeusTurn?.hasFinalCall == true
              && host.amadeusTurn?.cachedResult(for: "new-call")?.output == "{\"status\":\"accepted\"}")

        host.endOnExit(ownedTurnID: newTurn)
        CHECK("newTurn own exit cancels armed barrier and clears amadeusTurn",
              host.turnCurtainBarrier == nil && newBarrier.state == .cancelled && host.amadeusTurn == nil)
    }

    print("[C7] Minimum 0.3s (300ms) Adaptive Inter-Segment & A->B Gap @ 32kHz (Early, Partial Late, Full Late)")
    do {
        // Case 1: Early B -> full 300ms (9,600 zero samples @ 32 kHz); B cue deferred until pad completes
        let clock1 = TestClock()
        let worker1 = FakeSynthesisWorker()
        let player1 = FakeAudioPlayer()
        let live2D1 = RecordingLive2D()
        let session1 = RecordingAudioSession()
        let sched1 = AmadeusPerformanceScheduler(
            worker: worker1, player: player1, live2D: live2D1, audioSession: session1,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock1.current() }
        )
        _ = sched1.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "gap_early", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "無音前Aよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "無音後Bよ。")
            ],
            webGeneration: 1
        ))
        try! worker1.emitChunk(forSummary: "無音前Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker1.finishJob(forSummary: "無音前Aよ。")
        await flushMainActorQueue()
        clock1.advance(by: 80)
        try! worker1.emitChunk(forSummary: "無音後Bよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker1.finishJob(forSummary: "無音後Bよ。")
        await flushMainActorQueue()

        CHECK("Early B @ 32kHz inserts 9,600-sample (300ms) silence pad",
              player1.padChunksEnqueued == [9600])
        CHECK("Early B lipSync chunks: speechA(0), pad(16000), speechB(25600)",
              live2D1.pushedChunks.map(\.startSample) == [0, 16000, 25600])

        clock1.advance(by: 420)
        player1.simulateFinishNextChunk() // A speech finishes -> silence pad now playing
        await flushMainActorQueue()
        CHECK("Early B Live2D cue NOT fired while 300ms silence pad plays",
              live2D1.cuesApplied.count == 1 && live2D1.cuesApplied.last?.expression == "smile1")

        clock1.advance(by: 300)
        player1.simulateFinishNextChunk() // 300ms silence pad finishes -> B promotes & Live2D fires!
        await flushMainActorQueue()
        CHECK("Early B Live2D cue fires right after 300ms pad ends",
              live2D1.cuesApplied.count == 2 && live2D1.cuesApplied.last?.expression == "anger" && live2D1.cuesApplied.last?.motion == "surprise")
        if let rec = sched1.telemetryRecords.last {
            CHECK("Early B telemetry: intentionalPauseMs == 300.0, interSegmentGapMs == 0, overlapMs > 0",
                  abs(rec.intentionalPauseMs - 300.0) < 0.01 && abs(rec.interSegmentGapMs) < 0.01 && rec.overlapMs >= 400)
        } else {
            CHECK("Early B telemetry recorded", false)
        }
        player1.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("Early B drains cleanly", !sched1.isBusy && session1.activeBalance == 0)

        // Case 2: Partial Late B -> A->B consecutive performances with 200ms natural gap -> 100ms (3,200 samples) pad!
        let clock2 = TestClock()
        let worker2 = FakeSynthesisWorker()
        let player2 = FakeAudioPlayer()
        let live2D2 = RecordingLive2D()
        let session2 = RecordingAudioSession()
        let sched2 = AmadeusPerformanceScheduler(
            worker: worker2, player: player2, live2D: live2D2, audioSession: session2,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock2.current() }
        )
        _ = sched2.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "gap_part_a", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "部分遅延Aよ。"),
                AmadeusPerformSegment(emotion: .question, motion: .surprise, summary: "部分遅延Bよ。")
            ],
            webGeneration: 1
        ))
        try! worker2.emitChunk(forSummary: "部分遅延Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker2.finishJob(forSummary: "部分遅延Aよ。")
        await flushMainActorQueue()

        clock2.advance(by: 500)
        player2.simulateFinishNextChunk() // A ends BEFORE B produces Chunk 0!
        await flushMainActorQueue()

        clock2.advance(by: 200) // natural gap = 200ms (< 300ms) -> remaining pad = 100ms (3,200 samples)
        try! worker2.emitChunk(forSummary: "部分遅延Bよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker2.finishJob(forSummary: "部分遅延Bよ。")
        await flushMainActorQueue()

        CHECK("Partial Late B (200ms elapsed) inserts 3,200-sample (100ms) silence pad",
              player2.padChunksEnqueued == [3200])
        CHECK("Partial Late B cue deferred during 100ms pad",
              live2D2.cuesApplied.count == 1 && live2D2.cuesApplied.last?.expression == "smile1")

        clock2.advance(by: 100)
        player2.simulateFinishNextChunk() // 100ms pad finishes -> B starts at total gap 300ms!
        await flushMainActorQueue()
        CHECK("Partial Late B cue fires after 100ms pad finishes",
              live2D2.cuesApplied.count == 2 && live2D2.cuesApplied.last?.expression == "surprise")
        if let rec = sched2.telemetryRecords.last {
            CHECK("Partial Late B telemetry: intentionalPauseMs ~= 100.0, interSegmentGapMs ~= 200.0, overlapMs == 0",
                  abs(rec.intentionalPauseMs - 100.0) < 0.01 && abs(rec.interSegmentGapMs - 200.0) < 0.01 && rec.overlapMs == 0)
        } else {
            CHECK("Partial Late B telemetry recorded", false)
        }
        player2.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("Partial Late B drains cleanly", !sched2.isBusy && session2.activeBalance == 0)

        // Case 3: Full Late B -> 400ms natural gap (>= 300ms) -> 0 pad samples, immediate promotion!
        let clock3 = TestClock()
        let worker3 = FakeSynthesisWorker()
        let player3 = FakeAudioPlayer()
        let live2D3 = RecordingLive2D()
        let session3 = RecordingAudioSession()
        let sched3 = AmadeusPerformanceScheduler(
            worker: worker3, player: player3, live2D: live2D3, audioSession: session3,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock3.current() }
        )
        _ = sched3.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "gap_full", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "完全遅延Aよ。"),
                AmadeusPerformSegment(emotion: .discontent, motion: .neutral, summary: "完全遅延Bよ。")
            ],
            webGeneration: 1
        ))
        try! worker3.emitChunk(forSummary: "完全遅延Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker3.finishJob(forSummary: "完全遅延Aよ。")
        await flushMainActorQueue()

        clock3.advance(by: 500)
        player3.simulateFinishNextChunk()
        await flushMainActorQueue()

        clock3.advance(by: 400) // natural gap = 400ms (>= 300ms) -> 0 pad!
        try! worker3.emitChunk(forSummary: "完全遅延Bよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker3.finishJob(forSummary: "完全遅延Bよ。")
        await flushMainActorQueue()

        CHECK("Full Late B (400ms elapsed) inserts 0 silence pad samples & starts B immediately",
              player3.padChunksEnqueued.isEmpty
              && live2D3.cuesApplied.count == 2
              && live2D3.cuesApplied.last?.expression == "unhappy"
              && live2D3.cuesApplied.last?.motion == "neutral")
        if let rec = sched3.telemetryRecords.last {
            CHECK("Full Late B telemetry: intentionalPauseMs == 0.0, interSegmentGapMs ~= 400.0, overlapMs == 0",
                  rec.intentionalPauseMs == 0.0 && abs(rec.interSegmentGapMs - 400.0) < 0.01 && rec.overlapMs == 0)
        } else {
            CHECK("Full Late B telemetry recorded", false)
        }
        player3.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("Full Late B drains cleanly", !sched3.isBusy && session3.activeBalance == 0)
    }

    // =========================================================================
    // [C8] Multi-chunk B (> playerQueueAheadLimit=4) promotion + availableRoom == 0 completion -> C
    // =========================================================================
    print("[C8] Multi-chunk B (6 chunks under limit=4) -> C promotion & availableRoom == 0 finalization")
    do {
        // (a) B finishes 6 chunks early, drains across A + pad + B promotions under limit=4, then C follows after all 6 B chunks + pad finish.
        let clock = TestClock()
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker,
            player: player,
            live2D: live2D,
            audioSession: session,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock.current() }
        )
        var diags: [String] = []
        sched.onDiagnostic = { diags.append($0) }

        _ = sched.submit(AmadeusPerformRequest(
            sessionId: "s1",
            turnID: UUID(),
            toolCallId: "c8a",
            kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "六連最初のAよ。"),
                AmadeusPerformSegment(emotion: .question, motion: .random1, summary: "六連中間のBよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "六連最後のCよ。")
            ],
            webGeneration: 1
        ))

        try! worker.emitChunk(forSummary: "六連最初のAよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "六連最初のAよ。")
        await flushMainActorQueue()
        CHECK("C8a: A cue applied, B pre-synthesis started",
              live2D.cuesApplied.count == 1 && worker.startedTexts == ["六連最初のAよ。", "六連中間のBよ。"])

        for idx in 0..<6 {
            try! worker.emitChunk(forSummary: "六連中間のBよ。", chunkIndex: idx, sampleCount: 16000, sampleRate: 32000)
        }
        worker.finishJob(forSummary: "六連中間のBよ。")
        await flushMainActorQueue()
        // At this point player holds: [A0, Pad_AB(9600), B0, B1] (unplayed=4); B2..B5 remain in B's RevocableChunkQueue.
        CHECK("C8a: A + Pad_AB + first 2 B chunks queued under limit=4, C not yet started",
              player.enqueued.count == 4 && player.padChunksEnqueued.count == 1 && !worker.startedTexts.contains("六連最後のCよ。"))

        // Play A0 -> unplayed drops to 3, B2 drains -> Pad_AB + B0..B2 (unplayed=4).
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("C8a: After A0 finishes, still waiting on Pad_AB before B promotes",
              live2D.cuesApplied.count == 1)

        // Play Pad_AB -> B promotes while current.candidate STILL owns B (B3..B5 in B.chunkQueue!).
        clock.advance(by: 300)
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("C8a: Pad_AB finished -> B cue applied (cues=2), candidate continues owning B3..B5",
              live2D.cuesApplied.count == 2
              && live2D.cuesApplied.last?.expression == "surprise"
              && live2D.cuesApplied.last?.motion == "random1")

        // Play B0, B1, B2 -> remaining B3, B4, B5 drain into player; C starts synthesizing once B5 drains!
        for bPlayed in 0..<3 {
            player.simulateFinishNextChunk()
            await flushMainActorQueue()
            CHECK("C8a: Playing B chunk \(bPlayed) does NOT prematurely promote C",
                  live2D.cuesApplied.count == 2)
        }
        CHECK("C8a: All 6 chunks of B drained -> C synthesis started",
              worker.startedTexts.contains("六連最後のCよ。"))

        try! worker.emitChunk(forSummary: "六連最後のCよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        try! worker.emitChunk(forSummary: "六連最後のCよ。", chunkIndex: 1, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "六連最後のCよ。")
        await flushMainActorQueue()

        // Play B3, B4 -> C must NOT promote until ALL 6 chunks of B finish!
        player.simulateFinishNextChunk() // B3
        await flushMainActorQueue()
        CHECK("C8a: After B3, C still not promoted", live2D.cuesApplied.count == 2)
        player.simulateFinishNextChunk() // B4 (now unplayed=1: B5 -> C commits with Pad_BC!)
        await flushMainActorQueue()
        CHECK("C8a: After B4, C committed with Pad_BC but NOT promoted yet (B5 still playing)",
              live2D.cuesApplied.count == 2 && player.padChunksEnqueued.count == 2)

        // Play B5 (final 6th chunk of B) -> B_playback_ended fires, Pad_BC still ahead of C!
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("C8a: After B5 (6th B chunk), C still waits for Pad_BC",
              live2D.cuesApplied.count == 2
              && diags.contains { $0.contains("A_playback_ended") && $0.contains("seg=1") })

        // Play Pad_BC -> C promotes cleanly after all 6 chunks of B + Pad_BC finish!
        clock.advance(by: 300)
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("C8a: C promotes ONLY after all 6 chunks of B + Pad_BC finish",
              live2D.cuesApplied.count == 3
              && live2D.cuesApplied.last?.expression == "anger"
              && live2D.cuesApplied.last?.motion == "surprise")

        player.simulateFinishNextChunk() // C0
        player.simulateFinishNextChunk() // C1
        await flushMainActorQueue()
        CHECK("C8a: Full 3-segment stream drains cleanly to !isBusy", !sched.isBusy && session.activeBalance == 0)

        // (b) B finishes synthesis AFTER promoting while unplayedPlayerChunks == 4 (availableRoom == 0) -> C still finalizes & plays!
        let clockB = TestClock()
        let workerB = FakeSynthesisWorker()
        let playerB = FakeAudioPlayer()
        let live2DB = RecordingLive2D()
        let sessionB = RecordingAudioSession()
        let schedB = AmadeusPerformanceScheduler(
            worker: workerB,
            player: playerB,
            live2D: live2DB,
            audioSession: sessionB,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clockB.current() }
        )
        _ = schedB.submit(AmadeusPerformRequest(
            sessionId: "s1",
            turnID: UUID(),
            toolCallId: "c8b",
            kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "満杯Aよ。"),
                AmadeusPerformSegment(emotion: .question, motion: .random1, summary: "満杯Bよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .random3, summary: "満杯Cよ。")
            ],
            webGeneration: 1
        ))
        try! workerB.emitChunk(forSummary: "満杯Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        workerB.finishJob(forSummary: "満杯Aよ。")
        await flushMainActorQueue()

        // Emit 4 chunks of B WITHOUT calling finishJob yet; promote A0 + Pad_AB so player reaches unplayed == 4.
        for idx in 0..<4 {
            try! workerB.emitChunk(forSummary: "満杯Bよ。", chunkIndex: idx, sampleCount: 16000, sampleRate: 32000)
        }
        await flushMainActorQueue()
        playerB.simulateFinishNextChunk() // A0 finishes -> Pad_AB + B0 + B1 + B2? wait: B0..B2 drained at A0 (unplayed=4)
        await flushMainActorQueue()
        clockB.advance(by: 300)
        playerB.simulateFinishNextChunk() // Pad_AB finishes -> B promotes as active & candidate; B3 drains (unplayed=4!)
        await flushMainActorQueue()
        CHECK("C8b: unplayedPlayerChunks is 4 (availableRoom == 0) with B promoted & synth still open",
              playerB.enqueued.count == 4 && live2DB.cuesApplied.count == 2 && !workerB.startedTexts.contains("満杯Cよ。"))

        // Now B completes synthesis with 0 more chunks while availableRoom == 0!
        workerB.finishJob(forSummary: "満杯Bよ。")
        await flushMainActorQueue()
        CHECK("C8b: finishJob with availableRoom == 0 finalizes B boundary & immediately starts C",
              workerB.startedTexts.contains("満杯Cよ。"))

        try! workerB.emitChunk(forSummary: "満杯Cよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        workerB.finishJob(forSummary: "満杯Cよ。")
        await flushMainActorQueue()
        while !playerB.enqueued.isEmpty {
            clockB.advance(by: 300)
            playerB.simulateFinishNextChunk()
            await flushMainActorQueue()
        }
        CHECK("C8b: C promotes and entire stream drains cleanly to !isBusy",
              live2DB.cuesApplied.map(\.expression) == ["smile1", "surprise", "anger"]
              && !schedB.isBusy && sessionB.activeBalance == 0)
    }

    // =========================================================================
    // [C9] [A, B_fail_before_chunk0, C] and 0-sample candidate discard + clean recovery
    // =========================================================================
    print("[C9] Candidate failure before chunk 0 / 0-sample completion discards B without pad/cue & plays C")
    do {
        // (a) [A, B_fail_before_chunk0, C]
        let clock = TestClock()
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        var notices: [String] = []
        let sched = AmadeusPerformanceScheduler(
            worker: worker,
            player: player,
            live2D: live2D,
            audioSession: session,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock.current() }
        )
        var diags: [String] = []
        sched.onDiagnostic = { diags.append($0) }
        _ = sched.submit(AmadeusPerformRequest(
            sessionId: "s1",
            turnID: UUID(),
            toolCallId: "c9a",
            kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "正常なAよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "ゼロ失敗Bよ。"),
                AmadeusPerformSegment(emotion: .question, motion: .random2, summary: "後続のCよ。")
            ],
            webGeneration: 1
        ), noticeHandler: { notices.append($0) })

        try! worker.emitChunk(forSummary: "正常なAよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "正常なAよ。")
        await flushMainActorQueue()
        CHECK("C9a: A queued & B synthesis started", worker.startedTexts == ["正常なAよ。", "ゼロ失敗Bよ。"])

        let padsBeforeFail = player.padChunksEnqueued.count
        worker.finishJob(
            forSummary: "ゼロ失敗Bよ。",
            result: .failure(NSError(domain: "AmadeusCore", code: -500, userInfo: [NSLocalizedDescriptionKey: "Pre-chunk0 failure"]))
        )
        await flushMainActorQueue()

        CHECK("C9a: B discarded with 0 pad & no B Live2D cue; C synthesis started",
              player.padChunksEnqueued.count == padsBeforeFail
              && live2D.cuesApplied.map { "\($0.expression ?? "nil")/\($0.motion ?? "nil")" } == ["smile1/none"]
              && notices.contains { $0.contains("Pre-chunk0 failure") }
              && worker.startedTexts.contains("後続のCよ。"))

        try! worker.emitChunk(forSummary: "後続のCよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "後続のCよ。")
        await flushMainActorQueue()

        while !player.enqueued.isEmpty {
            clock.advance(by: 300)
            player.simulateFinishNextChunk()
            await flushMainActorQueue()
        }
        CHECK("C9a: C plays cleanly after discarded B without any B cue; !isBusy",
              live2D.cuesApplied.map { "\($0.expression ?? "nil")/\($0.motion ?? "nil")" } == ["smile1/none", "surprise/random2"]
              && !live2D.cuesApplied.contains { $0.expression == "anger" }
              && !sched.isBusy
              && session.activeBalance == 0)

        // (b) [A, B_empty_success_0_samples, C] with A already played out
        let clock2 = TestClock()
        let worker2 = FakeSynthesisWorker()
        let player2 = FakeAudioPlayer()
        let live2D2 = RecordingLive2D()
        let session2 = RecordingAudioSession()
        let sched2 = AmadeusPerformanceScheduler(
            worker: worker2,
            player: player2,
            live2D: live2D2,
            audioSession: session2,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock2.current() }
        )
        _ = sched2.submit(AmadeusPerformRequest(
            sessionId: "s1",
            turnID: UUID(),
            toolCallId: "c9b",
            kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "空前Aよ。"),
                AmadeusPerformSegment(emotion: .discontent, motion: .neutral, summary: "空のBよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .random1, summary: "再開Cよ。")
            ],
            webGeneration: 1
        ))
        try! worker2.emitChunk(forSummary: "空前Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker2.finishJob(forSummary: "空前Aよ。")
        await flushMainActorQueue()

        // Let A finish playing BEFORE B completes with 0 samples!
        player2.simulateFinishNextChunk()
        await flushMainActorQueue()
        worker2.finishJob(forSummary: "空のBよ。", result: .success(.empty))
        await flushMainActorQueue()

        CHECK("C9b: Empty 0-sample B discarded with 0 pad & no cue; C starts synthesizing",
              player2.padChunksEnqueued.isEmpty
              && live2D2.cuesApplied.map { "\($0.expression ?? "nil")/\($0.motion ?? "nil")" } == ["smile1/none"]
              && worker2.startedTexts.contains("再開Cよ。"))

        clock2.advance(by: 400)
        try! worker2.emitChunk(forSummary: "再開Cよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker2.finishJob(forSummary: "再開Cよ。")
        await flushMainActorQueue()
        player2.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("C9b: C promotes immediately on late gap after discarded empty B & reaches !isBusy",
              live2D2.cuesApplied.map { "\($0.expression ?? "nil")/\($0.motion ?? "nil")" } == ["smile1/none", "anger/random1"]
              && !sched2.isBusy
              && session2.activeBalance == 0)

        // (c) [A, B_fail_before_chunk0] with no C and A already played out -> PerformLock released!
        let worker3 = FakeSynthesisWorker()
        let player3 = FakeAudioPlayer()
        let live2D3 = RecordingLive2D()
        let session3 = RecordingAudioSession()
        let sched3 = AmadeusPerformanceScheduler(
            worker: worker3,
            player: player3,
            live2D: live2D3,
            audioSession: session3,
            outputLatencyProvider: { 0 }
        )
        _ = sched3.submit(AmadeusPerformRequest(
            sessionId: "s1",
            turnID: UUID(),
            toolCallId: "c9c",
            kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "終端前Aよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "末尾ゼロ失敗Bよ。")
            ],
            webGeneration: 1
        ))
        try! worker3.emitChunk(forSummary: "終端前Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker3.finishJob(forSummary: "終端前Aよ。")
        await flushMainActorQueue()
        player3.simulateFinishNextChunk()
        await flushMainActorQueue()
        worker3.finishJob(
            forSummary: "末尾ゼロ失敗Bよ。",
            result: .failure(NSError(domain: "AmadeusCore", code: -501, userInfo: [NSLocalizedDescriptionKey: "Tail fail"]))
        )
        await flushMainActorQueue()
        CHECK("C9c: Failed terminal B after played A releases PerformLock cleanly with 0 pad & no B cue",
              player3.padChunksEnqueued.isEmpty
              && live2D3.cuesApplied.map { "\($0.expression ?? "nil")/\($0.motion ?? "nil")" } == ["smile1/none"]
              && !sched3.isBusy
              && session3.activeBalance == 0)
    }

    // =========================================================================
    // [C10] Live2DController fullscreen overlay pause/resume keeps active audio & cues intact
    // =========================================================================
    print("[C10] Live2DController fullscreen overlay pause/resume preserves active audio & cues/lip-sync")
    do {
        let webView = RecordingWebTarget()
        let controller = Live2DController()
        controller.attachTarget(webView)

        // Setting overlay pause BEFORE ready marks state without dispatching until WebScene is ready.
        controller.setOverlayPaused(true)
        CHECK("C10: isOverlayPaused tracks true before ready with 0 early JS dispatches",
              controller.isOverlayPaused && !controller.isReady && webView.commandTypes.isEmpty)

        // Ready arrives (e.g. initial load or WebView reload while expanded): dispatches resume + pauseRender.
        controller.handleMessage([
            "type": "ready",
            "expressions": ["smile1", "surprise", "unhappy", "anger"],
            "motions": [["group": "random1", "count": 2], ["group": "surprise", "count": 1]]
        ])
        CHECK("C10: on ready while overlay paused, dispatches resume + pauseRender cleanly",
              controller.isReady
              && controller.isOverlayPaused
              && webView.commandTypes == ["resume", "pauseRender"])

        // Pull down before starting playback -> resumeRender.
        webView.dispatchedCommands.removeAll()
        controller.setOverlayPaused(false)
        CHECK("C10: setOverlayPaused(false) dispatches resumeRender",
              !controller.isOverlayPaused && webView.commandTypes == ["resumeRender"])

        // Wire real Live2DController into AmadeusPerformanceScheduler & start 2-segment speaking utterance.
        let clock = TestClock()
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker,
            player: player,
            live2D: Live2DControllerBridge(controller: controller),
            audioSession: session,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock.current() }
        )

        let (_, barrier) = sched.submit(AmadeusPerformRequest(
            sessionId: "s1",
            turnID: UUID(),
            toolCallId: "c10",
            kind: .final,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "オーバーレイ前のAよ。"),
                AmadeusPerformSegment(emotion: .angry, motion: .random1, summary: "オーバーレイ中のBよ。")
            ],
            webGeneration: controller.webGeneration
        ))
        try! worker.emitChunk(forSummary: "オーバーレイ前のAよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "オーバーレイ前のAよ。")
        var flushed = ""
        barrier?.submitTextDelta("回答", onFlush: { flushed += $0 })
        await flushMainActorQueue()
        CHECK("C10: initial utterance opens barrier and applies A expression",
              flushed == "回答" && sched.isBusy && !player.isPaused
              && webView.commandTypes.contains("expression")
              && webView.commandTypes.contains("lipSyncStart"))

        // Pull up fullscreen text sheet MID-SPEECH -> pauses render only, audio & scheduler keep running!
        webView.dispatchedCommands.removeAll()
        controller.setOverlayPaused(true)
        CHECK("C10: pull-up mid-speech dispatches ONLY pauseRender (no pause/lipSyncStop) & keeps audio alive",
              controller.isOverlayPaused
              && webView.commandTypes == ["pauseRender"]
              && sched.isBusy
              && player.isBusy
              && player.stopCount == 0
              && session.activeBalance == 1)

        // While overlay is paused, B finishes pre-synth and promotes -> cue & lipSyncChunk MUST still forward!
        try! worker.emitChunk(forSummary: "オーバーレイ中のBよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "オーバーレイ中のBよ。")
        await flushMainActorQueue()
        player.simulateFinishNextChunk() // A0 finishes
        await flushMainActorQueue()
        clock.advance(by: 300)
        player.simulateFinishNextChunk() // Pad_AB finishes -> B promotes!
        await flushMainActorQueue()

        let commandsWhileOverlayPaused = webView.dispatchedCommands
        let hasAngerExpression = commandsWhileOverlayPaused.contains {
            ($0["type"] as? String) == "expression" && ($0["name"] as? String) == "anger"
        }
        let hasRandom1Motion = commandsWhileOverlayPaused.contains {
            ($0["type"] as? String) == "motion" && ($0["group"] as? String) == "random1"
        }
        CHECK("C10: expressions, motions, and lipSyncChunk still sync while isOverlayPaused == true",
              controller.isOverlayPaused
              && hasAngerExpression
              && hasRandom1Motion
              && webView.commandTypes.contains("lipSyncChunk")
              && !webView.commandTypes.contains("lipSyncStop"))

        // Pull back down -> resumeRender and let audio finish naturally.
        webView.dispatchedCommands.removeAll()
        controller.setOverlayPaused(false)
        CHECK("C10: pull-down dispatches resumeRender without resetting audio",
              !controller.isOverlayPaused
              && webView.commandTypes == ["resumeRender"]
              && sched.isBusy
              && player.stopCount == 0)

        player.simulateFinishNextChunk() // B0 finishes -> natural stream completion
        await flushMainActorQueue()
        CHECK("C10: audio finishes cleanly after resume -> PerformLock released & lipSyncStop dispatched",
              !sched.isBusy
              && session.activeBalance == 0
              && webView.commandTypes.contains("lipSyncStop"))

        // Contrast: app-background setActive(false) sends pause + lipSyncStop.
        webView.dispatchedCommands.removeAll()
        controller.setActive(false)
        CHECK("C10: setActive(false) dispatches pause + lipSyncStop (distinct from setOverlayPaused)",
              !controller.isActive && webView.commandTypes == ["pause", "lipSyncStop"])
    }

    print("[C11] Option 1B warm shared WKWebView reparenting & teardown lifecycle")
    do {
        final class FakeHostToken {}
        let controller = Live2DController()
        let hostA = FakeHostToken()
        let hostB = FakeHostToken()
        var factoryCalls = 0
        var teardownCalls = 0
        var createdTargets: [RecordingWebTarget] = []

        func makeTarget() -> (target: any Live2DWebTarget, teardown: (any Live2DWebTarget) -> Void) {
            factoryCalls += 1
            let mock = RecordingWebTarget()
            createdTargets.append(mock)
            return (mock, { _ in teardownCalls += 1 })
        }

        // 1. Cold start on Session A creates and loads once.
        let targetA = controller.attachHost(hostA, ensureTarget: makeTarget) as! RecordingWebTarget
        let genAfterColdStart = controller.webGeneration
        controller.handleMessage(["type": "ready", "expressions": ["neutral", "anger"], "motions": [["group": "random1", "count": 1]]])
        CHECK("C11: cold attachHost creates target, loads once, becomes ready",
              factoryCalls == 1
              && targetA.loadedURLs.count == 1
              && controller.hasWarmWebTarget
              && controller.isReady
              && controller.currentHost === hostA)

        // 2. Switch to Session B reparents WITHOUT reloading or bumping webGeneration.
        let targetB = controller.attachHost(hostB, ensureTarget: makeTarget) as! RecordingWebTarget
        CHECK("C11: warm attachHost on Session B reuses exact target with zero reload and stable gen",
              targetB === targetA
              && factoryCalls == 1
              && targetA.loadedURLs.count == 1
              && controller.webGeneration == genAfterColdStart
              && controller.isReady
              && controller.currentHost === hostB)

        // 3. Stale Session A dismantle detaches hostA AFTER hostB attached -> must NOT clear hostB or destroy target.
        controller.detachHost(hostA)
        CHECK("C11: stale detachHost(hostA) does not clear active hostB or tear down warm target",
              controller.currentHost === hostB
              && controller.hasWarmWebTarget
              && controller.isReady
              && teardownCalls == 0)

        // 4. Leaving chat detaches hostB -> clears activeHost but keeps warm target alive for 0ms re-entry.
        controller.detachHost(hostB)
        CHECK("C11: detachHost(hostB) clears activeHost while preserving warm ready target",
              controller.currentHost == nil
              && controller.hasWarmWebTarget
              && controller.isReady
              && teardownCalls == 0)

        // 5. Explicit destroySharedWebView() invokes teardown, clears readiness, and allows fresh cold creation.
        var interruptedCount = 0
        controller.onSceneInterrupted = { interruptedCount += 1 }
        controller.destroySharedWebView()
        CHECK("C11: destroySharedWebView() tears down warm target and resets readiness",
              !controller.hasWarmWebTarget
              && !controller.isReady
              && teardownCalls == 1
              && interruptedCount == 1)

        let targetC = controller.attachHost(hostA, ensureTarget: makeTarget) as! RecordingWebTarget
        CHECK("C11: attachHost after destroySharedWebView() creates fresh target and bumps webGeneration",
              targetC !== targetA
              && factoryCalls == 2
              && targetC.loadedURLs.count == 1
              && controller.webGeneration == genAfterColdStart + 1)
    }

    print("[C12] 2s post-perform idle reset (motion=neutral ONLY, preserving expression) & cancellation on new perform/stopAll")
    do {
        CHECK("Scheduler defaultPostPerformIdleResetDelayMs == 2_000.0",
              AmadeusPerformanceScheduler.defaultPostPerformIdleResetDelayMs == 2_000.0)

        // (a) Real Live2DController resets body motion ("neutral", 0) ONLY after idle delay, keeping expression intact.
        let webTarget = RecordingWebTarget()
        let controller = Live2DController()
        controller.attachTarget(webTarget)
        controller.handleMessage([
            "type": "ready",
            "expressions": ["neutral", "smile1", "anger"],
            "motions": [["group": "random1", "count": 1], ["group": "neutral", "count": 1]]
        ])

        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker,
            player: player,
            live2D: Live2DControllerBridge(controller: controller),
            audioSession: session,
            postPerformIdleResetDelayMs: 450.0,
            outputLatencyProvider: { 0 }
        )

        let (_, barrier) = sched.submit(AmadeusPerformRequest(
            sessionId: "s1",
            turnID: UUID(),
            toolCallId: "c12a",
            kind: .final,
            segments: [AmadeusPerformSegment(emotion: .angry, motion: .random1, summary: "動作テストAよ。")],
            webGeneration: controller.webGeneration
        ))
        try! worker.emitChunk(forSummary: "動作テストAよ。", chunkIndex: 0)
        worker.finishJob(forSummary: "動作テストAよ。")
        var flushed = ""
        barrier?.submitTextDelta("Done") { flushed += $0 }
        await flushMainActorQueue(rounds: 2)
        player.simulateFinishNextChunk()
        await flushMainActorQueue(rounds: 2)

        let cmdCountBeforeWait = webTarget.dispatchedCommands.count
        let neutralMotionCountImmediately = webTarget.dispatchedCommands.filter {
            ($0["type"] as? String) == "motion" && ($0["group"] as? String) == "neutral"
        }.count
        CHECK("C12a: playback finished cleanly & neutral motion has not fired immediately",
              !sched.isBusy && session.activeBalance == 0 && neutralMotionCountImmediately == 0)

        try? await Task.sleep(for: .milliseconds(650))
        await flushMainActorQueue(rounds: 2)
        let tailCommands = Array(webTarget.dispatchedCommands.dropFirst(cmdCountBeforeWait))
        let tailTypes = tailCommands.compactMap { $0["type"] as? String }
        let hasMotionOnlyReset = tailTypes == ["motion"]
            && (tailCommands[0]["group"] as? String) == "neutral"
            && (tailCommands[0]["index"] as? Int) == 0
            && controller.currentExpression == "anger"
            && controller.currentMotionGroup == "neutral"
        CHECK("C12a: after idle delay, dispatches ONLY motion(neutral, 0) without resetting expression",
              hasMotionOnlyReset)

        // (b) New perform starting before delay expires cancels Turn 1 timer and fires only after Turn 2 ends.
        let worker2 = FakeSynthesisWorker()
        let player2 = FakeAudioPlayer()
        let live2D2 = RecordingLive2D()
        let session2 = RecordingAudioSession()
        let sched2 = AmadeusPerformanceScheduler(
            worker: worker2,
            player: player2,
            live2D: live2D2,
            audioSession: session2,
            postPerformIdleResetDelayMs: 450.0,
            outputLatencyProvider: { 0 }
        )

        let (_, barrier2a) = sched2.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "c12b1", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .random2, summary: "一回戦よ。")],
            webGeneration: 1
        ))
        try! worker2.emitChunk(forSummary: "一回戦よ。", chunkIndex: 0)
        worker2.finishJob(forSummary: "一回戦よ。")
        barrier2a?.submitTextDelta("First") { _ in }
        await flushMainActorQueue(rounds: 2)
        player2.simulateFinishNextChunk()
        await flushMainActorQueue(rounds: 2)

        // Start Turn 2 well before Turn 1's 450ms idle delay expires!
        let (_, barrier2b) = sched2.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "c12b2", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .question, motion: .random3, summary: "二回戦よ。")],
            webGeneration: 1
        ))
        try! worker2.emitChunk(forSummary: "二回戦よ。", chunkIndex: 0)
        worker2.finishJob(forSummary: "二回戦よ。")
        barrier2b?.submitTextDelta("Second") { _ in }
        try? await Task.sleep(for: .milliseconds(600)) // Well past Turn 1's 450ms timer while Turn 2 is playing!
        await flushMainActorQueue(rounds: 2)
        CHECK("C12b: new perform cancels pending Turn 1 motion reset while Turn 2 is active",
              live2D2.motionResets.isEmpty && sched2.isBusy)

        player2.simulateFinishNextChunk()
        await flushMainActorQueue(rounds: 2)
        try? await Task.sleep(for: .milliseconds(650))
        await flushMainActorQueue(rounds: 2)
        CHECK("C12b: Turn 2 fires motion reset exactly once after Turn 2 finishes & idles",
              live2D2.motionResets.count == 1 && !sched2.isBusy)

        // (c) stopAll cancels pending idle reset cleanly.
        sched2.stopAll(reason: "cancel_idle_reset")
        let worker3 = FakeSynthesisWorker()
        let player3 = FakeAudioPlayer()
        let live2D3 = RecordingLive2D()
        let session3 = RecordingAudioSession()
        let sched3 = AmadeusPerformanceScheduler(
            worker: worker3, player: player3, live2D: live2D3, audioSession: session3,
            postPerformIdleResetDelayMs: 500.0, outputLatencyProvider: { 0 }
        )
        let (_, barrier3) = sched3.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "c12c", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "停止テストよ。")],
            webGeneration: 1
        ))
        try! worker3.emitChunk(forSummary: "停止テストよ。", chunkIndex: 0)
        worker3.finishJob(forSummary: "停止テストよ。")
        barrier3?.submitTextDelta("Stop") { _ in }
        await flushMainActorQueue(rounds: 2)
        player3.simulateFinishNextChunk()
        await flushMainActorQueue(rounds: 2)
        CHECK("C12c: pending idle motion reset has not fired yet before stopAll", live2D3.motionResets.isEmpty)
        sched3.stopAll(reason: "session_switched")
        try? await Task.sleep(for: .milliseconds(650))
        await flushMainActorQueue(rounds: 2)
        CHECK("C12c: stopAll cancels pending idle motion reset", live2D3.motionResets.isEmpty)
    }

    // =========================================================================
    // [C13] Race #1: A's last chunk played, onPlaybackCompleted(A) in flight, submit(B) arrives
    // =========================================================================
    print("[C13] Race #1: submit(B) while A closed & onPlaybackCompleted(A) still in flight -> B plays 100% & no token leak")
    do {
        // (a) A plays last chunk -> markProducerFinished called -> onPlaybackCompleted(A) pending ->
        //     submit(B) queues -> A's onPlaybackCompleted executes -> B emits Chunk 0 + finishes -> B plays 100%!
        let clock = TestClock()
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        player.deferPlaybackCompleted = true
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        let sched = AmadeusPerformanceScheduler(
            worker: worker,
            player: player,
            live2D: live2D,
            audioSession: session,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock.current() }
        )

        let turnID = UUID()
        let reqA = AmadeusPerformRequest(
            sessionId: "s1", turnID: turnID, toolCallId: "c13_a", kind: .progress,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .random1, summary: "先行Aよ。")],
            webGeneration: 1
        )
        _ = sched.submit(reqA)
        let streamA = player.activeStreamID!
        try! worker.emitChunk(forSummary: "先行Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "先行Aよ。")
        await flushMainActorQueue()

        // A's last chunk plays -> markProducerFinished closes streamA, onPlaybackCompleted(streamA) stays in flight!
        player.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("C13a: A closed on player with onPlaybackCompleted(A) still in flight",
              player.deferredCompletedIDs == [streamA] && sched.isBusy && session.activeBalance == 1)

        // Submit B inside that exact async gap!
        let reqB = AmadeusPerformRequest(
            sessionId: "s1", turnID: turnID, toolCallId: "c13_b", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "競合Bよ。")],
            webGeneration: 1
        )
        let (outcomeB, barrierB) = sched.submit(reqB)
        let streamB = player.activeStreamID
        let jobB = worker.job(forSummary: "競合Bよ。")
        CHECK("C13a: submit(B) returns acceptedQueued, rotates player utterance, and starts B synthesis",
              outcomeB == .acceptedQueued(droppedPendingCount: 0)
              && barrierB == nil
              && streamB != nil
              && streamB != streamA
              && jobB != nil
              && jobB?.token.isCancelled == false)

        // Now deliver A's late onPlaybackCompleted(streamA)!
        player.deliverDeferredPlaybackCompleted()
        await flushMainActorQueue()
        CHECK("C13a: late onPlaybackCompleted(A) does NOT clear B, release lock/session, or drop B token",
              sched.isBusy
              && session.activeBalance == 1
              && player.activeStreamID == streamB
              && jobB?.token.isCancelled == false)

        // B emits Chunk 0 after 100ms (expects adaptive 200ms = 6,400 sample pad from A's end) + finishes!
        clock.advance(by: 100)
        try! worker.emitChunk(forSummary: "競合Bよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "競合Bよ。")
        await flushMainActorQueue()
        CHECK("C13a: B enqueues 100% of its samples + adaptive 200ms pad onto rotated streamB with lipSyncStart",
              player.speechSamplesEnqueued == 16000
              && player.padChunksEnqueued == [6400]
              && live2D.lipSyncStarts.contains(streamB!))

        // Play pad + B speech chunk -> deliver onPlaybackCompleted(streamB) -> clean release!
        clock.advance(by: 200)
        player.simulateFinishNextChunk() // pad
        await flushMainActorQueue()
        CHECK("C13a: B Live2D cue fired after pad",
              live2D.cuesApplied.last?.expression == "anger" && live2D.cuesApplied.last?.motion == "surprise")
        player.simulateFinishNextChunk() // B speech
        await flushMainActorQueue()
        player.deliverDeferredPlaybackCompleted()
        await flushMainActorQueue()
        CHECK("C13a: B played 100% of samples and released PerformLock + AudioSession cleanly",
              player.playedSamplesTotal == player.enqueuedSamplesTotal
              && !sched.isBusy
              && session.activeBalance == 0)

        // (b) stopAll() during that race window cancels B's synthToken with zero leak.
        let worker2 = FakeSynthesisWorker()
        let player2 = FakeAudioPlayer()
        player2.deferPlaybackCompleted = true
        let live2D2 = RecordingLive2D()
        let session2 = RecordingAudioSession()
        let sched2 = AmadeusPerformanceScheduler(
            worker: worker2, player: player2, live2D: live2D2, audioSession: session2,
            outputLatencyProvider: { 0 }
        )
        let turnID2 = UUID()
        _ = sched2.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: turnID2, toolCallId: "c13b_a", kind: .progress,
            segments: [AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "停止窓Aよ。")],
            webGeneration: 1
        ))
        try! worker2.emitChunk(forSummary: "停止窓Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker2.finishJob(forSummary: "停止窓Aよ。")
        await flushMainActorQueue()
        player2.simulateFinishNextChunk()
        await flushMainActorQueue()
        _ = sched2.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: turnID2, toolCallId: "c13b_b", kind: .final,
            segments: [AmadeusPerformSegment(emotion: .discontent, motion: .none, summary: "停止窓Bよ。")],
            webGeneration: 1
        ))
        let jobB2 = worker2.job(forSummary: "停止窓Bよ。")!
        player2.deliverDeferredPlaybackCompleted()
        await flushMainActorQueue()
        sched2.stopAll(reason: "race_window_stop")
        CHECK("C13b: stopAll() during race window cancels B's synthToken with zero leak",
              jobB2.token.isCancelled && !sched2.isBusy && session2.activeBalance == 0)

        // (c) Defensive handover: even if handlePlayerPlaybackCompleted fires while B is candidate on same streamID,
        //     scheduler rotates utterance without dropping B or leaking its token!
        let clock3 = TestClock()
        let worker3 = FakeSynthesisWorker()
        let player3 = FakeAudioPlayer()
        let live2D3 = RecordingLive2D()
        let session3 = RecordingAudioSession()
        let sched3 = AmadeusPerformanceScheduler(
            worker: worker3, player: player3, live2D: live2D3, audioSession: session3,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock3.current() }
        )
        _ = sched3.submit(AmadeusPerformRequest(
            sessionId: "s1", turnID: UUID(), toolCallId: "c13c", kind: .progress,
            segments: [
                AmadeusPerformSegment(emotion: .normal, motion: .none, summary: "防御Aよ。"),
                AmadeusPerformSegment(emotion: .question, motion: .random2, summary: "防御Bよ。")
            ],
            webGeneration: 1
        ))
        let stream3A = player3.activeStreamID!
        try! worker3.emitChunk(forSummary: "防御Aよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker3.finishJob(forSummary: "防御Aよ。")
        await flushMainActorQueue()
        player3.simulateFinishNextChunk()
        await flushMainActorQueue()
        // Simulate unexpected player onPlaybackCompleted(stream3A) while B is still synthesizing as candidate!
        player3.onPlaybackCompleted?(stream3A)
        await flushMainActorQueue()
        let stream3B = player3.activeStreamID
        let job3B = worker3.job(forSummary: "防御Bよ。")!
        CHECK("C13c: unexpected onPlaybackCompleted with active candidate rotates utterance & keeps B alive",
              sched3.isBusy && session3.activeBalance == 1 && stream3B != nil && stream3B != stream3A && !job3B.token.isCancelled)
        clock3.advance(by: 400)
        try! worker3.emitChunk(forSummary: "防御Bよ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker3.finishJob(forSummary: "防御Bよ。")
        await flushMainActorQueue()
        player3.simulateFinishNextChunk()
        await flushMainActorQueue()
        CHECK("C13c: B finishes playing 100% on rotated utterance & releases PerformLock cleanly",
              player3.speechSamplesEnqueued == 16000
              && live2D3.cuesApplied.last?.expression == "surprise"
              && !sched3.isBusy
              && session3.activeBalance == 0)
    }

    // =========================================================================
    // [C14] Bug #2: progress fails before Chunk 0 while final [F1, F2] is queued
    // =========================================================================
    print("[C14] Bug #2: progress pre-chunk0 synthesis failure preserves queued final [F1, F2] with 0ms pad before F1")
    do {
        let clock = TestClock()
        let worker = FakeSynthesisWorker()
        let player = FakeAudioPlayer()
        let live2D = RecordingLive2D()
        let session = RecordingAudioSession()
        var notices: [String] = []
        let sched = AmadeusPerformanceScheduler(
            worker: worker,
            player: player,
            live2D: live2D,
            audioSession: session,
            outputLatencyProvider: { 0 },
            nowMsProvider: { clock.current() }
        )

        let turnID = UUID()
        let (oP, bP) = sched.submit(
            AmadeusPerformRequest(
                sessionId: "s1", turnID: turnID, toolCallId: "c14_p", kind: .progress,
                segments: [AmadeusPerformSegment(emotion: .discontent, motion: .random1, summary: "失敗する進捗よ。")],
                webGeneration: 1
            ),
            noticeHandler: { notices.append($0) }
        )
        CHECK("C14: progress acceptedImmediate without barrier", oP == .acceptedImmediate && bP == nil)

        // While progress hasn't emitted Chunk 0 yet, final [F1, F2] arrives and queues!
        let (oF, bF) = sched.submit(
            AmadeusPerformRequest(
                sessionId: "s1", turnID: turnID, toolCallId: "c14_f", kind: .final,
                segments: [
                    AmadeusPerformSegment(emotion: .angry, motion: .surprise, summary: "本番のF1よ。"),
                    AmadeusPerformSegment(emotion: .normal, motion: .random2, summary: "本番のF2よ。")
                ],
                webGeneration: 1
            )
        )
        CHECK("C14: final queued behind pre-chunk0 progress",
              oF == .acceptedQueued(droppedPendingCount: 0) && bF == nil)

        // Progress fails synthesis BEFORE Chunk 0!
        worker.finishJob(
            forSummary: "失敗する進捗よ。",
            result: .failure(NSError(domain: "AmadeusCore", code: -77, userInfo: [NSLocalizedDescriptionKey: "Progress pre-chunk0 boom"]))
        )
        await flushMainActorQueue()

        CHECK("C14: notice fires once, PerformLock & AudioSession stay held, F1 starts immediately without P cue",
              notices.count == 1
              && notices[0].contains("Progress pre-chunk0 boom")
              && sched.isBusy
              && session.activeBalance == 1
              && worker.startedTexts == ["失敗する進捗よ。", "本番のF1よ。"]
              && live2D.cuesApplied.isEmpty)

        // F1 emits Chunk 0 + finishes -> MUST have 0ms artificial silence pad before F1, and start F2!
        try! worker.emitChunk(forSummary: "本番のF1よ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "本番のF1よ。")
        await flushMainActorQueue()
        CHECK("C14: F1 starts with 0ms artificial silence pad, fires F1 Live2D cue, and kicks off F2 synthesis",
              player.padChunksEnqueued.isEmpty
              && player.speechSamplesEnqueued == 16000
              && live2D.lipSyncStarts.count == 1
              && live2D.cuesApplied.count == 1
              && live2D.cuesApplied[0].expression == "anger"
              && live2D.cuesApplied[0].motion == "surprise"
              && worker.startedTexts == ["失敗する進捗よ。", "本番のF1よ。", "本番のF2よ。"])

        // F2 emits Chunk 0 + finishes -> 300ms (9,600 samples @ 32 kHz) pad IS inserted between F1 and F2!
        try! worker.emitChunk(forSummary: "本番のF2よ。", chunkIndex: 0, sampleCount: 16000, sampleRate: 32000)
        worker.finishJob(forSummary: "本番のF2よ。")
        await flushMainActorQueue()
        CHECK("C14: 300ms pad (9,600 samples) inserted between F1 and F2",
              player.padChunksEnqueued == [9600])

        player.simulateFinishNextChunk() // F1
        await flushMainActorQueue()
        clock.advance(by: 300)
        player.simulateFinishNextChunk() // 300ms pad -> F2 promotes!
        await flushMainActorQueue()
        CHECK("C14: F2 cue fires after 300ms pad",
              live2D.cuesApplied.count == 2
              && live2D.cuesApplied[1].expression == "smile1"
              && live2D.cuesApplied[1].motion == "random2")
        player.simulateFinishNextChunk() // F2
        await flushMainActorQueue()
        CHECK("C14: F1 & F2 both played to completion and released PerformLock + AudioSession cleanly",
              player.speechSamplesEnqueued == 32000
              && player.playedSamplesTotal == player.enqueuedSamplesTotal
              && !sched.isBusy
              && session.activeBalance == 0)
    }

    // =========================================================================
    // [C15] New-session conditional default reset on real Live2DController
    // =========================================================================
    print("[C15] New-session conditional default reset (emotion OR motion non-default -> reset BOTH)")
    do {
        let webTarget = RecordingWebTarget()
        let controller = Live2DController()
        controller.attachTarget(webTarget)
        controller.handleMessage([
            "type": "ready",
            "expressions": ["smile1", "surprise", "unhappy", "anger"],
            "motions": [
                ["group": "neutral", "count": 1],
                ["group": "random1", "count": 1],
                ["group": "random2", "count": 1]
            ]
        ])

        // 1. Cold ready state (emotion=default, motion=default) -> 0 commands!
        webTarget.dispatchedCommands.removeAll()
        controller.resetToDefaultIfNeeded()
        CHECK("C15: cold ready default state dispatches 0 commands",
              controller.currentExpression == nil
              && controller.currentMotionGroup == "neutral"
              && controller.isAtDefaultEmotionAndMotion
              && webTarget.dispatchedCommands.isEmpty)

        // 2. Only emotion non-default ("anger" after 2s motion reset returned motion to "neutral") ->
        //    dispatches BOTH resetExpression AND motion("neutral", 0), and second call dispatches 0!
        controller.applyPerformanceCue(expression: "anger", motionGroup: "random1", expectedGeneration: controller.webGeneration)
        controller.resetMotionToNormal(expectedGeneration: controller.webGeneration)
        CHECK("C15: after cue + 2s motion reset, emotion=anger & motion=neutral (non-default)",
              controller.currentExpression == "anger"
              && controller.currentMotionGroup == "neutral"
              && !controller.isAtDefaultEmotionAndMotion)
        webTarget.dispatchedCommands.removeAll()
        controller.resetToDefaultIfNeeded()
        let emotionOnlyCmds = webTarget.dispatchedCommands
        CHECK("C15: emotion-only non-default dispatches BOTH resetExpression and motion(neutral, 0)",
              emotionOnlyCmds.compactMap { $0["type"] as? String } == ["resetExpression", "motion"]
              && (emotionOnlyCmds[1]["group"] as? String) == "neutral"
              && (emotionOnlyCmds[1]["index"] as? Int) == 0
              && controller.isAtDefaultEmotionAndMotion)

        webTarget.dispatchedCommands.removeAll()
        controller.resetToDefaultIfNeeded()
        CHECK("C15: second resetToDefaultIfNeeded() after reset dispatches 0 commands",
              webTarget.dispatchedCommands.isEmpty)

        // 3. Only motion non-default ("random2" while expression was already reset) ->
        //    dispatches BOTH resetExpression AND motion("neutral", 0)!
        controller.playMotion(group: "random2", index: 0)
        CHECK("C15: motion-only non-default tracked cleanly",
              controller.currentExpression == nil
              && controller.currentMotionGroup == "random2"
              && !controller.isAtDefaultEmotionAndMotion)
        webTarget.dispatchedCommands.removeAll()
        controller.resetToDefaultIfNeeded()
        let motionOnlyCmds = webTarget.dispatchedCommands
        CHECK("C15: motion-only non-default dispatches BOTH resetExpression and motion(neutral, 0)",
              motionOnlyCmds.compactMap { $0["type"] as? String } == ["resetExpression", "motion"]
              && (motionOnlyCmds[1]["group"] as? String) == "neutral"
              && (motionOnlyCmds[1]["index"] as? Int) == 0
              && controller.isAtDefaultEmotionAndMotion)
    }

    print("[C16] AmadeusHostTextNormalizer.applyHostPreNormalization (proper nouns + Steins;Gate acronyms)")
    do {
        CHECK("C16: preserves all 19 proper-noun Katakana rules",
              AmadeusHostTextNormalizer.properNounKatakanaRules.count == 19)
        CHECK("C16: Shinjitai full name -> マキセクリス",
              AmadeusHostTextNormalizer.applyHostPreNormalization("私は牧瀬紅莉栖です") == "私はマキセクリスです")
        CHECK("C16: Simplified Chinese full name -> マキセクリス",
              AmadeusHostTextNormalizer.applyHostPreNormalization("牧濑红莉栖の研究") == "マキセクリスの研究")
        CHECK("C16: Traditional/Kyujitai full name -> マキセクリス",
              AmadeusHostTextNormalizer.applyHostPreNormalization("牧瀨紅莉棲と話す") == "マキセクリスと話す")
        CHECK("C16: separated surname/given name -> マキセ・クリス",
              AmadeusHostTextNormalizer.applyHostPreNormalization("牧瀬・紅莉栖") == "マキセ・クリス")
        CHECK("C16: standalone given name & surname variants",
              AmadeusHostTextNormalizer.applyHostPreNormalization("红莉栖と牧濑") == "クリスとマキセ")
        CHECK("C16: Steins;Gate / Amadeus / IBN5100 / D-Mail / Dメール / SERN / Okabe / Kurisu",
              AmadeusHostTextNormalizer.applyHostPreNormalization("AmadeusとSteins;GateのIBN5100とD-MailとDメールとSERNとOkabeとKurisu")
                == "アマデウスとシュタインズゲートのアイビーエヌ5100とディーメールとディーメールとセルンとオカベとクリス")
        CHECK("C16: Japanese-adjacent & digit-adjacent domain terms (Defect 3)",
              AmadeusHostTextNormalizer.applyHostPreNormalization("Amadeus2とLab004とSERN300とIBN5100はAmadeusシステムとSteins;GateのD-Mailを送るLabメン")
                == "アマデウス2とラボ004とセルン300とアイビーエヌ5100はアマデウスシステムとシュタインズゲートのディーメールを送るラボメン")
        CHECK("C16: ASCII letter-class word-boundary guards prevent partial-word corruption",
              AmadeusHostTextNormalizer.applyHostPreNormalization("Laboratory AmadeusX CDメール Gateway Timeline")
                == "Laboratory AmadeusX CDメール Gateway Timeline")
    }

    print("[C17] RevocableChunkQueue blocked push wakes cleanly on AmadeusCancelToken.cancel() without revoke()")
    do {
        CHECK("C17: RevocableChunkQueue defaults to 32kHz x 10s",
              RevocableChunkQueue.defaultSampleRate == 32_000
              && RevocableChunkQueue.defaultMaxBufferedSeconds == 10)

        let queue = RevocableChunkQueue(sampleRate: 32_000, maxBufferedSeconds: 1)
        let token = AmadeusCancelToken()
        let fullChunk = AmadeusSynthesizedChunk(
            chunkIndex: 0,
            samples: [Float](repeating: 0.0, count: 32_000),
            sampleRate: 32_000,
            sampleCount: 32_000,
            envelopeHz: 30.0,
            mouth: [Float](repeating: 0.0, count: 30)
        )
        let blockedChunk = AmadeusSynthesizedChunk(
            chunkIndex: 1,
            samples: [Float](repeating: 0.0, count: 32_000),
            sampleRate: 32_000,
            sampleCount: 32_000,
            envelopeHz: 30.0,
            mouth: [Float](repeating: 0.0, count: 30)
        )
        try! queue.push(fullChunk, token: token)

        final class PushOutcomeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _cancelled = false
            private var _returned = false
            func mark(cancelled: Bool) {
                lock.lock(); _cancelled = cancelled; _returned = true; lock.unlock()
            }
            var snapshot: (returned: Bool, cancelled: Bool) {
                lock.lock(); defer { lock.unlock() }; return (_returned, _cancelled)
            }
        }
        let startedBox = PushOutcomeBox()
        let outcome = PushOutcomeBox()
        let pushTask = Task.detached(priority: .userInitiated) {
            startedBox.mark(cancelled: false)
            do {
                try queue.push(blockedChunk, token: token)
                outcome.mark(cancelled: false)
            } catch is CancellationError {
                outcome.mark(cancelled: true)
            } catch {
                outcome.mark(cancelled: false)
            }
        }

        for _ in 0..<50 where !startedBox.snapshot.returned {
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(40))
        CHECK("C17: second push is genuinely blocked before cancel()", startedBox.snapshot.returned && !outcome.snapshot.returned)

        // Cancel ONLY the token — intentionally do NOT call queue.revoke()!
        token.cancel()
        var woke = false
        for _ in 0..<100 {
            if outcome.snapshot.returned {
                woke = true
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await pushTask.value
        let finalOutcome = outcome.snapshot
        CHECK("C17: token.cancel() alone wakes blocked push and throws CancellationError (isRevoked=false)",
              woke && finalOutcome.returned && finalOutcome.cancelled && !queue.isRevoked)
    }

    print("[C18] Defect 1: PendingBundleLoadWorkerAdapter awaits preload, forwards cleanly, and cancels immediately")
    do {
        final class AtomicBoolBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
            var current: Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        final class ResultBox: @unchecked Sendable {
            private let lock = NSLock()
            private var result: Result<AmadeusSynthesisMetrics, Error>?
            func set(_ r: Result<AmadeusSynthesisMetrics, Error>) { lock.lock(); result = r; lock.unlock() }
            var current: Result<AmadeusSynthesisMetrics, Error>? { lock.lock(); defer { lock.unlock() }; return result }
        }
        final class FakeResolvedWorker: AmadeusSynthesisWorkerInterface, @unchecked Sendable {
            let started = AtomicBoolBox()
            func startSynthesis(
                utteranceID: UUID,
                rawText: String,
                emotion: AmadeusEmotion,
                token: AmadeusCancelToken,
                onSynthesisStarted: (@Sendable () -> Void)?,
                onChunkReady: @escaping @Sendable (AmadeusSynthesizedChunk) throws -> Void,
                completion: @escaping @Sendable (Result<AmadeusSynthesisMetrics, Error>) -> Void
            ) {
                started.set(true)
                onSynthesisStarted?()
                completion(.success(.empty))
            }
        }

        // C18a: Early request waits on PendingBundleLoadLatch, does not fail or fire onSynthesisStarted
        // prematurely, then forwards to resolved adapter after box.replace + latch.resolve.
        let latchA = PendingBundleLoadLatch()
        let boxA = DynamicWorkerBox(initial: MissingBundleWorkerAdapter(errorDescription: "placeholder"))
        boxA.replace(PendingBundleLoadWorkerAdapter(latch: latchA) { boxA.currentInner() })

        let startedFlagA = AtomicBoolBox()
        let resultBoxA = ResultBox()
        let tokenA = AmadeusCancelToken()
        boxA.startSynthesis(
            utteranceID: UUID(),
            rawText: "テストです",
            emotion: .normal,
            token: tokenA,
            onSynthesisStarted: { startedFlagA.set(true) },
            onChunkReady: { _ in },
            completion: { resultBoxA.set($0) }
        )

        try? await Task.sleep(for: .milliseconds(35))
        CHECK("C18a: pending request waits without failing or starting synthesis prematurely",
              !startedFlagA.current && resultBoxA.current == nil)

        let resolvedWorker = FakeResolvedWorker()
        boxA.replace(resolvedWorker)
        latchA.resolve()

        for _ in 0..<200 where resultBoxA.current == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let succeededA: Bool = {
            if case .success = resultBoxA.current { return true }
            return false
        }()
        CHECK("C18a: once preload settles, pending request forwards cleanly to resolved worker",
              resolvedWorker.started.current && startedFlagA.current && succeededA)

        // C18b: Cancelling token while preload is still pending wakes immediately with CancellationError!
        let latchB = PendingBundleLoadLatch()
        let boxB = DynamicWorkerBox(initial: MissingBundleWorkerAdapter(errorDescription: "placeholder"))
        boxB.replace(PendingBundleLoadWorkerAdapter(latch: latchB) { boxB.currentInner() })

        let resultBoxB = ResultBox()
        let tokenB = AmadeusCancelToken()
        boxB.startSynthesis(
            utteranceID: UUID(),
            rawText: "キャンセルテスト",
            emotion: .normal,
            token: tokenB,
            onSynthesisStarted: nil,
            onChunkReady: { _ in },
            completion: { resultBoxB.set($0) }
        )
        try? await Task.sleep(for: .milliseconds(25))
        CHECK("C18b: pending request still waiting before cancel()", resultBoxB.current == nil)

        tokenB.cancel()
        for _ in 0..<200 where resultBoxB.current == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let cancelledB: Bool = {
            if case .failure(let err) = resultBoxB.current, err is CancellationError { return true }
            return false
        }()
        CHECK("C18b: token.cancel() wakes pending request immediately with CancellationError while latch unresolved",
              cancelledB)

        // C18c: Self-recursion guard fails cleanly if box still points to same pending adapter upon resolve.
        let latchC = PendingBundleLoadLatch()
        let boxC = DynamicWorkerBox(initial: MissingBundleWorkerAdapter(errorDescription: "placeholder"))
        boxC.replace(PendingBundleLoadWorkerAdapter(latch: latchC) { boxC.currentInner() })
        let resultBoxC = ResultBox()
        boxC.startSynthesis(
            utteranceID: UUID(),
            rawText: "再帰ガード",
            emotion: .normal,
            token: AmadeusCancelToken(),
            onSynthesisStarted: nil,
            onChunkReady: { _ in },
            completion: { resultBoxC.set($0) }
        )
        latchC.resolve()
        for _ in 0..<200 where resultBoxC.current == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let guardedC: Bool = {
            if case .failure(let err) = resultBoxC.current, !(err is CancellationError) { return true }
            return false
        }()
        CHECK("C18c: self-recursion guard returns error cleanly instead of recursing", guardedC)
    }

    print("[C19] Defect 2: CoreAudioPlayerAdapter.configureSampleRate before Chunk 0 preserves startPaused & token")
    do {
        final class CreatedRatesBox: @unchecked Sendable {
            private let lock = NSLock()
            private var rates: [Double] = []
            func append(_ r: Double) { lock.lock(); rates.append(r); lock.unlock() }
            var snapshot: [Double] { lock.lock(); defer { lock.unlock() }; return rates }
        }
        final class BufferedIDBox: @unchecked Sendable {
            private let lock = NSLock()
            private var id: UUID?
            func set(_ v: UUID) { lock.lock(); id = v; lock.unlock() }
            var current: UUID? { lock.lock(); defer { lock.unlock() }; return id }
        }

        let createdRates = CreatedRatesBox()
        let bufferedID = BufferedIDBox()
        let adapter = CoreAudioPlayerAdapter { sr, maxPending in
            createdRates.append(sr)
            return try AmadeusAudioStreamPlayer(
                sampleRate: sr,
                mode: .manualRender,
                maxPendingChunks: maxPending,
                allowManualFallback: true,
                manageAudioSession: false
            )
        }
        adapter.onFirstChunkBuffered = { uid in
            bufferedID.set(uid)
        }

        let uid = UUID()
        let playerToken = AmadeusCancelToken()
        // 1. Utterance starts at default 32 kHz with startPaused: true (curtain armed).
        adapter.startUtterance(uid, cancellationToken: playerToken, startPaused: true)
        CHECK("C19a: initial player created at 32kHz", createdRates.snapshot == [32_000.0])

        // 2. Bundle preload finishes with 24 kHz BEFORE Chunk 0 arrives.
        adapter.configureSampleRate(24_000.0)
        CHECK("C19a: pre-chunk-0 configureSampleRate(24kHz) does NOT cancel playerCancelToken",
              !playerToken.isCancelled && adapter.sampleRate == 24_000.0)

        // 3. Chunk 0 arrives -> recreates player at 24 kHz, preserves startPaused == true, fires onFirstChunkBuffered!
        var enqueueSucceeded = false
        do {
            try adapter.enqueueChunk(
                utteranceID: uid,
                chunkIndex: 0,
                samples: [Float](repeating: 0.1, count: 1024),
                cancellationToken: playerToken,
                onPlayedBack: nil
            )
            enqueueSucceeded = true
        } catch {
            enqueueSucceeded = false
        }
        for _ in 0..<40 where bufferedID.current == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let pausedAnchor = adapter.currentClockAnchor()
        CHECK("C19a: Chunk 0 succeeds at 24kHz, preserves startPaused (isPlaying==false), and fires onFirstChunkBuffered",
              enqueueSucceeded
              && createdRates.snapshot == [32_000.0, 24_000.0]
              && bufferedID.current == uid
              && pausedAnchor?.isPlaying == false
              && !playerToken.isCancelled)

        // 4. Barrier opens -> resume() begins playback cleanly.
        adapter.resume()
        let resumedAnchor = adapter.currentClockAnchor()
        CHECK("C19a: resume() starts playback cleanly after pre-chunk-0 sample-rate switch",
              resumedAnchor?.isPlaying == true)

        // 5. C19b: configureSampleRate(48kHz) mid-playback defers until stop() without interrupting audio or cancelling token!
        adapter.configureSampleRate(48_000.0)
        CHECK("C19b: mid-playback configureSampleRate(48kHz) defers without interrupting or cancelling token",
              adapter.sampleRate == 24_000.0 && adapter.isBusy && !playerToken.isCancelled)

        adapter.stop()
        CHECK("C19b: deferred 48kHz sample rate applies on stop()", adapter.sampleRate == 48_000.0)
    }

    print("[C20] Per-stage telemetry tracker, warmup bucket selector, and warmup cancellation controller")
    do {
        // C20a: UtteranceTelemetryTracker ignores background warmup loads when inactive,
        // records per-stage timings/buckets accurately when active, and resets cleanly on finish.
        let tracker = UtteranceTelemetryTracker()
        tracker.recordLoad(functionName: "main", elapsedMs: 4000.0)
        tracker.recordInvoke(functionName: "step", elapsedMs: 5.0)

        tracker.beginUtteranceTelemetry()
        tracker.recordLoad(functionName: "prior_192", elapsedMs: 120.5)
        tracker.recordInvoke(functionName: "prefill_384", elapsedMs: 18.0)
        tracker.recordInvoke(functionName: "step", elapsedMs: 4.0)
        tracker.recordInvoke(functionName: "step", elapsedMs: 6.0)
        tracker.recordInvoke(functionName: "prior_192", elapsedMs: 12.0)
        tracker.recordInvoke(functionName: "flow_192", elapsedMs: 5.5)
        tracker.recordInvoke(functionName: "main", elapsedMs: 240.0)
        tracker.recordInvoke(functionName: "main", elapsedMs: 250.0)
        let snap = tracker.finishUtteranceTelemetry()
        CHECK("C20a: telemetry captures active utterance loads/stages without background warmup pollution",
              abs(snap.loadMs - 120.5) < 0.01
              && snap.loadedFunctions == ["prior_192"]
              && abs(snap.prefillMs - 18.0) < 0.01
              && snap.prefillBuckets == [384]
              && abs(snap.stepMs - 10.0) < 0.01
              && snap.stepCount == 2
              && abs(snap.priorMs - 12.0) < 0.01
              && abs(snap.flowMs - 5.5) < 0.01
              && snap.sovitsBuckets == [192]
              && abs(snap.vocoderWin0Ms - 240.0) < 0.01
              && abs(snap.vocoderRestMs - 250.0) < 0.01
              && snap.vocoderCalls == 2)

        tracker.recordLoad(functionName: "flow_256", elapsedMs: 99.0)
        let afterFinish = tracker.finishUtteranceTelemetry()
        CHECK("C20a: post-finish loads are ignored cleanly", afterFinish == .empty)

        // C20b: Warmup bucket selector prefers 384 (fallback >=384 -> first) and intersects [128, 192].
        CHECK("C20b: prefers prefill 384 when present, else smallest >=384, else first",
              AmadeusWarmupPlanSelector.selectPrefillBucket(from: [256, 384, 512, 640]) == 384
              && AmadeusWarmupPlanSelector.selectPrefillBucket(from: [256, 512, 640]) == 512
              && AmadeusWarmupPlanSelector.selectPrefillBucket(from: [128, 256]) == 128
              && AmadeusWarmupPlanSelector.selectPrefillBucket(from: []) == nil)
        CHECK("C20b: acoustic W2 buckets intersect [128, 192] and enforce 500 MiB floor",
              AmadeusWarmupPlanSelector.selectAcousticBuckets(from: [96, 128, 192, 256, 384, 512]) == [128, 192]
              && AmadeusWarmupPlanSelector.selectAcousticBuckets(from: [96, 192, 512]) == [192]
              && AmadeusWarmupPlanSelector.minimumAvailableMemoryBytesForW2 == 500 * 1024 * 1024)

        // C20c: WarmupCancellationController cancels prior tokens on replacement and cancels active on cancelCurrent().
        let controller = WarmupCancellationController()
        let tok1 = controller.beginNewToken()
        CHECK("C20c: fresh warmup token starts uncancelled", !tok1.isCancelled)
        let tok2 = controller.beginNewToken()
        CHECK("C20c: beginNewToken() cancels previous warmup token", tok1.isCancelled && !tok2.isCancelled)
        controller.cancelCurrent()
        CHECK("C20c: cancelCurrent() cancels active warmup token", tok2.isCancelled)
    }

    // [C21] Three-module decoupling gates: Stage backdrop independent of Voice TTS,
    // and amadeus_perform strictly gated on voice pack availability.
    do {
        print("[C21] AmadeusStageBackdropGate & AmadeusVoiceAvailabilityGate (3-module decoupling)")
        // Stage backdrop depends ONLY on live2DBackgroundEnabled + isSceneActive + isChatVisible (never Voice TTS).
        CHECK("C21a: stage backdrop active when live2DBackgroundEnabled+scene+chat are true",
              AmadeusStageBackdropGate.shouldBeActive(
                  live2DBackgroundEnabled: true,
                  isSceneActive: true,
                  isChatVisible: true
              ))
        CHECK("C21a: stage backdrop inactive when live2DBackgroundEnabled is false",
              !AmadeusStageBackdropGate.shouldBeActive(
                  live2DBackgroundEnabled: false,
                  isSceneActive: true,
                  isChatVisible: true
              ))
        CHECK("C21a: stage backdrop inactive when scene is backgrounded or chat hidden",
              !AmadeusStageBackdropGate.shouldBeActive(
                  live2DBackgroundEnabled: true,
                  isSceneActive: false,
                  isChatVisible: true
              )
              && !AmadeusStageBackdropGate.shouldBeActive(
                  live2DBackgroundEnabled: true,
                  isSceneActive: true,
                  isChatVisible: false
              ))

        // Voice availability gate: strictly false when Voice OFF, no pack installed, or load failed.
        CHECK("C21b: voice OFF -> always false even if worker or pack present",
              !AmadeusVoiceAvailabilityGate.isAvailable(
                  enabled: false, hasLoadedWorker: true, isLoadPending: false, hasInstalledPackOnDisk: true
              )
              && !AmadeusVoiceAvailabilityGate.isAvailable(
                  enabled: false, hasLoadedWorker: false, isLoadPending: true, hasInstalledPackOnDisk: true
              ))
        CHECK("C21b: voice ON + NO installed pack -> strictly false (fresh install / missing pack)",
              !AmadeusVoiceAvailabilityGate.isAvailable(
                  enabled: true, hasLoadedWorker: false, isLoadPending: false, hasInstalledPackOnDisk: false
              )
              && !AmadeusVoiceAvailabilityGate.isAvailable(
                  enabled: true, hasLoadedWorker: false, isLoadPending: true, hasInstalledPackOnDisk: false
              ))
        CHECK("C21b: voice ON + installed pack + load FAILED (no worker, not in flight) -> false",
              !AmadeusVoiceAvailabilityGate.isAvailable(
                  enabled: true, hasLoadedWorker: false, isLoadPending: false, hasInstalledPackOnDisk: true
              ))
        CHECK("C21b: voice ON + installed pack + load IN FLIGHT -> true (awaitable via PendingBundleLoadWorkerAdapter)",
              AmadeusVoiceAvailabilityGate.isAvailable(
                  enabled: true, hasLoadedWorker: false, isLoadPending: true, hasInstalledPackOnDisk: true
              ))
        CHECK("C21b: voice ON + loaded worker -> true",
              AmadeusVoiceAvailabilityGate.isAvailable(
                  enabled: true, hasLoadedWorker: true, isLoadPending: false, hasInstalledPackOnDisk: true
              ))
    }

    print("All runtime checks finished with \(TestStats.fails) failure(s).")
    exit(TestStats.fails == 0 ? 0 : 1)
}

Task { @MainActor in
    await runAllTests()
}
dispatchMain()
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("amadeus-lifecycle-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let swiftFile = tmp.appendingPathComponent("main.swift")
let binFile = tmp.appendingPathComponent("runner")
try harness.write(to: swiftFile, atomically: true, encoding: .utf8)

print("[0] Compile real TurnCurtainBarrier + AmadeusPerformanceScheduler + AmadeusPerformToolParsing")
let (compileCode, compileOut) = run("/usr/bin/swiftc", ["-swift-version", "6", "-O", swiftFile.path, "-o", binFile.path])
check("standalone Swift 6 compilation succeeds (exit=\(compileCode))", compileCode == 0)
if compileCode != 0 {
    print(compileOut)
    exit(1)
}

let (execCode, execOut) = run(binFile.path, [])
print(execOut)
check("all Amadeus lifecycle & scheduler tests pass", execCode == 0)

print("[D] Static engineering guards on Agent/Amadeus/*.swift")
check("AmadeusSpeechService delegates audio session (manageAudioSession: false)", serviceSrc.contains("manageAudioSession: false"))
check("AmadeusSpeechService observes VoiceModePreference.shared.$isCapturing", serviceSrc.contains("VoiceModePreference.shared.$isCapturing"))
check("AmadeusSpeechService observes didReceiveMemoryWarningNotification & didEnterBackgroundNotification with GSVKit eviction",
      serviceSrc.contains("didReceiveMemoryWarningNotification")
      && serviceSrc.contains("didEnterBackgroundNotification")
      && serviceSrc.contains("handleMemoryWarning()")
      && serviceSrc.contains("handleDidEnterBackground()")
      && serviceSrc.contains("evictIdleCaches(level: .softBuckets(releaseKVState: true))")
      && serviceSrc.contains("evictIdleCaches(level: .fullUnload)"))
check("AmadeusSpeechService migrates cleanly to GSVKit v0.1.0 (zero AmadeusCore / s11ConfirmedRouteOverrides / warmupBuckets)",
      !serviceSrc.contains("import AmadeusCore")
      && !controllerSrc.contains("import AmadeusCore")
      && !serviceSrc.contains("s11ConfirmedRouteOverrides")
      && !serviceSrc.contains("warmupBuckets")
      && serviceSrc.contains("import GSVRuntime")
      && serviceSrc.contains("import GSVBackendCoreML")
      && serviceSrc.contains("import GSVFamilyVITS")
      && serviceSrc.contains("import GSVFrontendJA"))
check("AmadeusSpeechService enforces P_bundle safeMaxTargetPhones gate, PendingBundleLoadWorkerAdapter, onSynthesisStarted, hitMaxStepsWithoutEOS logging, shutdownAndDrain, and teardownEngine",
      serviceSrc.contains("safeMaxTargetPhones")
      && serviceSrc.contains("minimumSafeTargetPhones")
      && serviceSrc.contains("PendingBundleLoadWorkerAdapter")
      && serviceSrc.contains("shutdownEngine(cancelActiveToken: false)")
      && serviceSrc.contains("onSynthesisStarted:")
      && serviceSrc.contains("hitMaxStepsWithoutEOS")
      && serviceSrc.contains("shutdownAndDrain()")
      && serviceSrc.contains("teardownEngine()")
      && serviceSrc.contains("max(16, AmadeusPerformanceScheduler.defaultPlayerQueueAheadLimit + 4)"))
check("AmadeusAudioStreamPlayer preserves !producerFinished, adds shutdownEngine(cancelActiveToken:), enforces maxPendingChunks floor, and uses AmadeusCancelToken directly",
      playerSrc.contains("!producerFinished")
      && playerSrc.contains("func shutdownEngine(cancelActiveToken: Bool = true)")
      && playerSrc.contains("engine.reset()")
      && playerSrc.contains("minimumSafeMaxPendingChunks")
      && playerSrc.contains("AmadeusCancelToken")
      && !playerSrc.contains("AmadeusCancellationToken"))
check("Live2DWebView passes touches through (isUserInteractionEnabled = false)", webViewSrc.contains("webView.isUserInteractionEnabled = false"))
check("Live2DController exposes resetExpression() and metrics ratios",
      controllerSrc.contains("func resetExpression()") && controllerSrc.contains("chinYRatio") && controllerSrc.contains("collarboneYRatio"))
check("AIChatViewModel+AmadeusPerform supports legacy fallback + Same-Hop helper + dedup",
      performSrc.contains("shouldFinishSameHopAmadeusFallback") && performSrc.contains("AmadeusTurnState"))
check("AmadeusPerformanceScheduler pushes lipSyncAnchor at ~5 Hz (200ms)",
      schedulerSrc.contains(".milliseconds(200)"))
check("AIChatViewModel+AmadeusPerform enforces Katakana character names in prompt/schema",
      performSrc.contains("マキセクリス") && performSrc.contains("クリス"))
check("AmadeusSpeechService keeps multiSegmentQueueEnabled=true & disableBarrierTimeout=false",
      serviceSrc.contains("let multiSegmentQueueEnabled: Bool = true")
      && serviceSrc.contains("let disableBarrierTimeout: Bool = false")
      && !serviceSrc.contains("amadeus.barrier.disableTimeout"))
check("TurnCurtainBarrier defaults synthesisTimeout to 30.0s, Scheduler defaults 2.0s post-perform motion-only reset, and Live2DController supports conditional new-session default reset",
      barrierSrc.contains("static let defaultSynthesisTimeout: TimeInterval = 30.0")
      && schedulerSrc.contains("var disableBarrierTimeout: Bool = false")
      && schedulerSrc.contains("defaultPostPerformIdleResetDelayMs: Double = 2_000.0")
      && schedulerSrc.contains("resetMotionToNormal(")
      && controllerSrc.contains("func resetMotionToNormal(")
      && controllerSrc.contains("func resetToDefaultIfNeeded()")
      && !controllerSrc.contains("func resetToNeutral("))
let amadeusSettingsSrc = source("Views/Settings/AmadeusSettingsSection.swift")
let ragSettingsSrc = source("Views/Settings/RAGSettingsSection.swift")
let aiChatViewSrc = source("Views/Chat/AIChatView/AIChatView.swift")
let ragViewModelSrc = source("Agent/RAG/AIChatViewModel+RAG.swift")
let settingsSheetSrc = source("Views/Settings/SettingsSheet.swift")
let aboutViewSrc = source("Views/Settings/AboutView.swift")
let launchStoryboardSrc = source("Launch Screen.storyboard")
check("AmadeusSettingsSection decouples stage backdrop toggle from voice TTS and removes diagnostics drawer",
      !amadeusSettingsSrc.contains("多段连续表演队列")
      && !amadeusSettingsSrc.contains("关闭首包开闸超时")
      && !amadeusSettingsSrc.contains("近期诊断日志")
      && amadeusSettingsSrc.contains("启用 Amadeus 日语语音")
      && amadeusSettingsSrc.contains("聊天舞台背景（数字墙 / Live2D）")
      && amadeusSettingsSrc.contains("释放语音模型缓存"))
if let stageToggleIdx = amadeusSettingsSrc.range(of: "聊天舞台背景（数字墙 / Live2D）")?.lowerBound,
   let voiceBlockIdx = amadeusSettingsSrc.range(of: "if amadeus.enabled || amadeus.isBusy")?.lowerBound {
    check("AmadeusSettingsSection places stage backdrop toggle unconditionally outside voice enabled gate",
          stageToggleIdx < voiceBlockIdx)
} else {
    check("AmadeusSettingsSection exposes stage backdrop toggle & voice enabled block", false)
}
check("AIChatView decouples isLive2DBackgroundActive from AmadeusSpeechService.shared.enabled",
      aiChatViewSrc.contains("initialValue: AmadeusSpeechService.shared.live2DBackgroundEnabled")
      && aiChatViewSrc.contains("AmadeusSpeechService.shared.$live2DBackgroundEnabled")
      && !aiChatViewSrc.contains("AmadeusSpeechService.shared.$enabled")
      && !aiChatViewSrc.contains("AmadeusSpeechService.shared.enabled"))
check("AIChatViewModel+AmadeusPerform gates tool injection strictly on isVoicePerformanceAvailable",
      performSrc.contains("AmadeusSpeechService.shared.isVoicePerformanceAvailable")
      && !performSrc.contains("AmadeusSpeechService.shared.enabled"))
check("AIChatViewModel+RAG gates search_vn_knowledge strictly on isRAGRetrievalAvailable",
      ragViewModelSrc.contains("CharacterRAGService.shared.isRAGRetrievalAvailable")
      && !ragViewModelSrc.contains("CharacterRAGService.shared.enabled"))
check("RAGSettingsSection styles missing pack as neutral status and hides retry when pack absent",
      ragSettingsSrc.contains("rag.hasInstalledPack"))
check("Launch Screen.storyboard displays Amadeus / Powered by OpenMinis",
      launchStoryboardSrc.contains("text=\"Amadeus\"")
      && launchStoryboardSrc.contains("text=\"Powered by OpenMinis\"")
      && !launchStoryboardSrc.contains("text=\"Open Minis\""))
check("SettingsSheet points to Acknowledgements and merges Privacy Policy & Feedback into AboutView",
      settingsSheetSrc.contains("Text(\"Acknowledgements\")")
      && !settingsSheetSrc.contains("About Minis")
      && !settingsSheetSrc.contains("Privacy Policy")
      && !settingsSheetSrc.contains("showFeedbackDialog")
      && aboutViewSrc.contains("OpenMinis")
      && aboutViewSrc.contains("Privacy Policy")
      && aboutViewSrc.contains("Feedback")
      && aboutViewSrc.contains("Tina-KameHame/gsv-apple")
      && aboutViewSrc.contains("Tina-KameHame/Amadeus-iOS/issues/new")
      && !aboutViewSrc.contains("mailto:")
      && !aboutViewSrc.contains("t.me/")
      && aboutViewSrc.contains("MAGES."))
check("AmadeusSpeechService uses allowManualFallback: false with recoverable player reset",
      serviceSrc.contains("allowManualFallback: false") && !serviceSrc.contains("FallbackNoOpPlayerAdapter") && serviceSrc.contains("resetForMediaServicesReset()"))
check("AIChatViewModel+AmadeusPerform fences prepare/exit via ownedTurnID",
      performSrc.contains("func prepareAmadeusForCurrentTurn() -> UUID?") && performSrc.contains("func endAmadeusTurnOnLoopExit(ownedTurnID: UUID? = nil)"))
check("300ms minimum inter-segment gap wired in Scheduler and SpeechService",
      schedulerSrc.contains("defaultMinInterSegmentGapMs: Double = 300.0") && serviceSrc.contains("defaultMinInterSegmentGapMs"))
check("Live2DController implements isOverlayPaused, setOverlayPaused(_:), and ready reload pauseRender",
      controllerSrc.contains("var isOverlayPaused = false")
      && controllerSrc.contains("func setOverlayPaused(_ paused: Bool)")
      && controllerSrc.contains("\"pauseRender\"")
      && controllerSrc.contains("\"resumeRender\""))
if let overlayFn = between(serviceSrc, "func setFullscreenOverlayPaused(_ paused: Bool)", "\n    func "),
   let visibilityFn = between(serviceSrc, "func handleChatViewVisibilityChanged(sessionId: String?, draftId: String? = nil, isVisible: Bool)", "\n    func ") {
    check("AmadeusSpeechService.setFullscreenOverlayPaused does not cancel audio & reconciles overlay state",
          serviceSrc.contains("var isPausedByFullscreenOverlay: Bool = false")
          && !overlayFn.contains("stopAll")
          && visibilityFn.contains("isPausedByFullscreenOverlay = false")
          && serviceSrc.contains("live2DController.setOverlayPaused(shouldBeActive && isPausedByFullscreenOverlay)"))
    check("AmadeusSpeechService.handleChatViewVisibilityChanged guards outgoing disappear and resets character after reconcileLive2DActiveState()",
          visibilityFn.contains("visibleSessionId == sid")
          && visibilityFn.contains("reconcileLive2DActiveState()")
          && visibilityFn.contains("live2DController.resetToDefaultIfNeeded()"))
} else {
    check("AmadeusSpeechService exposes setFullscreenOverlayPaused & handleChatViewVisibilityChanged", false)
}
check("Live2DWebView uses warm host reparenting with .never contentInsetAdjustmentBehavior & bounces = false",
      webViewSrc.contains("final class Live2DStageHostView")
      && webViewSrc.contains("webView.scrollView.contentInsetAdjustmentBehavior = .never")
      && webViewSrc.contains("webView.scrollView.bounces = false")
      && webViewSrc.contains("controller.attachHost(")
      && webViewSrc.contains("coordinator.controller.detachHost("))
check("AmadeusSpeechService tears down warm WKWebView on disable or background memory warning",
      serviceSrc.contains("live2DController.destroySharedWebView()"))
check("AmadeusSpeechService wraps CoreMLBackend in InstrumentedCoreMLBackend and overrides MemoryPolicySpec (prewarm=false, maxResidentBuckets>=3)",
      serviceSrc.contains("final class InstrumentedCoreMLBackend: InferenceBackend")
      && serviceSrc.contains("final class InstrumentedCoreMLFunction: CompiledFunction")
      && serviceSrc.contains("makeHostMemoryPolicy(from:")
      && serviceSrc.contains("max_resident_buckets: max(3, base.maxResidentBuckets)")
      && serviceSrc.contains("enabled: false")
      && serviceSrc.contains("MemoryBudgetManager<InstrumentedCoreMLBackend>(policy: hostMemoryPolicy)"))
check("AmadeusSpeechService schedules cancellable W1/W2 warmup on startup & foreground_return and cancels before synthesis/disable/background/memory-warning/manual-evict",
      serviceSrc.contains("func scheduleWarmup(")
      && serviceSrc.contains("reason: \"startup\"")
      && serviceSrc.contains("reason: \"foreground_return\"")
      && serviceSrc.contains("residency: .pinnedBase")
      && serviceSrc.contains("mm.beginUtterance()")
      && serviceSrc.contains("mm.policy.kvState.retainBetweenUtterances")
      && serviceSrc.contains("withPinnedKVState(")
      && serviceSrc.contains("minimumAvailableMemoryBytesForW2")
      && serviceSrc.contains("warmupController.cancelCurrent()")
      && serviceSrc.contains("guard let self, !self.isSceneActive else { return }"))
let schemeSrc = source("Amadeus.xcodeproj/xcshareddata/xcschemes/Amadeus.xcscheme")
check("Amadeus.xcscheme LaunchAction disables GPU validation & MallocStackLogging overhead",
      !schemeSrc.contains("enableGPUValidationMode = \"1\"")
      && !schemeSrc.contains("key = \"MallocStackLogging\"")
      && !schemeSrc.contains("key = \"PrefersMallocStackLoggingLite\""))

exit(failures == 0 ? 0 : 1)
