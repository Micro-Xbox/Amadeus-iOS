# Amadeus-iOS × gsv-apple 开源整理与架构收敛方案

**状态**：架构与开源方案已收敛（经两轮源码级独立对抗评审）  
**适用范围**：
- 通用推理框架仓库 `gsv-apple`（MIT，独立开源，已发布 [`v0.1.1`](https://github.com/Tina-KameHame/gsv-apple/releases/tag/v0.1.1) @ `2c8fde0`（首发 [`v0.1.0`](https://github.com/Tina-KameHame/gsv-apple/releases/tag/v0.1.0) @ `d92caa8`，`v0.1.1` 完成规范仓库 URL 迁移至 `Tina-KameHame/gsv-apple`）：根目录 `Package.swift` 默认从 [`openjtalk-v1.11.1-r1`](https://github.com/Tina-KameHame/gsv-apple/releases/tag/openjtalk-v1.11.1-r1) 拉取并校验 `OpenJTalk.xcframework.zip`，含 ADR-0002 内存生命周期/两档回收/Single-Flight/截断可观测、CoreML & VITS 并发与冷启动加固、CLI 四墙 $P_{\text{safe}} < 16$ 拒导门禁、前端小数点保护与词边界安全拆分、中英双语 README、`DEVELOPMENT_TEAM` 守卫规则与历史清洗，以及已知问题 [#1](https://github.com/Tina-KameHame/gsv-apple/issues/1) / [#2](https://github.com/Tina-KameHame/gsv-apple/issues/2)）
- 宿主应用仓库 `Amadeus-iOS`（上游 OpenMinis `v1.15` GPL-3.0 fork）

> 本文档用于长期沉淀双仓解耦边界、隐藏缺陷修复方案、生命周期/容量/并发推演与开源施工清单，避免长会话上下文压缩导致关键决策与边界约束遗失。

---

## 0. 双仓定位与职责边界总览

| 仓库 | 开源协议 | 职责范围 | 明确排除项 |
|---|---|---|---|
| **`gsv-apple`** | **MIT** | Apple Silicon（Mac / iPhone）通用 GPT-SoVITS 导出工厂（Python）+ 离线流式推理运行时（Swift 6 `GSVKit`：`GSVRuntime` / `GSVAudio` / `GSVBackendCoreML` / `GSVFamilyVITS` / `GSVFrontendJA`）+ `VoiceBundle v1` 契约 + `tools/build_openjtalk.sh` | 零模型权重、零参考音频/特征、零角色/IP/剧情、零 Live2D/口型、零宿主业务路由（情绪/表情） |
| **`Amadeus-iOS`** | **GPL-3.0**（遵从上游 OpenMinis + `deps/ish/LICENSE.IOS`） | OpenMinis Agent 宿主 + `AmadeusPerformanceScheduler` / `TurnCurtainBarrier`（`30.0s` 超时）+ 宿主专属 `AmadeusAudioStreamPlayer` & `RMSLipSyncEnvelope` + 宿主 `AmadeusJapaneseFrontend`（`牧瀬紅莉栖 -> マキセクリス` 专词预归一化）+ `Live2DWebView` / `LocalWebResources` / 纯程序化 `WebScene` 动态背景 + `CharacterRAGService` | 零 GPT-SoVITS/E5 模型权重、零 Live2D 角色资产、零专有 `live2dcubismcore.min.js`、零原作逐字 VN 对白文本、零个人 Apple Team ID / 域名硬编码 |

### 关键架构分工共识
1. **协议单向兼容**：`gsv-apple`（MIT）作为独立 SPM 依赖被 `Amadeus-iOS`（GPL-3.0）引入，无协议冲突，且 `gsv-apple` 不受 GPL 传染。
2. **宿主播放与舞台编排留在 `Amadeus-iOS`**：
   - `Amadeus-iOS` 仅将 `GSVKit` 当作纯离线 PCM 推理引擎（消费 `SerialSynthesisWorker.enqueueSynthesis` / `PCMSynthesisStream` 的 `AudioChunk`），把已真机验证通过的 `AmadeusAudioStreamPlayer`（含 `startPaused`、`onFirstChunkBuffered`、`resume()` 首播通知、`onPlayedBack`、`isBusy`）与 `RMSLipSyncEnvelope` 直接迁入 `src/ios/Agent/Amadeus/`，不把宿主舞台闸门逻辑塞进 `GSVKit`。
3. **但在 `gsv-apple v0.1.0` 发版前，框架自身必须修完的 7 项硬伤 + 1 项通用生命周期回调**：
   - 经源码核查，以下问题属于 **`GSVKit` 自身的内存泄漏、并发污染与性能缺陷**，宿主侧无法绕过，必须在 `v0.1.0` 落盘前修复：
     1. 空闲态收到内存警告/退后台时“零回收”（需边沿触发唤醒 `inferenceQueue` 主动 drain + 锁外析构 `MLModel`）；
     2. `MemoryBudgetManager` 支持两档回收（`.softBuckets` 保留 `.pinnedBase` 常驻底座 + 释放 `48 MiB` 脏 `kvState`；`.fullUnload` 全清空）；
     3. `CoreMLCompiledFunction` 永久强持有上次 I/O `MLMultiArray`（需删 `hasBoundBackings`/`boundBackingIDs` 并 `defer` 清 `provider.clearSlots()` 与 `options.outputBackings = [:]`）；
     4. `VITSPipeline` 冷启动 `makeState` 把 `semantic/step` 加载两遍（需将 `withPinnedBucket(semantic_step)` 提到 `withPinnedKVState` 外层）；
     5. `prewarmQueue` 跨句/同句跨段/清缓存后缓存反写污染（需单调 `epoch` + `shouldAbort()` 双重校验）；
     6. `prewarmQueue` 与 `inferenceQueue` 并发重复加载同一桶 / 并发重复编译 `.mlpackage`（需按 `BucketCacheKey` 粒度用瞬态串行 `DispatchQueue` + `queue.sync {}` 实现无优先级反转、支持多并发等待者的 Single-Flight）；
     7. `VITSPipeline` 暴露 `truncatedSegmentCount` / `hitMaxStepsWithoutEOS` 与 `safeMaxTargetPhones(...)` 安全分句公式，防止静默截断后半句；
     8. `SerialSynthesisWorker.enqueueSynthesis` 补一个默认 `nil` 的通用可选回调 `onSynthesisStarted: (@Sendable () -> Void)? = nil`（实查发现宿主侧用两段 `inferenceQueue.async` 存在插队/取消窗口，嵌套调用更会导致 `A -> B` 乱序事故；该回调同样可用于 `GSVDemoApp` 区分排队与真算 TTFA）。

---

## 1. 生命周期、所有权与缓存持有链（Lifecycle & Ownership）

### 1.1 三大链路资源所有权矩阵

| 链路与资源对象 | 创建者 | 强引用持有链 | 释放时机与必须修复的残留点 |
|---|---|---|---|
| **语音：`SerialSynthesisWorker` & `ScratchBufferPool`** | `AmadeusSpeechService` | `AmadeusSpeechService.shared.worker` + `DynamicWorkerBox.inner` | 仅在 `enabled = false` 或热换包执行 `shutdownAndDrain()` 后置 `nil` 释放。`ScratchBufferPool`（初始 ~`467 KiB`，`prefill_640` 扩至 ~`2.7 MiB`）为 `worker` 私有且无锁，**只能由 `inferenceQueue` 访问或 `shrink()`**。 |
| **语音：`VITSPipeline` & `CoreMLBackend`** | 宿主构建 `worker` 时 | `worker.pipeline` -> `backend` / `frontend` / `memoryManager` / `voiceStore`；另有 `prewarmQueue` 异步闭包在执行期间临时强持有 `self` | 随 `worker` 释放；热切包前必须调 `shutdownAndDrain()` 排空 `prewarmQueue`（`prewarmQueue.sync {}`）。若走过 `.mlpackage` 临时编译，`CoreMLBackend.ownedTempDirectories` 在 `deinit` 才删磁盘临时目录。 |
| **语音：`MemoryBudgetManager` 桶缓存 (`MLModel`)** | `CoreMLBackend.loadFunction` | `MemoryBudgetManager.State.entries[BucketCacheKey]`（共 5 stage：`semantic_prefill`/`semantic_step`/`acoustic_prior`/`acoustic_flow`/`vocoder`） | `pinCount == 0` 时按每 stage `max_resident_buckets`（默认 `2`）LRU 淘汰，或在压力/手动回收时移除。**必修复**：① 从 `OSAllocatedUnfairLock` 移出后再析构 `MLModel`（避免锁内触发 MPSGraph/ANE IPC 阻塞）；② `CoreMLCompiledFunction` 每次 `invoke` 结束即清 `provider.slots` 与 `outputBackings`，不留 ~`4.4 MiB` 残留张量。 |
| **语音：`CoreMLKVState` (`MLState`) & `stateModels`** | `CoreMLBackend.makeState` | `MemoryBudgetManager.State.kvState`（强引用，固定 **`48.00 MiB` = `50,331,648 B` 纯脏内存**：`2 × [24, 16, 1024, 32] × fp16`）+ `CoreMLBackend.stateModels`（`weak var model: MLModel?`） | `retain_between_utterances = true` 时跨句仅 `memset` 清零保留；在 Tier 1 软回收（可选）或 Tier 2 全卸载时置 `nil` 立即释放 `48 MiB` 脏内存。只要 `semantic_step` 常驻，下句重建走 `cached.model.makeState()` 快路径（不重读磁盘模型）。 |
| **语音：`VoicePromptStore` & `OpenJTalkLabelProvider`** | 首次 `loadPrompt`；前端初始化 `gsv_ojt_create` | `voiceStore.cacheLock` 字典强持有 `.mappedIfSafe` `Data`；`labelProvider.handle` 持有 C++ `Mecab` 句柄（`HAVE_MMAP` 映射 `~100 MB` `sys.dic`） | `VoicePromptStore` 默认不自动淘汰，须在 Tier 2 `.fullUnload` 调 `voiceStore.clearCache()`；`OpenJTalkLabelProvider` 随 `pipeline` 析构调 `gsv_ojt_destroy` 解除 `sys.dic` 映射。 |
| **宿主调度与播放器：`AmadeusPerformanceScheduler` / `AmadeusAudioStreamPlayer`** | `AmadeusSpeechService.ensureSchedulerInitialized` | `scheduler` -> `stream`（`active` + `candidate` 的 `RevocableChunkQueue`、`TurnCurtainBarrier`）；`AIChatViewModel.turnCurtainBarrier` 同持；`coreAudioPlayerAdapter.player` 持 `AVAudioEngine` | `stream` 在播完或 `stopAll` 置 `nil`；**必修复**：当前关总开关仅调 `playerNode.stop()`，漏停 `AVAudioEngine`。需新增 `shutdownEngine()`（`engine.stop(); engine.reset()`）并在 `!enabled`、退后台、空闲内存警告时 `teardownEngine()` 置 `player = nil`。 |
| **RAG：`CharacterRAGService` / `CharacterRAGWorker`** | `reconcileResources` -> `worker.prepare` | `CharacterRAGWorker` actor 强持有 `E5QueryEncoder`（`E5Tokenizer` ~25 万词条 + `448.38 MiB` FP32 `MLModel`）与 `RAGRetriever`（chunks + `vectors.f32` + BM25 倒排表） | 当前仅在 `!enabled && turns.isEmpty` 卸载且无内存警告监听。**必修复**：解耦 `turns` 轮次许可与物理模型驻留（引入 `inFlightSearches` + `.standby` 按需重装），空闲态响应内存警告/退后台/TTS 内存削峰主动卸载。 |
| **Live2D：`Live2DController` / `WKWebView` / `LocalWebResources`** | 首次进聊天页由 `makeSharedWebView` 创建 | `Live2DController.ownedWebTarget` 强持单例温复用 `WKWebView`；`WKWebViewConfiguration` 强持 `LocalWebResources`；WebContent 独立进程持 PixiJS WebGL 与 Cubism 纹理 | 切会话仅 `reparent` + `pause`（0 FPS）；关闭开关、关背景或不可见态收到内存警告时调 `destroySharedWebView()`。**必修复**：`webViewWebContentProcessDidTerminate` 后当前未清空/重载 `ownedWebTarget`，导致再进聊天页复用白屏死 WebView（见 §3.5 修复方案）。 |

### 1.2 四路径状态推演（正常完成 / 失败 / 取消 / 热切换资源）

1. **正常完成**：
   - 语音：`SerialSynthesisWorker` 跑完末段 -> `defer { finishUtteranceKVLifecycle() }` -> `RevocableChunkQueue.markFinished()` -> `@MainActor` 排空并等末块 `.dataPlayedBack` -> `markProducerFinished` -> `onPlaybackCompleted` 释放 `stream`、`stopLipSync`、`AudioSessionCoordinator.end(.replyTTS)`，2.0s 后复位身体动作为 `neutral`（保留面部表情）。
   - RAG：`retainTurn` -> 按需 `worker.search`（若处于 `.standby` 则透明 `prepare`）-> `runAgentLoopCore` 退出时 `releaseTurn`。
   - Live2D：聊天页内 30 FPS；离页停 Ticker 并归零 `ParamMouthOpenY`。
2. **失败路径**：
   - 首包前报错 / 0 样本空音频 / `> 30.0s` 超时：已武装的 `final` 栅栏走 `markFailedOrTimedOut`（弹 `transientNotice`、仅 flush 缓存中文、**严禁触发缓存的 `(emotion, motion)`**、`stopAll` 释放 `PerformLock` 与 `AudioSession`）；无栅栏的活跃 `progress` 段且后方有续段时走 `advanceAfterZeroSampleActiveSegment` 无缝接力。
   - 播放器硬件报错：`CoreAudioPlayerAdapter` 调 `activePlayer.stop(); player = nil` 自愈重建。
   - RAG 失败：单次检索报错（含超 512 tokens）作为 `isError: true` 的 `tool_result` 返回给模型，不崩宿主；模型加载失败置 `.failed` 供用户点「重新加载」。
   - Live2D 失败/进程被杀：不可见态直接 `destroySharedWebView()`；前台活跃态递增 `webGeneration`、发 `onSceneInterrupted`，在 `10s` 内最多退避重载 `2` 次（间隔 `300ms`），超限则销毁并提示重试，杜绝 OOM 死循环。
3. **取消路径**：
   - 硬取消（用户点 Stop / 退后台 / 麦克风录音抢占）：`stopAll` 递增 `schedulerGeneration`、置 `stream = nil`，同步取消 `playerCancelToken` / `synthToken`、调用 `chunkQueue.revoke()`、`barrier.cancel()`（已 `.opened` 则不回退正文）、`player.stop()`、`stopLipSync`、`resetExpression`、`endReplyTTS`。
   - 软失效（用户发新消息 `onNewUserTurnStarted`）：若旧栅栏仍 `.armed` 则硬停；若已开闸则让已承诺的当前句自然播完，仅撤回并取消旧轮 `pending`、`unstartedContinuationSegments` 与未提交的 Tier-2 `candidate`。
4. **热切换资源（防 `SIGBUS` 不可变版本目录 + `PackLease` 租约契约）**：
   - **风险根因**：`.gsvbundle` 存在三类长期 `mmap`（`VoicePromptStore` `.bin`、C++ MeCab `sys.dic`、CoreML `weight.bin`），原地覆盖同名目录会直接触发内核 `EXC_BAD_ACCESS` / `SIGBUS`（Swift 不可捕获）。
   - **统一不可变目录布局**（全部设置 `URLResourceValues.isExcludedFromBackup = true` 防挤爆 iCloud 备份）：
     ```text
     Documents/AmadeusPacks/
       ├── voice/{staging/<tmp-uuid>/, versions/<ver-uuid>/, active.json}
       ├── rag/{staging/<tmp-uuid>/, versions/<ver-uuid>/, active.json}
       └── live2d/{staging/<tmp-uuid>/, versions/<ver-uuid>/, active.json}
     ```
   - **导入与切换时序**：
     1. 解压/拷贝与完整校验只在 `staging/<tmp-uuid>/` 完成；
     2. 校验通过后 `moveItem` 至只读 `versions/<ver-uuid>/`，再以 `Data.write(to: activeJSON, options: .atomic)` 原子切换指针（无 `active.json` 时回退 `Bundle.main` 开发内置目录）；
     3. **引用计数租约 `PackLease`（彻底解决连续热切 `A -> B -> C` 误删问题）**：`PackStore` 维护内存中 `leaseCounts[verUUID]`；每个 `worker` / `RAG` 快照 / `LocalWebResources` 持有对应 `PackLease`，仅在自身完成 `shutdownAndDrain()`（`inferenceQueue` + `prewarmQueue.sync {}` + `.fullUnload` 全排空）并真正 `deinit` 时归还租约；
     4. `PackStore.collectGarbage()` **只删除 `verUUID != activeVerUUID && leaseCounts[verUUID] == 0` 的旧版本目录**；导入收尾包在 `beginBackgroundTask` 内，若中途被强杀，冷启动时 `cleanupOrphansOnLaunch()` 自动清理全部 `staging/*` 与非活跃孤儿目录。

### 1.3 `GSVKit` 两档缓存回收设计（家族无关）

在 `MemoryBudgetManager.withPinnedBucket` 新增 `residency: StageResidency = .bucketed`（`.bucketed` | `.pinnedBase`）；`VITSPipeline` 将 `semantic_step` 与 `vocoder` 标为 `.pinnedBase`，其余 `prefill`/`prior`/`flow` 标为 `.bucketed`。`SerialSynthesisWorker` 暴露异步方法 `evictIdleCaches(level:)`（运行在 `inferenceQueue`）：
- **Tier 1 `.softBuckets`（前台内存警告 / 用户点「释放语音缓存」）**：递增 `epoch` + 取消预热 + 逐出全部 `pinCount == 0 && residency == .bucketed` 桶 + `scratchPool.shrink()` + 可选释放 `kvState`（立省 **`48.00 MiB`** 脏内存；因 `semantic_step` 仍在表内，下句重建 `kvState` 走 `cached.model.makeState()` 零磁盘加载快路径）。
- **Tier 2 `.fullUnload`（退后台 / `critical` 压力 / 非聊天页警告 / 关总开关 / 热切包前排空）**：递增 `epoch` + 排空 `prewarmQueue` + 逐出全部 5 个 stage（含 `.pinnedBase`）+ 释放 `kvState` + `scratchPool.shrink()` + `voiceStore.clearCache()` + `backend.purgeExpiredCaches()`。

---

## 2. 输入、真实公式与容量边界（三档具体数值推演）

### 2.1 语音推理链路（`VITSPipeline` + `JapaneseOpenJTalkFrontend`）

**模型常数**（`balanced_dialogue.yaml` & 现有红莉栖权重）：
- `prefillBuckets = [256, 384, 512, 640]`，`acoustic.buckets = [96, 128, 192, 256, 384, 512]`，`kvCapacity = 1024`，`maxNewTokens = 1000`，`latentFramesPerCode = 2`，`sampleRate = 32000`，`hopSamples = 640`。
- `VocoderWindowSlicer`：`core = 128`，`halo = 16`（$\ge$ 感受野 `11`），`frames = 160`；每窗总输出 `102,400` 样本，中心有效区 `81,920` 样本（`2.56s`），有效起始偏移 `10,240` 样本。
- 实测参考音频 `refTotal`（$R = P_{\text{ref}} + C_{\text{ref}}$）与语速比 $C_{\text{ref}} / P_{\text{ref}}$：
  - `normal/question (005)`：$100 + 173 = 273$（$1.73$）
  - `discontent (012)`：$85 + 190 = \mathbf{275}$（实测达 **$\mathbf{2.235}$ codes/phone**）
  - `angry (029)`：$73 + 131 = 204$（$1.79$）

**真实核心公式与安全分句推导**：
- 现有执行公式：
  $$\ell_0 = R + P_{\text{tgt}}, \quad B_{\text{pre}} = \min\{B \ge \ell_0\}, \quad \text{maxSteps} = \min(M_{\text{new}},\; \max(0, C_{\text{kv}} - \ell_0),\; B_{\text{aco,max}})$$
  $$K_{\text{aco}} = \max(T_{\text{gen}}, P_{\text{tgt}}), \quad F_{\text{valid}} = 2 T_{\text{gen}}, \quad N_{\text{win}} = \lceil F_{\text{valid}} / 128 \rceil$$
- **为什么原有 `maxTargetPhones = 365`（甚至旧版 `280`）仍会静默腰斩半句**：
  因为 `discontent(012)` 慢语速比实测已达 `2.235`，安全系数须取 **$\alpha = 2.5$**。若 $P_{\text{tgt}} = 365$，则 $\ell_0 = 640$ 仅剩 `kvRemaining = 384`，远小于 $365 \times 2.235 \approx 815$ 步；即使 $P_{\text{tgt}} = 280$，也会撞破 `512` 声学桶墙（$280 \times 2.235 = 626 > 512$），导致 GPT 循环跑满 `maxSteps` 未遇 EOS 且**不抛错直接返回截断音频**。
- **收敛后的四墙充要安全上界公式**（同时守住 Prefill 桶、KV 容量、声学桶、最大生成步数）：
  $$P_{\text{safe}}(R) = \min\!\left( B_{\text{pre,max}} - R,\; \left\lfloor \frac{C_{\text{kv}} - R}{1 + \alpha} \right\rfloor,\; \left\lfloor \frac{B_{\text{aco,max}}}{\alpha} \right\rfloor,\; \left\lfloor \frac{M_{\text{new}}}{\alpha} \right\rfloor \right)$$

**三组参考音频 × 三档输入具体数值验算（取 $\alpha = 2.5$，硬下限 $P_{\min} = 16$）**：

| 参考场景（$B_{\text{pre}}=640, B_{\text{aco}}=512, C_{\text{kv}}=1024$） | 四墙各项 $(640-R,\; \lfloor\frac{1024-R}{3.5}\rfloor,\; 204)$ | 得出 $P_{\text{safe}}$ | ① 正常值 | ② 刚好到上限 ($P_{\text{tgt}} = P_{\text{safe}}$) | ③ 超过上限 / 异形输入 |
|---|---|---|---|---|---|
| **A. 红莉栖 `discontent(012)`**<br>$R = 85 + 190 = \mathbf{275}$（~7.6s） | $\min(365,\; 214,\; \mathbf{204})$ | **`204`** | $P_{\text{tgt}} = 65$（30 字）：$\ell_0=340 \to$ `prefill_384`；`maxSteps=512`；生成 `120` 步正常 EOS（`prior_128`，2 窗=`4.80s`） | $P_{\text{tgt}} = 204$（~85 字）：$\ell_0=479 \to$ `prefill_512`；`kvRemaining=545`，`maxSteps=512`；$204 \times 2.5 = 510 \le 512$，不触顶正常 EOS（`prior_512`，4 窗=`10.2s`） | $P_{\text{tgt}}=260$：`subsplitIfOversized(limit: 204)` 按句读切为 `140+120` 两段无截断完成；纯标点 `"..."` 返回 `[]`，`Scheduler` 识别 0 块走栅栏降级 |
| **B. 外部用户长参考音频**<br>$R = 160 + 290 = \mathbf{450}$（~11.6s） | $\min(190,\; \mathbf{164},\; 204)$ | **`164`** | $P_{\text{tgt}} = 50$：$\ell_0=500 \to$ `prefill_512`，生成 ~115 步正常 EOS | $P_{\text{tgt}} = 164$：$\ell_0=614 \to$ `prefill_640`；`kvRemaining=410`，`maxSteps=410`；$164 \times 2.5 = 410 \le 410$，精准卡在 KV 内正常完成 | $P_{\text{tgt}}=200$：前端按 `limit=164` 自动切为 `105+95` 两段，逐段走 `prefill_640` 正常完成 |
| **C. 外部用户极端长参考音频**<br>$R = 230 + 400 = \mathbf{630}$（~16.0s） | $\min(\mathbf{10},\; 112,\; 204)$ | **`10`（$< 16$ 非法）** | $P_{\text{tgt}} = 8$ 勉强可跑 | $P_{\text{tgt}} = 10$ 刚好 $\ell_0=640$ | 单个四音拍汉字（如 `志` 12 音素）或 `<6` 音素前置 `.` 重试（11 音素）触发单字二分抛 `extractionFailed`；$R \ge 640$ 直接抛 `bucketNotFound` |

**强制错误与可观测契约**：
- **硬下限 $P_{\min} = 16$**（覆盖单汉字/单字母缩写展开 + 前置 `.` 重试最多 `12~14` 音素），**推荐告警线 `< 48`**。
- **导出期（`gsv-apple export`）**：遍历全部 voice 计算 $P_{\text{safe}}(R)$，若 `< 16` **直接中止导出**并报错 `VoicePromptTooLongError`（指明参考音频时长与建议裁剪到 3–10s）；`16..<48` 打印黄色警告。
- **运行期（`GSVKit` + `Amadeus-iOS`）**：
  - `SynthesisResult` 增加 `truncatedSegmentCount` / `hitMaxStepsWithoutEOS: Bool`，截断可被日志与质检准确捕获；
  - `Amadeus-iOS` 挂载 `.gsvbundle` 时对所有 voice 取最坏上界 $P_{\text{bundle}} = \min_v P_{\text{safe}}(R_v)$：若 `< 16` **在导入阶段拒绝激活并弹窗提示**；通过则固化给 `AmadeusJapaneseFrontend(maxTargetPhones: P_bundle)`，彻底消除多段不同 `emotion` 切换时的上限竞态。

### 2.2 音频缓冲与多段调度容量边界

1. **`RevocableChunkQueue`**（`AmadeusPerformanceScheduler.swift:286-389`）：
   - **须修复常量口径**：当前 `maxBufferedSamples = 24_000 * 10`（误按 24kHz 算 10s，在 32kHz 实际为 `7.5s`、48kHz 仅 `5.0s`），应改为按当前 bundle `sampleRate * 10` 动态计算。
   - **三档数值**（32kHz 每整窗 `81,920` 样本，按现值 `240,000`）：正常 1~2 块（`163,840 < 240,000`）零阻塞；第 3 块推入后达 `245,760`（`7.68s`）；第 4 块进入 `condition.wait()` 背压挂起（加上播放器已排入的 `playerQueueAheadLimit = 4` 块，单句静默开闸前最多缓 `7` 块 = `17.92s` ≈ `2.2 MiB` Float32）。
   - **须修复潜在永久死锁**：`RevocableChunkQueue.push` 当前未向 `AmadeusCancelToken` 注册唤醒回调，全靠调用方成对调用 `token.cancel()` + `queue.revoke()`；须在 `push` 内注册 `token.addCancellationHandler { condition.broadcast() }` 兜底。
2. **`AmadeusAudioStreamPlayer` 主线程防死锁红线**：
   - `AmadeusPerformanceScheduler` 在 `@MainActor` 同步调 `player.enqueueChunk`；当前依靠 `maxPendingChunks = 16 > playerQueueAheadLimit(4) + 静音垫片(1)` 避免主线程进入 `stateCondition.wait()`。必须在代码里加断言/注释锁死 **`maxPendingChunks >= playerQueueAheadLimit + 4`**，防止后续误改回默认 `4` 在暂停态触发主线程 `0x8BADF00D` 死锁。

### 2.3 RAG 容量边界与脱敏影响

1. **`E5QueryEncoder`**：`ids = tokenizer.encode("query: " + question)` 固定前缀开销 **4 tokens**（`<s>` + `▁query` + `:` + `</s>`），问题正文上限 **508 tokens**，总量上限 **512 tokens**。正常（12 tokens）与刚好上限（512 tokens）通过；`513` tokens 拒绝静默截断，明确抛 `RAGError.invalid`（建议错误文案带上实际 token 数与 512 上限，方便 LLM 一次缩短重试）。
2. **`RAGContextBuilder` 预算**：`budget = window > 0 ? min(2_000, max(512, window / 8)) : 2_000`（`cl100k_base` 计数）。`128k` 窗口（`budget = 2000`）正常装入词条 + 4 事实 + 2 对白；小窗口（`budget = 512`）超出的整条丢弃记入 `omittedUnits`；若多条 `response_rules` 令 `header + footer > budget` 则明确抛 `RAG rules exceed context budget`。
3. **脱敏边界核实（重要纠正）**：
   - `RAGResources.swift:69-71` 强校验每条 chunk 含 `source_evidence[].text_en`，`persona.json` 也嵌有逐字英文 `evidence`，且混合检索 RRF 权重为 **`0.3 * dense + 0.7 * sparse`**（英文 `evidence` 参与 BM25，全部 48 条 `dialogue_examples` 依赖 `source_evidence`）。实测退化为纯 dense 时，可回答检查从 `45/45` 跌至 `37/45`、反馈检查从 `40/40` 跌至 `27/40`。
   - 因此**不能粗暴删掉 `source_evidence`**，须在 §5 的决策 2 中明确选型。

### 2.4 Live2D 与运行期导入边界

- **`LocalWebResources`**：改造为双根路由——`local/*` 映射到 `PackStore.activeURL(for: .live2d)`，其余（背景 JS/CSS/HTML）走 `Bundle.main/WebResources`；所有本地路径校验必须加 **`.resolvingSymlinksInPath()`** 防止 `Documents/` 符号链接越界；增加虚拟端点 `amadeus://scene/local/model-entry.json` 自动探测首个 `*.model3.json` 消除 `红莉栖.model3.json` 硬编码。
- **`.motion3.json` `TotalSegmentCount` 修正**：公式为从 `i = 2` 起三次贝塞尔（`s[i] == 1`）步进 `+7`、其余步进 `+3` 累加实际段数 `actual`；原始 `random2.motion3.json` 声明 `1 < 180` 会导致手机直接导入未修补模型时动作解析崩溃。在导入 `staging/` 阶段或 `LocalWebResources` 读取 `.motion3.json` 时于 Swift 侧自动执行同名修补。

---

## 3. 异步拓扑、取消竞态与性能实测分层（Concurrency & Performance）

### 3.1 全局线程 / 队列 / 锁拓扑

```text
[@MainActor]
  AIChatViewModel / AmadeusSpeechService / AmadeusPerformanceScheduler / TurnCurtainBarrier / Live2DController
   ├──> DynamicWorkerBox.lock (NSLock, 叶锁)
   ├──> AmadeusCancelToken.lock (NSLock, 锁外回调) ──> GSVCancellationToken.stateLock (OSAllocatedUnfairLock, 锁外回调)
   ├──> RevocableChunkQueue.condition (NSCondition) <──[共享生产者/消费者]── SerialSynthesisWorker.inferenceQueue
   ├──> CoreAudioPlayerAdapter ──> AmadeusAudioStreamPlayer
   │       ├── controlLock (NSLock) ──严格先于──> stateCondition (NSCondition)
   │       ├── CoreAudio .dataPlayedBack 线程: 仅拿 stateCondition (绝不拿 controlLock, 防 stop() 死锁)
   │       │      ├──> controlDispatchQueue (.userInitiated): 断粮暂停按 controlLock -> stateCondition
   │       │      └──> callbackQueue (.userInitiated) ──> Task { @MainActor } 回传 Scheduler
   │       └── callbackLock (NSLock, 叶锁)
   ├──> AudioSessionCoordinator ──> 内部串行后台队列执行 AVAudioSession IPC (防卡主线程)
   ├──> CharacterRAGService ──> CharacterRAGWorker (Swift Actor) ──> BPETokenizer.shared.lock (叶锁)
   └──> WKWebView ──IPC──> WebContent 独立进程 (PixiJS 30FPS 单 Ticker)
          └── LocalWebResources (WebKit Scheme 线程) ──> lock (叶锁)

[SerialSynthesisWorker.inferenceQueue] ("com.gsvkit.inference.serial", .userInitiated)
   ├──> VoicePromptStore.cacheLock (叶锁)
   ├──> OpenJTalkLabelProvider ──> C++ std::mutex (叶锁)
   ├──> MemoryPressureMonitor.pendingFlags (Atomic<UInt8>; 0->非0 边沿触发派发回 inferenceQueue)
   ├──> MemoryBudgetManager.lock (OSAllocatedUnfairLock, 锁外执行加载/等待/析构!)
   │       ├──> InFlightLoad (按 BucketCacheKey 粒度瞬态串行 DispatchQueue + queue.sync {} 自动 XNU Turnstile 提权与多并发等待)
   │       ├──> CoreMLBackend.cacheLock (叶锁)
   │       ├──> CoreMLCompiledFunction.executionLock (包裹 prediction, 结束即 clearSlots + 清空 outputBackings)
   │       └──> CoreMLKVState.lock (叶锁)
   └──> VITSPipeline.prewarmQueue ("com.gsvkit.vits.prewarm", .utility) ──单向并发调──> MemoryBudgetManager (绝不反等 inferenceQueue)
```

### 3.2 取消后仍在后台继续的工作与防控

| 后台任务 | 取消后是否立刻停止 | 潜在影响与收敛对策 |
|---|---|---|
| **正在执行的 CoreML `prediction()`** | 否（须等当前 GPU/ANE 内核完成） | `step` ~`4ms` 即可退出；大桶 `prior_512`/`flow_512`/`prefill_640` 需等数十至数百 ms。在每步/每窗/阶段边界保持 `checkSafePoint()`。 |
| **`VITSPipeline.prewarmQueue` 加载中的 `MLModel`** | 否（`MLModel(contentsOf:)` 不可中断） | **已封闭**：`MemoryBudgetManager` 用单调 `epoch`（`beginUtterance` / `drainPendingPressure` / 手动 `evictIdleCaches` 均递增）+ `shouldAbort()` 双重校验阻止废弃桶反写入表；热切包前 `shutdownAndDrain()` 执行 `prewarmQueue.sync {}` 防止覆盖 `mmap`。 |
| **Single-Flight 并发加载防优先级反转** | 同 key 复用、不同 key 互不阻塞 | 弃用无 Turnstile 归属的 `NSCondition`/`DispatchSemaphore`（及仅限单等待者的 `DispatchWorkItem.wait()`）；按 `BucketCacheKey` 建瞬态串行队列并用先入队 `queue.async` + 锁外 `queue.sync {}` 等待，当 `.userInitiated` 主推理等待 `.utility` 预热时由 XNU 内核自动提权并支持多并发等待者，且预热猜错桶时完全不阻塞正确桶加载。 |
| **`CharacterRAGWorker.prepare`** | 否（原代码全程无取消检查） | 补齐关键阶段 `Task.checkCancellation()`；同时采用 Mac 预编译 `E5SmallFP32.mlmodelc` 彻底消除设备端不可取消的 `.mlpackage` 编译卡顿。 |

### 3.3 首包（TTFA）关键路径三场景拆解（按修复 Q1–Q3 后终态）

1. **冷启动（Cold Start）**：
   - `@MainActor` 解析工具（`<1ms`）+ 异步配 `AudioSession` + 建暂停态 `Utterance` 与 `TurnCurtainBarrier`；
   - `inferenceQueue`：`bundle_manifest.json` + OpenJTalk `sys.dic` mmap + `VoicePromptStore.loadPrompt`（mmap + SHA-256）-> `onSynthesisStarted` 启动 30s 门狗 -> G2P -> **先 pin `semantic_step`（写 `stateModels` 弱表）再 `withPinnedKVState`（直接走 `cached.model.makeState()` 零双倍加载！）** -> 冷加载并执行 `prefill_{B}`；
   - 并行分叉：`prewarmQueue` 在可用内存 `>= 400 MB` 时后台加载预测的 `prior_{B_pred}`/`flow_{B_pred}`，同时 `inferenceQueue` 跑 `N` 步 `semantic_step`；
   - 串行汇合：执行 `prior_{B_act}`（同桶命中或通过 Single-Flight 提权复用在途加载）-> Box-Muller 噪声 -> `flow_{B_act}` -> 冷加载 `vocoder` -> 窗 0（`2.56s` PCM）-> 30Hz RMS 包络 -> `RevocableChunkQueue` -> `AmadeusAudioStreamPlayer` 首次 `engine.start()` + `scheduleBuffer` -> `onFirstChunkBuffered` 与 Hop 2 首字会师并补偿 `0..250ms` `outputLatency` 同帧开闸。
2. **热态缓存命中（Warm Cache Hit）**：
   - 跳过全部 JSON/词典/SHA-256/`MLModel(contentsOf:)`/`engine.start()`：仅 `VoicePrompt` 内存命中（`<0.01ms`）-> G2P（`~1–5ms`）-> `kvState.reset()`（`memset 48 MiB`）-> `prefill` -> `N` 步 `step` -> `prior` + `flow` -> `vocoder` 窗 0 -> RMS -> `scheduleBuffer`（`<1ms`）。
3. **预测错误 / 跨桶未命中（Bucket Miss / Prewarm Misprediction）**：
   - **声学桶猜错**（如实算 `P_tgt=65` 按 `2 * P_tgt = 130` 猜 `192` 桶，实际 `T_gen=120` 用 `128` 桶）：`inferenceQueue` 通过独立 `InFlightLoad` 立即加载 `prior_128`/`flow_128`（不等猜错的 `192` 桶），但仍需串行支付 2 次声学模型冷加载耗时；同时猜错桶可能挤占 `max_resident_buckets = 2` 槽位。
   - **Prefill 跨桶未命中**：长短句或不同参考长度情绪交替且超出 `max_resident_buckets = 2` 时，必在 step 0 前串行支付 1 次 `prefill_{B}` 冷加载。

### 3.4 实测数据 vs 仅有源码依据（严格分层）

| 指标项 | 证据级别 | 已有具体数据与出处 | 潜在影响与待真机实测项 |
|---|---|---|---|
| **`Amadeus-iOS` × `GSVKit v0.1.0`（`1a1091c`）真机 Release 实测** | **iPhone 真机 Release 实测**（A19 Pro, iOS 26） | 启用宿主策略覆盖（`prewarm.enabled = false`、`maxResidentBuckets >= 3`）+ 可取消 W1/W2 预热后：综合峰值 **`Physical Footprint = 565.35 MiB`**；热态 **TTFA = `1,068–1,578 ms`（Live2D ON）** / **`975 ms`（Live2D OFF）**；**`rtf = 0.27–0.29x`**；**`step = 7.4–8.3 ms/step`**；**`dPDrain = 0`** | Stage C1 热导入三包与 RAG `.standby` 内存协同落地后，建议在真机复测「Files App 热导入三包 + Hop 0→1 RAG 转待机削峰」端到端峰值。 |
| **`GSVKit` + `GSVDemoApp`（`35f926a`）真机 TTFA & 内存** | **iPhone 真机实测** | `v2pp-quick`（2 桶）：热峰值 **`~435 MB`**、推理完静置 **`~300 MB`**、退后台 `.fullUnload` **`~130 MB`**、跨窗首包 **`~750 ms`**、小数点无截断；`v2pp-balanced`（完整 6 桶 3 音色）：热峰值 **`450–490 MB`**、完整长句首包 **`1700–2100 ms`**、跨窗连贯性正常 | 独立引擎基线已与 `Amadeus-iOS` 真机 Release 实测（`565.35 MiB` / `975–1578 ms`）闭环对齐。 |
| **旧版原型分句耗时 / RTF / 取消延迟** | **Mac CLI / XCTest 历史基线（非 iPhone）** | 短句冷 `1069.6ms` / 暖 `270.3ms`（RTF `0.194`），6 窗长句 `2584.2ms`（RTF `0.520`），生气 2 窗 `962.1ms`（RTF `0.258`）；Mac GPU `step` `4.00 ms/step`；步间取消 `<150ms`、背压唤醒 `<50ms` | 严禁将 Mac 数据当 iPhone 指标；iPhone 真机以首行 `1a1091c` Release 实测为准。 |
| **OpenMinis + iSH 单进程 Jetsam 预算线** | **iPhone Air 真机实测**（`iPhone18,4`） | `phys_footprint + os_proc_available_memory()` 在 **`2030 MB`（系统忙）~ `3300+ MB`（空闲）** 波动，剩余 `<10%` 时 iSH 刹车（`src/ios/iSH/ISHKernel.m:599-605`） | **仅源码依据（待测）**：iSH 活跃任务 + RAG + GSVKit + Live2D 四者同驻的真实峰值水位，及 `submitPerformance` 前自动卸载闲置 RAG 的阈值（源码建议初值 `600 MiB`，待 8GB/12GB 机型校准）。 |
| **RAG `E5SmallFP32` 精度、召回与耗时** | **Mac CPU 实测 + iPhone 仅构建验证** | Mac CPU 加载 `0.700~0.719s`（不含词表解析），首测 `35.16ms`，常规中位 `2.56ms` / p95 `3.55ms`；92 题混合召回 `45/45`、`40/40`；纯 dense 跌至 `37/45`、`27/40`（`Amadeus_RAG/coreml-v1/REVIEW.md:9,31-34,139`、`ios-v1/README.md:3,52`） | **仅源码依据（待测）**：① iPhone 解析 `16.29 MiB` `tokenizer.json` 的真实耗时与脏堆增量；② `E5SmallFP32.mlmodelc`（`CPU_ONLY`）在真机上的实际 `phys_footprint` 净增量与 `.standby` 透明重装耗时；③ 若选脱敏轻量索引后的 92 题召回率。 |
| **静态确定性尺寸** | **源码/磁盘精确计算** | `CoreMLKVState` 脏内存 = **`48.00 MiB`**；`E5SmallFP32` 权重 = **`448.38 MiB`**；`AmadeusRAG` 索引+词表 = **`18.63 MiB`**；旧 `AmadeusBundle` = **`434.5 MiB`** | 若把 `E5SmallFP32.mlmodelc` 混入旧 `ragVerify`（非流式 `Data(contentsOf:)`），会打出 ~`900 MiB` 瞬间尖峰——**必须在打包前改为流式 64KB 哈希且仅在导入阶段校验一次 `weight.bin`**。 |

### 3.5 四模块 Jetsam 协同治理要点

1. **统一内存度量口径**：将 `GSVKit` 的 `MemoryPressureMonitor.currentResidentMemoryBytes()` 从 `MACH_TASK_BASIC_INFO.resident_size`（虚计只读 `mmap` 干净页）改为与 `ISHKernel.m:608` 一致的 `TASK_VM_INFO.phys_footprint`。
2. **RAG 授权与驻留解耦 + Hop 0→1 削峰**：`CharacterRAGService` 监听 `didReceiveMemoryWarning` 与 `didEnterBackground`，空闲（`inFlightSearches == 0`）时卸载模型转 `.standby`（下次 `search` 透明重装）；在 `AmadeusSpeechService.submitPerformance`（尤其 `.final`）若检测到 `os_proc_available_memory() < 600 MiB`，先调 `CharacterRAGService.shared.evictModelIfIdle(reason: "tts_headroom")` 再启动 TTS 分桶推理。
3. **Mac 预编译 `E5SmallFP32.mlmodelc`**：`export_ios_resources.py` 直接在 Mac 用 `xcrun coremlcompiler compile` 预编译出 `E5SmallFP32.mlmodelc` 打包进 `AmadeusRAG/`，彻底避免设备端 `MLModel.compileModel(at:)` 编挂；`mobile-manifest.json` 将模型哈希独立为 `compiled_model_files` 仅导入时流式校验，日常 `prepare()` 只校 `18.6 MiB` 索引/词表，并将 `MobileRAGResources` 的硬编码 `ids.count == 385` 改为 `!ids.isEmpty && ids.count == resources.chunks.count`。
4. **音频引擎与 WebView 彻底收尾**：`AmadeusAudioStreamPlayer.shutdownEngine()` 在关总开关/退后台/空闲内存警告时停机；`Live2DController.handleWebProcessTerminated` 按前后台分支自愈防白屏与 OOM 死循环。

---

## 4. 双仓分步开源施工清单（Phase A → Phase D）

### Phase A：收口并率先开源 `gsv-apple v0.1.0`（MIT）
- [x] **A1–A5 已完成并发布**：[`gsv-apple v0.1.1`](https://github.com/Tina-KameHame/gsv-apple/releases/tag/v0.1.1) @ `2c8fde0`（首发 [`v0.1.0`](https://github.com/Tina-KameHame/gsv-apple/releases/tag/v0.1.0) @ `d92caa8`，`v0.1.1` 完成规范仓库 URL 迁移至 `Tina-KameHame/gsv-apple`；含 ADR-0002 内存生命周期/两档回收/Single-Flight/截断可观测、`onSynthesisStarted`、四墙 $P_{\text{safe}} < 16$ 导出门禁、[`openjtalk-v1.11.1-r1`](https://github.com/Tina-KameHame/gsv-apple/releases/tag/openjtalk-v1.11.1-r1) 预编译 `.binaryTarget`、双语 README 与 `DEVELOPMENT_TEAM` 历史清洗；发版后已知问题见 [#1](https://github.com/Tina-KameHame/gsv-apple/issues/1) 早停 EOS 与 `top_p < 1.0` 未对齐 / [#2](https://github.com/Tina-KameHame/gsv-apple/issues/2) `StreamingSynthesizerCoordinator` 回调代次与 `.drainingTail` 恢复通知）。

### Phase B：`Amadeus-iOS` 切换接入 `GSVKit v0.1.0` 并真机回归
- [x] **B1. 移除旧引擎与重复目录**（`e7c4211`、`1a1091c`）：已删除 `Amadeus_Speech_Live2D/swift/AmadeusCore/` 与根目录过时的 `Amadeus live2d/`；将宿主 `AmadeusAudioStreamPlayer.swift`（新增 `shutdownEngine(cancelActiveToken:)`）与 `RMSLipSyncEnvelope.swift` 迁入 `src/ios/Agent/Amadeus/`。
- [x] **B2. 接入 `GSVKit` 薄适配层**（`1a1091c`）：`AmadeusSpeechService.swift` 迁移至远程 `GSVKit`（`upToNextMinorVersion` `0.1.0`），动态映射情绪、封装 `AmadeusJapaneseFrontend(maxTargetPhones: P_bundle)`、`RevocableChunkQueue` 动态按 `sampleRate * 10` 并绑定取消唤醒、`maxPendingChunks >= playerQueueAheadLimit + 4`、`MemoryPolicySpec` 宿主覆盖与可取消 W1/W2 预热全部落地。
- [x] **B3. 真机基准实测**：已完成物理 iPhone Release 回归（综合峰值 `565.35 MiB`、`1,068–1,578 ms` 热态 TTFA Live2D ON / `975 ms` Live2D OFF、`rtf = 0.27–0.29x`、`step = 7.4–8.3 ms/step`、`dPDrain = 0`，见 §3.4）。

### Phase C：`Amadeus-iOS` 开源前大扫除与双通道热导入
- [x] **C1. 三大外部包解耦与原子热导入**（`9f3e6dd`）：
  - 实现 `AmadeusPackStore`（`Documents/AmadeusPacks/{voice,rag,live2d}/{staging,versions,active.json}` + `PackLease` + `isExcludedFromBackup = true` + 单层嵌套解包 + 冷启动孤儿清理）与设置页 `.fileImporter` 热导入；
  - 移除 `Amadeus.xcodeproj` 对 `AmadeusBundle`、旧 `AmadeusPrototype/WebResources`、`AmadeusRAG`、`E5SmallFP32.mlpackage` 的硬引用，仅随 App 内置 636 KB 纯程序化裸背景 `src/ios/Resources/WebResources/`；
  - 改造 `LocalWebResources` 为双根路由 + 版本命名空间 `local/_v/<ver>/` + 路径百分号编码 + `.resolvingSymlinksInPath()` + `model-entry.json` + `.motion3.json` `TotalSegmentCount` 自动修正，同步完成 `Live2DWebView` 不透明 `#131313` 优化与 `Live2DController.handleWebProcessTerminated` 退避自愈；
  - 改造 `CharacterRAGService` 支持 `PackStore` 预编译 `E5SmallFP32.mlmodelc` + 严闭集流式 `verifyCompiledModel` + `.standby` 内存协同卸载与 Hop 0→1 `< 600 MiB` 削峰；同步移除 `Info.plist` `UIFileSharingEnabled` / `LSSupportsOpeningDocumentsInPlace`。
- [x] **C2. 合规、版权与个人配置彻底清洗**：
  - RAG 语料已采用外部热导入方案（`export_ios_resources.py` 支持 `full` / `sanitized` / `custom`，脱敏模式彻底清除嵌入英文原作对白并增加导出期断言，自定义模式拦截 `retrieval_eligible=false` / `quarantine`）；
  - 个人签名 Team ID 已清空，通过 `src/ios/Configs/AmadeusBase.xcconfig` + gitignored `src/ios/Local.xcconfig`（模板 `Local.xcconfig.example`）与 `src/ios/Shared/AppIdentifiers.swift` 参数化全部 Bundle ID / App Group / File Provider Domain（同步消除 `MinisApp.swift` App Group 容器强制解包崩溃隐患）；
  - 已替换为原创纯几何极简 `"A"` Monogram 图标集（`AppIcon*.icon` + 5 张 `1024×1024` PNG）；
  - 已补齐 `THIRD_PARTY_LICENSES.md`、`AboutView.swift`，同步 `docs/specs/amadeus-architecture.md` `30.0s` 超时口径，删除过时 `AmadeusPrototype/` 与内部交接草稿，并更新 `README.md` 与 `BUILDING.md`；
  - **待 Step 4 执行**：在 `upstream/main` 基线上整理干净的公开开源提交历史并推送。

### Phase D：双仓联动发布与用户构建体验闭环
- [x] 已在 `README.md` / `BUILDING.md` 落地标准化 3 步文档：
  1. 克隆并构建 OpenMinis 原生依赖（`build_lame` / `build_ffmpeg` / `build_ish` / `prepare_alpine_rootfs` / `build_rclone_ios`）；
  2. 复制 `src/ios/Local.xcconfig.example` → `src/ios/Local.xcconfig` 填入个人签名，打开 `src/ios/Amadeus.xcodeproj` 直接 `Cmd+R` 安装（开箱即用 OpenMinis + 动态数字网格背景）；
  3. 按需热导入三大外部包（`.gsvbundle` 由 `gsv-apple export` 一键产出且自带词典；`AmadeusRAG` 由 `Amadeus_RAG/scripts/export_ios_resources.py` 导出含预编译 `E5SmallFP32.mlmodelc`；`AmadeusLive2D` 由用户自行准备官方 `live2dcubismcore.min.js` + Cubism 4 模型）。

---

## 5. 施工决策归档（全部采用方案 A）

| # | 决策项 | 已采纳方案（方案 A） | 备选方案（未采纳） |
|---|---|---|---|
| **1** | **`OpenJTalk.xcframework` 跨仓分发** | `gsv-apple` GitHub Release 附预编译 `OpenJTalk.xcframework.zip` + `Package.swift` 默认 `.binaryTarget(url:checksum:)`，同时保留本地 `Vendor/OpenJTalk.xcframework` 覆盖与 `tools/build_openjtalk.sh` 源码自建脚本。 | `Amadeus-iOS` 用 git submodule 挂 `deps/gsv-apple` 并在本地手动运行 `build_openjtalk.sh`。 |
| **2** | **RAG 语料与索引的开源形态** | 仓库只保留构建脚本、元数据 schema 与小型合成测试夹具；完整/脱敏/自定义 `AmadeusRAG` 统一作为用户本地构建并热导入的外部包。 | 仓库内置脱敏静态索引。 |
| **3** | **App Icon（原创极简几何图标）** | 替换为原创纯几何极简 `"A"` 字母图标（`amadeus-monogram-*.svg` + `1024×1024` PNG），并在 `BUILDING.md` 提供用户自行替换指南。 | 保留原演示图标并仅附免责声明。 |
