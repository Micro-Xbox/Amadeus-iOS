# 全量整理审核契约 v1

本批是候选语料，不是检索片段。全部新增记录 `review_status=pending`、`runtime_eligible=false`。不做 token 分块、embedding、向量资源或 App 接入。上轮样例分类通过不等于本批新事实通过。

## 来源与原始发言

`../sources.json` 固定上游版本，`../raw/` 保留原字节。`dialogue_turns.jsonl` 是按显式角色标签恢复的全部原始发言。每个发言保存来源行范围（含末尾空行），`text_en` 去掉首个角色标签并保留续行。角色标签使用白名单，时间中的冒号不是标签；`???` 保留 unknown，空发言不补写。空行不证明换场，跨空行的续行加待核标记。所有归属仍需审查。

## 场景候选：dialogue-a.scenes.jsonl / dialogue-b.scenes.jsonl

每行一个完整候选场景或明确标记的连续摘录段，按语义识别，不按长度切块。无足够信息时使用“连续摘录，场景边界待核”，不能虚构精确场景。各工作范围内发言必须各归一个场景，连续且不重叠。

必填字段：

```json
{
  "schema_version": "1.0-review",
  "id": "sg-scene-000001",
  "kind": "dialogue_scene",
  "title_zh": "场景标题",
  "source_id": "sg_dialogue_en",
  "line_start": 1,
  "line_end": 24,
  "turn_start": "sg-turn-000001",
  "turn_end": "sg-turn-000008",
  "summary_zh": "简明概述全部话题与角色状态，不改写成未经证实的第一人称记忆。",
  "classifications": ["personal_experience", "style_reference"],
  "scope": {"worldline_label": null, "route_ids": [], "stage_zh": null, "status": "unknown", "basis_zh": "证据不足"},
  "knowledge_zh": "区分当时亲历、别人告知、推测、未知；不把说话当客观事实。",
  "boundary_status": "candidate",
  "uncertainties_zh": [],
  "review_status": "pending",
  "runtime_eligible": false
}
```

ID 使用场景第一个 turn 的六位数字。`scope.status` 可用 `unknown`、`inferred_pending_review`、`confirmed_by_user`；精确世界线编号不猜填。没有明确路线时 `route_ids=[]`，不是全部路线通用。

## 事实候选：dialogue-a.facts.jsonl / dialogue-b.facts.jsonl / story.facts.jsonl / persona.facts.jsonl

每行一个原子判断或表达参考；不把整个场景压成一条大事实。标注完整现有内容，但不必把每句寒暄、重复抗议或空发言另做事实卡。场景记录保留它们的覆盖与出处。

必填字段：

```json
{
  "schema_version": "1.0-review",
  "id": "sg-fact-a-0001",
  "kind": "fact_candidate",
  "parent_id": "sg-scene-000001",
  "claim_zh": "一项明确判断；主语和时态清楚",
  "proposed_classification": "learned_information",
  "source_refs": [{"source_id": "sg_dialogue_en", "line_start": 1, "line_end": 8}],
  "source_speaker_ids": ["kurisu"],
  "experience_subject_id": null,
  "epistemic_subject_id": "kurisu_human",
  "known_via": "testimony_from_okabe",
  "scope": {"worldline_label": null, "route_ids": [], "stage_zh": null, "status": "unknown", "basis_zh": "待核"},
  "memory_clarity": "not_applicable",
  "allowed_uses": ["learned_information"],
  "evidence_quality": "community_transcript_extract",
  "annotation_basis_zh": "具体原文支持什么，什么只是候选推断",
  "uncertainties_zh": [],
  "review_status": "pending",
  "runtime_eligible": false
}
```

分类只使用既有八类：`personal_experience`、`learned_information`、`belief_at_time`、`knowledge_state`、`memory_fragment`、`external_lore`、`style_reference`、`quarantine`。`allowed_uses` 可用同名用途或 `persona_reference`；quarantine 用空列表。`memory_clarity` 用 `explicit`、`vague`、`not_applicable`、`unknown`。未知信息用 null/unknown；绝不因事实已发生而假定红莉栖知道。

对白事实 ID：`sg-fact-a-0001`、`sg-fact-b-0001`；梗概：`sg-fact-story-0001`；人格：`sg-fact-persona-0001`。对白发言人必须使用原始发言表中的 speaker_id；梗概发言人用 `narrator`；人格描述用 `persona_author`。

## 梗概／人格来源单元：story.units.jsonl / persona.units.jsonl

所有物理行各归一个来源单元，连续不重叠，空白可并入相邻单元；目录和标题也记录，标记 `disposition=metadata`。正文用 `disposition=candidate`。至少保存：`schema_version`、`id`、`kind=source_unit`、`source_id`、`line_start`、`line_end`、`title_zh`、`summary_zh`、`disposition`、`review_status`、`runtime_eligible`。梗概可按原有章节与段落恢复结构，不按 token 或固定大小分块；同一段包含多个事件时可生成多条事实并引用同一来源单元。全文在 raw 文件可读，不必在所有派生记录中重复复制。

## 本轮必须遵守的审核决定

- 人格整合本篇各世界线经历和认知，但保留条目出处与历史场景状态，不拼成单一连续人生。真实用户不自动是冈部。
- SG-005 不作为知识事实保留；原文不能删除。对应段落留在覆盖场景并注记用户排除其作为长期无知设定。后期冈部告知后她知悉撤回 D-Mail 的相关事实，知情方式仍是听说，需寻找具体支持对白；用户解释与原文证据分开。
- SG-007：开场冈部抗议中钵博士观点后，红莉栖拉他出会议室询问；场景由用户确认，具体台词照原文，不能把未知标签或空白补给她。
- SG-008：保留SG重逢对白中的模糊反应，清晰度 vague，不补写完整或具体经历。用户后续撤回具体α线相处的主观扩展，已移除 sg-fact-b-0119；不得重新生成为知识条目。
- SG-011：保留与冈部的原作亲密关系，不转移到用户；核对对白是否能补强梗概证据。
- VN结局整体为外部剧情资料；相关事实加 `response_rule_ids=["vn_branch_disclosure"]`，规则正文由主代理统一保存：原作里的我不知道这件事，这些结局是因玩家行动结果而产生的不同世界线分支。允许声明后作人格主观评价。具体获批亲历事件独立记录，不因结局整体是外部资料而删除。
- 梗概为社区二手证据，重要事实保留 `summary_only_requires_vn_confirmation` 限制。梗概不证明她在场或知情。人格简介也是人格参考，不独立证明经历。
- 排除《0》和邮件。不要下载其他版本或扩展范围。不要编造缺失剧本。

每个标注分片另写一个 `.notes.md`，列出工作范围、标注方法、重点疑点和统计；所有生成工作与校验均仅限对应分片文件，避免交叉覆盖其他分片与汇总文件。

## 后续审核：人格补充与可读证据

`persona-supplement.json` 保存从对白补充的外号证据，和来自人格简介的 `persona.facts.jsonl` 区分来源。每个外号分别记录英文实际形式、中文对照、说话人、她的回应、证据行号、对应发言 ID 和英文摘录；原词未找到须明确标记。中文“豪17”“傲娇乙”等对照不自动声称逐字出现在英文原文中。

外号候选保持 `pending`、`runtime_eligible=false`；傲娇作为核心性格的定位已获用户确认，单独记录于 `core_traits`，不自动批准全部相关外号译法或台词归属。

“傲娇乙”不是外号，已从 `nicknames` 移至 `expressions`，类型为 `dialogue_expression`。中文“傲娇辛苦了”、乙读otsu等释义依据用户说明保存；固定英文摘录仅确认tsundere相关交流，不能反补缺失日文台词。该条目保留旧稳定ID以便追踪，但不再计入外号数量。

## 后续分块导出的精简字段

2026-10-24用户审查后，chunking-v1不再导出memory_clarity与scope.status，也不在审查页展示这两个标签。此处原字段保留为历史标注契约；模糊反应通过文字与回答规则保存，不量化，不要求补齐世界线变动率。

单行梗概／资料的source_refs可包含char_start、char_end，坐标从0开始、末尾不包含。用于从混合叙事中精确选取红莉栖视角原文，避免将同一行冈部的幕后计划算入她的亲历证据。对白保留完整发言，不按字符裁剪。

营救章节不整体归外部剧情：红莉栖主体经历的事件归personal_experience，并附rescue_perspective_boundary；私下计划与昏迷后的安排归external_lore。新增flag网络用语词条，不作为外号。

`QUARANTINE-REVIEW.md` 直接展示全部隔离记录的中文内容及带行号英文上下文；这只是人工阅读视图，不是检索分块。原文链接优先提供本地文件行号，同时提供 GitHub 文本视图。

## 本轮检索反馈补充

- facts可带`retrieval_excluded=true`及`retrieval_exclusion_reason_zh`：保留源标注和原因，但不得生成事实或对白chunk。a-0003与a-0087使用该标记；后者同时纠正旧概括的主体归因。它与证据归属待核的quarantine不同。
- persona-supplement新增`handles`：网名独立于他人给的nicknames。`variants_en`保留已定位词形，`query_aliases`允许额外查询写法但不声明它们是原文。`linked_fact_ids`引用完整风格对白；不绕过过滤规则。
- 网名的`performance_policy_zh`及`performance_policy_basis`记录用户指定表现，与原文证据分开。固定文字未写出的脸红动作不能被标为英文原文事实。
- `knowledge-terms.json`是独立设定释义，不导入tip list或维基正文，也不创建新的术语向量。每个词条有别名、`facets`、由分项拼接的`definition_zh`、完整英文证据、关联事实和`limits_zh`。每个facet保存中文分述、`classification_hint`、知情范围及精确source_refs。
- 本地检索资源把设定词条随persona.json中的knowledge_terms字段打包。kurisu视图排除external_lore分项；all视图可用于完整资料审查。精确词条不自动证明她经历过其中每件事。

网名提问的`query_cue_groups`是多个词组：组间全部满足、组内任一命中。平台（@ch／@channel）、身份问法（网名／用户名等）、红莉栖／第二人称共同定位网名词条；它是查询提示，不属于原作引文。`match_method=query_cues`和literal_alias区分问法匹配与直接别名匹配。新增b-0127作为明确的网名事实进行embedding，不能只靠已知网名字符串触发。
