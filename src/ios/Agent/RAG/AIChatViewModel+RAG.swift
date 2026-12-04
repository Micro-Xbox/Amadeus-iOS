import Foundation

enum RAGTool {
    static let name = "search_vn_knowledge"
    static let title = "RAG 记忆检索"
    static var definition: AgentToolDefinition {
        AgentToolDefinition(
            name: name,
            description: "Search the local, curated Steins;Gate VN knowledge for Kurisu's experiences, relationships, dialogue reactions, nicknames and story settings. Before answering specific VN facts or quoting original dialogue, search rather than relying on model memory. Ordinary conversation does not require this tool. Results include source references and knowledge boundaries; nearest matches may be irrelevant. An unavailable or unsupported result is not verification. This is read-only local retrieval, separate from the user's personal memory files.",
            parameters: ["query": AgentToolParam(type: .string, description: "A focused, self-contained question about the VN. Resolve pronouns using the conversation. Preserve names, nicknames and Japanese/English meme spellings when relevant. Keep it short; the local encoder accepts at most 512 tokens including its query prefix.")],
            required: ["query"], propertyOrdering: ["query"]
        )
    }
}

struct RAGTurnState {
    let id = UUID()
    let sessionID: String?
    let chatMessageID: UUID?
    let enabled: Bool
}

extension AIChatViewModel {
    func beginRAGTurn(chatMessageID: UUID?) {
        endRAGTurn()
        CharacterRAGService.shared.startIfNeeded()
        ragTurn = RAGTurnState(
            sessionID: sessionId,
            chatMessageID: chatMessageID,
            enabled: helperConfig == nil && CharacterRAGService.shared.isRAGRetrievalAvailable
        )
    }

    /// Snapshot once per real user turn. Provider retries and tool iterations reuse it.
    func prepareRAGForCurrentTurn() {
        guard helperConfig == nil else { return }
        let user = messages.last { $0.role == .user && !$0.isQueued }
        if ragTurn == nil || ragTurn?.sessionID != sessionId || ragTurn?.chatMessageID != user?.id {
            beginRAGTurn(chatMessageID: user?.id)
        }
        retainRAGForCurrentTurn()
    }

    func retainRAGForCurrentTurn() {
        if helperConfig == nil, let turn = ragTurn, turn.enabled {
            CharacterRAGService.shared.retainTurn(turn.id)
        }
    }

    func endRAGTurn() {
        if let turn = ragTurn { CharacterRAGService.shared.releaseTurn(turn.id) }
    }

    var ragEnabledForTurn: Bool {
        helperConfig == nil && ragTurn?.sessionID == sessionId && ragTurn?.enabled == true
    }

    /// A queued user message can start a new turn inside the existing agent loop.
    func updateRAGTool(in tools: inout [AgentToolDefinition]) {
        tools.removeAll { $0.name == RAGTool.name }
        if ragEnabledForTurn { tools.append(RAGTool.definition) }
    }

    func executeRAGSearch(arguments: [String: Any]) async throws -> String {
        guard ragEnabledForTurn, let turn = ragTurn else {
            throw RAGError.invalid("本轮未启用 RAG，不能声称已查证原作。")
        }
        guard let query = arguments["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RAGError.invalid("RAG query 必须是非空字符串。")
        }
        let model = resolveCurrentEntry()?.model ?? selectedModel
        let window = effectiveContextWindow(for: model)
        let budget = window > 0 ? min(2_000, max(512, window / 8)) : 2_000
        let context = try await CharacterRAGService.shared.context(
            for: query, turnID: turn.id, maxTokens: budget)
        try Task.checkCancellation()
        guard ragTurn?.id == turn.id, sessionId == turn.sessionID else { throw CancellationError() }
        return context.text
    }

    var ragSystemFragment: String {
        guard ragEnabledForTurn else { return "" }
        return "\n\n" + RAGContextBuilder.systemRules + "\n涉及具体原作事实、对白、人物关系或设定时，先调用 search_vn_knowledge；普通闲聊无需检索。检索失败或结果不支持问题时，不得声称已查证，也不要编造细节。VN结局分支是外部剧情；谈及这些分支时必须声明：原作里的我不知道这件事，这些结局是因玩家行动结果而产生的不同世界线分支。随后可以按红莉栖的人格评价剧情。"
    }

    var ragContextTokenReserve: Int { BPETokenizer.shared.countTokens(ragSystemFragment) }
}
