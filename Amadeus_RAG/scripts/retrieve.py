#!/usr/bin/env python3
"""本地E5命令行召回：先过滤、再精确排名；支持单次与交互模式。"""

import argparse
import hashlib
import json
import re
import time
import unicodedata
from pathlib import Path

import numpy as np

from embedding_model import DIMENSION, MODEL_MANIFEST, encode, load_model
from prepare_environment import ROOT, sha256
from lexical_index import LexicalIndex

OUTPUT = ROOT / "embedding-v1"


def read_jsonl(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def load_bundle():
    pointer = json.loads((OUTPUT / "current.json").read_text())
    folder = (OUTPUT / pointer["path"]).resolve()
    if not folder.is_relative_to((OUTPUT / "bundles").resolve()):
        raise ValueError("资源路径越界")
    if sha256(folder / "manifest.json") != pointer["manifest_sha256"]:
        raise ValueError("资源清单校验失败")
    manifest = json.loads((folder / "manifest.json").read_text())
    if manifest["purpose"] not in ("local_retrieval_evaluation", "sanitized_mobile_pack", "custom_mobile_pack"):
        raise ValueError("此命令只加载已授权的本地评测或移动包资源")
    for name, digest in manifest["files"].items():
        if sha256(folder / name) != digest:
            raise ValueError(f"资源文件校验失败: {name}")
    if manifest["model"] != json.loads(MODEL_MANIFEST.read_text()):
        raise ValueError("查询模型与文档模型契约不一致，请重新构建")
    if manifest["encoding_script_sha256"] != sha256(ROOT / "scripts/embedding_model.py"):
        raise ValueError("编码流程已变化，请重新构建")
    chunks = read_jsonl(folder / "chunks.jsonl")
    count = manifest["count"]
    if len(chunks) != count or [c["vector_row"] for c in chunks] != list(range(count)):
        raise ValueError("向量行与片段映射不一致")
    ids_digest = hashlib.sha256("\n".join(c["id"] for c in chunks).encode()).hexdigest()
    if ids_digest != manifest["ordered_chunk_ids_sha256"]:
        raise ValueError("片段顺序变化")
    if manifest["dimension"] != DIMENSION or (folder / "vectors.f32").stat().st_size != count * DIMENSION * 4:
        raise ValueError("向量文件大小或维度错误")
    authorization = json.loads((folder / "authorization.json").read_text())
    if authorization["chunk_ids"] != [c["id"] for c in chunks]:
        raise ValueError("资源范围与用户评测授权不一致")
    vectors = np.memmap(folder / "vectors.f32", mode="r", dtype="<f4", shape=(count, DIMENSION))
    if not np.isfinite(vectors).all() or not np.allclose(np.linalg.norm(vectors, axis=1), 1, atol=2e-5):
        raise ValueError("向量数值或归一化错误")
    return folder, manifest, chunks, vectors


def eligible(chunk, view="all", classification=None, route=None, stage=None):
    if not chunk.get("retrieval_eligible") or chunk["classification"] == "quarantine":
        return False
    if view == "kurisu" and (chunk["classification"] == "external_lore" or
            "kurisu_human" not in (chunk["experience_subject_id"], chunk["epistemic_subject_id"])):
        return False
    if view == "external" and chunk["classification"] != "external_lore":
        return False
    if classification and chunk["classification"] != classification:
        return False
    if route and route not in chunk["scope"]["route_ids"]:
        return False
    if stage and stage.casefold() not in (chunk["scope"]["stage_zh"] or "").casefold():
        return False
    return True


def rank(chunks, vectors, query_vector, *, collection, top_k, view="all", classification=None,
         route=None, stage=None, min_score=None, lexical_scores=None, mode="dense"):
    rows = [i for i, c in enumerate(chunks) if c["collection"] == collection
            and eligible(c, view, classification, route, stage)]
    if not rows or top_k <= 0:
        return []
    scores = vectors[rows] @ query_vector
    ordering = np.argsort(-scores, kind="stable")
    rank_scores = scores.copy()
    if mode == "hybrid" and lexical_scores is not None:
        dense_ranks = np.empty(len(rows), dtype=int)
        dense_ranks[ordering] = np.arange(1, len(rows)+1)
        rank_scores = .3 / (20 + dense_ranks)
        sparse = lexical_scores[rows]
        positive = [i for i in np.argsort(-sparse, kind="stable") if sparse[i] > 0]
        for position, offset in enumerate(positive, 1):
            rank_scores[offset] += .7 / (20 + position)
        ordering = np.argsort(-rank_scores, kind="stable")
    result, seen = [], set()
    for offset in ordering:
        chunk = chunks[rows[int(offset)]]
        # 一个事实的多段对白不占满全部结果位置。
        if chunk["source_record_id"] in seen:
            continue
        score = float(scores[offset])
        if min_score is not None and score < min_score:
            continue
        result.append({"score": score, "rank_score": float(rank_scores[offset]), **chunk})
        seen.add(chunk["source_record_id"])
        if len(result) >= top_k:
            break
    return result


def term_matches(question, term):
    if not term:
        return False
    question, term = (unicodedata.normalize("NFKC", t) for t in (question, term))
    if re.search(r"[\u3040-\u30ff\u3400-\u9fff]", term):
        return term.casefold() in question.casefold()
    return re.search(r"(?<![a-z0-9])" + re.escape(term.casefold()) + r"(?![a-z0-9])",
                     question.casefold()) is not None


class Retriever:
    def __init__(self):
        self.folder, self.manifest, self.chunks, self.vectors = load_bundle()
        self.model = load_model()
        self.lexical = LexicalIndex(self.chunks)
        self.persona = json.loads((self.folder / "persona.json").read_text())
        self.rules = {r["id"]: r for r in json.loads((self.folder / "response_rules.json").read_text())["rules"]}

    def lookup(self, question, *, view="all", classification=None, route=None, stage=None):
        supplement = self.persona["supplement"]
        matches = []
        groups = [(kind, supplement.get(kind, [])) for kind in ["nicknames", "handles", "expressions", "core_traits"]]
        groups.append(("knowledge_term", self.persona.get("knowledge_terms", [])))
        for kind, items in groups:
            for item in items:
                category = item.get("classification", "style_reference")
                if kind != "knowledge_term":
                    if view == "external" and category != "external_lore" or view == "kurisu" and category == "external_lore":
                        continue
                    if classification and category != classification:
                        continue
                scope = item.get("scope", {})
                if route and route not in scope.get("route_ids", []):
                    continue
                if stage and stage.casefold() not in (scope.get("stage_zh") or "").casefold():
                    continue
                terms = [item.get("name_en", ""), *item.get("variants_en", []), *item.get("aliases_zh", []),
                         *item.get("query_aliases", [])]
                if item["id"] == "persona-supplement-nickname-celeb-seventeen":
                    terms.append("Celeb17")  # 用户给出的查询写法；不声称英文原文这样拼写。
                if kind == "core_traits":
                    terms += [item.get("trait_zh", "").split("（", 1)[0], item.get("name_zh", "")]
                alias_match = any(term_matches(question, t) for t in terms)
                cue_groups = item.get("query_cue_groups", [])
                # 未知答案的问法由多个线索共同触发，不能只凭“@ch”就认定在问她的网名。
                cue_match = bool(cue_groups) and all(any(term_matches(question, cue) for cue in group)
                                                    for group in cue_groups)
                if alias_match or cue_match:
                    entry = {"kind": kind, **item,
                             "match_method": "literal_alias" if alias_match else "query_cues"}
                    if kind == "knowledge_term":
                        facets = [f for f in item["facets"] if
                                  (view != "kurisu" or f["classification_hint"] != "external_lore") and
                                  (view != "external" or f["classification_hint"] == "external_lore") and
                                  (not classification or f["classification_hint"] == classification)]
                        if not facets:
                            continue
                        entry["facets"] = facets
                        entry["definition_zh"] = "".join(f["claim_zh"] for f in facets)
                        refs = [r for f in facets for r in (f.get("source_refs") or [])]
                        raw_evidence = item.get("evidence") or []
                        entry["evidence"] = [e for e in raw_evidence if any(
                            all(e[k] == r[k] for k in ("source_id", "line_start", "line_end")) for r in refs)] if refs else raw_evidence
                        entry["linked_fact_ids"] = list(dict.fromkeys(fid for f in facets for fid in f["linked_fact_ids"]))
                    matches.append(entry)
        return matches

    def linked_dialogue(self, matches, vector, ordinary, *, top_k, **filters):
        ids = [fid for item in matches for fid in item.get("linked_fact_ids", [])]
        if not ids or top_k <= 0:
            return ordinary
        # 关联只选择已有、通过当前过滤及阈值的完整对白，不拼造示例或绕过主体边界。
        candidates = rank(self.chunks, self.vectors, vector, collection="dialogue_examples",
                          top_k=len(self.chunks), **filters)
        linked = [dict(hit, retrieval_method="term_link") for fid in dict.fromkeys(ids)
                  for hit in candidates if hit["source_record_id"] == fid]
        selected, seen = [], set()
        for hit in linked + ordinary:
            if hit["source_record_id"] not in seen:
                selected.append(hit)
                seen.add(hit["source_record_id"])
        return selected[:top_k]

    def search(self, question, *, facts_k=4, dialogue_k=2, view="all", classification=None,
               route=None, stage=None, min_score=None, query_vector=None, mode="hybrid"):
        if not question.strip():
            raise ValueError("问题不能为空")
        started = time.perf_counter()
        vector = encode(self.model, ["query: " + question])[0] if query_vector is None else query_vector
        encoded = time.perf_counter()
        lexical_scores = self.lexical.scores(question) if mode == "hybrid" else None
        common = dict(view=view, classification=classification, route=route, stage=stage, min_score=min_score)
        ranking = dict(lexical_scores=lexical_scores, mode=mode)
        facts = rank(self.chunks, self.vectors, vector, collection="facts", top_k=facts_k, **common, **ranking)
        dialogue = rank(self.chunks, self.vectors, vector, collection="dialogue_examples", top_k=dialogue_k, **common, **ranking)
        matches = self.lookup(question, view=view, classification=classification, route=route, stage=stage)
        if mode == "hybrid":
            dialogue = self.linked_dialogue(matches, vector, dialogue, top_k=dialogue_k, **common)
        ranked = time.perf_counter()
        rule_ids = sorted({rid for c in facts + dialogue for rid in c["response_rule_ids"]})
        return {"question": question, "mode": mode, "filters": common, "facts": facts, "dialogue_examples": dialogue,
                "exact_lookup": matches, "response_rules": [self.rules[rid] for rid in rule_ids],
                "always_on_rules": [self.rules[rid] for rid in ["late_dmail_informed_by_okabe", "relationship_identity"] if rid in self.rules],
                "timing_ms": {"query_encode": (encoded-started)*1000, "vector_scan": (ranked-encoded)*1000},
                "diagnostic_only": min_score is None,
                "note_zh": "未设置相关性阈值，top-k只是排名，不能等同于问题已有答案。" if min_score is None else
                           "阈值仅用于当前开发语料，须结合证据和角色边界审查。"}


def display(result, show_evidence=False):
    print(f"\n问题：{result['question']}")
    print(f"模式：{result['mode']}；过滤：{result['filters']}；编码 {result['timing_ms']['query_encode']:.1f} ms；检索 {result['timing_ms']['vector_scan']:.2f} ms")
    if result["exact_lookup"]:
        print("\n精确词条／设定释义：")
        for item in result["exact_lookup"]:
            print("  " + item.get("name_en", item.get("trait_zh", item["id"])))
            print("  " + item.get("definition_zh", item.get("meaning_zh", item.get("summary_zh", item.get("description_zh", "")))))
            if item.get("reaction_zh"):
                print("  她的反应：" + item["reaction_zh"])
            if item.get("performance_policy_zh"):
                print("  用户指定表现：" + item["performance_policy_zh"])
            if item.get("limits_zh"):
                print("  边界：" + item["limits_zh"])
            if item.get("uncertainties_zh"):
                print("  待核：" + "；".join(item["uncertainties_zh"]))
            # 称呼查询默认就显示原文反应；科学释义的完整证据可用开关展开。
            evidence = item.get("evidence", [])
            visible = evidence if show_evidence else evidence[:2] if item.get("reaction_zh") else []
            for e in visible:
                print(f"  {e['source_id']} L{e['line_start']}–{e['line_end']}: " + e["excerpt_en"])
            if not visible and evidence:
                print("  来源：" + "; ".join(f"{e['source_id']} L{e['line_start']}–{e['line_end']}" for e in evidence))
    for name in ["facts", "dialogue_examples"]:
        print(f"\n{name}：")
        if not result[name]:
            print("  无结果")
        for i, hit in enumerate(result[name], 1):
            score = (f"词条关联 / 向量相似度 {hit['score']:.4f}" if hit.get("retrieval_method") == "term_link" else
                     f"融合排名分 {hit['rank_score']:.5f} / 向量相似度 {hit['score']:.4f}"
                     if result["mode"] == "hybrid" else f"向量相似度 {hit['score']:.4f}")
            print(f"  {i}. {score} [{hit['source_record_id']}] {hit['classification']}")
            print("     " + hit["claim_zh"])
            print("     来源：" + "; ".join(f"{r['source_id']} L{r['line_start']}–{r['line_end']}" for r in hit["source_refs"]))
            if show_evidence:
                for e in hit["source_evidence"]:
                    print("     " + (e.get("speaker_label", "") + ": " if "speaker_label" in e else "") + e["text_en"])
    for rule in result["response_rules"]:
        print("回答边界：" + rule.get("required_statement_zh", rule.get("description_zh", rule["id"])))
    print(result["note_zh"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("question", nargs="?")
    parser.add_argument("--view", choices=["all", "kurisu", "external"], default="all")
    parser.add_argument("--mode", choices=["dense", "hybrid"], default="hybrid")
    parser.add_argument("--facts-k", type=int, default=4)
    parser.add_argument("--dialogue-k", type=int, default=2)
    parser.add_argument("--classification")
    parser.add_argument("--route")
    parser.add_argument("--stage")
    parser.add_argument("--min-score", type=float, help="按E5向量相似度过滤，非融合排名分；默认不设阈值")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--show-evidence", action="store_true")
    args = parser.parse_args()
    retriever = Retriever()
    def run(question):
        result = retriever.search(question, view=args.view, facts_k=args.facts_k, dialogue_k=args.dialogue_k,
                                  classification=args.classification, route=args.route, stage=args.stage,
                                  min_score=args.min_score, mode=args.mode)
        print(json.dumps(result, ensure_ascii=False, indent=2)) if args.json else display(result, args.show_evidence)
    if args.question:
        run(args.question)
    else:
        print("E5已加载。输入问题；/quit退出。默认展示证据排名，不生成角色回答。")
        while True:
            try:
                question = input("\n问题> ").strip()
                if question in ("/quit", "/exit"):
                    break
                if question:
                    try:
                        run(question)
                    except ValueError as error:
                        print(f"无法检索：{error}")
            except (EOFError, KeyboardInterrupt):
                print()
                break


if __name__ == "__main__":
    main()
