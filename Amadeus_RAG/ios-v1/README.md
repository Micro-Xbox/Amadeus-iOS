# iPhone Air 本地 RAG 接手说明

工程已加入 Swift 检索源码、移动索引和 Core ML 模型引用。2026-10-25，用户反馈iPhone Air真机构建无异常；这是用户验收反馈，下面的自动检查不包含手机性能或回答质量测试。

已合入公开上游1.14并保留本机签名/服务兼容diff，见[上游合并与本机diff追踪](UPSTREAM-MERGE.md)。新增Rclone依赖需按根目录BUILDING.md准备。

2026-10-25资料补充见[NULLPO与Chris核查](../embedding-v1/NULLPO-REVIEW.md)。移动包已更新为`7ea02a8c3e669c1f9aab`；385条向量不变，新增词条并保留用户来源说明。手机需要重新构建安装才能读取新资料，仅关闭再开启RAG不会更新已安装App内的资源。

当前触发方式已切换为[动态 RAG 工具](DYNAMIC-RAG.md)：由聊天模型按需调用；下面资源准备方式不变。

## 直接在 Xcode 测试

1. 打开 `src/ios/Minis.xcodeproj`，选择 **Minis** scheme 和 **iPhone Air**，沿用当前签名配置运行。无需把命令行 `e5-check` 可执行文件拷进 App。
2. Settings 的 Agent Runtime 下方新增独立 **RAG** section，打开「启用本地 RAG」。看到「已就绪 · 385 条片段」后再发问题。首次加载包含资源校验、词表解析、模型加载和一次预热；界面显示的是这台设备本次实际耗时。
3. 用已有聊天模型测试「你的@ch网名是什么」「助手」「Christina」「你和父亲为什么会发生冲突」「你和冈部说过要去青森找父亲吗」「SERN和LHC是什么」。E5只负责把问题转换成查询向量，真正写回答的仍是当前配置的聊天模型。
4. Xcode控制台过滤 `CharacterRAG`，查看加载耗时、query tokens、检索耗时、实际放入上下文的ID和裁掉的资料数量。Settings也显示最近一次检索耗时与片段数量。检索到资料不等于生成模型一定遵守事实边界，需同时审查最终回答。

## 资源与构建注意事项

- 主App直接编译 `Amadeus_RAG/swift-tools/Sources/E5Check` 中7个共享Swift文件，并编译 `src/ios/Agent/RAG` 的App适配代码。没有新SPM依赖，Share/Widget/FileProvider不包含这些模型与RAG资源。
- 模型源：`Amadeus_RAG/.cache/e5-coreml/E5SmallFP32.mlpackage`，约448.38 MiB。Xcode在构建时生成 `E5SmallFP32.mlmodelc`；手机开启开关时加载这个已编译资源。
- 移动资料：`Amadeus_RAG/ios-resources/AmadeusRAG`，约18.63 MiB，含有效tokenizer、原385条向量、分类/来源、词条、规则、授权和校验清单。峰值内存还包括词表字典和模型运行开销，不能用文件大小推断。
- 上述两处资源已在本机准备好，但属于Git忽略目录。清理缓存或换机器后，应先恢复同一份已核对的模型；移动资料可从项目根目录重新导出：

  ```sh
  python3 Amadeus_RAG/scripts/export_ios_resources.py
  ```

- 不要替换成原始checkpoint tokenizer.json，也不要换模型revision、FP16、量化或 `.all` compute units 后直接复用当前结论。当前保持 **FP32 + CPU_ONLY**。
- 「App缺少RAG资源」先核对以上路径与Minis的资源成员；加载失败可用「重新加载」重试。不要把原Python权重、虚拟环境或整套评测输出加入App资源。

## 实际调用和范围

```text
Settings 开关 → 共享模型预加载
新用户轮次固定开关状态 → 条件注册 search_vn_knowledge
云端模型按需发起工具调用 → 本地分词、Core ML、混合检索
→ 带来源和边界的 tool_result → 模型继续回答
```

开关对新轮次生效。关闭后当前已开启的轮次继续可用，所有活跃 RAG 轮次结束后才释放模型。闲聊未调用工具时不做查询编码；网络重试和工具循环继续使用本轮开关状态。排队消息成为新用户轮次时刷新工具定义。helper 不继承 RAG。

前端复用原工具胶囊、状态、计时和详情，标题固定「RAG 记忆检索」，图标为 `brain`。结果和耗时通过现有工具记录保存，历史恢复、后续上下文裁剪和压缩沿用原机制；不再向用户消息副本自动附加资料，也不写入个人 memory 文件。

保持 `kurisu` 视角、hybrid、事实4条/对白2条和约2000个cl100k tokens预算。完整资料单元及来源/规则仍保留，E5超过512 tokens报错。详细状态转换、模块职责和验证见 [DYNAMIC-RAG.md](DYNAMIC-RAG.md) 与 [dynamic-rag-validation.json](dynamic-rag-validation.json)。

## 已完成的验证与边界

以下是旧版每轮自动检索阶段的历史基线，详见 [validation.json](validation.json)。动态工具阶段的验证独立保存在 [dynamic-rag-validation.json](dynamic-rag-validation.json)。移动包的原向量、ID顺序、来源、词条、规则和tokenizer均通过哈希/授权核查，文档向量未重建。移动资源运行了796条Mac原生查询，793条常规排名与Python一致；三个刻意把阈值设在分数±1e-9附近的浮点敏感探针单独记录，不作为普通召回失败或生产阈值依据。

轮次与请求组装检查26项通过，另有6种损坏移动资源均被拒绝。轮次测试替代了App外壳和检索服务，被测的轮次/请求代码与context builder是产品原文件；这不是完整App或手机运行。

新增RAG代码、Settings组件以及实际App BPE计数器通过 **arm64 iOS16 SDK定向编译**，宿主聊天类型使用最小桩。`validation.json`保留当时的自动检查环境和分支信息。后续用户已构建Rclone框架，并反馈iPhone Air真机构建无异常；真机内存、温度、耗电、响应速度及回答质量仍未形成测量报告。完整构建继续由用户接手。
