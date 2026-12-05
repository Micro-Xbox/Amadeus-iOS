#!/usr/bin/env swift
// Standalone Swift 6 test suite for Step 3 (Stage C1):
//   - AmadeusPackStore & PackLease (A -> B -> C hot-swap, GC pinning, backup exclusion, orphan sweep,
//     symlink escape/loop, single-nested wrapper unwrapping [C1-1])
//   - Live2DMotionSanitizer & Live2D staging validation
//   - LocalWebResourceResolver (dual-root, virtual local/model-entry.json, versioned `_v/<ver>/` namespace,
//     `#`/`?`/non-ASCII percent-encoding, stale version rejection [C1-4], symlink containment, defensive motion patch)
//   - Live2DController (bare ready, characterError, reloadForPackChange, WebContent termination backoff & circuit breaker,
//     chat-exit-during-300ms-backoff destroy [C1-2])
//   - CharacterRAGLifecycleCoordinator (.standby eviction, transparent reload, inFlightSearches guard,
//     lease-after-unload, mid-search releaseTurn when disabled [C1-5])
//   - MobileRAGResources.verifyCompiledModel fail-closed & exact file-set verification [C1-5]
//   - Static contract checks (C1-1..C1-5 + D1/D3/G3/G6 + bare WebResources hygiene)
//
// Usage:
//   swift src/ios/MinisTests/Standalone/AmadeusPackStoreAndLifecycleTests.swift

import Foundation

let scriptURL = URL(fileURLWithPath: #filePath)
let repoRoot = scriptURL
    .deletingLastPathComponent() // Standalone
    .deletingLastPathComponent() // MinisTests
    .deletingLastPathComponent() // ios
    .deletingLastPathComponent() // src
    .deletingLastPathComponent() // repo root
let iosRoot = repoRoot.appendingPathComponent("src/ios")

func readText(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

func source(_ rel: String) -> String {
    readText(iosRoot.appendingPathComponent(rel))
}

func between(_ text: String, _ startMarker: String, _ endMarker: String) -> String? {
    guard let s = text.range(of: startMarker),
          let e = text.range(of: endMarker, range: s.upperBound..<text.endIndex) else {
        return nil
    }
    return String(text[s.upperBound..<e.lowerBound])
}

let packStoreSrc = source("Agent/Amadeus/AmadeusPackStore.swift")
let localWebSrc = source("Agent/Amadeus/LocalWebResources.swift")
let controllerSrc = source("Agent/Amadeus/Live2DController.swift")
let ragServiceSrc = source("Agent/RAG/CharacterRAGService.swift")
let speechServiceSrc = source("Agent/Amadeus/AmadeusSpeechService.swift")
let webViewSrc = source("Agent/Amadeus/Live2DWebView.swift")
let amadeusSettingsSrc = source("Views/Settings/AmadeusSettingsSection.swift")
let ragSettingsSrc = source("Views/Settings/RAGSettingsSection.swift")
let infoPlistSrc = source("Info.plist")
let pbxprojSrc = source("Amadeus.xcodeproj/project.pbxproj")
let mobileRagSrc = readText(repoRoot.appendingPathComponent("Amadeus_RAG/swift-tools/Sources/E5Check/MobileRAGResources.swift"))
let ragResourcesSrc = readText(repoRoot.appendingPathComponent("Amadeus_RAG/swift-tools/Sources/E5Check/RAGResources.swift"))
let ragLexicalSrc = readText(repoRoot.appendingPathComponent("Amadeus_RAG/swift-tools/Sources/E5Check/RAGLexical.swift"))

guard let packStoreCore = between(packStoreSrc, "// BEGIN AmadeusPackStoreCore", "// END AmadeusPackStoreCore"),
      let localWebCore = between(localWebSrc, "// BEGIN LocalWebResourceResolver", "// END LocalWebResourceResolver"),
      let ragLifecycleCore = between(ragServiceSrc, "// BEGIN CharacterRAGLifecycleCore", "// END CharacterRAGLifecycleCore"),
      !controllerSrc.isEmpty,
      !mobileRagSrc.isEmpty,
      !ragResourcesSrc.isEmpty,
      !ragLexicalSrc.isEmpty else {
    print("❌ Failed to splice Stage C1 source blocks")
    exit(1)
}

let strippedControllerSrc = controllerSrc
    .replacingOccurrences(of: "import Combine\n", with: "")
    .replacingOccurrences(of: "import Foundation\n", with: "")
    .replacingOccurrences(of: "import WebKit\n", with: "")

let strippedRagResourcesSrc = ragResourcesSrc
    .replacingOccurrences(of: "import Foundation\n", with: "")
    .replacingOccurrences(of: "import CryptoKit\n", with: "")

let strippedRagLexicalSrc = ragLexicalSrc
    .replacingOccurrences(of: "import Foundation\n", with: "")

let strippedMobileRagSrc = mobileRagSrc
    .replacingOccurrences(of: "import Foundation\n", with: "")

let harness = #"""
import Combine
import CryptoKit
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

struct MouthEnvelopeChunk: Sendable {
    let utteranceID: UUID
    let chunkIndex: Int
    let startSample: Int64
    let sampleRate: Int
    let sampleCount: Int
    let envelopeHz: Double
    let mouth: [Float]
}

struct PlaybackClockAnchor: Sendable {
    let utteranceID: UUID
    let playedSamples: Int64
    let scheduledSamples: Int64
    let outputLatencySeconds: Double
    let isPlaying: Bool
    let isStarved: Bool
}

enum LocalWebResources {
    static let pageURL = LocalWebResourceResolver.pageURL
}

"""#
+ strippedRagLexicalSrc + "\n"
+ strippedRagResourcesSrc + "\n"
+ strippedMobileRagSrc + "\n"
+ packStoreCore + "\n"
+ localWebCore + "\n"
+ strippedControllerSrc + "\n"
+ ragLifecycleCore + "\n"
+ #"""

// MARK: - Test Runner Helpers

final class CheckCounter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var passed = 0
    private(set) var failed = 0

    func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        let ok = condition()
        lock.lock()
        if ok {
            passed += 1
        } else {
            failed += 1
        }
        lock.unlock()
        if !ok {
            print("❌ FAIL: \(name)")
        }
    }
}

let counter = CheckCounter()
func CHECK(_ name: String, _ condition: @autoclosure () -> Bool) {
    counter.check(name, condition())
}

func makeTempDir(_ prefix: String) throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

func makeMotionJSON(declaredSegments: Int, actualSegmentCount: Int) throws -> Data {
    var segments: [Double] = [0.0, 0.0]
    for i in 1...actualSegmentCount {
        segments.append(0.0) // Linear segment type
        segments.append(Double(i) * 0.01)
        segments.append(0.5)
    }
    let root: [String: Any] = [
        "Version": 3,
        "Meta": [
            "Duration": 2.0,
            "Fps": 30.0,
            "TotalSegmentCount": declaredSegments,
            "CurveCount": 1,
        ],
        "Curves": [
            [
                "Target": "Parameter",
                "Id": "ParamAngleX",
                "Segments": segments,
            ],
        ],
    ]
    return try JSONSerialization.data(withJSONObject: root, options: [])
}

func makeValidLive2DSourceDir(
    at dir: URL,
    modelFilename: String = "kurisu.model3.json",
    motionDeclaredSegments: Int = 1,
    motionActualSegments: Int = 180
) throws {
    let fm = FileManager.default
    let modelDir = dir.appendingPathComponent("model", isDirectory: true)
    let motionsDir = modelDir.appendingPathComponent("motions", isDirectory: true)
    try fm.createDirectory(at: motionsDir, withIntermediateDirectories: true)

    try Data("console.log('cubism');".utf8).write(to: dir.appendingPathComponent("live2dcubismcore.min.js"))
    try Data([0x4D, 0x4F, 0x43, 0x33]).write(to: modelDir.appendingPathComponent("kurisu.moc3"))
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: modelDir.appendingPathComponent("tex0.png"))
    let motionData = try makeMotionJSON(declaredSegments: motionDeclaredSegments, actualSegmentCount: motionActualSegments)
    try motionData.write(to: motionsDir.appendingPathComponent("idle.motion3.json"))

    let modelJSON: [String: Any] = [
        "Version": 3,
        "FileReferences": [
            "Moc": "kurisu.moc3",
            "Textures": ["tex0.png"],
            "Motions": [
                "Idle": [["File": "motions/idle.motion3.json"]],
            ],
        ],
    ]
    let modelBytes = try JSONSerialization.data(withJSONObject: modelJSON, options: [.prettyPrinted])
    try modelBytes.write(to: modelDir.appendingPathComponent(modelFilename))
}

// MARK: - Test Doubles

@MainActor
final class MockLive2DTarget: Live2DWebTarget {
    var loadedURLs: [URL] = []
    var commands: [String] = []
    var tornDown = false

    func loadScene(url: URL) {
        loadedURLs.append(url)
    }

    func evaluateJavaScriptCommand(_ script: String) {
        commands.append(script)
    }
}

final class MockHost {}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ event: String) {
        lock.lock()
        entries.append(event)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

actor MockRAGWorker: CharacterRAGLifecycleWorker {
    typealias SearchOutput = String

    let log: EventLog
    private var preparedPath: String?
    private var searchGate: CheckedContinuation<Void, Never>?
    private var blockNextSearch = false
    private var searchEnteredContinuation: CheckedContinuation<Void, Never>?

    init(log: EventLog) {
        self.log = log
    }

    func armBlockNextSearch() {
        blockNextSearch = true
    }

    func waitForSearchToEnter() async {
        await withCheckedContinuation { cont in
            searchEnteredContinuation = cont
        }
    }

    func releaseBlockedSearch() {
        let cont = searchGate
        searchGate = nil
        cont?.resume()
    }

    func prepare(resourcesURL: URL, fallbackModelURL: URL?) async throws -> CharacterRAGPreparedInfo {
        let name = resourcesURL.lastPathComponent
        log.record("prepare:\(name)")
        preparedPath = resourcesURL.path
        return CharacterRAGPreparedInfo(chunkCount: 42, packVariant: "sanitized")
    }

    func unload() async {
        log.record("unload:\(preparedPath != nil ? "loaded" : "empty")")
        preparedPath = nil
    }

    func search(_ question: String, maxTokens: Int) async throws -> String {
        guard preparedPath != nil else {
            throw CharacterRAGLifecycleError.notReady("worker_unloaded")
        }
        log.record("search_begin:\(question)")
        if blockNextSearch {
            blockNextSearch = false
            searchEnteredContinuation?.resume()
            searchEnteredContinuation = nil
            await withCheckedContinuation { cont in
                searchGate = cont
            }
        }
        guard preparedPath != nil else {
            throw CharacterRAGLifecycleError.notReady("unloaded_mid_search")
        }
        log.record("search_end:\(question)")
        return "result:\(question)"
    }
}

// MARK: - Main Async Test Runner

@main
struct StageC1TestMain {
    static func main() async {
        do {
            try await runPackStoreTests()
            try runMotionSanitizerAndLive2DValidationTests()
            try runLocalWebResourceResolverTests()
            try await runLive2DControllerTests()
            try await runRAGLifecycleTests()
            try runVerifyCompiledModelTests()
        } catch {
            CHECK("No unexpected test exception: \(error)", false)
        }

        print("=== Stage C1 Runtime Tests: \(counter.passed) passed, \(counter.failed) failed ===")
        exit(counter.failed == 0 ? 0 : 1)
    }

    static func runPackStoreTests() async throws {
        print("[T1] AmadeusPackStore & PackLease (A -> B -> C swap, GC, backup exclusion, orphan sweep, symlinks, wrapper unwrap [C1-1])")
        let root = try makeTempDir("packstore-test")
        defer { try? FileManager.default.removeItem(at: root) }

        let packsRoot = root.appendingPathComponent("AmadeusPacks", isDirectory: true)
        let nc = NotificationCenter()
        let store = AmadeusPackStore(
            rootDirectory: packsRoot,
            validator: { kind, stagedURL in
                switch kind {
                case .voice:
                    if FileManager.default.fileExists(atPath: stagedURL.appendingPathComponent("bundle_manifest.json").path) {
                        return AmadeusPackValidationResult(displayName: "UnwrappedVoice", metadata: ["unwrapped": "true"])
                    }
                    let marker = try String(contentsOf: stagedURL.appendingPathComponent("version.txt"), encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return AmadeusPackValidationResult(displayName: "Pack-\(marker)", metadata: ["tag": marker])
                case .rag:
                    if FileManager.default.fileExists(atPath: stagedURL.appendingPathComponent("mobile-manifest.json").path) {
                        return AmadeusPackValidationResult(displayName: "UnwrappedRAG", metadata: ["unwrapped": "true"])
                    }
                    throw AmadeusPackError.validationFailed("missing mobile-manifest.json")
                case .live2d:
                    return try AmadeusPackStore.validateAndSanitizeLive2DPack(at: stagedURL)
                }
            },
            notificationCenter: nc
        )

        let notifications = EventLog()
        let observer = nc.addObserver(forName: AmadeusPackStore.packDidChangeNotification, object: store, queue: nil) { note in
            if let kind = note.userInfo?[AmadeusPackStore.packKindUserInfoKey] as? String {
                notifications.record(kind)
            }
        }
        defer { nc.removeObserver(observer) }

        func makeSource(_ label: String) throws -> URL {
            let src = root.appendingPathComponent("src-\(label)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
            try Data(label.utf8).write(to: src.appendingPathComponent("version.txt"))
            return src
        }

        // Import A
        let descA = try store.importPackCore(kind: .voice, from: try makeSource("A"))
        let verDirA = store.versionsDirectory(for: .voice).appendingPathComponent(descA.version, isDirectory: true)
        CHECK("T1: Pack A active descriptor matches", store.activeDescriptor(for: .voice) == descA)
        CHECK("T1: Pack A version dir exists", FileManager.default.fileExists(atPath: verDirA.path))

        let excludedRoot = (try? packsRoot.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
        let excludedVerA = (try? verDirA.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
        CHECK("T1: AmadeusPacks root has isExcludedFromBackup=true", excludedRoot)
        CHECK("T1: Promoted version dir has isExcludedFromBackup=true", excludedVerA)

        // Acquire lease on A, then import B, then import C.
        let leaseA = store.acquireActiveLease(for: .voice)
        CHECK("T1: Acquired PackLease for A", leaseA?.version == descA.version)
        CHECK("T1: Lease count for A is 1", store.activeLeaseCount(for: .voice, version: descA.version) == 1)

        let descB = try store.importPackCore(kind: .voice, from: try makeSource("B"))
        let verDirB = store.versionsDirectory(for: .voice).appendingPathComponent(descB.version, isDirectory: true)
        CHECK("T1: After importing B, active is B", store.activeDescriptor(for: .voice)?.version == descB.version)
        CHECK("T1: After importing B, leased A dir is STILL pinned on disk", FileManager.default.fileExists(atPath: verDirA.path))
        CHECK("T1: After importing B, B dir exists", FileManager.default.fileExists(atPath: verDirB.path))

        let descC = try store.importPackCore(kind: .voice, from: try makeSource("C"))
        let verDirC = store.versionsDirectory(for: .voice).appendingPathComponent(descC.version, isDirectory: true)
        CHECK("T1: After importing C, active is C", store.activeDescriptor(for: .voice)?.version == descC.version)
        CHECK("T1: After importing C, unleased B dir IS garbage-collected", !FileManager.default.fileExists(atPath: verDirB.path))
        CHECK("T1: After importing C, leased A dir STILL survives", FileManager.default.fileExists(atPath: verDirA.path))
        CHECK("T1: After importing C, active C dir exists", FileManager.default.fileExists(atPath: verDirC.path))

        // Release leaseA -> A must be immediately garbage-collected! Second release is idempotent.
        leaseA?.release()
        leaseA?.release()
        CHECK("T1: After releasing leaseA, A dir IS garbage-collected", !FileManager.default.fileExists(atPath: verDirA.path))
        CHECK("T1: Lease count for A is 0", store.activeLeaseCount(for: .voice, version: descA.version) == 0)
        CHECK("T1: Active C dir remains intact", FileManager.default.fileExists(atPath: verDirC.path))
        CHECK("T1: 3 packDidChange notifications fired for voice", notifications.snapshot() == ["voice", "voice", "voice"])

        // [C1-1] Single-nested wrapper folder unwrapping for voice, rag, and live2d (ignoring __MACOSX).
        let wrappedVoice = root.appendingPathComponent("ArchiveVoice", isDirectory: true)
        let innerVoice = wrappedVoice.appendingPathComponent("Amadeus.gsvbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: innerVoice, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wrappedVoice.appendingPathComponent("__MACOSX", isDirectory: true), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: innerVoice.appendingPathComponent("bundle_manifest.json"))
        let unwrappedVoiceDesc = try store.importPackCore(kind: .voice, from: wrappedVoice)
        let unwrappedVoiceDir = store.versionsDirectory(for: .voice).appendingPathComponent(unwrappedVoiceDesc.version, isDirectory: true)
        CHECK("T1 [C1-1]: Single-nested voice wrapper unwraps to bundle_manifest.json at version root",
              FileManager.default.fileExists(atPath: unwrappedVoiceDir.appendingPathComponent("bundle_manifest.json").path))
        let voiceStagingAfterUnwrap = (try? FileManager.default.contentsOfDirectory(atPath: store.stagingDirectory(for: .voice).path)) ?? ["nonempty"]
        CHECK("T1 [C1-1]: Outer staging wrapper dir is cleaned up after unwrap", voiceStagingAfterUnwrap.isEmpty)

        let wrappedRAG = root.appendingPathComponent("full-pack-ready", isDirectory: true)
        let innerRAG = wrappedRAG.appendingPathComponent("AmadeusRAG", isDirectory: true)
        try FileManager.default.createDirectory(at: innerRAG, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: innerRAG.appendingPathComponent("mobile-manifest.json"))
        let unwrappedRAGDesc = try store.importPackCore(kind: .rag, from: wrappedRAG)
        let unwrappedRAGDir = store.versionsDirectory(for: .rag).appendingPathComponent(unwrappedRAGDesc.version, isDirectory: true)
        CHECK("T1 [C1-1]: Single-nested RAG wrapper unwraps to mobile-manifest.json at version root",
              FileManager.default.fileExists(atPath: unwrappedRAGDir.appendingPathComponent("mobile-manifest.json").path))
        let ragStagingAfterUnwrap = (try? FileManager.default.contentsOfDirectory(atPath: store.stagingDirectory(for: .rag).path)) ?? ["nonempty"]
        CHECK("T1 [C1-1]: Outer RAG staging wrapper dir is cleaned up after unwrap", ragStagingAfterUnwrap.isEmpty)

        let wrappedLive2D = root.appendingPathComponent("ArchiveLive2D", isDirectory: true)
        let innerLive2D = wrappedLive2D.appendingPathComponent("local", isDirectory: true)
        try makeValidLive2DSourceDir(at: innerLive2D)
        let unwrappedLive2DDesc = try store.importPackCore(kind: .live2d, from: wrappedLive2D)
        let unwrappedLive2DDir = store.versionsDirectory(for: .live2d).appendingPathComponent(unwrappedLive2DDesc.version, isDirectory: true)
        CHECK("T1 [C1-1]: Single-nested Live2D wrapper unwraps to live2dcubismcore.min.js at version root",
              FileManager.default.fileExists(atPath: unwrappedLive2DDir.appendingPathComponent("live2dcubismcore.min.js").path))

        // Orphan sweep on fresh store instance (simulating cold launch after crash).
        let staleStaging = store.stagingDirectory(for: .voice).appendingPathComponent("crashed-tmp", isDirectory: true)
        let orphanVersion = store.versionsDirectory(for: .voice).appendingPathComponent("orphan-uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: staleStaging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orphanVersion, withIntermediateDirectories: true)

        let coldLaunchStore = AmadeusPackStore(
            rootDirectory: packsRoot,
            validator: { _, _ in AmadeusPackValidationResult(displayName: "x", metadata: [:]) }
        )
        coldLaunchStore.prepareAndCleanupOrphansOnLaunch()
        CHECK("T1: Cold-launch sweep removes stale staging/*", !FileManager.default.fileExists(atPath: staleStaging.path))
        CHECK("T1: Cold-launch sweep removes unreferenced versions/orphan-uuid", !FileManager.default.fileExists(atPath: orphanVersion.path))
        CHECK("T1: Cold-launch sweep preserves active version", FileManager.default.fileExists(atPath: unwrappedVoiceDir.path))

        let inFlightStaging = store.stagingDirectory(for: .voice).appendingPathComponent("in-flight", isDirectory: true)
        try FileManager.default.createDirectory(at: inFlightStaging, withIntermediateDirectories: true)
        coldLaunchStore.prepareAndCleanupOrphansOnLaunch()
        CHECK("T1: Idempotent second launch cleanup does not touch active staging", FileManager.default.fileExists(atPath: inFlightStaging.path))
        try? FileManager.default.removeItem(at: inFlightStaging)

        // Symlink escape rejection!
        let outsideFile = root.appendingPathComponent("secret.txt")
        try Data("TOP_SECRET".utf8).write(to: outsideFile)
        let evilSrc = try makeSource("EVIL")
        let evilLink = evilSrc.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: evilLink, withDestinationURL: outsideFile)
        var escapedRejected = false
        do {
            _ = try store.importPackCore(kind: .voice, from: evilSrc)
        } catch AmadeusPackError.symlinkEscape {
            escapedRejected = true
        }
        CHECK("T1: Symlink escaping source root is rejected with symlinkEscape", escapedRejected)
        CHECK("T1: Failed symlink import preserves previous active", store.activeDescriptor(for: .voice)?.version == unwrappedVoiceDesc.version)
        let stagingLeftovers = (try? FileManager.default.contentsOfDirectory(atPath: store.stagingDirectory(for: .voice).path)) ?? ["nonempty"]
        CHECK("T1: Failed import cleans up staging directory", stagingLeftovers.isEmpty)

        // Symlink directory loop rejection!
        let loopSrc = try makeSource("LOOP")
        let sub = loopSrc.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("back"), withDestinationURL: loopSrc)
        var loopRejected = false
        do {
            _ = try store.importPackCore(kind: .voice, from: loopSrc)
        } catch AmadeusPackError.symlinkLoop {
            loopRejected = true
        }
        CHECK("T1: Circular directory symlink is rejected with symlinkLoop", loopRejected)

        // Remove active pack while leased -> stays until lease released, then GC deletes it.
        let leaseCur = store.acquireActiveLease(for: .voice)
        try store.removeActivePack(kind: .voice)
        CHECK("T1: After removeActivePack, activeDescriptor is nil", store.activeDescriptor(for: .voice) == nil)
        CHECK("T1: Leased dir survives removeActivePack until lease release", FileManager.default.fileExists(atPath: unwrappedVoiceDir.path))
        leaseCur?.release()
        CHECK("T1: Dir deleted once leaseCur releases", !FileManager.default.fileExists(atPath: unwrappedVoiceDir.path))
    }

    static func runMotionSanitizerAndLive2DValidationTests() throws {
        print("[T2] Live2DMotionSanitizer & Live2D staging validation")
        let underCounted = try makeMotionJSON(declaredSegments: 1, actualSegmentCount: 180)
        let patchedResult = Live2DMotionSanitizer.patchTotalSegmentCountIfNeeded(underCounted)
        CHECK("T2: Under-counted motion3.json (1 vs 180) is patched", patchedResult.patched)
        let parsed = try JSONSerialization.jsonObject(with: patchedResult.data) as? [String: Any]
        let meta = parsed?["Meta"] as? [String: Any]
        CHECK("T2: Patched Meta.TotalSegmentCount == 180", (meta?["TotalSegmentCount"] as? Int) == 180)

        let alreadyGood = try makeMotionJSON(declaredSegments: 180, actualSegmentCount: 180)
        let untouched = Live2DMotionSanitizer.patchTotalSegmentCountIfNeeded(alreadyGood)
        CHECK("T2: Sufficient TotalSegmentCount (180 >= 180) is untouched", !untouched.patched)
        CHECK("T2: Untouched motion3.json returns byte-identical Data", untouched.data == alreadyGood)

        let mixedRoot: [String: Any] = [
            "Meta": ["TotalSegmentCount": 1],
            "Curves": [[
                "Segments": [
                    0.0, 0.0,
                    1.0, 0.1, 0.1, 0.2, 0.2, 0.3, 0.3,
                    0.0, 0.4, 0.4,
                    1.0, 0.5, 0.5, 0.6, 0.6, 0.7, 0.7,
                ],
            ]],
        ]
        let mixedData = try JSONSerialization.data(withJSONObject: mixedRoot)
        let mixedPatched = Live2DMotionSanitizer.patchTotalSegmentCountIfNeeded(mixedData)
        let mixedParsed = try JSONSerialization.jsonObject(with: mixedPatched.data) as? [String: Any]
        let mixedMeta = mixedParsed?["Meta"] as? [String: Any]
        CHECK("T2: Mixed Bezier+Linear count yields TotalSegmentCount == 3", mixedPatched.patched && (mixedMeta?["TotalSegmentCount"] as? Int) == 3)

        let tempDir = try makeTempDir("live2d-validate")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try makeValidLive2DSourceDir(at: tempDir, motionDeclaredSegments: 1, motionActualSegments: 180)

        let validation = try AmadeusPackStore.validateAndSanitizeLive2DPack(at: tempDir)
        CHECK("T2: Valid Live2D pack passes staging validation", validation.displayName == "kurisu")
        CHECK("T2: Valid Live2D pack records model_file", validation.metadata["model_file"] == "model/kurisu.model3.json")
        CHECK("T2: Valid Live2D pack records core_file", validation.metadata["core_file"] == "live2dcubismcore.min.js")
        CHECK("T2: Valid Live2D pack patched 1 under-counted motion", validation.metadata["patched_motions"] == "1")

        let diskMotionData = try Data(contentsOf: tempDir.appendingPathComponent("model/motions/idle.motion3.json"))
        let diskMotion = try JSONSerialization.jsonObject(with: diskMotionData) as? [String: Any]
        CHECK("T2: Sanitized motion3.json on disk has TotalSegmentCount == 180",
              ((diskMotion?["Meta"] as? [String: Any])?["TotalSegmentCount"] as? Int) == 180)

        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("model/kurisu.moc3"))
        var missingMocRejected = false
        do {
            _ = try AmadeusPackStore.validateAndSanitizeLive2DPack(at: tempDir)
        } catch AmadeusPackError.validationFailed {
            missingMocRejected = true
        }
        CHECK("T2: Missing .moc3 fails Live2D staging validation", missingMocRejected)
    }

    static func runLocalWebResourceResolverTests() throws {
        print("[T3] LocalWebResourceResolver dual-root, _v/<ver>/ namespace, #/? encoding [C1-4], symlink containment")
        let root = try makeTempDir("localweb-test")
        defer { try? FileManager.default.removeItem(at: root) }

        let bundleRoot = root.appendingPathComponent("WebResources", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
        try Data("<html>bare</html>".utf8).write(to: bundleRoot.appendingPathComponent("index.html"))

        let outsideSecret = root.appendingPathComponent("outside-secret.txt")
        try Data("DO_NOT_LEAK".utf8).write(to: outsideSecret)
        try FileManager.default.createSymbolicLink(
            at: bundleRoot.appendingPathComponent("escape.txt"),
            withDestinationURL: outsideSecret
        )

        // Bare mode (no Live2D pack)
        let resolver = LocalWebResourceResolver(bundleRoot: bundleRoot, live2DLease: nil, legacyLive2DRoot: nil)
        let indexPayload = try resolver.resolve(url: URL(string: "amadeus://scene/index.html")!)
        CHECK("T3: Bare mode serves bundled index.html", String(data: indexPayload.data, encoding: .utf8) == "<html>bare</html>")

        let bareEntryURL = URL(string: "amadeus://scene/local/model-entry.json")!
        let bareEntryPayload = try resolver.resolve(url: bareEntryURL)
        let bareEntry = try JSONSerialization.jsonObject(with: bareEntryPayload.data) as? [String: Any]
        CHECK("T3: Bare mode local/model-entry.json returns available=false", (bareEntry?["available"] as? Bool) == false)

        // Verify HTTPURLResponse 200 + headers for WebKit fetch() compatibility (JSON with charset & binary PNG without charset).
        let jsonHTTPResp = LocalWebResourceResolver.makeHTTPResponse(url: bareEntryURL, payload: bareEntryPayload) as? HTTPURLResponse
        CHECK("T3 [HTTP200]: makeHTTPResponse returns HTTPURLResponse with statusCode == 200",
              jsonHTTPResp?.statusCode == 200)
        CHECK("T3 [HTTP200]: JSON response includes Content-Type with utf-8, Content-Length, and Cache-Control: no-store",
              jsonHTTPResp?.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8" &&
              jsonHTTPResp?.value(forHTTPHeaderField: "Content-Length") == "\(bareEntryPayload.data.count)" &&
              jsonHTTPResp?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        let pngPayload = LocalWebResourceResolver.ResolvedPayload(
            data: Data([0x89, 0x50, 0x4E, 0x47]),
            mimeType: "image/png",
            textEncodingName: nil
        )
        let pngHTTPResp = LocalWebResourceResolver.makeHTTPResponse(
            url: URL(string: "amadeus://scene/local/_v/v1/model/tex0.png")!,
            payload: pngPayload
        ) as? HTTPURLResponse
        CHECK("T3 [HTTP200]: Binary PNG response has statusCode 200, image/png without charset, and no-store",
              pngHTTPResp?.statusCode == 200 &&
              pngHTTPResp?.value(forHTTPHeaderField: "Content-Type") == "image/png" &&
              pngHTTPResp?.value(forHTTPHeaderField: "Content-Length") == "4" &&
              pngHTTPResp?.value(forHTTPHeaderField: "Cache-Control") == "no-store")

        var missingLocalThrew = false
        do {
            _ = try resolver.resolve(url: URL(string: "amadeus://scene/local/live2dcubismcore.min.js")!)
        } catch let err as URLError where err.code == .fileDoesNotExist {
            missingLocalThrew = true
        }
        CHECK("T3: Bare mode local/* throws fileDoesNotExist", missingLocalThrew)

        var bundleSymlinkBlocked = false
        do {
            _ = try resolver.resolve(url: URL(string: "amadeus://scene/escape.txt")!)
        } catch let err as URLError where err.code == .noPermissionsToReadFile {
            bundleSymlinkBlocked = true
        }
        CHECK("T3: Symlink escape on bundleRoot is blocked", bundleSymlinkBlocked)

        // [C1-4] Import Live2D pack with Chinese characters + spaces + `#` + `?` in model3.json filename!
        let packsRoot = root.appendingPathComponent("AmadeusPacks", isDirectory: true)
        let store = AmadeusPackStore(
            rootDirectory: packsRoot,
            validator: { _, stagedURL in
                try AmadeusPackStore.validateAndSanitizeLive2DPack(at: stagedURL)
            }
        )
        let specialName = "红莉栖 #1?v2.model3.json"
        let live2dSrc = root.appendingPathComponent("live2d-src-special", isDirectory: true)
        try makeValidLive2DSourceDir(at: live2dSrc, modelFilename: specialName, motionDeclaredSegments: 1, motionActualSegments: 90)
        let desc1 = try store.importPackCore(kind: .live2d, from: live2dSrc)
        let lease1 = store.acquireActiveLease(for: .live2d)
        CHECK("T3: Acquired Live2D lease1", lease1 != nil)

        resolver.replaceLive2DPack(lease: lease1)
        let loadedEntryPayload = try resolver.resolve(url: URL(string: "amadeus://scene/local/model-entry.json")!)
        let loadedEntry = try JSONSerialization.jsonObject(with: loadedEntryPayload.data) as? [String: Any]
        let coreUrlStr = loadedEntry?["coreUrl"] as? String ?? ""
        let modelUrlStr = loadedEntry?["modelUrl"] as? String ?? ""
        CHECK("T3 [C1-4]: model-entry.json available=true", (loadedEntry?["available"] as? Bool) == true)
        CHECK("T3 [C1-4]: coreUrl is version-namespaced under local/_v/<ver>/",
              coreUrlStr == "local/_v/\(desc1.version)/live2dcubismcore.min.js")
        CHECK("T3 [C1-4]: modelUrl is version-namespaced and percent-encodes #, ?, space, and UTF-8",
              modelUrlStr.hasPrefix("local/_v/\(desc1.version)/model/") &&
              modelUrlStr.contains("%23") &&
              modelUrlStr.contains("%3F") &&
              !modelUrlStr.contains("#") &&
              !modelUrlStr.contains("?"))

        // Simulate browser URL resolution `new URL(entry.modelUrl, 'amadeus://scene/index.html')`!
        let resolvedModelURL = URL(string: modelUrlStr, relativeTo: LocalWebResourceResolver.pageURL)!.absoluteURL
        CHECK("T3 [C1-4]: Parsed modelUrl has nil fragment and nil query (no #/? truncation)",
              resolvedModelURL.fragment == nil && resolvedModelURL.query == nil)
        let modelPayload = try resolver.resolve(url: resolvedModelURL)
        CHECK("T3 [C1-4]: Resolving encoded versioned modelUrl returns valid model3.json",
              (try? JSONSerialization.jsonObject(with: modelPayload.data) as? [String: Any])?["Version"] as? Int == 3)

        // Relative texture resolved against versioned modelUrl inherits `_v/<ver>/model/`!
        let relativeTexURL = URL(string: "tex0.png", relativeTo: resolvedModelURL)!.absoluteURL
        CHECK("T3 [C1-4]: Relative asset inherits versioned prefix",
              relativeTexURL.absoluteString == "amadeus://scene/local/_v/\(desc1.version)/model/tex0.png")
        let texPayload = try resolver.resolve(url: relativeTexURL)
        CHECK("T3 [C1-4]: Versioned relative texture serves bytes cleanly", texPayload.data == Data([0x89, 0x50, 0x4E, 0x47]))

        // Hot-swap to Live2D Pack v2 -> stale `_v/<v1>/...` URL MUST be rejected with fileDoesNotExist!
        let live2dSrc2 = root.appendingPathComponent("live2d-src-v2", isDirectory: true)
        try makeValidLive2DSourceDir(at: live2dSrc2, modelFilename: "kurisu.model3.json")
        let desc2 = try store.importPackCore(kind: .live2d, from: live2dSrc2)
        let lease2 = store.acquireActiveLease(for: .live2d)
        resolver.replaceLive2DPack(lease: lease2)

        var staleVersionRejected = false
        do {
            _ = try resolver.resolve(url: relativeTexURL)
        } catch let err as URLError where err.code == .fileDoesNotExist {
            staleVersionRejected = true
        }
        CHECK("T3 [C1-4]: Stale _v/<v1>/ request after hot-swap to v2 is rejected with fileDoesNotExist", staleVersionRejected)

        let v2EntryPayload = try resolver.resolve(url: URL(string: "amadeus://scene/local/model-entry.json")!)
        let v2Entry = try JSONSerialization.jsonObject(with: v2EntryPayload.data) as? [String: Any]
        CHECK("T3 [C1-4]: After hot-swap, model-entry.json emits new _v/<v2>/ prefix",
              (v2Entry?["modelUrl"] as? String) == "local/_v/\(desc2.version)/model/kurisu.model3.json")

        // Path traversal on local/* must be blocked!
        var localTraversalBlocked = false
        do {
            _ = try resolver.resolve(url: URL(string: "amadeus://scene/local/_v/\(desc2.version)/../../outside-secret.txt")!)
        } catch let err as URLError where err.code == .noPermissionsToReadFile || err.code == .fileDoesNotExist {
            localTraversalBlocked = true
        }
        CHECK("T3: Traversal out of versioned live2dRoot is blocked", localTraversalBlocked)

        // Legacy fallback defensive motion patching + lease GC on swap to nil.
        let legacyDir = root.appendingPathComponent("AmadeusLive2D", isDirectory: true)
        try makeValidLive2DSourceDir(at: legacyDir, motionDeclaredSegments: 1, motionActualSegments: 120)
        try FileManager.default.createSymbolicLink(
            at: legacyDir.appendingPathComponent("evil-link.txt"),
            withDestinationURL: outsideSecret
        )

        let verDir2 = store.versionsDirectory(for: .live2d).appendingPathComponent(desc2.version, isDirectory: true)
        try store.removeActivePack(kind: .live2d)
        CHECK("T3: Version 2 stays pinned while resolver holds lease2", FileManager.default.fileExists(atPath: verDir2.path))
        resolver.replaceLive2DPack(lease: nil, legacyLocalRoot: legacyDir)
        CHECK("T3: Swapping lease to nil releases lease2 and triggers GC of version 2", !FileManager.default.fileExists(atPath: verDir2.path))

        let legacyMotionPayload = try resolver.resolve(url: URL(string: "amadeus://scene/local/model/motions/idle.motion3.json")!)
        let legacyMotion = try JSONSerialization.jsonObject(with: legacyMotionPayload.data) as? [String: Any]
        CHECK("T3: Legacy local/*.motion3.json is defensively patched on serve (1 -> 120)",
              ((legacyMotion?["Meta"] as? [String: Any])?["TotalSegmentCount"] as? Int) == 120)

        var legacySymlinkBlocked = false
        do {
            _ = try resolver.resolve(url: URL(string: "amadeus://scene/local/evil-link.txt")!)
        } catch let err as URLError where err.code == .noPermissionsToReadFile {
            legacySymlinkBlocked = true
        }
        CHECK("T3: Symlink escape on live2dRoot is blocked", legacySymlinkBlocked)
    }

    @MainActor
    static func runLive2DControllerTests() async throws {
        print("[T4] Live2DController bare-ready, characterError, reloadForPackChange, WebContent crash recovery & C1-2 race")
        let controller = Live2DController()
        let host = MockHost()
        let target = MockLive2DTarget()
        var currentNow = Date(timeIntervalSince1970: 1_000)
        controller.nowProvider = { currentNow }
        controller.terminationReloadDelay = .milliseconds(80)

        @MainActor
        func waitUntil(_ condition: () -> Bool, timeoutMs: Int = 600) async throws {
            let steps = max(1, timeoutMs / 5)
            for _ in 0..<steps {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        var interruptedCount = 0
        controller.onSceneInterrupted = { interruptedCount += 1 }
        var refreshPackCount = 0
        controller.onRefreshLive2DPack = { refreshPackCount += 1 }

        _ = controller.attachHost(host) {
            (target, { t in (t as? MockLive2DTarget)?.tornDown = true })
        }
        CHECK("T4: Initial attach loads pageURL once", target.loadedURLs.count == 1)

        // 1. Bare ready
        controller.handleMessage([
            "type": "ready",
            "hasCharacter": false,
            "expressions": [],
            "motions": [],
        ])
        CHECK("T4: Bare ready sets isReady=true, hasCharacter=false, lastError=nil",
              controller.isReady && !controller.hasCharacter && controller.lastError == nil)

        // 2. Character loaded ready
        controller.handleMessage([
            "type": "ready",
            "hasCharacter": true,
            "expressions": ["normal", "happy"],
            "motions": [["group": "neutral", "count": 1]],
        ])
        CHECK("T4: Character ready upgrades hasCharacter=true and populates expressions",
              controller.isReady && controller.hasCharacter && controller.expressions == ["normal", "happy"])

        // 3. characterError keeps bare scene ready
        controller.handleMessage([
            "type": "characterError",
            "message": "Corrupt moc3",
        ])
        CHECK("T4: characterError keeps isReady=true, sets hasCharacter=false, records lastError",
              controller.isReady && !controller.hasCharacter && controller.lastError == "Corrupt moc3")

        // 4. reloadForPackChange
        let genBeforePackSwap = controller.webGeneration
        controller.reloadForPackChange()
        CHECK("T4: reloadForPackChange invokes onRefreshLive2DPack and reloads",
              refreshPackCount == 1 && target.loadedURLs.count == 2 && controller.webGeneration == genBeforePackSwap + 1)

        controller.handleMessage(["type": "ready", "hasCharacter": true, "expressions": ["normal"], "motions": []])

        // 5. WebContent termination backoff (<= 2 reloads; > 2 destroys & halts loop)
        let loadsBeforeCrash1 = target.loadedURLs.count
        controller.handleWebProcessTerminated()
        CHECK("T4: 1st termination bumps gen and calls onSceneInterrupted immediately",
              !controller.isReady && interruptedCount == 1 && target.loadedURLs.count == loadsBeforeCrash1)
        try await waitUntil { target.loadedURLs.count == loadsBeforeCrash1 + 1 }
        CHECK("T4: 1st termination auto-reloads after delay", target.loadedURLs.count == loadsBeforeCrash1 + 1)

        currentNow = currentNow.addingTimeInterval(2.0)
        controller.handleWebProcessTerminated()
        try await waitUntil { target.loadedURLs.count == loadsBeforeCrash1 + 2 }
        CHECK("T4: 2nd termination within 10s auto-reloads", target.loadedURLs.count == loadsBeforeCrash1 + 2 && controller.hasWarmWebTarget)

        currentNow = currentNow.addingTimeInterval(2.0)
        let loadsBeforeCrash3 = target.loadedURLs.count
        controller.handleWebProcessTerminated()
        try await Task.sleep(for: .milliseconds(200))
        CHECK("T4: 3rd termination within 10s destroys WebView, sets loop error, does NOT auto-reload",
              !controller.hasWarmWebTarget &&
              target.tornDown &&
              target.loadedURLs.count == loadsBeforeCrash3 &&
              controller.lastError == Live2DController.webProcessTerminatedLoopError)

        // 6. Termination while inactive/detached immediately destroys shared WebView
        let target2 = MockLive2DTarget()
        _ = controller.attachHost(host) {
            (target2, { t in (t as? MockLive2DTarget)?.tornDown = true })
        }
        currentNow = currentNow.addingTimeInterval(20.0)
        controller.setActive(false)
        let loadsBeforeInactiveCrash = target2.loadedURLs.count
        controller.handleWebProcessTerminated()
        try await Task.sleep(for: .milliseconds(200))
        CHECK("T4: Termination while inactive immediately destroys WebView with zero reload",
              !controller.hasWarmWebTarget && target2.tornDown && target2.loadedURLs.count == loadsBeforeInactiveCrash)

        // 7. [C1-2] Chat exits (`detachHost` + `setActive(false)`) DURING the backoff window ->
        // must destroy dead WebView instead of stranding a blank terminated target!
        controller.terminationReloadDelay = .milliseconds(400)
        let target3 = MockLive2DTarget()
        controller.setActive(true)
        _ = controller.attachHost(host) {
            (target3, { t in (t as? MockLive2DTarget)?.tornDown = true })
        }
        controller.handleMessage(["type": "ready", "hasCharacter": true, "expressions": ["normal"], "motions": []])
        currentNow = currentNow.addingTimeInterval(20.0)
        let loadsBeforeBackoffExit = target3.loadedURLs.count
        controller.handleWebProcessTerminated()
        // Exit chat mid-backoff well before 400ms elapses!
        controller.detachHost(host)
        controller.setActive(false)
        try await Task.sleep(for: .milliseconds(550))
        CHECK("T4 [C1-2]: Chat exit during termination backoff destroys dead WebView instead of stranding it",
              !controller.hasWarmWebTarget &&
              target3.tornDown &&
              target3.loadedURLs.count == loadsBeforeBackoffExit)

        // Re-entering chat afterwards cleanly creates a brand-new WebView target!
        let target4 = MockLive2DTarget()
        controller.setActive(true)
        _ = controller.attachHost(host) {
            (target4, { t in (t as? MockLive2DTarget)?.tornDown = true })
        }
        CHECK("T4 [C1-2]: Re-entering chat after backoff destroy creates fresh WebView",
              controller.hasWarmWebTarget && target4.loadedURLs.count == 1)

        // 8. [P1 Self-Heal] Warm target fails while detached (e.g. navigation failure while user in Settings) ->
        // re-attaching host automatically triggers reload() once; repeated attachHost on the SAME activeHost
        // after a failure must NOT trigger a reload storm or clear lastError!
        controller.handleMessage(["type": "ready", "hasCharacter": true, "expressions": ["normal"], "motions": []])
        controller.handleNavigationFailure(URLError(.cannotLoadFromNetwork))
        let loadsAfterSameHostFail = target4.loadedURLs.count
        let errorAfterSameHostFail = controller.lastError
        _ = controller.attachHost(host) {
            (MockLive2DTarget(), { _ in })
        }
        CHECK("T4 [Self-Heal]: Repeated attachHost on same activeHost after failure does NOT reload or clear lastError",
              target4.loadedURLs.count == loadsAfterSameHostFail &&
              controller.lastError == errorAfterSameHostFail &&
              errorAfterSameHostFail != nil)

        controller.detachHost(host)
        CHECK("T4 [Self-Heal]: Detached warm target marked not-ready after navigation failure",
              controller.hasWarmWebTarget && !controller.isReady && controller.lastError != nil)
        let loadsBeforeReattach = target4.loadedURLs.count
        _ = controller.attachHost(host) {
            (MockLive2DTarget(), { _ in })
        }
        CHECK("T4 [Self-Heal]: Re-attaching failed detached warm target triggers automatic reload() once",
              target4.loadedURLs.count == loadsBeforeReattach + 1)

        // Re-attaching while already loading (loadTimeoutTask != nil) must NOT double-reload.
        _ = controller.attachHost(host) {
            (MockLive2DTarget(), { _ in })
        }
        CHECK("T4 [Self-Heal]: Re-attaching while load is already in flight does not double-reload",
              target4.loadedURLs.count == loadsBeforeReattach + 1)
    }

    @MainActor
    static func runRAGLifecycleTests() async throws {
        print("[T5] CharacterRAGLifecycleCoordinator .standby eviction, reload, inFlightSearches & mid-search releaseTurn [C1-5]")
        let root = try makeTempDir("rag-lifecycle-test")
        defer { try? FileManager.default.removeItem(at: root) }

        let packsRoot = root.appendingPathComponent("AmadeusPacks", isDirectory: true)
        let store = AmadeusPackStore(
            rootDirectory: packsRoot,
            validator: { _, stagedURL in
                let tag = try String(contentsOf: stagedURL.appendingPathComponent("tag.txt"), encoding: .utf8)
                return AmadeusPackValidationResult(displayName: "RAG-\(tag)", metadata: ["tag": tag])
            }
        )
        func makeRAGSrc(_ tag: String) throws -> URL {
            let dir = root.appendingPathComponent("rag-\(tag)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(tag.utf8).write(to: dir.appendingPathComponent("tag.txt"))
            return dir
        }

        let eventLog = EventLog()
        let worker = MockRAGWorker(log: eventLog)

        let coordinator = CharacterRAGLifecycleCoordinator(
            enabled: true,
            worker: worker,
            resolvePackSource: {
                guard let lease = store.acquireActiveLease(for: .rag) else { return nil }
                return CharacterRAGPackSource(resourcesURL: lease.rootURL, fallbackModelURL: nil, lease: lease)
            },
            hasInstalledPackOnDisk: {
                store.activeDescriptor(for: .rag) != nil
            }
        )

        // 0. [B2] Fresh install with enabled=true and NO RAG pack installed -> isRetrievalAvailable MUST be false!
        CHECK("T5 [B2]: Fresh install (enabled=true, no pack on disk) -> isRetrievalAvailable=false, hasInstalledPack=false",
              !coordinator.isRetrievalAvailable && !coordinator.hasInstalledPack)
        coordinator.reconcileResources(forceReload: false)
        await coordinator.waitForLifecycle()
        CHECK("T5 [B2]: After reconcile with no pack installed -> .failed & isRetrievalAvailable=false",
              !coordinator.isRetrievalAvailable && !coordinator.hasInstalledPack && {
                  if case .failed = coordinator.state { return true }
                  return false
              }())

        // 1. Import v1 & notify -> loads v1, pins lease1, and flips isRetrievalAvailable=true.
        let desc1 = try store.importPackCore(kind: .rag, from: try makeRAGSrc("v1"))
        let verDir1 = store.versionsDirectory(for: .rag).appendingPathComponent(desc1.version, isDirectory: true)
        coordinator.handlePackDidChange()
        await coordinator.waitForLifecycle()
        CHECK("T5: Pack import transitions to .ready on v1 with isRetrievalAvailable=true",
              coordinator.state == .ready
              && coordinator.currentLeaseVersion == desc1.version
              && coordinator.isRetrievalAvailable
              && coordinator.hasInstalledPack)
        CHECK("T5: v1 lease count is 1 while ready",
              store.activeLeaseCount(for: .rag, version: desc1.version) == 1)

        // 2. Idle eviction -> unloads worker BEFORE releasing lease, transitions to .standby!
        await coordinator.evictModelIfIdle(reason: "tts_headroom")
        CHECK("T5: evictModelIfIdle while enabled transitions to .standby and keeps isRetrievalAvailable=true",
              coordinator.state == .standby && coordinator.isRetrievalAvailable && coordinator.hasInstalledPack)
        CHECK("T5: evictModelIfIdle releases lease (count == 0)",
              store.activeLeaseCount(for: .rag, version: desc1.version) == 0)
        CHECK("T5: worker.unload() ran during eviction", eventLog.snapshot().contains("unload:loaded"))

        // 3. Transparent reload on search from .standby!
        let turnID = UUID()
        coordinator.retainTurn(turnID)
        let answer1 = try await coordinator.performSearch(question: "牧濑红莉栖", turnID: turnID, maxTokens: 512)
        CHECK("T5: Search from .standby transparently reloads and returns result",
              answer1 == "result:牧濑红莉栖" && coordinator.state == .ready && coordinator.inFlightSearches == 0)

        // 4. inFlightSearches guard: eviction & pack hot-swap while search is mid-flight
        await worker.armBlockNextSearch()
        let searchTask = Task {
            try await coordinator.performSearch(question: "时间机器", turnID: turnID, maxTokens: 512)
        }
        await worker.waitForSearchToEnter()
        CHECK("T5: inFlightSearches == 1 while search is running", coordinator.inFlightSearches == 1)

        let desc2 = try store.importPackCore(kind: .rag, from: try makeRAGSrc("v2"))
        CHECK("T5: While search holds v1 lease, v1 dir survives v2 import",
              FileManager.default.fileExists(atPath: verDir1.path))

        await coordinator.evictModelIfIdle(reason: "memory_warning")
        CHECK("T5: Eviction skipped while inFlightSearches > 0 (still .ready on v1)",
              coordinator.state == .ready && coordinator.currentLeaseVersion == desc1.version)

        coordinator.handlePackDidChange()
        CHECK("T5: Pack change deferred while inFlightSearches > 0 (still on v1)",
              coordinator.currentLeaseVersion == desc1.version)

        await worker.releaseBlockedSearch()
        let answer2 = try await searchTask.value
        CHECK("T5: In-flight search completes cleanly", answer2 == "result:时间机器")
        await coordinator.waitForLifecycle()
        CHECK("T5: Deferred pack reload switches to v2 after search completes",
              coordinator.state == .ready && coordinator.currentLeaseVersion == desc2.version)
        CHECK("T5: Old v1 version dir is GC'd strictly after v1 worker unloaded & lease released",
              !FileManager.default.fileExists(atPath: verDir1.path))

        // 5. [C1-5] Mid-search `releaseTurn` when `enabled == false` MUST unload model & release lease once search exits!
        await worker.armBlockNextSearch()
        let cancelledSearchTask = Task {
            try await coordinator.performSearch(question: "中段取消", turnID: turnID, maxTokens: 512)
        }
        await worker.waitForSearchToEnter()
        coordinator.setEnabled(false)
        coordinator.releaseTurn(turnID)
        await coordinator.waitForLifecycle()
        // While search is still in-flight, model must NOT be unloaded yet.
        CHECK("T5 [C1-5]: While search still in-flight after disable+releaseTurn, state stays .ready",
              coordinator.state == .ready && coordinator.inFlightSearches == 1)

        await worker.releaseBlockedSearch()
        var threwCancellation = false
        do {
            _ = try await cancelledSearchTask.value
        } catch is CancellationError {
            threwCancellation = true
        }
        CHECK("T5 [C1-5]: Search whose turn was released mid-flight throws CancellationError", threwCancellation)
        await coordinator.waitForLifecycle()
        CHECK("T5 [C1-5]: Once in-flight search finishes with !needsResources, defer triggers unload -> .off & releases v2 lease",
              coordinator.state == .off &&
              coordinator.inFlightSearches == 0 &&
              !coordinator.isRetrievalAvailable &&
              store.activeLeaseCount(for: .rag, version: desc2.version) == 0)

        // 6. [B2] Removing the active RAG pack while enabled transitions back to isRetrievalAvailable=false.
        coordinator.setEnabled(true)
        await coordinator.waitForLifecycle()
        CHECK("T5 [B2]: Re-enabling with v2 installed restores isRetrievalAvailable=true",
              coordinator.state == .ready && coordinator.isRetrievalAvailable)
        try store.removeActivePack(kind: .rag)
        coordinator.handlePackDidChange()
        await coordinator.waitForLifecycle()
        CHECK("T5 [B2]: Removing active RAG pack flips isRetrievalAvailable=false & hasInstalledPack=false",
              !coordinator.isRetrievalAvailable && !coordinator.hasInstalledPack)
    }

    static func runVerifyCompiledModelTests() throws {
        print("[T6] MobileRAGResources.verifyCompiledModel fail-closed & exact file-set verification [C1-5]")
        let packDir = try makeTempDir("rag-verify-model")
        defer { try? FileManager.default.removeItem(at: packDir) }

        let modelDir = packDir.appendingPathComponent("E5SmallFP32.mlmodelc", isDirectory: true)
        let weightsDir = modelDir.appendingPathComponent("weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weightsDir, withIntermediateDirectories: true)

        let metaData = Data("{\"author\":\"test\"}".utf8)
        let weightData = Data("FAKE_FP32_WEIGHTS_123456".utf8)
        try metaData.write(to: modelDir.appendingPathComponent("metadata.json"))
        try weightData.write(to: weightsDir.appendingPathComponent("weight.bin"))

        func writeManifest(compiledModelFiles: [String: String]?) throws {
            var obj: [String: Any] = [
                "schema_version": 1,
                "compiled_model_name": "E5SmallFP32",
            ]
            if let compiledModelFiles {
                obj["compiled_model_files"] = compiledModelFiles
            }
            let bytes = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
            try bytes.write(to: packDir.appendingPathComponent("mobile-manifest.json"))
        }

        // 1. Valid exact file set passes!
        try writeManifest(compiledModelFiles: [
            "E5SmallFP32.mlmodelc/metadata.json": ragDigest(metaData),
            "E5SmallFP32.mlmodelc/weights/weight.bin": ragDigest(weightData),
        ])
        var validPassed = true
        do {
            try MobileRAGResources.verifyCompiledModel(folder: packDir)
        } catch {
            validPassed = false
        }
        CHECK("T6 [C1-5]: Valid exact compiled_model_files passes verifyCompiledModel", validPassed)

        // 2. Omitted weight.bin (manifest only lists metadata.json) MUST fail!
        try writeManifest(compiledModelFiles: [
            "E5SmallFP32.mlmodelc/metadata.json": ragDigest(metaData),
        ])
        var omittedRejected = false
        do {
            try MobileRAGResources.verifyCompiledModel(folder: packDir)
        } catch {
            omittedRejected = true
        }
        CHECK("T6 [C1-5]: Omitted weights/weight.bin inside .mlmodelc is rejected", omittedRejected)

        // 3. Tampered extra file inside .mlmodelc MUST fail!
        try Data("TAMPER".utf8).write(to: modelDir.appendingPathComponent("extra.bin"))
        try writeManifest(compiledModelFiles: [
            "E5SmallFP32.mlmodelc/metadata.json": ragDigest(metaData),
            "E5SmallFP32.mlmodelc/weights/weight.bin": ragDigest(weightData),
        ])
        var extraRejected = false
        do {
            try MobileRAGResources.verifyCompiledModel(folder: packDir)
        } catch {
            extraRejected = true
        }
        CHECK("T6 [C1-5]: Extra unlisted file inside .mlmodelc is rejected", extraRejected)
        try FileManager.default.removeItem(at: modelDir.appendingPathComponent("extra.bin"))

        // 4. Missing/empty compiled_model_files when .mlmodelc exists MUST fail closed!
        try writeManifest(compiledModelFiles: nil)
        var missingManifestKeyRejected = false
        do {
            try MobileRAGResources.verifyCompiledModel(folder: packDir)
        } catch {
            missingManifestKeyRejected = true
        }
        CHECK("T6 [C1-5]: Missing compiled_model_files when .mlmodelc exists fails closed", missingManifestKeyRejected)
    }
}
"""#

let tmpSwift = FileManager.default.temporaryDirectory
    .appendingPathComponent("amadeus_stage_c1_tests_\(ProcessInfo.processInfo.processIdentifier).swift")
let tmpBin = FileManager.default.temporaryDirectory
    .appendingPathComponent("amadeus_stage_c1_tests_\(ProcessInfo.processInfo.processIdentifier)")
defer {
    try? FileManager.default.removeItem(at: tmpSwift)
    try? FileManager.default.removeItem(at: tmpBin)
}

try harness.write(to: tmpSwift, atomically: true, encoding: .utf8)

let compile = Process()
compile.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
compile.arguments = ["-swift-version", "6", "-parse-as-library", tmpSwift.path, "-o", tmpBin.path]
let compileErr = Pipe()
compile.standardError = compileErr
try compile.run()
compile.waitUntilExit()

if compile.terminationStatus != 0 {
    let errText = String(data: compileErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    print("❌ Failed to compile Stage C1 standalone harness:\n\(errText)")
    exit(1)
}

let run = Process()
run.executableURL = tmpBin
try run.run()
run.waitUntilExit()

var staticPassed = 0
var staticFailed = 0
func staticCheck(_ name: String, _ cond: Bool) {
    if cond {
        staticPassed += 1
    } else {
        staticFailed += 1
        print("❌ STATIC FAIL: \(name)")
    }
}

// Static contract checks for Stage C1, #42 audit fixes, and C1-1..C1-5 fixes:
staticCheck("D1: Info.plist does NOT contain UIFileSharingEnabled or LSSupportsOpeningDocumentsInPlace",
            !infoPlistSrc.contains("UIFileSharingEnabled") && !infoPlistSrc.contains("LSSupportsOpeningDocumentsInPlace"))
staticCheck("D3: project.pbxproj pins gsv-apple with upToNextMinorVersion (0.1.0)",
            pbxprojSrc.contains("kind = upToNextMinorVersion;"))
staticCheck("C1 pbxproj: AmadeusRAG and E5SmallFP32.mlpackage removed from project.pbxproj",
            !pbxprojSrc.contains("AmadeusRAG") && !pbxprojSrc.contains("E5SmallFP32.mlpackage"))
staticCheck("C1 pbxproj: WebResources points to Resources/WebResources (not legacy AmadeusPrototype)",
            pbxprojSrc.contains("path = Resources/WebResources;") && !pbxprojSrc.contains("AmadeusPrototype/WebResources"))
staticCheck("C1 pbxproj: AmadeusPackStore.swift added to project.pbxproj",
            pbxprojSrc.contains("AmadeusPackStore.swift in Sources"))
staticCheck("C1-1: AmadeusPackCenter.importPack calls startAccessingSecurityScopedResource synchronously before Task",
            packStoreSrc.contains("let outerScoped = url.startAccessingSecurityScopedResource()") &&
            packStoreSrc.contains("url.stopAccessingSecurityScopedResource()"))
staticCheck("C1-1: bgBox.set(taskID) runs atomically inside MainActor.run",
            packStoreSrc.contains("bgBox.set(taskID)") &&
            !packStoreSrc.contains("let taskID = await MainActor.run"))
staticCheck("C1-1: validateVoicePack guards manifest.family.id == .gsvVITS",
            packStoreSrc.contains("manifest.family.id == .gsvVITS"))
staticCheck("C1-1: Settings sections surface .fileImporter failures via recordPickerError",
            amadeusSettingsSrc.contains("packs.recordPickerError(kind: kind, error: error)") &&
            ragSettingsSrc.contains("packs.recordPickerError(kind: .rag, error: error)"))
staticCheck("C1-3: AmadeusSpeechService drains previousWorker BEFORE launching loadAndValidateBundleOffMainActor",
            {
                guard let drainPos = speechServiceSrc.range(of: "if let previousWorker = self.worker")?.lowerBound,
                      let loadPos = speechServiceSrc.range(of: "try await Self.loadAndValidateBundleOffMainActor(bundleURL: bundleURL)")?.lowerBound else {
                    return false
                }
                return drainPos < loadPos
            }())
staticCheck("G3/C1-5: MobileRAGResources.verifyCompiledModel checks exact diskFiles == manifestKeys set equality",
            mobileRagSrc.contains("Missing or empty compiled_model_files manifest") &&
            mobileRagSrc.contains("if diskFiles != manifestKeys"))
staticCheck("G6: AmadeusSpeechService handleMemoryWarning evicts softBuckets when foreground idle",
            speechServiceSrc.contains("else if !isBusy") && speechServiceSrc.contains("evictIdleCaches(level: .softBuckets(releaseKVState: true))"))
staticCheck("C1 Hop 0->1: AmadeusSpeechService submitPerformance requests RAG idle eviction below 600 MiB",
            speechServiceSrc.contains("600 * 1024 * 1024") && speechServiceSrc.contains("requestIdleEvictionIfNeeded(reason: \"tts_headroom\")"))
staticCheck("C1 Opaque WebView: Live2DWebView sets isOpaque = true and #131313 stageBackgroundColor",
            webViewSrc.contains("isOpaque = true") && webViewSrc.contains("19.0 / 255.0"))
staticCheck("P0 HTTP200: LocalWebResources serves HTTPURLResponse 200 via makeHTTPResponse",
            localWebSrc.contains("LocalWebResourceResolver.makeHTTPResponse(url: url, payload: payload)") &&
            localWebSrc.contains("statusCode: 200") &&
            localWebSrc.contains("\"Cache-Control\": \"no-store\""))
staticCheck("P1 Reload Policy: Live2DController.loadScene uses .reloadIgnoringLocalCacheData",
            controllerSrc.contains("URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)"))
staticCheck("P1 Loop-Breaker & Reattach Guard: Live2DWebView.updateUIView gates on currentHost !== uiView and != webProcessTerminatedLoopError",
            webViewSrc.contains("controller.currentHost !== uiView") &&
            webViewSrc.contains("controller.lastError != Live2DController.webProcessTerminatedLoopError"))

// Verify src/ios/Resources/WebResources contains zero forbidden assets.
let webResDir = iosRoot.appendingPathComponent("Resources/WebResources")
let webResItems = (FileManager.default.enumerator(atPath: webResDir.path)?.allObjects as? [String]) ?? []
staticCheck("C1 Bare WebResources: index.html present and zero local/, Cubism Core, or .moc3",
            webResItems.contains("index.html") &&
            !webResItems.contains(where: { $0.contains("live2dcubismcore.min.js") || $0.hasSuffix(".moc3") || $0.hasPrefix("local") }))

print("=== Stage C1 Static Checks: \(staticPassed) passed, \(staticFailed) failed ===")
if run.terminationStatus != 0 || staticFailed > 0 {
    exit(1)
}
exit(0)
