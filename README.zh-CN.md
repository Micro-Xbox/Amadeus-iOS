# Amadeus-iOS

[English](README.md) | 简体中文

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![Platform: iOS 18+](https://img.shields.io/badge/Platform-iOS%2018%2B%20%2F%20Swift%206-lightgrey.svg)](BUILDING.md)

**基于 [OpenMinis](https://github.com/OpenMinis/OpenMinis)（`v1.15`）构建的 GPL-3.0 开源派生项目，在完整保留全端侧 iOS Agent 运行时的基础上，带来开箱即用的程序化 WebGL 数字墙舞台、内置牧濑红莉栖人格、端侧离线日语 GPT-SoVITS 流式配音、可选 Live2D 渲染以及本地混合 E5 + BM25 角色记忆检索。**

> **非官方非商业同人项目声明**
> 《命运石之门》（*STEINS;GATE*）系列世界观、牧濑红莉栖角色及「Amadeus」设定版权归 MAGES. / Chiyomaru Studio / Nitroplus 所有。
> 本仓库仅作个人技术学习与非商业同人致敬。**仓库内零分发任何受版权保护的角色模型、Live2D Cubism Core 二进制、语音模型权重/参考音频或原作逐字剧本。**
> 零外部资源包即可直接编译运行，并可在应用内「设置」中按需热导入三类外部资源包。

---

## 开箱即用能力（`Cmd+R` 零外部资源包即可体验）

无需准备任何语音权重、Live2D 模型或知识库，直接拉取代码构建即可使用：

- **程序化 WebGL 数字墙外壳（`~636 KB`）**：首次启动默认开启（**设置 → Amadeus → 聊天舞台背景（数字墙 / Live2D）**），使用内置 PixiJS WebGL 纯代码绘制 `#131313` 网格、0/1 滚动数字墙与底部羽化弹幕阅读窗（`src/ios/Resources/WebResources/`）。
- **内置 Amadeus · 牧濑红莉栖人格（`SOUL.md`）**：首次启动自动通过 `SoulStore` 预置角色人格设定，随时可在 **设置 → Soul** 查看或自定义修改。
- **自带完整 OpenMinis 底座**：100% 保留上游 **[OpenMinis](https://github.com/OpenMinis/OpenMinis)** 能力——自带 API Key 多模型聊天运行时（Claude、GPT、Gemini、OpenAI 兼容接口）、端侧 ARM64 Alpine Linux 沙盒（`deps/ish`）、浏览器自动化、可扩展 Skills 与持久化记忆、Tailscale 组网与 rclone 备份，以及 iOS 系统工具与扩展。
- **三类资源包完全独立解耦（$2^3 = 8$ 种组合全部开箱可用）**：你可以按需导入 **0 / 1 / 2 / 3 个**外部资源包，任何缺失组合均零报错、零无效工具注入：
  - **仅导入 Live2D 角色包**（关闭语音或未导入 `.gsvbundle`）：在羽化对话窗后方以默认待机姿态渲染角色。
  - **日语流式配音（`amadeus_perform`）**：严格受 **「启用 Amadeus 日语语音」且已导入可用 `.gsvbundle` 语音包** 双重门控，未导入语音包时不会向模型注入表演工具。
  - **本地角色知识检索（`search_vn_knowledge`）**：严格受 **「启用本地 RAG」且已导入可用 RAG 知识包** 双重门控，内存空闲/紧张时自动转入 `.standby` 待机并在下次查询时透明重载。

### 在 OpenMinis 之上新增的核心子系统

| 子系统 | 核心亮点 |
|---|---|
| **端侧离线日语流式 TTS** | 通过远程 SPM 接入 [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple)（`GSVKit`，MIT）实现 Apple Silicon Core ML GPT-SoVITS 流式合成，配合宿主 `AmadeusPerformanceScheduler`、`TurnCurtainBarrier`（`30.0s` 合成超时 + 延迟补偿声画文同步开闸）、`AmadeusAudioStreamPlayer`、30 Hz RMS 口型包络与 `AmadeusJapaneseFrontend` 专词/缩写预归一化。 |
| **程序化 WebGL + 可选 Live2D 舞台** | App 内仅打包 `~636 KB` 裸程序化 PixiJS WebGL 外壳（`src/ios/Resources/WebResources/`）。导入 Cubism 4 Live2D 角色包后，由 `LocalWebResources` 通过按版本隔离的 `amadeus://scene/local/_v/<ver>/` 路由安全加载，内置规范路径防逃逸校验与 `.motion3.json` 曲线段数自动修复。 |
| **端侧混合角色 RAG** | 本地 `intfloat/multilingual-e5-small` FP32 Core ML 稠密向量 + BM25 稀疏检索 RRF 融合（`CharacterRAGService`），支持 `.standby` 空闲内存释放、按需透明重载以及 Hop 0→1 `< 600 MiB` 内存削峰协同。 |
| **原子化三包热导入（`AmadeusPackStore`）** | 在「设置」中直接通过系统「文件」选择导入、替换或移除 `.gsvbundle`、RAG 与 Live2D 资源包。所有包均经临时暂存、符号链接安全校验、原子晋升至 `Documents/AmadeusPacks/<kind>/versions/<uuid>/`（关闭 iCloud 备份）、引用计数 `PackLease` 保护（防热切换 `SIGBUS`）并自动垃圾回收旧版本。 |

---

## 三步快速上手（iOS）

**→ 完整编译环境依赖、自定义资源包导出命令与排错指南请见 [BUILDING.md](BUILDING.md)。**

### 1. 克隆仓库并构建 OpenMinis 原生依赖

```sh
git clone --recurse-submodules https://github.com/Tina-KameHame/Amadeus-iOS.git
cd Amadeus-iOS

# 注意顺序：FFmpeg 依赖 LAME，需先构建 LAME。
./deps/build_lame.sh && ./deps/build_ffmpeg.sh
./deps/build_ish.sh && ./deps/prepare_alpine_rootfs.sh
./deps/build_rclone_ios.sh
```

### 2. 配置本机签名并按下 `Cmd+R`

```sh
cp src/ios/Configs/ProviderCustomization.xcconfig.example \
   src/ios/Configs/ProviderCustomization.xcconfig
cp src/ios/Local.xcconfig.example src/ios/Local.xcconfig
# 在 src/ios/Local.xcconfig 中填写你自己的 DEVELOPMENT_TEAM 与唯一 APP_BUNDLE_ID。

open src/ios/Amadeus.xcodeproj
```

选择 **Amadeus** Scheme 并按 **`Cmd+R`** 运行至 iPhone（iOS 18.0+）。Xcode 会自动通过 Swift Package Manager 拉取 [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple)（`0.1.0`）及其预编译 `OpenJTalk.xcframework`。

### 3. 在应用内「设置」按需热导入外部资源包

将以下任意自备资源包拷贝至 iPhone「文件」App 后，直接在应用内导入即可（无需重新编译 Xcode）：

1. **语音包（`.gsvbundle`）** —— **设置 → Amadeus → 语音包（`.gsvbundle`）**：
   - 在 macOS 上使用 [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple) 的 `gsv-apple export` 命令自行导出 GPT-SoVITS Core ML 语音包（自动打包 OpenJTalk 词典与 Core ML `.mlmodelc` 产物，并内置 $P_{\text{safe}} \ge 16$ 安全导出门禁）。
2. **RAG 知识包（`AmadeusRAG`）** —— **设置 → RAG → RAG 知识包**：
   - **最快体验（开箱即用脱敏包）**：直接前往 [**GitHub Releases（`rag-pack-v1`）**](https://github.com/Tina-KameHame/Amadeus-iOS/releases/tag/rag-pack-v1) 下载预构建好的纯中文脱敏知识包 **`AmadeusRAG-Sanitized-v1.zip`**（内置 MIT 协议的 `intfloat/multilingual-e5-small` 预编译 `E5SmallFP32.mlmodelc`，零原作逐字台词），在 iPhone「文件」中解压后导入 `AmadeusRAG-Sanitized` 文件夹。
   - **自定义角色知识包**：也可使用 `Amadeus_RAG/scripts/export_ios_resources.py --mode custom --input-jsonl <你的知识库.jsonl>` 从任意自定义 JSONL 构建专属知识包（详见 [BUILDING.md](BUILDING.md)）。
3. **Live2D 角色包（`AmadeusLive2D`）** —— **设置 → Amadeus → Live2D 角色包**：
   - 请直接前往 [Live2D Inc.](https://www.live2d.com/) 官方渠道获取 Cubism SDK for Web 中的专有运行库 `live2dcubismcore.min.js`（本仓库不分发该文件）。
   - 将 `live2dcubismcore.min.js` 与任意 Cubism 4 模型目录（含 `*.model3.json`、`.moc3`、贴图、物理、表情与动作文件）放在同一文件夹下，在设置中导入即可。
   - **参考模型来源与原作者署名寻访说明**：开发测试阶段所使用的红莉栖 Cubism 4 模型来源于社区仓库 [`ai-poet/amadeus-system-new`](https://github.com/ai-poet/amadeus-system-new)（`steinsGateKurisuNew`，文件内原始图层标注为 `红莉栖11.19saih.psd`）。目前我们暂未核实到该模型的原画师或 Live2D 绑定作者。**如果您是该模型的原作者，或知晓原作者与原始发布主页，欢迎提交 Issue 或联系我们**，我们将第一时间补充规范署名，或按原作者意愿处理相关说明。

---

## 仓库目录结构

```text
src/ios/                         Amadeus-iOS 主应用（Swift 6 / SwiftUI）及 Share、Widget、FileProvider 扩展
  ├─ Configs/AmadeusBase.xcconfig  中立开源默认配置（Bundle ID / App Group / Team）
  ├─ Agent/Amadeus/                GSVKit 适配层、表演调度器、TurnCurtainBarrier、PackStore、Live2D 桥接
  ├─ Agent/RAG/                    CharacterRAGService（.standby 生命周期与 PackStore 集成）
  └─ Resources/WebResources/       内置 ~636 KB 纯程序化 WebScene 外壳（零 local/ Live2D 资产）
Amadeus_Speech_Live2D/           WebScene TypeScript/PixiJS 源码、单元测试与 sync-web.sh
Amadeus_RAG/                     Core ML E5 转换/导出脚本与 Swift 原生 RAG 检索模块
src/android/                     上游 OpenMinis Android 应用
deps/                            上游 OpenMinis 原生依赖构建脚本与子模块（iSH、PRoot）
docs/specs/                      架构与开源规范文档（`amadeus-architecture.md`、`open-source-consolidation-plan.md`）
```

---

## 致谢

Amadeus-iOS 构建于 **[OpenMinis](https://github.com/OpenMinis/OpenMinis)** 及众多优秀开源项目之上，完整依赖版本与许可证清单请见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。

- **底层框架**：
  - [OpenMinis](https://github.com/OpenMinis/OpenMinis) —— 全端侧本地隐私 iOS Agent 运行时、ARM64 iSH Linux 沙盒（`deps/ish`）与完整应用底座。
- **本地语音合成与端侧移植**：
  - [`gsv-apple`（`GSVKit`）](https://github.com/Tina-KameHame/gsv-apple)（MIT）—— Apple Silicon Core ML GPT-SoVITS 离线流式推理框架与 VoiceBundle 导出工具。
  - [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS)（MIT）—— 高表现力少样本语音合成架构。
  - [Open JTalk & MeCab & naist-jdic](https://github.com/r9y9/open_jtalk)（BSD / Modified BSD）—— 原生日语分词、读音与韵律前端支持。
  - [pyopenjtalk](https://github.com/r9y9/pyopenjtalk)（MIT）—— 原生日语文本预处理与声调标注参考。
  - [Apple coremltools](https://github.com/apple/coremltools)（BSD-3-Clause）—— 端侧 Core ML 有状态缓存与计算图编译工具链。
  - [GPT-SoVITS-ANE](https://github.com/baicai-1145/GPT-SoVITS-ANE)、[FluidAudio](https://github.com/FluidInference/FluidAudio)、[VOICEVOX](https://github.com/VOICEVOX/voicevox) —— 社区端侧移植思路致谢。
- **角色记忆检索（RAG）**：
  - [intfloat/multilingual-e5-small](https://huggingface.co/intfloat/multilingual-e5-small)（MIT）—— 端侧多语言语义向量编码底座。
  - [FrancescoCaracciolo/Amadeus](https://github.com/FrancescoCaracciolo/Amadeus) —— 早期社区 Amadeus Web 端原型启发。
- **Live2D 与视觉渲染**：
  - **角色原案：huke** —— 《命运石之门》牧濑红莉栖角色设计。
  - [ai-poet/amadeus-system-new](https://github.com/ai-poet/amadeus-system-new) —— 社区 Live2D 模型参考来源（`steinsGateKurisuNew`；如您是或知晓 `红莉栖11.19saih.psd` 的原作者，欢迎提 Issue 以便我们正式致谢署名）。
  - [PixiJS](https://github.com/pixijs/pixijs)（MIT）—— WebGL 场景渲染支持。
  - [pixi-live2d-display](https://github.com/guansss/pixi-live2d-display)（MIT）—— WebGL Live2D 模型驱动与物理形变运算支持。
  - [Live2D Cubism Core](https://www.live2d.com/)（Live2D Inc.，专有运行库，**不随本仓库分发**，由用户在运行时自行提供）。

---

## 原作致敬与开源协议

- 《命运石之门》（*STEINS;GATE*）系列世界观、牧濑红莉栖角色及「Amadeus」设定版权归 MAGES. / Chiyomaru Studio / Nitroplus 所有。本项目仅作个人技术学习与非商业同人致敬。
- Amadeus-iOS 采用 **[GNU General Public License v3.0](LICENSE)** 协议开源（继承自上游 OpenMinis 与 `deps/ish`）。独立语音推理引擎 [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple) 采用 MIT 协议。完整许可证清单见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
