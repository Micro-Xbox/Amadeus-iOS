#!/usr/bin/env python3
"""为完整Swift检索移植固定同向量对照、全库查询和过滤/词条探针。"""

import json
from pathlib import Path

from build_chunks import dump_json, dump_jsonl
from embedding_model import encode
from prepare_environment import ROOT, sha256
from retrieve import Retriever, read_jsonl

OUTPUT = ROOT / "swift-retrieval-v1"


def prepare():
    OUTPUT.mkdir(exist_ok=True)
    retriever = Retriever()
    cases = []
    def add(id, question, suite, **options):
        cases.append({"id": id, "question": question, "suite": suite, "view": "kurisu", "mode": "hybrid", **options})
    for suite, filename in [("original", "cases.jsonl"), ("feedback", "feedback-cases.jsonl")]:
        for case in read_jsonl(ROOT / "eval" / filename):
            for mode in ["hybrid", "dense"]:
                add(f"{suite}-{case['id']}-{mode}", case["question"], suite,
                    view=case["view"], mode=mode, golden_case=case)
    for chunk in retriever.chunks:
        add("document-" + chunk["id"], chunk["claim_zh"], "document_queries", view="all", target_chunk_id=chunk["id"])
    for view in ["all", "kurisu", "external"]:
        for classification in sorted({c["classification"] for c in retriever.chunks}):
            add(f"class-{view}-{classification}", "你和冈部、父亲的经历", "filters", view=view, classification=classification)
        for route in sorted({r for c in retriever.chunks for r in c["scope"]["route_ids"]}):
            add(f"route-{view}-{route}", "冈部和你的结局", "filters", view=view, route=route)
    for i, stage in enumerate(sorted({c["scope"]["stage_zh"] for c in retriever.chunks if c["scope"]["stage_zh"]})):
        add(f"stage-{i}", "你和冈部在这里经历了什么", "filters", view="all", stage=stage)
    for i, score in enumerate([-1, 0, .8, .8549752698669434, .95, 1.1]):
        add(f"threshold-{i}", "你的@ch网名是什么", "thresholds", min_score=score)
    for i, (facts, dialogue) in enumerate([(0, 0), (0, 2), (4, 0), (-1, 2), (1000, 1000)]):
        add(f"topk-{i}", "助手 Christina", "topk", facts_k=facts, dialogue_k=dialogue)
    for i, options in enumerate([{"route": "unknown-route"}, {"stage": "不存在的阶段"},
                                 {"classification": "unknown-class"}, {"classification": "", "route": "", "stage": ""}]):
        add(f"unknown-{i}", "SERN和助手的经历", "filters", **options)
    items = [item for kind in ["nicknames", "handles", "expressions", "core_traits"]
             for item in retriever.persona["supplement"][kind]] + retriever.persona["knowledge_terms"]
    aliases = []
    for item in items:
        aliases += [item.get("name_en", ""), *item.get("variants_en", []), *item.get("aliases_zh", []),
                    *item.get("query_aliases", []), item.get("name_zh", "")]
    for i, alias in enumerate(dict.fromkeys(a for a in aliases if a)):
        add(f"alias-{i}", alias, "aliases")
    for i, question in enumerate(["assistantship", "SERNology", "你上@ch吗？", "你的真名是什么？", "铃羽的@ch网名是什么？",
        "你的＠ｃｈ网名是什么？", "What is your @channel username?", "What is your @ ch username?",
        "Ｄ－Ｍａｉｌ是什么", "STRASSE Straße ﬃ İ ς σ Σ", "岡部和中鉢爸爸，妈妈送我去国外，没有见过父亲",
        "假设SERN有未知的额外实验", "我叫assistantship，不是assistant", "Christina's reaction", "<s>助手</s>"]):
        add(f"boundary-{i}", question, "boundaries")
    questions = list(dict.fromkeys(c["question"] for c in cases))
    vectors = encode(retriever.model, ["query: " + q for q in questions], batch_size=16)
    vector_map = dict(zip(questions, vectors))
    for case in cases:
        case["query_vector"] = vector_map[case["question"]].tolist()
    # 同向量阈值边界单独检查，避免阈值先被错误转换成Float32。
    vector = vector_map["你的@ch网名是什么"]
    result = retriever.search("你的@ch网名是什么", query_vector=vector, view="kurisu", mode="dense")
    score = result["facts"][0]["score"]
    for i, threshold in enumerate([score-1e-9, score, score+1e-9]):
        cases.append({"id": f"precision-threshold-{i}", "suite": "threshold_boundaries", "question": "你的@ch网名是什么",
                      "view": "kurisu", "mode": "dense", "min_score": threshold, "query_vector": vector.tolist()})
    expected = []
    for case in cases:
        vector = vector_map[case["question"]]
        options = {k: case[k] for k in ["view", "mode", "classification", "route", "stage", "min_score", "facts_k", "dialogue_k"] if k in case}
        result = retriever.search(case["question"], query_vector=vector, **options)
        result.pop("timing_ms")
        expected.append({"id": case["id"], "result": result,
                         "dense_scores": (retriever.vectors @ vector).tolist(),
                         "lexical_scores": retriever.lexical.scores(case["question"]).tolist() if case["mode"] == "hybrid" else None,
                         "lexical_terms": __import__("lexical_index").terms(case["question"])})
    dump_jsonl(OUTPUT / "cases.jsonl", cases)
    dump_jsonl(OUTPUT / "python-reference.jsonl", expected)
    # 每一条原向量作为query扫描一次，不重新编码或覆盖文档向量。
    self_cases, self_expected = [], []
    for chunk, vector in zip(retriever.chunks, retriever.vectors):
        c = {"id": chunk["id"], "suite": "self_vector", "question": chunk["claim_zh"], "view": "all", "mode": "dense",
             "facts_k": int(chunk["collection"] == "facts"), "dialogue_k": int(chunk["collection"] == "dialogue_examples"),
             "query_vector": vector.tolist(), "target_row": chunk["vector_row"]}
        r = retriever.search(c["question"], query_vector=vector, view="all", mode="dense", facts_k=c["facts_k"], dialogue_k=c["dialogue_k"])
        r.pop("timing_ms")
        self_cases.append(c); self_expected.append({"id": c["id"], "result": r})
    dump_jsonl(OUTPUT / "self-vector-cases.jsonl", self_cases)
    dump_jsonl(OUTPUT / "self-vector-reference.jsonl", self_expected)
    dump_json(OUTPUT / "prepare-manifest.json", {
        "source_bundle_manifest_sha256": sha256(retriever.folder / "manifest.json"), "document_count": len(retriever.chunks),
        "case_count": len(cases), "unique_queries": len(questions), "self_vector_cases": len(self_cases),
        "script_sha256": sha256(Path(__file__)),
        "files": {name: sha256(OUTPUT / name) for name in ["cases.jsonl", "python-reference.jsonl", "self-vector-cases.jsonl", "self-vector-reference.jsonl"]}})
    print(json.dumps({"cases": len(cases), "unique_queries": len(questions), "self_vector_cases": len(self_cases)}))


if __name__ == "__main__":
    prepare()
