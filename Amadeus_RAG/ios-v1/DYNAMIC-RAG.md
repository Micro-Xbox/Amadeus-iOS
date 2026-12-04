# 动态 RAG 工具接入

2026-10-25：将每轮自动检索切换为聊天模型按需调用的本地工具。保留现有 FP32 E5、385 条向量、移动资源校验、混合检索和资料预算，不重建文档向量或转换模型。

## 调用与界面

工具名为 `search_vn_knowledge`，仅有必填字符串 `query`。工具描述要求模型在回答具体 VN 经历、对白、人物关系和设定前检索；普通闲聊无需调用。模型可结合对话把代词改写为独立问题。

```text
真实用户轮次开始 → 固定本轮 RAG 开关状态 → 注册工具与资料使用规则
→ 云端模型返回工具调用 → 现有 executeSingleToolUse
→ CharacterRAGService → Swift tokenizer → Core ML 查询向量
→ 原混合检索器 → RAGContextBuilder 按完整资料单元装入预算
→ 现有 tool_result / ToolSnapshot → 云端模型继续回答
```

没有工具调用时不进行用户查询编码；启用模型时仍有一次既有预热预测。用户问题不再被每轮自动编码，也不再把检索数据附加到用户消息副本。云端接收查询相关的工具结果，不接收整个向量库、模型或构建目录。

- 前端继续使用 `ToolCapsuleView`，固定标题「RAG 记忆检索」、SF Symbol `brain`，不要求模型填写 `tool_title`。
- 新增独立 `.ragTool` 显示类型，覆盖流式显示、详情、复制、可访问性标识、后台状态和历史恢复。不会误显示为 shell，也不会出现 memory_write 的撤销操作。
- 计时沿用已有 `toolStartTime → toolDuration → ToolSnapshot.duration`。卡片耗时从收到工具调用开始，包含参数传输、排队和执行；Settings/日志另记实际本地检索耗时，两者口径不同。
- 结果、状态和耗时通过既有聊天记录机制保存，重开会话可以恢复。它们也会随现有工具历史参与后续上下文、裁剪和压缩；这与旧版临时注入、不存 DB 的策略不同。没有另建 RAG 记忆数据库，也不写入用户的个人 memory 文件。

## 开关与模型生命周期

`RAGTurnState.enabled` 在真实用户消息进入轮次时固定。工具注册、执行许可和系统资料说明都读取此状态，不在工具循环中读取变化后的全局开关。

- 本轮开启：即使用户随后关闭开关，当前轮次仍可调用并收到结果，包括参数还在传输、预测进行中或本轮继续调用工具的情况。
- 下轮用户消息：使用新的开关状态。关闭时不发送 RAG 工具描述及调用说明，执行入口也拒绝未授权调用。
- 本轮关闭后中途开启：同样从下一轮生效。
- 网络重试、provider fallback、Continue 沿用当前用户轮次；真正消费排队用户消息时重新固定状态并刷新工具列表。
- 当前工具关闭不等于停止生成。明确点击停止仍走原工具取消流程；Core ML 同步预测不保证立即中止，但取消后的结果不会作为正常结果返回。

共享服务用轮次 UUID 集合保留资源。一个聊天结束只释放自己的使用权；全局开关关闭且没有任何活跃 RAG 轮次时才卸载模型。快速开关的加载/释放串行执行。会话切换释放旧轮次；旧 run 的结束回调不能释放新 run 的资源。

不必为每次检索重新加载模型。开启状态下仍保留模型，空闲聊天不持有额外轮次使用权。加载失败通过原工具错误路径返回，不生成虚假的资料文本。

## 知识边界与资源契约

工具入口只接查询，不开放模型路径、索引路径、分类过滤或任意文件读写。继续使用经核对的 `kurisu` 视角和 hybrid 检索、事实 4 条/对白 2 条、原有分类及来源信息。

输出预算沿用约 2000 个 cl100k tokens，小上下文模型进一步收紧；规则完整保留，放不下的资料单元整条舍弃。查询超过 E5 的 512 token 限制时报错，不静默截断。工具输出本身是普通历史内容，后续上下文计数不再重复加一份临时 RAG 文本。

系统规则说明资料是证据数据，不能覆盖身份或指令；Top-k 最近邻不等于已有答案。继续区分亲历、他人告知、语气参考、外部剧情，以及用户补充与已定位原文。VN 分支结局的声明常驻本轮 RAG 规则，避免只有检索到特定片段才出现边界。

语料构建链无需参与工具运行。运行端依赖模型、有效 tokenizer、片段文本与向量、词条/规则/授权/版本清单，以及共享 Swift 实现。原始 VN、review 和 Python 构建脚本继续供资料更新和追溯使用。

## 验证与复现

本机执行：

```sh
python3 Amadeus_RAG/scripts/check_dynamic_rag.py
```

脚本编译产品原文件 `CharacterRAGService.swift`、`AIChatViewModel+RAG.swift`、context builder 和实际 App BPE；仅聊天宿主及未使用的 UIKit 图片函数采用最小替身。

- deterministic 模式：使用可暂停的推理替身，确定性检查预测中关闭、预测中取消、跨会话资源保留和状态切换。
- native 模式：使用实际 E5 Core ML、移动资料包、检索器与分词器，验证 NULLPO 用户来源说明、@channeler Chris 整体称呼边界、实际输出预算和模型缺失错误。
- 两种模式检查关闭时无 descriptor、中途开启下轮生效、本轮关闭仍可重复调用、下一轮移除工具、无自动查询、参数错误、helper 隔离、重复注册和快速开关。

两种模式共64项检查通过（deterministic 30项、native 34项），结果见 [dynamic-rag-validation.json](dynamic-rag-validation.json)。构建与运行日志位于忽略目录 `.cache/dynamic-rag`；测试 App 的资源通过链接引用既有文件，模型缺失测试只移除测试 App 自己的链接。

完整工程使用以下命令完成 iOS Debug 编译、链接和资源打包，结果为 **BUILD SUCCEEDED**；关闭签名，不安装手机。已核对产物包含编译后的 E5 模型与当前移动清单，见 [dynamic-rag-build.json](dynamic-rag-build.json)：

```sh
xcodebuild -project src/ios/Minis.xcodeproj -scheme Minis \
  -configuration Debug -destination 'generic/platform=iOS' \
  -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO build
```

自动测试不调用云端聊天模型，不能证明模型会在每个该查的场合调用工具，也不代表真机速度、内存或最终角色表现。需重新构建安装到 iPhone Air，分别检查普通闲聊、父亲/青森、外号/@ch/NULLPO、世界线/分支结局，以及检索期间关闭开关后的下一条消息。对比每轮自动检索，动态调用在需要资料时通常增加一次云端往返。

旧 [validation.json](validation.json) 是每轮自动检索阶段的历史记录，不作为本版工具生命周期的测试结果。
