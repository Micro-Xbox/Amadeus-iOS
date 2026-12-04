# Amadeus RAG 首版实施方案

日期：2026-10-24。当前已完成独立Python环境、385片段embedding、本地Flat精确索引与命令行召回测试，见[当前实现和启动](embedding-v1/README.md)及[测试报告](embedding-v1/EVALUATION.md)。第一条译法改为“机关”。纯向量召回不足后增加轻量BM25混合检索，并按用户反馈补充网名／外号关联对白和8项独立设定释义。未接入App或聊天生成模型；下文保留整体实施方案，实际接口和完成状态以上述文档为准。

依据：既有架构评估、分类审核结果、review-v1 字段契约与最新角色边界。实际现状为 2,002 条原始发言、52 个候选场景、421 条事实／风格候选，其中 18 条隔离、2 条按用户反馈排除检索；另有5组外号、1个网名、4组用语、1项核心性格及8项设定释义。新候选在机器文件中仍为 pending，未作正式发布批准。用户授权的本地开发分块与检索评测已经执行。

## 1. 首版选择

结构化语料 → 按事实与完整交流分块 → multilingual-e5-small 编码 → 本地 float32 向量文件与 JSONL 元数据 → 先过滤用途和范围，再精确计算相似度 → 组装当轮角色参考。

本篇已审核的跨世界线经历与认知可同时进入整合人格的档案检索；各条仍保留历史阶段与世界线范围，不能拼成一段连续人生。询问某个历史时点时，按该场景当时的知情状态解释。外部结局资料与亲历资料分开使用。

事实和对白是两个逻辑检索集合，分别排序和限额。稳定人格、核心性格、昵称对照与网络用语定义采用小型配置／精确词条查找，不依赖每轮向量召回。

## 2. Python 环境与依赖

本机当前为 macOS ARM64，默认 Python 3.15.0。2026-10-24 查询 PyPI 元数据时，PyTorch 最新 macOS ARM64 wheel 包覆盖 Python 3.10–3.14，未见 3.15。建议建立 Python 3.12 隔离环境，避免改动应用或系统环境。

| 包 | 候选版本（当日 PyPI） | 本项目职责 |
| --- | --- | --- |
| sentence-transformers | 6.2.0 | 加载 embedding 模型，批量编码文本 |
| transformers | 5.20.2 | 使用模型配套 tokenizer 计算真实 token 数 |
| torch | 2.14.1 | 在本机运行模型的计算后端 |
| numpy | 2.5.4 | 保存／读取向量、计算点积和排序 |

上述组合现已安装，pip check、导入、Torch／NumPy互操作与中英文分词检查通过，完整版本保存在requirements.lock.txt。模型加载、中英文编码、池化对照和385条文档编码现已执行；具体召回结果与限制见测试报告。模型卡中的 sentence-transformers 2.2.2 是旧示例，不直接与当前工具链混装。

准备命令（需先具备 Python 3.12）：

```sh
python3.12 -m venv Amadeus_RAG/.venv
Amadeus_RAG/.venv/bin/python -m pip install --upgrade pip
Amadeus_RAG/.venv/bin/python -m pip install sentence-transformers==6.2.0 transformers==5.20.2 torch==2.14.1 numpy==2.5.4
Amadeus_RAG/.venv/bin/python -m pip check
```

本轮已先用pip freeze保存安装版本，方便复现分块环境；后续模型加载及编码检查若需要调整依赖，再更新锁文件并重跑相关检查。json、hashlib、pathlib、argparse、sqlite3 等使用 Python 标准库。首版不用 LangChain、LlamaIndex、云端 chunking 服务或独立向量数据库。需要 ONNX 部署时，再增加导出和运行依赖。

## 3. 阶段 A：导出开发集与正式允许集

新增一个小型构建清单，明确哪些记录用于开发评测，哪些允许进入正式资源包，以及每条允许的用途。保留现有 review-v1 数据，不通过修改全部 pending 标记来绕过审核。

- 开发集可以包含标注未最终确认的候选，以检查分块形状与召回情况；必须带 pending 标签，评测结果不等于生产批准。
- 正式资源仅包含明确允许的记录；quarantine、空发言、未知归属和已删除的 sg-fact-b-0119 不进入可用知识。
- 分类与证据等级分别保留；社区梗概可以按确认的外部剧情用途使用，不能自动成为第一人称经历。
- 世界线未知不解释成所有世界线通用。未知范围的记录可以留在待处理集合，或明确限制为资料用途，不自动开放为自身记忆。
- 外号及网络用语使用不同字段：“助手”属于外号；“傲娇乙”属于网络调侃用语；傲娇属于核心性格。

产物：构建清单、允许／排除／待处理记录列表及计数。清单决定后续构建范围，不重新抓取或更换上游版本。

## 4. 阶段 B：本地 structure-aware chunking

Chunking 在这里是“按语义结构切出检索片段”，不是调用生成模型改写语料。拟定本地 Python API：

```python
def build_chunks(records, turns, tokenizer):
    # 返回候选片段与无法可靠处理的问题列表
    return chunks, issues


def render_passage(chunk):
    # 固定渲染：场景／范围简述 + 事实或带说话人的对白
    return text


def count_tokens(text, tokenizer):
    return len(tokenizer(text, add_special_tokens=True, truncation=False)["input_ids"])
```

这三个函数由项目脚本实现。调用第三方的实际 API 是 transformers.AutoTokenizer.from_pretrained；长度统计使用与 embedding 完全相同 revision 的 tokenizer，不能拿字符数或另一种模型的分词器代替。

分块顺序：先区分允许用途、世界线／路线与知情阶段，再进入场景，最后按完整问答或交流组合。不能跨范围拼接。长度目标以最终编码文本计算，包括 passage 前缀、标题、说话人、辅助摘要和特殊 token。

| 内容 | 起始目标 | 处理方式 |
| --- | --- | --- |
| 事实 | 50–150 tokens | 一项事实，保留知情方式和适用范围；短事实不凑长度 |
| 对白示例 | 150–350 tokens | 保留触发语、红莉栖回应及必要前后文 |
| 外部剧情 | 200–400 tokens | 一个事件／分支片段，保持 external_lore 属性 |

工程起点可设总输入预算 480 tokens，模型硬上限 512。参数要经过真实长度统计与召回评测再调整，不是已经验证的最佳值。长场景按完整交流拆分，必要时只重叠一个完整发言；不使用固定百分比重叠。

单条超长发言若可靠边界不足，输出 oversize_pending，不让模型静默截掉结尾。说话人疑似混杂的长段也先进入待处理清单，不能凭空补上轮次。事实的中文释义与英文证据分别保存，按预算选取来源明确的支持文本，不将生成翻译当原作台词。

每条 chunk 至少带：稳定 ID、父记录 ID、source_refs、turn_ids、collection、文本、token_count、scope、known_via、allowed_uses、review_status、response_rule_ids。删除或调整片段时保留父来源映射，不复用已删除的稳定 ID。

产物：开发 chunks.jsonl、分块前后对照、长度统计、溢出／归属疑点清单。先检查这些结果，再全量编码。

## 5. 阶段 C：embedding 编码

基线模型固定为 intfloat/multilingual-e5-small。2026-10-24 查询得到的候选模型 revision 为 614241f622f53c4eeff9890bdc4f31cfecc418b3；实际下载前核对并记录文件校验值。

模型契约：384 维；最大输入 512 tokens；查询用 query: 前缀，资料用 passage: 前缀，中文也遵守；池化与模型配置一致，输出做 L2 归一化。首版用 CPU float32 作可复现基线，批量大小从 16 或 32 起步。MPS 加速之后再比较结果，不预先承诺速度或质量。

拟采用以下真实 API（示意，非本轮执行）：

```python
from sentence_transformers import SentenceTransformer
from transformers import AutoTokenizer

model_id = "intfloat/multilingual-e5-small"
revision = "614241f622f53c4eeff9890bdc4f31cfecc418b3"
tokenizer = AutoTokenizer.from_pretrained(model_id, revision=revision)
model = SentenceTransformer(model_id, revision=revision, device="cpu")

# texts 已统一渲染并通过包含前缀与特殊token的长度检查。
passages = ["passage: " + text for text in texts]
vectors = model.encode(passages, batch_size=32, normalize_embeddings=True,
                       convert_to_numpy=True, precision="float32")
query_vector = model.encode(["query: " + question], normalize_embeddings=True,
                            convert_to_numpy=True, precision="float32")[0]
```

前缀只能加一次。构建器显式管理前缀，不依赖 encode_query / encode_document 自动替模型选择前缀。加载后核对 max_seq_length、池化配置和向量维度；以官方 attention-mask mean pooling 方法抽查小批结果，确认封装没有改变编码契约。

文档向量离线预计算；聊天时只编码用户当前问题及必要的简短指代上下文。不重复编码全库。中文摘要、别名与英文证据可共同帮助检索，但所有新增中文解释保留出处与审核标记。

更换模型、tokenizer、渲染规则或编码流程后重新构建文档向量，并更新资源版本。Qwen3-Embedding-0.6B 等只在基线明确漏召回时作为独立对照试验，首版先不同时引入多套模型。

## 6. 阶段 D：建立本地向量资源与索引

本项目当前的“向量库”可以由几个本地文件组成：

```text
bundle/
  manifest.json        模型与tokenizer版本、编码规则、数量／维度、校验值
  chunks.jsonl         文本、来源、用途、范围、vector_row
  vectors.f32          小端float32，形状N×384，逐行对应vector_row
  persona.json         允许的稳定性格、外号和网络用语配置
  response_rules.json  已确认的回答边界
```

建立过程：

1. 将允许的 chunks 按稳定顺序排列，为每条分配 vector_row。
2. 按该顺序批量编码，检查没有 NaN／Inf、维度正确、向量范数接近 1。
3. 用 NumPy 保存小端 float32 数组；同步保存包含 vector_row 的 JSONL。
4. manifest 写入 N、384、dtype、字节序、来源版本、模型 revision、编码参数、文件哈希与有序 chunk ID 的校验值。
5. 校验二进制大小恰为 N×384×4 字节，逐条确认 ID／向量行一致；在临时目录完成后整体发布资源包，避免半新半旧文件混用。
6. 加载时先验 manifest，再以 numpy.memmap 读取向量；元数据用于过滤，合格行参与点积排序。

首版索引是 Flat 精确扫描：每个合格向量都参与数值比较，不需要训练或建立 HNSW 图。它不意味着让聊天模型阅读全库。归一化后，点积即余弦相似度：

```python
# allowed_rows已按审核状态、用途和范围过滤。
scores = vectors[allowed_rows] @ query_vector
# 再分别对facts、dialogue_examples选取满足相关性条件的结果。
```

必须先确定候选范围，再排名；不能从全库取很少的 top-k 后才过滤，否则可能漏掉真正合格的相关资料。候选为空或相关性不足时允许返回空结果。

1,000条384维float32向量约1.54 MB，仅指向量数组，不包括模型、文本和运行内存；实际N要等分块后才知道，不能将411条事实直接视为最终向量数。

SQLite 可在需要更方便的元数据查询时加入，使用标准库 sqlite3；它负责文本与过滤条件，并不自动提供向量相似度索引。当前无须安装 SQLite 向量扩展。

FAISS 的 IndexFlatIP(384) 可作为后续桌面侧对照，接口为 add / search，但不会自动理解本项目的角色范围。只有候选规模和实测延迟确有需求时，再决定是否引入 faiss-cpu 或近似索引；当前不部署独立向量数据库服务。

## 7. 阶段 E：检索、上下文与角色回答

中文问题 → 识别明确的别名及必要指代 → 按人格整合规则和问题场景选择允许范围 → 编码query → 两个集合分别检索 → 相关性筛选与去重 → 组装参考区 → 调用聊天模型。

初始调试可观察事实top-4、对白top-2，但这是待调参数；不设置未经本语料校准的相似度阈值。普通闲聊和无关问题应允许零召回。查询更长并不意味着更好，不把整段聊天历史机械塞给embedding。

参考区分别标示：自身经历、听说得知、阶段判断、模糊记忆、外部剧情、表达示例。外部结局所带 vn_branch_disclosure 规则随检索结果一同注入；回答检查确认出现用户指定声明，再允许人格评价。该要求不能只靠“可能召回一条规则”实现。

对白示例用于语气参考，其剧情细节也受相同过滤约束。原作亲密关系对象为冈部，不转移到真实用户。“傲娇乙”按桥田相关交流／网络调侃词解释，不能当作固定称呼或据此补写缺失日文。

切换人格配置或改变允许集时，更新检索缓存；从不适用资料生成的旧摘要与会话记忆不能通过缓存重新流入自身记忆。

生成模型与embedding模型职责不同：前者写回答，后者计算检索向量。首轮可以先输出检索证据及待注入上下文，在检索合格后再接聊天模型，不将构建工具绑定到特定聊天服务。

## 8. 阶段 F：验收与移动端

先建立约40–60道中文题，划分调试题与保留题。覆盖中文改写检索英文、昵称、助手与傲娇用语、后期D-Mail知情、SG模糊记忆、原作亲密关系、不同分支冲突、普通闲聊和无关问题。

分别记录预期证据是否召回、无关资料是否混入、范围违规、是否误认亲历、分支声明是否满足、回答是否虚构与用户的共同经历，以及查询编码／向量扫描各自耗时。原文溯源、零截断、隔离记录不进入允许集属于构建硬检查；模型回答的正确性还要人工看。

移动端阶段再决定查询编码走服务还是完全离线。离线可评估ONNX导出并以ONNX Runtime运行；Python的sentence-transformers环境不直接放进手机。Android可用onnxruntime-android，iOS可用官方C/C++或Objective-C包，Swift侧接入对应桥接API。tokenizer、池化与归一化必须与构建端一致。

ONNX／量化后先检查同一输入向量和排名的变化，再测真机内存、模型加载和延迟；仅模型名称相同或维度相同不足以证明兼容。iOS／Android共用语料资源与契约，各自接入运行时，生成模型是否离线是另一项独立选择。

## 9. 实际开发顺序与交付物

1. 准备Python3.12环境，验证并锁定依赖、模型与tokenizer版本；不改已有App代码。
2. 建立构建清单、统一文本渲染和token计数；实现build_chunks，交付候选分块对照及待处理项。
3. 确认片段上下文完整后，批量embedding并导出可校验bundle。
4. 实现命令行检索，输出命中的chunk ID、范围、证据、得分及回答规则；建立中文评测题。
5. 检索基线合格后接角色回答，验证声明、记忆归因与中文口吻。
6. 再做ONNX／真机接入和必要优化；是否引入SQLite或其他索引由实测决定。

现有411条候选仍保留真实审核状态。首个实施里程碑是可复现环境与候选chunks，不是一次性宣布移动端RAG完成。

## 官方参考

- [Sentence Transformers 安装](https://sbert.net/docs/installation.html)；[SentenceTransformer API](https://sbert.net/docs/package_reference/sentence_transformer/model.html)。
- [E5官方模型卡](https://huggingface.co/intfloat/multilingual-e5-small)；[模型revision元数据](https://huggingface.co/api/models/intfloat/multilingual-e5-small)。
- [Transformers tokenizer API](https://huggingface.co/docs/transformers/main_classes/tokenizer)。
- PyPI当日元数据：[sentence-transformers](https://pypi.org/pypi/sentence-transformers/json)、[transformers](https://pypi.org/pypi/transformers/json)、[torch](https://pypi.org/pypi/torch/json)、[numpy](https://pypi.org/pypi/numpy/json)。
- [FAISS索引选择](https://github.com/facebookresearch/faiss/wiki/Guidelines-to-choose-an-index)。
- [ONNX Runtime移动部署](https://onnxruntime.ai/docs/tutorials/mobile/)。
