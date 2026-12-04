# Swift 原生检索器

审查入口：[完整链路与原向量核查](../swift-retrieval-v1/REVIEW.md)、[385条向量逐行表](../swift-retrieval-v1/VECTOR-ROWS.md)。独立Mac命令行已原生执行完整链路；后续已将同一源码接入Xcode和逐轮上下文，见[App接手说明](../ios-v1/README.md)。

## 实际链路与模块

```text
原始问题
   ↓ E5QueryEncoder（加载一次，供整个批次复用）
加一次query: → E5Tokenizer → Core ML FP32 → 384维归一化查询向量
   ↓ RAGRetriever
按主体 / 分类 / 路线 / 阶段筛选候选
   ├─ Accelerate点积扫描 → dense排名
   ├─ RAGLexical：中文双字词、英文词 → BM25排名
   └─ 两路名次融合 → 父事实去重 → 事实与对白分别限额
   ↓
外号 / 网名 / 网络用语 / 核心性格 / 设定词条
   → 适用范围过滤 → 词条关联的完整对白
   ↓
完整片段、原文来源、知情方式、回答规则 → JSONL
```

- [RAGResources.swift](Sources/E5Check/RAGResources.swift)：校验原不可变bundle，读取385条向量及元数据、词条、规则。不写入或重建原文档；`retrieval_eligible`使用已有本地授权，`runtime_eligible`等原审查状态保持原值。
- [RAGLexical.swift](Sources/E5Check/RAGLexical.swift)：移植Python关键词分词和BM25。它与E5模型分词器用途不同：E5处理语义向量；这里处理“青森”“@ch”等明确词语。保留NFKC、大小写折叠、既有中文别名，以及中文概述/英文证据2:1权重。
- [RAGRetriever.swift](Sources/E5Check/RAGRetriever.swift)：Flat是直接扫描小型向量表；RRF是按两个排名的名次融合。保留0.3/0.7、常数20、过滤先于排名、稳定同分顺序、父事实去重、facts/dialogue分别限额、精确词条、网名问法线索、关联对白及回答边界。385条不需要另装向量数据库。
- [E5QueryEncoder.swift](Sources/E5Check/E5QueryEncoder.swift)：检查当前模型/有效tokenizer的哈希与编码契约，用Swift调用Core ML CPU_ONLY。输入原始问题，自动加一次前缀；超过512 tokens拒绝。复用此前已核对的Swift分词器。
- [RetrievalCLI.swift](Sources/E5Check/RetrievalCLI.swift)：批量/单题入口、原生与显式参考向量两种测试路径、完整JSON输出及资源审计；原有`e5-check`分词检查入口继续可用。

原始事实、分类、来源引用和规则以原JSON保留。`exact_lookup`会返回词条的完整定义与证据，`response_rules`和`always_on_rules`分别返回命中规则与固定规则；没有把它们转换成角色生成回答。SG模糊记忆、后期D-Mail知情及VN分支声明仍由原规则提供。

## 本地运行

在 `Amadeus_RAG` 目录执行：

```sh
swift build --package-path swift-tools -c release

# 校验现有385条资源，不加载E5模型。
swift-tools/.build/release/e5-check retrieve --root . --audit-only

# 真正的原生链路：不需要Python进程，也不提供预先计算的query向量。
swift-tools/.build/release/e5-check retrieve --root . \
  --question '你的@ch网名是什么' --view kurisu --mode hybrid
```

默认`kurisu`视角、`hybrid`模式；单题可显式用`--view external`查原作外部剧情。此工具只返回证据和规则，外部剧情不自动成为角色亲历。

依赖本地现有的原向量bundle、FP32模型和此前导出的有效tokenizer。审计清单在`embedding-v1`、`coreml-v1`、`swift-v1`；模型大文件在`.cache`。最终Swift Package没有外部SPM依赖，使用Foundation、CryptoKit、CoreML、Accelerate系统框架。

## 重跑完整核查

```sh
# 只在需要重新生成冻结测试输入时运行；会覆盖本轮测试输入与Python参考。
.venv/bin/python scripts/prepare_native_retrieval.py

# 1. 提供完全相同的query向量，只检验Swift检索逻辑。
swift-tools/.build/release/e5-check retrieve --root . \
  --input swift-retrieval-v1/cases.jsonl \
  --output swift-retrieval-v1/swift-reference-results.jsonl \
  --reference-vectors --diagnostics

# 2. 每一条原文档向量独立扫描，核对行号与自相似结果。
swift-tools/.build/release/e5-check retrieve --root . \
  --input swift-retrieval-v1/self-vector-cases.jsonl \
  --output swift-retrieval-v1/swift-self-results.jsonl \
  --reference-vectors --diagnostics

# 3. 相同问题重新由Swift分词和Core ML编码，再由Swift检索。
swift-tools/.build/release/e5-check retrieve --root . \
  --input swift-retrieval-v1/cases.jsonl \
  --output swift-retrieval-v1/swift-live-results.jsonl --diagnostics

# 4. 独立验证资源/输入拒绝机制，再核对全部输出与Python基线。
.venv/bin/python scripts/check_native_retrieval.py
.venv/bin/python scripts/evaluate_native_retrieval.py
```

`--reference-vectors`只用于隔离检索器测试；默认原生模式会忽略输入中的参考向量，自行编码问题。`--diagnostics`额外输出全部385个dense/BM25分数及关键词，方便检查数值偏差；这些批量测试材料无需打包进App。

796条包含原92题的dense/hybrid双模式、385条概述查询、分类/55阶段/6路线、词条和边界。完整结果及逐题chunk比较在`swift-retrieval-v1`。损坏包测试在临时目录中操作副本，并再次确认原bundle所有文件哈希不变。

## 保留的数值边界与后续App工作

Float32点积在NumPy与Accelerate之间存在约1e-7的累加舍入差，BM25的Float32求和顺序也有微小偏差。正常排名本轮一致；将阈值刻意设在分数±1e-9处，可能改变是否入选。3个敏感探针的原结果单独列出；另有3个无累加误差的单位向量阈值控制均通过。没有引入epsilon或修改原有开发阈值来隐藏差异。

该实现目前服务于本机检索核查，资源加载器仍读取开发目录。App阶段应导出移动资源清单、共享一次加载的服务，安排后台初始化、取消和会话隔离，并为检索片段预留上下文预算；不应每轮重新解析词表或加载模型。本轮未做这些App改动，也未评估iPhone Air的内存、耗电和UI响应。
