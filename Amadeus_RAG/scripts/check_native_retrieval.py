#!/usr/bin/env python3
"""独立验证Swift资源拒绝机制、输入拒绝和无累加误差的阈值比较。"""

import json
import shutil
import subprocess
import tempfile
from pathlib import Path

import numpy as np

from build_chunks import dump_json, dump_jsonl
from prepare_environment import ROOT, sha256
from retrieve import load_bundle, Retriever

OUTPUT = ROOT / "swift-retrieval-v1"
BINARY = ROOT / "swift-tools/.build/release/e5-check"


def execute(root, *args):
    return subprocess.run([str(BINARY), "retrieve", "--root", str(root), *map(str, args)], capture_output=True, text=True)


def check():
    folder, manifest, chunks, vectors = load_bundle()
    original_digest = sha256(folder / "manifest.json")
    checks = []
    with tempfile.TemporaryDirectory(prefix="amadeus-native-check-") as temporary:
        temp = Path(temporary)
        def copy_resource():
            target = temp / "resource"
            if target.exists(): shutil.rmtree(target)
            (target / "embedding-v1/bundles").mkdir(parents=True)
            shutil.copytree(folder, target / "embedding-v1/bundles" / folder.name)
            shutil.copyfile(ROOT / "embedding-v1/current.json", target / "embedding-v1/current.json")
            shutil.copyfile(ROOT / "embedding-model.json", target / "embedding-model.json")
            shutil.copyfile(ROOT / "requirements.lock.txt", target / "requirements.lock.txt")
            (target / "scripts").mkdir()
            shutil.copyfile(ROOT / "scripts/embedding_model.py", target / "scripts/embedding_model.py")
            return target, target / "embedding-v1/bundles" / folder.name
        def reseal(target, bundle, changed):
            m = json.loads((bundle / "manifest.json").read_text())
            for name in changed: m["files"][name] = sha256(bundle / name)
            dump_json(bundle / "manifest.json", m)
            p = json.loads((target / "embedding-v1/current.json").read_text())
            p["manifest_sha256"] = sha256(bundle / "manifest.json")
            dump_json(target / "embedding-v1/current.json", p)
        for mode in ["valid", "tampered_vector", "truncated_vector", "wrong_dimension", "wrong_rows", "bad_authorization",
                     "nonfinite_vector", "missing_rule", "missing_persona", "escaped_path"]:
            target, bundle = copy_resource()
            changed = []
            if mode == "tampered_vector":
                data = bytearray((bundle / "vectors.f32").read_bytes()); data[0] ^= 1
                (bundle / "vectors.f32").write_bytes(data)  # 保持旧哈希，必须拒绝。
            elif mode == "truncated_vector":
                (bundle / "vectors.f32").write_bytes((bundle / "vectors.f32").read_bytes()[:-4]); changed = ["vectors.f32"]
            elif mode == "wrong_dimension":
                m = json.loads((bundle / "manifest.json").read_text()); m["dimension"] = 383
                dump_json(bundle / "manifest.json", m); changed = ["persona.json"]
            elif mode == "wrong_rows":
                rows = [json.loads(s) for s in (bundle / "chunks.jsonl").read_text().splitlines()]
                rows[0]["vector_row"] = 1; dump_jsonl(bundle / "chunks.jsonl", rows); changed = ["chunks.jsonl"]
            elif mode == "bad_authorization":
                a = json.loads((bundle / "authorization.json").read_text()); a["chunk_ids"].pop()
                dump_json(bundle / "authorization.json", a); changed = ["authorization.json"]
            elif mode == "nonfinite_vector":
                data = bytearray((bundle / "vectors.f32").read_bytes()); data[:4] = bytes.fromhex("0000c07f")
                (bundle / "vectors.f32").write_bytes(data); changed = ["vectors.f32"]
            elif mode == "missing_rule":
                r = json.loads((bundle / "response_rules.json").read_text()); r["rules"] = []
                dump_json(bundle / "response_rules.json", r); changed = ["response_rules.json"]
            elif mode == "missing_persona":
                dump_json(bundle / "persona.json", {}); changed = ["persona.json"]
            elif mode == "escaped_path":
                p = json.loads((target / "embedding-v1/current.json").read_text()); p["path"] = "../outside"
                dump_json(target / "embedding-v1/current.json", p)
            if changed: reseal(target, bundle, changed)
            r = execute(target, "--audit-only")
            passed = (r.returncode == 0) == (mode == "valid")
            checks.append({"id": mode, "passed": passed, "exit_code": r.returncode, "message": r.stderr.strip()})
        # 单位基向量只有一个非零分量：点积无累加舍入，专门验证Double阈值语义。
        retriever = Retriever()
        basis = np.zeros(384, dtype=np.float32); basis[0] = 1
        baseline = retriever.search("阈值比较", query_vector=basis, view="kurisu", mode="dense")
        score = baseline["facts"][0]["score"]
        cases = [{"id": f"double-threshold-{i}", "question": "阈值比较", "view": "kurisu", "mode": "dense",
                  "min_score": threshold, "query_vector": basis.tolist()}
                 for i, threshold in enumerate([score-1e-9, score, score+1e-9])]
        input_path, output_path = temp / "threshold.jsonl", temp / "threshold-results.jsonl"
        dump_jsonl(input_path, cases)
        r = execute(ROOT, "--input", input_path, "--output", output_path, "--reference-vectors")
        assert r.returncode == 0, r.stderr
        rows = [json.loads(s) for s in output_path.read_text().splitlines()]
        for c, row in zip(cases, rows):
            expected = retriever.search(c["question"], query_vector=basis, view="kurisu", mode="dense", min_score=c["min_score"])
            passed = all([h["id"] for h in row["result"][key]] == [h["id"] for h in expected[key]] for key in ["facts", "dialogue_examples"])
            checks.append({"id": c["id"], "passed": passed})
        for name, change in [("bad_dimension", {"query_vector": [1]}), ("bad_norm", {"query_vector": [0]*384}),
                             ("bad_view", {"view": "unknown"}), ("bad_mode", {"mode": "unknown"}), ("empty_query", {"question": " "})]:
            case = {**cases[0], **change}; dump_jsonl(input_path, [case])
            r = execute(ROOT, "--input", input_path, "--output", output_path, "--reference-vectors")
            checks.append({"id": name, "passed": r.returncode != 0, "message": r.stderr.strip()})
    report = {"checks": checks, "passed": sum(c["passed"] for c in checks), "total": len(checks),
              "script_sha256": sha256(Path(__file__)), "binary_sha256": sha256(BINARY),
              "original_bundle_unchanged": sha256(folder / "manifest.json") == original_digest and
                  all(sha256(folder / name) == digest for name, digest in manifest["files"].items())}
    dump_json(OUTPUT / "validation-checks.json", report)
    print(json.dumps({"passed": report["passed"], "total": report["total"]}))
    assert report["passed"] == report["total"]
    assert report["original_bundle_unchanged"]


if __name__ == "__main__": check()
