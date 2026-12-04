# E5 Core ML FP32 本地转换

后续进展：本页记录转换阶段；Swift本地分词与Core ML核查现已完成，见[Swift审查](../swift-v1/REVIEW.md)。模型与向量文档仍未导入Xcode。

审查入口：[92题数值与召回对照](REVIEW.md)。本轮在现有 `Amadeus_RAG/.venv` 安装 coremltools 9.0，保留原 PyTorch 2.14.1、Transformers 5.20.2、sentence-transformers 6.2.0、NumPy 2.5.4。新增5个包；原 requirements.lock.txt 和 embedding-model.json 不变。

模型：[E5SmallFP32.mlpackage](../.cache/e5-coreml/E5SmallFP32.mlpackage)，470,163,970字节，约448.4 MiB。它存于本地忽略的 `.cache` 中，避免将重复的大型权重误加入Git；清理缓存前请保留模型或按下文重建。模型没有导入Xcode，当前向量文档也没有移动或重建。

## 模块与数据流

```text
原问题 → 添加一次 query: 前缀
       → 原 Python tokenizer → input_ids + attention_mask（int32）
       → Core ML：原 E5 的 BERT 层 → 按 mask 均值池化 → L2归一化
       → 384维 float32 查询向量
       → 原有385条文档向量、过滤、Flat扫描、BM25、词条与关联对白
       → 同一问题的 PyTorch / Core ML 排名对照
```

“池化”是把每个token的位置向量汇总成一句话的向量；padding是为凑齐输入长度补的空位，均值计算必须排除这些空位。“归一化”把向量长度变成1，使现有内积扫描可以比较余弦相似度。两步已放进Core ML图，未来Swift不必重复实现。

- [convert_e5_coreml.py](../scripts/convert_e5_coreml.py)：校验原模型；使用同一份BERT权重和层，显式构造mask，绕开Transformers通用mask代码中的追踪分支；先对照原编码器，再追踪及转换。未重写注意力层或更换模型。输入为两个 `[1,长度]` 的int32数组，共享1～512的动态长度；输出 `[1,384]` float32。显式设置 `compute_precision=FLOAT32`，并检查MIL算子输出不含float16。
- [evaluate_coreml.py](../scripts/evaluate_coreml.py)：只替换查询编码结果，复用原检索器与不可变文档向量。检查92题的向量误差、前1/4/10条事实，以及实际事实前4和对白前2的顺序与集合变化。来源事实ID与具体chunk ID分别比较，避免同一事实的不同片段被误认为完全一致。
- [conversion.json](conversion.json)：模型revision、原模型文件哈希、转换包文件哈希、精度、环境版本、包装层和动态追踪检查。
- [evaluation.json](evaluation.json)、[retrieval-comparison.jsonl](retrieval-comparison.jsonl)：汇总和逐题结果、源bundle哈希、脚本哈希；JSONL保留排名、分数及中文概述和出处。
- [tokenizer-golden.jsonl](tokenizer-golden.jsonl)：92题的完整前缀文本、token ID及mask，供后续Swift分词逐项对齐；当前没有使用Swift tokenizer。
- [query-vectors.npz](query-vectors.npz)：按上述JSONL行顺序保存两种编码器的查询向量。
- [shape-padding-probes.json](shape-padding-probes.json)：中英日文、全角输入、padding到32/128/512、真实最长455-token文档，以及1～512边界的合成输入；合成输入只验证形状与算子，不代表自然语言质量。

## 复现

在 `Amadeus_RAG` 目录执行：

```sh
# 在已有环境复现本轮完整依赖，不必重装原embedding模型。
uv pip install --python .venv/bin/python -r requirements-coreml.lock.txt

# 若转换包尚不存在：
.venv/bin/python scripts/convert_e5_coreml.py

# 可独立重复评测，不会改动旧embedding-v1报告与资源。
.venv/bin/python scripts/evaluate_coreml.py
```

转换脚本拒绝覆盖已有模型；如确需重做，应先保留旧包及对应清单，再移走旧路径。转换后不要手改转换脚本再直接复用旧清单，评测会核验其哈希。原模型需已存在于 `.cache/e5-model`，原385条bundle需通过既有校验。macOS才能实际执行本轮Core ML预测。

新增直接依赖见 [requirements-coreml.txt](../requirements-coreml.txt)，完整47包快照（含pip）见 [requirements-coreml.lock.txt](../requirements-coreml.lock.txt)。coremltools提示torch2.14.1超过其已测试到的2.7.0；本项目当前转换及数值回归通过，不代表其他模型或版本组合都受支持。

## 当前边界

本轮只检验Mac CPU_ONLY的FP32模型和现有检索行为。未测试FP16、GPU/Neural Engine、Swift分词或iPhone Air内存及耗时；部署目标声明iOS16不等于已经通过该版本真机测试。92题均为现有回归题，不能证明泛化能力；原无阈值检索的7道无证据问题仍会返回相似条目，不能据此生成未收录的童年经历。

用户审查本轮结果后，再进行Swift分词对齐和App资源接入。本轮未修改App源码或Xcode工程。
