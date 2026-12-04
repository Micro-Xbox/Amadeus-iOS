import Foundation
import Accelerate

struct RAGHit {
    let chunk: RAGChunk
    let score: Float
    let rankScore: Double
    var method: String?
    var json: RAGObject {
        var object = chunk.raw
        object["score"] = score; object["rank_score"] = rankScore
        if let method { object["retrieval_method"] = method }
        return object
    }
}

/// 与Python基线同一套Flat/BM25/RRF/词条/对白关联规则；不调用Python。
final class RAGRetriever {
    let resources: RAGResources
    private let lexical: RAGLexical

    convenience init(root: URL) throws {
        try self.init(resources: RAGResources(root: root))
    }

    init(resources: RAGResources) {
        self.resources = resources
        lexical = RAGLexical(chunks: resources.chunks)
    }

    func denseScores(_ query: [Float]) throws -> [Float] {
        guard query.count == 384, query.allSatisfy(\.isFinite),
              abs(sqrt(query.reduce(0.0) { $0 + Double($1)*Double($1) })-1) <= 3e-5 else {
            throw RAGError.invalid("Invalid query vector dimension/norm/value")
        }
        return resources.vectors.withUnsafeBufferPointer { documents in
            query.withUnsafeBufferPointer { q in
                resources.chunks.indices.map { row in
                    var score: Float = 0
                    vDSP_dotpr(documents.baseAddress! + row*384, 1, q.baseAddress!, 1, &score, 384)
                    return score
                }
            }
        }
    }

    private func rank(_ dense: [Float], sparse: [Float]?, collection: String, topK: Int,
                      filters: RAGFilters, mode: String) -> [RAGHit] {
        let rows = resources.chunks.indices.filter { resources.chunks[$0].collection == collection && filters.allows(resources.chunks[$0]) }
        guard !rows.isEmpty, topK > 0 else { return [] }
        func ordered(_ a: [Double]) -> [Int] {
            rows.indices.sorted { a[$0] == a[$1] ? $0 < $1 : a[$0] > a[$1] }
        }
        var rankScores = rows.map { Double(dense[$0]) }
        var ordering = ordered(rankScores)
        if mode == "hybrid", let sparse {
            for (i, offset) in ordering.enumerated() { rankScores[offset] = 0.3 / Double(21+i) }
            let sparseOrdering = ordered(rows.map { Double(sparse[$0]) }).filter { sparse[rows[$0]] > 0 }
            for (i, offset) in sparseOrdering.enumerated() { rankScores[offset] += 0.7 / Double(21+i) }
            ordering = ordered(rankScores)
        }
        var result: [RAGHit] = [], seen: Set<String> = []
        for offset in ordering {
            let row = rows[offset], chunk = resources.chunks[rows[offset]]
            if seen.contains(chunk.factID) { continue }
            if let threshold = filters.minScore, Double(dense[row]) < threshold { continue }
            result.append(RAGHit(chunk: chunk, score: dense[row], rankScore: rankScores[offset]))
            seen.insert(chunk.factID)
            if result.count >= topK { break }
        }
        return result
    }

    func lookup(_ question: String, filters: RAGFilters) -> [RAGObject] {
        let supplement = resources.persona["supplement"] as? RAGObject ?? [:]
        let groups = ["nicknames", "handles", "expressions", "core_traits"].map { ($0, supplement[$0] as? [RAGObject] ?? []) }
            + [("knowledge_term", resources.persona["knowledge_terms"] as? [RAGObject] ?? [])]
        var matches: [RAGObject] = []
        for (kind, items) in groups {
            for item in items {
                let category = item["classification"] as? String ?? "style_reference"
                if kind != "knowledge_term" {
                    if filters.view == "external" && category != "external_lore" || filters.view == "kurisu" && category == "external_lore" { continue }
                    if let classification = filters.classification, !classification.isEmpty, classification != category { continue }
                }
                let scope = item["scope"] as? RAGObject ?? [:]
                if let route = filters.route, !route.isEmpty, !(scope["route_ids"] as? [String] ?? []).contains(route) { continue }
                if let stage = filters.stage, !stage.isEmpty, RAGLexical.fold(scope["stage_zh"] as? String ?? "").range(of: RAGLexical.fold(stage), options: .literal) == nil { continue }
                var terms = [item["name_en"] as? String ?? ""]
                for key in ["variants_en", "aliases_zh", "query_aliases"] { terms += item[key] as? [String] ?? [] }
                if item["id"] as? String == "persona-supplement-nickname-celeb-seventeen" { terms.append("Celeb17") }
                if kind == "core_traits" {
                    terms += [(item["trait_zh"] as? String ?? "").components(separatedBy: "（")[0], item["name_zh"] as? String ?? ""]
                }
                let alias = terms.contains { RAGLexical.termMatches(question, $0) }
                let groups = item["query_cue_groups"] as? [[String]] ?? []
                let cues = !groups.isEmpty && groups.allSatisfy { $0.contains { RAGLexical.termMatches(question, $0) } }
                guard alias || cues else { continue }
                var entry: RAGObject = ["kind": kind]
                entry.merge(item) { _, new in new }
                entry["match_method"] = alias ? "literal_alias" : "query_cues"
                if kind == "knowledge_term" {
                    let facets = (item["facets"] as? [RAGObject] ?? []).filter { facet in
                        let c = facet["classification_hint"] as? String
                        return (filters.view != "kurisu" || c != "external_lore") &&
                            (filters.view != "external" || c == "external_lore") &&
                            (filters.classification == nil || filters.classification == "" || c == filters.classification)
                    }
                    guard !facets.isEmpty else { continue }
                    entry["facets"] = facets
                    entry["definition_zh"] = facets.map { $0["claim_zh"] as? String ?? "" }.joined()
                    let refs = facets.flatMap { $0["source_refs"] as? [RAGObject] ?? [] }
                    let rawEvidence = item["evidence"] as? [RAGObject] ?? []
                    entry["evidence"] = refs.isEmpty ? rawEvidence : rawEvidence.filter { e in
                        refs.contains { r in (e["source_id"] as? String) == (r["source_id"] as? String) &&
                            (e["line_start"] as? Int) == (r["line_start"] as? Int) && (e["line_end"] as? Int) == (r["line_end"] as? Int) }
                    }
                    var seen: Set<String> = []
                    entry["linked_fact_ids"] = facets.flatMap { $0["linked_fact_ids"] as? [String] ?? [] }.filter { seen.insert($0).inserted }
                }
                matches.append(entry)
            }
        }
        return matches
    }

    func search(_ question: String, vector: [Float], filters: RAGFilters = RAGFilters(),
                factsK: Int = 4, dialogueK: Int = 2, mode: String = "hybrid", diagnostics: Bool = false) throws -> RAGObject {
        guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ["dense", "hybrid"].contains(mode), ["all", "kurisu", "external"].contains(filters.view),
              filters.minScore == nil || filters.minScore!.isFinite else { throw RAGError.invalid("Invalid query/options") }
        let dense = try denseScores(vector)
        let sparse = mode == "hybrid" ? lexical.scores(question) : nil
        let facts = rank(dense, sparse: sparse, collection: "facts", topK: factsK, filters: filters, mode: mode)
        var dialogue = rank(dense, sparse: sparse, collection: "dialogue_examples", topK: dialogueK, filters: filters, mode: mode)
        let matches = lookup(question, filters: filters)
        if mode == "hybrid", dialogueK > 0 {
            let ids = matches.flatMap { $0["linked_fact_ids"] as? [String] ?? [] }
            if !ids.isEmpty {
                let candidates = rank(dense, sparse: nil, collection: "dialogue_examples", topK: resources.chunks.count, filters: filters, mode: "dense")
                var seenIDs: Set<String> = [], linked: [RAGHit] = []
                for id in ids where seenIDs.insert(id).inserted {
                    linked += candidates.filter { $0.chunk.factID == id }.map { hit in var h = hit; h.method = "term_link"; return h }
                }
                var seen: Set<String> = []
                dialogue = Array((linked + dialogue).filter { seen.insert($0.chunk.factID).inserted }.prefix(dialogueK))
            }
        }
        let ruleIDs = Set((facts + dialogue).flatMap { $0.chunk.ruleIDs }).sorted()
        var result: RAGObject = ["question": question, "mode": mode, "filters": filters.json,
            "facts": facts.map(\.json), "dialogue_examples": dialogue.map(\.json), "exact_lookup": matches,
            "response_rules": ruleIDs.compactMap { resources.rules[$0] },
            "always_on_rules": ["late_dmail_informed_by_okabe", "relationship_identity"].compactMap { resources.rules[$0] },
            "diagnostic_only": filters.minScore == nil,
            "note_zh": filters.minScore == nil ? "未设置相关性阈值，top-k只是排名，不能等同于问题已有答案。" : "阈值仅用于当前开发语料，须结合证据和角色边界审查。"]
        if diagnostics {
            result["diagnostics"] = ["dense_scores": dense, "lexical_scores": sparse as Any? ?? NSNull(),
                                     "lexical_terms": RAGLexical.terms(question)]
        }
        return result
    }
}
