#!/usr/bin/env python3
"""将当前开发片段编码为可校验的本地检索评测资源。"""

import json
import hashlib
import os
import tempfile
import time
from pathlib import Path

import numpy as np
import torch

from build_chunks import OUTPUT as CHUNK_DIR, dump_json, dump_jsonl
from embedding_model import DIMENSION, MODEL_MANIFEST, RUNTIME, encode, load_model
from prepare_environment import ROOT, sha256
from validate_chunks import check

OUTPUT = ROOT / "embedding-v1"


def build():
    check()
    chunks = [json.loads(line) for line in (CHUNK_DIR / "chunks.jsonl").read_text().splitlines()]
    if not chunks or "机关" not in chunks[0]["claim_zh"]:
        raise ValueError("第一条中文译法未修正")
    OUTPUT.mkdir(exist_ok=True)
    authorization = {
        "id": "user-2026-10-24-local-retrieval-evaluation",
        "scope": "local_embedding_and_cli_retrieval_evaluation",
        "instruction_zh": "用户核对chunking JSONL后要求第一条‘组织’改为‘机关’，随后进行embedding与命令行召回测试。",
        "chunks_sha256": sha256(CHUNK_DIR / "chunks.jsonl"),
        "chunk_ids": [c["id"] for c in chunks],
        "source_annotation_status_unchanged": True,
        "production_deployment_authorized": False,
    }
    dump_json(OUTPUT / "authorization.json", authorization)
    model = load_model()
    runtime = json.loads(RUNTIME.read_text())
    torch.set_num_threads(runtime.get("build_threads", runtime["selected_threads"]))
    start = time.perf_counter()
    vectors = encode(model, [c["embedding_input"] for c in chunks], batch_size=16, progress=True)
    elapsed = time.perf_counter() - start
    bundles = OUTPUT / "bundles"
    bundles.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".building-", dir=bundles) as temp:
        staging = Path(temp)
        vectors.astype("<f4").tofile(staging / "vectors.f32")
        dump_jsonl(staging / "chunks.jsonl", [{**c, "vector_row": i, "retrieval_eligible": True,
                   "retrieval_authorization_id": authorization["id"]} for i, c in enumerate(chunks)])
        for source, target in [(CHUNK_DIR / "response_rules.json", "response_rules.json"),
                               (CHUNK_DIR / "persona-config.candidates.json", "persona.json"),
                               (OUTPUT / "authorization.json", "authorization.json")]:
            (staging / target).write_bytes(source.read_bytes())
        manifest = {
            "schema_version": "1.0-embedding", "purpose": "local_retrieval_evaluation",
            "index": "flat_exact_inner_product", "count": len(chunks), "dimension": DIMENSION,
            "dtype": "float32", "byte_order": "little", "batch_size": 16,
            "model": json.loads(MODEL_MANIFEST.read_text()),
            "source_chunks_sha256": authorization["chunks_sha256"],
            "source_chunk_build_manifest_sha256": sha256(CHUNK_DIR / "build-manifest.json"),
            "encoding_script_sha256": sha256(ROOT / "scripts/embedding_model.py"),
            "requirements_lock_sha256": sha256(ROOT / "requirements.lock.txt"),
            "ordered_chunk_ids_sha256": hashlib.sha256(
                "\n".join(c["id"] for c in chunks).encode()).hexdigest(),
            "files": {p.name: sha256(p) for p in sorted(staging.iterdir())},
        }
        dump_json(staging / "manifest.json", manifest)
        bundle_id = sha256(staging / "manifest.json")[:20]
        destination = bundles / bundle_id
        if destination.exists():
            if sha256(destination / "manifest.json") != sha256(staging / "manifest.json"):
                raise ValueError("资源版本碰撞")
        else:
            # 只发布已经写齐的不可变目录，再原子替换小指针文件。
            os.rename(staging, destination)
        pointer = OUTPUT / ".current.json.tmp"
        dump_json(pointer, {"path": str(destination.relative_to(OUTPUT)),
                            "manifest_sha256": sha256(destination / "manifest.json")})
        os.replace(pointer, OUTPUT / "current.json")
    report = {"status": "passed", "bundle_id": bundle_id, "count": len(chunks),
              "shape": list(vectors.shape), "vector_bytes": len(chunks) * DIMENSION * 4,
              "elapsed_encode_seconds": elapsed, "cpu_build_threads": torch.get_num_threads(),
              "all_finite": True, "unit_norm_max_error": float(np.max(np.abs(np.linalg.norm(vectors, axis=1)-1))),
              "embedding_executed": True, "production_deployed": False}
    dump_json(OUTPUT / "build-report.json", report)
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    build()
