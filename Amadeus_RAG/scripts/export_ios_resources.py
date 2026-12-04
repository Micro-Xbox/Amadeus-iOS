#!/usr/bin/env python3
"""Export self-contained iOS AmadeusRAG packs (full, sanitized pure-Chinese, or custom user JSONL).

Output directory layout (ready for iOS PackStore hot-import or local staging):
  <output>/
    mobile-manifest.json      # lightweight files[] + import-only compiled_model_files[]
    TOKENIZER-LICENSE.txt
    index/
      manifest.json
      chunks.jsonl
      vectors.f32
      persona.json
      response_rules.json
      authorization.json
    tokenizer/
      tokenizer.json
      tokenizer_config.json
    E5SmallFP32.mlmodelc/     # Mac-precompiled Core ML model (when --include-model is set)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = ROOT / "ios-resources" / "AmadeusRAG"
DEFAULT_TOKENIZER_DIR = ROOT / ".cache" / "e5-swift-tokenizer"
DEFAULT_COREML_PACKAGE = ROOT / ".cache" / "e5-coreml" / "E5SmallFP32.mlpackage"
DEFAULT_COMPILED_MODEL = ROOT / ".cache" / "ios-integration" / "E5SmallFP32.mlmodelc"

CLASSIFICATION_ZH = {
    "personal_experience": "亲历候选",
    "heard_from_others": "他人告知",
    "style_reference": "表达参考",
    "external_lore": "外部剧情",
}


def read_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path: Path, payload: object) -> None:
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def write_jsonl(path: Path, rows: list[dict]) -> None:
    path.write_text(
        "\n".join(json.dumps(row, ensure_ascii=False) for row in rows) + "\n",
        encoding="utf-8",
    )


def digest_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while chunk := fh.read(65536):
            h.update(chunk)
    return h.hexdigest()


def hash_tree(base: Path, subtree: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for p in sorted(subtree.rglob("*")):
        if p.is_file() and p.name != ".DS_Store":
            result[str(p.relative_to(base))] = digest_file(p)
    return result


def resolve_default_source_bundle() -> Path:
    pointer = read_json(ROOT / "embedding-v1" / "current.json")
    source = (ROOT / "embedding-v1" / pointer["path"]).resolve()
    assert digest_file(source / "manifest.json") == pointer["manifest_sha256"], (
        "Source bundle manifest hash mismatch against embedding-v1/current.json"
    )
    return source


ALLOWED_EN_DOMAIN_TERMS: set[str] = {
    "El Psy Kongroo",
    "El Psy Congroo",
    "El Psy Kongalee",
    "KuriGohan and Kamehameha",
    "Kurigohan and Kamehameha",
    "Time Leap Machine",
    "Large Hadron Collider",
    "Future Gadget Lab",
    "Future Gadget Laboratory",
    "Alpha attractor field",
    "Attractor Field Alpha",
    "name subject to change",
    "Reading Steiner",
    "World Line",
    "Attractor Field",
    "PhoneWave",
    "IBN 5100",
    "D-Mail",
    "John Titor",
}

# Match 3+ consecutive English words (optionally wrapped in straight/curly quotes and punctuation)
# so verbatim VN English dialogue snippets inside Chinese summaries are scrubbed cleanly while
# preserving short domain/entity proper nouns above.
EN_QUOTE_RUN_RE = re.compile(
    r"[“\"'‘]?[A-Za-z][A-Za-z0-9'’\-]*(?:\s+[A-Za-z0-9'’\-]+){2,}[!?.,]*[”\"'’]?"
)


def _strip_quote_punct(token: str) -> str:
    return token.strip("“”\"'‘’!?.,;: ")


def scrub_english_vn_quotes(text: str) -> str:
    """Replace any non-whitelisted 3+ word English quote run with a neutral Chinese placeholder."""
    def _replace(match: re.Match[str]) -> str:
        raw = match.group(0)
        core = _strip_quote_punct(raw)
        if core in ALLOWED_EN_DOMAIN_TERMS:
            return raw
        return "（已脱敏英文原句）"

    return EN_QUOTE_RUN_RE.sub(_replace, text)


def _scrub_strings_recursive(obj):
    if isinstance(obj, str):
        return scrub_english_vn_quotes(obj)
    if isinstance(obj, list):
        return [_scrub_strings_recursive(x) for x in obj]
    if isinstance(obj, dict):
        return {k: _scrub_strings_recursive(v) for k, v in obj.items()}
    return obj


def find_verbatim_english_vn_quotes(obj, path: str = "") -> list[tuple[str, str]]:
    """Return any surviving non-whitelisted 3+ word English quote runs for export-time assertion."""
    leaks: list[tuple[str, str]] = []
    if isinstance(obj, str):
        for match in EN_QUOTE_RUN_RE.findall(obj):
            if _strip_quote_punct(match) not in ALLOWED_EN_DOMAIN_TERMS:
                leaks.append((path, match))
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            leaks.extend(find_verbatim_english_vn_quotes(item, f"{path}[{idx}]"))
    elif isinstance(obj, dict):
        for key, val in obj.items():
            sub_path = f"{path}.{key}" if path else key
            leaks.extend(find_verbatim_english_vn_quotes(val, sub_path))
    return leaks


def sanitize_chunk(chunk: dict, row_index: int, auth_id: str) -> dict:
    """Strip verbatim VN English quotes and source line refs while preserving Chinese summaries."""
    collection = chunk["collection"]
    classification = chunk["classification"]
    claim_zh = scrub_english_vn_quotes(chunk["claim_zh"].strip())
    scope = dict(chunk.get("scope") or {})
    stage_zh = scrub_english_vn_quotes((scope.get("stage_zh") or "").strip())
    scope["stage_zh"] = stage_zh
    epistemic = chunk.get("epistemic_subject_id") or "unknown"
    known_via = chunk.get("known_via") or "unknown"

    if collection == "dialogue_examples":
        header = f"表达参考；范围：{stage_zh}。" if stage_zh else "表达参考。"
        text = f"{header}\n{claim_zh}"
    else:
        label = CLASSIFICATION_ZH.get(classification, classification)
        header = f"{label}；范围：{stage_zh}。" if stage_zh else f"{label}。"
        text = f"{header}\n{claim_zh}\n认知主体：{epistemic}；知情方式：{known_via}。"

    cleaned = {
        "schema_version": "1.2-sanitized-mobile",
        "id": chunk["id"],
        "source_record_id": chunk["source_record_id"],
        "collection": collection,
        "classification": classification,
        "experience_subject_id": chunk.get("experience_subject_id"),
        "epistemic_subject_id": chunk.get("epistemic_subject_id"),
        "known_via": chunk.get("known_via"),
        "scope": scope,
        "retrieval_eligible": bool(chunk.get("retrieval_eligible", True)),
        "claim_zh": claim_zh,
        "text": text,
        "embedding_input": f"passage: {text}",
        "source_evidence": [],
        "source_refs": [],
        "response_rule_ids": list(chunk.get("response_rule_ids") or []),
        "vector_row": row_index,
        "retrieval_authorization_id": auth_id,
    }
    if chunk.get("uncertainties_zh"):
        cleaned["uncertainties_zh"] = _scrub_strings_recursive(chunk["uncertainties_zh"])
    if chunk.get("parent_id"):
        cleaned["parent_id"] = chunk["parent_id"]
    return cleaned


def sanitize_persona(persona: dict) -> dict:
    """Strip verbatim English VN evidence excerpts and embedded quote runs from persona.json."""
    out = json.loads(json.dumps(persona, ensure_ascii=False))
    supplement = out.get("supplement") or {}
    for group_name in ("nicknames", "handles", "expressions", "core_traits"):
        items = supplement.get(group_name)
        if not isinstance(items, list):
            continue
        cleaned_items = []
        for item in items:
            c = {k: _scrub_strings_recursive(v) for k, v in item.items() if k not in ("evidence", "source_refs")}
            c["evidence"] = []
            cleaned_items.append(c)
        supplement[group_name] = cleaned_items
    out["supplement"] = supplement

    cleaned_terms = []
    for term in out.get("knowledge_terms") or []:
        c_term = {k: _scrub_strings_recursive(v) for k, v in term.items() if k not in ("evidence", "source_refs")}
        c_term["evidence"] = []
        cleaned_facets = []
        for facet in term.get("facets") or []:
            c_facet = {k: _scrub_strings_recursive(v) for k, v in facet.items() if k != "source_refs"}
            c_facet["source_refs"] = []
            cleaned_facets.append(c_facet)
        c_term["facets"] = cleaned_facets
        cleaned_terms.append(c_term)
    out["knowledge_terms"] = cleaned_terms
    return _scrub_strings_recursive(out)


def ensure_tokenizer_files(tokenizer_dir: Path, model=None):
    """Ensure Swift-compatible tokenizer files exist, auto-exporting from the cached E5 model when absent."""
    tok_json = tokenizer_dir / "tokenizer.json"
    tok_cfg = tokenizer_dir / "tokenizer_config.json"
    if tok_json.is_file() and tok_cfg.is_file():
        return model

    from embedding_model import MODEL_DIR, load_model

    if model is None:
        if not MODEL_DIR.is_dir():
            raise FileNotFoundError(
                f"Missing tokenizer files in {tokenizer_dir} and cached E5 model not found at {MODEL_DIR}. "
                "Run scripts/embedding_model.py --download first."
            )
        model = load_model()

    tokenizer_dir.mkdir(parents=True, exist_ok=True)
    # Transformers rebuilds the XLM-R pipeline on load; export the active runtime backend_tokenizer
    # so Swift tokenization matches Python exactly (same contract as prepare_swift_checks.py).
    model.tokenizer.backend_tokenizer.save(str(tok_json))
    cached_cfg = MODEL_DIR / "tokenizer_config.json"
    if cached_cfg.is_file():
        shutil.copyfile(cached_cfg, tok_cfg)
    else:
        with tempfile.TemporaryDirectory(prefix=".export-tok-cfg-") as tmp_cfg:
            model.tokenizer.save_pretrained(tmp_cfg)
            generated_cfg = Path(tmp_cfg) / "tokenizer_config.json"
            if not generated_cfg.is_file():
                raise FileNotFoundError(f"Failed to export tokenizer_config.json into {tokenizer_dir}")
            shutil.copyfile(generated_cfg, tok_cfg)

    for required in (tok_json, tok_cfg):
        if not required.is_file():
            raise FileNotFoundError(f"Missing tokenizer file after auto-export: {required}")
    return model


def encode_passages(embedding_inputs: list[str], batch_size: int = 16, model=None):
    import numpy as np
    import torch
    from embedding_model import DIMENSION, RUNTIME, encode, load_model

    if model is None:
        model = load_model()
    if RUNTIME.exists():
        runtime = read_json(RUNTIME)
        torch.set_num_threads(runtime.get("build_threads", runtime.get("selected_threads", 4)))
    t0 = time.perf_counter()
    vectors = encode(model, embedding_inputs, batch_size=batch_size, progress=True)
    elapsed = time.perf_counter() - t0
    assert vectors.shape == (len(embedding_inputs), DIMENSION), vectors.shape
    norms = np.linalg.norm(vectors, axis=1)
    assert np.isfinite(vectors).all() and np.allclose(norms, 1.0, atol=2e-5)
    return vectors.astype("<f4"), elapsed


def stage_compiled_model(
    destination: Path,
    compiled_model_name: str,
    compiled_model_dir: Path | None,
    coreml_package_dir: Path | None,
) -> Path:
    target = destination / f"{compiled_model_name}.mlmodelc"
    if compiled_model_dir and compiled_model_dir.exists():
        shutil.copytree(compiled_model_dir, target)
        return target
    if coreml_package_dir and coreml_package_dir.exists():
        subprocess.run(
            ["xcrun", "coremlcompiler", "compile", str(coreml_package_dir), str(destination)],
            check=True,
        )
        assert target.exists(), f"coremlcompiler did not emit {target}"
        return target
    raise FileNotFoundError(
        "Neither --compiled-model (.mlmodelc) nor --coreml-package (.mlpackage) exists. "
        "Run scripts/convert_e5_coreml.py first or pass --no-include-model."
    )


def build_index_from_custom_jsonl(
    input_jsonl: Path,
    index_dir: Path,
    model_contract: dict,
    persona_path: Path | None,
    rules_path: Path | None,
    batch_size: int,
    model=None,
) -> tuple[list[dict], str, float]:
    raw_rows = [
        json.loads(line)
        for line in input_jsonl.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    if not raw_rows:
        raise ValueError(f"Empty custom JSONL: {input_jsonl}")

    auth_id = "user-custom-rag-pack"
    chunks: list[dict] = []
    offending_rows: list[str] = []
    for i, row in enumerate(raw_rows):
        cid = str(row.get("id") or f"custom-chunk-{i:04d}")
        record_id = str(row.get("source_record_id") or cid)
        collection = row.get("collection") or "facts"
        if collection not in ("facts", "dialogue_examples"):
            raise ValueError(f"Row {i}: unsupported collection {collection!r}")
        claim_zh = str(row.get("claim_zh") or row.get("text") or "").strip()
        if not claim_zh:
            raise ValueError(f"Row {i}: missing claim_zh/text")
        scope = dict(row.get("scope") or {})
        scope.setdefault("route_ids", [])
        scope.setdefault("stage_zh", str(row.get("stage_zh") or ""))
        classification = str(row.get("classification") or (
            "style_reference" if collection == "dialogue_examples" else "personal_experience"
        ))
        retrieval_eligible = bool(row.get("retrieval_eligible", True))
        if not retrieval_eligible or classification == "quarantine":
            offending_rows.append(f"{cid} (eligible={retrieval_eligible}, classification={classification})")
            continue
        text = str(row.get("text") or claim_zh)
        embedding_input = str(row.get("embedding_input") or f"passage: {text}")
        evidence = row.get("source_evidence") or []
        chunks.append({
            "schema_version": "1.2-custom-mobile",
            "id": cid,
            "source_record_id": record_id,
            "collection": collection,
            "classification": classification,
            "experience_subject_id": row.get("experience_subject_id", "kurisu_human"),
            "epistemic_subject_id": row.get("epistemic_subject_id", "kurisu_human"),
            "known_via": row.get("known_via", "custom"),
            "scope": scope,
            "retrieval_eligible": retrieval_eligible,
            "claim_zh": claim_zh,
            "text": text,
            "embedding_input": embedding_input,
            "source_evidence": evidence,
            "source_refs": list(row.get("source_refs") or []),
            "response_rule_ids": list(row.get("response_rule_ids") or []),
            "vector_row": i,
            "retrieval_authorization_id": auth_id,
        })
    if offending_rows:
        raise ValueError(
            "Custom JSONL contains retrieval_eligible=false or quarantine rows rejected by iOS MobileRAGResources: "
            + ", ".join(offending_rows)
        )

    vectors, elapsed = encode_passages([c["embedding_input"] for c in chunks], batch_size=batch_size, model=model)
    vectors.tofile(index_dir / "vectors.f32")
    write_jsonl(index_dir / "chunks.jsonl", chunks)

    if persona_path and persona_path.exists():
        shutil.copyfile(persona_path, index_dir / "persona.json")
    else:
        write_json(index_dir / "persona.json", {
            "supplement": {"nicknames": [], "handles": [], "expressions": [], "core_traits": []},
            "knowledge_terms": [],
        })

    if rules_path and rules_path.exists():
        shutil.copyfile(rules_path, index_dir / "response_rules.json")
    else:
        default_rules = ROOT / "review-v1" / "response_rules.json"
        if default_rules.exists():
            shutil.copyfile(default_rules, index_dir / "response_rules.json")
        else:
            write_json(index_dir / "response_rules.json", {"rules": []})

    authorization = {
        "id": auth_id,
        "scope": "custom_mobile_pack",
        "chunks_sha256": digest_file(index_dir / "chunks.jsonl"),
        "chunk_ids": [c["id"] for c in chunks],
    }
    write_json(index_dir / "authorization.json", authorization)

    manifest = {
        "schema_version": "1.1-embedding-mobile",
        "purpose": "custom_mobile_pack",
        "index": "flat_exact_inner_product",
        "count": len(chunks),
        "dimension": model_contract["dimension"],
        "dtype": "float32",
        "byte_order": "little",
        "model": model_contract,
        "ordered_chunk_ids_sha256": hashlib.sha256(
            "\n".join(c["id"] for c in chunks).encode("utf-8")
        ).hexdigest(),
        "files": {
            p.name: digest_file(p)
            for p in sorted(index_dir.iterdir())
            if p.is_file() and p.name != "manifest.json"
        },
    }
    write_json(index_dir / "manifest.json", manifest)
    return chunks, digest_file(index_dir / "manifest.json"), elapsed


def export_pack(args: argparse.Namespace) -> dict:
    model_contract = read_json(ROOT / "embedding-model.json")
    tokenizer_dir = Path(args.tokenizer_dir).expanduser().resolve()
    loaded_model = ensure_tokenizer_files(tokenizer_dir)

    output = Path(args.output).expanduser().resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    encode_seconds = 0.0
    compiled_model_name = "E5SmallFP32"

    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".export-rag-") as temp:
        destination = Path(temp) / output.name
        index_dir = destination / "index"
        tok_out = destination / "tokenizer"
        index_dir.mkdir(parents=True)
        tok_out.mkdir(parents=True)

        if args.mode == "full":
            source = Path(args.source_bundle).expanduser().resolve() if args.source_bundle else resolve_default_source_bundle()
            src_manifest = read_json(source / "manifest.json")
            assert src_manifest["model"] == model_contract, "Source bundle model contract mismatch"
            for name, expected in src_manifest["files"].items():
                assert digest_file(source / name) == expected, f"Source hash mismatch: {name}"
            chunks = [json.loads(line) for line in (source / "chunks.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
            assert len(chunks) == src_manifest["count"]
            assert all(c["retrieval_eligible"] and c["classification"] != "quarantine" for c in chunks)
            for name in ["manifest.json", *src_manifest["files"]]:
                shutil.copyfile(source / name, index_dir / name)
            source_manifest_sha256 = digest_file(index_dir / "manifest.json")
            purpose = "ios_local_trial"
            sanitized = False
            rebuilt_vectors = False

        elif args.mode == "sanitized":
            source = Path(args.source_bundle).expanduser().resolve() if args.source_bundle else resolve_default_source_bundle()
            src_manifest = read_json(source / "manifest.json")
            assert src_manifest["model"] == model_contract, "Source bundle model contract mismatch"
            raw_chunks = [json.loads(line) for line in (source / "chunks.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
            raw_persona = read_json(source / "persona.json")
            auth_id = "sanitized-chinese-mobile-pack-v1"

            chunks = [sanitize_chunk(c, i, auth_id) for i, c in enumerate(raw_chunks)]
            persona = sanitize_persona(raw_persona)

            # Assert zero verbatim English quote keys OR embedded VN English quote runs survive.
            assert all(not c["source_evidence"] and "英文证据" not in c["text"] and "原文对白" not in c["text"] for c in chunks)
            assert '"excerpt_en"' not in json.dumps(persona, ensure_ascii=False)
            persona_leaks = find_verbatim_english_vn_quotes(persona, "persona")
            chunk_leaks = find_verbatim_english_vn_quotes(chunks, "chunks")
            assert not persona_leaks, f"Sanitized persona still contains verbatim English quotes: {persona_leaks[:5]}"
            assert not chunk_leaks, f"Sanitized chunks still contain verbatim English quotes: {chunk_leaks[:5]}"

            vectors, encode_seconds = encode_passages(
                [c["embedding_input"] for c in chunks],
                batch_size=args.batch_size,
                model=loaded_model,
            )
            vectors.tofile(index_dir / "vectors.f32")
            write_jsonl(index_dir / "chunks.jsonl", chunks)
            write_json(index_dir / "persona.json", persona)
            shutil.copyfile(source / "response_rules.json", index_dir / "response_rules.json")

            authorization = {
                "id": auth_id,
                "scope": "sanitized_chinese_mobile_pack",
                "note_zh": "脱敏纯中文知识摘要与向量索引，已移除原作逐字英文台词与行号摘录。",
                "chunks_sha256": digest_file(index_dir / "chunks.jsonl"),
                "chunk_ids": [c["id"] for c in chunks],
            }
            write_json(index_dir / "authorization.json", authorization)

            sanitized_manifest = {
                "schema_version": "1.1-embedding-sanitized",
                "purpose": "sanitized_mobile_pack",
                "sanitized": True,
                "index": "flat_exact_inner_product",
                "count": len(chunks),
                "dimension": model_contract["dimension"],
                "dtype": "float32",
                "byte_order": "little",
                "batch_size": args.batch_size,
                "model": model_contract,
                "ordered_chunk_ids_sha256": hashlib.sha256(
                    "\n".join(c["id"] for c in chunks).encode("utf-8")
                ).hexdigest(),
                "files": {
                    p.name: digest_file(p)
                    for p in sorted(index_dir.iterdir())
                    if p.is_file() and p.name != "manifest.json"
                },
            }
            write_json(index_dir / "manifest.json", sanitized_manifest)
            source_manifest_sha256 = digest_file(index_dir / "manifest.json")
            purpose = "ios_sanitized_pack"
            sanitized = True
            rebuilt_vectors = True

        elif args.mode == "custom":
            if not args.input_jsonl:
                raise ValueError("--mode custom requires --input-jsonl")
            chunks, source_manifest_sha256, encode_seconds = build_index_from_custom_jsonl(
                Path(args.input_jsonl).expanduser().resolve(),
                index_dir,
                model_contract,
                Path(args.persona_json).expanduser().resolve() if args.persona_json else None,
                Path(args.rules_json).expanduser().resolve() if args.rules_json else None,
                args.batch_size,
                model=loaded_model,
            )
            purpose = "ios_custom_pack"
            sanitized = True
            rebuilt_vectors = True
        else:
            raise ValueError(f"Unknown mode: {args.mode}")

        for name in ("tokenizer.json", "tokenizer_config.json"):
            shutil.copyfile(tokenizer_dir / name, tok_out / name)

        license_src = ROOT / "swift-tools" / "ThirdParty" / "Apache-2.0.txt"
        if license_src.is_file():
            shutil.copyfile(license_src, destination / "TOKENIZER-LICENSE.txt")

        # Hash lightweight runtime files (verified at prepare() time).
        lightweight_files = hash_tree(destination, destination)

        # Stage precompiled Core ML model separately so runtime prepare() never reads 448 MiB into RAM.
        compiled_model_files: dict[str, str] = {}
        if args.include_model:
            compiled_dir = stage_compiled_model(
                destination,
                compiled_model_name,
                Path(args.compiled_model).expanduser().resolve() if args.compiled_model else None,
                Path(args.coreml_package).expanduser().resolve() if args.coreml_package else None,
            )
            compiled_model_files = hash_tree(destination, compiled_dir)

        mobile_manifest = {
            "schema_version": 1,
            "purpose": purpose,
            "pack_variant": args.mode,
            "sanitized": sanitized,
            "source_bundle_manifest_sha256": source_manifest_sha256,
            "chunk_ids": [c["id"] for c in chunks],
            "model": model_contract,
            "compute_precision": "FLOAT32",
            "compute_units": "CPU_ONLY",
            "compiled_model_name": compiled_model_name,
            "files": lightweight_files,
        }
        if compiled_model_files:
            mobile_manifest["compiled_model_files"] = compiled_model_files
        write_json(destination / "mobile-manifest.json", mobile_manifest)

        if output.exists():
            shutil.rmtree(output)
        shutil.move(str(destination), str(output))

    summary = {
        "mode": args.mode,
        "output": str(output),
        "chunks": len(chunks),
        "sanitized": sanitized,
        "document_vectors_rebuilt": rebuilt_vectors,
        "encode_seconds": round(encode_seconds, 2),
        "included_compiled_model": bool(compiled_model_files),
        "compiled_model_file_count": len(compiled_model_files),
        "total_bytes": sum(p.stat().st_size for p in output.rglob("*") if p.is_file()),
    }
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return summary


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=["full", "sanitized", "custom"], default="full")
    parser.add_argument("--source-bundle", type=str, default=None, help="Path to embedding bundle folder")
    parser.add_argument("--input-jsonl", type=str, default=None, help="User JSONL path (for --mode custom)")
    parser.add_argument("--persona-json", type=str, default=None, help="Optional persona.json (for --mode custom)")
    parser.add_argument("--rules-json", type=str, default=None, help="Optional response_rules.json (for --mode custom)")
    parser.add_argument("--tokenizer-dir", type=str, default=str(DEFAULT_TOKENIZER_DIR))
    parser.add_argument("--compiled-model", type=str, default=str(DEFAULT_COMPILED_MODEL))
    parser.add_argument("--coreml-package", type=str, default=str(DEFAULT_COREML_PACKAGE))
    parser.add_argument("--no-include-model", dest="include_model", action="store_false", default=True)
    parser.add_argument("--batch-size", type=int, default=16)
    parser.add_argument("--output", type=str, default=str(DEFAULT_OUTPUT))
    export_pack(parser.parse_args())


if __name__ == "__main__":
    main()
