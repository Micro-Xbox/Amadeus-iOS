import Foundation

enum RetrievalCLI {
    static func run(_ args: [String]) async throws {
        var options: [String: String] = [:], flags: Set<String> = []
        var index = 0
        while index < args.count {
            if ["--reference-vectors", "--diagnostics", "--audit-only"].contains(args[index]) {
                flags.insert(args[index]); index += 1
            } else {
                guard ["--root", "--mobile-resources", "--compiled-model", "--input", "--output", "--question", "--view", "--mode"].contains(args[index]), index+1 < args.count,
                      options[args[index]] == nil else { throw RAGError.invalid("Invalid/duplicate retrieve option") }
                options[args[index]] = args[index+1]; index += 2
            }
        }
        guard let path = options["--root"] else { throw RAGError.invalid("retrieve requires --root Amadeus_RAG") }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let started = Date()
        let mobile = try options["--mobile-resources"].map { try MobileRAGResources(folder: URL(fileURLWithPath: $0)) }
        let retriever = try mobile.map { RAGRetriever(resources: $0.resources) } ?? RAGRetriever(root: root)
        let resources = retriever.resources
        if flags.contains("--audit-only") {
            print(String(data: try JSONSerialization.data(withJSONObject: ["count": resources.chunks.count,
                "dimension": 384, "manifest_sha256": resources.manifestHash, "vector_bytes": resources.vectors.count*4,
                "hashes_checked": true, "rows_checked": true, "unit_norms_checked": true,
                "ordered_chunk_ids": resources.chunks.map(\.id)], options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)
            return
        }
        let cases: [RAGObject]
        if let question = options["--question"] {
            cases = [["id": "interactive", "question": question, "view": options["--view"] ?? "kurisu", "mode": options["--mode"] ?? "hybrid"]]
        } else if let input = options["--input"] { cases = try ragLines(URL(fileURLWithPath: input)) }
        else { throw RAGError.invalid("retrieve requires --input JSONL or --question TEXT") }
        guard !cases.isEmpty else { throw RAGError.invalid("Empty retrieval cases") }
        let encoder: E5QueryEncoder?
        if flags.contains("--reference-vectors") { encoder = nil }
        else if let mobile {
            guard let modelPath = options["--compiled-model"] else { throw RAGError.invalid("Mobile checks require --compiled-model MODEL.mlmodelc") }
            encoder = try E5QueryEncoder(tokenizerFolder: mobile.tokenizerFolder, compiledModel: URL(fileURLWithPath: modelPath), revision: mobile.revision)
        } else { encoder = try await E5QueryEncoder(root: root) }
        let preparedSeconds = Date().timeIntervalSince(started)
        var records: [RAGObject] = []
        for item in cases {
            guard let id = item["id"] as? String, let question = item["question"] as? String else { throw RAGError.invalid("Missing case ID/question") }
            var filters = RAGFilters()
            filters.view = item["view"] as? String ?? "kurisu"
            filters.classification = item["classification"] as? String
            filters.route = item["route"] as? String
            filters.stage = item["stage"] as? String
            filters.minScore = (item["min_score"] as? NSNumber)?.doubleValue
            let encodeStarted = Date()
            let vector: [Float], ids: [Int]
            if let encoder { (vector, ids) = try encoder.encode(question: question) }
            else {
                guard let supplied = item["query_vector"] as? [NSNumber] else { throw RAGError.invalid("Reference mode requires query_vector") }
                vector = supplied.map(\.floatValue); ids = []
            }
            let encoded = Date()
            var result = try retriever.search(question, vector: vector, filters: filters,
                factsK: item["facts_k"] as? Int ?? 4, dialogueK: item["dialogue_k"] as? Int ?? 2,
                mode: item["mode"] as? String ?? "hybrid", diagnostics: flags.contains("--diagnostics"))
            result["timing_ms"] = ["query_encode": encoded.timeIntervalSince(encodeStarted)*1000,
                                   "vector_scan": Date().timeIntervalSince(encoded)*1000]
            var record: RAGObject = ["id": id, "result": result, "query_vector": vector]
            if encoder != nil { record["input_ids"] = [ids]; record["attention_mask"] = [Array(repeating: 1, count: ids.count)] }
            records.append(record)
        }
        var data = Data()
        for record in records {
            data.append(try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])); data.append(0x0A)
        }
        if let output = options["--output"] {
            let url = URL(fileURLWithPath: output)
            try data.write(to: url, options: .atomic)
            let summary: RAGObject = ["cases": records.count, "manifest_sha256": resources.manifestHash,
                "encoder": encoder == nil ? "explicit_reference_vector" : "Swift tokenizer + Core ML CPU_ONLY",
                "load_prepare_seconds": preparedSeconds, "python_called": false,
                "input_sha256": try options["--input"].map { ragDigest(try Data(contentsOf: URL(fileURLWithPath: $0))) } as Any? ?? NSNull()]
            let summaryData = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
            try summaryData.write(to: url.appendingPathExtension("summary.json"), options: .atomic)
            print(String(decoding: summaryData, as: UTF8.self))
        } else { FileHandle.standardOutput.write(data) }
    }
}
