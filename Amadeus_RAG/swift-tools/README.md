# Swift 本地 E5 核查工具

后续已完成Swift检索器移植，当前完整原生链路见[检索器运行说明](RETRIEVAL.md)和[原向量与召回核查](../swift-retrieval-v1/REVIEW.md)。下文保留先前单独分词/Core ML核查的命令。

结果：[656条分词检查、488条Core ML向量对照与92题召回审查](../swift-v1/REVIEW.md)。本工具是独立Swift Package可执行程序，尚未加入OpenMinis Xcode工程。

## 运行

在 `Amadeus_RAG` 目录执行，使用现有Python环境及已转换的FP32模型：

```sh
# Python生成参考，并将实际运行的tokenizer导出至.cache/e5-swift-tokenizer。
.venv/bin/python scripts/prepare_swift_checks.py

# 只使用系统框架，不下载Swift第三方依赖。
swift build --package-path swift-tools -c release

# 先直接核查上轮同一份92题JSONL；文件不需要改写。
swift-tools/.build/release/e5-check \
  --tokenizer .cache/e5-swift-tokenizer \
  --input coreml-v1/tokenizer-golden.jsonl \
  --output swift-v1/native-golden-results.jsonl

# 扩展分词检查，单独运行不加载Core ML。
swift-tools/.build/release/e5-check \
  --tokenizer .cache/e5-swift-tokenizer \
  --input swift-v1/fixtures.jsonl \
  --output swift-v1/native-expanded-results.jsonl

# 对同一份扩展JSONL进行Swift分词和Core ML smoke test。
swift-tools/.build/release/e5-check \
  --tokenizer .cache/e5-swift-tokenizer \
  --input swift-v1/fixtures.jsonl \
  --output swift-v1/native-smoke-results.jsonl \
  --model .cache/e5-coreml/E5SmallFP32.mlpackage

# 独立核验Swift输出，重跑原92题排名并生成报告。
.venv/bin/python scripts/evaluate_swift_checks.py
```

任何非预期错误、token/mask不一致或向量超出误差门槛都会使CLI以非零状态退出。输出JSONL仍保留失败位置、实际数组和错误，便于定位。大模型、有效tokenizer、编译产物均放在已忽略的本地目录；清理后可以按上述流程重建，需先恢复原固定模型缓存。

## 调用与模块职责

```text
prepare_swift_checks.py
  原Python编码器 → 实际运行配置、同一份text、参考ID/mask/向量
                         ↓ fixtures.jsonl
Swift Check.swift → E5Tokenizer.swift
                    特殊token识别（正规化前）
                    → 检查点自带Precompiled字符映射
                    → WhitespaceSplit / Metaspace
                    → Unigram最高分分词 → <s> / </s>
                  → 512长度检查、右padding与attention mask
                  → 逐项核对参考数组
                  → 可选：Core ML CPU_ONLY → 384维向量 → 核对Python参考
                         ↓ 实际输出JSONL
evaluate_swift_checks.py → 检查哈希与数值 → 原检索器计算92题排名
```

- [E5Tokenizer.swift](Sources/E5Check/E5Tokenizer.swift)：专用于当前检查点的单句编码，不承担padding和模型预测。读取词表、浮点分数、特殊ID和二进制字符映射；遇到不支持的管线会拒绝加载。Unigram用动态规划，从多个可能切分中找累计分数最高的一种；并合并连续的未知字符。不使用Apple通用分词器替代E5。
- [Check.swift](Sources/E5Check/Check.swift)：命令行参数、读写JSONL、长度和padding检查、对照数组、加载及调用Core ML。mask先按实际token位置填1，再为补齐位置填0；不能按ID是否为0或是否等于pad ID判断。实际输入中的`<pad>`仍属于输入，mask为1。
- [prepare_swift_checks.py](../scripts/prepare_swift_checks.py)：原92题和385文档使用已核验的Python向量；另外生成空格、Unicode、特殊token、padding、511/512长度及拒绝测试。`text`一般已含一次`query: `或`passage: `，Swift不会再加前缀；少量原始字符串用于分词边界测试。
- [evaluate_swift_checks.py](../scripts/evaluate_swift_checks.py)：不替Swift分词或预测；读取Swift的实际向量，与Python参考分别交给同一检索器，检查具体chunk ID的顺序及召回规则。JSONL只按LF分隔，避免把Unicode测试里的U+0085/U+2028/U+2029当成额外的记录。

## 两个关键选择

**使用实际导出的tokenizer。** 当前Transformers5.20.2加载XLM-R时重建分词管线，其WhitespaceSplit行为与模型仓库旧JSON不同。源文件未改动，新的运行时导出文件及哈希记录在 [fixtures-manifest.json](../swift-v1/fixtures-manifest.json)。后续App资源必须使用这份有效配置，不能只复制源tokenizer.json。

**精确读取字符映射。** 原候选HF Swift库有简化的Precompiled正规化；最终使用Swift读取检查点原有的Darts映射，避免把它近似成系统NFKC。词表按UTF8字节做键，防止Swift String把规范等价但不同字节的词条合并。算法归属和许可见 [THIRD-PARTY.md](THIRD-PARTY.md)。最终Package没有外部依赖，候选库的结果和版本锁仅作为审计记录保留在swift-v1。

目前仅支持单句、确定性Unigram、当前特殊token格式、最多512 tokens和右padding。未实现句对、decode、随机分词、其他模型或其他管线。Mac与iOS之间的编译和运行仍需分别验证；本轮未把此代码加入App，未测iPhone Air内存或UI响应。解析完整JSON词表的时间与内存需要在后续共享服务和真机阶段评估，不能在每次聊天时重复初始化。
