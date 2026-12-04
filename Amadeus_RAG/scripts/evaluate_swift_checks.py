#!/usr/bin/env python3
"""核验Swift实际输出，计算原92题排名漂移并生成中文审查页。"""

import json
import subprocess
from collections import Counter

import numpy as np

from build_chunks import dump_json, dump_jsonl
from evaluate_coreml import feedback_checks
from evaluate_retrieval import assess, summary
from prepare_environment import ROOT, sha256
from retrieve import Retriever, rank, read_jsonl

OUTPUT = ROOT / "swift-v1"


def lines(path):
    # Unicode测试包含U+0085/U+2028/U+2029，JSONL只按真正的LF分行。
    return [json.loads(s) for s in path.read_text().split("\n") if s]


def evaluate():
    fixture_manifest = json.loads((OUTPUT / "fixtures-manifest.json").read_text())
    fixtures = lines(OUTPUT / "fixtures.jsonl")
    results = lines(OUTPUT / "native-smoke-results.jsonl")
    golden = lines(ROOT / "coreml-v1/tokenizer-golden.jsonl")
    golden_results = lines(OUTPUT / "native-golden-results.jsonl")
    smoke_summary = json.loads((OUTPUT / "native-smoke-results.jsonl.summary.json").read_text())
    assert sha256(OUTPUT / "fixtures.jsonl") == fixture_manifest["fixtures_sha256"] == smoke_summary["input_sha256"]
    assert [r["id"] for r in results] == [f["id"] for f in fixtures]
    assert len(golden) == len(golden_results) == 92
    assert [r["id"] for r in golden_results] == [f["id"] for f in golden]
    assert all(r["passed"] for r in golden_results + results)
    for item, result in zip(fixtures, results):
        if "expected_error" in item:
            assert result["error"] == item["expected_error"]
        else:
            assert result["input_ids"] == item["input_ids"]
            assert result["attention_mask"] == item["attention_mask"]
        if "expected_embedding" in item:
            a, b = np.array(result["embedding"], dtype=np.float64), np.array(item["expected_embedding"], dtype=np.float64)
            assert np.max(np.abs(a-b)) <= 1e-4
            assert np.dot(a, b)/(np.linalg.norm(a)*np.linalg.norm(b)) >= .9999
    for name, digest in fixture_manifest["effective_tokenizer_files"].items():
        assert sha256(ROOT / fixture_manifest["effective_tokenizer_path"] / name) == digest
    conversion = json.loads((ROOT / "coreml-v1/conversion.json").read_text())
    for name, digest in conversion["files"].items():
        assert sha256(ROOT / conversion["package_path"] / name) == digest
    retriever = Retriever()
    assert sha256(retriever.folder / "manifest.json") == fixture_manifest["source_bundle_manifest_sha256"]
    cases = {"query_original": read_jsonl(ROOT / "eval/cases.jsonl"),
             "query_feedback": read_jsonl(ROOT / "eval/feedback-cases.jsonl")}
    case_index = {(suite, c["id"]): c for suite, items in cases.items() for c in items}
    drift_records, suite_results = [], {}
    for fixture, result in zip(fixtures, results):
        if fixture["suite"] not in cases:
            continue
        case = case_index[(fixture["suite"], fixture["id"])]
        reference, actual = [np.array(v, dtype=np.float32) for v in [fixture["expected_embedding"], result["embedding"]]]
        row = {"suite": fixture["suite"], "id": case["id"], "question": case["question"], "ranks": {}}
        for k in [1, 4, 10]:
            hits = [rank(retriever.chunks, retriever.vectors, v, collection="facts", top_k=k, view=case["view"])
                    for v in [reference, actual]]
            ids = [[h["id"] for h in result] for result in hits]
            row["ranks"][f"dense_facts_at_{k}"] = {"pytorch": ids[0], "swift": ids[1], "equal": ids[0] == ids[1]}
        results_by_backend = [retriever.search(case["question"], query_vector=v, view=case["view"], mode="hybrid")
                              for v in [reference, actual]]
        for backend, search in zip(["pytorch", "swift"], results_by_backend):
            suite_results.setdefault((fixture["suite"], backend), []).append(search)
        for collection in ["facts", "dialogue_examples"]:
            ids = [[h["id"] for h in r[collection]] for r in results_by_backend]
            row["ranks"]["hybrid_" + collection] = {"pytorch": ids[0], "swift": ids[1], "equal": ids[0] == ids[1]}
        checks = [assess(case, r) if fixture["suite"] == "query_original" else feedback_checks(case, r)
                  for r in results_by_backend]
        row["pytorch_checks"], row["swift_checks"] = checks
        row["check_regression"] = any(value and not checks[1][key] for key, value in checks[0].items())
        drift_records.append(row)
    assert len(drift_records) == 92
    dump_jsonl(OUTPUT / "retrieval-comparison.jsonl", drift_records)
    metrics = {}
    for backend in ["pytorch", "swift"]:
        metrics[backend] = {
            "original": summary(cases["query_original"], suite_results[("query_original", backend)]),
            "feedback": {"passed": sum(row[backend + "_checks"]["pass"] for row in drift_records if row["suite"] == "query_feedback"),
                         "total": 40}}
    embeddings = [r for r in results if "embedding_passed" in r]
    source_files = [ROOT / "swift-tools/Package.swift", *sorted((ROOT / "swift-tools/Sources").rglob("*.swift")),
                    ROOT / "scripts/prepare_swift_checks.py", ROOT / "scripts/evaluate_swift_checks.py"]
    report = {
        "baseline_commit": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
        "original_golden_cases": len(golden_results), "original_golden_passed": sum(r["passed"] for r in golden_results),
        "cases": len(results), "suite_counts": dict(Counter(r["suite"] for r in fixtures)),
        "valid_input_parity": sum(r.get("ids_equal", False) and r.get("mask_equal", False) for r in results),
        "expected_rejections": sum("expected_error" in f for f in fixtures),
        "embedding_cases": len(embeddings), "embedding_passed": sum(r["embedding_passed"] for r in embeddings),
        "max_embedding_absolute_error": max(r["embedding_max_abs_error"] for r in embeddings),
        "min_embedding_cosine": min(r["embedding_cosine"] for r in embeddings),
        "ranking_changed_cases": {key: sum(not row["ranks"][key]["equal"] for row in drift_records) for key in drift_records[0]["ranks"]},
        "check_regressions": sum(row["check_regression"] for row in drift_records), "recall": metrics,
        "swift_version": subprocess.check_output(["xcrun", "swift", "--version"], text=True).strip(),
        "swift_external_dependencies": [], "platform": "macOS ARM64; Core ML CPU_ONLY", "iphone_tested": False,
        "source_sha256": {str(p.relative_to(ROOT)): sha256(p) for p in source_files},
        "artifacts_sha256": {name: sha256(OUTPUT / name) for name in ["fixtures.jsonl", "fixtures-manifest.json",
            "native-golden-results.jsonl", "native-expanded-results.jsonl", "native-smoke-results.jsonl", "retrieval-comparison.jsonl"]},
        "binary_sha256": sha256(ROOT / "swift-tools/.build/release/e5-check"),
        "model_package_files": conversion["files"], "mac_model_load_compile_seconds": smoke_summary["model_load_compile_seconds"],
    }
    assert report["check_regressions"] == 0 and all(v == 0 for v in report["ranking_changed_cases"].values())
    dump_json(OUTPUT / "evaluation.json", report)
    md = ["# Swift 本地分词与 Core ML smoke 审查", "",
          f"基线本地提交：`{report['baseline_commit'][:7]}`。本轮工具和结果仍在工作区，未修改App或Xcode工程，未运行iPhone推理。", "",
          "## 实测", "", "| 检查 | 结果 |", "| --- | --- |",
          "| 同一份原tokenizer-golden.jsonl | 92/92逐ID和mask一致 |",
          f"| 扩展JSONL有效输入 | {report['valid_input_parity']}/653，token ID、mask、padding逐项一致 |",
          "| 超长/非法padding | 3/3按预期拒绝，无静默截断 |",
          f"| Swift直接调用Core ML与Python向量 | {report['embedding_passed']}/{report['embedding_cases']} |",
          f"| 最大向量逐维误差 | {report['max_embedding_absolute_error']:.9g} |",
          f"| 最低向量余弦 | {report['min_embedding_cosine']:.15f} |",
          "| 原92题纯向量事实Top-1/4/10 | 0题漂移 |", "| 原92题混合事实前4/对白前2 | 0题漂移 |", "",
          "656条=原92题+385条文档+32条Unicode专项+4条原始输入+128条固定种子Unicode组合+2条511/512-token边界+9条padding+1条不加特殊token+3条拒绝。488条向量对照=92题+385文档+2边界+9 padding；其余额外输入只测分词。", "",
          "混合召回维持45/45可回答题、37/37目标事实和40/40反馈检查；原7道无证据题仍为0/7返回空，这次未新增拒答策略。", "",
          "## 核查发现与修复", "",
          "直接使用原始tokenizer.json及HF swift-transformers固定版本时，92题与385条文档都一致，但526条扩展测试只通过512条。14个失败例见[候选库原始结果](hf-expanded-results.jsonl)，输入快照见[hf-candidate-fixtures.jsonl](hf-candidate-fixtures.jsonl)。", "",
          "1. Transformers5.20.2加载XLM-R时会重建实际管线：运行时为Precompiled正规化，再做WhitespaceSplit→Metaspace；原JSON为Precompiled+Replace、再单独Metaspace。必须导出Python实际运行的tokenizer，而非把原JSON原封不动移植。", "",
          "2. 候选Swift库的PrecompiledNormalizer是简化NFKC实现；分解韩文等输入与模型自带字符映射不同。最终工具使用当前检查点专用Swift实现，直接读取同一张Darts字符映射表，随后做相同的空白切分和Unigram最高分分词。", "",
          "3. 词表键按UTF8字节比较，避免Swift String把规范等价字符合并。特殊token在正规化前识别；实际输入中的<pad>仍有mask=1，只有补齐的pad才是0。", "",
          "最终Swift包无外部SPM依赖，只使用Foundation、CryptoKit和CoreML；原候选库没有加入App。算法出处与许可证见[THIRD-PARTY.md](../swift-tools/THIRD-PARTY.md)。", "",
          "## 可复现性与边界", "",
          "[运行说明及模块职责](../swift-tools/README.md)；[汇总与哈希](evaluation.json)；[逐题召回排名](retrieval-comparison.jsonl)。Python只生成参考/核验结果；实际分词和Core ML预测由Swift二进制完成。", "",
          "支持当前E5单句输入，最多512 tokens，右侧padding；不实现句对、decode、采样或其他tokenizer配置。Unicode组合测试是固定种子的回归，不能穷尽所有Unicode序列；Swift与Rust的字素分组版本差异仍需在未来升级工具链时重跑。", "",
          "本机模型加载/编译约%.3fs，不含tokenizer初始化，也不是iPhone性能。分词器解析完整JSON词表及内存占用尚待Air真机评估；不能把本轮Mac通过当作App和iOS16真机已验证。" % report["mac_model_load_compile_seconds"], "",
          "后续App集成必须使用本轮导出的有效tokenizer及其哈希；不能退回原始JSON，也不能把ID=0的<s>当作padding。", ""]
    (OUTPUT / "REVIEW.md").write_text("\n".join(md))
    print(json.dumps({k: report[k] for k in ["cases", "valid_input_parity", "expected_rejections", "embedding_passed", "max_embedding_absolute_error", "ranking_changed_cases"]}, indent=2))


if __name__ == "__main__":
    evaluate()
