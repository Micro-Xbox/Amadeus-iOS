# Building Amadeus-iOS (OpenMinis iOS Fork)

Amadeus-iOS builds on the upstream OpenMinis iOS Agent runtime and ships a full ARM64 Linux sandbox (`deps/ish`) inside the app, so a first build is not just "open the project and press Run": the native dependencies (iSH, FFmpeg, LAME, rclone) and the Alpine rootfs are **built from source by the scripts in `deps/`**, not committed as binaries. Budget ~30–60 minutes for the first build; afterwards the artifacts are cached on disk and normal builds are fast.

> **iOS-only fork**: This repository contains only the iOS app. If you are looking for the upstream Android client, see [OpenMinis/OpenMinis](https://github.com/OpenMinis/OpenMinis).

Zero proprietary asset packs (`.gsvbundle`, `AmadeusRAG`, Live2D models, or Cubism Core) are required to compile or run the app. All three packs can be hot-imported later from the in-app **Settings** screen.

Read the section for your platform end to end before starting — the steps are
ordered by dependency, and skipping one produces confusing link errors later.

---

## Common setup

Clone with submodules — the iSH fork is a git submodule, and a clone
without it will fail at the native build step:

```sh
git clone --recurse-submodules https://github.com/Tina-KameHame/Amadeus-iOS.git
cd Amadeus-iOS

# Already cloned without --recurse-submodules?
git submodule update --init --recursive
```

| Submodule | Repository | Used by |
|---|---|---|
| `deps/ish` | [OpenMinis/ish-arm64](https://github.com/OpenMinis/ish-arm64) | iOS sandbox kernel |

### Build-time customization

Some values are injected at build time and are **not** in this repository.
Copy the templates before building:

```sh
cp src/ios/Configs/ProviderCustomization.xcconfig.example \
   src/ios/Configs/ProviderCustomization.xcconfig

cp src/ios/Local.xcconfig.example \
   src/ios/Local.xcconfig
```

Leaving the values empty is fine — **the app compiles and runs**. A value is
only required by the feature that uses it, and that feature fails loudly at
runtime when it is missing. API-key based sign-in works without any
customization.

### `ANTHROPIC_OAUTH_IDENTIFIER_PROMPT`

Only relevant if you want to **sign in with Claude OAuth credentials** rather
than an Anthropic API key.

When a request is authenticated with OAuth, Anthropic's endpoint expects the
system prompt to begin with the identifying line that Claude Code itself
sends; without it the request is rejected. The build injects that line from
this value, so OAuth sign-in fails at runtime while it is empty.

We do not ship a value. Supply your own if you need this path — other
open-source projects that talk to the same endpoint declare the same
identifier, for example
[claude-relay-service](https://github.com/Wei-Shaw/claude-relay-service),
which you can consult for the exact wording.

Everything else — Anthropic API keys, and every other provider — works
without setting this.

---

## iOS

### Requirements

| Tool | Version / notes |
|---|---|
| macOS | Apple Silicon strongly recommended (see the simulator note below) |
| Xcode | With the iOS SDK; the `Amadeus` app target deploys to **iOS 18.0+** and **Swift 6.0** |
| Metal Toolchain | `xcodebuild -downloadComponent MetalToolchain` — recent Xcode ships it as a separate component |
| Homebrew packages | `brew install ninja llvm libarchive pkg-config` |
| Python 3 + Meson | `pip3 install meson` |
| Go | **1.25+** (`brew install go`), for rclone |

`llvm` is needed to compile the guest VDSO, `libarchive` to unpack the rootfs,
and Meson/Ninja to build the iSH kernel.

The Metal Toolchain matters even though the build succeeds without it: FFmpeg's
`configure` probes for the `metal` compiler and, when it is missing, **silently
drops** the Metal-backed `yadif_videotoolbox` deinterlace filter. Check with
`xcrun -sdk iphoneos metal --version` before running `build_ffmpeg.sh`.

### 1. Build the native dependencies

Run these from the repository root, **in this order** — FFmpeg links against
LAME, so LAME must exist first or MP3 encoding is silently dropped:

```sh
./deps/build_lame.sh          # → deps/lame-build/lib/libmp3lame.a
./deps/build_ffmpeg.sh        # → deps/frameworks/*.framework  (LGPL config)
./deps/build_ish.sh           # → deps/libs/*.a, deps/include/, deps/resources/
./deps/prepare_alpine_rootfs.sh   # → deps/resources/alpine-rootfs.zip
./deps/build_rclone_ios.sh    # → deps/frameworks/Rclone.xcframework
```

What each produces:

- **`build_lame.sh`** — LAME 3.100 as a static library for arm64.
- **`build_ffmpeg.sh`** — FFmpeg 6.1.2 as per-library `.framework` bundles plus
  an umbrella `FFmpeg.framework`. Configured **LGPL**: do not add
  `--enable-gpl` or `--enable-nonfree` — see [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
- **`build_ish.sh`** — `libish`, `libish_emu`, `libfakefs` from the `deps/ish`
  submodule, plus headers and the VDSO.
- **`prepare_alpine_rootfs.sh`** — downloads Alpine aarch64 minirootfs and
  converts it to iSH's fakefs format.
- **`build_rclone_ios.sh`** — rclone as a static-library XCFramework (device
  and simulator slices) for the backup feature's remote destinations (SMB /
  WebDAV / SFTP / S3 / FTP). Needs only the Go toolchain, not gomobile. The
  linked backends are listed in `deps/rclone-mobile/backends/backends.go`.

The Xcode project references `deps/libs/`, `deps/include/`, `deps/frameworks/`
and `deps/resources/` relative to the project, so nothing needs to be copied
by hand.

### 2. Configure signing (`Local.xcconfig`) and build the app

This repository ships neutral open-source defaults in `src/ios/Configs/AmadeusBase.xcconfig`:

- `APP_BUNDLE_ID = org.amadeus.ios.local`
- `APP_GROUP_ID = group.$(APP_BUNDLE_ID)`
- `FILE_PROVIDER_DOMAIN_ID = $(APP_BUNDLE_ID).files`
- `DEVELOPMENT_TEAM =` (empty)

All targets (`Amadeus`, `MinisShare`, `MinisFileProvider`, `AgentWidgetExtension`, `MinisTests`, `MinisUITests`), all 4 `.entitlements` files, all 4 `Info.plist` files, and `src/ios/Shared/AppIdentifiers.swift` derive from those build settings automatically.

For device signing, copy the gitignored local override template and set your own Apple Developer Team ID and unique reverse-DNS Bundle ID:

```sh
cp src/ios/Local.xcconfig.example src/ios/Local.xcconfig
```

`src/ios/Minis.entitlements` omits iCloud, NFC Tag Reading, WeatherKit, and Push Notifications for Personal Team signing, and `MinisLocalOnly = YES` in `src/ios/Info.plist` keeps those optional cloud services disabled while retaining App Groups, HealthKit, HomeKit, and local notifications.

Open the Xcode project and select the **Amadeus** scheme:

```sh
open src/ios/Amadeus.xcodeproj
```

Swift Package Manager automatically fetches [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple) (`upToNextMinorVersion` `0.1.0`) along with its precompiled `OpenJTalk.xcframework` binary target.

From the command line (unsigned zero-asset verification build):

```sh
xcodebuild -project src/ios/Amadeus.xcodeproj -scheme Amadeus \
           -configuration Debug -destination 'generic/platform=iOS' \
           CODE_SIGNING_ALLOWED=NO build
```

> **Simulator builds need simulator-architecture dependencies.** The scripts
> above build for **device arm64**. Linking a simulator build against them
> fails with `building for 'iOS-simulator', but linking in object file built
> for 'iOS'` (or a missing-symbol error for x86_64 on Intel Macs). Build for a
> device destination, or rebuild the native deps for the simulator SDK.

### 3. Preparing & hot-importing optional external packs

Amadeus-iOS launches out of the box with the bare procedural WebGL grid/digit-wall backdrop (`src/ios/Resources/WebResources/`). You can prepare and import any combination of the three optional asset packs into the app via **Settings** (each pack is staged, validated, and promoted atomically under `Documents/AmadeusPacks/` with iCloud backup exclusion):

1. **Voice Pack (`.gsvbundle`)** — exported with [`gsv-apple`](https://github.com/Tina-KameHame/gsv-apple):
   - Use `gsv-apple export` on macOS to export your Core ML GPT-SoVITS voice bundle (automatically packages `bundle_manifest.json`, `.mlmodelc` artifacts, multi-voice prompts, and OpenJTalk dictionary, enforcing $P_{\text{safe}} \ge 16$).
   - Copy the `.gsvbundle` folder to your iPhone's **Files** app and import via **Settings → Amadeus → 语音包（`.gsvbundle`）→ 导入**.
2. **RAG Knowledge Pack (`AmadeusRAG`)**:
   - **Quickest path (ready-to-import sanitized pack)**: Download `AmadeusRAG-Sanitized-v1.zip` from [**GitHub Releases (`rag-pack-v1`)**](https://github.com/Tina-KameHame/Amadeus-iOS/releases/tag/rag-pack-v1) (MIT `intfloat/multilingual-e5-small` precompiled `E5SmallFP32.mlmodelc` + sanitized pure-Chinese summaries, zero verbatim VN lines), unzip it into your iPhone's **Files** app, and import the `AmadeusRAG-Sanitized` folder via **Settings → RAG → RAG 知识包 → 导入**.
   - **Custom character pack (fresh clone)**: Download `intfloat/multilingual-e5-small` and convert to Core ML (`python3 Amadeus_RAG/scripts/embedding_model.py --download && python3 Amadeus_RAG/scripts/convert_e5_coreml.py`), then run:
     ```sh
     python3 Amadeus_RAG/scripts/export_ios_resources.py \
       --mode custom \
       --input-jsonl <your-chunks.jsonl> \
       --output <dest>/AmadeusRAG-Custom
     ```
     On fresh clones, `export_ios_resources.py` automatically exports the Swift-compatible `tokenizer.json` and `tokenizer_config.json` from the cached E5 model and compiles `E5SmallFP32.mlmodelc` with SHA-256 `compiled_model_files` verification. Copy `<dest>/AmadeusRAG-Custom` to your iPhone's **Files** app and import via **Settings → RAG → RAG 知识包 → 导入**.
3. **Live2D Character Pack (`AmadeusLive2D`)**:
   - Obtain `live2dcubismcore.min.js` directly from Live2D Inc.'s official Cubism SDK for Web distribution (proprietary license; not redistributed in this repo).
   - Place `live2dcubismcore.min.js` and your Cubism 4 `model/*.model3.json` (plus all `.moc3`, textures, physics, expressions, and motions referenced by `FileReferences`) inside a single folder.
   - Copy the folder to your iPhone's **Files** app and import via **Settings → Amadeus → Live2D 角色包 → 导入** (the importer validates canonical containment and automatically repairs under-counted `.motion3.json` `Meta.TotalSegmentCount` values).

### 4. Rebuilding the bare WebScene shell & customizing App Icons

- **Rebuilding `src/ios/Resources/WebResources/`** (only needed if you edit `Amadeus_Speech_Live2D/live2ddemo/WebScene/`):
  ```sh
  cd Amadeus_Speech_Live2D/live2ddemo/WebScene
  npm ci
  npm run test
  ./scripts/sync-web.sh
  ```
  `sync-web.sh` excludes `local/` and asserts zero `live2dcubismcore.min.js` or `.moc3` files are copied into `src/ios/Resources/WebResources/`.
- **Custom App Icons**: The repository ships an original pure-geometric minimal `"A"` monogram icon set (`src/ios/AppIcon*.icon/`, `src/ios/Assets.xcassets/AppIcon.appiconset/Icon-1024*.png`, and `src/ios/Resources/AlternateIcons/AppIcon-{Light,Dark}.png`). To substitute your own artwork locally, replace those SVGs/PNGs before archiving.

### Targets

`Amadeus` (app), `MinisShare` (share extension), `AgentWidgetExtension`,
`MinisFileProvider`, plus `MinisTests` / `MinisUITests`.

---

## Troubleshooting

**`deps/ish` is empty** — the submodule was not initialised:
`git submodule update --init --recursive`.

**iOS: `Undefined symbols … _vstats_version` / `symbol(s) not found`** — FFmpeg
was not built, or was built for a different architecture than the one you are
linking. Rerun `./deps/build_ffmpeg.sh` and build for a device destination.

**iOS: `linking in object file built for 'iOS'` on a simulator build** — see
the simulator note above.

**iOS: MP3 encoding unavailable** — `build_lame.sh` did not run before
`build_ffmpeg.sh`. Rerun both in order.

**iOS: `There is no XCFramework found at '…/deps/frameworks/Rclone.xcframework'`**
— run `./deps/build_rclone_ios.sh` from this checkout and wait for its final
`==> …/deps/frameworks/Rclone.xcframework` output. Installing Go alone does not
produce the framework. Check that `Info.plist`, `ios-arm64/librclone.a`, and
`ios-arm64-simulator/librclone.a` exist inside that directory. If they are
already present, compare the absolute path in the error with this checkout;
an error from before the script finished can remain in Xcode's Issue
navigator. Use Product → Clean Build Folder, then build again. The framework
is a local build artifact and is not restored by switching Git branches.

**iOS: Personal Team signing reports Push Notifications / `aps-environment`**
— this local checkout removes the APNs entitlement and remote-notification
background mode. Ensure the Minis target uses `Minis.entitlements` for the
active build configuration, then build again. Do not enable Push Notifications
in Signing & Capabilities for this local configuration.

**iOS: `cannot execute tool 'metal' due to missing Metal Toolchain`** in the
FFmpeg build log, or the `yadif_videotoolbox` filter is absent — install it with
`xcodebuild -downloadComponent MetalToolchain`, then rerun
`./deps/build_ffmpeg.sh`.

**A feature throws about a missing configuration value** — that value comes
from the customization file; see [Build-time customization](#build-time-customization).

---

## Licensing note

Amadeus-iOS is **GPLv3** because it links iSH (GPLv3). If you
change how the native dependencies are built, keep FFmpeg on its LGPL
configuration and preserve the vendored `LICENSE` files. See
[LICENSE](LICENSE) and [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
