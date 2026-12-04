#!/usr/bin/env python3
"""导出本地固定版本 E5；仅产生 Mac 审查资源，不修改 Xcode。"""

import importlib.metadata
import json
import platform
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch

from build_chunks import dump_json
from embedding_model import DIMENSION, MAX_TOKENS, MODEL_MANIFEST, encode, load_model
from prepare_environment import ROOT, sha256

OUTPUT = ROOT / "coreml-v1"
PACKAGE = ROOT / ".cache/e5-coreml/E5SmallFP32.mlpackage"


class E5CoreMLWrapper(torch.nn.Module):
    def __init__(self, backbone):
        super().__init__()
        self.backbone = backbone
        backbone.set_attn_implementation("eager")

    def forward(self, input_ids, attention_mask):
        # 直接使用已加载的 BERT 层，避开 Transformers 的通用 mask 构造分支。
        # mask 来自 tokenizer；ID 0 是 <s>，不能当成 padding 排除。
        hidden = self.backbone.embeddings(input_ids=input_ids,
                                          token_type_ids=torch.zeros_like(input_ids))
        mask = attention_mask.to(hidden.dtype)
        additive_mask = (1.0 - mask[:, None, None, :]) * torch.finfo(hidden.dtype).min
        hidden = self.backbone.encoder(hidden, attention_mask=additive_mask).last_hidden_state
        pooled = (hidden * mask.unsqueeze(-1)).sum(1) / mask.sum(1, keepdim=True).clamp(min=1)
        return torch.nn.functional.normalize(pooled, p=2, dim=1)


def token_inputs(tokenizer, text, length=None):
    inputs = tokenizer(text, return_tensors="np", truncation=False,
                       padding="max_length" if length else False, max_length=length)
    if inputs["input_ids"].shape[1] > MAX_TOKENS:
        raise ValueError("拒绝截断超过512 tokens的输入")
    return {k: np.asarray(inputs[k], dtype=np.int32) for k in ["input_ids", "attention_mask"]}


def package_files():
    return {str(p.relative_to(PACKAGE)): sha256(p) for p in sorted(PACKAGE.rglob("*")) if p.is_file()}


def convert():
    OUTPUT.mkdir(exist_ok=True)
    PACKAGE.parent.mkdir(parents=True, exist_ok=True)
    if PACKAGE.exists():
        raise FileExistsError(f"已有模型，不覆盖：{PACKAGE}；评测可直接运行 evaluate_coreml.py")
    model = load_model()
    texts = ["query: 你的@ch网名是什么？", "query: Christina!", "query: 爸爸为什么讨厌你？",
             "passage: Kurisu objects to being called the assistant. 中文证据保留。"]
    reference = encode(model, texts, batch_size=1)
    wrapper = E5CoreMLWrapper(model[0].auto_model).float().eval()
    sample = token_inputs(model.tokenizer, texts[0], 32)
    sample_tensors = tuple(torch.from_numpy(v) for v in sample.values())
    started = time.perf_counter()
    with torch.inference_mode():
        wrapped = np.concatenate([wrapper(*[torch.from_numpy(v) for v in
                                  token_inputs(model.tokenizer, text).values()]).numpy() for text in texts])
        np.testing.assert_allclose(wrapped, reference, atol=1e-5, rtol=1e-4)
        traced = torch.jit.trace(wrapper, sample_tensors, strict=True)
        trace_errors = []
        for text, length in [(texts[0], None), (texts[1], 64), (texts[2], 512)]:
            inputs = tuple(torch.from_numpy(v) for v in token_inputs(model.tokenizer, text, length).values())
            error = float(torch.max(torch.abs(wrapper(*inputs) - traced(*inputs))))
            trace_errors.append({"length": inputs[0].shape[1], "max_absolute_error": error})
            if error > 1e-5:
                raise ValueError("TorchScript动态长度对照失败")
    print("Wrapper/trace parity passed; converting FP32…", flush=True)
    seq = ct.RangeDim(lower_bound=1, upper_bound=512, default=32, symbol="sequence_length")
    converted = ct.convert(
        traced, source="pytorch", convert_to="mlprogram", minimum_deployment_target=ct.target.iOS16,
        inputs=[ct.TensorType(name=name, shape=(1, seq), dtype=np.int32) for name in sample],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT32, compute_units=ct.ComputeUnit.CPU_ONLY,
        skip_model_load=True,
    )
    converted.short_description = "Pinned multilingual-e5-small; mask mean pooling + L2; FP32"
    converted.user_defined_metadata.update({"model_revision": json.loads(MODEL_MANIFEST.read_text())["revision"],
                                            "prefix_contract": "query: / passage: ; tokenizer external",
                                            "purpose": "local conversion review; not approved for Xcode"})
    converted.save(str(PACKAGE))
    spec = converted.get_spec()
    float_types = set()
    for function in spec.mlProgram.functions.values():
        for block in function.block_specializations.values():
            for op in block.operations:
                for output in op.outputs:
                    if output.type.WhichOneof("type") == "tensorType":
                        float_types.add(output.type.tensorType.dataType)
    from coremltools.proto import MIL_pb2
    if MIL_pb2.FLOAT16 in float_types:
        raise ValueError("FP32模型意外包含FP16中间输出")
    report = {
        "purpose": "local_coreml_conversion_review", "xcode_integration_authorized": False,
        "package_path": str(PACKAGE.relative_to(ROOT)), "files": package_files(),
        "package_bytes": sum(p.stat().st_size for p in PACKAGE.rglob("*") if p.is_file()),
        "model": json.loads(MODEL_MANIFEST.read_text()), "compute_precision": "FLOAT32",
        "compute_units_for_evaluation": "CPU_ONLY", "minimum_deployment_target": "iOS16",
        "input_contract": {"input_ids": "int32 [1,sequence_length]", "attention_mask": "int32 [1,sequence_length]",
                           "sequence_length": "1..512, shared dimension", "output": "float32 [1,384], L2 normalized",
                           "tokenizer": "existing pinned Python tokenizer; Swift tokenizer not tested"},
        "mil_tensor_data_types": sorted(float_types), "no_fp16_intermediate_outputs": True,
        "wrapper_max_absolute_error": float(np.max(np.abs(wrapped - reference))),
        "trace_checks": trace_errors, "conversion_seconds": time.perf_counter() - started,
        "packages": {n: importlib.metadata.version(n) for n in
                     ["coremltools", "torch", "transformers", "sentence-transformers", "numpy", "protobuf"]},
        "platform": platform.platform(), "script_sha256": sha256(Path(__file__)),
        "compatibility_warning": "coremltools9.0仅声明测试到torch2.7.0；当前2.14.1需以本项目数值及召回实测判定，未降级现有环境。",
    }
    dump_json(OUTPUT / "conversion.json", report)
    print(json.dumps({k: report[k] for k in ["package_path", "package_bytes", "conversion_seconds", "wrapper_max_absolute_error"]}, indent=2))


if __name__ == "__main__":
    convert()
