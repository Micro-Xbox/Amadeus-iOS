#!/usr/bin/env python3
"""构建待审检索片段；只用 tokenizer，不创建模型、向量或正式允许集。"""

import hashlib
import json
from collections import Counter
from pathlib import Path

from prepare_environment import MODEL_ID, REVISION, TOKENIZER_DIR, sha256
from validate_review import ROOT, REVIEW, read_jsonl, require, validate
from source_text import extract_ref

OUTPUT = ROOT / "chunking-v1"
BUDGET = 480
HARD_LIMIT = 512
DIALOGUE_TARGET = 350
RENDER_VERSION = "chunk-review-v1.1"
FACT_FILES = ["dialogue-a.facts.jsonl", "dialogue-b.facts.jsonl",
              "story.facts.jsonl", "persona.facts.jsonl"]
CATEGORY_ZH = {
    "personal_experience": "亲历候选", "learned_information": "听说得知",
    "belief_at_time": "阶段判断", "knowledge_state": "阶段知情",
    "memory_fragment": "模糊记忆", "external_lore": "外部剧情",
    "style_reference": "表达参考", "quarantine": "隔离",
}


def dump_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def dump_jsonl(path, rows):
    path.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows), encoding="utf-8")


def load_inputs():
    sources = json.loads((ROOT / "sources.json").read_text())["sources"]
    source_lines = {s["id"]: (ROOT / s["local_path"]).read_text().splitlines() for s in sources}
    records = [r for name in FACT_FILES for r in read_jsonl(name)]
    parents = {r["id"]: r for name in ["dialogue-a.scenes.jsonl", "dialogue-b.scenes.jsonl",
                                      "story.units.jsonl", "persona.units.jsonl"]
               for r in read_jsonl(name)}
    return records, read_jsonl("dialogue_turns.jsonl"), parents, source_lines, sources


def load_tokenizer():
    from transformers import AutoTokenizer

    environment = json.loads((ROOT / "environment.json").read_text())
    manifest = environment["tokenizer"]
    require(manifest["model_id"] == MODEL_ID and manifest["revision"] == REVISION,
            "tokenizer版本与环境记录不符")
    for name, digest in manifest["files"].items():
        require(sha256(TOKENIZER_DIR / name) == digest, f"tokenizer文件变化: {name}")
    tokenizer = AutoTokenizer.from_pretrained(TOKENIZER_DIR, local_files_only=True,
                                             trust_remote_code=False)
    require(tokenizer.model_max_length == HARD_LIMIT, "tokenizer长度上限变化")
    return tokenizer


def count_tokens(text, tokenizer):
    return len(tokenizer(text, add_special_tokens=True, truncation=False, verbose=False)["input_ids"])


def render_passage(text):
    return "passage: " + text


def overlaps(a, b):
    return (a["source_id"] == b["source_id"] and a["line_start"] <= b["line_end"]
            and b["line_start"] <= a["line_end"])


def turn_ref(turn):
    return {key: turn[key] for key in ["source_id", "line_start", "line_end"]}


def related_turns(record, turns):
    return [t for t in turns if any(overlaps(t, ref) for ref in record["source_refs"])]


def raw_evidence(refs, source_lines):
    return [{**ref, "text_en": extract_ref(ref, source_lines)}
            for ref in refs]


def dialogue_evidence(turns):
    return [{**turn_ref(t), "turn_id": t["id"], "speaker_id": t["speaker_id"],
             "speaker_label": t["speaker_label"], "text_en": t["text_en"]} for t in turns]


def evidence_text(evidence):
    return "\n".join((f"{e['speaker_label']}: " if "speaker_label" in e else "")
                     + e["text_en"] for e in evidence)


def header(record):
    scope = record["scope"]
    ranges = [scope["worldline_label"], ", ".join(scope["route_ids"]), scope["stage_zh"]]
    scope_text = " / ".join(s for s in ranges if s) or "范围待核，不能视为全时期通用"
    return f"{CATEGORY_ZH[record['proposed_classification']]}；范围：{scope_text}。"


def make_chunk(record, collection, text, evidence, evidence_mode, tokenizer):
    refs = [{key: e[key] for key in ["source_id", "line_start", "line_end", "char_start", "char_end"]
             if key in e} for e in evidence]
    payload = json.dumps([RENDER_VERSION, record["id"], collection, refs, text],
                         ensure_ascii=False, sort_keys=True).encode()
    digest = hashlib.sha256(payload).hexdigest()[:16]
    row = {
        "schema_version": "1.1-chunk-review", "id": f"sg-chunk-{digest}",
        "source_record_id": record["id"], "parent_id": record["parent_id"],
        "collection": collection, "classification": record["proposed_classification"],
        "claim_zh": record["claim_zh"], "text": text, "embedding_input": render_passage(text),
        "token_count": count_tokens(render_passage(text), tokenizer),
        "annotation_source_refs": record["source_refs"], "source_refs": refs,
        "turn_ids": [e["turn_id"] for e in evidence if "turn_id" in e],
        "source_evidence": evidence, "evidence_in_embedding_input": evidence_mode,
        "scope": {k: v for k, v in record["scope"].items() if k != "status"},
        "known_via": record["known_via"],
        "source_speaker_ids": record["source_speaker_ids"],
        "experience_subject_id": record["experience_subject_id"],
        "epistemic_subject_id": record["epistemic_subject_id"],
        "allowed_uses": record["allowed_uses"],
        "evidence_quality": record["evidence_quality"],
        "response_rule_ids": record.get("response_rule_ids", []),
        "uncertainties_zh": record["uncertainties_zh"],
        "source_review_status": record["review_status"], "review_status": "pending",
        "user_review_ids": record.get("user_review_ids", []),
        "runtime_eligible": False,
    }
    require(row["token_count"] <= BUDGET, f"片段超预算: {record['id']}")
    return row


def build_chunks(records, turns, tokenizer, source_lines):
    chunks, issues, decisions = [], [], []
    quarantines = [r for r in records if r["proposed_classification"] == "quarantine"]
    # 空标签不是可恢复的剧情，不阻挡相邻已署名台词；实质隔离内容不经其他事实绕回。
    substantive_refs = [ref for r in quarantines for ref in r["source_refs"]
                        if ref["source_id"] != "sg_dialogue_en"
                        or any(t["text_en"] for t in related_turns({"source_refs": [ref]}, turns))]

    def issue(record, code, explanation, refs=None, turn_ids=None):
        issues.append({"source_record_id": record["id"], "code": code,
                       "explanation_zh": explanation,
                       "source_refs": refs if refs is not None else record["source_refs"],
                       "turn_ids": turn_ids or [], "review_status": "pending"})

    for record in records:
        before, issue_start = len(chunks), len(issues)
        source_id = record["source_refs"][0]["source_id"]
        decision = {"source_record_id": record["id"], "chunk_ids": [], "issue_codes": []}
        if record.get("retrieval_excluded"):
            decision["disposition"] = "excluded_by_user_review"
            decision["reason_zh"] = record["retrieval_exclusion_reason_zh"]
        elif record["proposed_classification"] == "quarantine":
            decision["disposition"] = "excluded_quarantine"
        elif source_id == "sg_persona_en":
            decision["disposition"] = "persona_config_candidate"
        else:
            related = related_turns(record, turns) if source_id == "sg_dialogue_en" else []
            blocked_overlap = any(overlaps(ref, blocked) for ref in record["source_refs"] for blocked in substantive_refs)
            # 已有用户确认只允许SG重逢的模糊反应；不批准同源隔离记录的更宽解释。
            confirmed_vague_reunion = (record["scope"]["status"] == "confirmed_by_user"
                                       and record["memory_clarity"] == "vague"
                                       and "sg_reunion_vague_memory" in record.get("response_rule_ids", []))
            bad = [t for t in related if t["text_en"] and
                   (t["disposition"] != "parsed" or t["parse_flags"])]
            if bad:
                issue(record, "ambiguous_source_turn",
                      "证据包含未知说话人或跨空行续写，先保留完整原文待核，不生成该事实的检索片段。",
                      [turn_ref(t) for t in bad], [t["id"] for t in bad])
            elif blocked_overlap and not confirmed_vague_reunion:
                issue(record, "overlaps_substantive_quarantine",
                      "证据与有实质内容的隔离记录重叠，避免经另一条标注重新入库。")
            else:
                if blocked_overlap:
                    issue(record, "confirmed_vague_reunion_shared_source",
                          "同段存在隔离的扩展解释；按用户已确认边界，仅保留SG重逢的模糊反应，并携带sg_reunion_vague_memory规则。隔离记录本身仍排除。")
                clean = [t for t in related if t["text_en"] and t["disposition"] == "parsed"]
                evidence = dialogue_evidence(clean) if source_id == "sg_dialogue_en" else raw_evidence(
                    record["source_refs"], source_lines)
                if not evidence:
                    issue(record, "no_valid_evidence", "没有可用的非空证据。")
                else:
                    # 事实是原子中文标注；英文支持段能整体容纳时才一起编码。
                    # 放不下时完整证据仍留在metadata和审查页，不截取随机句子冒充支持。
                    if record["proposed_classification"] != "style_reference":
                        base = header(record) + "\n" + record["claim_zh"]
                        base += (f"\n认知主体：{record['epistemic_subject_id'] or '未指明'}；"
                                 f"知情方式：{record['known_via']}。")
                        if record["memory_clarity"] == "vague":
                            base += "\n仅为模糊记忆，不代表恢复完整经历。"
                        if source_id == "sg_story_en":
                            base += "\n来源为社区梗概，不能自动视为红莉栖亲历。"
                        full = base + "\n英文证据：\n" + evidence_text(evidence)
                        mode = "full" if count_tokens(render_passage(full), tokenizer) <= BUDGET else "metadata_only"
                        text = full if mode == "full" else base
                        if count_tokens(render_passage(text), tokenizer) > BUDGET:
                            issue(record, "oversize_atomic_fact", "原子标注自身超过预算，需人工拆解；没有截断。")
                        else:
                            chunks.append(make_chunk(record, "facts", text, evidence, mode, tokenizer))
                    if "style_reference" in record["allowed_uses"]:
                        if source_id != "sg_dialogue_en":
                            issue(record, "summary_is_not_verbatim_style",
                                  "梗概中的风格判断没有逐字对白，不生成语气示例。")
                        else:
                            # 不跨不连续的引用、空发言或未核实片段合并交流。
                            runs, run = [], []
                            for turn in related:
                                valid = turn in clean
                                adjacent = run and int(turn["id"].rsplit("-", 1)[1]) == int(run[-1]["id"].rsplit("-", 1)[1]) + 1
                                if run and (not valid or not adjacent):
                                    runs.append(run)
                                    run = []
                                if valid:
                                    run.append(turn)
                            if run:
                                runs.append(run)
                            for run in runs:
                                build_dialogue_run(record, run, tokenizer, chunks, issue)
            decision["disposition"] = ("chunked_with_pending_parts" if len(chunks) > before and len(issues) > issue_start
                                       else "chunked" if len(chunks) > before else "pending_source_review")
        decision["chunk_ids"] = [c["id"] for c in chunks[before:]]
        decision["issue_codes"] = sorted({i["code"] for i in issues[issue_start:]})
        decisions.append(decision)
    return chunks, issues, decisions


def build_dialogue_run(record, run, tokenizer, chunks, issue):
    # 一次交流以红莉栖回应收束：触发语与回应作为不可拆单元。
    exchanges, pending = [], []
    for turn in run:
        pending.append(turn)
        if turn["speaker_id"] == "kurisu":
            exchanges.append(pending)
            pending = []
    if pending:
        issue(record, "no_kurisu_response", "这组末尾对白没有红莉栖回应，不作为她的表达示例。",
              [turn_ref(t) for t in pending], [t["id"] for t in pending])

    def text_of(selected):
        return header(record) + "\n原文对白（语气参考，剧情范围限本段）：\n" + evidence_text(dialogue_evidence(selected))

    def flush(selected):
        if selected:
            chunk = make_chunk(record, "dialogue_examples", text_of(selected),
                               dialogue_evidence(selected), "full", tokenizer)
            chunk["context_status"] = ("starts_with_kurisu_requires_context_review"
                                       if selected[0]["speaker_id"] == "kurisu" else "trigger_and_response")
            chunks.append(chunk)

    group = []
    for exchange in exchanges:
        if count_tokens(render_passage(text_of(exchange)), tokenizer) > BUDGET:
            flush(group)
            group = []
            issue(record, "oversize_exchange", "触发语与红莉栖回应整体超预算，待人工确定边界；没有截断长发言。",
                  [turn_ref(t) for t in exchange], [t["id"] for t in exchange])
            continue
        merged = group + exchange
        if group and count_tokens(render_passage(text_of(merged)), tokenizer) > DIALOGUE_TARGET:
            flush(group)
            group = []
        group.extend(exchange)
    flush(group)


def validate_chunks(chunks, records, turns, tokenizer, source_lines):
    originals = {r["id"]: r for r in records}
    turn_map = {t["id"]: t for t in turns}
    require(len({c["id"] for c in chunks}) == len(chunks), "片段ID重复")
    for chunk in chunks:
        record = originals[chunk["source_record_id"]]
        require(chunk["schema_version"] == "1.1-chunk-review", "片段字段版本错误")
        require(chunk["classification"] == record["proposed_classification"], "分类来源错位")
        require(chunk["annotation_source_refs"] == record["source_refs"], "标注来源错位")
        require(chunk["source_refs"] == [{k: e[k] for k in
                ["source_id", "line_start", "line_end", "char_start", "char_end"] if k in e}
                for e in chunk["source_evidence"]], "证据范围不一致")
        require(record["proposed_classification"] != "quarantine", "隔离记录进入分块")
        require(not record.get("retrieval_excluded"), "用户排除的记录进入分块")
        require(record["source_refs"][0]["source_id"] != "sg_persona_en", "人格配置误入向量集合")
        require("memory_clarity" not in chunk and "status" not in chunk["scope"], "已移除的评估字段重新出现")
        require(chunk["scope"] == {k: v for k, v in record["scope"].items() if k != "status"}, "范围内容被改写")
        for key in ["known_via", "allowed_uses", "evidence_quality",
                    "epistemic_subject_id", "experience_subject_id", "source_speaker_ids"]:
            require(chunk[key] == record[key], f"{chunk['id']}: {key}被改写")
        require(chunk["response_rule_ids"] == record.get("response_rule_ids", []), "回答规则丢失")
        require(chunk["review_status"] == "pending" and chunk["runtime_eligible"] is False, "片段误启用")
        require(chunk["embedding_input"] == render_passage(chunk["text"]), "前缀不一致")
        require(chunk["token_count"] == count_tokens(chunk["embedding_input"], tokenizer) <= BUDGET, "长度错误")
        require(chunk["turn_ids"] == [e["turn_id"] for e in chunk["source_evidence"] if "turn_id" in e],
                "发言映射不一致")
        for evidence in chunk["source_evidence"]:
            if "turn_id" in evidence:
                turn = turn_map[evidence["turn_id"]]
                require(evidence == dialogue_evidence([turn])[0], "对白被改写或截断")
                require(turn["disposition"] == "parsed" and not turn["parse_flags"], "存疑发言进入分块")
                require(any(overlaps(turn, r) for r in record["source_refs"]), "对白越过标注引用")
            else:
                require(evidence == raw_evidence([evidence], source_lines)[0], "英文梗概被改写或截断")
        if chunk["evidence_in_embedding_input"] == "full":
            require(chunk["text"].endswith(evidence_text(chunk["source_evidence"])), "编码文本丢失证据")
        if chunk["collection"] == "dialogue_examples":
            require("style_reference" in record["allowed_uses"], "未允许的风格用途")
            require(chunk["source_evidence"][-1]["speaker_id"] == "kurisu", "对白没有红莉栖回应")
            for a, b in zip(chunk["turn_ids"], chunk["turn_ids"][1:]):
                require(int(b.rsplit("-", 1)[1]) == int(a.rsplit("-", 1)[1]) + 1, "跨缺失发言合并")
    return {"status": "passed", "chunk_count": len(chunks), "all_runtime_eligible_false": True,
            "exact_source_evidence": True, "all_within_480_tokens": True,
            "scope_and_rules_preserved": True, "embedding_executed": False}


def render_refs(refs, sources):
    result = []
    for ref in refs:
        source = sources[ref["source_id"]]
        lower, upper = ref["line_start"], ref["line_end"]
        result.append(f"[本地 {source['path']} L{lower}–{upper}](../{source['local_path']}#L{lower})")
    return " · ".join(result)


def numbered_excerpt(refs, source_lines):
    lines = ["~~~text"]
    seen = set()
    for ref in refs:
        lines.append(f"[{ref['source_id']} L{ref['line_start']}–{ref['line_end']}]")
        if "char_start" in ref:
            lines.append(f"{ref['line_start']:>4} [字符{ref['char_start'] + 1}–{ref['char_end']}] | " + extract_ref(ref, source_lines))
            continue
        for number in range(ref["line_start"], ref["line_end"] + 1):
            key = (ref["source_id"], number)
            if key not in seen:
                text = source_lines[ref["source_id"]][number - 1]
                if text.strip():
                    lines.append(f"{number:>4} | {text}")
                seen.add(key)
    return lines + ["~~~", ""]


def render_reports(chunks, issues, decisions, records, source_lines, sources, report):
    source_map = {s["id"]: s for s in sources}
    record_map = {r["id"]: r for r in records}
    review_locations = {}
    for collection, filename in [("facts", "REVIEW-facts.md"), ("dialogue_examples", "REVIEW-dialogue.md")]:
        lines = [f"# 分块审查：{collection}", "", "全部为开发候选，pending／runtime_eligible=false。",
                 "编码文本是未来送给embedding的完整输入，已含passage前缀；下方英文原文是人工审查证据。", ""]
        for chunk in [c for c in chunks if c["collection"] == collection]:
            review_locations[chunk["id"]] = (filename, sum(line.count("\n") + 1 for line in lines) + 1)
            lines.extend([f"## {chunk['id']} · {chunk['source_record_id']}", "",
                          f"{chunk['token_count']} tokens（含特殊token）；分类：{CATEGORY_ZH[chunk['classification']]}。", "",
                          "中文标注：" + chunk["claim_zh"], "",
                          f"知情方式：{chunk['known_via']}；证据：{chunk['evidence_quality']}。", "",
                          "范围依据：" + chunk["scope"]["basis_zh"], "",
                          "用途：" + ", ".join(chunk["allowed_uses"]), "",
                          "回答规则：" + (", ".join(chunk["response_rule_ids"]) or "无额外条目规则"), "",
                          render_refs(chunk["source_refs"], source_map), ""])
            if chunk["uncertainties_zh"]:
                lines.extend(["原标注待核：" + "；".join(chunk["uncertainties_zh"]), ""])
            if chunk.get("context_status") == "starts_with_kurisu_requires_context_review":
                lines.extend(["审查提示：本片段以红莉栖发言开始，请检查回应的触发语是否足够明确。", ""])
            if chunk["evidence_in_embedding_input"] == "metadata_only":
                lines.extend(["长度处理：英文证据整体放不下，因此只编码中文原子标注。完整英文保存在metadata并展示于下方，没有截断或抽取任意一句。", ""])
            lines.extend(["完整编码文本：", "", "~~~text", chunk["embedding_input"], "~~~", "",
                          "对应英文原文（非翻译；保留物理行号）：", ""])
            lines.extend(numbered_excerpt(chunk["source_refs"], source_lines))
        (OUTPUT / filename).write_text("\n".join(lines), encoding="utf-8")

    lines = ["# 分块待处理项", "", "每项直接展示原文，不需要到GitHub查行数。此清单可能一条标注对应多项问题；不等于源数据隔离记录数量。", ""]
    for item in issues:
        record = record_map[item["source_record_id"]]
        lines.extend([f"## {record['id']} · {item['code']}", "", record["claim_zh"], "",
                      item["explanation_zh"], "", render_refs(item["source_refs"], source_map), ""])
        lines.extend(numbered_excerpt(item["source_refs"], source_lines))
    (OUTPUT / "PENDING.md").write_text("\n".join(lines), encoding="utf-8")

    priority = ["# 优先抽查入口", "", "这里只把容易影响分块质量的候选集中列出，不改变审核状态。", "",
                "## 以红莉栖发言开头的对白", "",
                "请检查现有文字是否足够独立理解。构建器没有越过事实引用范围去补找触发语。", "",
                "| 片段／父标注 | tokens | 内容 |", "| --- | ---: | --- |"]
    for c in chunks:
        if c.get("context_status") == "starts_with_kurisu_requires_context_review":
            name, number = review_locations[c["id"]]
            priority.append(f"| [{c['id']}]({OUTPUT / name}:{number}) / {c['source_record_id']} | {c['token_count']} | {c['claim_zh']} |")
    priority.extend(["", "## 英文证据仅留在元数据的事实", "",
                     "这类片段完整编码中文原子标注，完整英文在审查页下方。请检查中文标注是否足以表达所需检索概念。", "",
                     "| 片段／父标注 | tokens | 内容 |", "| --- | ---: | --- |"])
    for c in chunks:
        if c["evidence_in_embedding_input"] == "metadata_only":
            name, number = review_locations[c["id"]]
            priority.append(f"| [{c['id']}]({OUTPUT / name}:{number}) / {c['source_record_id']} | {c['token_count']} | {c['claim_zh']} |")
    priority.extend(["", "## 未分块／部分未采用的证据", "",
                     "[PENDING.md](PENDING.md)直接展示全部待处理原文，包括归属有疑点的标注、缺少红莉栖回应的尾段、梗概风格判断，以及SG重逢的受限保留说明。", ""])
    (OUTPUT / "PRIORITY-REVIEW.md").write_text("\n".join(priority), encoding="utf-8")

    rescue = [r for r in records if any(
        ref["source_id"] == "sg_dialogue_en" and ref["line_start"] >= 5393
        or ref["source_id"] == "sg_story_en" and ref["line_start"] >= 169
        for ref in r["source_refs"])]
    lines = ["# 营救章节：按红莉栖主体视角复核", "",
             "亲历只表示她自己感知、说出、遭遇的事，不意味着她知道营救计划。她昏迷后的布置、冈部和铃羽的私下交流及未来视频仍是外部资料。", "",
             "亲历不携带vn_branch_disclosure，而携带rescue_perspective_boundary；SG熟悉反应继续携带模糊记忆规则。社区梗概证据等级不升级。", ""]
    for r in rescue:
        lines.extend([f"## {r['id']} · {CATEGORY_ZH[r['proposed_classification']]}", "", r["claim_zh"], "",
                      "知情主体：" + (r["epistemic_subject_id"] or "未指定／外部叙事"), "",
                      "回答规则：" + (", ".join(r.get("response_rule_ids", [])) or "无额外条目规则"), ""])
        related = [c for c in chunks if c["source_record_id"] == r["id"]]
        for c in related:
            filename, number = review_locations[c["id"]]
            lines.extend([f"[完整分块 {c['id']}]({OUTPUT / filename}:{number})", ""])
        if not related:
            lines.extend(["此标注尚未出块，原因见待处理页或原隔离清单。", ""])
        lines.extend(numbered_excerpt(r["source_refs"], source_lines))
    (OUTPUT / "RESCUE-PERSPECTIVE.md").write_text("\n".join(lines), encoding="utf-8")

    rows = ["# Amadeus RAG 分块审查 v1", "",
            "本批只完成虚拟环境、依赖安装、固定版本分词器与开发分块。没有生成embedding、向量库或接入App。", "",
            "## 从这里开始", "",
            "本轮修订：[营救章节视角复核](RESCUE-PERSPECTIVE.md)，附拆分后的分类、规则与逐字证据。", "",
            "1. [优先抽查](PRIORITY-REVIEW.md)：缺少前置触发语、英文仅留元数据的片段集中入口。",
            "2. [事实分块](REVIEW-facts.md)：中文原子标注、实际编码文本、完整英文证据。",
            "3. [对白分块](REVIEW-dialogue.md)：触发语与红莉栖回应，按完整发言组合。",
            "4. [待处理项](PENDING.md)：说话人疑点、超长交流、只有其他人台词等，均附原文。",
            "5. [原人格补充](../review-v1/PERSONA-SUPPLEMENT.md)：外号、网络用语、核心性格仍走配置候选，不做向量片段。", "",
            "## 数量与长度", "", "| 项目 | 数量 |", "| --- | ---: |"]
    summary_labels = {
        "source_fact_count": "原候选标注", "chunk_count": "检索片段合计", "facts": "事实片段",
        "dialogue_examples": "对白示例", "min_tokens": "最短长度（tokens）",
        "median_tokens": "长度中位数（tokens）", "p95_tokens": "95%片段不超过（tokens）",
        "max_tokens": "最长长度（tokens）", "facts_english_metadata_only": "仅编码中文、英文完整留在元数据的事实",
        "dialogue_starts_with_kurisu": "以红莉栖起句、需检查触发语的对白",
        "issue_count": "待处理条目", "turns_referenced_in_metadata": "被片段证据引用的原始发言",
    }
    rows.extend(f"| {summary_labels[key]} | {value} |" for key, value in report["summary"].items())
    rows.extend(["", "处理去向：", "", "| 去向 | 记录数 |", "| --- | ---: |"])
    disposition_labels = {"chunked": "已生成片段", "excluded_quarantine": "原隔离标注，排除",
                          "excluded_by_user_review": "用户审查后排除检索，保留原始来源与审核记录",
                          "pending_source_review": "证据待核，暂不出块", "chunked_with_pending_parts": "已出块，另有待核部分／提示",
                          "persona_config_candidate": "人格配置候选，不向量化"}
    rows.extend(f"| {disposition_labels[key]} | {value} |" for key, value in Counter(d["disposition"] for d in decisions).items())
    rows.extend(["", "## 本轮切分规则", "",
                 "每项事实保持一个中文原子标注，不为凑长度拼接其他事实。英文支持段整体在480 tokens内时一起编码；否则完整英文留在metadata与审查页，编码中文标注。这不是英文原文的改写或截断。", "",
                 "对白仅从允许style_reference的原文标注产生。以红莉栖回应结束的一组触发语与回应不可拆分；同一标注、同一连续引用内可合并相邻交流，目标350 tokens、上限480。没有固定百分比重叠；不跨场景、来源标注、引用缺口或空发言拼接。", "",
                 "证据中有跨空行续写／未知归属，或与实质隔离内容重叠的标注留待核查。未知世界线和路线保持未知，不能据此当作全时期通用知识。梗概仍是梗概，不生成逐字语气示例。", "",
                 "所有片段保留原标注的场景范围、主体、知情方式、用途、证据等级与回答规则。分块不导出记忆清晰度与范围状态字段；SG模糊反应由文字和回答规则表达，不作数值评估，也不要求精确世界线变动率。规则随片段保存，但回答流程尚未实现。", "",
                 "分块范围是候选事实和有明确风格用途的原文证据，不把全部2,002条发言强行均匀切入向量集合。[coverage.json](coverage.json)逐项列出全部候选标注及每条原始发言的去向；未选中的原文保留在review-v1，不代表删除。", "",
                 "## 文件与复现", "",
                 "chunks.jsonl 是机器片段；build-manifest.json记录输入与文件哈希；coverage.json记录去向；issues.jsonl记录待处理；persona-config.candidates.json保留人格配置候选；response_rules.json保留回答边界。无正式允许集。", "",
                 "在项目根目录运行（重建会覆盖本目录生成的审查页，请把反馈按编号提出）：", "", "```sh",
                 "Amadeus_RAG/.venv/bin/python -B Amadeus_RAG/scripts/build_chunks.py",
                 "Amadeus_RAG/.venv/bin/python -B Amadeus_RAG/scripts/validate_chunks.py", "```", "",
                 "[字段和依赖说明](../CHUNKING.md)。可以用父事实编号或chunk编号反馈，例如保留／拆开／缺少触发语／适用阶段错误。审核完成后再开始embedding。", ""])
    (OUTPUT / "README.md").write_text("\n".join(rows), encoding="utf-8")


def build():
    validate()
    records, turns, parents, source_lines, sources = load_inputs()
    tokenizer = load_tokenizer()
    chunks, issues, decisions = build_chunks(records, turns, tokenizer, source_lines)
    checks = validate_chunks(chunks, records, turns, tokenizer, source_lines)
    OUTPUT.mkdir(exist_ok=True)
    dump_jsonl(OUTPUT / "chunks.jsonl", chunks)
    dump_jsonl(OUTPUT / "issues.jsonl", issues)
    supplement = json.loads((REVIEW / "persona-supplement.json").read_text())
    dump_json(OUTPUT / "persona-config.candidates.json", {
        "review_status": "pending", "runtime_eligible": False,
        "facts": [r for r in records if r["source_refs"][0]["source_id"] == "sg_persona_en"],
        "supplement": supplement,
        "knowledge_terms": json.loads((REVIEW / "knowledge-terms.json").read_text())["terms"]})
    (OUTPUT / "response_rules.json").write_bytes((REVIEW / "response_rules.json").read_bytes())
    used_turns = {tid for c in chunks for tid in c["turn_ids"]}
    coverage = {"records": decisions,
                "turns": [{"turn_id": t["id"], "disposition": t["disposition"],
                           "referenced_by_chunk_metadata": t["id"] in used_turns,
                           "retained_in": "review-v1/dialogue_turns.jsonl"} for t in turns]}
    dump_json(OUTPUT / "coverage.json", coverage)
    lengths = sorted(c["token_count"] for c in chunks)
    summary = {"source_fact_count": len(records), "chunk_count": len(chunks),
               **dict(Counter(c["collection"] for c in chunks)),
               "min_tokens": lengths[0], "median_tokens": lengths[len(lengths)//2],
               "p95_tokens": lengths[min(len(lengths)-1, int(len(lengths)*.95))], "max_tokens": lengths[-1],
               "facts_english_metadata_only": sum(c["evidence_in_embedding_input"] == "metadata_only" for c in chunks),
               "dialogue_starts_with_kurisu": sum(c.get("context_status") == "starts_with_kurisu_requires_context_review" for c in chunks),
               "issue_count": len(issues), "turns_referenced_in_metadata": len(used_turns)}
    report = {"schema_version": "1.1-chunk-review", "summary": summary,
              "issues_by_code": dict(Counter(i["code"] for i in issues)), "checks": checks}
    dump_json(OUTPUT / "validation.json", report)
    render_reports(chunks, issues, decisions, records, source_lines, sources, report)
    input_paths = [ROOT / "sources.json", ROOT / "environment.json", ROOT / "requirements.lock.txt",
                   ROOT / "scripts" / "build_chunks.py", ROOT / "scripts" / "validate_chunks.py",
                   ROOT / "scripts" / "prepare_environment.py", ROOT / "scripts" / "validate_review.py",
                   ROOT / "scripts" / "source_text.py",
                   *sorted(REVIEW.glob("*.jsonl")), REVIEW / "persona-supplement.json", REVIEW / "knowledge-terms.json",
                   REVIEW / "response_rules.json"]
    dump_json(OUTPUT / "build-manifest.json", {
        "schema_version": "1.1-chunk-review", "build_kind": "development_review_only",
        "render_version": RENDER_VERSION, "tokenizer": {"model_id": MODEL_ID, "revision": REVISION,
            "files": json.loads((ROOT / "environment.json").read_text())["tokenizer"]["files"]},
        "parameters": {"token_budget": BUDGET, "model_hard_limit": HARD_LIMIT,
                       "dialogue_target": DIALOGUE_TARGET, "truncation": False,
                       "add_special_tokens": True, "prefix": "passage: ", "overlap": "none"},
        "production_allowed_record_ids": [], "summary": summary,
        "input_sha256": {str(p.relative_to(ROOT)): sha256(p) for p in input_paths},
        "output_sha256": {p.name: sha256(p) for p in sorted(OUTPUT.iterdir())
                          if p.is_file() and p.name != "build-manifest.json"},
        "embedding_executed": False, "vector_index_created": False})
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    build()
