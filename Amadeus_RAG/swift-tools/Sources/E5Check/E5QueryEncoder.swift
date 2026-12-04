import Foundation
import CoreML

/// 一次加载供整个批次共享；只在Swift中分词与运行Core ML。
final class E5QueryEncoder {
    private let tokenizer: E5Tokenizer
    private let model: MLModel
    private let compiled: URL?

    init(root: URL) async throws {
        let baseline = try ragObject(root.appendingPathComponent("embedding-model.json"))
        let conversion = try ragObject(root.appendingPathComponent("coreml-v1/conversion.json"))
        guard let sourceModel = conversion["model"] as? RAGObject,
              NSDictionary(dictionary: sourceModel).isEqual(to: baseline),
              conversion["compute_precision"] as? String == "FLOAT32",
              let packagePath = conversion["package_path"] as? String,
              let files = conversion["files"] as? [String: String] else { throw RAGError.invalid("Core ML contract mismatch") }
        let package = try ragChild(root, packagePath)
        try ragVerify(package, files)
        let fixtures = try ragObject(root.appendingPathComponent("swift-v1/fixtures-manifest.json"))
        guard let tokenizerPath = fixtures["effective_tokenizer_path"] as? String,
              let tokenizerFiles = fixtures["effective_tokenizer_files"] as? [String: String],
              let tokenizerModel = fixtures["model"] as? RAGObject,
              NSDictionary(dictionary: tokenizerModel).isEqual(to: baseline) else { throw RAGError.invalid("Tokenizer contract mismatch") }
        let folder = try ragChild(root, tokenizerPath)
        try ragVerify(folder, tokenizerFiles)
        tokenizer = try E5Tokenizer(folder: folder)
        let compiled = try await MLModel.compileModel(at: package)
        do {
            let config = MLModelConfiguration(); config.computeUnits = .cpuOnly
            model = try MLModel(contentsOf: compiled, configuration: config)
        } catch { try? FileManager.default.removeItem(at: compiled); throw error }
        self.compiled = compiled
    }

    /// Xcode在构建时编译mlpackage；真机只加载mlmodelc，不在每次启动重新编译。
    init(tokenizerFolder: URL, compiledModel: URL, revision: String) throws {
        tokenizer = try E5Tokenizer(folder: tokenizerFolder)
        let config = MLModelConfiguration(); config.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: compiledModel, configuration: config)
        compiled = nil
        let description = model.modelDescription
        let metadata = description.metadata[.creatorDefinedKey] as? [String: String]
        guard metadata?["model_revision"] == revision,
              Set(description.inputDescriptionsByName.keys) == Set(["input_ids", "attention_mask"]),
              ["input_ids", "attention_mask"].allSatisfy({ description.inputDescriptionsByName[$0]?.multiArrayConstraint?.dataType == .int32 }),
              description.outputDescriptionsByName["embedding"]?.multiArrayConstraint?.shape == [1, 384],
              description.outputDescriptionsByName["embedding"]?.multiArrayConstraint?.dataType == .float32 else {
            throw RAGError.invalid("Compiled Core ML encoder contract mismatch")
        }
    }

    deinit { if let compiled { try? FileManager.default.removeItem(at: compiled) } }

    func encode(question: String) throws -> (vector: [Float], ids: [Int]) {
        guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RAGError.invalid("Empty question") }
        let ids = tokenizer.encode(text: "query: " + question)
        guard ids.count <= 512 else { throw RAGError.invalid("too_long") }
        let inputIDs = try MLMultiArray(shape: [1, NSNumber(value: ids.count)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: ids.count)], dataType: .int32)
        for i in ids.indices { inputIDs[i] = NSNumber(value: ids[i]); mask[i] = 1 }
        let input = try MLDictionaryFeatureProvider(dictionary: ["input_ids": inputIDs, "attention_mask": mask])
        let output = try model.prediction(from: input)
        guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue,
              embedding.shape == [1, 384], embedding.dataType == .float32 else { throw RAGError.invalid("Invalid Core ML embedding") }
        return ((0..<384).map { embedding[$0].floatValue }, ids)
    }
}
