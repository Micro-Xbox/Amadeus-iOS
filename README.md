# Amadeus-iOS

English | [简体中文](README.zh-CN.md)

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
[![Platform: iOS 18+](https://img.shields.io/badge/Platform-iOS%2018%2B%20%2F%20Swift%206-lightgrey.svg)](BUILDING.md)

**An open-source GPL-3.0 fork of [OpenMinis](https://github.com/OpenMinis/OpenMinis) (`v1.15`) bringing an Amadeus-inspired experience to iOS — with a built-in procedural WebGL digital-wall stage, pre-seeded Makise Kurisu persona, offline Japanese GPT-SoVITS streaming speech, optional Live2D rendering, and on-device hybrid E5 + BM25 character memory retrieval.**

> **Unofficial Non-Commercial Fan Project Disclaimer**
> *STEINS;GATE*, Makise Kurisu, and *Amadeus* are trademarks / intellectual property of MAGES. / Chiyomaru Studio / Nitroplus.
> This repository is an unofficial, non-commercial technical fan project. **Zero copyrighted character models, Live2D Cubism Core binaries, voice weights/reference audio, or verbatim visual-novel scripts are distributed in this repository.**
> Out of the box, the app builds cleanly with zero proprietary assets and launches straight into a working Agent + procedural digital-wall stage. Users may optionally prepare and hot-import external asset packs at runtime from Settings.

---

## What Works Out of the Box (`Cmd+R`, Zero External Packs)

No external models, voice weights, or Live2D assets are required to compile and enjoy Amadeus-iOS:

- **Procedural WebGL Digital-Wall Stage Shell (`~636 KB`)**: Active on first launch (`Settings → Amadeus → 聊天舞台背景（数字墙 / Live2D）`), rendering the `#131313` grid + binary `0/1` digital wall backdrop and feathered chat scrim window via PixiJS WebGL (`src/ios/Resources/WebResources/`).
- **Built-in Amadeus · Makise Kurisu Persona (`SOUL.md`)**: Automatically pre-seeded on first launch via `SoulStore` and viewable or customizable anytime in **Settings → Soul**.
- **Full Upstream OpenMinis Framework**: Everything from upstream **[OpenMinis](https://github.com/OpenMinis/OpenMinis)** remains intact — BYO-LLM multi-provider chat runtime (Claude, GPT, Gemini, OpenAI-compatible), on-device ARM64 Alpine Linux sandbox (`deps/ish`), browser automation, extensible skills & persistent memory, Tailscale networking & rclone backup, and iOS system tools & extensions.
- **Independent 3-Pack Modularity (All $2^3 = 8$ Combinations Work)**: You can install **0, 1, 2, or all 3** optional packs in any combination with zero error toasts or wasted LLM tool calls:
  - **Live2D only** (Voice OFF or no `.gsvbundle`): displays the Live2D character in default idle pose behind the feathered chat window.
  - **Voice TTS (`amadeus_perform`)**: strictly gated on **Voice enabled AND an imported `.gsvbundle` voice pack** — never injected into LLM turns without a working local voice bundle.
  - **Local RAG (`search_vn_knowledge`)**: strictly gated on **RAG enabled AND an imported RAG pack** — transparently idles to `.standby` under memory pressure and reloads on next query.

### Subsystems Added on Top of OpenMinis

| Subsystem | Highlights |
|---|---|
| **Offline Japanese Streaming TTS** | Links remote Swift Package [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple) (`GSVKit`, MIT) for on-device Core ML GPT-SoVITS streaming synthesis, paired with host `AmadeusPerformanceScheduler`, `TurnCurtainBarrier` (`30.0s` synthesis timeout + latency-compensated audio/visual/text opening), `AmadeusAudioStreamPlayer`, 30 Hz RMS lip-sync envelopes, and `AmadeusJapaneseFrontend` proper-noun/acronym pre-normalization. |
| **Procedural WebGL + Optional Live2D Stage** | Bundles only a lightweight `~636 KB` bare procedural PixiJS WebGL shell (`src/ios/Resources/WebResources/`). When a Cubism 4 Live2D pack is imported, `LocalWebResources` serves it over a version-namespaced `amadeus://scene/local/_v/<ver>/` route with canonical symlink containment and automatic `.motion3.json` segment-count repair. |
| **On-Device Hybrid Character RAG** | Local `intfloat/multilingual-e5-small` FP32 Core ML dense + BM25 sparse RRF retrieval (`CharacterRAGService`) with `.standby` idle memory eviction, transparent reload on next query, and `< 600 MiB` Hop 0→1 peak-shaving before TTS synthesis. |
| **Atomic 3-Pack Hot-Import (`AmadeusPackStore`)** | Import, replace, or remove external `.gsvbundle`, RAG, and Live2D packs directly from iOS Files via Settings `.fileImporter`. Packs are staged, symlink-validated, promoted atomically to immutable `Documents/AmadeusPacks/<kind>/versions/<uuid>/` directories (`isExcludedFromBackup = true`), pinned by reference-counted `PackLease` handles to prevent `SIGBUS` during hot swaps, and garbage-collected automatically. |

---

## 3-Step Quick Start (iOS)

**→ See [BUILDING.md](BUILDING.md) for full toolchain prerequisites, custom pack export commands, and troubleshooting.**

### 1. Clone and build OpenMinis native dependencies

```sh
git clone --recurse-submodules https://github.com/Tina-KameHame/Amadeus-iOS.git
cd Amadeus-iOS

# Order matters: FFmpeg links against LAME.
./deps/build_lame.sh && ./deps/build_ffmpeg.sh
./deps/build_ish.sh && ./deps/prepare_alpine_rootfs.sh
./deps/build_rclone_ios.sh
```

### 2. Configure local signing and press `Cmd+R`

```sh
cp src/ios/Configs/ProviderCustomization.xcconfig.example \
   src/ios/Configs/ProviderCustomization.xcconfig
cp src/ios/Local.xcconfig.example src/ios/Local.xcconfig
# Edit src/ios/Local.xcconfig with your DEVELOPMENT_TEAM and unique APP_BUNDLE_ID.

open src/ios/Amadeus.xcodeproj
```

Select the **Amadeus** scheme and press **Run (`Cmd+R`)** on your iPhone (iOS 18.0+). Xcode automatically resolves [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple) (`0.1.0`) and its `OpenJTalk.xcframework` via Swift Package Manager.

### 3. Optionally hot-import external asset packs in Settings

Transfer any of the 3 optional packs to your iPhone's **Files** app and import them inside the app (no Xcode rebuild required):

1. **Voice Pack (`.gsvbundle`)** — **Settings → Amadeus → 语音包（`.gsvbundle`）**:
   - Export your own Core ML GPT-SoVITS voice bundle on macOS using [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple) (`gsv-apple export`, which bundles OpenJTalk dictionary + Core ML `.mlmodelc` artifacts and enforces the $P_{\text{safe}} \ge 16$ safety gate).
2. **RAG Knowledge Pack (`AmadeusRAG`)** — **Settings → RAG → RAG 知识包**:
   - **Quickest path**: Download the ready-to-import sanitized pure-Chinese pack **`AmadeusRAG-Sanitized-v1.zip`** from [**GitHub Releases (`rag-pack-v1`)**](https://github.com/Tina-KameHame/Amadeus-iOS/releases/tag/rag-pack-v1) (MIT `intfloat/multilingual-e5-small` precompiled `E5SmallFP32.mlmodelc`, zero verbatim VN scripts), unzip it in iOS Files, and import the `AmadeusRAG-Sanitized` folder.
   - **Custom character pack**: Build your own pack from any JSONL knowledge base using `Amadeus_RAG/scripts/export_ios_resources.py --mode custom --input-jsonl <your.jsonl>` (see [BUILDING.md](BUILDING.md)).
3. **Live2D Character Pack (`AmadeusLive2D`)** — **Settings → Amadeus → Live2D 角色包**:
   - Obtain the proprietary `live2dcubismcore.min.js` directly from [Live2D Inc.](https://www.live2d.com/) (Cubism SDK for Web; not distributed in this repository).
   - Pair it with a Cubism 4 model folder (`*.model3.json` + `.moc3` + textures/physics/expressions/motions) and import the folder in Settings.
   - **Reference model pointer & creator attribution note**: During development, testing used the community-circulated Kurisu Cubism 4 model found in [`ai-poet/amadeus-system-new`](https://github.com/ai-poet/amadeus-system-new) (`steinsGateKurisuNew`, whose internal source layer tag reads `红莉栖11.19saih.psd`). We have not yet been able to confirm the original illustrator / Live2D rigger. **If you are the original artist/rigger, or if you know the original creator or distribution page, please open an issue or reach out** so we can add proper credit or honor any licensing/removal requests immediately.

---

## Repository Layout

```text
src/ios/                         Amadeus-iOS app (Swift 6 / SwiftUI) + Share, Widget & FileProvider extensions
  ├─ Configs/AmadeusBase.xcconfig  Neutral open-source Bundle ID / App Group / Team defaults
  ├─ Agent/Amadeus/                GSVKit adapter, scheduler, TurnCurtainBarrier, PackStore, Live2D bridge
  ├─ Agent/RAG/                    CharacterRAGService (.standby lifecycle & PackStore integration)
  └─ Resources/WebResources/       Bare ~636 KB procedural WebScene shell (zero local/ Live2D assets)
Amadeus_Speech_Live2D/           WebScene TypeScript/PixiJS source, tests, and sync-web.sh
Amadeus_RAG/                     Core ML E5 conversion/export scripts & Swift RAG runtime modules
src/android/                     Upstream OpenMinis Android app
deps/                            Upstream OpenMinis native dependency build scripts & submodules (iSH, PRoot)
docs/specs/                      Architecture specs (`amadeus-architecture.md`, `open-source-consolidation-plan.md`)
```

---

## Acknowledgements

Amadeus-iOS stands on the shoulders of **[OpenMinis](https://github.com/OpenMinis/OpenMinis)** and the open-source projects powering both apps. Full version and license details are documented in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).

- **Base Framework**:
  - [OpenMinis](https://github.com/OpenMinis/OpenMinis) — on-device privacy-first iOS Agent runtime, ARM64 iSH Linux sandbox (`deps/ish`), and full upstream app foundation.
- **On-Device Speech Synthesis & Porting**:
  - [`gsv-apple` (`GSVKit`)](https://github.com/Tina-KameHame/gsv-apple) (MIT) — Apple Silicon Core ML GPT-SoVITS offline streaming inference framework & VoiceBundle export CLI.
  - [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS) (MIT) — expressive few-shot voice synthesis architecture.
  - [Open JTalk & MeCab & naist-jdic](https://github.com/r9y9/open_jtalk) (BSD / Modified BSD) — native Japanese tokenization, pronunciation, and prosody frontend.
  - [pyopenjtalk](https://github.com/r9y9/pyopenjtalk) (MIT) — Japanese text preprocessing and accent labeling reference.
  - [Apple coremltools](https://github.com/apple/coremltools) (BSD-3-Clause) — stateful Core ML graph compilation toolchain.
  - [GPT-SoVITS-ANE](https://github.com/baicai-1145/GPT-SoVITS-ANE), [FluidAudio](https://github.com/FluidInference/FluidAudio), [VOICEVOX](https://github.com/VOICEVOX/voicevox) — community porting inspiration and references.
- **Character Memory Retrieval (RAG)**:
  - [intfloat/multilingual-e5-small](https://huggingface.co/intfloat/multilingual-e5-small) (MIT) — multilingual semantic embedding backbone.
  - [FrancescoCaracciolo/Amadeus](https://github.com/FrancescoCaracciolo/Amadeus) — early community Amadeus web prototype inspiration.
- **Live2D & Visual Rendering**:
  - **huke** — original *STEINS;GATE* Makise Kurisu character design.
  - [ai-poet/amadeus-system-new](https://github.com/ai-poet/amadeus-system-new) — community Live2D model reference (`steinsGateKurisuNew`; if you are or know the original artist/rigger of `红莉栖11.19saih.psd`, please open an issue so we can give full credit).
  - [PixiJS](https://github.com/pixijs/pixijs) (MIT) — WebGL scene rendering.
  - [pixi-live2d-display](https://github.com/guansss/pixi-live2d-display) (MIT) — WebGL Live2D model driving and physics integration.
  - [Live2D Cubism Core](https://www.live2d.com/) (Live2D Inc., proprietary — **not distributed**; user-supplied at runtime).

---

## Original Work Tribute & License

- *STEINS;GATE*, Makise Kurisu, and *Amadeus* are copyright MAGES. / Chiyomaru Studio / Nitroplus. This project is strictly for personal technical learning and non-commercial fan tribute.
- Amadeus-iOS is licensed under the **[GNU General Public License v3.0](LICENSE)** (inheriting GPL-3.0 from upstream OpenMinis and `deps/ish`). Its standalone speech engine [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple) is MIT-licensed. See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for the complete license inventory.
