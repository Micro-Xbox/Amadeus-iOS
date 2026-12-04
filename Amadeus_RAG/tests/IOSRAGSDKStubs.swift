import Foundation

// 定向iOS SDK编译的最小宿主类型；不替代任何RAG源码、Core ML或App的BPE计数器。
struct AppLogger {
    init(category: String) {}
    func info(_ message: String) {}
    func error(_ message: String) {}
}
enum AgentContentPart {
    case text(String)
    case toolUse(id: String, name: String, input: [String: Any], isOffloadedArgument: Bool = false)
    case toolResult(id: String, name: String, content: String, isError: Bool, imageData: Data?, imageMimeType: String?, pageURL: String?, imageLinuxPath: String?, isOffloadReadback: Bool = false)
    case imageData(data: Data, mimeType: String, linuxPath: String?)
}
struct AgentMessage {
    enum Role { case user, assistant }
    let role: Role
    var parts: [AgentContentPart]
    var dbMessageId: String?
}
struct ChatMessage {
    let id = UUID()
    let role: AgentMessage.Role
    let content: String
    var isQueued = false
}
struct LLMModel { let window: Int }
@MainActor final class AIChatViewModel {
    var sessionId: String?
    var messages: [ChatMessage] = []
    var agentHistory: [AgentMessage] = []
    var ragTurn: RAGTurnState?
    var helperConfig: Bool?
    func effectiveContextWindow(for model: LLMModel) -> Int { model.window }
}
