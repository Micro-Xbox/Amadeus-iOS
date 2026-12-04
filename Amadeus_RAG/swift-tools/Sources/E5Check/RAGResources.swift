import Foundation
import CryptoKit

typealias RAGObject = [String: Any]

enum RAGError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String { switch self { case .invalid(let text): return text } }
}

func ragDigest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

func ragFileDigest(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
        let chunk = try handle.read(upToCount: 65_536) ?? Data()
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func ragObject(_ url: URL) throws -> RAGObject {
    guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? RAGObject else {
        throw RAGError.invalid("Expected JSON object: \(url.lastPathComponent)")
    }
    return object
}

func ragLines(_ url: URL) throws -> [RAGObject] {
    guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else { throw RAGError.invalid("Invalid UTF8") }
    return try text.split(separator: "\n").map {
        guard let object = try JSONSerialization.jsonObject(with: Data($0.utf8)) as? RAGObject else {
            throw RAGError.invalid("Expected JSONL object")
        }
        return object
    }
}

func ragChild(_ directory: URL, _ path: String) throws -> URL {
    let base = directory.resolvingSymlinksInPath().standardizedFileURL
    let child = base.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
    guard !path.hasPrefix("/"), child.path.hasPrefix(base.path + "/") else { throw RAGError.invalid("Resource path escapes root") }
    return child
}

func ragVerify(_ directory: URL, _ files: [String: String]) throws {
    for (name, digest) in files {
        guard try ragFileDigest(try ragChild(directory, name)) == digest else {
            throw RAGError.invalid("Resource hash mismatch: \(name)")
        }
    }
}

struct RAGChunk {
    let raw: RAGObject
    let id: String
    let factID: String
    let collection: String
    let classification: String
    let experienceSubject: String?
    let epistemicSubject: String?
    let routes: [String]
    let stage: String
    let eligible: Bool
    let claim: String
    let evidence: String
    let ruleIDs: [String]
    let row: Int

    init(_ raw: RAGObject) throws {
        guard let id = raw["id"] as? String, let factID = raw["source_record_id"] as? String,
              let collection = raw["collection"] as? String, ["facts", "dialogue_examples"].contains(collection),
              let classification = raw["classification"] as? String,
              raw["experience_subject_id"] is String || raw["experience_subject_id"] is NSNull || raw["experience_subject_id"] == nil,
              raw["epistemic_subject_id"] is String || raw["epistemic_subject_id"] is NSNull || raw["epistemic_subject_id"] == nil,
              let scope = raw["scope"] as? RAGObject, let routes = scope["route_ids"] as? [String],
              let eligible = raw["retrieval_eligible"] as? Bool, let claim = raw["claim_zh"] as? String,
              let rules = raw["response_rule_ids"] as? [String], let row = raw["vector_row"] as? Int else {
            throw RAGError.invalid("Malformed chunk")
        }
        let evidenceItems: [RAGObject]
        if let explicit = raw["source_evidence"] {
            if explicit is NSNull {
                evidenceItems = []
            } else if let list = explicit as? [RAGObject], list.allSatisfy({ $0["text_en"] is String }) {
                evidenceItems = list
            } else {
                throw RAGError.invalid("Malformed chunk source_evidence")
            }
        } else {
            evidenceItems = []
        }
        self.raw = raw; self.id = id; self.factID = factID; self.collection = collection
        self.classification = classification; experienceSubject = raw["experience_subject_id"] as? String
        epistemicSubject = raw["epistemic_subject_id"] as? String
        self.routes = routes; stage = scope["stage_zh"] as? String ?? ""; self.eligible = eligible
        self.claim = claim; self.evidence = evidenceItems.compactMap { $0["text_en"] as? String }.joined(separator: "\n")
        ruleIDs = rules; self.row = row
    }
}

struct RAGFilters {
    var view = "kurisu"
    var classification: String?
    var route: String?
    var stage: String?
    var minScore: Double?

    func allows(_ chunk: RAGChunk) -> Bool {
        if !chunk.eligible || chunk.classification == "quarantine" { return false }
        if view == "kurisu" && (chunk.classification == "external_lore" ||
            ![chunk.experienceSubject, chunk.epistemicSubject].contains("kurisu_human")) { return false }
        if view == "external" && chunk.classification != "external_lore" { return false }
        if let classification, !classification.isEmpty, chunk.classification != classification { return false }
        if let route, !route.isEmpty, !chunk.routes.contains(route) { return false }
        if let stage, !stage.isEmpty, RAGLexical.fold(chunk.stage).range(of: RAGLexical.fold(stage), options: .literal) == nil { return false }
        return true
    }

    var json: RAGObject { ["view": view, "classification": classification as Any? ?? NSNull(),
        "route": route as Any? ?? NSNull(), "stage": stage as Any? ?? NSNull(), "min_score": minScore as Any? ?? NSNull()] }
}

/// 读取原不可变bundle；所有输出保留原JSON元数据，不把pending标注改成正式发布。
final class RAGResources {
    let folder: URL
    let manifest: RAGObject
    let chunks: [RAGChunk]
    let vectors: [Float]
    let persona: RAGObject
    let rules: [String: RAGObject]
    let manifestHash: String

    convenience init(root: URL) throws {
        let output = root.appendingPathComponent("embedding-v1")
        let pointer = try ragObject(output.appendingPathComponent("current.json"))
        guard let path = pointer["path"] as? String, let expectedHash = pointer["manifest_sha256"] as? String else {
            throw RAGError.invalid("Malformed bundle pointer")
        }
        let folder = try ragChild(output, path)
        let allowed = output.appendingPathComponent("bundles").resolvingSymlinksInPath().path + "/"
        guard folder.path.hasPrefix(allowed) else { throw RAGError.invalid("Bundle path escapes bundles") }
        let manifest = try ragObject(folder.appendingPathComponent("manifest.json"))
        guard manifest["encoding_script_sha256"] as? String == ragDigest(try Data(contentsOf: root.appendingPathComponent("scripts/embedding_model.py"))),
              manifest["requirements_lock_sha256"] as? String == ragDigest(try Data(contentsOf: root.appendingPathComponent("requirements.lock.txt"))) else {
            throw RAGError.invalid("Development encoder provenance mismatch")
        }
        try self.init(folder: folder, manifestHash: expectedHash, model: ragObject(root.appendingPathComponent("embedding-model.json")))
    }

    /// App和命令行共用同一校验逻辑；兼容完整满血包、脱敏纯中文包与用户自建知识包。
    init(folder: URL, manifestHash expectedHash: String, model expectedModel: RAGObject) throws {
        self.folder = folder
        manifestHash = try ragFileDigest(folder.appendingPathComponent("manifest.json"))
        guard manifestHash == expectedHash else { throw RAGError.invalid("Bundle manifest hash mismatch") }
        let manifest = try ragObject(folder.appendingPathComponent("manifest.json"))
        let allowedPurposes: Set<String> = ["local_retrieval_evaluation", "sanitized_mobile_pack", "custom_mobile_pack"]
        guard let purpose = manifest["purpose"] as? String, allowedPurposes.contains(purpose),
              manifest["dimension"] as? Int == 384, manifest["dtype"] as? String == "float32",
              manifest["byte_order"] as? String == "little", let count = manifest["count"] as? Int, count > 0,
              let files = manifest["files"] as? [String: String],
              ["chunks.jsonl", "vectors.f32", "persona.json", "response_rules.json", "authorization.json"].allSatisfy({ files[$0] != nil }),
              let model = manifest["model"] as? RAGObject,
              NSDictionary(dictionary: model).isEqual(to: expectedModel) else {
            throw RAGError.invalid("Unsupported resource/encoder contract")
        }
        try ragVerify(folder, files)
        let chunks = try ragLines(folder.appendingPathComponent("chunks.jsonl")).map(RAGChunk.init)
        let authorization = try ragObject(folder.appendingPathComponent("authorization.json"))
        guard chunks.count == count, chunks.map(\.row) == Array(0..<count),
              Set(chunks.map(\.id)).count == count,
              authorization["chunk_ids"] as? [String] == chunks.map(\.id),
              chunks.allSatisfy({ ($0.raw["retrieval_authorization_id"] as? String) == (authorization["id"] as? String) }),
              manifest["ordered_chunk_ids_sha256"] as? String == ragDigest(Data(chunks.map(\.id).joined(separator: "\n").utf8)) else {
            throw RAGError.invalid("Chunk order/authorization mismatch")
        }
        let data = try Data(contentsOf: folder.appendingPathComponent("vectors.f32"), options: .mappedIfSafe)
        guard data.count == count*384*4 else { throw RAGError.invalid("Invalid vector file size") }
        let vectors: [Float] = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map { Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self))) }
        }
        guard vectors.allSatisfy(\.isFinite) else { throw RAGError.invalid("Nonfinite document vector") }
        for row in 0..<count {
            let norm = sqrt(vectors[(row*384)..<((row+1)*384)].reduce(0.0) { $0 + Double($1)*Double($1) })
            guard abs(norm-1) <= 3e-5 else { throw RAGError.invalid("Unnormalized document vector") }
        }
        let rulesJSON = try ragObject(folder.appendingPathComponent("response_rules.json"))
        guard let rules = rulesJSON["rules"] as? [RAGObject] else { throw RAGError.invalid("Invalid rules") }
        var byID: [String: RAGObject] = [:]
        for rule in rules {
            guard let id = rule["id"] as? String, byID.updateValue(rule, forKey: id) == nil else { throw RAGError.invalid("Duplicate/missing rule ID") }
        }
        guard chunks.allSatisfy({ $0.ruleIDs.allSatisfy { byID[$0] != nil } }) else { throw RAGError.invalid("Missing response rule") }
        self.manifest = manifest; self.chunks = chunks; self.vectors = vectors; self.rules = byID
        let persona = try ragObject(folder.appendingPathComponent("persona.json"))
        guard let supplement = persona["supplement"] as? RAGObject,
              ["nicknames", "handles", "expressions", "core_traits"].allSatisfy({ supplement[$0] is [RAGObject] }),
              let terms = persona["knowledge_terms"] as? [RAGObject],
              terms.allSatisfy({ term in
                  term["id"] is String && term["facets"] is [RAGObject] &&
                  (term["evidence"] == nil || term["evidence"] is NSNull || term["evidence"] is [RAGObject])
              }) else {
            throw RAGError.invalid("Malformed persona/knowledge index")
        }
        self.persona = persona
    }
}
