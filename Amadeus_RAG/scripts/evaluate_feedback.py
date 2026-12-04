"""针对用户指出的短词、反应上下文和释义缺口做回归，不冒充独立盲测。"""

import json

from build_chunks import dump_json, dump_jsonl
from embedding_model import encode
from prepare_environment import ROOT, sha256
from retrieve import Retriever, OUTPUT, read_jsonl

CASES = ROOT / "eval/feedback-cases.jsonl"
EXCLUDED = {"sg-fact-a-0003", "sg-fact-a-0087"}


def evaluate():
    retriever = Retriever()
    cases = read_jsonl(CASES)
    vectors = encode(retriever.model, ["query: " + c["question"] for c in cases])
    records = []
    assert EXCLUDED.isdisjoint(c["source_record_id"] for c in retriever.chunks)
    for case, vector in zip(cases, vectors):
        result = retriever.search(case["question"], view=case["view"], query_vector=vector)
        entries = {e["id"]: e for e in result["exact_lookup"]}
        dialogue = {c["source_record_id"] for c in result["dialogue_examples"]}
        facts = {c["source_record_id"] for c in result["facts"]}
        evidence = "\n".join(e["excerpt_en"] for item in entries.values() for e in item.get("evidence", []))
        checks = {
            "term_hit": set(case["expected_lookup_ids"]) <= entries.keys(),
            "unrelated_term_absent": not (set(case.get("forbidden_lookup_ids", [])) & entries.keys()),
            "fact_hit_at_4": not case.get("expected_fact_ids_any") or bool(facts & set(case["expected_fact_ids_any"])),
            "reaction_dialogue_hit_at_2": not case["expected_dialogue_ids_any"] or bool(dialogue & set(case["expected_dialogue_ids_any"])),
            "verbatim_evidence_present": all(anchor in evidence for anchor in case["evidence_anchors"]),
            "definitions_have_sources": all(item.get("facets") and item.get("evidence") and item.get("definition_zh")
                                            for item in entries.values() if item["kind"] == "knowledge_term"),
            "external_facets_excluded": all(f["classification_hint"] != "external_lore" for item in entries.values() for f in item.get("facets", [])),
            "user_policy_separate": all(item.get("performance_policy_basis") == "user_instruction_2026-10-24"
                                        for item in entries.values() if item["id"] == "persona-handle-kurigohan"),
        }
        records.append({"case": case, "checks": checks, "passed": all(checks.values()),
                        "exact_lookup": result["exact_lookup"],
                        "fact_ids": [c["source_record_id"] for c in result["facts"]],
                        "dialogue_examples": [{k: c[k] for k in ["source_record_id", "claim_zh", "source_refs"]} for c in result["dialogue_examples"]]})
    report = {"cases_sha256": sha256(CASES), "bundle_manifest_sha256": sha256(retriever.folder / "manifest.json"),
              "case_count": len(cases), "passed": sum(r["passed"] for r in records),
              "reaction_cases": sum(bool(c["expected_dialogue_ids_any"]) for c in cases),
              "excluded_record_ids": sorted(EXCLUDED),
              "limits_zh": "针对用户反馈编写的回归题。检查词条、指定的逐字证据、关联对白和网名事实；NULLPO情节来自用户补充，其关联对白只提供@channel语气上下文，不证明缺失的VN接梗台词。反例只检查不误触发词条，不代表整次查询拒答。不评估生成回答、未命中问法、泛化能力或每个设定是否穷尽。"}
    dump_json(OUTPUT / "feedback-evaluation.json", report)
    dump_jsonl(OUTPUT / "feedback-results.jsonl", records)
    lines = ["# 用户反馈回归", "", f"通过 {report['passed']}/{len(cases)}；其中{report['reaction_cases']}题检查关联对白。",
             "", report['limits_zh'], "", "| 编号 | 问题 | 结果 |", "| --- | --- | --- |"]
    lines += [f"| {r['case']['id']} | {r['case']['question']} | {'通过' if r['passed'] else '未通过：' + ', '.join(k for k,v in r['checks'].items() if not v)} |" for r in records]
    lines += ["", "## 实际返回的释义与反应", ""]
    for r in records:
        lines += ["### " + r["case"]["id"] + " · " + r["case"]["question"], ""]
        for item in r["exact_lookup"]:
            lines += [item.get("definition_zh", item.get("reaction_zh", item.get("summary_zh", ""))), ""]
            if item.get("performance_policy_zh"):
                lines += ["用户指定表现：" + item["performance_policy_zh"], ""]
            if item.get("limits_zh"):
                lines += ["边界：" + item["limits_zh"], ""]
        lines += ["关联对白：" + "、".join(c["source_record_id"] for c in r["dialogue_examples"]), ""]
    (OUTPUT / "FEEDBACK-EVALUATION.md").write_text("\n".join(lines) + "\n")
    print(json.dumps(report, ensure_ascii=False, indent=2))
    if report["passed"] != len(cases):
        raise SystemExit("反馈回归存在失败，详见FEEDBACK-EVALUATION.md")


if __name__ == "__main__":
    evaluate()
