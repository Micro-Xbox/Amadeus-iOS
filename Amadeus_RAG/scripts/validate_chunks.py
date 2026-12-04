#!/usr/bin/env python3
"""离线核对已保存分块的输入版本、文件哈希、证据、范围、长度及覆盖。"""

import json

from build_chunks import OUTPUT, load_inputs, load_tokenizer, validate_chunks
from prepare_environment import sha256
from validate_review import ROOT, require, validate


def read_jsonl(path):
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]


def check():
    validate()
    manifest = json.loads((OUTPUT / "build-manifest.json").read_text())
    require(manifest["build_kind"] == "development_review_only", "构建类型错误")
    require(manifest["production_allowed_record_ids"] == [], "候选构建意外批准正式记录")
    require(not manifest["embedding_executed"] and not manifest["vector_index_created"], "阶段状态错误")
    for name, digest in manifest["input_sha256"].items():
        require(sha256(ROOT / name) == digest, f"输入已变化，需要重建: {name}")
    for name, digest in manifest["output_sha256"].items():
        require(sha256(OUTPUT / name) == digest, f"生成文件已变化: {name}")
    records, turns, parents, source_lines, _ = load_inputs()
    chunks = read_jsonl(OUTPUT / "chunks.jsonl")
    report = validate_chunks(chunks, records, turns, load_tokenizer(), source_lines)
    coverage = json.loads((OUTPUT / "coverage.json").read_text())
    require([d["source_record_id"] for d in coverage["records"]] == [r["id"] for r in records], "事实去向缺失或重复")
    require([d["turn_id"] for d in coverage["turns"]] == [t["id"] for t in turns], "发言去向缺失或重复")
    chunk_map = {c["id"]: c for c in chunks}
    covered = []
    for row in coverage["records"]:
        for chunk_id in row["chunk_ids"]:
            require(chunk_map[chunk_id]["source_record_id"] == row["source_record_id"], "片段父记录错位")
            covered.append(chunk_id)
    require(covered == [c["id"] for c in chunks], "片段去向缺失或重复")
    referenced = {tid for c in chunks for tid in c["turn_ids"]}
    for row in coverage["turns"]:
        require(row["referenced_by_chunk_metadata"] == (row["turn_id"] in referenced), "发言覆盖标志错误")
    require(any(c["source_record_id"] == "sg-fact-b-0118"
                and "sg_reunion_vague_memory" in c["response_rule_ids"] for c in chunks), "已确认SG模糊反应遗漏")
    require(not any(c["source_record_id"] == "sg-fact-b-0119" for c in chunks), "已撤回主观扩展重新出现")
    require((OUTPUT / "response_rules.json").read_bytes() == (ROOT / "review-v1/response_rules.json").read_bytes(), "回答规则变化")
    require(len(chunks) == manifest["summary"]["chunk_count"], "清单数量错误")
    print(json.dumps({**report, "input_and_output_hashes": "passed",
                      "fact_dispositions_verified": len(records), "turn_dispositions_verified": len(turns)},
                     ensure_ascii=False, indent=2))


if __name__ == "__main__":
    check()
