#!/usr/bin/env python3
"""固定E5模型、无截断编码、CPU校准和官方mean-pooling对照。"""

import argparse
import importlib.metadata
import json
import os
import platform
import statistics
import time
from pathlib import Path

import numpy as np
import torch
from sentence_transformers import SentenceTransformer

from prepare_environment import MODEL_ID, REVISION, ROOT, TOKENIZER_FILES, sha256

MODEL_DIR = ROOT / ".cache" / "e5-model"
MODEL_MANIFEST = ROOT / "embedding-model.json"
RUNTIME = ROOT / "embedding-runtime.json"
DIMENSION = 384
MAX_TOKENS = 512
MODEL_FILES = TOKENIZER_FILES + ["modules.json", "sentence_bert_config.json",
                                "1_Pooling/config.json", "model.safetensors"]


def encode(model, texts, batch_size=16, progress=False):
    if not texts:
        return np.empty((0, DIMENSION), dtype=np.float32)
    if any(not t.startswith(("query: ", "passage: ")) for t in texts):
        raise ValueError("编码输入必须显式携带query: 或passage: 前缀")
    lengths = [len(ids) for ids in model.tokenizer(texts, add_special_tokens=True,
                                                truncation=False, verbose=False)["input_ids"]]
    if max(lengths) > MAX_TOKENS:
        raise ValueError(f"输入最长{max(lengths)} tokens，超过512；拒绝静默截断")
    vectors = model.encode(texts, batch_size=batch_size, prompt="", normalize_embeddings=True,
                           convert_to_numpy=True, precision="float32", show_progress_bar=progress)
    vectors = np.asarray(vectors, dtype=np.float32)
    if vectors.shape != (len(texts), DIMENSION) or not np.isfinite(vectors).all():
        raise ValueError("向量维度或数值无效")
    if not np.allclose(np.linalg.norm(vectors, axis=1), 1, atol=2e-5):
        raise ValueError("向量没有正确归一化")
    return vectors


def load_model(verify_files=True):
    if verify_files:
        manifest = json.loads(MODEL_MANIFEST.read_text())
        if manifest["model_id"] != MODEL_ID or manifest["revision"] != REVISION:
            raise ValueError("模型revision不匹配")
        for name, version in manifest["packages"].items():
            if importlib.metadata.version(name) != version:
                raise ValueError(f"编码依赖版本变化: {name}；请重新检查模型并构建资源")
        for name, digest in manifest["files"].items():
            if sha256(MODEL_DIR / name) != digest:
                raise ValueError(f"模型文件校验失败: {name}")
    threads = json.loads(RUNTIME.read_text())["selected_threads"] if RUNTIME.exists() else 4
    torch.set_num_threads(min(threads, os.cpu_count() or 1))
    model = SentenceTransformer(str(MODEL_DIR), device="cpu", local_files_only=True,
                                trust_remote_code=False)
    model.float().eval()
    if model.max_seq_length != MAX_TOKENS or model.get_embedding_dimension() != DIMENSION:
        raise ValueError("E5编码契约变化")
    return model


def prepare(download=False):
    if download:
        from huggingface_hub import snapshot_download
        snapshot_download(MODEL_ID, revision=REVISION, allow_patterns=MODEL_FILES,
                          local_dir=MODEL_DIR, token=False)
    files = {name: sha256(MODEL_DIR / name) for name in MODEL_FILES}
    tokenizer_files = json.loads((ROOT / "environment.json").read_text())["tokenizer"]["files"]
    if any(files[name] != digest for name, digest in tokenizer_files.items()):
        raise ValueError("完整模型的tokenizer与分块用tokenizer不一致")
    model = load_model(verify_files=False)
    smoke = ["query: 冈部为什么叫你助手？", "passage: Kurisu objects to the nickname Christina."]
    reference_inputs = model.tokenizer(smoke, padding=True, truncation=False, return_tensors="pt")
    with torch.inference_mode():
        hidden = model[0].auto_model(**reference_inputs).last_hidden_state
        mask = reference_inputs["attention_mask"].unsqueeze(-1).to(hidden.dtype)
        pooled = (hidden * mask).sum(1) / mask.sum(1).clamp(min=1)
        reference = torch.nn.functional.normalize(pooled, p=2, dim=1).numpy()
    actual = encode(model, smoke)
    np.testing.assert_allclose(actual, reference, atol=1e-5, rtol=1e-4)
    timings = []
    passages = ["passage: 红莉栖要求冈部使用自己的真实姓名。" * 1 + "英文证据：Kurisu: My name is Kurisu! " * 16] * 16
    for threads in [n for n in [1, 2, 4, 8] if n <= (os.cpu_count() or 1)]:
        torch.set_num_threads(threads)
        encode(model, smoke)  # warm-up，不计入延迟
        query_times = []
        for _ in range(3):
            start = time.perf_counter()
            encode(model, smoke[:1])
            query_times.append((time.perf_counter() - start) * 1000)
        start = time.perf_counter()
        encode(model, passages)
        timings.append({"threads": threads, "query_median_ms": statistics.median(query_times),
                        "batch16_ms": (time.perf_counter() - start) * 1000})
    runtime = {"device": "cpu", "dtype": "float32", "machine": platform.machine(),
               "logical_cpu_count": os.cpu_count(),
               "selected_threads": min(timings, key=lambda t: t["query_median_ms"])["threads"],
               "build_threads": min(timings, key=lambda t: t["batch16_ms"])["threads"],
               "calibration": timings, "note_zh": "短查询热启动延迟的本机起点；不是其他机器的性能承诺。"}
    RUNTIME.write_text(json.dumps(runtime, ensure_ascii=False, indent=2) + "\n")
    manifest = {"model_id": MODEL_ID, "revision": REVISION, "files": files,
                "dimension": DIMENSION, "max_tokens": MAX_TOKENS,
                "pooling": "attention_mask_mean", "normalize_embeddings": True,
                "dtype": "float32", "device": "cpu", "prefixes": {"query": "query: ", "passage": "passage: "},
                "packages": {n: importlib.metadata.version(n) for n in
                             ["sentence-transformers", "transformers", "torch", "numpy"]},
                "reference_pooling_max_absolute_error": float(np.max(np.abs(actual - reference))),
                "reference_pooling_check": "passed", "tokenizer_matches_chunking": True}
    MODEL_MANIFEST.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({"model": MODEL_ID, "revision": REVISION, "checks": "passed", **runtime},
                     ensure_ascii=False, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--download", action="store_true", help="下载固定revision；默认仅检查本地文件")
    prepare(parser.parse_args().download)
