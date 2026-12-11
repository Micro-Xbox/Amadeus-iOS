import Foundation

private let amadeusPerformLogger = AppLogger(category: "AmadeusPerform")

// BEGIN AmadeusPerformToolParsing

/// Parsed payload from `amadeus_perform`, normalizing both Section 7 multi-segment
/// (`kind` + `segments[]`) and legacy single-shot (`emotion`, `motion`, `summary`) calls.
enum AmadeusDubbingMode: String {
    case full, brief
    static let preferenceKey = "amadeus.dubbingMode"

    static var preferred: Self {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .full
    }
}

struct AmadeusPerformParsedPayload: Equatable, Sendable {
    var chineseReply: String? = nil
    let kind: AmadeusPerformKind
    let segments: [AmadeusPerformSegment]
}

/// Pure-Foundation validator/normalizer and per-turn state tracker for `amadeus_perform`.
/// Kept free of `AIChatViewModel` / UIKit dependencies so standalone tests compile it directly.
enum AmadeusPerformParser {
    static let maxSegments = 4
    static let maxSegmentSummaryChars = 85
    static let maxTotalSummaryChars = 220

    static func parse(
        arguments: [String: Any],
        multiSegmentAllowed: Bool = true,
        fullDubbing: Bool = false
    ) -> Result<AmadeusPerformParsedPayload, AmadeusPerformValidationError> {
        let hasSegmentsKey = arguments["segments"] != nil
        let rawKind = (arguments["kind"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // Extended Section 7 format: `kind` + `segments`.
        if hasSegmentsKey || rawKind != nil {
            let kind: AmadeusPerformKind
            if let rawKind, !rawKind.isEmpty {
                guard let parsedKind = AmadeusPerformKind(rawValue: rawKind) else {
                    return .failure(.invalidArgument(
                        "Error: Invalid 'kind' ('\(rawKind)'). Allowed values: progress, final."
                    ))
                }
                kind = parsedKind
            } else {
                kind = .final
            }

            guard let rawSegments = arguments["segments"] as? [[String: Any]], !rawSegments.isEmpty else {
                return .failure(.invalidArgument(
                    "Error: 'segments' must be a non-empty array of {emotion, motion, summary} objects."
                ))
            }

            if fullDubbing && kind == .final {
                var chinese: [String] = []
                var beats: [AmadeusPerformSegment] = []
                for (index, entry) in rawSegments.enumerated() {
                    let label = "segments[\(index)]"
                    guard let source = (entry["chinese"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !source.isEmpty else {
                        return .failure(.invalidArgument("Error: missing Chinese dialogue at \(label).chinese"))
                    }
                    switch parseSegment(entry, indexLabel: label, limitLength: false) {
                    case .failure(let error): return .failure(error)
                    case .success(let beat):
                        chinese.append(source)
                        for (part, line) in spokenLines(beat.summary).enumerated() {
                            beats.append(AmadeusPerformSegment(emotion: beat.emotion,
                                motion: part == 0 ? beat.motion : .none, summary: line))
                        }
                    }
                }
                return .success(.init(chineseReply: chinese.joined(separator: "\n\n"), kind: kind, segments: beats))
            }

            if rawSegments.count > maxSegments {
                return .failure(.invalidArgument(
                    "Error: 'segments' has \(rawSegments.count) items; maximum allowed per call is \(maxSegments)."
                ))
            }

            var parsedSegments: [AmadeusPerformSegment] = []
            parsedSegments.reserveCapacity(rawSegments.count)
            for (idx, segDict) in rawSegments.enumerated() {
                switch parseSegment(segDict, indexLabel: "segments[\(idx)]") {
                case .success(let seg):
                    parsedSegments.append(seg)
                case .failure(let err):
                    return .failure(err)
                }
            }

            let totalChars = parsedSegments.reduce(0) { $0 + $1.summary.count }
            if totalChars > maxTotalSummaryChars {
                return .failure(.invalidArgument(
                    "Error: Total 'summary' length (\(totalChars) chars) exceeds \(maxTotalSummaryChars)-char cap. Keep each segment concise (15~50 Japanese chars)."
                ))
            }

            if !multiSegmentAllowed {
                // Normalize cleanly to single-segment final when multi-segment queue is disabled.
                return .success(AmadeusPerformParsedPayload(
                    kind: .final,
                    segments: [parsedSegments[0]]
                ))
            }

            return .success(AmadeusPerformParsedPayload(
                kind: kind,
                segments: parsedSegments
            ))
        }

        // Legacy Section 2.1 single-shot format: top-level `(emotion, motion, summary)` -> 1-segment `final`.
        if fullDubbing {
            return .failure(.invalidArgument("Error: full dubbing requires ordered Chinese/Japanese pairs in segments."))
        }
        switch parseSegment(arguments, indexLabel: "amadeus_perform") {
        case .success(let seg):
            return .success(AmadeusPerformParsedPayload(
                kind: .final,
                segments: [seg]
            ))
        case .failure(let err):
            return .failure(err)
        }
    }

    // Keep model inference sentence-sized. For an unusually long sentence prefer a
    // clause boundary, then a grapheme boundary. Every input character is consumed.
    static func spokenLines(_ text: String) -> [String] {
        var result: [String] = []
        var buffer = ""
        for character in text {
            buffer.append(character)
            if "。！？!?\n".contains(character) {
                result.append(buffer)
                buffer = ""
            } else if buffer.count >= maxSegmentSummaryChars {
                if let cut = buffer.lastIndex(where: { "、，,；; ".contains($0) }) {
                    let next = buffer.index(after: cut)
                    result.append(String(buffer[..<next]))
                    buffer = String(buffer[next...])
                } else {
                    result.append(buffer)
                    buffer = ""
                }
            }
        }
        if !buffer.isEmpty { result.append(buffer) }
        return result.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func parseSegment(
        _ dict: [String: Any],
        indexLabel: String,
        limitLength: Bool = true
    ) -> Result<AmadeusPerformSegment, AmadeusPerformValidationError> {
        let rawEmotion = (dict["emotion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard let emotion = AmadeusEmotion(rawValue: rawEmotion) else {
            return .failure(.invalidArgument(
                "Error: Invalid or missing '\(indexLabel).emotion' ('\(rawEmotion)'). Allowed values: normal, question, discontent, angry."
            ))
        }

        let rawMotion = (dict["motion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let motion: AmadeusMotion
        if let rawMotion, !rawMotion.isEmpty {
            guard let parsedMotion = AmadeusMotion(rawValue: rawMotion) else {
                return .failure(.invalidArgument(
                    "Error: Invalid '\(indexLabel).motion' ('\(rawMotion)'). Allowed values: none, random1, random2, random3, random4, random5, surprise, neutral."
                ))
            }
            motion = parsedMotion
        } else {
            motion = .none
        }

        let rawSummary = (dict["summary"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawSummary.isEmpty else {
            return .failure(.invalidArgument(
                "Error: Missing non-empty '\(indexLabel).summary' in spoken Japanese."
            ))
        }

        if limitLength && rawSummary.count > maxSegmentSummaryChars {
            return .failure(.invalidArgument(
                "Error: '\(indexLabel).summary' is too long (\(rawSummary.count) chars, max \(maxSegmentSummaryChars)). Condense to 1~2 spoken Japanese sentences (~15~50 chars)."
            ))
        }

        if let violation = validateSpokenJapaneseSummary(rawSummary) {
            return .failure(.invalidArgument("Error: '\(indexLabel).summary' \(violation)"))
        }

        return .success(AmadeusPerformSegment(emotion: emotion, motion: motion, summary: rawSummary))
    }

    /// Guard against raw Chinese, Emoji, markdown syntax, or parenthetical stage notes reaching OpenJTalk.
    private static func validateSpokenJapaneseSummary(_ text: String) -> String? {
        if text.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }) {
            return "must not contain Emoji."
        }
        let forbiddenSyntax: [Character] = ["(", ")", "（", "）", "[", "]", "`", "#"]
        if text.contains(where: { forbiddenSyntax.contains($0) }) {
            return "must not contain parentheses, brackets, or markdown characters (no stage directions)."
        }

        let hasKana = text.unicodeScalars.contains { scalar in
            (0x3040...0x309F).contains(scalar.value) || (0x30A0...0x30FF).contains(scalar.value)
        }
        guard hasKana else {
            return "must be spoken Japanese containing Hiragana or Katakana (no Chinese-only or ASCII-only text)."
        }
        return nil
    }
}

enum AmadeusPerformValidationError: Error, Equatable {
    case invalidArgument(String)

    var message: String {
        switch self {
        case .invalidArgument(let msg): return msg
        }
    }
}

/// Per-turn state supporting idempotent `toolCallId` deduplication and `final` tracking.
struct AmadeusTurnState {
    struct CachedToolResult {
        let output: String
        let isError: Bool
    }

    let turnID: UUID
    let sessionID: String?
    let enabled: Bool
    var isControllingSpeech: Bool
    let dubbingMode = AmadeusDubbingMode.preferred
    var pairedChineseReply: String?
    var hasFinalCall: Bool = false

    private var cachedResults: [String: CachedToolResult] = [:]
    private var acceptedFinalCallIDs: Set<String> = []

    init(turnID: UUID, sessionID: String?, enabled: Bool) {
        self.turnID = turnID
        self.sessionID = sessionID
        self.enabled = enabled
        self.isControllingSpeech = enabled
    }

    static func normalizeToolCallID(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        return String(id.unicodeScalars.map { allowed.contains($0) ? Character($0) : Character("-") })
    }

    func cacheKey(for toolCallId: String) -> String {
        "\(sessionID ?? "")::\(turnID.uuidString)::\(Self.normalizeToolCallID(toolCallId))"
    }

    func cachedResult(for toolCallId: String) -> (output: String, isError: Bool)? {
        guard let cached = cachedResults[cacheKey(for: toolCallId)] else { return nil }
        return (cached.output, cached.isError)
    }

    mutating func recordResult(
        toolCallId: String,
        output: String,
        isError: Bool,
        isAcceptedFinalCall: Bool
    ) {
        let key = cacheKey(for: toolCallId)
        cachedResults[key] = CachedToolResult(output: output, isError: isError)
        if isAcceptedFinalCall {
            hasFinalCall = true
            acceptedFinalCallIDs.insert(Self.normalizeToolCallID(toolCallId))
        }
    }

    func isAcceptedFinal(toolCallId: String) -> Bool {
        acceptedFinalCallIDs.contains(Self.normalizeToolCallID(toolCallId))
    }
}

// END AmadeusPerformToolParsing

// MARK: - Canonical Tool Definition

enum AmadeusPerformTool {
    static let name = "amadeus_perform"

    static func definition(multiSegment: Bool, fullDubbing: Bool = false) -> AgentToolDefinition {
        if multiSegment {
            return AgentToolDefinition(
                name: name,
                description: fullDubbing ? "Deliver the complete final Chinese reply and synchronized Japanese dialogue together in segments. Call alone. An optional progress call can precede slow tools." : "Perform Kurisu's spoken Japanese delivery and Live2D expression/motion alongside your reply. Use kind=\"progress\" right before or between slow tools if you want an intermediate spoken reaction, and always call kind=\"final\" once immediately before delivering your final Chinese response. Also accepts single-shot top-level emotion/motion/summary as a 1-segment final.",
                parameters: [
                    "kind": AgentToolParam(
                        type: .string,
                        description: "Delivery stage: \"progress\" (short transitional reaction while tools keep working) or \"final\" (closing performance synchronized with your final Chinese reply).",
                        enumValues: ["progress", "final"]
                    ),
                    "segments": AgentToolParam(
                        type: .array,
                        description: fullDubbing ? "All dialogue in order. For final, pair every Chinese passage with its complete spoken Japanese translation." : "1 to 4 sequential spoken Japanese beats (each 15~50 Japanese chars, pure spoken Japanese with no Chinese-only lines, Emoji, or stage parentheses). Each segment switches Kurisu's expression/motion as she finishes the previous segment.",
                        schema: .array(
                            description: "Ordered list of spoken performance segments.",
                            items: .object(
                                description: "Single spoken beat with expression, motion, and short Japanese line.",
                                properties: (fullDubbing ? [(name: "chinese", node: AgentSchemaNode.string(description: "Required for final. Exact Chinese passage shown in chat."))] : []) + [
                                    (
                                        name: "emotion",
                                        node: .string(
                                            description: "Emotion expression & voice tone.",
                                            enumValues: ["normal", "question", "discontent", "angry"]
                                        )
                                    ),
                                    (
                                        name: "motion",
                                        node: .string(
                                            description: "Optional body motion preset (default \"none\").",
                                            enumValues: ["none", "random1", "random2", "random3", "random4", "random5", "surprise", "neutral"]
                                        )
                                    ),
                                    (
                                        name: "summary",
                                        node: .string(
                                            description: fullDubbing ? "Complete natural Japanese translation of this entire Chinese passage including names, numbers and qualifications. Write terms phonetically for speech." : "1~2 short spoken Japanese sentences (15~50 chars). Natural Kurisu dialogue matching your Chinese answer; write English terms and character names directly in Katakana (e.g., 牧瀬紅莉栖/牧濑红莉栖/红莉栖 -> マキセクリス / マキセ・クリス / クリス, 牧濑 -> マキセ; never Kanji names); no Emoji, markdown, or parentheses."
                                        )
                                    ),
                                ],
                                required: ["emotion", "summary"]
                            ),
                            minItems: 1,
                            maxItems: fullDubbing ? nil : AmadeusPerformParser.maxSegments
                        )
                    ),
                ],
                // Top-level `required` stays empty so legacy `{emotion, motion, summary}` fallback
                // reaches `executeAmadeusPerformToolCall` instead of failing ToolPreflight; parser
                // enforces either `(kind + segments)` or `(emotion + summary)`.
                required: [],
                propertyOrdering: ["kind", "segments"]
            )
        }

        return AgentToolDefinition(
            name: name,
            description: "Trigger Kurisu's spoken Japanese voice delivery and Live2D expression/motion once right before your final Chinese text response. Must be called alone immediately before outputting your final Chinese reply.",
            parameters: [
                "emotion": AgentToolParam(
                    type: .string,
                    description: "Emotion expression & voice tone for this reply.",
                    enumValues: ["normal", "question", "discontent", "angry"]
                ),
                "motion": AgentToolParam(
                    type: .string,
                    description: "Optional body motion preset (default \"none\").",
                    enumValues: ["none", "random1", "random2", "random3", "random4", "random5", "surprise", "neutral"]
                ),
                "summary": AgentToolParam(
                    type: .string,
                    description: "1~2 short spoken Japanese sentences (~15~50 chars) capturing your main reply in Kurisu's voice. Pure spoken Japanese only (write technical English terms and character names directly in Katakana, e.g. 牧瀬紅莉栖/红莉栖 -> マキセクリス/クリス, 牧濑 -> マキセ; never Kanji names); no Chinese-only lines, Emoji, or stage parentheses."
                ),
            ],
            required: ["emotion", "summary"],
            propertyOrdering: ["emotion", "motion", "summary"]
        )
    }
}

// MARK: - AIChatViewModel Extension

extension AIChatViewModel {
    /// True while this main foreground chat turn owns Amadeus speech delivery and built-in TTS must stay silent.
    var isAmadeusSpeechControllingTurn: Bool {
        helperConfig == nil
            && sessionId != nil
            && sessionId == Self.activeSessionId
            && (amadeusTurn?.isControllingSpeech == true)
    }

    var amadeusPerformEligible: Bool {
        helperConfig == nil
            && sessionId != nil
            && sessionId == Self.activeSessionId
            && AmadeusSpeechService.shared.isVoicePerformanceAvailable
    }

    var amadeusPerformTokenReserve: Int {
        amadeusPerformEligible && !(amadeusTurn?.hasFinalCall ?? false) ? 350 : 0
    }

    var fullJapaneseDubbing: Bool {
        (amadeusTurn?.dubbingMode ?? AmadeusDubbingMode.preferred) == .full
    }

    var amadeusPerformSystemFragment: String {
        guard amadeusPerformEligible, !(amadeusTurn?.hasFinalCall ?? false) else { return "" }
        if fullJapaneseDubbing {
            return """

            [Amadeus full Japanese dubbing]
            Finish lookups first. Deliver the entire final reply through amadeus_perform alone with kind="final".
            For each dialogue beat supply chinese (the exact Chinese text to display), summary (its complete spoken Japanese translation), emotion and optional motion.
            Include every sentence, example, number, condition, and conclusion in order; never summarize or shorten either language. Change emotion with the dialogue. Use pronounceable Japanese for technical terms and names, without stage directions.
            The app displays your Chinese passages directly. Do not stream separate final text. Optional kind="progress" uses brief Japanese reactions.
            """
        }
        if AmadeusSpeechService.shared.multiSegmentQueueEnabled {
            return """

            [Amadeus Live2D & Voice Performance]
            You can accompany your response with Kurisu's spoken Japanese voice and Live2D expressions using `\(AmadeusPerformTool.name)`.
            Rules:
            1. Finish any needed factual/file/RAG lookups first.
            2. Optionally call `\(AmadeusPerformTool.name)` with `kind="progress"` for short reactions before slow tool chains, and call `\(AmadeusPerformTool.name)` with `kind="final"` alone immediately BEFORE streaming your final Chinese response. Do NOT output visible Chinese text in the same step as `final` when avoidable.
            3. Each segment in `segments` needs `emotion` (`normal|question|discontent|angry`), optional `motion` (`none|random1..random5|surprise|neutral`), and `summary` (1~2 natural spoken Japanese sentences, 15~50 Japanese chars; write English words AND character names directly in Katakana — e.g., `牧瀬紅莉栖`/`牧濑红莉栖`/`红莉栖` -> `マキセクリス`/`クリス`, `牧濑` -> `マキセ`, never Kanji character names; NO simplified Chinese, Emoji, markdown, or stage parentheses).
            4. After calling `final`, write ONLY your natural Chinese reply — never repeat or quote the `amadeus_perform` arguments in visible text.
            """
        }

        return """

        [Amadeus Live2D & Voice Performance]
        Right before outputting your final Chinese reply, call `\(AmadeusPerformTool.name)` ONCE alone with:
        - `emotion`: `normal`, `question`, `discontent`, or `angry`
        - `motion`: optional (`none`, `random1`..`random5`, `surprise`, `neutral`)
        - `summary`: 1~2 concise spoken Japanese sentences (~15~50 Japanese chars) summarizing your reply in Kurisu's voice (write English acronyms/terms AND character names directly in Katakana — e.g., `牧瀬紅莉栖`/`牧濑红莉栖`/`红莉栖` -> `マキセクリス`/`クリス`, `牧濑` -> `マキセ`, never Kanji character names; strictly NO simplified Chinese, Emoji, markdown, or parentheses).
        Complete any lookups before calling `\(AmadeusPerformTool.name)`, then output only your final Chinese reply on the next step.
        """
    }

    @discardableResult
    func prepareAmadeusForCurrentTurn() -> UUID? {
        let eligibleMainSession = helperConfig == nil
            && sessionId != nil
            && sessionId == Self.activeSessionId
        guard eligibleMainSession else {
            // Ineligible calls (helper / background session) must never clobber an active foreground turn.
            return nil
        }

        if let priorBarrier = turnCurtainBarrier, priorBarrier.state == .armed {
            priorBarrier.cancel()
        }
        turnCurtainBarrier = nil

        let turnID = UUID()
        AmadeusSpeechService.shared.startIfNeeded()
        let voiceAvailable = AmadeusSpeechService.shared.isVoicePerformanceAvailable
        // Section 7.2 Soft Invalidation: let an earlier committed sentence finish cleanly while
        // discarding its uncommitted tail / pending queue before the new turn runs.
        AmadeusSpeechService.shared.onNewUserTurnStarted(sessionId: sessionId, turnID: turnID)
        amadeusTurn = AmadeusTurnState(turnID: turnID, sessionID: sessionId, enabled: voiceAvailable)
        return turnID
    }

    func endAmadeusTurnOnLoopExit(ownedTurnID: UUID? = nil) {
        guard let ownedTurnID else { return }
        // Section 3.3 #3 / #4: Only cancel/clear state owned by `ownedTurnID` so a late exiting
        // turn cannot wipe out a newer turn's barrier or AmadeusTurnState.
        if let barrier = turnCurtainBarrier, barrier.turnID == ownedTurnID {
            if !barrier.alreadyHasVisibleText {
                barrier.cancel()
            }
            turnCurtainBarrier = nil
        }
        if amadeusTurn?.turnID == ownedTurnID {
            amadeusTurn = nil
        }
    }

    func updateAmadeusPerformTool(in tools: inout [AgentToolDefinition]) {
        tools.removeAll { $0.name == AmadeusPerformTool.name }
        guard amadeusPerformEligible, !(amadeusTurn?.hasFinalCall ?? false) else { return }
        tools.append(AmadeusPerformTool.definition(multiSegment: AmadeusSpeechService.shared.multiSegmentQueueEnabled, fullDubbing: fullJapaneseDubbing))
    }

    func executeAmadeusPerformToolCall(
        id: String,
        arguments: [String: Any],
        visibleHopText: String = "",
        hasVisibleTextInCurrentHop: Bool? = nil
    ) async -> (output: String, isError: Bool) {
        guard amadeusPerformEligible, let sid = sessionId else {
            return ("Error: amadeus_perform is only available in the active foreground chat while Amadeus voice is enabled.", true)
        }

        if amadeusTurn == nil {
            amadeusTurn = AmadeusTurnState(turnID: UUID(), sessionID: sid, enabled: true)
        }

        if let cached = amadeusTurn?.cachedResult(for: id) {
            amadeusPerformLogger.info("[AmadeusTool] dedup replay id=\(id)")
            return cached
        }

        let parsed: AmadeusPerformParsedPayload
        switch AmadeusPerformParser.parse(
            arguments: arguments,
            multiSegmentAllowed: AmadeusSpeechService.shared.multiSegmentQueueEnabled,
            fullDubbing: fullJapaneseDubbing
        ) {
        case .success(let payload):
            parsed = payload
        case .failure(let validationError):
            let msg = validationError.message
            amadeusTurn?.recordResult(toolCallId: id, output: msg, isError: true, isAcceptedFinalCall: false)
            return (msg, true)
        }

        // Prevent duplicate final calls inside the same turn even if model batches two finals in one hop.
        if parsed.kind == .final, amadeusTurn?.hasFinalCall == true {
            let output = "{\"status\":\"already_performed\",\"kind\":\"final\",\"segments\":\(parsed.segments.count)}"
            amadeusTurn?.recordResult(toolCallId: id, output: output, isError: false, isAcceptedFinalCall: false)
            return (output, false)
        }

        let alreadyHasText = hasVisibleTextInCurrentHop ?? currentHopAlreadyHasVisibleText()
        let visible = visibleHopText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reply = parsed.chineseReply, !visible.isEmpty && visible != reply {
            return ("Error: the Chinese passages must exactly match the visible reply. Submit the complete aligned dialogue.", true)
        }
        if parsed.chineseReply != nil && currentBatchToolUseIds.count != 1 {
            return ("Error: send the paired final dialogue as a single tool call after all other tools.", true)
        }
        let turnID = amadeusTurn?.turnID ?? UUID()
        let request = AmadeusPerformRequest(
            sessionId: sid,
            turnID: turnID,
            toolCallId: id,
            kind: parsed.kind,
            segments: parsed.segments,
            webGeneration: AmadeusSpeechService.shared.live2DController.webGeneration,
            alreadyHasVisibleTextInHop: alreadyHasText || parsed.chineseReply != nil
        )

        let dispatchResult = AmadeusSpeechService.shared.submitPerformance(request) { [weak self] notice in
            self?.transientNotice = notice
        }

        if parsed.kind == .final {
            amadeusTurn?.pairedChineseReply = parsed.chineseReply
            if let barrier = dispatchResult.barrier {
                turnCurtainBarrier = barrier
            }
        }

        let output = "{\"status\":\"\(dispatchResult.outcome.toolStatusString)\",\"kind\":\"\(parsed.kind.rawValue)\",\"segments\":\(parsed.segments.count)}"
        amadeusTurn?.recordResult(
            toolCallId: id,
            output: output,
            isError: false,
            isAcceptedFinalCall: parsed.kind == .final
        )
        amadeusPerformLogger.info("[AmadeusTool] id=\(id) kind=\(parsed.kind.rawValue) segs=\(parsed.segments.count) status=\(dispatchResult.outcome.toolStatusString) alreadyText=\(alreadyHasText)")
        return (output, false)
    }

    /// Section 2.3 Same-Hop Fallback predicate for `AIChatViewModel+AgentLoop.swift`.
    func shouldFinishSameHopAmadeusFallback(assistantText: String, toolUseIds: [String]) -> Bool {
        guard !assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              toolUseIds.count == 1 else { return false }
        return amadeusTurn?.isAcceptedFinal(toolCallId: toolUseIds[0]) == true
    }

    // MARK: - Helpers

    private func currentHopAlreadyHasVisibleText() -> Bool {
        guard let blocks = messages.last?.blocks, !blocks.isEmpty else { return false }
        // Find the amadeus_perform block at the end of the current hop and scan backward
        // until hitting a non-Amadeus tool block (boundary of an earlier hop).
        var idx = blocks.count - 1
        while idx >= 0 {
            let block = blocks[idx]
            switch block.kind {
            case .amadeusPerformTool, .thinking:
                idx -= 1
            case .text:
                if !block.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return true
                }
                idx -= 1
            default:
                return false
            }
        }
        return false
    }
}
