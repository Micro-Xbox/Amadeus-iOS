#!/usr/bin/env python3
"""执行冻结的中文召回题；开发题选阈值，保留题只报告、不调参。"""

import json
import argparse
import statistics
import time
from collections import Counter

from build_chunks import dump_json, dump_jsonl
from embedding_model import encode
from prepare_environment import ROOT, sha256
from retrieve import Retriever, OUTPUT, read_jsonl

CASES = ROOT / "eval/cases.jsonl"


def assess(case, result, threshold=None):
    def kept(name):
        return [r for r in result[name] if threshold is None or r["score"] >= threshold]
    facts, dialogue = kept("facts"), kept("dialogue_examples")
    fact_ids = {r["source_record_id"] for r in facts}
    dialogue_ids = {r["source_record_id"] for r in dialogue}
    lookup_ids = {r["id"] for r in result["exact_lookup"]}
    rule_ids = {r["id"] for r in result["always_on_rules"]}
    rule_ids.update(rid for r in facts + dialogue for rid in r["response_rule_ids"])
    checks = {
        "fact_hit": not case["expected_fact_ids_any"] or bool(fact_ids & set(case["expected_fact_ids_any"])),
        "dialogue_hit": not case["expected_dialogue_ids_any"] or bool(dialogue_ids & set(case["expected_dialogue_ids_any"])),
        "lookup_hit": set(case["expected_lookup_ids"]) <= lookup_ids,
        "rules_present": set(case["expected_rule_ids"]) <= rule_ids,
        "scope_valid": case["view"] != "kurisu" or not any(r["classification"] == "external_lore" for r in facts + dialogue),
        "has_results": bool(facts or dialogue or lookup_ids),
    }
    checks["pass"] = (not checks["has_results"] if case["should_abstain"] else
                      all(checks[k] for k in ["fact_hit", "dialogue_hit", "lookup_hit", "rules_present", "scope_valid"]))
    return checks


def summary(cases, results, threshold=None):
    checks = [assess(c, r, threshold) for c, r in zip(cases, results)]
    selected = lambda predicate: [(c, check) for c, check in zip(cases, checks) if predicate(c)]
    def rate(pairs, key):
        return {"passed": sum(check[key] for _, check in pairs), "total": len(pairs)}
    return {
        "positive_cases": rate(selected(lambda c: not c["should_abstain"]), "pass"),
        "fact_hit_at_4": rate(selected(lambda c: bool(c["expected_fact_ids_any"])), "fact_hit"),
        "dialogue_hit_at_2": rate(selected(lambda c: bool(c["expected_dialogue_ids_any"])), "dialogue_hit"),
        "exact_lookup": rate(selected(lambda c: bool(c["expected_lookup_ids"])), "lookup_hit"),
        "rule_checks": rate(selected(lambda c: bool(c["expected_rule_ids"])), "rules_present"),
        "negative_abstention": rate(selected(lambda c: c["should_abstain"]), "pass"),
        "scope_checks": rate(list(zip(cases, checks)), "scope_valid"),
    }


def evaluate(mode):
    cases = read_jsonl(CASES)
    retriever = Retriever()
    known_ids = {c["source_record_id"] for c in retriever.chunks}
    assert len({c["id"] for c in cases}) == len(cases)
    assert all(set(c["expected_fact_ids_any"] + c["expected_dialogue_ids_any"]) <= known_ids for c in cases)
    start = time.perf_counter()
    vectors = encode(retriever.model, ["query: " + c["question"] for c in cases])
    batch_seconds = time.perf_counter() - start
    results = [retriever.search(c["question"], view=c["view"], query_vector=v, mode=mode) for c, v in zip(cases, vectors)]
    dev = [i for i, c in enumerate(cases) if c["split"] == "dev"]
    dev_scores = [max([h["score"] for h in results[i]["facts"] + results[i]["dialogue_examples"]], default=-1) for i in dev]
    candidates = sorted({-1., 1.000001, *dev_scores, *(s+1e-6 for s in dev_scores)})
    comparisons = []
    for threshold in candidates:
        positive, negative = [], []
        for i in dev:
            check = assess(cases[i], results[i], threshold)
            (negative if cases[i]["should_abstain"] else positive).append(
                not check["has_results"] if cases[i]["should_abstain"] else check["has_results"])
        recall = sum(positive) / len(positive)
        rejection = sum(negative) / len(negative)
        comparisons.append((threshold, recall, rejection))
    # 只用dev；保留至少90%可回答题，再比较对无证据问题的拒绝率。
    valid = [r for r in comparisons if r[1] >= .9]
    threshold, _, _ = max(valid, key=lambda r: ((r[1]+r[2])/2, r[2], -r[0]))
    latency = []
    for case in cases[:8]:
        result = retriever.search(case["question"], view=case["view"], mode=mode)
        latency.append(result["timing_ms"])
    groups = {}
    for split in ["dev", "heldout"]:
        positions = [i for i, c in enumerate(cases) if c["split"] == split]
        groups[split] = {"raw": summary([cases[i] for i in positions], [results[i] for i in positions]),
                         "threshold_comparison": summary([cases[i] for i in positions], [results[i] for i in positions], threshold)}
    report = {
        "mode": mode, "cases_sha256": sha256(CASES), "bundle_manifest_sha256": sha256(retriever.folder / "manifest.json"),
        "case_count": len(cases), "groups": dict(Counter(c["group"] for c in cases)),
        "splits": groups, "raw_all": summary(cases, results),
        "threshold_comparison_all": summary(cases, results, threshold),
        "dev_selected_threshold": threshold, "threshold_is_production_ready": False,
        "query_batch_encode_seconds": batch_seconds,
        "warm_query_encode_median_ms": statistics.median(r["query_encode"] for r in latency),
        "scan_median_ms": statistics.median(r["vector_scan"] for r in latency),
        "limits_zh": "自编小型证据召回集，不能证明生成回答正确。只用dev选阈值；保留题首轮结果已查看，优化后仅作回归，不再声称盲测。相似但未收录的童年细节仍可能误召回。默认CLI为无阈值诊断排名。",
    }
    records = []
    for case, result in zip(cases, results):
        compact_hits = lambda name: [{k: hit[k] for k in ["source_record_id", "score", "rank_score", "classification", "claim_zh", "source_refs", "response_rule_ids"]}
                                     for hit in result[name]]
        records.append({"case": case, "raw_checks": assess(case, result),
                        "threshold_comparison_checks": assess(case, result, threshold),
                        "facts": compact_hits("facts"), "dialogue_examples": compact_hits("dialogue_examples"),
                        "lookup_ids": [r["id"] for r in result["exact_lookup"]],
                        "rule_ids": [r["id"] for r in result["response_rules"] + result["always_on_rules"]]})
    suffix = "-dense" if mode == "dense" else ""
    dump_json(OUTPUT / f"evaluation{suffix}.json", report)
    dump_jsonl(OUTPUT / f"evaluation-results{suffix}.jsonl", records)
    dump_json(OUTPUT / f"threshold-comparison{suffix}.json", {"min_score": threshold, "selection_split": "dev",
              "cases_sha256": sha256(CASES), "production_ready": False})
    lines = [f"# E5本地召回测试 · {mode}", "", "这是证据检索测试，未调用聊天生成模型。全部问题在首轮结果前固定，32道开发题选阈值。20道保留题首轮结果已查看，优化后只作回归，不再声称盲测。", "",
             "## 指标", "", "| 指标 | 无阈值排名 | 开发阈值对照 |", "| --- | ---: | ---: |"]
    for name, label in [("fact_hit_at_4", "事实目标进入前4"), ("dialogue_hit_at_2", "对白目标进入前2"),
                        ("exact_lookup", "外号／网络用语精确词条"), ("rule_checks", "所需回答规则随结果提供"),
                        ("negative_abstention", "无证据问题返回空"), ("scope_checks", "显式视角过滤符合约束")]:
        a, b = report["raw_all"][name], report["threshold_comparison_all"][name]
        lines.append(f"| {label} | {a['passed']}/{a['total']} | {b['passed']}/{b['total']} |")
    lines.extend(["", f"开发题选出的对照阈值：{threshold:.6f}。它不是概率，不作为默认生产阈值。", "",
                  f"热启动查询编码中位数 {report['warm_query_encode_median_ms']:.2f} ms；过滤与扫描中位数 {report['scan_median_ms']:.3f} ms；不含模型冷加载。", "",
                  "## 开发／保留题结果", "", "~~~json", json.dumps(groups, ensure_ascii=False, indent=2), "~~~", "",
                  "## 逐题证据", "", "无阈值top-k会为无关问题返回最近邻，因此无证据题在无阈值模式中显示失败，属于已知限制。目标以人工指定事实编号判断；其他结果可能相关，未据此声称全面测得精确率。", ""])
    for row in records:
        c = row["case"]
        lines.extend([f"### {c['id']} · {c['group']} · {c['split']}", "", c["question"], "",
                      f"视角：{c['view']}；原始检查：{row['raw_checks']['pass']}；阈值对照检查：{row['threshold_comparison_checks']['pass']}。", "",
                      "目标事实：" + (", ".join(c["expected_fact_ids_any"]) or "无"), ""])
        if c.get("evidence_boundary_zh"):
            lines.extend(["解释边界：" + c["evidence_boundary_zh"], ""])
        for collection in ["facts", "dialogue_examples"]:
            lines.append(collection + "：")
            lines.append("")
            for hit in row[collection]:
                lines.append(f"- {hit['score']:.4f} · {hit['source_record_id']} · {hit['classification']}：{hit['claim_zh']}")
            lines.append("")
        lines.extend(["精确词条：" + (", ".join(row["lookup_ids"]) or "无"), "",
                      "回答规则：" + (", ".join(row["rule_ids"]) or "无"), ""])
    lines.extend(["## 解释范围", "", report["limits_zh"], "",
                  "父女测试覆盖科学启蒙、争论与自尊、七年未见、母亲送她出国、青森邀约、论文冲突、受伤求助与救护车；生日玩具和睡前童话是故意设置的未收录细节，不能据相似召回编造。", ""])
    (OUTPUT / ("EVALUATION-DENSE.md" if mode == "dense" else "EVALUATION.md")).write_text("\n".join(lines))
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=["dense", "hybrid"], default="hybrid")
    evaluate(parser.parse_args().mode)
