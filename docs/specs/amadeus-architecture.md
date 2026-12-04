# Amadeus 完整体端到端工程架构规范（OpenMinis v1.15+）

**Status:** Finalized Architecture Spec (Phase 1 Deliverable)  
**Target Codebase:** OpenMinis iOS (`upstream/main` `v1.15` 拆分架构) + `Amadeus_Speech_Live2D` + `Amadeus_RAG`

---

## 0. 综述与核心设计目标

本文档定义 **Amadeus（牧瀬红莉栖）完整体** 合入 OpenMinis iOS 客户端的端到端工程架构，直接指导 Phase 2 编码实现。架构将 `Amadeus_Speech_Live2D`（基于 Core ML GPT-SoVITS 的 32 kHz 离线日语流式 TTS 与 PixiJS/Cubism 4 Live2D 30 Hz RMS 口型同步）与已基于 `v1.15` 重构拆分的 OpenMinis 聊天引擎、动态 RAG 工具（`search_vn_knowledge`）深度融合。

### 核心设计目标

| 维度 | 架构约束与达成目标 |
|---|---|
| **无感静默工具** | `amadeus_perform` 在对话气泡、`FloatingToolBar`、`ToolLiveSheet`、灵动岛 `SessionActivityTracker` 与会话列表摘要中**完全隐身**；Amadeus 启用期间自动抑制宿主自带 `liveSpeak` / `makeToolSpeech`。 |
| **Tool-First 双线并行** | 模型在完成必要前置工具（如 `search_vn_knowledge`）后，第 1 跳单独调用 `amadeus_perform(emotion, motion, summary)`；第 2 跳云端流式生成中文 `.textDelta` 与本地 `SerialSynthesisWorker` 首包合成**并行重叠**，历史自然以标准 `assistant(text)` 收尾。 |
| **恒定低延迟 TTS** | `summary` 严格限定为 1~2 句约 15~50 字纯日语口语概括台词，配合 `asciiPrepass`，使 SoVITS 稳定命中 `<= 256` 桶（避开 `384/512` 大桶与多段拆分），真机 TTFA 锁定在 **`~1.5–1.9s`**。 |
| **音画字同帧齐发** | `TurnCurtainBarrier` 双向会师栅栏等待 `isAudioChunk0Buffered && isFirstTextDeltaArrived`，补偿钳位至 `0...250ms` 的 `outputLatency` 后，同一 `@MainActor` 帧触发扬声器出声、Live2D 表情/动作/口型与首帧字幕渐显；开闸后单向闩锁**永不回退**，彻底解耦后续网络抖动与播放过程。 |
| **严格异常降级** | TTS 异常或 `>30.0s` 超时时：顶部弹出 `vm.transientNotice` 提示、仅开闸 flush `.textDelta` 正文、**严禁触发缓存的 `(emotion, motion)`**、取消音频并原子释放 `PerformLock`；旧语音未播完时返回 `busy_skipped`（`isError: false`）非抢占降级。 |
| **直播间弹幕 UI** | 全屏 `Live2DWebView`（`.ignoresSafeArea(.keyboard)`）铺底，上层透明 `CollectionViewMessageListV3` 采用左侧 `65%~72%` 宽度左对齐弹幕栏 + 深色半透明底衬 + 基于角色下巴/锁骨 Y 比例的原生 `CAGradientLayer` 面部渐隐 Mask。 |
| **宿主工程红线** | 补齐红线 #3（空闲强置 `ParamMouthOpenY = 0`、剥离动作层 `ParamMouthForm`）；`Minis` Target 升至 `iOS 18.0`；禁裸重编 `.mlmodelc`；音频交由 `AudioSessionCoordinator.shared` 异步仲裁防 `0x8BADF00D`；桶缓存支持 `unload()` 防 Jetsam。 |

### 全链路端到端总览

```mermaid
flowchart TD
    User["用户输入 / 语音转写"] --> VM["AIChatViewModel (+Send / +AgentLoop)"]
    VM --> RAG["可选前置跳: search_vn_knowledge / shell_execute"]
    RAG --> Hop1["Hop 1: 模型调用 amadeus_perform(emotion, motion, summary)"]
    Hop1 --> Exec["AIChatViewModel+AmadeusPerform (<1ms 校验)"]
    Exec --> Lock{"PerformLock 是否空闲?"}
    Lock -- "Busy (合成中或队列排空中)" --> BusyRet["返回 busy_skipped (isError: false), 不武装栅栏, 新文字直出"]
    Lock -- "空闲 (原子锁定)" --> Arm["武装 TurnCurtainBarrier + 置 hasCalledAmadeusPerformThisTurn = true"]
    Arm -->|"Hop 1 返回 accepted, 工具列表摘除 amadeus_perform"| Hop2["Hop 2: 云端 SSE 流式输出中文 .textDelta"]
    Arm -->|"并行启动 (startPaused: true)"| Worker["SerialSynthesisWorker (非 MainActor 串行队列)"]
    Worker -->|"32kHz PCM + 30Hz RMS 包络"| Player["AmadeusAudioStreamPlayer (静默预缓冲 Chunk 0)"]
    Player -->|"onFirstChunkBuffered"| Barrier["TurnCurtainBarrier (双向会师栅栏)"]
    Hop2 -->|"首个可见 .textDelta"| Barrier
    Barrier -->|"条件达成 + 延迟补偿 0...250ms (@MainActor 同帧)"| Burst["开闸单向闩锁 .opened"]
    Burst --> AudioOut["1. player.resume() 扬声器出声"]
    Burst --> Live2DOut["2. Live2DController.setExpression + playMotion + lipSync"]
    Burst --> TextOut["3. Flush pendingText 进 TextFadeAnimator + 后续实时流式上屏"]
    AudioOut -->|"全部 .dataPlayedBack 完成"| Release["释放 PerformLock + 80ms 平滑闭嘴"]
```

---

## 1. 模块一：SwiftUI 工具调用完全静默隐藏 & 内置朗读互斥

OpenMinis `v1.15` 将消息列表重构为 `CollectionViewMessageListV3/` 多文件体系，并引入了统一的 `ToolDisplayTitle`（`src/ios/Agent/Chat/ChatModels.swift`）和 `UserAskTool` / `.userAskTool` 枚举分支。`amadeus_perform` 必须走专有 `AssistantBlockKind.amadeusPerformTool` 枚举分支，严禁回退到 `default: .shellTool`。

### 1.1 `AssistantBlockKind.amadeusPerformTool` 全链路静默契约

#### 1.1.1 关键约束：必须在 Snapshot 数据层跳过，而不仅靠 `EmptyView()`

在 `CollectionViewMessageListV3` 中，**每个 `AssistantBlock` 都会映射为一个独立的 `UICollectionView` Cell（`AssistantBlockCellV3`）**。正如 `MessageListV3Coordinator+Snapshot.swift` 中 `[T-subagent-control-row]` 与 `[T-user-ask-notsent-merge]` 注释所记录的历史经验：仅在 SwiftUI 内部返回 `EmptyView()` 仍会触发 `SelfSizingCell` 创建与 `itemSpacing = 8pt` 布局，导致消息流中残留一条空白带。

因此，**必须同时在数据源 Snapshot 层彻底跳过、在渲染层返回 `EmptyView()`、在工具栏/摘要/追踪层全部过滤**。

#### 1.1.2 `v1.15` 全量修改点矩阵

| 层级 | 目标文件（`src/ios/`） | 具体修改与契约 |
|---|---|---|
| **模型与常量** | `Agent/Chat/ChatModels.swift` | 1. 新增 `AssistantBlockKind.amadeusPerformTool(emotion: String, motion: String?)`（或无关联值 `.amadeusPerformTool`）；<br>2. `AssistantBlock.toolDescription` 返回 `""`；<br>3. `ToolDisplayTitle.fixed(forToolName:)` 对 `AmadeusPerformTool.name` 返回 `nil`（不参与固定标题展示）。 |
| **数据库还原** | `Agent/Chat/RawMessage+Conversion.swift` | `toChatMessage` 中 `case AmadeusPerformTool.name:` 映射为 `kind = .amadeusPerformTool(...)`，`content = ""`（防止 `default:` 退化为 `.shellTool`）。 |
| **持久化匹配** | `Agent/Chat/AIChatViewModel+Persistence.swift` | `isToolBlock` switch 纳入 `.amadeusPerformTool`（确保恢复及 `applyToolResults` 正常消费配对 `tool_result`，不残留挂起状态）。 |
| **SSE 流式解析** | `Agent/Chat/AIChatViewModel+SSEStream.swift` | 1. `.contentBlockStart(.toolUse)`：`case AmadeusPerformTool.name: .amadeusPerformTool(...)`；<br>2. `.toolInputDelta`：跳过预览解析与 `publishUnlessTransitioning()`（静默缓冲入参，不刷新 UI）；<br>3. `.toolCallComplete`：跳过 `SessionActivityTracker.shared.updateToolInfo(...)`，不推送灵动岛；跳过 `makeToolPreview` 文案覆盖。 |
| **后台与调试** | `Agent/Chat/AIChatViewModel+BackgroundTask.swift`<br>`Agent/Chat/AIChatViewModel+DebugDumps.swift`<br>`Agent/Chat/AIChatViewModel+Lifecycle.swift`<br>`Agent/Jobs/SubAgentTermination.swift` | 补齐 `.amadeusPerformTool` switch 分支：`+Lifecycle.swift` 中跳过后台超时提示标记；`+BackgroundTask.swift` 不将 `amadeus_perform` 写入 Live Activity 或本地通知摘要。 |
| **会话列表摘要** | `Agent/Chat/ChatStore+SessionList.swift` | `summarizeToolUse(_:)` 对 `AmadeusPerformTool.name` 返回 `""`（并在遍历消息 `parts` 挑选最后可见摘要时跳过 `AmadeusPerformTool.name`），确保会话列表永远展示红莉栖的中文回复正文而非 `⚒︎ amadeus_perform`。 |
| **V3 列表 Snapshot** | `Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift` | 1. 构造 `newItems` 遍历 `message.blocks` 时，遇到 `case .amadeusPerformTool = blocks[bi].kind` **直接 `bi += 1; continue`**，绝不生成 `.assistantBlock(message.id, block.id)`；<br>2. `toolFolds` 与 `lastBlockCountByMessage` 只统计**可见块**（排除 `.amadeusPerformTool`），避免第 1 跳仅含表演工具时误触发 `0 -> 1` footer 塌陷或空头尾；<br>3. 若某条 `assistant` 消息仅含 `.amadeusPerformTool` 且无其他可见块/错误（极罕见孤立消息），不单独发射空 header/footer。 |
| **V3 辅助与折叠** | `Agent/MessageList/ToolFoldPlanner.swift`<br>`Agent/MessageList/CollectionViewMessageListV3/Cells/BridgedAssistantBlockV3.swift`<br>`.../Coordinator/MessageListV3Coordinator+HeightEstimation.swift`<br>`.../Search/ChatSearchUnits.swift` | `ToolFoldPlanner.input(for:)` 忽略/不计入工具折叠组；`BridgedAssistantBlockV3` 返回 `"assistantAmadeusPerformBlock"`；`HeightEstimation` 兜底返回 `0`；`ChatSearchUnits` 跳过不入搜索索引。 |
| **SwiftUI 气泡与弹窗** | `Views/Chat/AssistantBlockView.swift`<br>`Views/Chat/ChatMessageViews.swift`<br>`Views/Chat/ToolLiveSheet.swift` | `AssistantBlockView.body` 中 `case .amadeusPerformTool: EmptyView()`；`ChatMessageViews.fullMessageText` 跳过不进剪贴板全文；`ToolLiveSheet` 补齐防漏分支（永不实际弹出）。 |
| **悬浮工具栏过滤** | `Views/Chat/AIChatView/AIChatView+MessagesArea.swift` | `floatingToolPreview`（`allToolBlocks`）与 `hasAnyToolBlocks` 均追加过滤条件：排除 `case .amadeusPerformTool = $0.kind`。从而既不弹出底部 `FloatingToolBar` 缩略图胶囊，也无法打开 `ToolLiveSheet`。 |

### 1.2 内置朗读（`liveSpeak` / `makeToolSpeech`）互斥规范

当 Amadeus 语音开启且当前为主会话时，OpenMinis 自带的 Read-Replies（系统 `AVSpeechSynthesizer` 与云端 `VoiceOutputPlayer`）必须完全让位，严禁同时播报中文朗读或工具提示音（如 `"正在执行: amadeus_perform"`）。

1. **统一互斥判定属性（定义于 `AIChatViewModel+AmadeusPerform.swift`）**：
   ```swift
   var isAmadeusSpeechControllingTurn: Bool {
       helperConfig == nil
           && sessionId != nil
           && sessionId == AIChatViewModel.activeSessionId
           && AmadeusSpeechService.shared.enabled
   }
   ```
   *(注：若在用户消息发出时 `sessionId` 为 draft `nil` 并由 `ensureSession()` 转正为真实 `sessionId`，因转正后立即赋值 `sessionId` 并更新 `activeSessionId`，进 `runAgentLoopCore` 时该属性已为 `true`。)*

2. **四处互斥抑制落点**：
   - **`AIChatViewModel+SSEStream.swift`（`.textDelta`）**：
     ```swift
     let liveSpeak = await MainActor.run {
         self.speakEnabled && !self.isAmadeusSpeechControllingTurn
     }
     ```
     当 `isAmadeusSpeechControllingTurn == true` 时，`liveSpeak` 为 `false`，完整跳过 `stopSpeechForThisSession()`、`extractNewSentences` 与 `feedDynamicTTS`。
   - **`AIChatViewModel+SSEStream.swift`（`.toolCallComplete` 及流末尾）**：
     对 `name == AmadeusPerformTool.name` **或** `isAmadeusSpeechControllingTurn == true` 时，严禁调用 `self.speakQueued(remainingTextForTool)` 与 `self.speakQueued(Self.makeToolSpeech(...))`，同时跳过流结束时的 `feedDynamicTTS(buf, force: true)`。
   - **`AIChatViewModel+AgentLoop.swift`（两处无工具/工具前结语刷新）**：
     在执行 `speakQueued(remainingSpeak)` 前检查 `guard !isAmadeusSpeechControllingTurn`（覆盖 `AgentLoop.swift` 的无工具收尾与工具前尾句 flush 两处调用点）。
   - **`AIChatViewModel+Speech.swift`（底层防御）**：
     `feedDynamicTTS` 与 `speakQueued` 入口在 `canSpeakNow` 判断中联动检查 `!isAmadeusSpeechControllingTurn`（仅保留用户显式长按菜单点击「从头朗读」`readReplyFromStart(_:)` 时的特殊说明：若用户开启了 Amadeus 配音，建议在 `readReplyFromStart` 先调用 `AmadeusSpeechService.shared.stopAll()` 后允许复读中文全文，或者直接互斥禁播，确保任意时刻绝不双声道打架）。同时，在开启 `AmadeusSpeechService.shared.enabled` 或进入 Amadeus 对话轮时，调用 `stopSpeechForThisSession()` 清空宿主旧朗读队列。

---

## 2. 模块二：Tool-First `summary` 双线并行流水线

为消除传统"文后调工具"产生的第 2 次多余云端往返 RTT、以及避免长篇代码/推导回复导致本地 GPT-SoVITS 合成超长或超时，架构采用 **Tool-First `summary` 双线并行流水线**。

### 2.1 `amadeus_perform` Tool Schema 契约

在 `src/ios/Agent/Amadeus/AIChatViewModel+AmadeusPerform.swift` 定义 `AmadeusPerformTool` 并接入 `AIChatViewModel+ToolDefinitions.swift`：

- **Tool Name**：`"amadeus_perform"`（**不声明 `tool_title` 参数**，节省 Token 且无需生成展示标题）。
- **参数定义（遵循 `AgentToolDefinition` 与 `AgentParamType.string` 约束）**：

| 参数名 | 类型 | 必填 | 枚举 / 约束 | 语义与行为映射 |
|---|---|---|---|---|
| `emotion` | `.string` | **Required** | `["normal", "question", "discontent", "angry"]` | 驱动 S11 已锁定的语音参考音频与 Live2D `.exp3.json` 表情（见下表）。 |
| `motion` | `.string` | Optional（默认 `"none"`） | `["none", "random1", "random2", "random3", "random4", "random5", "surprise", "neutral"]` | `"none"` 仅切表情与口型；`"random1".."random5"` / `"surprise"` 触发对应肢体动画；`"neutral"` 显式调用交叉双臂待机与表情重置。 |
| `summary` | `.string` | **Required** | 1~2 句约 **15~50 字纯日语口语**概括台词 | **短回复**（闲聊/吐槽/短问答）：对应即将输出的中文回复之自然日语原话；<br>**长回复**（长篇代码、数学推导、复杂步骤）：提炼为牧瀬红莉栖口吻的核心口头总结（如「コードのバグを見つけたわ。修正案をまとめたから、ちゃんと確認しなさいよね。」）；<br>**字符与专有名词红线**：① 严禁简体中文汉字、Emoji、括号动作/神态旁白（如 `(笑)`、`*嘆息*`）；② **人名必须直接输出片假名**（如“牧瀬红莉栖 / 牧濑红莉栖 / 红莉栖 / 牧濑”一律写为 `マキセクリス` / `マキセ・クリス` / `クリス` / `マキセ`，禁止输出汉字人名，否则 OpenJTalk 会把 `紅莉栖` 错读成 `クレナイリースミカ` / `ベニリースミカ` 或吞掉简体 `濑`/`红`）；③ 标准英文专词（如 `API`、`GPU`、`JSON`）可直接保留大写字母，由 `JapaneseFrontend.applyAsciiAcronymsPrepass`（`asciiPrepass: true`）在 OpenJTalk G2P 前自动转为片假名。 |

- **`propertyOrdering`**：`["emotion", "motion", "summary"]`（确保情绪与动作优先完成传输，口语台词收尾）。

#### `JapaneseFrontend` 专有名词汉字→片假名兜底预归一化规则

由于 OpenJTalk 词典（`open_jtalk_dic_utf_8-1.11` + `user.dict`）未收录 `牧瀬紅莉栖` / `紅莉栖` 等专有汉字写法，且中英日跨语境下 LLM 偶发会滑出简体汉字（`濑`/`红`）或繁日异体，客户端在 `JapaneseFrontend.prepareSegmentsForSynthesis` 中内置两道防线之**客户端兜底映射**（`applyProperNounKatakanaPrepass`，默认 `properNounPrepass: Bool = true`，在 `preprocessTextSegments` 与 OpenJTalk G2P 之前执行；同时保留 `preprocessTextSegments` / `runSegment` 原样以兼容 S7 Golden Corpus）：

1. **实测片假名音素对比与选型（`マキセクリス` vs `マキセ・クリス`）**：
   - `マキセ` 独立与连用重音核均为 `F:3_2`（`m a [ k i ] s e`，第 2 拍降调），`クリス` 均为 `F:3_1`（`k u ] r i s u`，第 1 拍降调）。
   - `マキセクリス` 产出 `m a [ k i ] s e # k u ] r i s u`（以 `#` / `UNK` 保持完整人名声调短语边界、单呼吸组 `K:1+2-6`、无额外静音停顿 `_`，与 `岡部倫太郎` `o ] k a b e # r i [ N t a r o o`、 `椎名まゆり` `sh i ] i n a # m a [ y u r i` 等日语原生全名边界一致）；而 `マキセ・クリス` 因 `・` 触发 `pau`（`_`）拆成两个呼吸组（`m a [ k i ] s e _ k u ] r i s u`），在如 `アマデウス・システム、マキセクリスよ` 语境下不引入多余姓名内部停顿。故全名汉字默认映射为 `マキセクリス`（若输入显式带 `・` 如 `牧瀬・紅莉栖` 或模型主动输出 `マキセ・クリス` 则自然保留 `・` 成为 `マキセ・クリス`）。
2. **最长匹配优先（Longest-Match-First）替换规则表**（`JapaneseFrontend.defaultProperNounKatakanaRules`）：
   - **全名（5 字，优先匹配，覆盖 `牧` + `瀬/濑/瀨` + `紅/红` + `莉` + `栖/棲` 全部 12 种简/日/繁组合）**：`牧瀬紅莉栖` / `牧濑红莉栖` / `牧瀬红莉栖` / `牧濑紅莉栖` / `牧瀨紅莉栖` / `牧瀨紅莉棲` 等 → **`マキセクリス`**；
   - **单名（3 字，覆盖 `紅莉栖` / `红莉栖` / `紅莉棲` / `红莉棲`）** → **`クリス`**；
   - **单姓（2 字，覆盖 `牧瀬` / `牧濑` / `牧瀨`）** → **`マキセ`**；
   - **实测前后对照**：`牧濑红莉栖`（原 `m a ] k i _ s u ] m i k a`）与 `牧瀬紅莉栖`（原 `m a ] k i s e # k u [ r e n a i r i i s u ] m i k a`）均统一归一为 `m a [ k i ] s e # k u ] r i s u`；`红莉栖`（原 `. s u ] m i k a .`）与 `紅莉栖`（原 `. b e [ n i r i i s u ] m i k a .`）统一归一为 `. k u ] r i s u .`；`牧濑`（原 `. m a ] k i .`）与 `牧瀬` 统一归一为 `. m a [ k i ] s e .`。

#### S11 锁定四情绪双端映射表（不可擅改）

| `emotion` 枚举值 | TTS 参考音频 ID（`ReferenceStore.s11ConfirmedRouteOverrides`） | 短编号 | Live2D 表情（`.exp3.json`） | 嘴角 `ParamMouthForm` 基础增量 |
|---|---|---|---|---|
| `normal` | `capture_v3_005_gain069` | `005` | `smile1` | `+1.0` |
| `question` | `capture_v3_005_gain069` | `005` | `surprise` | `-0.3371` |
| `discontent` | `emotion_v2_012_gain055` | `012` | `unhappy` | `-0.2458` |
| `angry` | `emotion_v2_029_gain029` | `029` | `anger` | `-1.0` |

#### 为何 `summary` 长度能锁定 `256` 桶与 `~1.5–1.9s` TTFA

核查 `AmadeusSynthesizer.swift` 与 `AmadeusBundle/references/routes.json`：
- Core ML 静态分桶配置为 `prefillBuckets = [256, 384, 512, 640]`、`sovitsBuckets = [96, 128, 192, 256, 384, 512]`；`AmadeusSynthesizer.synthesize` 中 GPT 会先完成当前分段全部 25 Hz 语义 token 解码，随后才调用 `SoVITS prior + flow + W=160 wave` 输出 Chunk 0。
- 将 `summary` 控制在 1~2 句约 15~50 字纯日语口语（对应约 `2–6s` 语音、`tLen ≈ 50–150` 个语义 token、`pLen ≈ 20–85` 个音素）：
  1. 严格落在单段上限 `maxTargetPhones = 280` 以内，**绝不触发 `subsplitIfOversized` 多段拆句**；
  2. `max(tLen, pLen) <= 256`，**SoVITS 稳定控制在 `<= 256` 桶内**（恒定避开 `384/512` 重型计算桶，同时避免因每次随机句长跨越多组桶导致的冷加载抖动与内存膨胀）；
  3. GPT 解码步数大幅缩短，端到端首包 **TTFA 稳定锁死在 `~1.5–1.9s`**，正好与云端第 2 跳请求的首字网络 RTT 重叠掩盖！

### 2.2 注入门控与系统规则（`+ToolDefinitions.swift` & `+SystemPrompt.swift`）

1. **工具动态注入门控**（`AIChatViewModel+ToolDefinitions.swift` 调用 `updateAmadeusPerformTool(in: &tools)`，并在 `runAgentLoopCore` 每轮顶部随 `updateRAGTool` 一同刷新）：
   ```swift
   var amadeusPerformEligible: Bool {
       helperConfig == nil
           && sessionId != nil
           && sessionId == AIChatViewModel.activeSessionId
           && AmadeusSpeechService.shared.enabled
           && !hasCalledAmadeusPerformThisTurn
   }
   ```
   - `helperConfig == nil`：彻底隔离子代理（`delegate_task`），subagent 永不抢声。
   - `sessionId == AIChatViewModel.activeSessionId`：后台并发跑的其他会话不抢前台舞台与音频。
   - `!hasCalledAmadeusPerformThisTurn`：每轮用户提问最多成功/跳过调用一次；一旦 Hop 1 调用完毕，立即置 `true` 并从本轮后续 `tools` 移除，**结构性杜绝重复发声或死循环**。

2. **System Prompt 独立注入（不占用 `SoulStore` 用户配额）**：
   - `SoulStore.isOverLimit` 对用户 `SOUL.md` 有 `500 EN words / 800 CN chars` 硬上限；与 `ragSystemFragment` 一致，表演契约通过代码侧计算属性 `amadeusPerformSystemFragment` 拼接到 `userSystemPrompt` 末尾（`AIChatViewModel+AgentLoop.swift` 初始组装点 + `applyFallbackSwitch()` 中同步重建点，确保模型组切换时不丢失规则！）。
   - `amadeusPerformSystemFragment` 明确约束：
     1. 若需检索原作知识或执行 Shell/文件/浏览器等前置工具，**必须先完成所有信息获取工具**；
     2. 在全部信息准备就绪、**输出最终中文回复正文之前的最后一跳**，单独调用 `amadeus_perform`（不要在同一跳抢先输出中文长文），选择符合语气的 `emotion` / `motion` 并用 1~2 句 15~50 字纯日语口语编写 `summary`（严禁简体汉字、Emoji、括号动作说明；人名如“牧濑红莉栖/牧瀬紅莉栖/红莉栖/牧濑”须直接输出片假名 `マキセクリス` / `マキセ・クリス` / `クリス` / `マキセ`）；
     3. 客户端将在 `<1ms` 返回结果后立即让你输出中文正文；若返回 `status: "busy_skipped"`，严禁重试、轮询或向用户解释语音忙，直接输出中文正文即可。

### 2.3 双线并行时序与同跳混出兜底

```mermaid
sequenceDiagram
    autonumber
    actor User as 用户
    participant VM as AIChatViewModel (+AgentLoop / +SSEStream)
    participant Barrier as TurnCurtainBarrier (@MainActor)
    participant Cloud as 云端 LLM Provider
    participant TTS as SerialSynthesisWorker + AudioPlayer
    participant L2D as Live2DController + WebScene

    User->>VM: 发送消息 (重置 hasCalledAmadeusPerformThisTurn = false)
    Note over VM,Cloud: [可选 Hop 0] 模型先调用 search_vn_knowledge 等信息工具
    VM->>Cloud: Hop 1 请求 (tools 含 amadeus_perform)
    Cloud-->>VM: tool_use: amadeus_perform(emotion, motion, summary) [无前置文本]
    VM->>TTS: tryStartPerform() -> 获取 PerformLock
    alt PerformLock 空闲
        VM->>Barrier: 武装 TurnCurtainBarrier(pendingVisualCue)
        VM->>TTS: startUtterance(startPaused: true) + enqueueSynthesis(summary)
        Note over TTS: 后台串行队列合成首包 Chunk 0 (RTF 0.19~0.72)
    else PerformLock 已被上一轮占用
        Note over VM: 不武装栅栏, 不打断旧语音/旧神态
    end
    VM-->>Cloud: <1ms 返回 {"status": "accepted" | "busy_skipped"} (置 hasCalledAmadeusPerformThisTurn = true, 摘除工具)

    par Hop 2 云端中文流式生成与本地 TTS 首包合成并行重叠
        Cloud-->>VM: 流式 .textDelta (中文正文)
        VM->>Barrier: submitTextDelta(delta) -> 暂存 pendingText
    and
        TTS-->>Player: Chunk 0 入队 (userPaused = true, 不出声)
        Player-->>Barrier: onFirstChunkBuffered(utteranceID)
    end

    Note over Barrier: 会师条件满足: isAudioChunk0Buffered && isFirstTextDeltaArrived
    Barrier->>Barrier: 读取并钳位 outputLatency (0...250ms)
    Barrier->>Player: 1. player.resume() 扬声器出声 + 触发 onPlaybackStarted + 5Hz 时钟锚点
    Barrier->>L2D: 2. setExpression + playMotion + lipSyncStart/Chunk
    Barrier->>VM: 3. Flush pendingText 进 TextFadeAnimator + 闩锁置为 .opened
    Cloud-->>VM: 后续 .textDelta (绕过栅栏直接流式上屏)
    Cloud-->>VM: .done(.endTurn) -> 历史自然以标准 assistant(text) 收尾
    Player-->>VM: 全部 .dataPlayedBack 完成 -> 80ms 平滑闭嘴 + 原子释放 PerformLock
```

#### 同跳混出兜底（Same-Hop Fallback）
尽管 Prompt 与 Tool Schema 引导模型走 Tool-First，个别模型仍可能在同一跳内同时输出中文 `.textDelta` 与 `amadeus_perform` 调用：
1. 若 Hop 1 在收到 `amadeus_perform` 前已流式上屏中文正文（`currentAssistantHasNonEmptyText == true`），工具执行完毕后不再武装文本栅栏（直接以现成文字开闸同步触发音频与 Live2D 神态）；
2. 为消除此时多余的第 3 次/第 2 次 LLM 往返，在 `AIChatViewModel+AgentLoop.swift` 工具批持久化完成（`ChatStore.shared.appendMessages(batch)`）且检查仅含 `amadeus_perform` + 已有非空中文文本时：
   - 置 `hasCalledAmadeusPerformThisTurn = true`；
   - **保留并扩展 `RawMessage.internalBridgeText` 契约**（在 `ChatStoreModels.swift` 新增 `RawMessage.amadeusPerformanceBridgeText` 并加入 `RawMessage.internalBridgeTexts`），向 `agentHistory` 与 `ChatStore` 写入一条对 UI、Live Activity、Shortcuts、搜索及导出完全隐藏的 `.assistant` 内部桥接行，确保紧邻 `user(tool_result)` 之后历史结构完整，并由 `AIChatViewModel+Persistence.swift` 的 `droppingLegacyBridgeRows` 在后续请求按现有协议规范处理；
   - 置 `messages[msgIdx].isAwaitingModelResponse = false`、写入 `turnUsage` 与 `completedAt`，直接 `break` 结束本轮循环，绝不发起冗余追问请求。

---

## 3. 模块三：双向会师栅栏（`TurnCurtainBarrier`）+ 开闸即解耦单向闩锁 + 六大异常边界

### 3.1 `AmadeusAudioStreamPlayer` 静默预缓冲补全

针对宿主自持的 `src/ios/Agent/Amadeus/AmadeusAudioStreamPlayer.swift`（已由旧本地原型迁入主工程，推理层改由远程 SPM `gsv-apple` `GSVKit v0.1.0` 提供）实现关键流式播放与停机能力：

1. **`startUtterance` 支持静默预缓冲**：
   - 签名扩展为：`public func startUtterance(_ utteranceID: UUID, cancellationToken: AmadeusCancellationToken? = nil, startPaused: Bool = false)`；
   - 在 `stateCondition.lock()` 内初始化 `userPaused = startPaused` 及 `firstChunkBufferedNotified = false`；
   - 当 `startPaused == true` 时，`enqueueChunk` 正常将 Chunk 0（及开闸前算出的 Chunk 1..3，受 `maxPendingChunks = 4` 背压约束）调度至 `playerNode.scheduleBuffer(...)`，但因为 `shouldStartPlay = !userPaused && (!isPlaying || wasStarved)` 为 `false`，`playerNode.play()` **暂不触发**，`isPlaying` 与 `startedNotified` 均保持 `false`。
2. **新增 Chunk 0 入队就绪回调 `onFirstChunkBuffered`**：
   - 新增受 `callbackLock` 保护的 `public var onFirstChunkBuffered: (@Sendable (UUID) -> Void)?`；
   - 在 `enqueueChunk` 成功将 buffer 排入 `playerNode` 之后，若 `!firstChunkBufferedNotified`（在 `stateCondition` 锁内原子切换为 `true`），通过 `callbackQueue.async { cb(utteranceID) }` 通知上层音频首包已物理躺在播放器队列中，可随时零延迟出声。
3. **补齐 `resume()` 中触发 `onPlaybackStarted` 的 3 行通知**：
   - 当前 `AmadeusAudioStreamPlayer.swift` 的 `resume()`（L486-504）未检查 `startedNotified` 也未触发 `onPlaybackStarted`，会导致从 `startPaused = true` 开闸时上层收不到播放启动事件；
   - 修复如下（保持严格锁序 `controlLock -> stateCondition`）：
     ```swift
     public func resume() {
         var notifyStartedID: UUID? = nil
         controlLock.lock()
         stateCondition.lock()
         guard let uid = activeUtteranceID, userPaused else {
             stateCondition.unlock()
             controlLock.unlock()
             return
         }
         userPaused = false
         let shouldPlay = pendingBufferCount > 0 && !isStarved
         if shouldPlay {
             isPlaying = true
             if !startedNotified {
                 startedNotified = true
                 notifyStartedID = uid
             }
         }
         stateCondition.unlock()
         if shouldPlay {
             playerNode.play()
         }
         controlLock.unlock()

         if let uid = notifyStartedID, let cb = onPlaybackStarted {
             callbackQueue.async { cb(uid) }
         }
     }
     ```
4. **暴露只读原子繁忙态 `isBusy`**：
   - `public var isBusy: Bool { stateCondition.withLock { activeUtteranceID != nil && (isPlaying || pendingBufferCount > 0 || !producerFinished) } }`，供双阶段 `PerformLock` 原子查询。

### 3.2 `TurnCurtainBarrier` 状态机与同帧齐发机制

`TurnCurtainBarrier` 运行在 `@MainActor`，生命周期绑定单轮交互 `(turnID: UUID, sessionId: String, utteranceID: UUID)`：

```mermaid
stateDiagram-v2
    [*] --> Armed: Hop 1 收到 amadeus_perform 且拿到 PerformLock
    state Armed {
        [*] --> WaitingBoth
        WaitingBoth --> AudioReady: onFirstChunkBuffered (isAudioChunk0Buffered = true)
        WaitingBoth --> TextReady: 首个可见 .textDelta (isFirstTextDeltaArrived = true, 暂存 pendingText)
        AudioReady --> ReadyToOpen: 首个可见 .textDelta
        TextReady --> ReadyToOpen: onFirstChunkBuffered
    }
    Armed --> Opened: ReadyToOpen 触发 openCurtain() [单向闩锁]
    Armed --> FailedOrTimedOut: TTS 报错 OR >30.0s 超时
    Armed --> Cancelled: Hop 2 彻底报错(0字) / userDidCancel / 切会话 / 退后台
    Opened --> [*]: 音文彻底解耦, 后续 .textDelta 直出, 音频至 onPlaybackCompleted 释放锁
    FailedOrTimedOut --> [*]: 抛 transientNotice, 丢弃 pendingVisualCue, 仅 flush 正文, 取消音频释放锁
    Cancelled --> [*]: 静默丢弃缓冲音频与 pendingVisualCue, 释放锁
```

#### 开闸同帧齐发与延迟补偿细节
1. **为何在栅栏期间不提前创建空 `.text` block**：
   - 在 `AIChatViewModel+SSEStream.swift` 的 `.contentBlockStart(.text)` 与 `.textDelta` 中，若当前 `turnBarrier?.isHoldingText == true`：
     - 将 `.textDelta` 累积至 `barrier.pendingText`（并同步累计 `result.assistantText`，但**暂不向 `messages[msgIdx].blocks` 写入文字**，且在开闸之前保持 `messages[msgIdx].isAwaitingModelResponse = true`，使思考动画优雅过渡）。
     - 若 Hop 2 先产生 `.thinkingDelta`，`ThinkingBlockView` 正常实时展示思考过程；**`.thinkingDelta` 绝不触发 `isFirstTextDeltaArrived`**，只有真正的 `.textDelta` 才视为正文到达！
2. **`AVAudioSession.outputLatency` 补偿（钳位 `0...250ms`）**：
   - 在 `openCurtain()` 触发时读取当前路由硬件延迟：`let clampedLatency = min(max(AVAudioSession.sharedInstance().outputLatency, 0.0), 0.250)`；
   - 立即先调用 `player.resume()` 向 `AVAudioEngine` 提交播放指令（音频将在 `clampedLatency` 后抵达扬声器/蓝牙耳机振膜；`lipSync.ts` 已同步通过 `outputLatencySec` 对嘴巴开合做负预卷）；
   - 若 `clampedLatency > 0.015`（例如蓝牙耳机 `120–200ms`），经过可取消的 `Task.sleep(for: .seconds(clampedLatency))`（外放通常 `<20ms`，直接零等待）后，**在同一 `@MainActor` 帧同时执行**：
     - ① 确认播放已启动并确保 `startClockAnchorLoop` 以 `~5 Hz` 推流硬件时钟锚点；
     - ② 调用 `Live2DController` 执行缓存的 `pendingVisualCue`：先检查是否需 `resetExpression()`，再调 `setExpression(pairedExpression)` + `playMotion(motion)`（若非 `"none"`）+ 将已缓存的 `MouthEnvelopeChunk` 推入 `lipSync`；
     - ③ 将 `barrier.takePendingText()` 一次性写入（或按需触发 `.text` block 创建）并调用 `setStreamingTextBlockContent(..., requestScroll: true)`。
   - **与 `TextFadeAnimator` 的无缝衔接**：`setStreamingTextBlockContent` 通过 `SelectableMarkdownView` 的 `[AttachHotPath]` 自动触发 `TextFadeAnimator.scheduleAnimation(for:in:)`（`wordFadeDuration = 0.45s`、`staggerWindow = 0.10s`，若开闸瞬间累积超过 `maxAnimatedWords = 160` units 则按既有保护机制直接全不透明呈现避免卡顿），从第一句起呈现优雅的渐隐弹幕浮现效果。
   - **单向闩锁不可逆保证**：一旦 `state = .opened` 写入，后续一切超时定时器立即 `cancel()`，任何晚到的 `onSpeechFailed`（已开始出声后的异常除外，若播中途音频硬异常也仅静默闭嘴释放锁，绝不回滚已上屏正文）。

### 3.3 六大异常与边界规则全表

| # | 边界场景 | 状态迁移 | 客户端精确行为 | 核心代码落点 |
|---|---|---|---|---|
| **1** | **字比声快** | `WaitingBoth` → `TextReady` → `ReadyToOpen` → `Opened` | Hop 2 `.textDelta` 到达时暂存 `barrier.pendingText`（同时正常累加 `result.assistantText` 保证历史完整），暂不上屏。<br>- **长回复**：流进行中 Chunk 0 就绪即由 `onFirstChunkBuffered` 触发 `openCurtain()` 同帧齐发，随后 `.textDelta` 绕过栅栏直接流式刷新；<br>- **短回复**：SSE 流提前到达 `.done` 时，在 `processStreamEvents` 返回前执行 `await barrier.waitUntilOpen(timeout: .seconds(30.0))`，等 Chunk 0 到达后同帧齐发，随后结束本轮。 | `AIChatViewModel+SSEStream.swift`<br>`TurnCurtainBarrier.swift` |
| **2** | **声比字快**（Thinking 思考块 / 慢网） | `WaitingBoth` → `AudioReady` → `ReadyToOpen` → `Opened` | 本地 TTS 先完成 Chunk 0（甚至 Chunk 1..3），因 `startPaused = true`，PCM 静默躺在 `AVAudioPlayerNode` 队列（受 `maxPendingChunks = 4` / `~10.24s` 背压保护）；**Live2D 保持呼吸待机，严禁提前变脸或动嘴**。当首个可见 `.textDelta`（忽略 `.thinkingDelta`）到达瞬间，`isFirstTextDeltaArrived` 达成，立即 `player.resume()` 实现 **0ms TTS 推理延迟**同帧齐发。 | `AmadeusAudioStreamPlayer.swift`<br>`AIChatViewModel+SSEStream.swift` |
| **3** | **第 2 跳彻底报错**（0 字输出） | `Armed` / `AudioReady` → `Cancelled` | 若 Hop 2 网络崩溃/401/429/重试与 Fallback 全失败/`.refusal` / `userDidCancel`，导致 `processStreamEvents` 抛错或退出且 `isFirstTextDeltaArrived == false`：在 `runAgentLoopCore` 的 `defer` / `catch` 分支调用 `barrier.cancelAndDiscard()`：**静默丢弃** `AVAudioPlayerNode` 中未播音频、**严禁触发**缓存的 `pendingVisualCue`、**立即原子释放 `PerformLock`**。 | `AIChatViewModel+AgentLoop.swift`<br>`AmadeusSpeechService.swift` |
| **4** | **`.textDelta` 流到一半网络卡死 / 自动重试 / Group Fallback** | 保持 `Opened`（单向闩锁不回退） | 因开闸即彻底解耦：<br>- **语音线**：红莉栖正常说完已接受的 `summary`，结尾 `80ms` 平滑闭嘴并在硬件 `onPlaybackCompleted` 释放 `PerformLock`；<br>- **文本线**：`AgentLoop` 调用 `clearUncommittedStreamTail` 并进入 `streamWithAutoRetry` / `streamWithGroupFallbackUntilContent`；因 `hasCalledAmadeusPerformThisTurn == true`（`tools` 已摘除 `amadeus_perform`）且 `barrier.isOpened == true`，**不二次发声、不重置神态，新流直接上屏**；若模型切换触发 `applyFallbackSwitch()`，重建 `userSystemPrompt` 保持结构完整。 | `AIChatViewModel+AgentLoop.swift`<br>`AIChatViewModel+SSEStream.swift` |
| **5** | **TTS 合成异常或 `>30.0s` 超时**（严格遵循用户定稿要求） | `Armed` / `TextReady` → `FailedOrTimedOut` | 无论在等待首字期间发生合成报错（模型缺失、`FrontendError.emptyInput`、`emptyGeneration`、非有限音频、`engineStartFailed`），还是从实际合成开始（`onSynthesisStarted`）等待超时 `>30.0s`：<br>1. **界面抛出异常提示**：写入 `vm.transientNotice`（如 `"Amadeus 语音合成超时/异常，已切换纯文本显示"`，复用 `AIChatView+Banners.swift` 顶部 4 秒自动消失横幅）；<br>2. **仅开闸 flush `.textDelta` 正文**：立即把 `pendingText` flush 到气泡上屏，后续 `.textDelta` 直出；<br>3. **严禁将缓存的 `(emotion, motion)` flush 到 Live2D**：直接丢弃 `pendingVisualCue`，绝不向 `Live2DController` 发 `setExpression` / `playMotion` / `startLipSync`；<br>4. **立即取消音频、释放 `PerformLock`**：置位 `cancellationToken.cancel()`，调 `player.cancelIfActive(utteranceID:)` 清空队列，同步释放锁。 | `TurnCurtainBarrier.swift`<br>`AmadeusSpeechService.swift`<br>`AIChatView+Banners.swift` |
| **6** | **双阶段非抢占 `PerformLock` Busy 降级** | 不触发栅栏状态机 | 锁覆盖 **阶段 1（`synthesizing` 推理中）‖ 阶段 2（`pendingBufferCount > 0 || isPlaying` 播放排空中）**：<br>- **精确释放时机**：正常情况**仅在 `player.onPlaybackCompleted(utteranceID)`**（所有块 `.dataPlayedBack`）释放；异常中断在 `cancel()`、切/删会话、退后台或麦克风 `.capture` 抢占时同步释放。<br>- **Busy 降级**：当上轮锁尚未释放时，新轮 `amadeus_perform` 调用进入 `tryStartPerform()` 立即被拒绝：**绝不打断旧语音、绝不覆盖旧语音期的 Live2D 表情/动作**；工具 `<1ms` 返回 `{"status":"busy_skipped","reason":"Previous speech is still playing; finish your reply in text only without retrying or mentioning voice."}` 且 **`isError: false`**（防 `ToolLoopDetector` 误判）；不武装 `TurnCurtainBarrier`，置 `hasCalledAmadeusPerformThisTurn = true` 摘除工具；第 2 跳新文字**零延迟直接流式上屏**。 | `AmadeusStreamingCoordinator.swift` (`trySpeak`)<br>`AmadeusAudioStreamPlayer.swift` (`isBusy`)<br>`AmadeusSpeechService.swift`<br>`AIChatViewModel+AmadeusPerform.swift` |

---

## 4. 模块四：SwiftUI 直播间弹幕流界面

仅当用户在设置/聊天栏开启 **Amadeus Live2D 舞台模式** 时激活以下布局，常规聊天模式保持 `v1.15` 原生表现零回归。

### 4.1 `ZStack` 全屏舞台与键盘免疫布局

对比 `AIChatView.swift`、`AIChatView+MessagesArea.swift` 与 `AIChatView+InputBar.swift` 现有结构：

```text
ZStack (AIChatView 根容器)
├── [底层] Live2DWebView(controller: AmadeusSpeechService.shared.live2DController)
│          .ignoresSafeArea(.all)              // 全屏铺满安全区
│          .ignoresSafeArea(.keyboard)         // 关键：键盘弹起绝不压缩 WKWebView 高度！
├── [中层] VStack / ZStack (透明聊天叠加层，原 .background(ChatColors.background) 改为 .clear)
│          ├── topBanners (ScheduledTaskBanner + ChatSearchBar + errorBanner + transientNotice)
│          └── messagesArea (CollectionViewMessageListV3，内部 VC/CollectionView 背景本就为 .clear)
│                 └── [UIView.layer.mask] 原生 CAGradientLayer 面部渐进遮罩
└── [前景] ZStack(alignment: .bottom)   // 独立顶层，详见 §4.4.3（不得挂为文本容器的 overlay）
           ├── VStack(spacing: 0) { floatingToolPreview; inputBar }  // iOS 26+ 原生 Liquid Glass 胶囊（§4.4.1）
           └── inputPopupOverlay (Slash / @-mention 弹窗)
```

关键工程要点：
1. **`.ignoresSafeArea(.keyboard)` 硬约束**：若 `Live2DWebView` 不加 `.ignoresSafeArea(.keyboard)`，软键盘弹出时 SwiftUI 会压缩底层 `WKWebView` 的 `frame.height`，触发 `WebScene/src/scene.ts` 中的 `ResizeObserver`，导致 `character.layout` 重新计算 `scale` 把红莉栖缩小、重置视角并触发 150ms 后 `occluder` 重算闪烁。加上 `.ignoresSafeArea(.keyboard)` 后，红莉栖始终稳固站在屏幕全高位置，键盘仅抬起前景的 `inputBar` 与消息流。
2. **背景透明穿透**：`AIChatView.swift` 在 Amadeus 模式下将根视图 `.background(ChatColors.background)` 切换为 `.background(Color.clear)`；`NavBarModifiers.swift` 的 `.toolbarBackground` 与 `AIChatView+InputBar.swift` 底部的 `LinearGradient`（原采用 `ChatColors.background` 在浅色模式下为纯白）改为**透明或暗色微磨砂渐隐**，防止白色矩形削断红莉栖下半身实验服。
3. **稳定宿主生命周期**：共享的 `Live2DController` 由 `AmadeusSpeechService.shared` 长期持有，避免随单条消息刷新或 `.sheet` 弹出导致 `WKWebView` 重建触发 30s 重加载。

### 4.2 左对齐弹幕栏（`65%~72%` 宽度）与可读性底衬

为把画面中央至右侧让给红莉栖立绘（头肩居中，手臂摆动留白），Amadeus 模式下所有消息流化身为**左侧直播弹幕栏**：

1. **统一左对齐与列宽约束（竖屏 `65%~72%`）**：
   - 新增环境值/配置透传（例如 `amadeusDanmakuMode: Bool` 传入 `CollectionViewMessageListV3`、`CellStateBridgeV2`、`BridgedWholeMessageV3`、`BridgedAssistantBlockV3`、`BridgedAssistantHeaderV3`）：
   - **竖屏列宽**：取容器可用宽度的 **`68%`**（允许区间 `65%~72%`，如 `danmakuWidth = min(availableWidth * 0.68, 360)`；iPad/横屏常规宽度可设为 `min(availableWidth * 0.45, 420)`）；
   - **Assistant 行**：`BridgedAssistantHeaderV3`、`BridgedAssistantBlockV3`、`BridgedAssistantFooterV3` 将原本的 `.frame(maxWidth: maxWidth > 0 ? maxWidth : nil, alignment: .leading).frame(maxWidth: .infinity)` 改为在 Amadeus 模式下内层限制 `.frame(maxWidth: danmakuWidth, alignment: .leading)`，外层强制 `.frame(maxWidth: .infinity, alignment: .leading)`（**去除居中**）；
   - **User 行（`Views/Chat/ChatMessageViews.swift` `userRow`）**：原本通过 `HStack { Spacer(minLength: 60); VStack(alignment: .trailing) ... }` 靠右显示。在 Amadeus 模式下**移除前置 `Spacer(minLength: 60)`**，改为 `VStack(alignment: .leading, spacing: 6)` + 左对齐 `HStack` + `.frame(maxWidth: danmakuWidth, alignment: .leading)` + 外层 `.frame(maxWidth: .infinity, alignment: .leading)`。
2. **同步修正 `HeightMeasurement.swift`（防换行失配截断）**：
   - `MessageListV3Coordinator+HeightMeasurement.swift` 的 `measureUserBubbleHeight` 原先固定按 `cvWidth - 32 - 60 - 28 - withdrawButtonWidth` 计算；在 Amadeus 模式下必须同步按 `danmakuWidth - 32 - 28 - withdrawButtonWidth` 测算（且把 `danmakuMode` 纳入缓存 `key`），`estimateTextBlockHeight` 与 `BridgedAssistantBlockV3` 亦同口径缩窄 `width`，保证 `UICollectionView` 预估高度与自sizing 实际高度 0 误差！
3. **深色半透明底衬（对抗红莉栖白色实验服高亮度穿帮）**：
   - 红莉栖身着白色实验服，若直接白字浮空极易不可读。在 Amadeus 模式下：
     - Assistant `.text` 块与 Header：叠加深色半透明圆角底衬（`Color.black.opacity(0.55)` 配合微弱描边 `Color.white.opacity(0.12)`，圆角 `14pt`，内边距 `horizontal: 12, vertical: 8`），文本前景色锁定高对比浅白（`UIColor.white.withAlphaComponent(0.95)`）；
     - User 提问气泡：采用区分度高的深色冷青/炭灰半透明底衬（如 `Color(red: 0.10, green: 0.19, blue: 0.24).opacity(0.76)` 或 `Color(white: 0.14).opacity(0.78)` 配描边），既与角色回答区分开，又确保在 `#131313` 背景与白色衣领上均清晰锐利。

### 4.3 `WebScene` 面部高度计算 & UIKit 原生 `CAGradientLayer` 渐进 Mask

为了让弹幕历史向上滚动时不遮挡红莉栖的脸部与双眼，在屏幕高度维度施加随人物缩放比例动态变化的面部渐隐遮罩：

1. **`WebScene/src/character.ts` 屏幕 Y 比例计算与回传**：
   - 核查 `character.ts:106, 129-133`：模型锚点固定为 `(0.5, 1)`（底部中心对齐），布局计算 `scale = Math.min((width * 1.2) / originalWidth, height / originalHeight)`，`model.position.set(width / 2, height)`；
   - 因此角色画布在屏幕上的顶部坐标为 `modelTopY = height - originalHeight * scale`，总渲染高度 `modelSpanH = originalHeight * scale`；
   - 在 `layout(width, height)` 内（及首次 `attachCharacter` 后），结合红莉栖 `.moc3` 画布特征点归一化比例（或结合 Cubism `Drawable`/包围盒校验）计算屏幕归一化 Y 坐标（`0.0` = 屏幕顶，`1.0` = 屏幕底）：
     ```ts
     const modelTopY = height - originalHeight * scale;
     const modelSpanH = originalHeight * scale;
     // 经 Phase 2 真机截图校验标定的模型画布内下巴与锁骨位置比例
     const chinYRatio = clamp01((modelTopY + modelSpanH * CHIN_CANVAS_FRACTION) / height);
     const collarboneYRatio = clamp01((modelTopY + modelSpanH * COLLARBONE_CANVAS_FRACTION) / height);
     ```
   - 新增消息上报 `notifyNative({ type: 'metrics', chinYRatio, collarboneYRatio, width, height })`（在 `WebScene/src/main.ts` 派发）；
   - `Live2DController.swift` 在 `receive(_ message:)` 中新增 `case "metrics":` 分支，更新 `@Published private(set) var chinYRatio: Double` 与 `@Published private(set) var collarboneYRatio: Double`（默认兜底值如 `0.38` / `0.50`，并在变化超过 `0.005` 时刷新）。

2. **`messagesArea` 原生 `UIView.layer.mask`（`CAGradientLayer`）**：
   - **挂载位置**：在 `MessageListViewController`（`src/ios/Agent/MessageList/MessageListInfrastructure.swift`）的 `view`（即包裹 `collectionView` 的宿主 `UIView`）上安装 `private var amadeusFadeMaskLayer: CAGradientLayer?`，并在 `viewDidLayoutSubviews()` 中同步 `amadeusFadeMaskLayer?.frame = view.bounds`；
   - **为什么不用 SwiftUI `.mask`**：直接在 UIKit 容器 `view.layer.mask` 施加硬件加速 `CAGradientLayer`，不会打断 `UICollectionView` 60/120fps 滚动合成，无离屏渲染抖动，且**完全保留上下滚动查看历史消息的手势响应**；
   - **渐进节点配置**：
     ```swift
     // 顶部至下巴完全透明（脸部清透不挡五官）；下巴到锁骨平滑淡入；锁骨以下 100% 不透明清晰
     maskLayer.colors = [
         UIColor.clear.cgColor,
         UIColor.clear.cgColor,
         UIColor.white.cgColor,
         UIColor.white.cgColor,
     ]
     maskLayer.locations = [
         0.0,
         NSNumber(value: chinYRatio),
         NSNumber(value: max(chinYRatio + 0.04, collarboneYRatio)),
         1.0,
     ]
     ```
   - 当退出 Amadeus 模式时置 `view.layer.mask = nil`，零额外渲染开销。

### 4.4 Amadeus v2 舞台：Liquid Glass 构建、60/40 冷调 scrim、独立输入层与原生 `.sheet` 扩展（2026-11-21 修订，强制）

> 本节取代 4.1 树形图中「前景」层的旧挂载方式，以及此前「上拉 → 文本容器自绘 100% 全屏 + 暂停 Live2D」的方案。所有可调参数集中在 `src/ios/Views/Chat/AIChatView/Support/AmadeusStageSupport.swift` 的 `AmadeusStageLayoutConfig`（中文注释，逐项可手调）。

#### 4.4.1 iOS 26+ 全量 Liquid Glass 构建（强制）

1. **底部输入胶囊**：ChatGPT 风格窄长胶囊 `[ + ] [ 文本框（含内联 context-usage 提示）] [ 麦克风 ] [ 发送/停止 ]`，动作项一律为**裸 SF Symbol**（无圆底、无描边）。**`'/'` 按钮已移除**——在文本框键入 `/` 仍会弹出 Slash 菜单。
2. **材质**：`#available(iOS 26.0, *)` 时 `ComposerSurface` **无条件**使用原生 `.glassEffect(.regular, in: RoundedRectangle(cornerRadius: capsuleCornerRadius = 24, style: .continuous))` + 同形 `.clipShape`；单行高度 ≈ 44pt 时等效全圆角胶囊，多行 / 附件 chip 时保持 24pt 连续圆角并完整裁切（遵守 `[T-popup-white-patch]`：填充画在形状内，宿主层无矩形底色）。**严禁**在 iOS 26 上以 `isAmadeusBackgroundActive` 抢先分支改用手绘 `.ultraThinMaterial` + 黑色填充 + 白描边。Live2D 舞台下允许且仅允许使用原生 tint：`.regular.tint(scrimColor.opacity(capsuleGlassTintOpacity = 0.40))`（发送前 scrim 为 0% 时保证占位符与裸 SF Symbol 浮在白大褂上仍清晰）。与导航栏 Liquid Glass 控件（返回、`…`）同一材质体系。
3. **iOS 18 兜底**：仅 `< iOS 26` 保留降级分支——Live2D 舞台下为形状内 dark `.ultraThinMaterial` + `capsuleSmokedTintOpacity` 烟熏 + `capsuleBorderOpacity` 微光描边；常规模式保持 `v1.15` 原样（`ChatColors.inputBg` + 双阴影）。
4. **对比度**：Live2D 舞台激活时前景（含导航栏、输入胶囊、`PastableTextView`）运行于 `.dark` 配色；下方冷调 scrim 一直填充到屏幕底，使 Liquid Glass 折射暗色背景并呈现原生高光边缘，占位符与裸 SF Symbol 均保持清晰对比（发送前 scrim 为 0% 时同样依赖 dark 配色的玻璃自适应）。
5. **胶囊外边距**：`capsuleOuterHorizontalPadding = 24pt`（左右收窄，原 12pt）、`capsuleOuterTopPadding = 4pt`、`capsuleOuterBottomPadding = 2pt`（贴近底部安全区，原 8pt）。

#### 4.4.2 不可变底部文本区（`40% + 20pt` 下巴羽化对齐）与冷调深灰渐变 scrim（强制）

1. **布局、上移 `20pt` 下巴羽化与底部安全区穿透**：底部 UIKit 消息容器严格保持 **immutable（不可手动拉伸，无 `.sheet` 与顶部拖拽把手）**，高度固定为 `amadeusImmutableStageHeight = min(amadeusStageHeight, max(amadeusStageHeight * 0.40 + lowerStageExtraLiftPoints, minReadableHeight))`（其中 `lowerStageExtraLiftPoints = 20pt`、`minCollapsedStageHeight = 180pt`）：在 `874pt` 真机收起态（`amadeusStageHeight = 840pt`）下，容器高度为 `356pt`（顶边 `y = 484pt`），配合顶部 `stageListTopFeatherMaxPoints = 24pt` 羽化带（`y = 484 → 508pt`，上限 `stageListTopFeatherLocation = 0.08`）与 `stageListTopFeatherClearance = 20pt` 顶部净留白，羽化区正中精准穿过红莉栖下巴 `y ≈ 488pt` 且多留出阅读空间。底部穿透策略按键盘态解耦：
   - **Amadeus 舞台态**：从 `UIWindow.safeAreaInsets.bottom` 读取纯硬件底部安全区（Face ID 机型 34pt、SE/iPad 0pt，绝不混入软件键盘高度），结合弹性前景锚点的 `amadeusStageMaxY` 判定键盘是否遮挡底边——键盘收起时对 `CollectionViewMessageListV3` + `.mask` 施加 `.padding(.bottom, -hardwareBottomSafeArea)` 实现文字自然穿透 Liquid Glass 输入胶囊直达屏幕最底；键盘弹出时穿透量立即归零（`0pt`），容器与 scrim 以 `.easeOut(duration: 0.25)` 同步平滑避让键盘，浮动滚动/下载按钮无需额外安全区补偿。
   - **常规聊天页**：继续对列表 + `.mask` 使用 `.ignoresSafeArea(.container, edges: .bottom)`，同时 `applySubViewportCompensation` 同步计入 `cv.safeAreaInsets.bottom`。
2. **单例温复用 `WKWebView`（Option 1B）与零偏移防护**：`Live2DController` 持有唯一可复用的常驻 `WKWebView` 实例（配置 `scrollView.contentInsetAdjustmentBehavior = .never`、`scrollView.bounces = false`、`autoresizingMask = [.flexibleWidth, .flexibleHeight]`），`Live2DWebView` 仅作为轻量透明容器 `Live2DStageHostView` 在不同会话页间 reparent 该 `WKWebView`——切换或重进 session 不再销毁重建 WebView 或重新解析 `.moc3`（离开对话页仅 `pause` 至 0 FPS，进入即秒恢复）；仅在关闭 Amadeus / Live2D 开关或非对话态收到内存警告时调用 `destroySharedWebView()` 释放 WebGL 内存。`WebScene/src/scene.ts` 中 `attachCharacter` 统一走 `resize()` 并辅以 `window/visualViewport` resize 监听及 ticker 尺寸漂移守卫，根除偶发 `150pt` 上移。`AmadeusSpeechService.handleChatViewVisibilityChanged` 在 `!isVisible` 时仅当 `visibleSessionId == nil || visibleSessionId == sessionId` 才置 `isChatVisible = false`，避免跨 session 切换时旧页 `onDisappear` 误暂停新页。
3. **冷调深灰渐变 scrim（`AmadeusBackdropScrimView`）**：冷调蓝灰深石板色 `RGB(18, 23, 33)`（`scrimRed/Green/Blue`），全屏 `.ignoresSafeArea(.all)`，键盘收起态分界微抬 `0.02` 至 `restingScrimSplitRatio = 0.58`（精准承接 `+20pt` 后列表羽化终点 `508pt ≈ 0.581 * 874`，同时 `0.00–0.48` 完全不遮挡红莉栖五官）：

   | y | 0.00–0.48 | 0.51 | 0.545 | 0.58 | 0.61 | 0.745 | 0.875 | 1.00 |
   |---|---|---|---|---|---|---|---|---|
   | opacity | 0 | 0.14 | 0.36 | 0.56 | 0.66 | 0.76 | 0.88 | 0.90 |

   - **键盘弹出平滑上延**：键盘弹出（`isAmadeusKeyboardCoveringBottom == true`）使底部列表顶边上移至 `listTopGlobalY` 时，`amadeusScrimSplitRatio` 随 `.easeOut(duration: scrimKeyboardTransitionDuration = 0.25)` 同步上移至 `min(0.58, listTopGlobalY / windowHeight)`，`scrimStops(forSplitRatio:)` 将羽化段提前 `scrimFeatherLeadRatio = 0.10` 并按上移深度平滑加深上部压暗（保证文字抬升至高亮角色面部/发丝区域时仍清晰可读），在任意屏高下严格保持 `y` 单调不减并连续填充至 `y = 1.0`。
4. **Send 驱动浮现**：发送前空白启动页（`!isAmadeusLowerMaskRevealed`）scrim 为 `0%`（Live2D 100% 无遮挡）；`performSend` / `performEnqueue` 以 `.easeOut(duration: firstSendMaskEaseOutDuration = 0.38)` 将 `isAmadeusLowerMaskRevealed` 置真，scrim 以单次合成器 opacity 动画整体浮现。进入已有消息的会话时直接为已浮现态；会话被清空时复位为 0%。

#### 4.4.3 `floatingToolPreview` + `inputBar` 独立顶层 `.overlay` 与 `24pt` 严格等宽（强制）

```text
Color.clear（弹性前景尺寸锚点，严格等于键盘上方可用视口，零子视图膨胀反馈）
├── .overlay(alignment: .bottom) → Layer 1: amadeusStageMessagesContainer（Live2D 下严格 immutable 40% + 20pt，顶部 24pt 羽化）
│                                  └── messagesArea（唯一单实例，无把手条、无 .sheet）
└── .overlay(alignment: .bottom) → Layer 2: chatComposerLayer（独立顶层，绝不被 Layer 1 顶出视口或压入键盘后）
                                   └── ZStack(alignment: .bottom)
                                       ├── 点击外部关闭菜单的 catcher（菜单打开时）
                                       ├── VStack(spacing: 0) { floatingToolPreview; inputBar }（统一水平外边距 24pt，1:1 等宽对齐）
                                       └── inputPopupOverlay（Slash / @-mention，底边贴 inputBar 顶边）
（外层再挂 simultaneousGesture / 加载卡片 / SessionLockGateOverlay，锁屏遮罩仍覆盖输入层）
```

- **等宽对齐**：`floatingToolPreview`（`AIChatView+MessagesArea.swift`）与 `inputBar`（`AIChatView+InputBar.swift`）共同使用 `AmadeusStageLayoutConfig.capsuleOuterHorizontalPadding`（`24pt`）与 `maxContentWidth` 约束，`FloatingToolBar` / `ToolStatusBar` 内部不附加额外水平外边距，保证上方工具栏胶囊与下方 Liquid Glass 输入胶囊左右边缘 1:1 严丝合缝等宽。
- **禁止**再把输入层作为 `.overlay(alignment: .bottom)` 挂在文本容器上：文本容器在 `.ignoresSafeArea(.container, edges: .top)` 父层中被拉伸时，其底边越出屏幕会把工具栏与输入框一起拖出可视区（2026-11-21 真机截图一）。
- `messagesArea` 与 `chatComposerLayer` 均为页面内**唯一常驻单实例**（已彻底移除 `.sheet(.large)`、拖拽把手与双实例交接逻辑），`PastableTextView` / `inputFocused` / `inputBarHeight` 与 `CollectionViewMessageListV3` 状态回调永不发生所有权切换或键盘重弹冲突。

#### 4.4.4 极简定稿边界：零 `.sheet`、零拖拽把手、Live2D 持续运行（强制）

1. **严格 Immutable**：不挂载 `.sheet(.large)`、`AmadeusSheetPullBar`、`AmadeusSheetLifecycleProbe`、`AmadeusTranscriptSheetStyle` 或任何底部容器拖拽/双击缩放手势（`onPullDownAtTop: nil`、`onPullUpAtBottom: nil`），彻底消除手势竞争与布局复杂度，用户专注在上下分离的舞台与羽化消息流内阅读交互。
2. **Live2D 持续运行**：全过程绝不暂停 `Live2DWebView`（不调用 `setFullscreenOverlayPaused(true)`），角色始终原位呼吸、表情与口型照常播放。

#### 4.4.5 导航栏 `…` 重复修复（`[T-ios-navbar-menu-duplicate]`）

1. `AmadeusForegroundColorSchemeModifier` **禁止**以 `if active { … } else { content }` 包裹页面：`_ConditionalContent` 翻转会重建整个前景子树（含 `ChatNavMenuBarItemInstaller`），产生第二个 `UIBarButtonItem`，在同一 Liquid Glass 胶囊内显示 `[ …  … ]`。改为无条件 `content.environment(\.colorScheme, active ? .dark : parentColorScheme)`，视图身份永不改变。
2. `AIChatView.init` 以 `AmadeusSpeechService.shared.live2DBackgroundEnabled` 直接播种 `isLive2DBackgroundActive`（与语音 TTS 开关解耦，确保纯视觉模式或未导入语音包时首帧即显示数字墙 / Live2D 舞台）。
3. `ChatToolbarHost` 与 `ChatNavMenuBarItemInstaller.Coordinator`（`[T-ios-navbar-ghost-trailing]`）：当 `showsTrailing == false` 时 `ChatToolbarHost` 使用纯 `.principal`-only 的 `.toolbar` 分支，彻底消除条件 `ToolbarItem(placement: .topBarTrailing)` 在 iOS 26 上桥接出不可见幽灵占位 item 的可能；同时 `ChatNavMenuBarItemInstaller.Coordinator` 除原有 `tag = 0x4D4E_4D55` 弱-弱表所有权约束外，强制将 `navItem.rightBarButtonItems` 收敛为唯一 `[item]` 并清空多余 `navItem.trailingItemGroups` 后触发 `navigationBar?.setNeedsLayout()`，确保标题在 `<` 与 `…` 之间严格居中。


---

## 5. 模块五：红线 #3 曲线隔离与宿主工程约束

> **架构演进说明**：本节原初记录了基于本地 `AmadeusCore`、`AmadeusPrototype` 与 `Minis.xcodeproj` Folder Reference 的早期打包方案。现行仓库已由 **`src/ios/Amadeus.xcodeproj`**、**远程 SPM `gsv-apple`** 与 **`AmadeusPackStore`（应用内三类资源包热导入）** 全面替代，详情请以 [open-source-consolidation-plan.md](open-source-consolidation-plan.md) 为准。

### 5.1 Live2D 驱动接口补齐与红线 #3 修复

#### 5.1.1 `Live2DController.swift` 与 `main.ts` 接口补齐
1. `Live2DController.swift` 新增：
   ```swift
   func playMotion(_ group: String, index: Int = 0) {
       guard isReady, isActive, motions.contains(group) else { return }
       dispatchCommand(["type": "motion", "group": group, "index": index])
   }

   func resetExpression() {
       guard isReady else { return }
       dispatchCommand(["type": "resetExpression"])
   }

   /// 播放结束空闲 2.0s 后自动由 `AmadeusPerformanceScheduler` 调度复位身体动作为默认 `neutral`（不重置当前面部表情，保留会话内神态延续）。
   func resetMotionToNormal(expectedGeneration: UInt64? = nil) {
       if let expectedGeneration, expectedGeneration != webGeneration { return }
       guard isReady, isActive else { return }
       playMotion(group: "neutral", index: 0)
   }

   /// 新开/切换会话或清空聊天时调用：若当前 `emotion`（`currentExpression != nil`）或 `motion`（`currentMotionGroup != "neutral"`）
   /// 任一偏离默认值，则原子将表情与动作同时复位为默认态（`resetExpression()` + `playMotion("neutral", 0)`）；均为默认态时零派发。
   func resetToDefaultIfNeeded() {
       guard isReady, isActive, !isAtDefaultEmotionAndMotion else { return }
       resetExpression()
       playMotion(group: "neutral", index: 0)
   }
   ```
2. `WebScene/src/main.ts` 的 `NativeCommand` 联合类型与 `dispatch` switch 新增 `case 'resetExpression': character?.resetExpression(); return { accepted: true };`（`character.ts:172` 已实现 `resetExpression()` 但 `main.ts` 尚未导出，Phase 2 需补齐）。

#### 5.1.2 `WebScene/src/character.ts` 红线 #3 双重修复
实查 `红莉栖.model3.json` 全部 10 个 `.exp3.json` 与 15 个 `.motion3.json` 已证实两处并发缺陷：
1. **空闲态嘴部强制闭死（根除 `ParamMouthOpenY` 泄漏与 `0.1053` 残值卡嘴）**：
   - `random1..5` 与 `surprise` 均含 `ParamMouthOpenY` 曲线（其中 `random1` 末帧停在 `0.1053`），且 `character.ts:117` 原先在 `!isLipSyncActive && mouthOpenness <= 0.001` 时直接 `return`，导致短语音先于动作播完时角色无声张嘴，动作播完后 `saveParameters()` 更会把嘴永久卡在 `0.1053` 微张状态；
   - **修复**：移除提前 `return`，每帧 `beforeModelUpdate` 强制执行全覆盖写入：
     ```ts
     const onBeforeModelUpdate = () => {
       const coreModel: unknown = model.internalModel.coreModel;
       if (!hasParameterSetter(coreModel)) return;
       const targetOpen = (isLipSyncActive || mouthOpenness > 0.001) ? mouthOpenness : 0;
       coreModel.setParameterValueById('ParamMouthOpenY', targetOpen);
     };
     ```
2. **剥离动作层 `ParamMouthOpenY` 与 `ParamMouthForm` 叠加污染**：
   - 除 `neutral` 外，其余 14 个 `.motion3.json` 均带有 `ParamMouthForm` 曲线（如 `random1` 最高 `2.278`、末帧 `1.895`），由于 `.exp3.json` 全部采用 `Blend: "Add"`，动作叠加表情会导致 `angry`（`-1.0`）与 `discontent`（`-0.2458`）嘴角被扭曲成微笑；
   - **修复**：在 `WebScene/src/character.ts` 模型初始化完成、加载动作（`CubismMotionManager` 创建/解析 motion 曲线或通过 `loadMotion` 钩子剔除 `motion._motionData.curves` 中 `id === 'ParamMouthOpenY' || id === 'ParamMouthForm'` 的曲线轨道，仅保留头/身体/手臂/眼神参数），使 `ParamMouthForm` **100% 由 `expression` 独占主导**；若从非中性表情切换回 `neutral`（`neutral.exp3.json` 仅设 `Param16=1.0` 双手交叉，不清除其它 `Param*`），先调用 `resetExpression()` 清除前序表情权重。
   - 修改 `WebScene/src/` 后，在 `Amadeus_Speech_Live2D/live2ddemo/WebScene` 执行 `npm ci` 并运行 `./scripts/sync-web.sh` 重新编译同步裸背景壳层至 `src/ios/Resources/WebResources/`。

### 5.2 宿主工程配置与 iOS 26 MIL 负轴保护

| 约束项 | 具体要求与落点（`src/ios/Amadeus.xcodeproj/project.pbxproj`） |
|---|---|
| **Deployment Target 升级** | 将 **`Amadeus` 主 Target** 的 `IPHONEOS_DEPLOYMENT_TARGET` 从 `16.0` 升至 **`18.0`**（匹配 `gsv-apple` `GSVKit` `.iOS(.v18)` 与 Core ML `MLState`/多功能模型硬性要求；无需强升 `26.0`，iOS 26 API 继续由 `#available(iOS 26.0, *)` 保护）。 |
| **Swift Package 接入** | 在 `Amadeus.xcodeproj` 中通过远程 SPM 依赖引入 `https://github.com/Tina-KameHame/gsv-apple.git`（`upToNextMinorVersion` `0.1.0`），**仅链接产品 `GSVRuntime` / `GSVBackendCoreML` / `GSVFamilyVITS` / `GSVFrontendJA` 到 `Amadeus` 主 Target**（勿链入 Share/FileProvider/Widget 扩展）。`OpenJTalk.xcframework` 由 `gsv-apple` 远程 `.binaryTarget` 自动拉取并校验 SHA-256。 |
| **零资产宿主与热导入** | 仓库主工程不静态打包角色音频、Live2D 模型或 RAG 语料：仅随 App 打包纯代码数字墙壳层 `src/ios/Resources/WebResources/`；三类可选资源包（`.gsvbundle` 语音包、Live2D 角色包、RAG 知识包）均通过 `AmadeusPackStore` 在 `Documents/AmadeusPacks/` 运行时热导入与校验（早期基于 `AmadeusPrototype` Folder Reference 的本地挂载方式已废弃）。 |
| **禁裸重编 `.mlmodelc`** | **严禁**用未打补丁的原始 `.mlpackage` 重新编译覆盖 `.gsvbundle/models/*.mlmodelc`！必须原封保留当前已通过负轴静态转正补丁（`negative_axis_ops == 0`）的预编译 `.mlmodelc` 目录，否则 iOS 26 真机端 MPSGraph MLIR 会在 `priorModel.prediction` 触发 `axes in perm tensor must be unique, axis 1 is repeated` 断言崩溃。 |
| **Static Check / 单测同步** | 若新增 `AIChatViewModel+AmadeusPerform.swift` 等拆分文件，须按 `AIChatViewModel.swift` 头部规则将该文件名加入 `MinisTests/Standalone` 的 `chatViewModelSource()` 列表中；V3 新增文件放入同步文件夹 `CollectionViewMessageListV3/` 并遵循 `MessageListV3` 命名前缀避免重名。 |

### 5.3 `AudioSessionCoordinator` 统一仲裁与防 `0x8BADF00D` 死锁

1. **剥离 `AmadeusAudioStreamPlayer` 私自操作 `AVAudioSession`**：
   - 在 `AmadeusAudioStreamPlayer` 新增 `public let manageAudioSession: Bool`（OpenMinis `AmadeusSpeechService.shared` 初始化时传入 `false`）；
   - 当 `manageAudioSession == false` 时，跳过 `init` 与 `enqueueChunk` 内对 `Self.configureAudioSessionIfNeeded()` 的同步调用，彻底根除主线程阻塞等待 `mediaserverd` 同步 XPC 回复触发 `0x8BADF00D` 看门狗强杀的风险！
2. **全权委托 `AudioSessionCoordinator.shared`**：
   - `AmadeusSpeechService.shared` 在开闸/准备起播时调用 `AudioSessionCoordinator.shared.begin(.replyTTS)`（通过异步串行 `sessionQueue` 切换为 `.playback/.spokenAudio/.duckOthers`），播完 `onPlaybackCompleted` 或 `stopAll()` 时调用 `AudioSessionCoordinator.shared.end(.replyTTS)`；
   - 订阅 **`AudioSessionCoordinator.replyTTSPreemptedNotification`**（用户在聊天内点击播放音频/视频附件）与 **`VoiceModePreference.shared.$isCapturing`**（用户按住麦克风录音，`.capture` 优先级最高），一旦触发立即执行 `stopAll()`、闭嘴并原子释放 `PerformLock`；
   - 保留对 `AVAudioSession.interruptionNotification`（`.began`）、`routeChangeNotification`（`.oldDeviceUnavailable` / `.newDeviceAvailable`）、`.AVAudioEngineConfigurationChange` 与 `mediaServicesWereResetNotification` 的响应，统一收口释放 `PerformLock`（避免设备拔出耳机或来电后引擎停摆导致锁永久卡死）。

### 5.4 Jetsam 内存防护与全生命周期清理

宿主进程同时存在 **E5 RAG（`448.38 MiB` `E5SmallFP32.mlpackage`）** + **Amadeus（`~189.42 MiB` 常驻起步，4+6+6 桶只增不减）** + **iSH Linux 沙盒** + **Live2D WebGL**，总本地资源近 `~885 MiB`，存在显著 Jetsam 压力：

1. **桶缓存 `unload()` 与内存警告清理**：
   - 在 `AmadeusSynthesizer`（由 `cacheLock` 保护）新增 `public func unloadBucketCaches()`（清空 `prefillCache`、`priorCache`、`flowCache` 字典释放未用多功能 `MLModel` 实例，保留轻量的共享 `gptStepModel` 与 `waveModel`）与 `SerialSynthesisWorker.unloadCaches()` / `unloadSynthesizer()`（在 `inferenceQueue` 串行队列执行，安全等待当前句子结束或取消后释放，避免与 Core ML 预测竞态）；
   - `AmadeusSpeechService.shared` 监听 `UIApplication.didReceiveMemoryWarningNotification`：立即触发 `unloadBucketCaches()`，若当前处于空闲态（`!isBusy`）且后台长时间未使用，可进一步释放 `synthesizer` 实例，并在下次对话时透明懒加载；关闭 Amadeus 开关时在当前活跃轮次收尾后彻底卸载（对齐 `CharacterRAGService` 的生命周期管理模式）。
2. **全生命周期停止与 `PerformLock` 释放矩阵**：

| 生命周期触发点 | 代码落点（`src/ios/`） | 精准清理动作 |
|---|---|---|
| **用户点击停止（Stop）** | `Agent/Chat/AIChatViewModel+Cancel.swift` (`cancel()`) | 调 `AmadeusSpeechService.shared.stopIfOwnedBy(sessionId: sessionId)`（`cancel()` 原本不停止 TTS，必须显式补充！），取消合成令牌、清空音频、丢弃未开闸 `TurnCurtainBarrier`、闭嘴并立即释放 `PerformLock`。 |
| **草稿转正 / 会话 ID 变化** | `Agent/Chat/AIChatViewModel.swift` (`sessionId` `didSet`) | 若 `oldValue != nil && oldValue != sessionId`，按 `oldValue` 释放旧归属表演；若为 draft `nil -> newSid` 转正，同步迁移或保持归属权不误杀。 |
| **离开页面 / 切换前台会话** | `Views/Chat/AIChatView/AIChatView.swift` (`onAppear` / `onDisappear`)<br>`Agent/Chat/ChatLifecycleSupport.swift` (`ViewModelCache.remove`) | `AIChatView.onDisappear` 或切换至新会话导致 `AIChatViewModel.activeSessionId` 变更时，调 `AmadeusSpeechService.shared.stopIfOwnedBy(sessionId: oldSid)`；`ViewModelCache.remove(sessionId:)`（删除会话）同步触发 `removed.cancel()` 连带释放。 |
| **App 退后台 / 回前台** | `MinisApp.swift` (`handleScenePhaseChange`) | `.background`（及长时间 `.inactive`）：调用 `AmadeusSpeechService.shared.handleSceneActiveChanged(false)` → `live2DController.setActive(false)` 暂停 PixiJS `app.ticker`（防后台 GPU 渲染触发 iOS SIGKILL）并 `stopAll()` 释放 `PerformLock`；`.active`（经 `await Task.yield()` 避开视图重建窗口）调用 `live2DController.setActive(true)` 恢复呼吸渲染。 |
| **Settings 配置开关** | `Views/Settings/SettingsSheet.swift` + `Views/Settings/AmadeusSettingsSection.swift` | 参考 `RAGSettingsSection.swift` 风格接入 `SettingsSheet.swift`（保留并对齐 `RAGSettingsSection()` 与 `SyncV2Bootstrap.isCloudAvailable` 守卫）：提供「启用 Amadeus 语音与 Live2D」、「Live2D 直播间弹幕界面」开关、当前模型与桶缓存状态展示、以及手动卸载模型释放内存入口。 |

---

## 6. Phase 2 实施清单与验收基准

### 6.1 模块拆分与文件落点清单

1. **`Amadeus_Speech_Live2D` 最小增量改造**：
   - `src/ios/Agent/Amadeus/AmadeusAudioStreamPlayer.swift`：宿主专属流式播放器，支持 `manageAudioSession: Bool`、`startUtterance(..., startPaused:)`、`onFirstChunkBuffered`、`resume()` 首播通知、`isBusy` 与 `shutdownEngine(cancelActiveToken:)`；
   - `src/ios/Agent/Amadeus/AmadeusJapaneseFrontend.swift`：封装 `GSVFrontendJA.JapaneseOpenJTalkFrontend`，前置 19 种简繁日角色专词片假名与 Steins;Gate ASCII 缩写最长匹配规则，并接收基于全音色最坏预算计算的 `maxTargetPhones: P_bundle`；
   - `src/ios/Agent/Amadeus/AmadeusSpeechService.swift`：接入 `GSVKit` `SerialSynthesisWorker<VITSPipeline<...>>`，提供两档缓存回收、可取消预热与 `AmadeusPackStore` `PackLease` 热切换；
   - `live2ddemo/WebScene/src/character.ts` & `main.ts`：修复红线 #3（空闲强置 `ParamMouthOpenY = 0`、剥离动作 `ParamMouthOpenY`/`ParamMouthForm` 曲线）、新增 `resetExpression` 命令及 `layout()` 上报 `metrics(chinYRatio, collarboneYRatio)`，运行 `sync-web.sh` 刷新 `WebResources/`。
2. **OpenMinis 新增 Amadeus 核心层（建议置于 `src/ios/Agent/Amadeus/`）**：
   - `AmadeusSpeechService.swift`（`@MainActor` App 级单例，持有 `SerialSynthesisWorker`、`AmadeusAudioStreamPlayer(manageAudioSession: false)`、`AmadeusStreamingCoordinator`、`Live2DController`、双阶段 `PerformLock`、`AudioSessionCoordinator` 集成、内存警告与前后台生命周期管理）；
   - `TurnCurtainBarrier.swift`（双向会师状态机 + `outputLatency` 0...250ms 钳位补偿 + 30.0s 超时/`transientNotice` 保护 + 开闸单向闩锁）；
   - `Live2DWebView.swift` & `Live2DController.swift` & `LocalWebResources.swift`（从原型迁移至 `src/ios/` 并补齐 `playMotion`、`resetExpression`、`metrics` 解析）；
   - `src/ios/Agent/Chat/AIChatViewModel+AmadeusPerform.swift`（`AmadeusPerformTool` 定义、门控、System Prompt 片段、`<1ms` 分发器、`PerformLock` 交互）；
   - `src/ios/Views/Settings/AmadeusSettingsSection.swift`（设置页接入 `SettingsSheet.swift`）。
3. **OpenMinis 既有 `v1.15` 文件接线修改**：
   - Tool 与静默化：`ChatModels.swift`、`ChatStoreModels.swift`（`RawMessage.amadeusPerformanceBridgeText`）、`ChatStore+SessionList.swift`、`RawMessage+Conversion.swift`、`AIChatViewModel+ToolDefinitions.swift`、`+ConcurrentTools.swift`、`+SSEStream.swift`、`+AgentLoop.swift`、`+Speech.swift`、`+Persistence.swift`、`+BackgroundTask.swift`、`+Cancel.swift`、`+DebugDumps.swift`、`+Lifecycle.swift`、`AIChatViewModel.swift`、`SubAgentTermination.swift`；
   - 弹幕流 UI 与 Mask：`CollectionViewMessageListV3`（`+Snapshot.swift`、`+CellConfiguration.swift`、`+HeightEstimation.swift`、`+HeightMeasurement.swift`、`Cells/BridgedWholeMessageV3.swift`、`Cells/BridgedAssistantBlockV3.swift`、`Cells/BridgedAssistantHeaderV3.swift`、`Search/ChatSearchUnits.swift`、`ToolFoldPlanner.swift`、`MessageListInfrastructure.swift`）、`AssistantBlockView.swift`、`ChatMessageViews.swift`、`ToolLiveSheet.swift`、`AIChatView.swift`、`AIChatView+MessagesArea.swift`、`AIChatView+InputBar.swift`、`MinisApp.swift`、`SettingsSheet.swift`、`Amadeus.xcodeproj/project.pbxproj`。

### 6.2 验证与回归门禁标准

1. **宿主独立 Swift 6 生命周期与打包单测**：`swift src/ios/MinisTests/Standalone/AmadeusPerformLifecycleTests.swift` 与 `swift src/ios/MinisTests/Standalone/AmadeusPackStoreAndLifecycleTests.swift`，覆盖专词片假名与缩写预归一化、`startPaused` 静默预缓冲、`onFirstChunkBuffered`、`resume()` 触发 `onPlaybackStarted`、30.0s `TurnCurtainBarrier`、三包 `PackLease` 热切换、三模块解耦门控与 RAG `.standby` 内存协同。
2. **宿主静态与工程检查**：
   - `xcodebuild -project src/ios/Amadeus.xcodeproj -scheme Amadeus -configuration Debug -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build` 必须 `BUILD SUCCEEDED`；
   - `cd Amadeus_Speech_Live2D/live2ddemo/WebScene && npm run test` 全量通过；
   - 自建 `.gsvbundle` 语音包内 `models/*.mlmodelc/model.mil` 负轴算子数必须为 `0`。
3. **真机集成验收矩阵（覆盖 6 大边界 + 弹幕 UI）**：
   - Tool-First 短回复（字比声快 30.0s 内会师）、长思考块（声比字快零延迟齐发）、第 2 跳断网 0 字（无声无神态释放锁）、流中途切模型重试（不二次发声）、强制触发超时/异常（弹出 `transientNotice` 仅出文字、Live2D 严禁变脸）、连发两句触发 `busy_skipped`（旧语音不被打断、新文字直出）；
   - 键盘弹起不压缩红莉栖舞台、左对齐 65%~72% 弹幕在白色实验服上高对比可读、向上滚动至下巴/锁骨上方平滑渐隐消散、拔耳机/麦克风录音/退后台立即释放 `PerformLock` 与硬件资源。

## 7. 连续工具调用与多段表演（Phase 2 接线补充，2026-11-20）

**适用范围。** 第 2、3、6 节仍描述单次 `summary` 调用及 `busy_skipped` 的原有路径。本节记录宿主接入多段表演时的调度约定，列出的验收项待验证。工具定义与宿主同时支持扩展时才启用下述队列语义。旧格式可在入口映射为单段 `final`。调度策略属于 OpenMinis，模型导出和通用语音 SDK 无需理解聊天轮次或角色表情。

### 7.1 一轮内的文字与表演

- 工具前及工具间的进度文字立即上屏。模型可另行提交 `kind: progress` 让角色开口；工具返回表示宿主已处理请求，后续 bash、检索或模型请求继续推进。
- 最终表演使用 `kind: final`，每个逻辑轮次最多接受一份。`segments[]` 按台词顺序携带日语文本、情绪和可选动作，沿用第 2 节的路由及白名单。短句范围按段约束；入口还应限制总段数与总文本长度。一次调用内从 `angry` 切到 `normal` 仍属于同一份表演。
- 扩展路径允许多次进度调用，接受最终表演后关闭本轮表演入口。按逻辑轮次和工具调用身份去重，覆盖重试、fallback 和历史恢复。同一工具结果重放只恢复记录。原有“一次调用即摘除工具”的门控继续适用于旧路径。

### 7.2 播放权、推理与两处缓冲

| 由谁管理 | 拥有什么 | 何时交接 |
|---|---|---|
| 宿主串行调度器 | 当前表演的播放权（`PerformLock`）及最多一份待播表演 | 预留播放权后，即使首包尚在推理也有明确所有者。处理完成事件时，在同一次串行操作内核对身份、结束当前项并选中下一项。多段表演内部换句保留播放权。无需跨推理、播放或 `await` 持有线程互斥锁。 |
| 推理 worker | 同一引擎一次执行一个合成任务 | 优先供完当前需播放的段。当前段推理结束、播放器仍在排空尾音时，可用同一 worker 准备下一段。预推理走 PCM 生成入口；顶层 `speak()` 带有开始或切换播放的副作用。 |
| 应用侧待播缓冲 | 下一段的 PCM、嘴型曲线和情绪提示，受样本数或时长上限约束 | 可替换的进度尾句留在这里。替换或取消时整组丢弃并唤醒等待缓冲空位的生产者。 |
| 原生播放器 | 已决定连续播放的 PCM 块，按序交给 `AVAudioPlayerNode` | 播放权和首包均就绪才播放。段界以实际样本位置标记，网页按播放时钟在段首切表情、动作与嘴型。断粮期间闭嘴并保留播放权，恢复时跟随实际进度。 |

**替换规则。** 新进度可以替换尚未开播的旧进度；已开播时保留当前句，只留最新一份待播进度。最终表演取代待播进度，当前进度中尚未提交播放的尾句可撤销。同轮最终表演的各段依次播完。调度器须区分“应用侧可撤回”和“已交给播放器且可能即将出声”，后者按已承诺播放处理，避免为撤一个尾句而截断当前句。

**正文栅栏与竞态防护。** 最终表演能立即取得播放权时，沿用第 3 节首包与最终正文会合的规则；只有最终调用之后的有效正文才算首字。最终表演需要排队时，正文直接显示。排队等待、推理首包等待分别计时，避免把上一句正常播放误报为合成超时。音频失败时正文仍可完成，撤销该项待发的表情与嘴型：
- **末块完成回调竞态防护**：当 A 末块已播完并调用 `markProducerFinished`、`onPlaybackCompleted(A)` 仍在异步回调队列途中收到 B 时，播放器拒绝向已关闭的 `producerFinished` 句柄追加音频，调度器立即旋转到新的播放器 `utteranceID`（保持 `PerformLock` 与 `AudioSession` 持有，保留 A 结束时间戳供 300ms 自适应间隔计算，候选回调按 `StreamSession.sessionToken` 绑定而不被旧句柄失配丢弃），确保 B 完整播完且令牌永不泄漏。
- **首包前失败保底接续**：当活跃 `progress` 段在产出 Chunk 0 前合成报错（无武装栅栏）且后方已排队 `final` 或后续段时，保留 `PerformLock` 与 `AudioSession` 并立即将下一段接力为活跃段开始合成；若当前句柄尚未调度任何样本（`cumulativeScheduledSamples == 0`），不额外插入 300ms 人为静音垫片。

### 7.3 例子与生命周期边界

| 时间顺序 | Agent 与文字 | 当前播放权 / 待播位 / 推理 |
|---|---|---|
| 查词典目录 | P1「我先看看目录」上屏，bash 开始 | P1 获播放权，生成首包后开始说。 |
| 连续查配置、遇到报错 | P2「这个问题有点棘手」、P3「怎么又报错了」依次上屏 | P1 仍在说。待播位由 P2 更新为 P3；若 P2 已预推理，其迟到结果作废。 |
| 得到修复结果 | 最终正文上屏，提交 F1「クリスティーナって誰よ！」和 F2「結果は端末に送ったわ。」 | 若 P3 未开播，F 替换 P3；若 P3 已开播，让当前句说完。推理队列空闲即可准备 F1。 |
| F 接手到播完 | F1 为 angry，F2 为 normal | F 持有同一播放权。F1 尾音播放期间可准备 F2，到 F2 实际起点再换表情。生产者结束且最后一个已提交块播完后，F 释放播放权。 |

- **用户发新问题**时使旧轮待播项和可撤回尾句失效。已开播的当前句可自然收尾，新轮文字与工具立即运行。需要支持句界截断的尾句应保留在应用侧。
- **停止、开麦、切换或删除会话、退后台及音频中断**沿用宿主仲裁。先使相应所有者失效，再停音、清两处缓冲、撤销计时和预推理、闭嘴。网页重载时使旧页面代次失效，旧动作不能送到新页面。
- **迟到回调**按会话、逻辑轮次、表演 ID 核对所有权，分段事件再核对段号，网页命令同时核对页面代次。旧 worker 完成、旧播放器完成、旧轮 defer 和延迟表情均只能清理自己的项。取消与正常完成竞争时只交接一次。

### 7.4 联调验收

1. 固定 P1→P2→P3→F，分别让 F 在 P3 开播前、开播后到达，核对实际台词、表情顺序和工具继续执行的时间。模拟重试，最终表演只播一次。
2. 在准备首包、背压等待、两句间隙及末块回调到达时停止或切会话。确认等待者退出、旧嘴型不复活、新轮可以取得播放权。
3. 真机记录 B 已确定后的 `B 推理开始`、`B 首包就绪`、`A 播放结束` 与 `B 实际开始播放`。前三项区分推理与尾音重叠了多久，后两项给出实际句间间隔；有意加入的停顿单独标记。覆盖 B 提前就绪和 B 迟到两种情况，校对第二段情绪与首音。
