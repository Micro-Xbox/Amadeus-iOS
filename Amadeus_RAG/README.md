# Amadeus 本篇角色语料

> **开源仓库产物说明**：本仓库仅跟踪脚本、字段契约（`review-v1/SCHEMA.md`、`review-v1/response_rules.json`）、模型契约（`embedding-model.json`）与 Swift CLI 参考实现。下文提及的 `raw/`、`review-v1/`（除契约与规则外）、`chunking-v1/`、`embedding-v1/`、`coreml-v1/`、`swift-v1/`、`swift-retrieval-v1/`、`ios-resources/` 与 `.cache/` 均为 **`.gitignore` 忽略的本地构建输出目录**，不随开源仓库分发。若要在全新克隆后构建自定义 iOS RAG 知识包，请参考根目录 [BUILDING.md](../BUILDING.md) 并使用 `scripts/export_ios_resources.py --mode custom`。

2026-10-25：公开上游1.14、RAG App接入与本机签名/服务兼容修改收拢至本地`main`，用户反馈iPhone Air真机构建无异常。详见[合并追踪](ios-v1/UPSTREAM-MERGE.md)。下面各开发阶段说明保留历史状态，当前App接入状态以接手说明为准。

最新资料修正：[NULLPO接梗、@channeler Chris原文及51题回归](embedding-v1/NULLPO-REVIEW.md)。已更新检索词条和移动资料包；具体接梗情节标明用户补充来源，不补造固定VN摘录中缺失的台词。

当前App接入与iPhone Air接手说明：[ios-v1/README.md](ios-v1/README.md)。Settings全局开关和共享E5加载已接入；触发方式已切换为[模型按需调用的动态RAG工具](ios-v1/DYNAMIC-RAG.md)，当前轮次固定开关状态，前端沿用原工具卡片与计时。真机回答质量由用户继续测试。

当前已完成embedding与命令行召回：[启动和实现说明](embedding-v1/README.md)，[52题测试报告](embedding-v1/EVALUATION.md)。385个片段已编码为384维向量，支持纯向量与关键词混合检索、词条关联对白和8项设定释义，未接入App或聊天生成模型。本轮修正见[反馈审查说明](embedding-v1/FEEDBACK-REVIEW.md)与[40题反馈回归](embedding-v1/FEEDBACK-EVALUATION.md)。

首批全量整理的审查入口：[review-v1/README.md](review-v1/README.md)。

当前分块审查入口：[chunking-v1/README.md](chunking-v1/README.md)，建议先看[优先抽查](chunking-v1/PRIORITY-REVIEW.md)。已完成独立Python环境、依赖安装和385个候选片段；第一条Organization的中文已改为“机关”。

实现与复现：[环境及chunking说明](CHUNKING.md)。后续步骤：[RAG首版实施方案](RAG-IMPLEMENTATION-PLAN.md)（包含embedding、向量资源与移动端顺序）。

iOS接入评估：[Swift Native方案与接口定位](IOS-NATIVE-RAG-ASSESSMENT.md)，包含自动RAG／模型按需工具的比较、Core ML与分词对齐流程、iPhone Air真机目标及源码入口；当前尚未修改App接入代码。

Core ML首轮转换：[FP32模型、复现及数据流](coreml-v1/README.md)，[92题召回漂移审查](coreml-v1/REVIEW.md)。已在现有虚拟环境完成转换和Mac CPU对照，用户已同意继续Swift核查；未将模型或向量文档导入Xcode。

Swift本地核查已完成：[独立命令行与复现](swift-tools/README.md)，[656条分词检查及488条Core ML smoke审查](swift-v1/REVIEW.md)。基线已本地提交为 `4a32b7c`；后续工具目前在工作区。注意Python实际加载的分词管线与源JSON不同，App应使用本轮导出的有效配置；当前仍未修改Xcode工程。

Swift检索器已完成移植：[完整原生链路与命令](swift-tools/RETRIEVAL.md)、[796条对照及385条原向量核查](swift-retrieval-v1/REVIEW.md)、[逐行向量表](swift-retrieval-v1/VECTOR-ROWS.md)。当前Swift CLI自行执行分词、Core ML、向量扫描、BM25、过滤、词条与规则，不调用Python；Python仅用于准备参考及验收。尚未接入App。

本目录保存本篇 VN 的社区英文对白、剧情梗概、人格参考及其候选标注。沿用已审核的分类和角色表达边界；不纳入《0》或邮件。新增标注均待用户审核，尚未启用。review-v1保留来源、发言、场景与事实；chunking-v1保存开发分块与审查页。embedding-v1保存用户授权的本地编码与召回评测资源，未进行App接入。

## 文件如何相互连接

```text
sources.json + raw/              固定版本的来源清单与原始英文
             ↓
review-v1/dialogue_turns.jsonl   按原始角色标签恢复的全部发言
             ↓
*.scenes.jsonl / *.units.jsonl   场景候选、梗概与人格来源单元
             ↓
*.facts.jsonl                   带分类、知情方式和出处的候选事实
             ↓
REVIEW-*.md + review_issues.jsonl 中文审查页与待核清单
             ↓
chunking-v1/chunks.jsonl        带范围、用途、证据和token数的待审检索片段
```

JSONL 是“一行一个 JSON 对象”的文本格式。每条发言、场景和事实都有稳定编号；事实通过 `parent_id` 指向所属场景或来源单元，通过 `source_refs` 指向固定版本原文行号。英文原文集中保存在 `raw/`，避免每条事实都重复复制整段对白。

review-v1候选场景按剧情和互动识别，不是按长度制作的检索片段。chunking-v1在候选事实及有明确风格用途的对白上进一步制作片段，未强行把所有原始发言均匀切入检索集合。场景和分块边界仍需人工审核。向量是用于相似度检索的数字表示，已保存在embedding-v1的版本资源中。

## 审查与修改

- [分类审核结果](AMADEUS-CLASSIFICATION-SAMPLES.md)：已确认的分类原则与 SG-005／007／008／011 边界。
- [旧架构评估](AMADEUS-RAG-ASSESSMENT.md)：后续检索与移动端设计的历史背景，不表示已经实现。
- [本批字段定义](review-v1/SCHEMA.md)：来源、场景、事实、用途和审核状态。
- [本批审查入口](review-v1/README.md)：分组阅读全部候选，以及检查统计。
- [隔离记录内容](review-v1/QUARANTINE-REVIEW.md)：18条隔离候选的中文说明及带行号英文上下文，无需到GitHub逐行定位。
- [外号、网名、网络用语与性格补充](review-v1/PERSONA-SUPPLEMENT.md)：五组外号、一个网名和四组用语的对白证据；“傲娇乙”归入调侃用语，网名脸红表现按用户规则保存。
- [关键设定释义](review-v1/REVIEW-knowledge-terms.md)：PhoneWave、胶化香蕉、SERN、LHC、D-Mail、分歧计、吸引子场和未来道具研究室的中文解释与逐项出处。

可以按编号反馈，例如“sg-fact-a-0010 的分类保留，但适用世界线需要修改”。已通过的样例分类不会自动批准同类的新事实。生成的 Markdown 审查页只是 JSONL 的阅读视图，正式修订应写回对应 JSONL，再重建审查页。

## 复现与校验

仅依赖 Python 3 标准库，在项目根目录运行：

```sh
python3 Amadeus_RAG/scripts/prepare_review.py
python3 -B Amadeus_RAG/scripts/validate_review.py
python3 -B Amadeus_RAG/scripts/build_review_report.py
```

第一个脚本默认使用本地快照，核对 Git blob 和 SHA256，并重建原始发言表；只有加 `--refresh` 才重新下载同一固定版本。它不会重做人工候选分类。

第二个脚本检查来源、编号、原文一致性、父子引用、行号与发言覆盖、待审状态，以及模糊记忆等关键字段约束。第三个脚本先执行相同校验，再生成中文阅读页、覆盖清单和待核问题。

自动检查可以发现格式错误、来源错位、覆盖缺口与误启用，不能证明剧情判断正确，也不能替代人工检查事实是否遗漏。源对白本身是社区摘录，因此全量整理仅指完整处理纳入的三个文件，不代表完整 VN 剧本。
