"""分块边界回归检查：使用真实分词器与可控短语料，不运行模型。"""

import copy
import unittest

from build_chunks import build_chunks, load_inputs, load_tokenizer
from source_text import extract_ref


class ChunkingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        records, _, _, _, _ = load_inputs()
        cls.template = next(r for r in records if r["id"] == "sg-fact-a-0013")
        cls.tokenizer = load_tokenizer()

    def fixture(self, texts, category="style_reference"):
        record = copy.deepcopy(self.template)
        record["id"] = "test-fact"
        record["claim_zh"] = "冈部使用外号，红莉栖反驳。"
        record["proposed_classification"] = category
        record["allowed_uses"] = [category]
        record["source_refs"] = [{"source_id": "sg_dialogue_en", "line_start": 1, "line_end": len(texts)}]
        turns = [{"id": f"sg-turn-{i:06d}", "source_id": "sg_dialogue_en", "line_start": i,
                  "line_end": i, "speaker_id": speaker, "speaker_label": speaker.title(),
                  "text_en": text, "disposition": "parsed", "parse_flags": []}
                 for i, (speaker, text) in enumerate(texts, 1)]
        lines = {"sg_dialogue_en": [f"{t['speaker_label']}: {t['text_en']}" for t in turns]}
        return record, turns, lines

    def test_trigger_and_response_stay_together(self):
        record, turns, lines = self.fixture([("okabe", "Christina!"), ("kurisu", "My name is Kurisu!")])
        chunks, issues, _ = build_chunks([record], turns, self.tokenizer, lines)
        self.assertEqual(len(chunks), 1)
        self.assertEqual(chunks[0]["turn_ids"], [t["id"] for t in turns])
        self.assertEqual(chunks[0]["context_status"], "trigger_and_response")
        self.assertEqual(issues, [])

    def test_user_exclusion_blocks_fact_and_dialogue(self):
        record, turns, lines = self.fixture([("okabe", "A made-up phone power."), ("kurisu", "Huh?")])
        record.update(retrieval_excluded=True, retrieval_exclusion_reason_zh="用户排除中二能力说法")
        chunks, _, decisions = build_chunks([record], turns, self.tokenizer, lines)
        self.assertEqual(chunks, [])
        self.assertEqual(decisions[0]["disposition"], "excluded_by_user_review")

    def test_long_exchange_is_held_without_cutting_response(self):
        record, turns, lines = self.fixture([("okabe", "Question. " * 600), ("kurisu", "No!")])
        chunks, issues, _ = build_chunks([record], turns, self.tokenizer, lines)
        self.assertEqual(chunks, [])
        self.assertEqual(issues[0]["code"], "oversize_exchange")
        self.assertEqual(issues[0]["turn_ids"], [t["id"] for t in turns])

    def test_long_fact_keeps_complete_evidence_in_metadata(self):
        record, turns, lines = self.fixture([("kurisu", "Long source evidence. " * 600)], "personal_experience")
        chunks, _, _ = build_chunks([record], turns, self.tokenizer, lines)
        self.assertEqual(len(chunks), 1)
        self.assertEqual(chunks[0]["evidence_in_embedding_input"], "metadata_only")
        self.assertEqual(chunks[0]["source_evidence"][0]["text_en"], turns[0]["text_en"])
        self.assertNotIn("Long source evidence", chunks[0]["embedding_input"])
        self.assertLessEqual(chunks[0]["token_count"], 480)

    def test_ambiguous_speaker_stops_fact_and_style(self):
        record, turns, lines = self.fixture([("kurisu", "Wait!\n\nWho said that?")], "personal_experience")
        record["allowed_uses"].append("style_reference")
        turns[0]["parse_flags"] = ["blank_separated_continuation_requires_review"]
        chunks, issues, _ = build_chunks([record], turns, self.tokenizer, lines)
        self.assertEqual(chunks, [])
        self.assertEqual(issues[0]["code"], "ambiguous_source_turn")

    def test_disjoint_references_do_not_create_invented_exchange(self):
        record, turns, lines = self.fixture([("okabe", "Christina!"), ("daru", "A different scene."),
                                              ("kurisu", "Do not call me that!")])
        record["source_refs"] = [{"source_id": "sg_dialogue_en", "line_start": i, "line_end": i}
                                 for i in [1, 3]]
        chunks, issues, _ = build_chunks([record], turns, self.tokenizer, lines)
        self.assertFalse(any(len(c["turn_ids"]) > 1 for c in chunks))
        self.assertEqual(chunks[0]["context_status"], "starts_with_kurisu_requires_context_review")
        self.assertTrue(any(i["code"] == "no_kurisu_response" for i in issues))

    def test_vague_reunion_retains_limited_use_despite_shared_quarantine(self):
        record, turns, lines = self.fixture([("kurisu", "Why did I say that?")], "memory_fragment")
        record["scope"]["status"] = "confirmed_by_user"
        record["memory_clarity"] = "vague"
        record["response_rule_ids"] = ["sg_reunion_vague_memory"]
        quarantined = copy.deepcopy(record)
        quarantined.update(id="test-quarantine", proposed_classification="quarantine", allowed_uses=[])
        chunks, issues, decisions = build_chunks([record, quarantined], turns, self.tokenizer, lines)
        self.assertEqual(len(chunks), 1)
        self.assertNotIn("memory_clarity", chunks[0])
        self.assertNotIn("status", chunks[0]["scope"])
        self.assertEqual(chunks[0]["response_rule_ids"], ["sg_reunion_vague_memory"])
        self.assertEqual(decisions[1]["disposition"], "excluded_quarantine")
        self.assertEqual(issues[0]["code"], "confirmed_vague_reunion_shared_source")
        record["scope"]["status"] = "unknown"
        chunks, issues, _ = build_chunks([record, quarantined], turns, self.tokenizer, lines)
        self.assertEqual(chunks, [])
        self.assertEqual(issues[0]["code"], "overlaps_substantive_quarantine")

    def test_external_ending_does_not_become_memory(self):
        record, turns, lines = self.fixture([("kurisu", "A line in an ending.")], "external_lore")
        record["allowed_uses"] = ["external_lore"]
        record["response_rule_ids"] = ["vn_branch_disclosure"]
        chunks, _, _ = build_chunks([record], turns, self.tokenizer, lines)
        self.assertEqual(chunks[0]["allowed_uses"], ["external_lore"])
        self.assertEqual(chunks[0]["response_rule_ids"], ["vn_branch_disclosure"])
        self.assertFalse(chunks[0]["runtime_eligible"])

    def test_character_span_does_not_encode_hidden_plan_from_same_line(self):
        from build_chunks import raw_evidence, make_chunk
        record, _, _ = self.fixture([], "personal_experience")
        record["source_refs"] = [{"source_id": "sg_story_en", "line_start": 1, "line_end": 1,
                                 "char_start": 18, "char_end": 46}]
        lines = {"sg_story_en": ["Hidden plan here. Kurisu asks about the noise. More hidden plans."]}
        evidence = raw_evidence(record["source_refs"], lines)
        self.assertEqual(evidence[0]["text_en"], "Kurisu asks about the noise.")
        chunk = make_chunk(record, "facts", "亲历：\n" + evidence[0]["text_en"], evidence, "full", self.tokenizer)
        self.assertNotIn("hidden", chunk["embedding_input"].lower())
        self.assertNotIn("hidden", chunk["source_evidence"][0]["text_en"].lower())
        self.assertEqual(chunk["source_refs"], record["source_refs"])
        with self.assertRaises(ValueError):
            extract_ref({**record["source_refs"][0], "char_end": 1000}, lines)

    def test_real_rescue_records_keep_kurisu_view_and_hide_private_plans(self):
        records, turns, _, lines, _ = load_inputs()
        chosen = [r for r in records if r["id"] in
                  ["sg-fact-b-0112", "sg-fact-b-0113", "sg-fact-story-0161", "sg-fact-story-0185"]]
        chunks, _, _ = build_chunks(chosen, turns, self.tokenizer, lines)
        self.assertEqual(len(chunks), 4)
        for c in chunks:
            self.assertEqual(c["classification"], "personal_experience")
            self.assertEqual(c["epistemic_subject_id"], "kurisu_human")
            self.assertIn("rescue_perspective_boundary", c["response_rule_ids"])
            self.assertNotIn("vn_branch_disclosure", c["response_rule_ids"])
            self.assertNotIn("memory_clarity", c)
            self.assertNotIn("status", c["scope"])
            english = " ".join(e["text_en"] for e in c["source_evidence"])
            self.assertNotIn("Suzuha:", english)
            self.assertNotIn("fake blood", english)


if __name__ == "__main__":
    unittest.main()
