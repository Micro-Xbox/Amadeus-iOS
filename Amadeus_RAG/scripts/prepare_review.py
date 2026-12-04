#!/usr/bin/env python3
"""保存固定版本原文，恢复带来源位置的发言；不分块、不生成向量。"""

import argparse
import hashlib
import json
import re
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REVISION = "9d4726bd37dce9919af37904e442e49205f329b8"
FILES = [
    ("sg_dialogue_en", "community_transcript_extract", "Dialogues/SG_Dialogues_EN.md", "df73d9a52cdcd77c54320773fa3ff5225b938c09"),
    ("sg_story_en", "community_plot_summary", "Prompts/Story_EN.md", "22c6f5ca1c2dd4a8d6356a4939c239270a482bd6"),
    ("sg_persona_en", "community_persona_reference", "Prompts/Kurisu_EN.md", "153fdbfe3f5e469298c2a2ba3cfeed2b472033d5"),
]
SPEAKERS = {
    "Nakabachi": "nakabachi", "Okabe": "okabe", "???": "unknown",
    "Kurisu": "kurisu", "Daru": "daru", "Professor": "professor",
    "Mayuri": "mayuri", "Luka": "luka", "Luka's Father": "luka_father",
    "Suzuha": "suzuha", "Tennouji": "tennouji", "Moeka": "moeka",
    "Nae": "nae", "Faris": "faris", "Attacker\u3000A": "attacker_a",
    "Policeman": "policeman", "Master": "master",
    "Viral Attacker A": "viral_attacker_a", "Male\u3000Staff-Member": "male_staff_member",
    "Female Reporter": "female_reporter", "Presenter": "presenter",
}
LABEL = re.compile(r"^(" + "|".join(re.escape(k) for k in SPEAKERS) + r"):(.*)$")


def write_jsonl(path, records):
    path.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in records), encoding="utf-8")


def prepare(refresh=False):
    manifest = json.loads((ROOT / "sources.json").read_text(encoding="utf-8"))
    old = {s["id"]: s for s in manifest["sources"]}
    sources = []
    for source_id, kind, relative, expected in FILES:
        target = ROOT / "raw" / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        raw_url = f"https://raw.githubusercontent.com/FrancescoCaracciolo/Amadeus/{REVISION}/{relative}"
        if refresh or not target.exists():
            request = urllib.request.Request(raw_url, headers={"User-Agent": "OpenMinis-Amadeus-Corpus"})
            data = urllib.request.urlopen(request, timeout=60).read()
        else:
            data = target.read_bytes()
        blob = hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()
        if blob != expected:
            raise ValueError(f"来源校验不符: {relative}: {blob}")
        target.write_bytes(data)
        source = old.get(source_id, {
            "id": source_id, "kind": kind, "repository": "FrancescoCaracciolo/Amadeus",
            "revision": REVISION, "path": relative,
            "evidence_limit": "社区人格描述；作为人格参考，不独立证明角色亲历或客观剧情事实。",
        })
        lines = len(data.decode("utf-8").splitlines())
        if source.get("line_count") not in (None, lines):
            source["previous_reported_line_count"] = source["line_count"]
            source["line_count_note_zh"] = "以原始字节解码后splitlines()计数；旧值多计了末尾换行后的空位置。已有样例引用不受影响。"
        source.update(git_blob_sha=blob, sha256=hashlib.sha256(data).hexdigest(),
                      byte_count=len(data), line_count=lines, local_path=f"raw/{relative}",
                      raw_url=raw_url,
                      url=f"https://github.com/FrancescoCaracciolo/Amadeus/blob/{REVISION}/{relative}")
        sources.append(source)
    manifest.update(updated_at="2026-10-23", sources=sources)
    manifest["scope"]["source_files_copied"] = True
    manifest["scope"]["included_paths"] = [f[2] for f in FILES]
    manifest["scope"]["completeness_zh"] = "完整处理固定commit中纳入的三个文件；不声称覆盖完整VN剧本。"
    (ROOT / "sources.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    lines = (ROOT / "raw/Dialogues/SG_Dialogues_EN.md").read_text(encoding="utf-8").splitlines()
    starts = [(i, LABEL.match(line)) for i, line in enumerate(lines, 1) if LABEL.match(line)]
    if not starts or starts[0][0] != 1:
        raise ValueError("存在首个角色标签前的文本，需先单独标记。")
    records = []
    for index, (start, match) in enumerate(starts):
        end = starts[index + 1][0] - 1 if index + 1 < len(starts) else len(lines)
        content_lines = [match.group(2)] + lines[start:end]
        text = "\n".join(content_lines).strip()
        flags = []
        if SPEAKERS[match.group(1)] == "unknown":
            flags.append("unknown_speaker")
        if not text:
            flags.append("empty_utterance")
        if any(not s.strip() and any(t.strip() for t in content_lines[n + 1:])
               for n, s in enumerate(content_lines[1:], 1)):
            flags.append("blank_separated_continuation_requires_review")
        records.append({
            "schema_version": "1.0-review", "id": f"sg-turn-{index + 1:06d}",
            "kind": "raw_dialogue_turn", "source_id": "sg_dialogue_en",
            "line_start": start, "line_end": end, "speaker_label": match.group(1),
            "speaker_id": SPEAKERS[match.group(1)], "text_en": text,
            "parse_flags": flags,
            "disposition": "no_valid_text" if not text else "quarantine" if "unknown_speaker" in flags else "parsed",
            "review_status": "pending", "runtime_eligible": False,
        })
    output = ROOT / "review-v1"
    output.mkdir(exist_ok=True)
    write_jsonl(output / "dialogue_turns.jsonl", records)
    for name, lower, upper in [("dialogue-a", 1, 2813), ("dialogue-b", 2814, len(lines))]:
        subset = [r for r in records if lower <= r["line_start"] <= upper]
        if subset[0]["line_start"] != lower or subset[-1]["line_end"] != upper:
            raise ValueError("工作范围必须落在完整发言边界。")
        write_jsonl(output / f"{name}.input.jsonl", subset)
        print(f"{name}: {len(subset)} turns, lines {lower}-{upper}, {subset[0]['id']}..{subset[-1]['id']}")
    print(f"Saved {len(sources)} verified sources and {len(records)} turns; no chunking or embedding.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--refresh", action="store_true", help="重新下载固定版本原文并验证，默认使用本地快照")
    prepare(parser.parse_args().refresh)
