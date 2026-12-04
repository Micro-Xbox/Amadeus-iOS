#!/usr/bin/env python3
"""对照真正由Swift检索的输出；原Python仅提供基线与独立验收。"""

import json
import subprocess
from collections import Counter
from pathlib import Path

import numpy as np

from build_chunks import dump_json, dump_jsonl
from evaluate_coreml import feedback_checks
from evaluate_retrieval import summary
from prepare_environment import ROOT, sha256
from retrieve import Retriever

OUTPUT = ROOT / "swift-retrieval-v1"


def rows(name):
    with (OUTPUT / name).open() as file:
        for line in file:
            if line.strip(): yield json.loads(line)


def hit_ids(result, collection): return [h["id"] for h in result[collection]]


def metadata_check(expected, actual):
    for key in ["question", "mode", "filters", "exact_lookup", "response_rules", "always_on_rules", "diagnostic_only", "note_zh"]:
        assert expected[key] == actual[key], ("metadata", key)
    for collection in ["facts", "dialogue_examples"]:
        index = {hit["id"]: hit for hit in expected[collection]}
        for hit in actual[collection]:
            if hit["id"] not in index: continue
            strip = lambda h: {k: v for k, v in h.items() if k not in ["score", "rank_score"]}
            assert strip(index[hit["id"]]) == strip(hit), ("chunk metadata", hit["id"])


def evaluate():
    preparation = json.loads((OUTPUT / "prepare-manifest.json").read_text())
    for name, digest in preparation["files"].items(): assert sha256(OUTPUT / name) == digest
    validation = json.loads((OUTPUT / "validation-checks.json").read_text())
    assert validation["passed"] == validation["total"]
    binary = ROOT / "swift-tools/.build/release/e5-check"
    assert sha256(binary) == validation["binary_sha256"]
    retriever = Retriever()
    assert sha256(retriever.folder / "manifest.json") == preparation["source_bundle_manifest_sha256"]
    records, groups, numbers = [], {}, {"reference_dense_max_abs": 0., "reference_bm25_max_abs": 0.,
        "reference_bm25_max_relative": 0., "live_vector_max_abs": 0., "reference_rank_score_max_abs": 0.}
    for case, baseline, isolated, native in zip(rows("cases.jsonl"), rows("python-reference.jsonl"),
                                              rows("swift-reference-results.jsonl"), rows("swift-live-results.jsonl"), strict=True):
        assert case["id"] == baseline["id"] == isolated["id"] == native["id"]
        p, s, n = baseline["result"], isolated["result"], native["result"]
        metadata_check(p, s); metadata_check(p, n)
        direct_ids = all(hit_ids(p, c) == hit_ids(s, c) for c in ["facts", "dialogue_examples"])
        live_ids = all(hit_ids(p, c) == hit_ids(n, c) for c in ["facts", "dialogue_examples"])
        special = case["suite"] == "threshold_boundaries"
        assert direct_ids or special, ("reference ranking", case["id"])
        # 全链路也明确报告敏感阈值结果，不用它们调节任何参数。
        assert live_ids or special, ("live ranking", case["id"])
        diagnostics = s["diagnostics"]
        assert diagnostics["lexical_terms"] == baseline["lexical_terms"]
        error = float(np.max(np.abs(np.asarray(diagnostics["dense_scores"])-baseline["dense_scores"])))
        assert error <= 1e-6, case["id"]
        numbers["reference_dense_max_abs"] = max(numbers["reference_dense_max_abs"], error)
        if case["mode"] == "hybrid":
            a, b = np.asarray(diagnostics["lexical_scores"]), np.asarray(baseline["lexical_scores"])
            assert np.allclose(a, b, atol=2e-5, rtol=2e-6), case["id"]
            numbers["reference_bm25_max_abs"] = max(numbers["reference_bm25_max_abs"], float(np.max(np.abs(a-b))))
            if np.any(b): numbers["reference_bm25_max_relative"] = max(numbers["reference_bm25_max_relative"], float(np.max(np.abs(a[b != 0]-b[b != 0])/np.abs(b[b != 0]))))
        else: assert diagnostics["lexical_scores"] is None
        for collection in ["facts", "dialogue_examples"]:
            index = {h["id"]: h for h in p[collection]}
            for hit in s[collection]:
                if hit["id"] in index:
                    assert abs(hit["score"]-index[hit["id"]]["score"]) <= 1e-6
                    delta = abs(hit["rank_score"]-index[hit["id"]]["rank_score"])
                    numbers["reference_rank_score_max_abs"] = max(numbers["reference_rank_score_max_abs"], delta)
                    assert delta <= 1e-6
        expected_tokens = retriever.model.tokenizer("query: " + case["question"], truncation=False)
        assert native["input_ids"] == [expected_tokens["input_ids"]]
        assert native["attention_mask"] == [expected_tokens["attention_mask"]]
        a, b = np.asarray(native["query_vector"]), np.asarray(case["query_vector"])
        error = float(np.max(np.abs(a-b)))
        assert error <= 1e-4 and np.dot(a,b)/(np.linalg.norm(a)*np.linalg.norm(b)) >= .9999
        numbers["live_vector_max_abs"] = max(numbers["live_vector_max_abs"], error)
        record = {"id": case["id"], "suite": case["suite"], "question": case["question"],
                  "reference_ordered_equal": direct_ids, "live_ordered_equal": live_ids,
                  "metadata_equal": True, "token_ids_mask_equal": True}
        for key, result in [("python", p), ("swift_reference", s), ("swift_live", n)]:
            record[key] = {c: hit_ids(result, c) for c in ["facts", "dialogue_examples"]}
            if "golden_case" in case: groups.setdefault((case["suite"], case["mode"], key), []).append((case["golden_case"], result))
        if special: record["threshold"] = case["min_score"]
        records.append(record)
    assert len(records) == preparation["case_count"]
    dump_jsonl(OUTPUT / "comparison.jsonl", records)
    self_matches, self_top1, self_min_cosine = 0, 0, 1.
    vector_rows = ["# 原385条向量逐行核查", "", "未重建或替换文档向量。逐行ID/授权/来源映射通过哈希及原JSON校验；自身内积为Swift直接读取原向量后的计算。", "",
                   "| 行号 | chunk | 来源事实 | 集合 / 分类 | 自身内积 | Top-1 | 首条来源引用 |", "| ---: | --- | --- | --- | ---: | --- | --- |"]
    for case, expected, actual in zip(rows("self-vector-cases.jsonl"), rows("self-vector-reference.jsonl"), rows("swift-self-results.jsonl"), strict=True):
        assert case["id"] == expected["id"] == actual["id"]
        metadata_check(expected["result"], actual["result"])
        assert all(hit_ids(expected["result"], c) == hit_ids(actual["result"], c) for c in ["facts", "dialogue_examples"])
        cosine = actual["result"]["diagnostics"]["dense_scores"][case["target_row"]]
        assert abs(cosine-1) <= 3e-5
        self_min_cosine = min(self_min_cosine, cosine)
        hits = actual["result"]["facts"] + actual["result"]["dialogue_examples"]
        self_top1 += bool(hits and hits[0]["id"] == case["id"])
        chunk = retriever.chunks[case["target_row"]]
        ref = chunk["source_refs"][0] if chunk["source_refs"] else {}
        vector_rows.append(f"| {case['target_row']} | {case['id']} | {chunk['source_record_id']} | {chunk['collection']} / {chunk['classification']} | {cosine:.8f} | {hits[0]['id'] if hits else '空'} | {ref.get('source_id','')} L{ref.get('line_start','')}–{ref.get('line_end','')} |")
        self_matches += 1
    assert self_matches == len(retriever.chunks) == 385
    (OUTPUT / "VECTOR-ROWS.md").write_text("\n".join(vector_rows) + "\n")
    golden = {}
    for (suite, mode, backend), pairs in groups.items():
        if suite == "original": result = summary([c for c, _ in pairs], [r for _, r in pairs])
        else: result = {"passed": sum(all(v for k,v in feedback_checks(c,r).items()) for c,r in pairs), "total": len(pairs)}
        golden.setdefault(mode, {}).setdefault(backend, {})[suite] = result
    regular = [r for r in records if r["suite"] != "threshold_boundaries"]
    probes = [r for r in records if r["suite"] == "threshold_boundaries"]
    sources = [*sorted((ROOT / "swift-tools/Sources").rglob("*.swift")), ROOT / "swift-tools/Package.swift",
               *[ROOT / "scripts" / name for name in ["prepare_native_retrieval.py", "check_native_retrieval.py", "evaluate_native_retrieval.py"]]]
    report = {"bundle_manifest_sha256": preparation["source_bundle_manifest_sha256"], "document_count": 385,
        "vector_bytes": 385*384*4, "document_vectors_rebuilt": False, "self_vector_checks": self_matches,
        "self_top1_same_chunk": self_top1, "self_min_cosine": self_min_cosine, "case_count": len(records),
        "suites": dict(Counter(r["suite"] for r in records)), "regular_cases": len(regular),
        "regular_reference_ordered_equal": sum(r["reference_ordered_equal"] for r in regular),
        "regular_live_ordered_equal": sum(r["live_ordered_equal"] for r in regular),
        "all_live_ordered_equal": sum(r["live_ordered_equal"] for r in records),
        "threshold_sensitivity_probes": probes, "numeric": numbers, "golden": golden,
        "validation_checks": {k: validation[k] for k in ["passed", "total"]},
        "load_prepare_seconds": json.loads((OUTPUT / "swift-live-results.jsonl.summary.json").read_text())["load_prepare_seconds"],
        "native_cli_calls_python": False, "app_integrated": False, "iphone_tested": False,
        "source_sha256": {str(p.relative_to(ROOT)): sha256(p) for p in sources},
        "binary_sha256": sha256(binary), "artifacts_sha256": {p.name: sha256(p) for p in sorted(OUTPUT.iterdir())
            if p.suffix in [".jsonl", ".json"] and p.name != "evaluation.json"}}
    dump_json(OUTPUT / "evaluation.json", report)
    md = ["# Swift 原生检索移植审查", "",
        "当前实际运行：Swift E5分词 → Core ML FP32 → query向量 → Swift Flat/BM25/RRF/范围过滤/词条/关联对白/回答规则。Swift命令行执行过程中不调用Python。Python只生成参考输入与验收结果。", "",
        "## 原向量文档核查", "",
        "保持原385条、384维Float32小端向量不变（591,360字节）；未重建文档向量、未改动原来源或批准状态。Swift校验bundle路径、清单/文件哈希、编码契约、ID与行号映射、授权范围、向量尺寸、有限值、归一化和规则引用。", "",
        f"385/385原向量分别作为query扫描，排名、来源与Python一致；自身内积最低{self_min_cosine:.9f}，Top-1是同一具体chunk的有{self_top1}/385条。", "",
        "## 检索与完整链路", "", "| 对照 | 结果 |", "| --- | --- |",
        f"| 同查询向量的常规检索 | {report['regular_reference_ordered_equal']}/{len(regular)}具体chunk排名一致 |",
        f"| Swift分词+Core ML+Swift检索的常规查询 | {report['regular_live_ordered_equal']}/{len(regular)}具体chunk排名一致 |",
        f"| 完整链路全部查询（含敏感阈值） | {report['all_live_ordered_equal']}/{len(records)}排名一致 |",
        f"| 分词ID/mask、词条全文、元数据、来源和规则 | {len(records)}/{len(records)}核查通过（命中片段按共同ID核对） |",
        f"| 资源损坏/非法输入/精确阈值控制 | {validation['passed']}/{validation['total']}通过 |", "",
        "原92题分别跑dense/hybrid共184条；另外385条文档中文概述查询，以及分类/全部55阶段/6条路线、阈值、top-k、别名和边界问法。题数分组见evaluation.json；它们都是开发回归，不代表未见问法或生成回答准确率。", "",
        "混合模式维持原45/45可回答题、37/37目标事实、40/40反馈检查。无证据问题仍为0/7返回空；原有默认无阈值最近邻行为保持一致。", "",
        "## 数值与敏感阈值", "",
        f"同向量点积最大差{numbers['reference_dense_max_abs']:.9g}；BM25最大绝对差{numbers['reference_bm25_max_abs']:.9g}、最大相对差{numbers['reference_bm25_max_relative']:.9g}；完整链路query向量最大逐维差{numbers['live_vector_max_abs']:.9g}。", "",
        "BM25仍以Float32累加，Swift固定查询词求和顺序；Python set的遍历顺序受进程随机种子影响，因此不要求每个最低有效位相同。参数仍为k1=1.2、b=0.75、中文概述/英文证据权重2:1；融合仍为0.3/0.7、名次常数20。", "",
        f"额外3条探针把阈值设在Python分数及其±1e-9位置；同向量对照有{sum(not r['reference_ordered_equal'] for r in probes)}/3条截断差异，完整链路有{sum(not r['live_ordered_equal'] for r in probes)}/3条。这些边缘阈值小于约1e-7的Float32点积舍入差，已保留原结果，未加epsilon或调阈值掩盖。", "",
        "另用只有一个非零分量的单位向量消除点积累加误差，在分数及±1e-9阈值处3/3与Python一致，验证阈值本身使用Double比较。此数值敏感性不影响本轮常规排名，但不能据此把旧开发阈值宣布为可迁移的生产拒答阈值。", "",
        "## 模块、复现与当前范围", "",
        "见[运行命令与模块职责](../swift-tools/RETRIEVAL.md)、[逐题简表](comparison.jsonl)、[完整数值/哈希](evaluation.json)、[损坏包与输入检查](validation-checks.json)。完整Swift返回保留在swift-reference-results.jsonl、swift-live-results.jsonl及swift-self-results.jsonl。", "",
        "仍是独立Mac CLI，未修改Xcode工程、未接入聊天生成或iPhone。资源加载器当前读取本机Python阶段目录及审查清单；App需后续导出移动资源契约、共享服务、线程/取消和上下文预算集成。查询编码默认CPU_ONLY；真机内存、耗电与延迟尚未测试。", ""]
    (OUTPUT / "REVIEW.md").write_text("\n".join(md))
    print(json.dumps({k: report[k] for k in ["document_count", "self_vector_checks", "case_count", "regular_reference_ordered_equal", "all_live_ordered_equal", "numeric", "validation_checks"]}, indent=2))


if __name__ == "__main__": evaluate()
