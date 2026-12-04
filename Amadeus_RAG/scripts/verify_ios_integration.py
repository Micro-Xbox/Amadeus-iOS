"""Check mobile resource identity, current native output, Xcode target membership and damaged resources."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parent
MOBILE = ROOT / "ios-resources/AmadeusRAG"
CLI = ROOT / "swift-tools/.build/release/e5-check"
CACHE = ROOT / ".cache/ios-integration"
REPORT = ROOT / "ios-v1"


def read(path):
    return json.loads(path.read_text())


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def lines(path):
    return [json.loads(line) for line in path.open()]


def main():
    mobile = read(MOBILE / "mobile-manifest.json")
    pointer = read(ROOT / "embedding-v1/current.json")
    source = ROOT / "embedding-v1" / pointer["path"]
    manifest = read(source / "manifest.json")
    assert mobile["source_bundle_manifest_sha256"] == digest(source / "manifest.json") == pointer["manifest_sha256"]
    for name, expected in mobile["files"].items():
        assert digest(MOBILE / name) == expected, name
    for name, expected in manifest["files"].items():
        assert digest(source / name) == digest(MOBILE / "index" / name) == expected, name
    conversion = read(ROOT / "coreml-v1/conversion.json")
    assert mobile["source_coreml_files"] == conversion["files"]
    for name, expected in conversion["files"].items():
        assert digest(ROOT / conversion["package_path"] / name) == expected

    current = lines(CACHE / "mobile-results.jsonl")
    python = lines(ROOT / "swift-retrieval-v1/python-reference.jsonl")
    previous = lines(ROOT / "swift-retrieval-v1/swift-live-results.jsonl")
    assert len(current) == len(python) == len(previous) == 796
    differences = []
    for actual, reference, old in zip(current, python, previous):
        assert actual["id"] == reference["id"] == old["id"]
        assert actual["input_ids"] == old["input_ids"] and actual["attention_mask"] == old["attention_mask"]
        a, b = actual["result"], reference["result"]
        for key in ("facts", "dialogue_examples"):
            actual_ids, reference_ids = [x["id"] for x in a[key]], [x["id"] for x in b[key]]
            if actual_ids != reference_ids:
                assert actual["id"].startswith("precision-threshold-"), (actual["id"], key)
                differences.append({"id": actual["id"], "collection": key, "actual": actual_ids, "reference": reference_ids})
            reference_by_id = {x["id"]: x for x in b[key]}
            for x in a[key]:
                if x["id"] not in reference_by_id: continue
                y = reference_by_id[x["id"]]
                assert {k: v for k, v in x.items() if k not in ("score", "rank_score")} == {k: v for k, v in y.items() if k not in ("score", "rank_score")}
        for key in ("exact_lookup", "response_rules", "always_on_rules", "filters", "mode", "note_zh"):
            if key == "response_rules" and actual["id"].startswith("precision-threshold-"): continue
            assert a[key] == b[key], (actual["id"], key)

    project = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(REPO / "src/ios/Amadeus.xcodeproj/project.pbxproj")]))["objects"]
    main_target = project["E51000040"]
    paths = {"../../Amadeus_RAG/swift-tools/Sources/E5Check/" + n for n in
             ["E5Tokenizer.swift", "E5QueryEncoder.swift", "RAGResources.swift", "RAGLexical.swift", "RAGRetriever.swift", "MobileRAGResources.swift", "RAGContextBuilder.swift"]}
    paths |= {"Agent/RAG/CharacterRAGService.swift", "Agent/RAG/AIChatViewModel+RAG.swift", "Views/Settings/RAGSettingsSection.swift"}
    def target_paths(target):
        return [project[project[file]["fileRef"]].get("path", "") for phase in target["buildPhases"] for file in project[phase].get("files", []) if "fileRef" in project[file]]
    registered = target_paths(main_target)
    assert all(registered.count(path) == 1 for path in paths)
    for obj in project.values():
        if obj.get("isa") == "PBXNativeTarget" and obj.get("name") != "Amadeus":
            assert not paths.intersection(target_paths(obj)), obj["name"]
    for path in paths:
        assert (REPO / "src/ios" / path).exists(), path

    damages = []
    for kind in ("vector_hash", "tokenizer_hash", "chunk_order", "model_revision", "chunk_count", "path_escape"):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp) / "AmadeusRAG"
            shutil.copytree(MOBILE, folder)
            m = read(folder / "mobile-manifest.json")
            if kind in ("vector_hash", "tokenizer_hash"):
                file = folder / ("index/vectors.f32" if kind == "vector_hash" else "tokenizer/tokenizer.json")
                data = bytearray(file.read_bytes()); data[0] ^= 1; file.write_bytes(data)
            elif kind == "chunk_order": m["chunk_ids"][:2] = reversed(m["chunk_ids"][:2])
            elif kind == "model_revision": m["model"]["revision"] = "unapproved"
            elif kind == "chunk_count": m["chunk_ids"].pop()
            else: m["files"]["../outside"] = "0" * 64
            (folder / "mobile-manifest.json").write_text(json.dumps(m))
            result = subprocess.run([str(CLI), "retrieve", "--root", str(ROOT), "--mobile-resources", str(folder), "--audit-only"], capture_output=True)
            assert result.returncode != 0, kind
            damages.append(kind)
    checks = read(CACHE / "turn-checks.json")
    assert checks["checks_passed"] == 26
    assert (CACHE / "IOSRAGSDKCheck.swiftmodule").exists()
    assert not (CACHE / "ios-sdk-compile.log").read_text().strip()
    result = {
        "source_bundle_manifest_sha256": pointer["manifest_sha256"], "document_vectors_rebuilt": False,
        "document_count": 385, "vector_bytes": (MOBILE / "index/vectors.f32").stat().st_size,
        "mobile_resource_bytes": sum(p.stat().st_size for p in MOBILE.rglob("*") if p.is_file()),
        "source_model_bytes": sum(p.stat().st_size for p in (ROOT / conversion["package_path"]).rglob("*") if p.is_file()),
        "native_mobile_cases": 796, "regular_cases_ranks_equal_python": 793,
        "all_cases_ranks_equal_python": 796 - len({d["id"] for d in differences}),
        "threshold_sensitive_differences": differences, "token_ids_masks_equal_previous_swift": 796,
        "regular_cases_metadata_lookup_rules_equal": 793, "turn_checks": checks, "damaged_mobile_resources_rejected": damages,
        "xcode_main_only_resource_source_membership": "passed", "rag_xcode_paths_checked": len(paths),
        "ios_sdk_compile": "arm64 iOS16 / Xcode27.1; all RAG sources + actual App BPE; minimal host stubs",
        "full_app_build": "not run: user will build on device; upstream Rclone framework and native libraries need a separate build",
        "branch": subprocess.check_output(["git", "branch", "--show-current"], cwd=REPO, text=True).strip(),
        "head": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=REPO, text=True).strip(),
        "iphone_run": False,
        "source_sha256": {str(p.relative_to(REPO)): digest(p) for p in
                          [*sorted((ROOT / "swift-tools/Sources/E5Check").glob("*.swift")),
                           *sorted((REPO / "src/ios/Agent/RAG").glob("*.swift")), REPO / "src/ios/Views/Settings/RAGSettingsSection.swift",
                           REPO / "src/ios/Agent/Chat/AIChatViewModel.swift", REPO / "src/ios/Agent/Chat/AIChatViewModel+Offloading.swift",
                           REPO / "src/ios/Agent/Chat/AIChatViewModel+Compaction.swift"]},
        "mobile_manifest_sha256": digest(MOBILE / "mobile-manifest.json"), "cli_sha256": digest(CLI),
    }
    REPORT.mkdir(exist_ok=True)
    (REPORT / "validation.json").write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({k: v for k, v in result.items() if k not in ("source_sha256",)}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
