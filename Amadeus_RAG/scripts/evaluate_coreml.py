#!/usr/bin/env python3
"""固定旧文档向量，对照 PyTorch / Core ML FP32 查询及逐题 top-k 漂移。"""

import json
import platform
import statistics
import time

import coremltools as ct
import numpy as np
import torch

from build_chunks import dump_json, dump_jsonl
from convert_e5_coreml import OUTPUT, PACKAGE, E5CoreMLWrapper, package_files, token_inputs
from embedding_model import encode
from evaluate_retrieval import assess, summary
from prepare_environment import ROOT, sha256
from retrieve import Retriever, rank, read_jsonl


def numerical(reference, actual):
    a, b = np.asarray(reference, dtype=np.float64), np.asarray(actual, dtype=np.float64)
    return {"max_absolute_error": float(np.max(np.abs(a-b))),
            "cosine": float(np.sum(a*b) / (np.linalg.norm(a)*np.linalg.norm(b))),
            "coreml_norm_error": float(abs(np.linalg.norm(b)-1))}


def drift(before, after):
    shared = set(before) & set(after)
    return {"ordered_equal": before == after, "set_equal": set(before) == set(after),
            "overlap_fraction": len(shared) / max(len(before), len(after)) if before or after else 1.,
            "both_empty": not before and not after,
            "max_common_rank_shift": max((abs(before.index(i)-after.index(i)) for i in shared), default=0),
            "before": before, "after": after}


def feedback_checks(case, result):
    entries = {e["id"]: e for e in result["exact_lookup"]}
    facts = {c["source_record_id"] for c in result["facts"]}
    dialogue = {c["source_record_id"] for c in result["dialogue_examples"]}
    evidence = "\n".join(e["excerpt_en"] for item in entries.values() for e in item.get("evidence", []))
    checks = {
        "term_hit": set(case["expected_lookup_ids"]) <= entries.keys(),
        "unrelated_term_absent": not (set(case.get("forbidden_lookup_ids", [])) & entries.keys()),
        "fact_hit_at_4": not case.get("expected_fact_ids_any") or bool(facts & set(case["expected_fact_ids_any"])),
        "reaction_dialogue_hit_at_2": not case["expected_dialogue_ids_any"] or bool(dialogue & set(case["expected_dialogue_ids_any"])),
        "verbatim_evidence_present": all(a in evidence for a in case["evidence_anchors"]),
        "definitions_have_sources": all(e.get("facets") and e.get("evidence") and e.get("definition_zh")
                                        for e in entries.values() if e["kind"] == "knowledge_term"),
        "external_facets_excluded": all(f["classification_hint"] != "external_lore"
                                        for e in entries.values() for f in e.get("facets", [])),
        "user_policy_separate": all(e.get("performance_policy_basis") == "user_instruction_2026-10-24"
                                    for e in entries.values() if e["id"] == "persona-handle-kurigohan"),
    }
    return {**checks, "pass": all(checks.values())}


def compact(result):
    return {**{name: [{k: h[k] for k in ["id", "source_record_id", "score", "rank_score", "claim_zh", "source_refs"]}
                     for h in result[name]] for name in ["facts", "dialogue_examples"]},
            "lookup_ids": [e["id"] for e in result["exact_lookup"]],
            "rule_ids": sorted({r["id"] for r in result["always_on_rules"] + result["response_rules"]})}


def aggregate_drifts(values):
    return {"cases": len(values), "ordered_changed": sum(not v["ordered_equal"] for v in values),
            "set_changed": sum(not v["set_equal"] for v in values),
            "both_empty": sum(v["both_empty"] for v in values),
            "mean_overlap": statistics.mean(v["overlap_fraction"] for v in values),
            "max_common_rank_shift": max(v["max_common_rank_shift"] for v in values)}


def evaluate():
    conversion = json.loads((OUTPUT / "conversion.json").read_text())
    if conversion["files"] != package_files():
        raise ValueError("Core ML包与转换清单不匹配")
    retriever = Retriever()  # 原有清单校验、过滤、BM25、词条及关联对白保持不变。
    if conversion["model"] != retriever.manifest["model"] or conversion["script_sha256"] != sha256(ROOT / "scripts/convert_e5_coreml.py"):
        raise ValueError("转换模型来源或转换脚本与审查清单不一致")
    suites = {"original": read_jsonl(ROOT / "eval/cases.jsonl"),
              "feedback": read_jsonl(ROOT / "eval/feedback-cases.jsonl")}
    cases = [(suite, case) for suite, items in suites.items() for case in items]
    texts = ["query: " + case["question"] for _, case in cases]
    baseline = encode(retriever.model, texts, batch_size=1)
    fixtures = [token_inputs(retriever.model.tokenizer, text) for text in texts]
    dump_jsonl(OUTPUT / "tokenizer-golden.jsonl", [
        {"suite": suite, "id": c["id"], "text": text, **{k: v.tolist() for k, v in inputs.items()}}
        for (suite, c), text, inputs in zip(cases, texts, fixtures)])
    start = time.perf_counter()
    core = ct.models.MLModel(str(PACKAGE), compute_units=ct.ComputeUnit.CPU_ONLY)
    load_seconds = time.perf_counter() - start
    vectors, timings = [], []
    for i, inputs in enumerate(fixtures):
        started = time.perf_counter()
        vector = np.asarray(core.predict(inputs)["embedding"])
        timings.append((time.perf_counter()-started)*1000)
        if vector.shape != (1, 384) or vector.dtype != np.float32 or not np.isfinite(vector).all():
            raise ValueError("Core ML输出shape/dtype/数值无效")
        vectors.append(vector[0])
        if (i+1) % 20 == 0:
            print(f"Core ML query {i+1}/{len(cases)}", flush=True)
    actual = np.stack(vectors)
    np.savez(OUTPUT / "query-vectors.npz", pytorch=baseline, coreml=actual)

    # 实际最长文档、不同语言、padding 与动态形状边界；不是 Swift tokenizer 验证。
    wrapper = E5CoreMLWrapper(retriever.model[0].auto_model).eval()
    probes = []
    probe_inputs = []
    for label, text, length in [
        ("zh", "query: 你和父亲在青森发生过什么？", None),
        ("en", "query: What does El Psy Kongroo mean?", None),
        ("ja", "query: 栗悟飯とカメハメ波って誰？", None),
        ("fullwidth", "query: 你的＠ｃｈ网名是什么？", None),
        ("pad32", texts[0], 32), ("pad128", texts[0], 128), ("pad512", texts[0], 512),
        ("longest_passage", max(retriever.chunks, key=lambda c: c["token_count"])["embedding_input"], None),
    ]:
        inputs = token_inputs(retriever.model.tokenizer, text, length)
        reference = encode(retriever.model, [text])[0]
        probe_inputs.append((label, inputs, reference))
    for length in [1, 2, 31, 32, 33, 64, 128, 256, 511, 512]:
        ids = np.full((1, length), 100, dtype=np.int32)
        ids[0, 0] = 0  # <s> 也必须保留在 attention mask 中。
        if length > 1:
            ids[0, -1] = 2
        inputs = {"input_ids": ids, "attention_mask": np.ones_like(ids)}
        with torch.inference_mode():
            reference = wrapper(*[torch.from_numpy(v) for v in inputs.values()]).numpy()[0]
        probe_inputs.append((f"synthetic_shape_{length}", inputs, reference))
    for label, inputs, reference in probe_inputs:
        vector = core.predict(inputs)["embedding"][0]
        checks = numerical(reference, vector)
        probes.append({"label": label, "length": inputs["input_ids"].shape[1], **checks,
                       "passed": checks["max_absolute_error"] <= 1e-4 and checks["cosine"] >= .9999})
    dump_json(OUTPUT / "shape-padding-probes.json", probes)

    rows, all_results = [], {}
    for (suite, case), reference, vector in zip(cases, baseline, actual):
        before_scores, after_scores = retriever.vectors @ reference, retriever.vectors @ vector
        row = {"suite": suite, "case": case, "numerical": numerical(reference, vector),
               "max_document_score_delta": float(np.max(np.abs(before_scores-after_scores))),
               "rank_drift": {}, "chunk_rank_drift": {}, "results": {}}
        for k in [1, 4, 10]:
            rankings = [rank(retriever.chunks, retriever.vectors, v, collection="facts", top_k=k,
                             view=case["view"]) for v in [reference, vector]]
            row["rank_drift"][f"dense_facts_at_{k}"] = drift(*[[h["source_record_id"] for h in r] for r in rankings])
            row["chunk_rank_drift"][f"dense_facts_at_{k}"] = drift(*[[h["id"] for h in r] for r in rankings])
        for mode in ["dense", "hybrid"]:
            results = [retriever.search(case["question"], query_vector=v, view=case["view"], mode=mode)
                       for v in [reference, vector]]
            checks = [assess(case, r) if suite == "original" else feedback_checks(case, r) for r in results]
            row["results"][mode] = {"pytorch": compact(results[0]), "coreml": compact(results[1]),
                                     "pytorch_checks": checks[0], "coreml_checks": checks[1],
                                     "check_regression": any(ok and not checks[1][key] for key, ok in checks[0].items())}
            for name in ["facts", "dialogue_examples"]:
                row["rank_drift"][f"{mode}_{name}"] = drift(*[[h["source_record_id"] for h in r[name]] for r in results])
                row["chunk_rank_drift"][f"{mode}_{name}"] = drift(*[[h["id"] for h in r[name]] for r in results])
            for backend, result in zip(["pytorch", "coreml"], results):
                all_results.setdefault((suite, mode, backend), []).append(result)
        rows.append(row)
    dump_jsonl(OUTPUT / "retrieval-comparison.jsonl", rows)
    summaries = {}
    for mode in ["dense", "hybrid"]:
        summaries[mode] = {}
        for backend in ["pytorch", "coreml"]:
            summaries[mode][backend] = {
                "original": summary(suites["original"], all_results[("original", mode, backend)]),
                "feedback": {"passed": sum(r["results"][mode][backend + "_checks"]["pass"] for r in rows if r["suite"] == "feedback"),
                             "total": len(suites["feedback"])}}
    report = {
        "purpose": "local_coreml_fp32_review", "xcode_modified": False,
        "conversion_manifest_sha256": sha256(OUTPUT / "conversion.json"),
        "source_bundle_manifest_sha256": sha256(retriever.folder / "manifest.json"),
        "case_files": {name: sha256(ROOT / "eval" / file) for name, file in
                       [("original", "cases.jsonl"), ("feedback", "feedback-cases.jsonl")]},
        "case_count": len(cases), "unique_questions": len(set(texts)), "document_vectors_rebuilt": False,
        "requirements_coreml_lock_sha256": sha256(ROOT / "requirements-coreml.lock.txt"),
        "numerical": {"max_absolute_error": max(r["numerical"]["max_absolute_error"] for r in rows),
                      "min_cosine": min(r["numerical"]["cosine"] for r in rows),
                      "max_document_score_delta": max(r["max_document_score_delta"] for r in rows),
                      "max_norm_error": max(r["numerical"]["coreml_norm_error"] for r in rows)},
        "rank_drift": {key: aggregate_drifts([r["rank_drift"][key] for r in rows]) for key in rows[0]["rank_drift"]},
        "chunk_rank_drift": {key: aggregate_drifts([r["chunk_rank_drift"][key] for r in rows]) for key in rows[0]["chunk_rank_drift"]},
        "recall": summaries, "check_regressions": sum(v["check_regression"] for r in rows for v in r["results"].values()),
        "probes_passed": sum(p["passed"] for p in probes), "probe_count": len(probes),
        "mac_cpu_only_timing": {"model_load_compile_seconds": load_seconds, "first_prediction_ms": timings[0],
                                "warm_prediction_median_ms": statistics.median(timings[1:]),
                                "warm_prediction_p95_ms": float(np.percentile(timings[1:], 95)),
                                "includes_tokenization": False, "iphone_measurement": False},
        "platform": platform.platform(), "script_sha256": sha256(ROOT / "scripts/evaluate_coreml.py"),
        "artifacts_sha256": {name: sha256(OUTPUT / name) for name in
                             ["tokenizer-golden.jsonl", "query-vectors.npz", "shape-padding-probes.json", "retrieval-comparison.jsonl"]},
    }
    report["numerical_and_recall_gate_passed"] = (report["numerical"]["max_absolute_error"] <= 1e-4
        and report["numerical"]["min_cosine"] >= .9999 and report["check_regressions"] == 0
        and report["probes_passed"] == report["probe_count"])
    dump_json(OUTPUT / "evaluation.json", report)
    lines = ["# E5 Core ML FP32 转换审查", "",
             "仅在 Mac 上运行 Core ML CPU_ONLY；保持现有385条 PyTorch 文档向量不变，只替换 query 编码器。未接入Xcode、未运行iPhone推理、未测试Swift分词器或聊天生成。", "",
             f"{len(cases)}条测试案例（{report['unique_questions']}个不同问题）：原52题 + 反馈40题；都是已查看的回归题，不是盲测。", "",
             "## 数值与边界", "", f"最大向量逐维误差：{report['numerical']['max_absolute_error']:.9g}；最低余弦：{report['numerical']['min_cosine']:.15f}；最大文档相似度变化：{report['numerical']['max_document_score_delta']:.9g}。", "",
             f"动态长度/语言/padding探针：{report['probes_passed']}/{report['probe_count']}通过。门槛：逐维误差≤1e-4、余弦≥0.9999、原通过检查不退步。结果：{'通过' if report['numerical_and_recall_gate_passed'] else '未通过'}。", "",
             "## Top-k 漂移", "", "比较来源事实编号的顺序及集合；纯向量前1/4/10使用现有过滤与父事实去重。混合结果仍含BM25、精确词条及关联对白，因此另报纯向量结果。双方都为空时视为一致（重合率1）；各项空结果计数见evaluation.json。", "",
             "| 排名 | 事实编号顺序变化 | chunk编号顺序变化 | chunk集合变化 | chunk平均重合率 | 最大共同chunk名次变化 |", "| --- | ---: | ---: | ---: | ---: | ---: |"]
    for key, v in report["chunk_rank_drift"].items():
        lines.append(f"| {key} | {report['rank_drift'][key]['ordered_changed']}/{len(rows)} | {v['ordered_changed']}/{len(rows)} | {v['set_changed']}/{len(rows)} | {v['mean_overlap']:.2%} | {v['max_common_rank_shift']} |")
    lines += ["", "## 召回回归", "", "| 模式 / 编码器 | 原题可回答检查 | 目标事实@4 | 目标对白@2 | 无证据返回空 | 反馈检查 |", "| --- | ---: | ---: | ---: | ---: | ---: |"]
    for mode, backends in summaries.items():
        for backend, values in backends.items():
            original = values["original"]
            fmt = lambda v: f"{v['passed']}/{v['total']}"
            lines.append(f"| {mode} / {backend} | {fmt(original['positive_cases'])} | {fmt(original['fact_hit_at_4'])} | {fmt(original['dialogue_hit_at_2'])} | {fmt(original['negative_abstention'])} | {fmt(values['feedback'])} |")
    lines += ["", "反馈40题检查包含网名、外号反应、术语释义、来源及主体范围；纯向量模式没有词条关联对白优先，所以不应以混合模式的通过率代替其结果。无阈值最近邻仍会返回无证据题的相似结果，本轮不调阈值。", "",
              "## 逐题排名", "", "下表以事实前4为主；完整前10、对白前2、分数、命中检查及来源见 retrieval-comparison.jsonl。", "",
              "| 案例 | 问题 | 纯向量事实@4变化 | 混合事实@4变化 | 混合对白@2变化 |", "| --- | --- | --- | --- | --- |"]
    for row in rows:
        show = lambda key: "无" if row["rank_drift"][key]["ordered_equal"] else " → ".join(", ".join(row["rank_drift"][key][k]) for k in ["before", "after"])
        lines.append(f"| {row['suite']}/{row['case']['id']} | {row['case']['question'].replace('|', '／')} | {show('dense_facts')} | {show('hybrid_facts')} | {show('hybrid_dialogue_examples')} |")
    t = report["mac_cpu_only_timing"]
    lines += ["", "## 运行边界与下一步", "",
              f"本机加载/编译 {t['model_load_compile_seconds']:.3f}s；首个预测 {t['first_prediction_ms']:.2f}ms；其余查询预测中位数 {t['warm_prediction_median_ms']:.2f}ms、p95 {t['warm_prediction_p95_ms']:.2f}ms。不含分词，非重复微基准，不代表iPhone Air性能。", "",
              "coremltools9.0提示torch2.14.1超出其声明已测试版本（2.7.0）；本轮未降级原环境，以实际转换和数值检查补充验证。scikit-learn转换API的版本提示不涉及此次PyTorch转换。", "",
              "分词仍由原Python tokenizer完成，tokenizer-golden.jsonl可用于后续Swift逐ID对齐。当前只证明此模型在Mac CPU上的所测query可与旧文档向量配合；不是Swift/App/iPhone全链路通过，也不证明未知问题拒答或生成回答正确。", "",
              "等待用户审查本报告后，再进入Swift tokenizer对齐及App资源集成；本轮不自动导入Xcode。", "",
              "转换精度显式指定FLOAT32，未量化；参考[Apple typed execution](https://apple.github.io/coremltools/docs-guides/source/typed-execution.html)与[PyTorch转换流程](https://apple.github.io/coremltools/docs-guides/source/convert-pytorch-workflow.html)。", ""]
    (OUTPUT / "REVIEW.md").write_text("\n".join(lines))
    print(json.dumps(report, ensure_ascii=False, indent=2))
    if not report["numerical_and_recall_gate_passed"]:
        raise SystemExit("FP32数值/召回检查未通过，禁止进入App资源集成")


if __name__ == "__main__":
    evaluate()
