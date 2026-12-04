#!/usr/bin/env python3
"""检查依赖并下载固定版本的 tokenizer；不下载模型权重或执行 embedding。"""

import hashlib
import importlib.metadata
import json
import platform
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODEL_ID = "intfloat/multilingual-e5-small"
REVISION = "614241f622f53c4eeff9890bdc4f31cfecc418b3"
TOKENIZER_DIR = ROOT / ".cache" / "e5-tokenizer"
TOKENIZER_FILES = ["config.json", "tokenizer.json", "tokenizer_config.json",
                   "special_tokens_map.json", "sentencepiece.bpe.model"]


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def prepare():
    if sys.version_info[:2] != (3, 12):
        raise RuntimeError("请使用 Amadeus_RAG/.venv/bin/python（Python 3.12）")
    subprocess.run([sys.executable, "-m", "pip", "check"], check=True)
    import numpy as np
    import torch
    import sentence_transformers
    from huggingface_hub import snapshot_download
    from transformers import AutoTokenizer

    # 包导入和数值互操作检查；没有创建或运行任何语言模型。
    assert np.array_equal(torch.tensor([1., 2.]).numpy(), np.array([1., 2.]))
    snapshot_download(MODEL_ID, revision=REVISION, allow_patterns=TOKENIZER_FILES,
                      local_dir=TOKENIZER_DIR)
    tokenizer = AutoTokenizer.from_pretrained(TOKENIZER_DIR, local_files_only=True,
                                             trust_remote_code=False)
    smoke_inputs = ["query: 助手这个称呼是谁起的？", "passage: Kurisu objects to Christina."]
    smoke = [{"text": text, "token_count": len(tokenizer(text, add_special_tokens=True,
              truncation=False)["input_ids"])} for text in smoke_inputs]
    assert all(2 < row["token_count"] < 512 for row in smoke)
    report = {
        "python": platform.python_version(), "platform": platform.system(),
        "architecture": platform.machine(),
        "packages": {name: importlib.metadata.version(name) for name in
                     ["sentence-transformers", "transformers", "torch", "numpy", "tokenizers",
                      "huggingface-hub"]},
        "pip_check": "passed", "imports_and_torch_numpy_interop": "passed",
        "tokenizer": {"model_id": MODEL_ID, "revision": REVISION,
                      "local_path": str(TOKENIZER_DIR.relative_to(ROOT)),
                      "class": type(tokenizer).__name__, "is_fast": tokenizer.is_fast,
                      "model_max_length": tokenizer.model_max_length,
                      "files": {name: sha256(TOKENIZER_DIR / name) for name in TOKENIZER_FILES
                                if (TOKENIZER_DIR / name).is_file()}, "smoke_inputs": smoke},
        "model_weights_downloaded_by_this_step": False,
        "embedding_executed": False,
        "limit_zh": "仅验证依赖、数值互操作和分词器；模型加载、编码与召回质量留待分块审核后验证。",
    }
    (ROOT / "environment.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    frozen = subprocess.check_output([sys.executable, "-m", "pip", "freeze"], text=True)
    (ROOT / "requirements.lock.txt").write_text(frozen)
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    prepare()
