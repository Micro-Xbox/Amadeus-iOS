#!/usr/bin/env python3
"""检查来源、语料覆盖和候选标注契约；不评测检索或模型回答。"""

import hashlib
import json
from collections import Counter
from pathlib import Path
from source_text import extract_ref

ROOT = Path(__file__).resolve().parents[1]
REVIEW = ROOT / "review-v1"
CATEGORIES = {
    "personal_experience", "learned_information", "belief_at_time", "knowledge_state",
    "memory_fragment", "external_lore", "style_reference", "quarantine",
}
SCENE_REQUIRED = {
    "schema_version", "id", "kind", "title_zh", "source_id", "line_start", "line_end",
    "turn_start", "turn_end", "summary_zh", "classifications", "scope", "knowledge_zh",
    "boundary_status", "uncertainties_zh", "review_status", "runtime_eligible",
}
FACT_REQUIRED = {
    "schema_version", "id", "kind", "parent_id", "claim_zh", "proposed_classification",
    "source_refs", "source_speaker_ids", "experience_subject_id", "epistemic_subject_id",
    "known_via", "scope", "memory_clarity", "allowed_uses", "evidence_quality",
    "annotation_basis_zh", "uncertainties_zh", "review_status", "runtime_eligible",
}
UNIT_REQUIRED = {
    "schema_version", "id", "kind", "source_id", "line_start", "line_end", "title_zh",
    "summary_zh", "disposition", "review_status", "runtime_eligible",
}


def read_jsonl(name):
    rows = []
    for number, line in enumerate((REVIEW / name).read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            raise ValueError(f"{name}:{number}: JSONL含空行")
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError as error:
            raise ValueError(f"{name}:{number}: {error}") from error
    return rows


def require(condition, message):
    if not condition:
        raise ValueError(message)


def pending(row, required):
    require(not (required - row.keys()), f"{row.get('id')}: 缺字段 {required - row.keys()}")
    require(row["schema_version"] == "1.0-review", f"{row['id']}: schema版本错误")
    require(row["review_status"] == "pending" and row["runtime_eligible"] is False,
            f"{row['id']}: 候选记录意外获批或启用")
    for key in ("id", "kind", "title_zh", "summary_zh", "knowledge_zh", "claim_zh",
                "known_via", "annotation_basis_zh", "evidence_quality"):
        if key in row:
            require(isinstance(row[key], str), f"{row['id']}: {key}应为字符串")
    for key in ("classifications", "source_refs", "source_speaker_ids", "allowed_uses",
                "uncertainties_zh", "response_rule_ids"):
        if key in row:
            require(isinstance(row[key], list), f"{row['id']}: {key}应为列表")
    if "scope" in row:
        scope = row["scope"]
        require(isinstance(scope, dict), f"{row['id']}: scope应为对象")
        require(set(("worldline_label", "route_ids", "stage_zh", "status", "basis_zh")) <= scope.keys(),
                f"{row['id']}: scope缺字段")
        require(isinstance(scope["route_ids"], list), f"{row['id']}: route_ids应为列表")
        require(scope["status"] in ("unknown", "inferred_pending_review", "confirmed_by_user"),
                f"{row['id']}: scope状态错误")


def contiguous(rows, start, end, label):
    cursor = start
    for row in rows:
        require(row["line_start"] == cursor, f"{label}/{row['id']}: 覆盖缺口或重叠，应从{cursor}开始")
        require(row["line_end"] >= cursor, f"{row['id']}: 倒置范围")
        cursor = row["line_end"] + 1
    require(cursor == end + 1, f"{label}: 末尾覆盖到{cursor - 1}，应到{end}")


def validate_persona_supplement(source_lines, turns):
    data = json.loads((REVIEW / "persona-supplement.json").read_text(encoding="utf-8"))
    require(data["schema_version"] == "1.0-review" and data["kind"] == "persona_supplement",
            "人格补充类型或版本错误")
    require(data["review_status"] == "pending" and data["runtime_eligible"] is False,
            "人格补充未保持待审禁用")
    seen = set()
    for item in data["nicknames"] + data.get("handles", []) + data["expressions"]:
        require(item["id"] not in seen, "外号ID重复")
        seen.add(item["id"])
        require(item["review_status"] == "pending" and item["runtime_eligible"] is False,
                f"{item['id']}: 外号候选误启用")
        require(item["evidence_status"] in ("located", "not_found"), f"{item['id']}: 证据状态错误")
        require(bool(item["evidence"]) == (item["evidence_status"] == "located"),
                f"{item['id']}: 证据列表与定位状态不符")
        for evidence in item["evidence"]:
            raw = source_lines[evidence["source_id"]]
            lower, upper = evidence["line_start"], evidence["line_end"]
            require(1 <= lower <= upper <= len(raw), f"{item['id']}: 外号证据行号越界")
            passage = " ".join("\n".join(raw[lower - 1:upper]).split())
            excerpt = " ".join(evidence["excerpt_en"].split())
            require(bool(excerpt) and excerpt in passage, f"{item['id']}: 摘录与原文不一致")
            related = []
            for turn_id in evidence["turn_ids"]:
                require(turn_id in turns, f"{item['id']}: 未知发言ID")
                turn = turns[turn_id]
                require(turn["source_id"] == evidence["source_id"] and
                        turn["line_start"] <= upper and lower <= turn["line_end"],
                        f"{item['id']}: 发言与证据范围错位")
                related.append(turn)
            speakers = {t["speaker_id"] for t in related}
            if evidence["source_id"] == "sg_persona_en":
                speakers.add("persona_author")
            require(set(evidence["speaker_ids"]) <= speakers, f"{item['id']}: 说话人引用错误")
    for trait in data["core_traits"]:
        require(trait["runtime_eligible"] is False, "核心性格补充误启用")
        for ref in trait["source_refs"]:
            require(1 <= ref["line_start"] <= ref["line_end"] <= len(source_lines[ref["source_id"]]),
                    "核心性格来源越界")
    return {"nickname_count": len(data["nicknames"]), "expression_count": len(data["expressions"]),
            "handle_count": len(data.get("handles", [])),
            "core_trait_count": len(data["core_traits"])}


def validate_retrieval_terms(source_lines, facts):
    """释义是有出处的中文编写，不把词条匹配当作原作逐字台词。"""
    data = json.loads((REVIEW / "knowledge-terms.json").read_text())
    supplement = json.loads((REVIEW / "persona-supplement.json").read_text())
    by_id = {f["id"]: f for f in facts}
    items = data["terms"] + supplement["nicknames"] + supplement.get("handles", []) + supplement["expressions"]
    require(len({i["id"] for i in items}) == len(items), "检索词条ID重复")
    for item in items:
        for group in item.get("query_cue_groups", []):
            require(isinstance(group, list) and group and all(isinstance(c, str) and c.strip() for c in group),
                    f"{item['id']}: 查询线索必须为非空字符串组")
        for fid in item.get("linked_fact_ids", []):
            require(fid in by_id and not by_id[fid].get("retrieval_excluded"), f"{item['id']}: 关联无效事实")
            require(by_id[fid]["proposed_classification"] != "quarantine", "词条关联隔离资料")
        for evidence in item.get("evidence", []):
            passage = " ".join(extract_ref(evidence, source_lines).split())
            require(" ".join(evidence["excerpt_en"].split()) in passage, f"{item['id']}: 词条英文证据被改写")
    for item in data["terms"]:
        require(item["review_status"] == "pending" and item["runtime_eligible"] is False, "设定词条误启用")
        require(item["definition_zh"] and item["evidence"] and item["facets"], "设定词条缺少释义或证据")
        require(item["definition_zh"] == "".join(f["claim_zh"] for f in item["facets"]), "词条释义与分项依据不一致")
        for facet in item["facets"]:
            require(facet["source_refs"], "释义分项缺少出处")
            for ref in facet["source_refs"]:
                extract_ref(ref, source_lines)
    return len(data["terms"])


def validate():
    manifest = json.loads((ROOT / "sources.json").read_text(encoding="utf-8"))
    sources = {row["id"]: row for row in manifest["sources"]}
    source_lines = {}
    for source in sources.values():
        data = (ROOT / source["local_path"]).read_bytes()
        blob = hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()
        require(blob == source["git_blob_sha"], f"{source['id']}: Git blob校验失败")
        require(hashlib.sha256(data).hexdigest() == source["sha256"], f"{source['id']}: SHA256校验失败")
        lines = data.decode("utf-8").splitlines()
        require(len(lines) == source["line_count"], f"{source['id']}: 行数不一致")
        source_lines[source["id"]] = lines
    turns = read_jsonl("dialogue_turns.jsonl")
    contiguous(turns, 1, len(source_lines["sg_dialogue_en"]), "原始发言")
    turn_by_id = {row["id"]: row for row in turns}
    require(len(turn_by_id) == len(turns), "发言ID重复")
    for number, turn in enumerate(turns, 1):
        require(turn["id"] == f"sg-turn-{number:06d}", "发言ID顺序错误")
        pending(turn, {"id", "schema_version", "review_status", "runtime_eligible"})
        lines = source_lines[turn["source_id"]][turn["line_start"] - 1:turn["line_end"]]
        require(lines[0].startswith(turn["speaker_label"] + ":"), f"{turn['id']}: 标签不符")
        lines[0] = lines[0][len(turn["speaker_label"]) + 1:]
        require("\n".join(lines).strip() == turn["text_en"], f"{turn['id']}: 原文不一致")

    scenes = read_jsonl("dialogue-a.scenes.jsonl") + read_jsonl("dialogue-b.scenes.jsonl")
    contiguous(scenes, 1, len(source_lines["sg_dialogue_en"]), "对白场景")
    parents = {}
    covered_turns = []
    for scene in scenes:
        pending(scene, SCENE_REQUIRED)
        require(scene["source_id"] == "sg_dialogue_en", f"{scene['id']}: 来源不符")
        first, last = turn_by_id[scene["turn_start"]], turn_by_id[scene["turn_end"]]
        require(scene["line_start"] == first["line_start"] and scene["line_end"] == last["line_end"],
                f"{scene['id']}: 场景与发言边界不一致")
        require(scene["id"] == "sg-scene-" + scene["turn_start"].removeprefix("sg-turn-"),
                f"{scene['id']}: ID不稳定")
        require(bool(scene["classifications"]) and set(scene["classifications"]) <= CATEGORIES,
                f"{scene['id']}: 分类错误")
        covered_turns.extend(t["id"] for t in turns if scene["line_start"] <= t["line_start"] <= scene["line_end"])
        require(scene["id"] not in parents, "场景ID重复")
        parents[scene["id"]] = scene
    require(covered_turns == [t["id"] for t in turns], "场景未完整覆盖发言或顺序错误")

    unit_counts = {}
    for name, source_id in [("story.units.jsonl", "sg_story_en"), ("persona.units.jsonl", "sg_persona_en")]:
        units = read_jsonl(name)
        contiguous(units, 1, len(source_lines[source_id]), name)
        for unit in units:
            pending(unit, UNIT_REQUIRED)
            require(unit["source_id"] == source_id, f"{unit['id']}: 来源错误")
            require(unit["disposition"] in ("metadata", "candidate", "quarantine", "excluded"),
                    f"{unit['id']}: disposition错误")
            require(unit["id"] not in parents, f"{unit['id']}: 父记录ID重复")
            parents[unit["id"]] = unit
        unit_counts[name] = len(units)

    rules = json.loads((REVIEW / "response_rules.json").read_text(encoding="utf-8"))
    rule_ids = {rule["id"] for rule in rules["rules"]}
    facts = []
    file_counts = {}
    warnings = []
    for name in ["dialogue-a.facts.jsonl", "dialogue-b.facts.jsonl", "story.facts.jsonl", "persona.facts.jsonl"]:
        rows = read_jsonl(name)
        file_counts[name] = len(rows)
        for fact in rows:
            pending(fact, FACT_REQUIRED)
            require(fact["parent_id"] in parents, f"{fact['id']}: 不存在的parent")
            parent = parents[fact["parent_id"]]
            require(fact["proposed_classification"] in CATEGORIES, f"{fact['id']}: 分类错误")
            require(fact["memory_clarity"] in ("explicit", "vague", "not_applicable", "unknown"),
                    f"{fact['id']}: 记忆清晰度错误")
            require(fact["source_refs"], f"{fact['id']}: 缺来源")
            require(set(fact.get("response_rule_ids", [])) <= rule_ids, f"{fact['id']}: 引用未知规则")
            if fact["proposed_classification"] == "quarantine":
                require(fact["allowed_uses"] == [], f"{fact['id']}: 隔离内容有启用用途")
            for ref in fact["source_refs"]:
                extract_ref(ref, source_lines)
                require("char_start" not in ref or ref["source_id"] != "sg_dialogue_en",
                        f"{fact['id']}: 对白须保留完整发言，字符范围仅用于梗概／资料")
                require(ref["source_id"] == parent["source_id"], f"{fact['id']}: 来源与父记录不符")
                require(parent["line_start"] <= ref["line_start"] <= ref["line_end"] <= parent["line_end"],
                        f"{fact['id']}: 来源越过父记录范围")
            if parent["source_id"] == "sg_dialogue_en":
                speakers = {t["speaker_id"] for t in turns if any(
                    t["line_start"] <= ref["line_end"] and ref["line_start"] <= t["line_end"]
                    for ref in fact["source_refs"])}
                require(set(fact["source_speaker_ids"]) <= speakers, f"{fact['id']}: 来源发言人不符")
                if any(ref["line_start"] <= 2704 and ref["line_end"] >= 2688 for ref in fact["source_refs"]):
                    warnings.append({"id": fact["id"], "reason": "与已移除SG-005原段重叠，人工确认未重新建立长期无知事实"})
            elif parent["source_id"] == "sg_story_en":
                require(fact["source_speaker_ids"] == ["narrator"], f"{fact['id']}: 梗概发言人错误")
                require(fact["evidence_quality"] == "summary_only_requires_vn_confirmation",
                        f"{fact['id']}: 梗概证据限制缺失")
            else:
                require(fact["source_speaker_ids"] == ["persona_author"], f"{fact['id']}: 人格描述发言人错误")
            if fact["proposed_classification"] == "memory_fragment":
                require(fact["memory_clarity"] == "vague", f"{fact['id']}: 模糊记忆被写成清晰记忆")
            scope = fact["scope"]
            require(set(("worldline_label", "route_ids", "stage_zh", "status", "basis_zh")) <= scope.keys(),
                    f"{fact['id']}: scope缺字段")
            require(scope["status"] in ("unknown", "inferred_pending_review", "confirmed_by_user"),
                    f"{fact['id']}: scope状态错误")
        facts.extend(rows)
    all_ids = list(parents) + [r["id"] for r in facts] + list(turn_by_id)
    require(len(set(all_ids)) == len(all_ids), "全局ID重复")
    require("sg-fact-b-0119" not in all_ids, "已删除的主观扩展被重新加入")
    supplement_stats = validate_persona_supplement(source_lines, turn_by_id)
    term_count = validate_retrieval_terms(source_lines, facts)
    require(not any(p.name.startswith(("chunks.", "vectors.", "embeddings.")) for p in REVIEW.rglob("*")),
            "发现本轮禁止的检索分块或向量产物")
    report = {
        "schema_version": "1.0-review", "status": "passed", "sources_verified": len(sources),
        "source_line_counts": {key: len(lines) for key, lines in source_lines.items()},
        "raw_turn_count": len(turns), "turn_dispositions": dict(Counter(t["disposition"] for t in turns)),
        "parse_flag_counts": dict(Counter(flag for t in turns for flag in t["parse_flags"])),
        "dialogue_scene_count": len(scenes), "source_unit_counts": unit_counts,
        "fact_file_counts": file_counts, "fact_count": len(facts),
        "classification_counts": dict(Counter(f["proposed_classification"] for f in facts)),
        "persona_supplement": supplement_stats,
        "knowledge_term_count": term_count,
        "all_source_lines_accounted_for": True, "all_turns_assigned_once": True,
        "all_new_annotations_pending": True, "all_runtime_eligible_false": True,
        "review_warnings": warnings,
        "validation_limit_zh": "自动检查证明格式、引用、来源完整覆盖及禁用状态；不能证明剧情理解、说话人归属和每项候选事实均正确，须人工审核。",
    }
    (REVIEW / "validation.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return report


if __name__ == "__main__":
    print(json.dumps(validate(), ensure_ascii=False, indent=2))
