import { Matrix, RenderTexture, type Container, type Renderer } from 'pixi.js';
import type { Occluder } from './occluder';

/**
 * Live2D character wrapper around `pixi-live2d-display`.
 *
 * Proprietary character assets and Cubism Core are supplied externally via `local/model-entry.json`
 * (never bundled in Git or the base app binary).
 */
const CHARACTER = {
  entryUrl: 'local/model-entry.json',
  defaultCoreUrl: 'local/live2dcubismcore.min.js',
  // Scale proportionally from canvas bounds so the bust base stays anchored to the bottom edge.
  // The source canvas contains ~16% horizontal transparent padding, allowing widthFit = 1.2 in portrait.
  fit: { widthFit: 1.2, heightFit: 1 },
  // Downsampled occluder grid parameters (in CSS pixels) with padding for idle arm/hair motion.
  occluder: { cell: 8, pad: 2, alphaThreshold: 40 },
};

export interface CharacterEntryManifest {
  available: boolean;
  modelUrl?: string;
  coreUrl?: string;
}

/**
 * Typed error raised when no external Live2D character pack or Cubism Core runtime is installed.
 * Native hosts treat this as a normal bare-procedural-background mode rather than a fatal error.
 */
export class CharacterAssetUnavailableError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'CharacterAssetUnavailableError';
  }
}

const CHIN_CANVAS_FRACTION = 0.40;
const COLLARBONE_CANVAS_FRACTION = 0.52;
const STRIPPED_MOTION_PARAMS = new Set(['ParamMouthOpenY', 'ParamMouthForm']);

function clamp01(value: number): number {
  if (!Number.isFinite(value)) return 0;
  if (value <= 0) return 0;
  if (value >= 1) return 1;
  return value;
}

interface MotionCurveData {
  id?: string;
}

interface MotionWithData {
  _motionData?: {
    curveCount: number;
    curves: MotionCurveData[];
  };
}

interface MotionManagerHookable {
  createMotion?: (data: unknown, group: string, definition: unknown) => unknown;
  motionGroups?: Record<string, unknown[]>;
  on?: (event: string, fn: (...args: unknown[]) => void) => void;
  off?: (event: string, fn: (...args: unknown[]) => void) => void;
}

function stripMouthCurvesFromMotion(motion: unknown): void {
  if (!motion || typeof motion !== 'object') return;
  const motionData = (motion as MotionWithData)._motionData;
  if (!motionData || !Array.isArray(motionData.curves)) return;
  const count =
    typeof motionData.curveCount === 'number'
      ? Math.min(motionData.curveCount, motionData.curves.length)
      : motionData.curves.length;
  const kept = motionData.curves
    .slice(0, count)
    .filter((curve) => !curve?.id || !STRIPPED_MOTION_PARAMS.has(curve.id));
  if (kept.length !== count || motionData.curves.length !== kept.length) {
    motionData.curves = kept;
    motionData.curveCount = kept.length;
  }
}

export interface CharacterLayoutMetrics {
  chinYRatio: number;
  collarboneYRatio: number;
  width: number;
  height: number;
}

interface MouthCoreModel {
  setParameterValueById(parameterId: string, value: number, weight?: number): void;
}

function hasParameterSetter(coreModel: unknown): coreModel is MouthCoreModel {
  return (
    typeof coreModel === 'object' &&
    coreModel !== null &&
    'setParameterValueById' in coreModel &&
    typeof (coreModel as MouthCoreModel).setParameterValueById === 'function'
  );
}

export interface Character {
  container: Container;
  layout(width: number, height: number): CharacterLayoutMetrics;
  /** Render the character to a small offscreen texture to compute background occlusion. */
  occluder(renderer: Renderer): Occluder;
  /** Advance character animations by `dtMs` from the single scene ticker. */
  update(dtMs: number): void;
  /** Update the target `ParamMouthOpenY` openness and active lip-sync ownership flag. */
  setMouthState(openness: number, active: boolean): void;
  motions(): { group: string; count: number }[];
  expressions(): string[];
  playMotion(group: string, index?: number): Promise<boolean>;
  setExpression(name: string): Promise<boolean>;
  resetExpression(): void;
  describe(): string;
  destroy(): void;
}

/**
 * Dynamically load an external classic script tag (used for Live2D Cubism Core).
 *
 * @param src Script URL relative to the document base URI.
 */
function loadScript(src: string) {
  return new Promise<void>((resolve, reject) => {
    const script = document.createElement('script');
    script.src = src;
    script.onload = () => resolve();
    script.onerror = () => reject(new Error(`无法加载 ${src}`));
    document.head.appendChild(script);
  });
}

/** Query the host's virtual `local/model-entry.json` endpoint for installed Live2D pack entrypoints. */
export async function resolveCharacterEntry(): Promise<{ modelUrl: string; coreUrl: string }> {
  let response: Response;
  try {
    response = await fetch(new URL(CHARACTER.entryUrl, document.baseURI).href, { cache: 'no-store' });
  } catch {
    throw new CharacterAssetUnavailableError('未安装 Live2D 角色包（model-entry.json 不可达）');
  }
  if (response.status === 404) {
    throw new CharacterAssetUnavailableError('未安装 Live2D 角色包（HTTP 404）');
  }
  if (!response.ok) {
    throw new Error(`model-entry.json 请求失败（HTTP ${response.status}）`);
  }
  let entry: CharacterEntryManifest;
  try {
    entry = (await response.json()) as CharacterEntryManifest;
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new Error(`model-entry.json 解析失败：${detail}`);
  }
  if (!entry || entry.available !== true || !entry.modelUrl) {
    throw new CharacterAssetUnavailableError('未安装 Live2D 角色包（available=false）');
  }
  return {
    modelUrl: entry.modelUrl,
    coreUrl: entry.coreUrl || CHARACTER.defaultCoreUrl,
  };
}

/** Ensure the proprietary Live2D Cubism Core runtime is loaded before importing the plugin. */
export async function ensureCubismCore(coreUrl: string) {
  const present = () => Boolean((window as unknown as { Live2DCubismCore?: unknown }).Live2DCubismCore);
  if (present()) return;
  try {
    await loadScript(coreUrl);
  } catch {
    // Missing/corrupt asset error is reported uniformly below.
  }
  if (!present()) {
    throw new Error(`Cubism Core 加载失败（${coreUrl}），请检查已导入的 Live2D 角色包是否包含有效的 live2dcubismcore.min.js`);
  }
}

/**
 * Wrap an async initialization step with a Chinese stage prefix on error.
 *
 * @param name Stage label for user-facing error diagnostics.
 * @param run Async operation to execute.
 */
async function step<T>(name: string, run: () => Promise<T>): Promise<T> {
  try {
    return await run();
  } catch (error) {
    if (error instanceof CharacterAssetUnavailableError) {
      throw error;
    }
    const detail = error instanceof Error ? error.message : String(error);
    throw new Error(`${name}：${detail}`);
  }
}

/**
 * Load Cubism Core, `pixi-live2d-display`, and the dynamically resolved Live2D model without internal tickers.
 *
 * @returns Initialized `Character` controller bound to `beforeModelUpdate` for lip-sync.
 */
export async function createCharacter(): Promise<Character> {
  const entry = await resolveCharacterEntry();
  await step('运行库', () => ensureCubismCore(entry.coreUrl));
  const { Live2DModel, MotionPriority } = await step('插件', () => import('pixi-live2d-display/cubism4'));

  // Disable autoUpdate and autoInteract so the single scene ticker owns all timing.
  const modelUrl = new URL(entry.modelUrl, document.baseURI).href;
  const model = await step('模型', () => Live2DModel.from(modelUrl, { autoUpdate: false, autoInteract: false }));
  model.anchor.set(0.5, 1);

  const manager = model.internalModel.motionManager;
  const expressionManager = manager.expressionManager;
  const hookableManager = manager as unknown as MotionManagerHookable;

  // Strip ParamMouthOpenY and ParamMouthForm curves from all loaded .motion3.json tracks so
  // expressions exclusively control ParamMouthForm and beforeModelUpdate exclusively controls ParamMouthOpenY.
  if (typeof hookableManager.createMotion === 'function') {
    const origCreateMotion = hookableManager.createMotion.bind(manager);
    hookableManager.createMotion = (data: unknown, group: string, definition: unknown) => {
      const created = origCreateMotion(data, group, definition);
      stripMouthCurvesFromMotion(created);
      return created;
    };
  }
  const onMotionLoaded = (_group: unknown, _index: unknown, loadedMotion: unknown) => {
    stripMouthCurvesFromMotion(loadedMotion);
  };
  hookableManager.on?.('motionLoaded', onMotionLoaded);
  for (const groupMotions of Object.values(hookableManager.motionGroups ?? {})) {
    if (!Array.isArray(groupMotions)) continue;
    for (const motion of groupMotions) {
      stripMouthCurvesFromMotion(motion);
    }
  }

  let layoutSize = { width: 0, height: 0 };
  let mouthOpenness = 0;
  let isLipSyncActive = false;

  // Apply ParamMouthOpenY unconditionally after motion/expression evaluation and before coreModel.update()
  // so idle/motion residues never leak open-mouth values while ParamMouthForm expressions stay intact.
  const onBeforeModelUpdate = () => {
    const coreModel: unknown = model.internalModel.coreModel;
    if (!hasParameterSetter(coreModel)) return;
    const targetOpen = isLipSyncActive || mouthOpenness > 0.001 ? mouthOpenness : 0;
    coreModel.setParameterValueById('ParamMouthOpenY', targetOpen);
  };
  model.internalModel.on('beforeModelUpdate', onBeforeModelUpdate);

  return {
    container: model,
    layout(width, height) {
      // Compute scale from original canvas dimensions so repeated layouts do not compound.
      const { originalWidth, originalHeight } = model.internalModel;
      const scale = Math.min((width * CHARACTER.fit.widthFit) / originalWidth, (height * CHARACTER.fit.heightFit) / originalHeight);
      model.scale.set(scale);
      model.position.set(width / 2, height);
      layoutSize = { width, height };

      const modelTopY = height - originalHeight * scale;
      const modelSpanH = originalHeight * scale;
      const safeHeight = Math.max(1, height);
      return {
        chinYRatio: clamp01((modelTopY + modelSpanH * CHIN_CANVAS_FRACTION) / safeHeight),
        collarboneYRatio: clamp01((modelTopY + modelSpanH * COLLARBONE_CANVAS_FRACTION) / safeHeight),
        width,
        height,
      };
    },
    occluder(renderer) {
      const { cell, pad, alphaThreshold } = CHARACTER.occluder;
      const cols = Math.max(1, Math.ceil(layoutSize.width / cell));
      const rows = Math.max(1, Math.ceil(layoutSize.height / cell));
      const target = RenderTexture.create({ width: cols, height: rows });
      renderer.render(model, { renderTexture: target, clear: true, transform: new Matrix().scale(1 / cell, 1 / cell) });
      const pixels = renderer.plugins.extract.pixels(target);
      target.destroy(true);

      const raw = new Uint8Array(cols * rows);
      for (let i = 0; i < raw.length; i++) raw[i] = pixels[i * 4 + 3] > alphaThreshold ? 1 : 0;
      const data = new Uint8Array(cols * rows);
      for (let r = 0; r < rows; r++) {
        for (let c = 0; c < cols; c++) {
          if (!raw[r * cols + c]) continue;
          for (let dr = Math.max(0, r - pad); dr <= Math.min(rows - 1, r + pad); dr++) {
            for (let dc = Math.max(0, c - pad); dc <= Math.min(cols - 1, c + pad); dc++) data[dr * cols + dc] = 1;
          }
        }
      }
      return { cell, cols, rows, data };
    },
    update(dtMs) {
      model.update(dtMs);
    },
    setMouthState(openness, active) {
      mouthOpenness = openness;
      isLipSyncActive = active;
    },
    motions() {
      return Object.entries(manager.definitions).map(([group, list]) => ({ group, count: list?.length ?? 0 }));
    },
    expressions() {
      return (expressionManager?.definitions ?? []).map((d: { Name?: string; name?: string }) => d.Name ?? d.name ?? '');
    },
    playMotion: (group, index) => model.motion(group, index, MotionPriority.FORCE),
    setExpression: (name) => model.expression(name),
    resetExpression: () => {
      if (!expressionManager) return;
      const mutableManager = expressionManager as unknown as {
        reserveExpressionIndex?: number;
        currentExpression?: unknown;
        defaultExpression?: unknown;
      };
      mutableManager.reserveExpressionIndex = -1;
      mutableManager.currentExpression = mutableManager.defaultExpression;
      expressionManager.resetExpression();
    },
    describe() {
      const { originalWidth, originalHeight } = model.internalModel;
      return `model ${originalWidth}×${originalHeight} @${model.scale.x.toFixed(3)} in ${layoutSize.width}×${layoutSize.height}`;
    },
    destroy() {
      hookableManager.off?.('motionLoaded', onMotionLoaded);
      model.internalModel.off('beforeModelUpdate', onBeforeModelUpdate);
      model.destroy({ children: true, texture: true, baseTexture: true });
    },
  };
}
