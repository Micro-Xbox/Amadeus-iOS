"""验证过滤先于排名、稀疏补召回、来源映射和无截断限制。"""

import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import numpy as np

from build_chunks import load_tokenizer
from embedding_model import encode
from lexical_index import LexicalIndex, terms
from retrieve import rank, Retriever, load_bundle, term_matches
from prepare_environment import ROOT, sha256


def chunk(id, classification="personal_experience", subject="kurisu_human", claim="红莉栖见父亲"):
    return {"id": id, "source_record_id": id, "collection": "facts", "retrieval_eligible": True,
            "classification": classification, "epistemic_subject_id": subject, "experience_subject_id": subject,
            "scope": {"route_ids": [], "stage_zh": None}, "claim_zh": claim,
            "source_evidence": [{"text_en": "Kurisu asks about her father."}]}


class RetrievalTests(unittest.TestCase):
    def test_scope_is_filtered_before_ranking(self):
        chunks = [chunk("secret", "external_lore", "okabe_human"), chunk("own")]
        vectors = np.array([[1., 0.], [.7, .3]])
        hits = rank(chunks, vectors, np.array([1., 0.]), collection="facts", top_k=1, view="kurisu")
        self.assertEqual([h["id"] for h in hits], ["own"])

    def test_unknown_route_does_not_match_every_route(self):
        hits = rank([chunk("own")], np.ones((1, 2)), np.ones(2), collection="facts", top_k=4,
                    route="sg.true_ending")
        self.assertEqual(hits, [])

    def test_hybrid_can_recover_a_specific_place(self):
        chunks = [chunk("other", claim="红莉栖在会场遇见冈部"),
                  chunk("aomori", claim="冈部答应陪红莉栖去青森见父亲")]
        lexical = LexicalIndex(chunks).scores("青森见父亲")
        dense = np.array([[1., 0.], [.3, .7]])
        hits = rank(chunks, dense, np.array([1., 0.]), collection="facts", top_k=1,
                    mode="hybrid", lexical_scores=lexical)
        self.assertEqual(hits[0]["id"], "aomori")
        self.assertIn("organization", terms("the Organization"))
        self.assertIn("母亲", terms("妈妈送我去国外"))
        self.assertIn("没见", terms("没有见过爸爸"))
        self.assertIn("@ch", terms("＠ｃｈ网名"))

    def test_too_long_query_is_rejected_before_model_encode(self):
        with self.assertRaisesRegex(ValueError, "拒绝静默截断"):
            encode(SimpleNamespace(tokenizer=load_tokenizer()), ["query: " + "记忆 " * 1000])

    def test_lookup_keeps_expression_separate_from_nickname(self):
        retriever = Retriever.__new__(Retriever)
        retriever.persona = {"supplement": json.loads((ROOT / "review-v1/persona-supplement.json").read_text())}
        matches = retriever.lookup("傲娇乙是称呼吗？Celeb17和助手呢？")
        by_id = {r["id"]: r for r in matches}
        self.assertEqual(by_id["persona-supplement-label-tsundere"]["kind"], "dialogue_expression")
        self.assertIn("persona-supplement-nickname-celeb-seventeen", by_id)
        self.assertIn("persona-supplement-nickname-assistant", by_id)

    def test_handle_alias_and_user_policy_keep_their_sources(self):
        retriever = Retriever.__new__(Retriever)
        retriever.persona = {"supplement": json.loads((ROOT / "review-v1/persona-supplement.json").read_text())}
        for query in ["栗悟饭とカメハメ波", "栗悟饭与龟波气功", "KuriGohan and Kamehameha"]:
            item = next(r for r in retriever.lookup(query) if r["id"] == "persona-handle-kurigohan")
            self.assertEqual(item["kind"], "handle")
            self.assertIn("用户指定", item["performance_policy_zh"])
            self.assertTrue(item["evidence"])
        self.assertTrue(term_matches("Ｄ－Ｍａｉｌ是什么？", "D-Mail"))
        self.assertFalse(term_matches("assistantship", "assistant"))

    def test_handle_can_be_asked_without_knowing_its_name(self):
        retriever = Retriever.__new__(Retriever)
        retriever.persona = {"supplement": json.loads((ROOT / "review-v1/persona-supplement.json").read_text())}
        for question in ["你的@ch网名是什么", "红莉栖在@channel上用什么用户名？",
                         "你在＠ｃｈ用什么名字？", "What is your @channel username?"]:
            item = next(r for r in retriever.lookup(question) if r["id"] == "persona-handle-kurigohan")
            self.assertEqual(item["match_method"], "query_cues")
        for question in ["你上@ch吗？", "你的真名是什么？", "铃羽的@ch网名是什么？"]:
            self.assertFalse(any(r["id"] == "persona-handle-kurigohan" for r in retriever.lookup(question)))

    def test_nullpo_keeps_user_recollection_separate_from_vn_evidence(self):
        retriever = Retriever.__new__(Retriever)
        retriever.persona = {"supplement": json.loads((ROOT / "review-v1/persona-supplement.json").read_text())}
        for question in ["NULLPO", "ぬるぽ", "ガッ！", "ｶﾞｯ"]:
            item = next(r for r in retriever.lookup(question) if r["id"] == "persona-expression-nullpo-gakk")
            self.assertEqual(item["kind"], "dialogue_expression")
            self.assertEqual(item["meaning_basis"], "user_instruction_2026-10-25")
            self.assertEqual(item["evidence_status"], "not_found")
            self.assertEqual(item["evidence"], [])
            self.assertEqual(item["linked_fact_ids"], ["sg-fact-b-0014"])
        self.assertFalse(any(r["id"] == "persona-expression-nullpo-gakk"
                             for r in retriever.lookup("NullPointerException 是什么错误？")))

    def test_definition_does_not_leak_external_facets_into_kurisu_view(self):
        retriever = Retriever.__new__(Retriever)
        retriever.persona = {"supplement": {}, "knowledge_terms": json.loads((ROOT / "review-v1/knowledge-terms.json").read_text())["terms"]}
        item = retriever.lookup("divergence meter", view="kurisu")[0]
        self.assertTrue(all(f["classification_hint"] != "external_lore" for f in item["facets"]))
        self.assertNotIn("社区梗概补充", item["definition_zh"])
        self.assertEqual(retriever.lookup("SERN", route="sg.true_ending"), [])

    def test_term_link_obeys_subject_filter_and_threshold(self):
        retriever = Retriever.__new__(Retriever)
        retriever.chunks = [chunk("secret", "external_lore", "okabe_human"), chunk("own")]
        for c in retriever.chunks:
            c["collection"] = "dialogue_examples"
        retriever.vectors = np.array([[1., 0.], [.7, .3]])
        matches = [{"linked_fact_ids": ["secret", "own"]}]
        hits = retriever.linked_dialogue(matches, np.array([1., 0.]), [], top_k=2, view="kurisu")
        self.assertEqual([h["id"] for h in hits], ["own"])
        self.assertEqual(retriever.linked_dialogue(matches, np.array([1., 0.]), [], top_k=2,
                                                  view="kurisu", min_score=.8), [])

    def test_resource_hash_catches_corruption(self):
        folder, _, _, _ = load_bundle()
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            target = root / "bundles" / "copy"
            target.mkdir(parents=True)
            for file in folder.iterdir():
                (target / file.name).write_bytes(file.read_bytes())
            (root / "current.json").write_text(json.dumps({"path": "bundles/copy",
                "manifest_sha256": sha256(target / "manifest.json")}))
            data = bytearray((target / "vectors.f32").read_bytes())
            data[0] ^= 1
            (target / "vectors.f32").write_bytes(data)
            with patch("retrieve.OUTPUT", root), self.assertRaisesRegex(ValueError, "vectors.f32"):
                load_bundle()


if __name__ == "__main__":
    unittest.main()
