import Foundation
import CryptoKit
import CoreML

struct Fixture: Decodable {
    let id: String
    let suite: String?
    let text: String
    let input_ids: [[Int]]?
    let attention_mask: [[Int]]?
    let padding_length: Int?
    let add_special_tokens: Bool?
    let expected_error: String?
    let expected_embedding: [Float]?
}

enum CheckError: Error, CustomStringConvertible {
    case message(String)
    var description: String { switch self { case .message(let text): return text } }
}

@main struct E5Check {
    static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }

    static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "retrieve" { try await RetrievalCLI.run(Array(args.dropFirst())); return }
        guard (args.count == 6 || args.count == 8), args[0] == "--tokenizer", args[2] == "--input", args[4] == "--output",
              args.count == 6 || args[6] == "--model" else {
            throw CheckError.message("Usage: e5-check --tokenizer MODEL_DIR --input FIXTURES.jsonl --output RESULTS.jsonl [--model MODEL.mlpackage]")
        }
        let tokenizerURL = URL(fileURLWithPath: args[1], isDirectory: true)
        let inputURL = URL(fileURLWithPath: args[3])
        let outputURL = URL(fileURLWithPath: args[5])
        let data = try Data(contentsOf: inputURL)
        guard let text = String(data: data, encoding: .utf8) else { throw CheckError.message("Input is not UTF8") }
        let fixtures = try text.split(separator: "\n").map {
            try JSONDecoder().decode(Fixture.self, from: Data($0.utf8))
        }
        guard !fixtures.isEmpty else { throw CheckError.message("Empty fixture file") }
        let tokenizer = try E5Tokenizer(folder: tokenizerURL)
        let padID = tokenizer.padID
        let core: MLModel?
        var compiledURL: URL?
        defer { if let compiledURL { try? FileManager.default.removeItem(at: compiledURL) } }
        let loadStarted = Date()
        if args.count == 8 {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuOnly
            let compiled = try await MLModel.compileModel(at: URL(fileURLWithPath: args[7]))
            compiledURL = compiled
            core = try MLModel(contentsOf: compiled, configuration: configuration)
        } else { core = nil }
        let loadSeconds = Date().timeIntervalSince(loadStarted)
        var records: [[String: Any]] = []
        for fixture in fixtures {
            var row: [String: Any] = ["id": fixture.id, "suite": fixture.suite ?? "unspecified"]
            do {
                var ids = tokenizer.encode(text: fixture.text, addSpecialTokens: fixture.add_special_tokens ?? true)
                guard ids.count <= 512 else { throw CheckError.message("too_long") }
                var mask = Array(repeating: 1, count: ids.count)
                if let length = fixture.padding_length {
                    guard length >= ids.count, length <= 512 else { throw CheckError.message("invalid_padding") }
                    ids += Array(repeating: padID, count: length-ids.count)
                    mask += Array(repeating: 0, count: length-mask.count)
                }
                row["input_ids"] = [ids]
                row["attention_mask"] = [mask]
                row["ids_equal"] = fixture.input_ids == [ids]
                row["mask_equal"] = fixture.attention_mask == [mask]
                row["passed"] = fixture.expected_error == nil && fixture.input_ids == [ids] && fixture.attention_mask == [mask]
                if let core, let reference = fixture.expected_embedding {
                    guard reference.count == 384 else { throw CheckError.message("Invalid reference embedding") }
                    let started = Date()
                    let idArray = try MLMultiArray(shape: [1, NSNumber(value: ids.count)], dataType: .int32)
                    let maskArray = try MLMultiArray(shape: [1, NSNumber(value: mask.count)], dataType: .int32)
                    for i in ids.indices { idArray[i] = NSNumber(value: ids[i]); maskArray[i] = NSNumber(value: mask[i]) }
                    let input = try MLDictionaryFeatureProvider(dictionary: ["input_ids": idArray, "attention_mask": maskArray])
                    let prediction = try core.prediction(from: input)
                    guard let embedding = prediction.featureValue(for: "embedding")?.multiArrayValue,
                          embedding.shape == [1, 384], embedding.dataType == .float32 else {
                        throw CheckError.message("Invalid Core ML output")
                    }
                    let vector = (0..<384).map { embedding[$0].floatValue }
                    guard vector.allSatisfy(\.isFinite) else { throw CheckError.message("Nonfinite embedding") }
                    let error = zip(vector, reference).map { abs(Double($0)-Double($1)) }.max()!
                    let norm = sqrt(vector.reduce(0.0) { $0 + Double($1)*Double($1) })
                    let referenceNorm = sqrt(reference.reduce(0.0) { $0 + Double($1)*Double($1) })
                    let cosine = zip(vector, reference).reduce(0.0) { $0 + Double($1.0)*Double($1.1) } / (norm*referenceNorm)
                    let correct = error <= 1e-4 && cosine >= 0.9999 && abs(norm-1) <= 2e-5
                    row["embedding"] = vector
                    row["embedding_max_abs_error"] = error
                    row["embedding_cosine"] = cosine
                    row["embedding_passed"] = correct
                    row["encoding_ms_including_array_copy"] = Date().timeIntervalSince(started)*1000
                    row["passed"] = row["passed"] as? Bool == true && correct
                }
                if let expected = fixture.input_ids?.first, expected != ids {
                    row["first_id_difference"] = (0..<max(expected.count, ids.count)).first {
                        $0 >= expected.count || $0 >= ids.count || expected[$0] != ids[$0]
                    }
                }
            } catch {
                row["error"] = String(describing: error)
                row["passed"] = fixture.expected_error == String(describing: error)
            }
            records.append(row)
        }
        let encoder: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        var output = Data()
        for row in records {
            output.append(try JSONSerialization.data(withJSONObject: row, options: encoder))
            output.append(0x0A)
        }
        try output.write(to: outputURL, options: .atomic)
        let passed = records.filter { $0["passed"] as? Bool == true }.count
        let summary: [String: Any] = ["cases": records.count, "passed": passed, "pad_id": padID,
            "embedding_cases": records.filter { $0["embedding_passed"] != nil }.count,
            "embedding_passed": records.filter { $0["embedding_passed"] as? Bool == true }.count,
            "model_load_compile_seconds": loadSeconds, "compute_units": "CPU_ONLY", "iphone_measurement": false,
            "input_sha256": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            "tokenizer_backend": "E5-specific Swift Unigram + checkpoint Precompiled charsmap"]
        let summaryData = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        try summaryData.write(to: outputURL.appendingPathExtension("summary.json"), options: .atomic)
        print(String(decoding: summaryData, as: UTF8.self))
        if passed != records.count { throw CheckError.message("Tokenizer parity failed; inspect \(outputURL.path)") }
    }
}
