import Combine
import Foundation
#if canImport(UIKit)
import UIKit
#endif

// BEGIN CharacterRAGLifecycleCore

/// Lifecycle states for the local Character RAG runtime.
enum CharacterRAGState: Equatable, Sendable {
    case off
    case loading
    case ready
    case standby
    case failed
}

/// Resolved RAG pack source with an optional `PackLease` pinning the active version directory.
struct CharacterRAGPackSource: Sendable {
    let resourcesURL: URL
    let fallbackModelURL: URL?
    let lease: PackLease?
}

/// Prepared pack metadata returned by a RAG worker after loading & warming up the model.
struct CharacterRAGPreparedInfo: Sendable, Equatable {
    let chunkCount: Int
    let packVariant: String
}

/// Abstract worker interface shared between production `CharacterRAGWorker` and standalone tests.
protocol CharacterRAGLifecycleWorker: Sendable {
    associatedtype SearchOutput: Sendable
    func prepare(resourcesURL: URL, fallbackModelURL: URL?) async throws -> CharacterRAGPreparedInfo
    func unload() async
    func search(_ question: String, maxTokens: Int) async throws -> SearchOutput
}

/// Error emitted by the lifecycle coordinator before delegating to the search worker.
enum CharacterRAGLifecycleError: LocalizedError, Sendable {
    case turnEnded
    case notReady(String)
    case missingPack

    var errorDescription: String? {
        switch self {
        case .turnEnded:
            return "本轮 RAG 使用权已结束"
        case .notReady(let reason):
            return reason
        case .missingPack:
            return "未导入 RAG 知识包（当前对话不注入检索工具）"
        }
    }
}

/// Serialized `@MainActor` lifecycle state machine managing RAG pack loading, `.standby` eviction,
/// `inFlightSearches` protection, transparent standby reload, and strict lease-after-unload ordering.
@MainActor
final class CharacterRAGLifecycleCoordinator<Worker: CharacterRAGLifecycleWorker> {
    var enabled: Bool {
        didSet { onStateChange?() }
    }
    private(set) var state: CharacterRAGState = .off {
        didSet { onStateChange?() }
    }
    private(set) var statusText: String = "未加载" {
        didSet { onStateChange?() }
    }
    private(set) var activeTurnCount: Int = 0 {
        didSet { onStateChange?() }
    }
    private(set) var inFlightSearches: Int = 0
    private(set) var activePackVariant: String?

    var onStateChange: (() -> Void)?
    var onLogInfo: ((String) -> Void)?
    var onLogError: ((String) -> Void)?

    private var turns: Set<UUID> = []
    private let worker: Worker
    private let resolvePackSource: @Sendable () -> CharacterRAGPackSource?
    private let hasInstalledPackOnDisk: @Sendable () -> Bool
    private var activePackLease: PackLease?
    private var lifecycleTask: Task<Void, Never>?
    private var pendingPackReload = false

    init(
        enabled: Bool,
        worker: Worker,
        resolvePackSource: @escaping @Sendable () -> CharacterRAGPackSource?,
        hasInstalledPackOnDisk: (@Sendable () -> Bool)? = nil
    ) {
        self.enabled = enabled
        self.worker = worker
        self.resolvePackSource = resolvePackSource
        self.hasInstalledPackOnDisk = hasInstalledPackOnDisk ?? {
            guard let src = resolvePackSource() else { return false }
            src.lease?.release()
            return true
        }
    }

    var needsResources: Bool {
        enabled || !turns.isEmpty
    }

    /// True ONLY when RAG is enabled AND an installed pack is ready, standby, or actively loading.
    /// Strictly `false` when disabled, missing a pack, or after a load failure so `search_vn_knowledge`
    /// is never injected into LLM turns without a working local RAG pack.
    var isRetrievalAvailable: Bool {
        guard enabled else { return false }
        switch state {
        case .ready:
            return true
        case .standby, .loading, .off:
            return hasInstalledPackOnDisk()
        case .failed:
            return false
        }
    }

    var hasInstalledPack: Bool {
        hasInstalledPackOnDisk()
    }

    var currentLeaseVersion: String? {
        activePackLease?.version
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        reconcileResources(forceReload: false)
    }

    func retainTurn(_ id: UUID) {
        guard turns.insert(id).inserted else { return }
        activeTurnCount = turns.count
        reconcileResources(forceReload: false)
    }

    func releaseTurn(_ id: UUID) {
        guard turns.remove(id) != nil else { return }
        activeTurnCount = turns.count
        if !enabled {
            reconcileResources(forceReload: false)
        }
    }

    func handlePackDidChange() {
        if inFlightSearches > 0 {
            pendingPackReload = true
            return
        }
        reconcileResources(forceReload: true)
    }

    func requestIdleEvictionIfNeeded(reason: String) {
        let previous = lifecycleTask
        lifecycleTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.performIdleEviction(reason: reason)
        }
    }

    func evictModelIfIdle(reason: String) async {
        requestIdleEvictionIfNeeded(reason: reason)
        await lifecycleTask?.value
    }

    func reconcileResources(forceReload: Bool = false) {
        if !enabled && !turns.isEmpty {
            statusText = "已关闭；当前轮次仍可检索，结束后释放模型"
        }
        let previous = lifecycleTask
        lifecycleTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.runReconcileStep(forceReload: forceReload)
        }
    }

    func waitForLifecycle() async {
        await lifecycleTask?.value
    }

    /// Execute a search guarded by turn ownership, transparent `.standby` reload, and `inFlightSearches`.
    func performSearch(
        question: String,
        turnID: UUID,
        maxTokens: Int
    ) async throws -> Worker.SearchOutput {
        guard turns.contains(turnID) else {
            throw CharacterRAGLifecycleError.turnEnded
        }

        while true {
            if let task = lifecycleTask {
                await task.value
            }
            try Task.checkCancellation()
            guard turns.contains(turnID) else {
                throw CancellationError()
            }
            if state == .ready {
                break
            }
            if state == .standby || (state == .off && needsResources) {
                reconcileResources(forceReload: false)
                continue
            }
            throw CharacterRAGLifecycleError.notReady(statusText)
        }

        // No suspension point between `state == .ready` and incrementing `inFlightSearches`.
        inFlightSearches += 1
        defer {
            inFlightSearches -= 1
            if inFlightSearches == 0 {
                if pendingPackReload {
                    pendingPackReload = false
                    reconcileResources(forceReload: true)
                } else if !needsResources {
                    reconcileResources(forceReload: false)
                }
            }
        }

        let output = try await worker.search(question, maxTokens: maxTokens)
        try Task.checkCancellation()
        guard turns.contains(turnID) else {
            throw CancellationError()
        }
        return output
    }

    // MARK: - Internal Serialized Operations

    private func unloadWorkerAndReleaseLease() async {
        await worker.unload()
        let oldLease = activePackLease
        activePackLease = nil
        activePackVariant = nil
        oldLease?.release()
    }

    private func performIdleEviction(reason: String) async {
        guard inFlightSearches == 0 else {
            onLogInfo?("RAG skip eviction reason=\(reason) inFlightSearches=\(inFlightSearches)")
            return
        }
        guard state == .ready || activePackLease != nil else {
            if !needsResources && state != .off {
                state = .off
                statusText = "已关闭"
            }
            return
        }

        await unloadWorkerAndReleaseLease()

        if needsResources {
            state = .standby
            statusText = "待机（已释放内存，下次检索自动重载）"
            onLogInfo?("RAG evicted to standby reason=\(reason)")
        } else {
            state = .off
            statusText = "已关闭"
            onLogInfo?("RAG evicted to off reason=\(reason)")
        }
    }

    private func runReconcileStep(forceReload: Bool) async {
        guard needsResources else {
            guard inFlightSearches == 0 else { return }
            await unloadWorkerAndReleaseLease()
            state = .off
            statusText = "已关闭"
            return
        }

        if state == .ready && !forceReload {
            if enabled {
                if let variant = activePackVariant {
                    statusText = "已就绪 · \(variant) · 本地工具检索"
                } else {
                    statusText = "已就绪 · 本地工具检索"
                }
            }
            return
        }

        if forceReload {
            guard inFlightSearches == 0 else {
                pendingPackReload = true
                return
            }
            await unloadWorkerAndReleaseLease()
        }

        state = .loading
        statusText = "正在加载本地 E5 FP32 模型…"
        let start = Date()

        guard let source = resolvePackSource() else {
            await unloadWorkerAndReleaseLease()
            state = .failed
            statusText = CharacterRAGLifecycleError.missingPack.localizedDescription
            onLogError?("RAG load failed: no pack installed")
            return
        }

        do {
            let info = try await worker.prepare(
                resourcesURL: source.resourcesURL,
                fallbackModelURL: source.fallbackModelURL
            )

            // Guard against disable arriving while `prepare` was running off-MainActor.
            guard needsResources else {
                await worker.unload()
                source.lease?.release()
                state = .off
                statusText = "已关闭"
                return
            }

            let previousLease = activePackLease
            activePackLease = source.lease
            activePackVariant = info.packVariant
            previousLease?.release()

            let ms = Date().timeIntervalSince(start) * 1_000
            state = .ready
            statusText = enabled
                ? "已就绪 · \(info.chunkCount) 条片段 · 加载 \(Int(ms)) ms"
                : "已关闭；当前轮次结束后释放模型"
            onLogInfo?(
                "RAG ready variant=\(info.packVariant) chunks=\(info.chunkCount) load_ms=\(Int(ms)) compute=CPU_ONLY precision=FP32"
            )
        } catch {
            await worker.unload()
            source.lease?.release()
            if error is CancellationError {
                state = needsResources ? .standby : .off
                statusText = needsResources ? "待机（已取消加载，下次检索自动重载）" : "已关闭"
            } else {
                state = .failed
                statusText = "加载失败：\(error.localizedDescription)"
                onLogError?("RAG load failed: \(error)")
            }
        }
    }
}

// END CharacterRAGLifecycleCore

private let ragLog = AppLogger(category: "CharacterRAG")

private struct CharacterRAGSearchOutput: Sendable {
    let context: RAGContext
    let inputTokens: Int
    let elapsedMs: Double
}

/// 单个 actor 拥有分词器、模型和检索器。多个聊天共享它，耗时工作不占主线程。
private actor CharacterRAGWorker: CharacterRAGLifecycleWorker {
    private var encoder: E5QueryEncoder?
    private var retriever: RAGRetriever?
    private var loadedResourcesPath: String?
    private var loadedPackVariant: String = "full"

    func prepare(resourcesURL: URL, fallbackModelURL: URL?) async throws -> CharacterRAGPreparedInfo {
        let canonical = AmadeusPackStore.canonicalPath(for: resourcesURL)
        if let retriever, loadedResourcesPath == canonical {
            return CharacterRAGPreparedInfo(
                chunkCount: retriever.resources.chunks.count,
                packVariant: loadedPackVariant
            )
        }

        try Task.checkCancellation()
        let mobile = try MobileRAGResources(folder: resourcesURL)
        let retriever = RAGRetriever(resources: mobile.resources)

        try Task.checkCancellation()
        guard let modelURL = mobile.embeddedCompiledModelURL ?? fallbackModelURL else {
            throw RAGError.invalid("RAG 知识包缺少预编译模型 \(mobile.compiledModelName).mlmodelc，请在设置中导入完整知识包")
        }
        let encoder = try E5QueryEncoder(
            tokenizerFolder: mobile.tokenizerFolder,
            compiledModel: modelURL,
            revision: mobile.revision
        )

        try Task.checkCancellation()
        // 完成一次实际预测，提前发现模型 I/O 或数值异常；不计作用户检索。
        _ = try retriever.denseScores(encoder.encode(question: "助手").vector)
        try Task.checkCancellation()

        self.encoder = encoder
        self.retriever = retriever
        self.loadedResourcesPath = canonical
        self.loadedPackVariant = mobile.packVariant
        return CharacterRAGPreparedInfo(
            chunkCount: mobile.resources.chunks.count,
            packVariant: mobile.packVariant
        )
    }

    func unload() async {
        encoder = nil
        retriever = nil
        loadedResourcesPath = nil
    }

    func search(_ question: String, maxTokens: Int) async throws -> CharacterRAGSearchOutput {
        try Task.checkCancellation()
        guard let encoder, let retriever else {
            throw RAGError.invalid("本地RAG模型尚未就绪")
        }
        let start = Date()
        let encoded = try encoder.encode(question: question)
        try Task.checkCancellation()
        let result = try retriever.search(question, vector: encoded.vector)
        let context = try RAGContextBuilder.build(
            result,
            version: retriever.resources.manifestHash,
            maxTokens: maxTokens,
            countTokens: BPETokenizer.shared.countTokens
        )
        try Task.checkCancellation()
        return CharacterRAGSearchOutput(
            context: context,
            inputTokens: encoded.ids.count,
            elapsedMs: Date().timeIntervalSince(start) * 1_000
        )
    }
}

@MainActor
final class CharacterRAGService: ObservableObject {
    static let shared = CharacterRAGService()
    static let preferenceKey = "rag.amadeus.enabled"

    typealias State = CharacterRAGState

    @Published private(set) var enabled: Bool
    @Published private(set) var state: State = .off
    @Published private(set) var statusText = "未加载"
    @Published private(set) var isRAGRetrievalAvailable = false
    @Published private(set) var hasInstalledPack = false
    @Published private(set) var lastRetrievalText: String?
    @Published private(set) var activeTurnCount = 0

    private let coordinator: CharacterRAGLifecycleCoordinator<CharacterRAGWorker>
    private var cancellables: Set<AnyCancellable> = []
    private var started = false
    private var observersRegistered = false

    private init() {
        let initialEnabled = UserDefaults.standard.bool(forKey: Self.preferenceKey)
        self.enabled = initialEnabled
        self.coordinator = CharacterRAGLifecycleCoordinator(
            enabled: initialEnabled,
            worker: CharacterRAGWorker(),
            resolvePackSource: { Self.resolvePackSource() },
            hasInstalledPackOnDisk: { Self.hasInstalledRAGPackOnDisk() }
        )
        coordinator.onStateChange = { [weak self] in
            self?.syncPublishedState()
        }
        coordinator.onLogInfo = { msg in
            ragLog.info(msg)
        }
        coordinator.onLogError = { msg in
            ragLog.error(msg)
        }
        syncPublishedState()
    }

    private func syncPublishedState() {
        enabled = coordinator.enabled
        state = coordinator.state
        statusText = coordinator.statusText
        activeTurnCount = coordinator.activeTurnCount
        hasInstalledPack = coordinator.hasInstalledPack
        isRAGRetrievalAvailable = coordinator.isRetrievalAvailable
        if state == .off {
            lastRetrievalText = nil
        }
    }

    func startIfNeeded() {
        registerObserversIfNeeded()
        guard !started else { return }
        started = true
        if enabled {
            coordinator.reconcileResources(forceReload: false)
        }
    }

    func setEnabled(_ value: Bool) {
        registerObserversIfNeeded()
        UserDefaults.standard.set(value, forKey: Self.preferenceKey)
        coordinator.setEnabled(value)
    }

    /// An enabled turn owns the resources until its tool loop exits, even after the switch is off.
    func retainTurn(_ id: UUID) {
        registerObserversIfNeeded()
        coordinator.retainTurn(id)
    }

    func releaseTurn(_ id: UUID) {
        coordinator.releaseTurn(id)
    }

    /// Release the Core ML E5 model to `.standby` (or `.off` if unused) when idle (`inFlightSearches == 0`).
    func evictModelIfIdle(reason: String) async {
        await coordinator.evictModelIfIdle(reason: reason)
    }

    /// Fire-and-forget serialized idle eviction (used by memory warnings, backgrounding, and TTS headroom shaving).
    func requestIdleEvictionIfNeeded(reason: String) {
        coordinator.requestIdleEvictionIfNeeded(reason: reason)
    }

    func context(for question: String, turnID: UUID, maxTokens: Int) async throws -> RAGContext {
        do {
            let output = try await coordinator.performSearch(
                question: question,
                turnID: turnID,
                maxTokens: maxTokens
            )
            lastRetrievalText = "最近检索 \(Int(output.elapsedMs)) ms · 输入 \(output.inputTokens) tokens · 参考 \(output.context.includedIDs.count) 条"
            ragLog.info(
                "RAG search query_tokens=\(output.inputTokens) elapsed_ms=\(Int(output.elapsedMs)) context_tokens=\(output.context.tokenCount) omitted=\(output.context.omittedUnits) ids=\(output.context.includedIDs.joined(separator: ","))"
            )
            return output.context
        } catch let lifecycleError as CharacterRAGLifecycleError {
            throw RAGError.invalid(lifecycleError.localizedDescription)
        } catch {
            if !(error is CancellationError) {
                lastRetrievalText = "本次检索失败：\(error)"
                ragLog.error("RAG search failed: \(error)")
            }
            throw error
        }
    }

    // MARK: - Pack Resolution & System Observers

    nonisolated private static func hasInstalledRAGPackOnDisk() -> Bool {
        if AmadeusPackStore.shared.activeDescriptor(for: .rag) != nil {
            return true
        }
        let fm = FileManager.default
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let manifest = docs
                .appendingPathComponent("AmadeusRAG", isDirectory: true)
                .appendingPathComponent("mobile-manifest.json", isDirectory: false)
            if fm.fileExists(atPath: manifest.path) {
                return true
            }
        }
        return Bundle.main.url(forResource: "AmadeusRAG", withExtension: nil) != nil
    }

    nonisolated private static func resolvePackSource() -> CharacterRAGPackSource? {
        let fallbackModel = Bundle.main.url(forResource: "E5SmallFP32", withExtension: "mlmodelc")
        if let lease = AmadeusPackStore.shared.acquireActiveLease(for: .rag) {
            return CharacterRAGPackSource(
                resourcesURL: lease.rootURL,
                fallbackModelURL: fallbackModel,
                lease: lease
            )
        }
        let fm = FileManager.default
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let docsRAG = docs.appendingPathComponent("AmadeusRAG", isDirectory: true)
            let manifest = docsRAG.appendingPathComponent("mobile-manifest.json", isDirectory: false)
            if fm.fileExists(atPath: manifest.path) {
                return CharacterRAGPackSource(
                    resourcesURL: docsRAG,
                    fallbackModelURL: fallbackModel,
                    lease: nil
                )
            }
        }
        if let bundled = Bundle.main.url(forResource: "AmadeusRAG", withExtension: nil) {
            return CharacterRAGPackSource(
                resourcesURL: bundled,
                fallbackModelURL: fallbackModel,
                lease: nil
            )
        }
        return nil
    }

    private func registerObserversIfNeeded() {
        guard !observersRegistered else { return }
        observersRegistered = true
        let nc = NotificationCenter.default

        nc.publisher(for: AmadeusPackStore.packDidChangeNotification)
            .sink { [weak self] note in
                guard (note.userInfo?[AmadeusPackStore.packKindUserInfoKey] as? String) == AmadeusPackKind.rag.rawValue else {
                    return
                }
                Task { @MainActor [weak self] in
                    self?.coordinator.handlePackDidChange()
                }
            }
            .store(in: &cancellables)

        #if canImport(UIKit)
        nc.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestIdleEvictionIfNeeded(reason: "memory_warning")
                }
            }
            .store(in: &cancellables)

        nc.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestIdleEvictionIfNeeded(reason: "app_background")
                }
            }
            .store(in: &cancellables)
        #endif
    }
}
