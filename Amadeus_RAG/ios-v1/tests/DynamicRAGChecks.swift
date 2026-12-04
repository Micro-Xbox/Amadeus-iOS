import Foundation

/// Exercises the production service and VM extension; Host.swift supplies only the app shell.
@main
@MainActor
struct DynamicRAGChecks {
    static var checks: [String] = []

    static func check(_ condition: Bool, _ name: String) throws {
        guard condition else { throw NSError(domain: "DynamicRAGChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: name]) }
        checks.append(name)
    }

    static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "DynamicRAGChecks", code: 2, userInfo: [NSLocalizedDescriptionKey: "Timed out"])
    }

    static func rejected(_ vm: AIChatViewModel, _ arguments: [String: Any]) async -> Bool {
        do { _ = try await vm.executeRAGSearch(arguments: arguments); return false }
        catch { return true }
    }

    static func nextTurn(_ vm: AIChatViewModel) {
        vm.messages.append(HostMessage())
        vm.beginRAGTurn(chatMessageID: vm.messages.last?.id)
        vm.prepareRAGForCurrentTurn()
    }

    static func main() async throws {
        let service = CharacterRAGService.shared
        service.setEnabled(false)
        service.startIfNeeded()
        try await waitUntil { service.state == .off }
        let vm = AIChatViewModel()
        vm.prepareRAGForCurrentTurn()
        var tools = [AgentToolDefinition(name: "other", description: "", parameters: [:], required: [])]
        vm.updateRAGTool(in: &tools)
        try check(tools.map(\.name) == ["other"], "disabled turn omits descriptor and preserves other tools")
        try check(vm.ragSystemFragment.isEmpty, "disabled turn omits RAG instructions")
        try check(await rejected(vm, ["query": "助手"]), "disabled turn rejects unadvertised calls")
        service.setEnabled(true)
        vm.updateRAGTool(in: &tools)
        try check(!vm.ragEnabledForTurn && tools.count == 1, "enabling mid-turn applies only next turn")
        nextTurn(vm)
        vm.updateRAGTool(in: &tools)
        vm.updateRAGTool(in: &tools)
        vm.prepareRAGForCurrentTurn()
        try check(tools.filter { $0.name == RAGTool.name }.count == 1, "enabled turn registers exactly one descriptor")
        try check(service.activeTurnCount == 1, "repeated preparation retains one resource owner")
        let definition = RAGTool.definition
        try check(definition.required == ["query"] && definition.parameters["tool_title"] == nil, "schema requires query and no generated title")
        try check(vm.ragSystemFragment.contains("先调用") && vm.ragSystemFragment.contains("原作里的我不知道这件事"), "system policy includes retrieval and branch knowledge boundaries")
        try await waitUntil { service.state == .ready || service.state == .failed }
        try check(service.state == .ready, "resource bundle and model load successfully")
        try check(service.lastRetrievalText == nil, "preparing a turn performs no user retrieval")
        for args: [String: Any] in [[:], ["query": "  \n"], ["query": 17], ["query": NSNull()]] {
            try check(await rejected(vm, args), "invalid query rejected: \(String(describing: args))")
        }
        let helper = AIChatViewModel()
        helper.helperConfig = true
        helper.beginRAGTurn(chatMessageID: helper.messages.last?.id)
        helper.prepareRAGForCurrentTurn()
        try check(!helper.ragEnabledForTurn && service.activeTurnCount == 1, "helper cannot inherit RAG or retain model")

        #if FAKE_BACKEND
        let search = Task { try await vm.executeRAGSearch(arguments: ["query": "BLOCK"]) }
        try await waitUntil { PauseGate.shared.started.wait(timeout: .now()) == .success }
        service.setEnabled(false)
        try check(service.state == .ready && service.activeTurnCount == 1, "switch off during inference keeps model loaded")
        PauseGate.shared.finish.signal()
        #else
        let search = Task { try await vm.executeRAGSearch(arguments: ["query": "NULLPO"]) }
        await Task.yield()
        service.setEnabled(false)
        #endif
        let output = try await search.value
        try check(output.contains("<amadeus-rag-context>"), "in-flight call returns context after switch off")
        #if !FAKE_BACKEND
        try check(output.contains("NULLPO") && output.contains("不是已定位的VN逐字引文"), "native NULLPO result retains user-source boundary")
        try check(BPETokenizer.shared.countTokens(output) <= 2_000, "native tool output fits actual App BPE budget")
        #endif
        try check(service.lastRetrievalText != nil, "retrieval records local timing and reference count")
        vm.updateRAGTool(in: &tools)
        try check(tools.contains { $0.name == RAGTool.name }, "current turn descriptor survives switch off")
        let secondOutput = try await vm.executeRAGSearch(arguments: ["query": "@channeler"])
        try check(secondOutput.contains("<amadeus-rag-context>"), "current turn can call again while global switch is off")
        #if !FAKE_BACKEND
        try check(secondOutput.contains("整个称呼"), "native channeler result preserves Chris nickname boundary")
        #endif
        let other = AIChatViewModel()
        other.prepareRAGForCurrentTurn()
        var otherTools: [AgentToolDefinition] = []
        other.updateRAGTool(in: &otherTools)
        try check(otherTools.isEmpty && other.ragSystemFragment.isEmpty, "new turn after switch off has no descriptor or RAG instructions")
        try check(await rejected(other, ["query": "助手"]), "new disabled turn cannot use another chat's loaded model")
        service.setEnabled(true)
        nextTurn(other)
        try check(service.activeTurnCount == 2, "two enabled chats share two turn owners")
        service.setEnabled(false)
        vm.endRAGTurn()
        try check(service.activeTurnCount == 1 && service.state == .ready, "ending one chat cannot unload resources owned by another")
        other.endRAGTurn()
        try await waitUntil { service.state == .off }
        try check(service.activeTurnCount == 0, "last turn releases disabled model")
        try check(await rejected(vm, ["query": "助手"]), "ended turn cannot reuse stale resource ownership")

        service.setEnabled(true)
        nextTurn(vm)
        try await waitUntil { service.state == .ready || service.state == .failed }
        #if FAKE_BACKEND
        let cancelled = Task { try await vm.executeRAGSearch(arguments: ["query": "BLOCK"]) }
        try await waitUntil { PauseGate.shared.started.wait(timeout: .now()) == .success }
        cancelled.cancel()
        PauseGate.shared.finish.signal()
        #else
        let cancelled = Task { try await vm.executeRAGSearch(arguments: ["query": "助手"]) }
        cancelled.cancel()
        #endif
        do {
            _ = try await cancelled.value
            try check(false, "cancelled tool must not deliver a normal result")
        } catch is CancellationError {
            try check(true, "user cancellation suppresses tool result")
        }
        service.setEnabled(false)
        vm.endRAGTurn()
        try await waitUntil { service.state == .off }
        try check(service.activeTurnCount == 0, "cancelled turn releases resource ownership")
        nextTurn(vm)
        vm.updateRAGTool(in: &tools)
        try check(!tools.contains { $0.name == RAGTool.name }, "queued/replaced turn refresh removes stale descriptor")

        service.setEnabled(true)
        service.setEnabled(false)
        service.setEnabled(true)
        service.setEnabled(false)
        try await waitUntil { service.state == .off }
        await Task.yield()
        try check(!service.enabled && service.activeTurnCount == 0, "rapid switch changes settle off without leaked owners")

        #if !FAKE_BACKEND
        let modelLink = Bundle.main.resourceURL!.appendingPathComponent("E5SmallFP32.mlmodelc")
        try FileManager.default.removeItem(at: modelLink) // only this test app's symlink
        service.setEnabled(true)
        nextTurn(vm)
        try await waitUntil { service.state == .failed || service.state == .ready }
        try check(service.state == .failed, "missing model becomes failed state rather than a crash")
        try check(await rejected(vm, ["query": "助手"]), "failed model load returns tool error rather than fabricated context")
        service.setEnabled(false)
        vm.endRAGTurn()
        try await waitUntil { service.state == .off }
        #endif
        let report: [String: Any] = ["checks": checks, "cloud_calls": 0]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
    }
}
