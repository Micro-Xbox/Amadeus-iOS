"""Run production RAG service/tool code with a minimal macOS chat host.

The deterministic backend pauses inference to test switch/cancel races. The
native backend uses the actual Core ML model, mobile bundle and App tokenizer.
No cloud API or credentials are used. Full UI/type checking is done by Xcode.
"""
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parent
IOS = REPO / "src/ios"
CACHE = ROOT / ".cache/dynamic-rag"
FIXTURE = ROOT / "ios-v1/tests/DynamicRAGChecks.swift"
SHARED = ROOT / "swift-tools/Sources/E5Check"

HOST = r'''
import Foundation
import CoreFoundation
import Combine
struct AppLogger {
    init(category: String) {}
    func info(_ text: String) {}
    func error(_ text: String) {}
}
struct UIImage {
    var size = CGSize(width: 0, height: 0)
    var scale: CGFloat = 1
    init?(data: Data) { return nil }
}
enum AgentContentPart {
    case text(String)
    case toolUse(String, String, [String: Any], String)
    case toolResult(String, String, String, String, Data?, String, String, String, String)
    case imageData(Data, String, String)
}
struct LLMModel {}
struct Entry { let model = LLMModel() }
struct HostMessage {
    enum Role { case user, assistant }
    let id = UUID()
    let role: Role = .user
    var isQueued = false
    let content: String = "test"
}
@MainActor final class AIChatViewModel {
    var helperConfig: Bool?
    var sessionId: String? = UUID().uuidString
    var messages = [HostMessage()]
    var ragTurn: RAGTurnState?
    let selectedModel = LLMModel()
    func resolveCurrentEntry() -> Entry? { Entry() }
    func effectiveContextWindow(for model: LLMModel) -> Int { 32_768 }
}
'''
FAKE = r'''
typealias RAGObject = [String: Any]
enum RAGError: Error { case invalid(String) }
final class PauseGate: @unchecked Sendable {
    static let shared = PauseGate()
    let started = DispatchSemaphore(value: 0)
    let finish = DispatchSemaphore(value: 0)
}
struct FixtureResources { let chunks = [1]; let manifestHash = "fixture" }
struct MobileRAGResources {
    let resources = FixtureResources()
    let tokenizerFolder = URL(fileURLWithPath: "/unused")
    let revision = "fixture"
    init(folder: URL) throws {}
}
struct E5QueryEncoder {
    init(tokenizerFolder: URL, compiledModel: URL, revision: String) throws {}
    func encode(question: String) throws -> (ids: [Int], vector: [Float]) {
        if question == "BLOCK" {
            PauseGate.shared.started.signal()
            _ = PauseGate.shared.finish.wait(timeout: .now() + 10)
        }
        return ([1], [0])
    }
}
struct RAGRetriever {
    let resources: FixtureResources
    func denseScores(_ vector: [Float]) throws -> [Float] { [0] }
    func search(_ query: String, vector: [Float]) throws -> RAGObject { [:] }
}
'''


def run(mode):
    folder = CACHE / mode
    resources = folder / "Checks.app/Contents/Resources"
    executable = folder / "Checks.app/Contents/MacOS/checks"
    resources.mkdir(parents=True, exist_ok=True)
    executable.parent.mkdir(parents=True, exist_ok=True)
    (resources.parent / "Info.plist").write_text(
        '<?xml version="1.0"?><plist version="1.0"><dict>'
        '<key>CFBundleExecutable</key><string>checks</string>'
        '<key>CFBundleIdentifier</key><string>local.amadeus.ragchecks</string>'
        '</dict></plist>'
    )
    links = {
        "AmadeusRAG": ROOT / "ios-resources/AmadeusRAG",
        "cl100k_base.tiktoken": IOS / "Shared/cl100k_base.tiktoken",
        "E5SmallFP32.mlmodelc": ROOT / ".cache/ios-integration/E5SmallFP32.mlmodelc",
    }
    for name, target in links.items():
        assert target.exists(), f"Prepare local resource first: {target}"
        link = resources / name
        if link.is_symlink():
            link.unlink()
        link.symlink_to(target, target_is_directory=target.is_dir())
    definitions = (IOS / "Providers/AgentProvider.swift").read_text().split(
        "// MARK: - Canonical Tool Definitions\n", 1
    )[1].split("// MARK: - Agent Messages", 1)[0]
    (folder / "Host.swift").write_text(HOST + definitions + (FAKE if mode == "deterministic" else ""))
    tokenizer = (IOS / "Shared/BPETokenizer.swift").read_text().replace("import UIKit\n", "").replace("import os.log\n", "import CoreFoundation\n")
    (folder / "BPETokenizer.swift").write_text(tokenizer)
    sources = [folder / "Host.swift", folder / "BPETokenizer.swift", FIXTURE,
               IOS / "Agent/RAG/CharacterRAGService.swift", IOS / "Agent/RAG/AIChatViewModel+RAG.swift",
               SHARED / "RAGContextBuilder.swift"]
    if mode == "native":
        sources += [SHARED / name for name in ("E5Tokenizer.swift", "E5QueryEncoder.swift", "RAGResources.swift", "RAGLexical.swift", "RAGRetriever.swift", "MobileRAGResources.swift")]
    command = ["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", "-O"]
    if mode == "deterministic":
        command += ["-D", "FAKE_BACKEND"]
    command += [str(p) for p in sources] + ["-o", str(executable)]
    build = subprocess.run(command, capture_output=True, text=True)
    (folder / "compile.log").write_text(build.stdout + build.stderr)
    assert build.returncode == 0, f"See {folder / 'compile.log'}"
    result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=90)
    (folder / "run.log").write_text(result.stdout + result.stderr)
    assert result.returncode == 0, f"See {folder / 'run.log'}"
    return json.loads(result.stdout)


def main():
    results = {mode: run(mode) for mode in ("deterministic", "native")}
    results["cloud_generation_tested"] = False
    results["resource_manifest_sha256"] = hashlib.sha256(
        (ROOT / "ios-resources/AmadeusRAG/mobile-manifest.json").read_bytes()
    ).hexdigest()
    results["scope"] = "Production service, tool definition, turn snapshot, query encoding/retrieval/context; minimal chat host. UIKit image functions are unused stand-ins."
    report = ROOT / "ios-v1/dynamic-rag-validation.json"
    report.write_text(json.dumps(results, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({k: len(v["checks"]) if isinstance(v, dict) and "checks" in v else v for k, v in results.items()}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
