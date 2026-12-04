import Foundation

/// 只读移动资源契约。同时兼容完整满血包、脱敏纯中文包与用户自建知识包。
struct MobileRAGResources {
    static let supportedPurposes: Set<String> = [
        "ios_local_trial",
        "ios_sanitized_pack",
        "ios_custom_pack",
        "ios_mobile_pack",
    ]

    let resources: RAGResources
    let tokenizerFolder: URL
    let revision: String
    let compiledModelName: String
    let embeddedCompiledModelURL: URL?
    let packVariant: String
    let isSanitized: Bool

    init(folder: URL) throws {
        let manifest = try ragObject(folder.appendingPathComponent("mobile-manifest.json"))
        guard manifest["schema_version"] as? Int == 1,
              let purpose = manifest["purpose"] as? String,
              Self.supportedPurposes.contains(purpose),
              manifest["compute_precision"] as? String == "FLOAT32",
              manifest["compute_units"] as? String == "CPU_ONLY",
              let compiledName = manifest["compiled_model_name"] as? String,
              compiledName == "E5SmallFP32",
              let model = manifest["model"] as? RAGObject,
              model["model_id"] as? String == "intfloat/multilingual-e5-small",
              model["revision"] as? String == "614241f622f53c4eeff9890bdc4f31cfecc418b3",
              model["dimension"] as? Int == 384, model["max_tokens"] as? Int == 512,
              model["pooling"] as? String == "attention_mask_mean",
              model["normalize_embeddings"] as? Bool == true,
              let prefixes = model["prefixes"] as? [String: String],
              prefixes == ["query": "query: ", "passage": "passage: "],
              let hash = manifest["source_bundle_manifest_sha256"] as? String,
              let ids = manifest["chunk_ids"] as? [String], !ids.isEmpty,
              let files = manifest["files"] as? [String: String],
              ["index/manifest.json", "index/chunks.jsonl", "index/vectors.f32", "index/persona.json",
               "index/response_rules.json", "index/authorization.json", "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json"].allSatisfy({ files[$0] != nil }) else {
            throw RAGError.invalid("Unsupported mobile RAG contract")
        }
        try ragVerify(folder, files)
        resources = try RAGResources(folder: folder.appendingPathComponent("index"), manifestHash: hash, model: model)
        guard resources.chunks.map(\.id) == ids,
              resources.chunks.allSatisfy({ $0.eligible && $0.classification != "quarantine" }) else {
            throw RAGError.invalid("Mobile RAG chunk authorization mismatch")
        }
        tokenizerFolder = folder.appendingPathComponent("tokenizer")
        revision = model["revision"] as! String
        compiledModelName = compiledName
        packVariant = (manifest["pack_variant"] as? String) ?? (purpose == "ios_sanitized_pack" ? "sanitized" : "full")
        isSanitized = (manifest["sanitized"] as? Bool) ?? (purpose == "ios_sanitized_pack")

        let candidateModelURL = folder.appendingPathComponent("\(compiledName).mlmodelc")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidateModelURL.path, isDirectory: &isDir), isDir.boolValue {
            embeddedCompiledModelURL = candidateModelURL
        } else {
            embeddedCompiledModelURL = nil
        }
    }

    /// 导入暂存阶段（staging）一次性流式校验预编译 Core ML 权重哈希，避免运行期 prepare() 重复扫大文件。
    /// Fail-closed：只要磁盘上存在内嵌 `<compiled_model_name>.mlmodelc`，就必须提供非空 `compiled_model_files`，
    /// 且磁盘上该目录内全部非隐藏常规文件集合必须与 `compiled_model_files` 键集合完全一致，再逐一校验 SHA-256。
    static func verifyCompiledModel(folder: URL) throws {
        let manifest = try ragObject(folder.appendingPathComponent("mobile-manifest.json"))
        let compiledName = (manifest["compiled_model_name"] as? String) ?? "E5SmallFP32"
        let modelURL = folder.appendingPathComponent("\(compiledName).mlmodelc")
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let hasEmbeddedModel = fm.fileExists(atPath: modelURL.path, isDirectory: &isDir) && isDir.boolValue

        guard let modelFiles = manifest["compiled_model_files"] as? [String: String], !modelFiles.isEmpty else {
            if hasEmbeddedModel {
                throw RAGError.invalid("Missing or empty compiled_model_files manifest for \(compiledName).mlmodelc")
            }
            return
        }

        if hasEmbeddedModel {
            let folderCanonPath = folder.resolvingSymlinksInPath().standardizedFileURL.path
            let folderPrefix = folderCanonPath.hasSuffix("/") ? folderCanonPath : folderCanonPath + "/"
            var diskFiles = Set<String>()
            if let enumerator = fm.enumerator(
                at: modelURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let entryURL as URL in enumerator {
                    let vals = try entryURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if vals.isSymbolicLink == true {
                        throw RAGError.invalid("Unexpected symbolic link inside \(compiledName).mlmodelc: \(entryURL.lastPathComponent)")
                    }
                    guard vals.isRegularFile == true else { continue }
                    let canonPath = entryURL.resolvingSymlinksInPath().standardizedFileURL.path
                    guard canonPath.hasPrefix(folderPrefix) else {
                        throw RAGError.invalid("Compiled model file escapes pack root: \(entryURL.lastPathComponent)")
                    }
                    let relPath = String(canonPath.dropFirst(folderPrefix.count))
                    diskFiles.insert(relPath)
                }
            }
            let manifestKeys = Set(modelFiles.keys)
            if diskFiles != manifestKeys {
                let unlisted = diskFiles.subtracting(manifestKeys).sorted()
                let missing = manifestKeys.subtracting(diskFiles).sorted()
                throw RAGError.invalid(
                    "Compiled model file set mismatch for \(compiledName).mlmodelc (unlisted=\(unlisted.count), missing=\(missing.count))"
                )
            }
        }

        try ragVerify(folder, modelFiles)
    }
}
