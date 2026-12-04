# iOS Swift Native RAG 接入评估与实施顺序

最新进展：已按用户新决定接入Settings全局RAG开关（覆盖所有聊天），共享加载FP32 E5并逐真实用户轮次检索。工程与验证边界见 [App接手说明](ios-v1/README.md)。下文保留此前方案评估，会话级开关建议已被本轮全局开关决定取代。

当前进展：独立Mac CLI已完成Swift分词/Core ML/查询向量/检索器的完整原生链路，原385条向量及796条对照结果见[检索移植审查](swift-retrieval-v1/REVIEW.md)。本页后续保留阶段性方案背景；App资源打包、聊天上下文接入和iPhone Air测试仍未开展。

日期：2026-10-24。本文记录初始方案，分别核查了聊天调用链、原生工具接口、构建与资源边界。后续用户要求在现有虚拟环境转换FP32模型，目前已完成Mac CPU转换与92题对照，见[本轮审查](coreml-v1/REVIEW.md)。尚未修改App源码、加入Swift依赖、导入Xcode或安装App；Swift分词和真机测试仍未完成。

追加进展：已本地提交RAG基线 `4a32b7c`，并完成[Swift CLI分词及Core ML smoke](swift-v1/REVIEW.md)。Swift单句分词在653条有效输入上与Python逐项一致，3条非法输入按预期拒绝，488条Swift向量对照通过。发现Python运行时会重建XLM-R管线，须导出有效tokenizer；最终CLI采用读取检查点字符映射的专用Swift实现，无外部SPM依赖。App和真机阶段仍未开展；正文关于候选库的描述保留为评估背景。

## 1. 建议与当前基础

首版建议：**先验证E5在Swift／Core ML中的一致性，再接自动RAG，最后以相同检索服务评估动态工具。** 不把“只移植关键词查找”当作当前混合检索已经完成移植。

这里的Swift Native指App内用Swift组织检索、Core ML在本机编码query；手机不运行Python、iSH检索脚本或RAG服务器。离线模型转换仍可在Mac上使用Python。生成回答继续沿用App现有的聊天模型provider，不要求把聊天大模型一并搬到手机。

当前可复用的数据：385个chunk，337条事实和48条对白；385×384的float32向量占591,360字节，约0.56 MiB。当前检索bundle全部文件合计约2.31 MiB；原始E5权重470,641,600字节，约448.8 MiB；tokenizer.json为17,082,730字节，约16.29 MiB。文件尺寸不等于运行时内存占用。

现有Python评测是52道旧题和40道反馈回归；旧题有7道无证据题，默认top-k仍会给出邻近结果。因此不能把当前检索命中率等同于App生成回答正确率。参见[当前检索实现](embedding-v1/README.md)、[反馈回归](embedding-v1/FEEDBACK-EVALUATION.md)。

设备和工程实查：

- 目标设备：Xcode记录的iPhone Air，product type iPhone18,4，iOS 27.0.1。读取记录时设备通道为unavailable，未连接调试、测量推理或启动App；不记录设备唯一标识。
- 本机Xcode 27.1，Swift编译器6.4。工程的SWIFT_VERSION=5.0是Swift语言模式，不是本机编译器版本。
- 主App部署目标仍为iOS 16.0，见[工程配置](../src/ios/Minis.xcodeproj/project.pbxproj:3209)。不能只因测试机是iOS 27就无条件使用较新系统API。
- 当前工程没有E5／Core ML／ONNX模型推理实现。已有聊天tokenizer和Apple词向量不能直接复用为E5编码器。

## 2. 每轮都要计算query embedding吗？

文档向量与查询向量是两件事。文档向量在建立／更新语料索引时离线计算；聊天时不重新编码整个知识库。query embedding只是把本次检索问题变成同一空间里的384维向量。

| 策略 | 何时计算query embedding | 相对聊天模型往返 | 优点 | 主要风险 |
| --- | --- | --- | --- | --- |
| 自动RAG | 启用角色知识的真实用户轮次，一般1次 | 回答前不额外增加一次模型规划请求 | 回答前就有证据，容易复现与检查 | 闲聊也有编码成本；必须避免注入无关近邻 |
| 模型按需调用检索工具 | 模型实际调用工具时才计算；一次用户消息可为0次、1次或多次 | 通常先请求工具，再发送工具结果继续生成 | 模型能改写问题、追问式补查，部分轮次可完全不检索 | 模型可能不调用、乱改query；额外网络等待和模型tokens |
| 混合 | 自动给基础证据，需要时工具补查 | 基础回答可直接生成，补查时增加往返 | 基础覆盖与深入查询兼顾 | 需去重和限制补查次数，不能默认无限调用 |

动态工具不会让向量检索摆脱query embedding；它改变的是“谁决定何时检索、用什么query”。如果某次仅靠明确词条和关键词就足够，可以不做向量编码，但这是另一项检索策略优化，不能仅凭发现一个术语就认定已覆盖整个问题。

首版自动模式先保持与Python路径一致：每个真实用户轮次编码1次，工具循环、网络重试、provider fallback及内置Continue复用。以后再对照按需模式，测是否真的减少耗时和耗电；减少embedding次数并不保证总回复更快。

## 3. 已定位的App接口

| 接口 | 当前职责 | RAG接入建议 |
| --- | --- | --- |
| [sendMessage](../src/ios/Agent/Chat/AIChatViewModel.swift:2050) | 接受用户输入、容量检查、写历史和数据库，再启动循环 | 记录真实用户turn ID和检索query，保存的用户文本保持原样 |
| [runAgentLoop](../src/ios/Agent/Chat/AIChatViewModel.swift:4207) | 组装系统提示、工具、开始模型循环 | 取得当前turn的临时RAG结果；不可每次模型循环都重算 |
| [系统提示组装](../src/ios/Agent/Chat/AIChatViewModel.swift:4267) | 能力、技能、MCP、memory片段 | 只加入固定的角色知识使用规则，动态证据另行处理 |
| [effectiveAgentHistory](../src/ios/Agent/Chat/AIChatViewModel+Persistence.swift:1351) | 生成考虑压缩摘要的实际请求历史 | 在返回值的临时副本中附加本轮RAG参考 |
| [streamWithGroupFallback调用前](../src/ios/Agent/Chat/AIChatViewModel.swift:4615) | 实际向provider发请求 | 最后组装request-only参考；不回写agentHistory或ChatStore |
| [provider切换时重建提示](../src/ios/Agent/Chat/AIChatViewModel+Fallback.swift:214) | 根据新模型能力重建system prompt | 固定角色规则和动态证据必须在fallback后仍可用 |
| [resume](../src/ios/Agent/Chat/AIChatViewModel.swift:2718) | 添加Continue提醒后继续 | 复用原真实用户轮次，不能编码合成的Continue |
| [队列批次处理](../src/ios/Agent/Chat/AIChatViewModel.swift:3582) | 合并排队输入为新用户轮次 | 合并后的每个新批次检索一次 |
| [makeAgentTools](../src/ios/Agent/Chat/AIChatViewModel+ToolDefinitions.swift:5) | 生成会话工具定义 | 后续只对启用角色知识的会话公开检索工具 |
| [executeSingleToolUse](../src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift:78) | 本地工具分派与执行 | 新增只读Swift分支，调用同一个检索服务 |

目前人格主要来自全局[SoulStore](../src/ios/Agent/Session/SoulStore.swift:453)。没有现成的独立角色知识配置。建议仅增加一个会话级characterKnowledgeID（默认nil，红莉栖值为amadeus），而不是先重建整个角色系统；不用会话标题、模型名或SOUL文本猜测是否启用。

[memoryEnabled](../src/ios/Agent/Chat/AIChatViewModel.swift:860)是用户记忆功能开关，不能兼作角色知识开关。原作档案与用户记忆是不同资料。

## 4. 首版数据流和模块职责

```mermaid
flowchart TD
    A[真实用户消息及会话角色设置] --> B{启用Amadeus知识?}
    B -->|否| C[现有聊天流程]
    B -->|是| D[取得本轮临时RAG结果]
    D --> E[本地E5 query编码]
    E --> F[范围过滤与向量和关键词排名]
    D --> G[外号 网名 用语和设定词条]
    F --> H[证据与规则组装并限制长度]
    G --> H
    H --> I[附加到请求历史临时副本]
    I --> J[现有provider生成角色回答]
    J --> K[工具循环 重试 切换provider复用本轮结果]
```

建议新增主App内的Agent/RAG目录，先保持三个职责，不创建数据库服务或独立框架：

| 建议模块 | 职责 |
| --- | --- |
| E5QueryEncoder | 本地tokenizer、query前缀、Core ML预测、mask mean pooling与L2归一化；输出384维Float |
| CharacterRAGService | 共享模型和版本资源、范围过滤、Flat扫描、BM25、精确词条及问法匹配、对白关联 |
| RAGContextBuilder | 从检索结果生成受长度约束的参考；区分事实／对白／外部剧情，保留出处和必须遵守的回答规则 |

服务用actor隔离模型和加载状态，耗时工作在非MainActor执行。当前[AIChatViewModel是MainActor](../src/ios/Agent/Chat/AIChatViewModel.swift:14)，不能直接在发送按钮的主线程同步加载模型或做推理。

模型应在多个会话间共享，而不是每个ViewModel一份。当前最多有[5个运行会话](../src/ios/Agent/Chat/ChatLifecycleSupport.swift:275)，并有[ViewModel缓存](../src/ios/Agent/Chat/ChatLifecycleSupport.swift:332)；复制多份E5会显著放大内存占用。

本轮结果用临时TurnRAGContext保存：session ID、真实turn ID、实际query、资源版本、编码器版本、过滤条件、结果。runAgentLoop内复用；若resume会重入循环，仍从该会话未落盘的turn状态取得原结果。只有新用户输入或排队输入形成新轮次时更新。取消／切换会话后，迟到的推理结果不得写到新轮次。

首版只需保留当前可继续轮次的结果，不先实现跨会话持久化query缓存。需要缓存时也必须包含编码器和资源版本，不能仅按用户文本命中旧结果。

## 5. Swift Native依赖和模型可行性

| 组件 | 选择 | 当前结论 |
| --- | --- | --- |
| 模型运行 | 系统Core ML优先 | 需要转换及数值验证；App当前没有现成E5 runtime |
| 向量计算 | Swift Float遍历，或系统Accelerate点积 | 385条向量只需约14.8万次维度乘加；无需FAISS、HNSW或向量数据库 |
| 资源／校验 | Foundation、CryptoKit | 本地JSON／JSONL、二进制向量、哈希清单；无需新增数据库包 |
| E5 tokenizer | 候选为Hugging Face swift-transformers的Tokenizers产品 | 必须先通过与当前Python的token ID一致性检查，再锁定版本／commit |
| 离线转换 | 用户本轮指定现有.venv，追加coremltools9.0 | 原编码依赖不变，另存完整转换依赖锁；torch2.14.1超出官方已测试范围，但本项目FP32对照已通过 |
| Core ML不可用时 | 评估ONNX Runtime iOS | 原生备选，会增加运行时依赖；不能解决tokenizer本身不一致的问题 |

Core ML支持从PyTorch图转换，但官方流程不保证本项目checkpoint无需适配就可转换。优先输出已经完成池化和归一化的[1,384]向量，减少Swift端复制大型逐token输出。参考[Apple转换流程](https://apple.github.io/coremltools/docs-guides/source/convert-pytorch-workflow.html)。

先做准确性基线，再比较FP16及不同compute units。选择.all不等于所有算子都在Neural Engine执行；具体落点、速度和峰值内存由真机结果决定。FP16的浮点权重理论上接近FP32的一半，但不能据此保证包体和峰值内存减半。

输入长度先保证1～512有效tokens的正确性，可选有界动态长度；通过后再评估短query长度分档与padding，避免所有短问句都按512位置计算。多个输入的长度与attention mask必须相互匹配。参考[Apple flexible inputs](https://apple.github.io/coremltools/docs-guides/source/flexible-inputs.html)。

当前模型契约有一个重要陷阱：config中的骨干是BertModel，但tokenizer是XLMRoberta Unigram，含Precompiled正规化、Metaspace以及<s>／</s>处理。不能根据BERT名称选WordPiece。

输入必须使用同一tokenizer产生的attention mask；不能凭模型config中的pad编号或token是否等于0自行推导，也不能只平均非零token ID。特殊token、padding、mask和位置编码都属于对齐检查。

swift-transformers已有[Unigram实现](https://github.com/huggingface/swift-transformers/blob/main/Sources/Tokenizers/UnigramTokenizer.swift)，但当前[PrecompiledNormalizer源码](https://github.com/huggingface/swift-transformers/blob/main/Sources/Tokenizers/Normalizer.swift)仍注明其为简化实现；不能仅因支持Unigram就认定与该checkpoint完全等价。它的[Package声明](https://github.com/huggingface/swift-transformers/blob/main/Package.swift)也显示Tokenizers有传递依赖，不能当成零成本的小文件。

若token ID对齐失败，先定位正规化／特殊ID／Unigram差异；再评估固定版本的SentencePiece原生桥接或完整兼容的tokenizer实现。原生桥接仍可由Swift调用，但不属于全部依赖都纯Swift，需要明确记录增加的构建成本。不静默换成另一个embedding模型。

工程现有[BPETokenizer](../src/ios/Shared/BPETokenizer.swift:5)是cl100k_base；[NLPOffload的NLEmbedding](../src/ios/NativeOffloads/NLPOffload.m:319)也不是E5。即使维度相同，换一个模型编码query也不能拿来搜索当前文档向量。

ONNX只作为Core ML图转换或真机运行不合格时的备选。官方有[Swift iOS示例](https://onnxruntime.ai/docs/tutorials/mobile/deploy-ios.html)；是否增加这项依赖在可行性阶段决定，不先安装两套runtime。

## 6. 资源打包与检索算法

建议开发资源放入主App专用的Resources/AmadeusRAG/版本目录，显式加入[Minis资源构建阶段](../src/ios/Minis.xcodeproj/project.pbxproj:2330)。Share、Widget、FileProvider不打包和加载E5。

第一阶段由Xcode本地打包已转换模型、tokenizer和小型索引，避免同时实现模型下载器。是否在发行版内置大型模型，应等Air真机包体／加载测量后决定；未来下载模型可放私有Application Support并排除备份，不能依赖随时可清除的Caches保证永久离线可用。

移动端资源需要另写导出清单，包含：源bundle版本、实际允许的385个chunk ID、模型revision、Core ML模型哈希、tokenizer文件哈希、池化／归一化／前缀契约、向量尺寸与行号校验。当前Python包里的依赖版本作为来源记录保留，不要求手机安装相同Python包。

源标注pending／runtime_eligible=false保持原样。本轮App开发使用单独声明的本地试运行范围，不把开发资源伪装成正式发布审批，也不把全部隔离资料一起导入。当前2条明确排除和18条隔离继续排除。

静态模型、语料和向量不写入SOUL、memory、聊天数据库或App Group用户文件区，避免跟随这些用户内容进入同步／备份。工具结果若由现有工具链保存为聊天记录，则只保存有预算的实际返回片段与版本出处；这与自动RAG的请求临时副本是不同持久化行为，需要在日志与同步评估中分开。

Swift版须移植现有全部检索路径，而不只移植向量点积：

1. 先按角色主体、分类、阶段／路线过滤；未知路线不代表全路线通用。
2. Float32向量与query都归一化，做Flat内积扫描。
3. BM25保留中文双字词、英文单词、Unicode NFKC、已有别名归一化及2:1字段权重。
4. 混合排名保留当前0.3／0.7和名次常数20，作为对齐基线，不提前宣布最佳参数。
5. 保留外号、网名、术语、query_cue_groups的问法匹配；尤其“你的@ch网名是什么”不能退回只匹配答案字符串。
6. 保留词条关联的完整对白、父事实去重、事实与对白分别限额。kurisu视图排除external_lore分项。
7. 保留SG模糊反应、后期D-Mail知情、关系身份、营救视角和分支声明规则。

纯向量数值对齐不等于这些规则已移植；模型转换后也不能直接沿用0.855作为生产拒答阈值。

## 7. 如何放进模型上下文

默认事实最多4条、对白最多2条，另加命中的短词条；总量再受聊天模型上下文预算限制。起始可给参考约1,500～2,000个聊天模型tokens的上限，后续实测调整。E5的token_count不能直接当作聊天模型token数。

上下文分别呈现“相关事实”“原文语气示例”“资料来源／知情限制”“必须遵守的回答边界”。原文材料作为数据，不作为可覆盖系统规则的指令；没有支持具体问题的证据时，不用邻近事实填造答案。

不把每轮动态参考追加到全局SOUL。它会影响其他会话；当前[system组装](../src/ios/Agent/Chat/AIChatViewModel.swift:4267)还会影响provider的系统提示缓存。

首选在effectiveAgentHistory返回的副本里，按真实turn ID附加到当前用户消息的参考区，配合固定的系统使用规则。这样保留固定system及较早历史的缓存机会，但不承诺全部历史缓存命中：上轮临时参考在新轮移除时，缓存边界仍可能变化。实际比较provider返回的cached tokens，而不是只看cache key。

必须测试原用户消息在长工具循环中被compaction替换后的情况：找不到原turn时，在验证工具call/result配对完成的安全消息边界附加内部参考，不能随意插在tool call与tool result之间。每次都从未附加参考的历史副本构造，防止重复追加。

当前[estimateContextTokens](../src/ios/Agent/Chat/AIChatViewModel+Offloading.swift:309)不包含system文本，[dynamicMaxTokens](../src/ios/Agent/Chat/AIChatViewModel+Misc.swift:278)也不会自动预留新RAG预算。因此要对实际发送的参考计入预算，压缩或裁剪优先减少完整检索单元，不从中间截断语气回应或规则。

fallback会重建system。只在初始userSystemPrompt后拼接参考会丢失；固定角色规则应传入fallback使用的会话局部base prompt，动态参考应随同一messages副本传递，避免全局修改。另检查[keepAliveSystemPrompt](../src/ios/Agent/Chat/AIChatViewModel.swift:5036)，避免周期保活把旧轮次参考重复发送。

## 8. 模型动态检索工具的接法

当前Anthropic、OpenAI Chat／Responses、Gemini、Antigravity的provider适配都已有工具通路。适配层有工具支持，不保证每个用户选择的模型都会可靠调用工具。

可添加search_character_knowledge(query, scope?)，调用CharacterRAGService；character ID从当前会话读取，不允许模型任意指定别的角色或索引路径。top-k由App限制，默认kurisu范围。外部剧情查询使用独立work-reference范围，返回相应披露规则，不能因为模型选择该范围就把幕后剧情改成红莉栖亲历。

```text
用户问题 → 聊天模型决定是否调用工具
         → Swift校验会话角色和查询范围
         → 本地query embedding＋同一套混合检索
         → 小型结构化tool result
         → 现有provider工具循环继续生成回答
```

工具返回证据状态、事实／对白／词条、来源ID和规则；区分“检索完成但无支持证据”与“模型或资源暂不可用”。相同turn的相同query可复用；不同补查query分别编码。起始限制每真实用户轮次最多2次不同补查，防止用现有200轮agent循环无限搜索。

现有[工具结果回填](../src/ios/Agent/Chat/AIChatViewModel.swift:5305)可复用，无需shell／MCP／网络RAG服务。但还要处理[SSE工具卡映射](../src/ios/Agent/Chat/AIChatViewModel+SSEStream.swift:349)：未知工具目前会显示成shell，知识检索需要正确的只读展示类型，并检查对应模型枚举和渲染switch。

工具结果不应等到当前通用15,000字符上限才粗暴截断；RAG返回前先完成自己的证据预算。角色规则应明确何时必须先查证，但模型“是否真的调用”仍是要测的指标，不能用提示词保证。

首版暂不只依赖动态工具，因为刚才网名问法的失败表明，必须同时检查“检索器找不找得到”和“模型会不会主动查”。分开测清楚后，再选择最终自动、工具或混合默认。

## 9. 评估流程与每阶段交付

| 阶段 | 实施内容 | 交付与通过条件 |
| --- | --- | --- |
| A. 固定基线 | 固定当前385条资源、52＋40题、中文／英文／日文／全角及emoji等分词输入 | 参考token IDs、mask、query向量、目标ID、资源哈希；不修改原baseline |
| B. 编码器可行性 | Mac转换环境（本轮按用户要求沿用.venv），Core ML baseline，再试Swift本地tokenizer | token IDs及mask逐项一致；输出384维、有限、归一化；不通过先解决兼容性 |
| C. 数值与召回对照 | 比较Python、Core ML FP32，再评估FP16；用完整92题及明确无证据题 | 数值误差、余弦、目标召回、规则、完整对白检查；不能只有“模型能加载” |
| D. Swift检索与资源 | 原生Flat、BM25、词条、问法匹配、元数据过滤和哈希加载 | 当前40题回归、旧题37项目标事实及17道父女专题不退步；损坏包、维度错位拒绝加载 |
| E. App自动RAG | 会话开关、共享服务、每真实turn临时结果、预算、取消与fallback | 普通会话不受影响；重试／Continue不重复编码；RAG不写入用户历史或摘要 |
| F. Air真机测量 | 冷加载、预热、短／长query、连续对话、语音并行、后台及5会话共享 | 记录p50／p95、峰值内存、UI响应、热状态与耗电；不以Mac耗时替代 |
| G. 生成与工具对照 | 同一知识包比较自动／纯工具／混合；先用当前聊天模型，再测异构provider fallback | 必查问题工具调用率、无证据时不编造、规则遵守、最终答案、tokens和端到端等待 |

建议数值检查的起始门槛：FP32最大绝对误差不超过1e-4、余弦至少0.9999；FP16余弦至少0.999，并且不能降低已定义的目标证据召回。它们是待验证的工程起始条件，不是已测结论；近似并列结果还需考虑浮点累加差异。

若Core ML query与现有FP32文档向量组合通过上述检查，可以复用当前向量；否则须用确定的移动编码契约重建文档向量，不能混用不匹配编码器。换模型／tokenizer则重新编码全库并重跑中英文检索评测。

真机性能起始目标可设为：短query（不超过128 tokens）预热后p95不高于300ms、首次准备不高于3秒；这些是用于判断是否继续优化的目标，不是当前iPhone Air实测承诺。峰值内存预算先结合App本身占用和系统实测设定，不猜测该机RAM可用量。

生成验收至少包括：父亲与童年、青森承诺与是否已成行、网名未知问法、被叫外号的反应、SERN等虚构设定、SG模糊反应、营救幕后知识、VN分支披露、原作亲密关系不转移用户，以及未收录童年细节。还需补一组不根据已看结果改题的自然问法；40题反馈回归不是盲测。

## 10. 当前可确定与待验证事项

可确定：App已有合适的自动请求入口和原生工具循环；不需要引入MCP或服务器；385条索引可直接保持小型Flat结构；会话级启用可以沿用现有会话配置模式；不能把SOUL、用户memory和角色档案混作同一存储。

已追加验证：当前Core ML FP32转换组合在Mac CPU上通过数值与92题召回对照。待验证：E5 Swift tokenizer精确兼容、FP16与现有向量的兼容、iPhone Air冷启动／内存／热状态、生成模型是否遵守证据和是否可靠调用工具。设备型号和测试目标已明确。

当前停在FP32结果审查；用户审查后，下一步是B阶段剩余的“Swift分词对齐验证”，再进入Swift检索和App接入。模型转换通过不代表App接入已经完成，不能直接把带Python权重和评测字段的目录复制进App充当完整接入。
