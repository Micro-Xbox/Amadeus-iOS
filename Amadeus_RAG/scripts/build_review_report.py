#!/usr/bin/env python3
"""从候选标注生成中文审查页与覆盖清单，不修改人工候选数据。"""

import json
from collections import Counter, defaultdict
from validate_review import ROOT, REVIEW, read_jsonl, validate

CATEGORY_ZH = {
    "personal_experience": "亲历／自传", "learned_information": "听说得知",
    "belief_at_time": "阶段性判断", "knowledge_state": "阶段知情状态",
    "memory_fragment": "模糊记忆", "external_lore": "外部剧情",
    "style_reference": "表达风格", "quarantine": "隔离待核",
}


def source_link(source, start, end):
    local = f"../{source['local_path']}"
    return (f"[本地原文 L{start}–L{end}]({local}#L{start}) · "
            f"[GitHub文本视图]({source['url']}?plain=1#L{start}-L{end})")


def source_excerpt(ref, sources):
    """仅用于人工阅读的带行号摘录，不生成检索片段。"""
    raw = (ROOT / sources[ref["source_id"]]["local_path"]).read_text(encoding="utf-8").splitlines()
    lower, upper = max(1, ref["line_start"] - 2), min(len(raw), ref["line_end"] + 2)
    selected = [(i, raw[i - 1]) for i in range(lower, upper + 1) if raw[i - 1].strip()]
    lines = [f"英文原文及相邻上下文（L{lower}–L{upper}，空行省略）：", "", "~~~text"]
    if len(selected) > 24:
        selected = selected[:16] + [(None, "……中间内容省略，完整原文可通过本地链接查看……")] + selected[-8:]
    for number, text in selected:
        lines.append(f"{number:>4} | {text}" if number is not None else text)
    lines.extend(["~~~", ""])
    return lines


def quarantine_group(fact, turns):
    refs = fact["source_refs"]
    related = [t for t in turns if any(
        r["source_id"] == "sg_dialogue_en" and t["line_start"] <= r["line_end"] and r["line_start"] <= t["line_end"]
        for r in refs)]
    if related and all(not t["text_en"] for t in related):
        return "空角色标签，没有有效对白"
    if related and all(t["speaker_id"] == "unknown" for t in related):
        return "有短句，但说话人未知"
    return "有实质剧情，需确认归属或适用范围"


def render_quarantine(facts, sources, turns):
    records = [f for f in facts if f["proposed_classification"] == "quarantine"]
    groups = defaultdict(list)
    for fact in records:
        groups[quarantine_group(fact, turns)].append(fact)
    lines = [
        "# 隔离待核记录 · 内容与英文上下文", "",
        "这里的“隔离”表示暂不用于角色知识，不表示剧情一定有错。所有片段直接附在下方，无需前往 GitHub 定位行号。", "",
        "空角色标签没有可以恢复的对白，保持不入库即可，不要求你补查原作。未知短句主要缺少说话人；其余实质片段才需要讨论分类、场景与知情边界。", "",
        "| 类型 | 数量 |", "| --- | --- |",
    ]
    for label, rows in groups.items():
        lines.append(f"| {label} | {len(rows)} |")
    for label, rows in groups.items():
        lines.extend(["", f"## {label}", ""])
        for fact in rows:
            lines.extend([f"### {fact['id']}", "", fact["claim_zh"], "",
                          "为何隔离：" + fact["annotation_basis_zh"], ""])
            if fact["uncertainties_zh"]:
                lines.extend(["待核点：" + "；".join(fact["uncertainties_zh"]), ""])
            for ref in fact["source_refs"]:
                lines.extend([source_link(sources[ref["source_id"]], ref["line_start"], ref["line_end"]), ""])
                lines.extend(source_excerpt(ref, sources))
    (REVIEW / "QUARANTINE-REVIEW.md").write_text("\n".join(lines) + "\n", encoding="utf-8")


def render_persona_supplement(sources):
    data = json.loads((REVIEW / "persona-supplement.json").read_text(encoding="utf-8"))
    lines = [
        "# 人格补充 · 外号、网络用语与核心性格", "",
        "昵称证据来自固定版本对白，和社区人格简介分开保存。原文形式、中文对照、说话人和她的反应分别记录；没有找到原词时明确说明。所有补充候选尚未启用。", "",
        "## 核心性格", "",
    ]
    for trait in data["core_traits"]:
        lines.extend([f"### {trait['trait_zh']}", "", trait["description_zh"], "",
                      f"审核依据：{trait['review_basis']}；性格定位：{trait['classification_status']}。", ""])
    lines.extend(["## 外号定位", "", "| 外号 | 中文对照 | 证据状态 |", "| --- | --- | --- |"])
    for item in data["nicknames"]:
        lines.append(f"| {item['name_en']} | {'、'.join(item['aliases_zh'])} | {item['evidence_status']} |")
    lines.extend(["", "## 网络用语定位", "", "“傲娇乙”归入调侃用语，和外号分开。中文释义依据用户说明，英文词形依据仓库摘录。", ""])
    for item in data["expressions"]:
        lines.append(f"- {'／'.join(item['aliases_zh'])}：{item['meaning_zh']}")
    for item in data["nicknames"] + data.get("handles", []) + data["expressions"]:
        lines.extend(["", f"## {item['id']} · {item['name_en']}", "",
                      item["summary_zh"], "", "她的反应：" + item["reaction_zh"], "",
                      "原文形式：" + "、".join(item["variants_en"]), ""])
        if item.get("performance_policy_zh"):
            lines.extend(["用户指定表现（与原文证据分开）：" + item["performance_policy_zh"], ""])
        if item.get("query_aliases"):
            lines.extend(["额外查询别名（不声称是原文词形）：" + "、".join(item["query_aliases"]), ""])
        if item.get("query_cue_groups"):
            lines.extend(["询问方式匹配（各组同时满足，组内任一命中）：" +
                          "；".join("／".join(group) for group in item["query_cue_groups"]), ""])
        if item.get("usage_zh"):
            lines.extend(["用法：" + item["usage_zh"], ""])
        if item["uncertainties_zh"]:
            lines.extend(["待核／限制：" + "；".join(item["uncertainties_zh"]), ""])
        for evidence in item["evidence"]:
            lines.extend([
                source_link(sources[evidence["source_id"]], evidence["line_start"], evidence["line_end"]),
                          "", evidence.get("explanation_zh", "固定英文原文；反应归属和用户指定表现见本条说明。"), "",
                "~~~text", evidence["excerpt_en"], "~~~", "",
            ])
    (REVIEW / "PERSONA-SUPPLEMENT.md").write_text("\n".join(lines) + "\n", encoding="utf-8")


def render_group(prefix, parents, facts, sources, turns):
    by_parent = defaultdict(list)
    for fact in facts:
        by_parent[fact["parent_id"]].append(fact)
    lines = [
        f"# {dict(a='对白前半段', b='对白后半段', story='剧情梗概', persona='人格参考')[prefix]} · 全量候选审查",
        "",
        "状态：所有新增候选待用户审核，尚未启用。中文为整理释义，不是官方译文。此页根据 JSONL 生成，修改请按稳定 ID 反馈。",
        "",
    ]
    if prefix == "persona":
        lines.extend(["另见[对白中的外号与核心性格补充](PERSONA-SUPPLEMENT.md)：昵称证据来自 transcript，不冒充人格简介原文。", ""])
    for parent in parents:
        lines.extend([
            f"## {parent['id']} · {parent['title_zh']}", "",
            source_link(sources[parent["source_id"]], parent["line_start"], parent["line_end"]), "",
            parent["summary_zh"], "",
        ])
        if parent.get("scope"):
            scope = parent["scope"]
            lines.extend([f"场景范围：{scope.get('stage_zh') or '未指定'}；路线：{', '.join(scope.get('route_ids', [])) or '未指定'}。", ""])
        if parent.get("knowledge_zh"):
            lines.extend(["知情边界：" + parent["knowledge_zh"], ""])
        if parent.get("uncertainties_zh"):
            lines.extend(["场景待核：" + "；".join(parent["uncertainties_zh"]), ""])
        flagged = [t for t in turns if t["parse_flags"] and parent["source_id"] == "sg_dialogue_en"
                   and parent["line_start"] <= t["line_start"] <= parent["line_end"]]
        if flagged:
            lines.extend(["解析待核：" + "；".join(f"{t['id']}（L{t['line_start']}，{', '.join(t['parse_flags'])}）" for t in flagged), ""])
        if not by_parent[parent["id"]]:
            lines.extend(["本来源单元未单独提取事实；请结合概述和原文检查是否有遗漏。", ""])
        for fact in by_parent[parent["id"]]:
            category = CATEGORY_ZH[fact["proposed_classification"]]
            lines.extend([f"### {fact['id']} · {category}", "", fact["claim_zh"], ""])
            if fact.get("retrieval_excluded"):
                lines.extend(["已排除检索：" + fact["retrieval_exclusion_reason_zh"], ""])
            refs = [source_link(sources[r["source_id"]], r["line_start"], r["line_end"]) for r in fact["source_refs"]]
            lines.extend([
                "出处：" + "；".join(refs) + "。",
                f"知情方式：{fact['known_via']}；证据：{fact['evidence_quality']}。",
                "",
                "标注依据：" + fact["annotation_basis_zh"], "",
            ])
            if fact["uncertainties_zh"]:
                lines.extend(["待核：" + "；".join(fact["uncertainties_zh"]), ""])
            if fact.get("response_rule_ids"):
                lines.extend(["回答规则：" + "、".join(fact["response_rule_ids"]), ""])
            if fact["proposed_classification"] == "quarantine":
                for ref in fact["source_refs"]:
                    lines.extend(source_excerpt(ref, sources))
    path = REVIEW / f"REVIEW-{prefix}.md"
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def render_knowledge_terms(sources):
    data = json.loads((REVIEW / "knowledge-terms.json").read_text())
    lines = ["# 关键设定释义审查", "", "8个手写中文释义，不导入tip list或维基正文，不生成新的术语embedding。",
             "每项分述保留来源和知情边界；kurisu查询排除external_lore分项。仅用于当前本地检索审查。", ""]
    for term in data["terms"]:
        lines.extend([f"## {term['id']} · {term['name_en']}", "", "查询别名：" + "、".join(term['aliases_zh'] + term['variants_en']), "",
                      "边界：" + term['limits_zh'], ""])
        for facet in term['facets']:
            lines.extend(["### " + facet['id'], "", facet['claim_zh'], "",
                          "知情范围：" + facet['knowledge_scope_zh'], "", "分类：" + facet['classification_hint'], ""])
            for ref in facet['source_refs']:
                lines.extend([source_link(sources[ref['source_id']], ref['line_start'], ref['line_end']), ""])
    (REVIEW / "REVIEW-knowledge-terms.md").write_text("\n".join(lines) + "\n")


def build():
    stats = validate()
    manifest = json.loads((ROOT / "sources.json").read_text(encoding="utf-8"))
    sources = {s["id"]: s for s in manifest["sources"]}
    turns = read_jsonl("dialogue_turns.jsonl")
    groups = [
        ("a", read_jsonl("dialogue-a.scenes.jsonl"), read_jsonl("dialogue-a.facts.jsonl")),
        ("b", read_jsonl("dialogue-b.scenes.jsonl"), read_jsonl("dialogue-b.facts.jsonl")),
        ("story", read_jsonl("story.units.jsonl"), read_jsonl("story.facts.jsonl")),
        ("persona", read_jsonl("persona.units.jsonl"), read_jsonl("persona.facts.jsonl")),
    ]
    all_facts = [f for _, _, facts in groups for f in facts]
    render_quarantine(all_facts, sources, turns)
    render_persona_supplement(sources)
    render_knowledge_terms(sources)
    supplement = json.loads((REVIEW / "persona-supplement.json").read_text(encoding="utf-8"))
    issues = []
    for turn in turns:
        if turn["parse_flags"]:
            issues.append({
                "id": "issue-" + turn["id"], "record_id": turn["id"], "kind": "parse",
                "source_refs": [{"source_id": turn["source_id"], "line_start": turn["line_start"], "line_end": turn["line_end"]}],
                "reasons": turn["parse_flags"], "review_status": "pending",
            })
    parent_coverage = []
    for prefix, parents, facts in groups:
        counts = Counter(f["parent_id"] for f in facts)
        render_group(prefix, parents, facts, sources, turns)
        for parent in parents:
            parent_coverage.append({
                "id": parent["id"], "source_id": parent["source_id"],
                "line_start": parent["line_start"], "line_end": parent["line_end"],
                "fact_candidate_count": counts[parent["id"]],
                "disposition": parent.get("disposition", "candidate"),
            })
            if parent.get("uncertainties_zh"):
                issues.append({
                    "id": "issue-" + parent["id"], "record_id": parent["id"], "kind": "scene_scope",
                    "source_refs": [{"source_id": parent["source_id"], "line_start": parent["line_start"], "line_end": parent["line_end"]}],
                    "reasons": parent["uncertainties_zh"], "review_status": "pending",
                })
        for fact in facts:
            if fact["uncertainties_zh"]:
                issues.append({
                    "id": "issue-" + fact["id"], "record_id": fact["id"], "kind": "fact_annotation",
                    "source_refs": fact["source_refs"], "reasons": fact["uncertainties_zh"], "review_status": "pending",
                })
    for item in supplement["nicknames"] + supplement["expressions"]:
        if item["uncertainties_zh"]:
            issues.append({
                "id": "issue-" + item["id"], "record_id": item["id"],
                "kind": "expression_annotation" if item.get("kind") == "dialogue_expression" else "nickname_annotation",
                "source_refs": [
                    {key: evidence[key] for key in ("source_id", "line_start", "line_end")}
                    for evidence in item["evidence"]
                ],
                "reasons": item["uncertainties_zh"], "review_status": "pending",
            })
    (REVIEW / "review_issues.jsonl").write_text("".join(json.dumps(row, ensure_ascii=False) + "\n" for row in issues), encoding="utf-8")
    coverage = {
        "schema_version": "1.0-review",
        "scope_zh": "固定版本纳入的三个源文件，不是完整VN剧本覆盖声明。",
        "source_units": parent_coverage,
        "source_lines_accounted_for": stats["all_source_lines_accounted_for"],
        "all_turns_assigned_once": stats["all_turns_assigned_once"],
        "units_without_fact_candidates": [r["id"] for r in parent_coverage if not r["fact_candidate_count"]],
        "semantic_completeness_zh": "所有原文有来源位置和归属单元，但不代表每个值得提取的细节都已完美标注；请人工审查候选事实是否遗漏或误判。",
        "issues_count": len(issues),
        "persona_supplement": stats["persona_supplement"],
    }
    (REVIEW / "coverage.json").write_text(json.dumps(coverage, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    header = [
        "# 本篇 VN 全量整理 · 审查入口", "",
        "本批按已确认分类完成整理，并汇总检查来源与覆盖。所有新标注待用户审核，runtime_eligible=false。未进行 chunking、embedding、检索或 App 接入。", "",
        "先读此页，再打开下面四份中文审查页；原始英文保存在 ../raw/，结构化英文发言保存在 dialogue_turns.jsonl。", "",
        "| 审查范围 | 来源物理行 | 场景／来源单元 | 候选事实／风格记录 |",
        "| --- | --- | --- | --- |",
    ]
    titles = {"a": "对白前半段", "b": "对白后半段", "story": "剧情梗概", "persona": "人格参考"}
    for prefix, parents, facts in groups:
        header.append(f"| [{titles[prefix]}](REVIEW-{prefix}.md) | {parents[0]['line_start']}–{parents[-1]['line_end']} | {len(parents)} | {len(facts)} |")
    header.extend([
        "", f"原始对白：{len(turns)} 条；候选事实／风格记录共 {len(all_facts)} 条。",
        f"另有 {len(supplement['nicknames'])} 组外号、{len(supplement['expressions'])} 组网络用语补充，单独保存于 persona-supplement.json，不重复计入上述事实数。",
        "", "## 优先审查的边界", "",
        "- SG-005：已移除样例和对应长期无知事实；原文留存。后期告知的知识与早期场景状态分开。",
        "- SG-007：开场场景由你确认；未知标签与空发言仍待逐句核对。",
        "- SG-008：SG重逢只保留模糊回忆，不推导完整α线记忆。",
        "- SG-011：与冈部的亲密关系保留；对白和梗概分别注明证据等级。",
        "- VN分支：结局整体资料引用 vn_branch_disclosure；声明后允许角色评价。具体亲历事件独立保存。",
        "- 科学解释、假设、玩笑和角色当时判断不自动成为客观事实或永久立场。",
        "", "可先按这些稳定编号定位：", "",
        "| 重点 | 候选记录 |",
        "| --- | --- |",
        "| 开场询问 | sg-scene-000001；sg-fact-a-0001／0002 |",
        "| D-Mail 早期正面记忆／冈部自述 | sg-fact-a-0084／0086；SG-005 无知知识卡未保留 |",
        "| 后期冈部告知 | sg-fact-b-0040／0063／0091／0092 |",
        "| SG重逢模糊记忆 | sg-fact-b-0118／0120；0119主观扩展已依用户意见删除 |",
        "| 原作亲密关系 | sg-fact-b-0106／0107；sg-fact-story-0153／0177 等 |",
        "", "## 自动检查与限制", "",
        f"- 三个源文件的 Git blob 与 SHA256 已核验；对白 {sources['sg_dialogue_en']['line_count']} 行、梗概 {sources['sg_story_en']['line_count']} 行、人格参考 {sources['sg_persona_en']['line_count']} 行均有归属。",
        "- 检查 JSONL、稳定编号、来源范围、父子关系、原文一致性、全部发言无重叠覆盖，以及新标注均待审／禁用。",
        f"- 原始发言状态：{json.dumps(stats['turn_dispositions'], ensure_ascii=False)}。",
        f"- 解析标记：{json.dumps(stats['parse_flag_counts'], ensure_ascii=False)}；不同标记可落在同一条发言上，数量不能直接相加。",
        "- 覆盖检查证明原文没有在整理流程中静默丢弃；不能替代你对剧情、说话人、分类和重要事实遗漏的审查。",
        "- 所有场景边界为候选，不是检索用长度分块；来源梗概及人格简介不独立证明原始VN事实。",
        "", "## 文件与复现", "",
        "- [机器覆盖报告](coverage.json)、[机器校验结果](validation.json)、[全部待核问题](review_issues.jsonl)。",
        "- [隔离片段内容与英文上下文](QUARANTINE-REVIEW.md)、[对白外号与核心性格补充](PERSONA-SUPPLEMENT.md)。",
        "- [字段契约](SCHEMA.md)、[角色回答规则](response_rules.json)。",
        "- [对白前半整理说明](dialogue-a.notes.md)、[对白后半整理说明](dialogue-b.notes.md)、[梗概与人格整理说明](story-persona.notes.md)。",
        "- 在项目根目录运行 python3 Amadeus_RAG/scripts/prepare_review.py 可从原始快照重建发言表；加 --refresh 才重新下载固定版本。",
        "- 运行 python3 Amadeus_RAG/scripts/build_review_report.py 可校验并重建本审查页；候选分类需逐场景审核维护，不会由解析脚本自动重新推断。",
        "", "## 如何反馈", "",
        "按稳定编号回复，例如“sg-fact-b-0012 改为听说得知，依据……”“sg-scene-001234 应拆成两个场景，边界在原文L……”。分类、事实内容、知情方式、世界线范围和原文归属可分别修改；通过部分候选不代表全部候选通过。", "",
    ])
    (REVIEW / "README.md").write_text("\n".join(header), encoding="utf-8")
    print(f"审查页已生成：{len(all_facts)} 条候选，{len(issues)} 项待核。")


if __name__ == "__main__":
    build()
