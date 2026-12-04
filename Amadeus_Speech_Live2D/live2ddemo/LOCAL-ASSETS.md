# 本地素材准备

角色素材和 Cubism Core 都不随仓库分发（见 README 第 8 节）。它们放在被 git 忽略的 `WebScene/public/local/` 下：

```
WebScene/public/local/
├── model/                      # 角色模型目录的完整副本，文件名、大小写、相对路径不变
│   └── 红莉栖.model3.json …
└── live2dcubismcore.min.js     # Live2D Cubism Core（官方运行库，专有许可）
```

## 本机当前使用的版本记录

- Cubism Core 5.1.0（文件头：Live2D Cubism Core，© Live2D Inc.，属于其专有许可协议中的 “Redistributable Code”），支持 moc3 版本到 5；本模型的 moc3 版本为 4。
- 下载地址：<https://cubism.live2d.com/sdk-web/cubismcore/live2dcubismcore.min.js>（Live2D 官方域名；pixi-live2d-display 的 README 也指向它，但它没有版本保证，可能随时变动）。
- SHA-256：`25ae938cb4fe282ce189b357bcc97e603d1e1f7ec78bf04150d401c23cdc792f`
- 官方正式渠道是 SDK for Web 压缩包里的同名文件：<https://www.live2d.com/en/download/cubism-sdk/>。

## 步骤

1. 从官方渠道取得 Cubism Core，记下版本、来源和许可条款：
   - 官方说明：<https://docs.live2d.com/en/cubism-sdk-manual/cubism-core/>
   - 许可：<https://www.live2d.com/en/sdk/license/>
2. 在 `WebScene/` 下运行：

   ```sh
   scripts/prepare-local.sh <模型目录> <live2dcubismcore.min.js 的路径>
   ```

   脚本会把模型目录复制到 `public/local/model/`，核对 `model3.json` 引用的文件都在，并放好 Core。
   第二个参数可以省略（只更新模型）。
3. `npm run dev`，打开页面。缺少 Core 或模型时，页面底部会写明缺的是哪一项，背景仍照常运行。

## 模型文件的已知问题

- `random2.motion3.json` 的 `Meta.TotalSegmentCount` 写的是 1，实际有 180 段。插件按这个数字预先分配数组，会在解析时抛错，动作无法播放。
  `prepare-local.sh` 会把 `public/local/` 里副本的这个数字改成实际值（只改副本，不动原目录）。每次重新运行脚本都会重新修正。
- `random1`–`random5` 的 `Meta.TotalPointCount` 比实际点数多 93，不影响播放，没有改。

## iOS 裸背景同步与应用内热导入

- **同步裸背景壳层至 iOS 工程**：在 `WebScene/` 运行 `./scripts/sync-web.sh`（会自动排除 `local/`，只将 `index.html` 与 `assets/*` 同步到 `src/ios/Resources/WebResources/`，绝不写入 `live2dcubismcore.min.js` 或 `.moc3`）。
- **iPhone 热导入 Live2D 角色包**：将包含 `live2dcubismcore.min.js` 与 `model/*.model3.json` 的目录传到 iPhone「文件」App，在 Amadeus App 内打开 **设置 → Amadeus → Live2D 角色包 → 导入** 即可（导入器会自动校验所有 `FileReferences` 并原位修复 `.motion3.json` 的 `Meta.TotalSegmentCount`）。

## 注意

- `npm run build` 在桌面调试时会把 `public/` 复制进 `dist/`；`dist/` 与 `public/local/` 均已被 git 忽略，请勿提交。iOS 同步脚本 `WebScene/scripts/sync-web.sh` 会强制剔除 `local/`。
- 插件 `pixi-live2d-display` 的 MIT 许可不覆盖角色素材或 Cubism Core，两者的许可要分别处理。
- 用 `?model=0` 打开页面可以跳过角色，单独检查背景；`?debug` 会显示动作/表情按钮。
