#!/usr/bin/env python3
"""生成同一份 Python/Swift 分词与 Core ML smoke 对照输入，保留原92题不变。"""

import json
import shutil
import random

import numpy as np

from build_chunks import dump_json, dump_jsonl
from embedding_model import encode, load_model
from prepare_environment import ROOT, sha256
from retrieve import load_bundle, read_jsonl

OUTPUT = ROOT / "swift-v1"


def prepare():
    OUTPUT.mkdir(exist_ok=True)
    model = load_model()
    tokenizer = model.tokenizer
    # Transformers 5会在加载时重建XLM-R管线；导出运行中的配置而非直接复制原JSON。
    effective = ROOT / ".cache/e5-swift-tokenizer"
    effective.mkdir(exist_ok=True)
    tokenizer.backend_tokenizer.save(str(effective / "tokenizer.json"))
    shutil.copyfile(ROOT / ".cache/e5-model/tokenizer_config.json", effective / "tokenizer_config.json")
    folder, manifest, chunks, vectors = load_bundle()
    original = read_jsonl(ROOT / "coreml-v1/tokenizer-golden.jsonl")
    query_vectors = np.load(ROOT / "coreml-v1/query-vectors.npz")["pytorch"]
    rows = []
    for i, case in enumerate(original):
        actual = tokenizer(case["text"], return_tensors="np", truncation=False)
        assert actual["input_ids"].tolist() == case["input_ids"]
        assert actual["attention_mask"].tolist() == case["attention_mask"]
        rows.append({**case, "suite": "query_" + case["suite"], "expected_embedding": query_vectors[i].tolist()})
    for chunk, vector in zip(chunks, vectors):
        rows.append({"id": chunk["id"], "suite": "passage", "text": chunk["embedding_input"],
                     "expected_embedding": vector.tolist()})
    samples = ["", " ", "   ", "\t\n\r", "你的＠ｃｈ网名是什么？", "栗悟饭とカメハメ波",
               "Christina! 助手！", "El Psy Kongroo", "é e\u0301", "가 가", "\u00adsoft hyphen",
               "a\u200bb\u200dc", "a\u00a0b\u202fc", "\u0000a\u0001b\u000bc", "a\u0085b",
               "～〜﹏", "ｶﾞ ㍿ ① ﬃ K Å", "👩‍🔬🧪😀", "𠮷𠀀\U0001fae8", "<s>Kurisu</s>",
               "<pad> <unk> <mask>", "a<mask>b", "a  <mask>   b", "<s><s></s>",
               "中文\nEnglish\t日本語", "a\ufeffb\ufffdc", "a\u2028b\u2029c", "a\u1680b\u2581c",
               "\U0001d400 math ² Ⅳ", "\u034f combining \ufe0f", "A\u030a é É", "قرآن हिंदी ไทย"]
    for i, text in enumerate(samples):
        rows.append({"id": f"unicode-{i:02d}", "suite": "unicode", "text": "query: " + text})
    for i, text in enumerate(["", " ", "<mask>", "<s>hello</s>"]):
        rows.append({"id": f"raw-{i:02d}", "suite": "raw", "text": text})
    rng = random.Random(26024)
    pool = list("助手Christina \t\n<ｍａｓｋ>👩‍🔬é\u0301가〜～\u00ad")
    pool += [chr(rng.choice([0x300, 0x600, 0x900, 0x1100, 0x2000, 0x3000, 0x1F600])+rng.randrange(64)) for _ in range(128)]
    for i in range(128):
        rows.append({"id": f"sampled-{i:03d}", "suite": "sampled_unicode",
                     "text": "query: " + "".join(rng.choices(pool, k=24))})
    for length in [511, 512]:
        text = "query: " + "a " * (length-5)
        assert len(tokenizer(text)["input_ids"]) == length
        rows.append({"id": f"boundary-{length}", "suite": "boundary", "text": text,
                     "expected_embedding": encode(model, [text])[0].tolist()})
    for length in [32, 128, 512]:
        for i, text in enumerate([original[0]["text"], "query: 你的＠ｃｈ网名是什么？", "query: <pad> 助手"]):
            rows.append({"id": f"pad-{length}-{i}", "suite": "padding", "text": text, "padding_length": length,
                         "expected_embedding": encode(model, [text])[0].tolist()})
    rows += [{"id": "without-specials", "suite": "specials", "text": "query: 助手", "add_special_tokens": False},
             {"id": "too-long", "suite": "rejection", "text": "query: " + "助手 " * 600},
             {"id": "padding-too-short", "suite": "rejection", "text": original[0]["text"], "padding_length": 2},
             {"id": "padding-too-large", "suite": "rejection", "text": "query: 助手", "padding_length": 513}]
    for row in rows:
        inputs = tokenizer(row["text"], truncation=False, add_special_tokens=row.get("add_special_tokens", True))
        count = len(inputs["input_ids"])
        if count > 512:
            row["expected_error"] = "too_long"
            continue
        length = row.get("padding_length")
        if length is not None and not count <= length <= 512:
            row["expected_error"] = "invalid_padding"
            continue
        if length is not None:
            inputs = tokenizer(row["text"], truncation=False, padding="max_length", max_length=length,
                               add_special_tokens=row.get("add_special_tokens", True))
        row["input_ids"] = [inputs["input_ids"]]
        row["attention_mask"] = [inputs["attention_mask"]]
    dump_jsonl(OUTPUT / "fixtures.jsonl", rows)
    dump_json(OUTPUT / "fixtures-manifest.json", {
        "cases": len(rows), "embedding_cases": sum("expected_embedding" in row for row in rows),
        "source_golden_sha256": sha256(ROOT / "coreml-v1/tokenizer-golden.jsonl"),
        "source_query_vectors_sha256": sha256(ROOT / "coreml-v1/query-vectors.npz"),
        "source_bundle_manifest_sha256": sha256(folder / "manifest.json"),
        "fixtures_sha256": sha256(OUTPUT / "fixtures.jsonl"), "model": manifest["model"],
        "script_sha256": sha256(ROOT / "scripts/prepare_swift_checks.py"),
        "pad_token_id": tokenizer.pad_token_id, "padding_side": tokenizer.padding_side,
        "effective_tokenizer_path": str(effective.relative_to(ROOT)),
        "effective_tokenizer_files": {p.name: sha256(p) for p in sorted(effective.iterdir())},
    })
    print(json.dumps({"cases": len(rows), "embedding_cases": sum("expected_embedding" in r for r in rows),
                      "pad_token_id": tokenizer.pad_token_id, "padding_side": tokenizer.padding_side}))


if __name__ == "__main__":
    prepare()
