# 已实现：环境与待审分块

后续进度：用户已授权并完成embedding与命令行召回，见[当前启动说明](embedding-v1/README.md)。下文记录分块阶段的实现和交付状态。

2026-10-24：Python虚拟环境、依赖、固定tokenizer及首版chunking已完成。尚未下载embedding模型权重，未生成向量、索引或接入App。

审查入口：[chunking-v1/README.md](chunking-v1/README.md)，建议先看[优先抽查](chunking-v1/PRIORITY-REVIEW.md)。

## 环境与依赖职责

项目环境位于`.venv/`，使用本机已有的uv管理的CPython 3.12.14（macOS ARM64），不改系统Python。已安装并锁定：

| 直接依赖 | 版本 | 当前／后续职责 |
| --- | --- | --- |
| sentence-transformers | 6.2.0 | 当前检查可导入；后续审核后加载模型并编码 |
| transformers | 5.20.2 | 当前用AutoTokenizer执行实际分词与长度计算 |
| torch | 2.14.1 | 当前验证基础张量与NumPy互操作；后续模型运行后端 |
| numpy | 2.5.4 | 当前检查可导入；后续向量保存与相似度计算 |

`requirements.txt`列出四个直接依赖；`requirements.lock.txt`是该环境pip freeze的完整解析版本，含41个运行包。它固定版本，不包含跨平台wheel哈希，也不声称其他系统已实测兼容。`environment.json`记录Python、架构、主要依赖、tokenizer版本和文件SHA256。

已执行pip check、四包导入、Torch→NumPy互操作和中英文分词检查。未执行SentenceTransformer模型加载或encode；这些检查不证明embedding或检索质量。

在项目根目录复现：

```sh
uv venv --python 3.12 --seed Amadeus_RAG/.venv
uv pip install --python Amadeus_RAG/.venv/bin/python -r Amadeus_RAG/requirements.lock.txt
Amadeus_RAG/.venv/bin/python -B Amadeus_RAG/scripts/prepare_environment.py
Amadeus_RAG/.venv/bin/python -B Amadeus_RAG/scripts/build_chunks.py
Amadeus_RAG/.venv/bin/python -B Amadeus_RAG/scripts/validate_chunks.py
Amadeus_RAG/.venv/bin/python -B -m unittest discover -s Amadeus_RAG/scripts -p 'test_chunking.py' -v
```

`uv venv`用于首次建立环境；已有环境可以直接使用，不必重建。环境和下载缓存已加入本目录.gitignore。离线重建chunk只需现有环境与缓存，不访问网络；prepare_environment首次下载需要网络。它只允许下载五个分词器／配置文件，不下载模型权重。

## 数据如何流动

```text
review-v1中的候选事实 + 原始发言 + 固定原文
        ↓ 原有validate_review核对哈希、行号、父子关系
记录分流：隔离排除 / 人格配置候选 / 证据待核 / 检索候选
        ↓ build_chunks
原子事实文本              带触发语和红莉栖回应的原文交流
        ↓ 同一tokenizer统计完整passage输入的长度
chunking-v1/chunks.jsonl + 中文审查页 + coverage/问题清单
        ↓ 用户审查（当前停在这里）
后续才是模型编码、向量资源与检索
```

原始发言仍全部保留在review-v1。分块不是把每条寒暄、未知标签和重复片段都机械投入向量库。coverage.json逐项记录411条候选标注和2,002条原始发言的去向；其中referenced_by_chunk_metadata表示被某片段证据引用，不能等同于全部原文都进入embedding_input。

人格来源的12条候选，以及5组外号、2组网络用语、1项核心性格保存在persona-config.candidates.json，后续可作小型配置／精确查找。“助手”仍是外号，“傲娇乙”仍是调侃用语，傲娇仍是核心性格。当前没有启用这些配置。

## 实际API与切分规则

本地脚本`scripts/build_chunks.py`提供：

```python
build_chunks(records, turns, tokenizer, source_lines)  # chunks, issues, decisions
render_passage(text)                                 # "passage: " + text
count_tokens(text, tokenizer)                        # 包含特殊token，不截断
```

真正调用的第三方API是：

```python
AutoTokenizer.from_pretrained(TOKENIZER_DIR, local_files_only=True,
                              trust_remote_code=False)
tokenizer(text, add_special_tokens=True, truncation=False, verbose=False)
```

tokenizer来自`intfloat/multilingual-e5-small`固定revision `614241f622f53c4eeff9890bdc4f31cfecc418b3`。使用本地已校验文件。480 tokens是构建预算；模型声明上限512。token指分词器拆出的文字单位，并非一个汉字或一个英文单词。

事实每项保持独立，编码文本由范围、中文判断、认知主体和知情方式构成。完整英文证据能一起放进480 tokens时一并编码；放不下则只编码中文标注，英文完整保存在source_evidence和审查页。这样既不把任意首句当作全部证据，也不让模型静默截断。后续提供给回答模型的证据长度是另一项预算，不能直接将全部metadata塞进提示词。

对白只从具有style_reference用途的原文标注产生，保留完整发言。以红莉栖回应收束的一组触发语／回应不可拆分；同一事实、连续引用内的交流可合并，目标350 tokens，上限480。不跨引用缺口、空发言、场景或事实去接话，不使用固定比例重叠。单个交流若整体超长，进入待处理清单。以红莉栖起句的片段明确标记供人工检查上下文；没有她回应的尾段不作她的语气示例。

跨空行续写等归属疑点会阻挡相关标注出块。实质隔离证据不经另一标注绕回。SG重逢的模糊反应已有用户明确确认，按既有sg_reunion_vague_memory规则受限保留；同源隔离记录本身仍排除，不扩展为完整α线记忆。

## chunks.jsonl主要字段

| 字段 | 含义 |
| --- | --- |
| id | 来源事实、用途、证据和编码文本的内容哈希；内容改变会得到新编号 |
| source_record_id / parent_id | 原候选事实编号／原场景或来源单元编号 |
| collection | facts或dialogue_examples；后续分别检索 |
| text / embedding_input | 正文／加一次passage前缀的完整编码输入 |
| token_count | 实际统计embedding_input的长度，含特殊token |
| annotation_source_refs | 原标注引用范围，不修改 |
| source_refs / turn_ids | 本片段保存的原文证据范围／完整发言编号；单行梗概可带char_start、char_end字符范围，避免夹带同段幕后信息；对白保留完整发言 |
| source_evidence | 完整英文证据；与原文逐条校验，不是生成翻译 |
| evidence_in_embedding_input | full：整段英文也在编码输入中；metadata_only：英文仅存证据字段 |
| scope / known_via | 叙事阶段、路线等适用范围／如何知情；不要求精确世界线变动率 |
| epistemic_subject_id / experience_subject_id | 谁持有该判断／谁亲历，防止把冈部知识自动给红莉栖 |
| allowed_uses / evidence_quality | 原有用途与证据等级，不因分块升级 |
| response_rule_ids | 分支声明、模糊记忆等回答边界，随片段保存 |
| review_status / runtime_eligible | pending／false，本批不产生生产批准 |

世界线未知保持未知，不能将其当作所有世界线都适用。社区梗概保留证据限制，不能自动转为第一人称经历。分支声明的实际注入与回答检查仍待后续实现。

## 验证与限制

`validate_chunks.py`独立读取已保存的JSONL，核对构建输入／输出哈希、全量去向、原文证据、发言连续性、角色范围、回答规则、长度与禁用状态。`test_chunking.py`覆盖触发语／回应不可拆、长交流待处理、长事实完整保留英文、存疑发言阻挡、引用缺口、受限模糊记忆与外部分支隔离。

构建可重跑，输入相同时JSONL和报告应逐字一致。修改review-v1、脚本、分词器或依赖后需重建，旧build-manifest会报输入变化。审查页为生成视图，请按编号反馈；后续落实到原标注或分块规则，不直接编辑生成页冒充已审核。

自动检查保证来源和结构约束，不能替代剧情审核，也不能证明当前分块的召回效果。10个事实只编码中文、14个对白以红莉栖开头，已集中在优先抽查页；这些是接下来人工审查的重点。

官方接口参考：[Tokenizer API](https://huggingface.co/docs/transformers/main_classes/tokenizer)、[E5模型卡](https://huggingface.co/intfloat/multilingual-e5-small)、[Sentence Transformers安装](https://sbert.net/docs/installation.html)。

## 本轮审查修订

chunk字段版本为1.1。memory_clarity与scope.status不再导出到chunk或展示于审查页；review-v1的旧字段仅作历史标注记录。保留场景、分支和知情方式；SG模糊反应由文字及sg_reunion_vague_memory规则表达，不作数值量化，也不要求补齐世界线变动率。

[营救章节视角复核](chunking-v1/RESCUE-PERSPECTIVE.md)：红莉栖在场的交谈、父女冲突、受伤、昏迷前感知、重逢与徽章归亲历；时间机器、未来视频、Upa替换、假血方案和昏迷后布置保持外部资料。混合标注已拆开，亲历证据不再附上整段幕后叙事。

字符范围从0开始，末尾不包含；只用于单行资料。source_text.extract_ref直接切取固定原文中的字符，不调用生成模型重写。中文“恋爱旗帜”已改为“触发恋爱flag”，同时新增网络用语词条。

实际编码输入只取embedding_input：事实通常为中文概述加所选英文证据，10条超预算事实只编码中文；对白为中文场景说明加英文台词。每条chunk对应一段输入和一个向量，不按中英文各建一个向量。英文来源保留对白／社区梗概等证据等级。
