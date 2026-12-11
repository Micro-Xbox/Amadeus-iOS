import './style.css';
import { CharacterAssetUnavailableError, createCharacter, type Character } from './character';
import { mountDebugPanel } from './debug';
import type {
  LipSyncAnchorCommand,
  LipSyncChunkCommand,
  LipSyncStartCommand,
  LipSyncStopCommand,
} from './lipSync';
import { createScene, type Scene } from './scene';

const host = document.getElementById('stage')!;
const status = document.getElementById('status')!;
const hud = document.getElementById('hud')!;
const params = new URLSearchParams(location.search);
const isNative = Boolean(window.webkit?.messageHandlers?.amadeus);

type NativeCommand =
  | { type: 'setFrameRate'; fps: number }
  | { type: 'pause' | 'resume' | 'pauseRender' | 'resumeRender' | 'dispose' | 'resetExpression' }
  | { type: 'expression'; name: string }
  | { type: 'motion'; group: string; index?: number }
  | LipSyncStartCommand
  | LipSyncChunkCommand
  | LipSyncAnchorCommand
  | LipSyncStopCommand;

declare global {
  interface Window {
    amadeus?: { dispatch(command: NativeCommand): Promise<{ accepted: boolean }> };
    webkit?: { messageHandlers?: { amadeus?: { postMessage(body: unknown): void } } };
  }
}

/**
 * Post structured status/ready/error events back to Swift WKScriptMessageHandler if present.
 *
 * @param body Serializable dictionary payload.
 */
function notifyNative(body: Record<string, unknown>) {
  window.webkit?.messageHandlers?.amadeus?.postMessage(body);
}

/**
 * Surface fatal initialization or model loading failures in the overlay and notify Swift.
 *
 * @param stage Human-readable Chinese stage description.
 * @param error Thrown error value.
 */
function showError(stage: string, error: unknown) {
  const detail = error instanceof Error ? error.message : String(error);
  status.textContent = `${stage}失败：${detail}`;
  status.dataset.kind = 'error';
  status.hidden = false;
  console.error(stage, error);
  notifyNative({ type: 'error', message: `${stage}失败：${detail}` });
}

let scene: Scene | undefined;
let character: Character | undefined;
let hudTimer: number | undefined;
let unmountDebug: (() => void) | undefined;

/** Tear down WebGL scene, ticker, and debug UI cleanly. */
function dispose() {
  if (hudTimer !== undefined) clearInterval(hudTimer);
  unmountDebug?.();
  scene?.lipSync.resetImmediate();
  scene?.destroy();
  scene = undefined;
  character = undefined;
}

// Whitelisted command bridge invoked from Swift via WKWebView.callAsyncJavaScript.
const nativeAPI = {
  async dispatch(command: NativeCommand): Promise<{ accepted: boolean }> {
    if (!command || typeof command !== 'object') throw new Error('无效命令');
    if (command.type === 'dispose') {
      dispose();
      return { accepted: true };
    }
    if (!scene) throw new Error('场景尚未就绪');
    switch (command.type) {
      case 'setFrameRate':
        if (![30, 60, 120].includes(command.fps)) return { accepted: false };
        scene.setFrameRate(command.fps);
        return { accepted: true };
      case 'pause':
        scene.pause();
        return { accepted: true };
      case 'resume':
        scene.resume();
        return { accepted: true };
      case 'pauseRender':
        scene.pauseRender();
        return { accepted: true };
      case 'resumeRender':
        scene.resumeRender();
        return { accepted: true };
      case 'expression':
        if (!character) return { accepted: false };
        if (!character.expressions().includes(command.name)) throw new Error('表情不存在');
        return { accepted: await character.setExpression(command.name) };
      case 'resetExpression':
        if (!character) return { accepted: false };
        character.resetExpression();
        return { accepted: true };
      case 'motion': {
        if (!character) return { accepted: false };
        const group = character.motions().find((item) => item.group === command.group);
        const index = command.index ?? 0;
        if (!group || !Number.isInteger(index) || index < 0 || index >= group.count) {
          throw new Error('动作不存在');
        }
        return { accepted: await character.playMotion(command.group, index) };
      }
      case 'lipSyncStart':
        scene.lipSync.start(command);
        return { accepted: true };
      case 'lipSyncChunk':
        scene.lipSync.pushChunk(command);
        return { accepted: true };
      case 'lipSyncAnchor':
        scene.lipSync.updateAnchor(command);
        return { accepted: true };
      case 'lipSyncStop':
        scene.lipSync.stop(command.utteranceId);
        return { accepted: true };
      default:
        throw new Error('不支持的命令');
    }
  },
};
window.amadeus = nativeAPI;

try {
  const fps = Number(params.get('fps')) || 60;
  scene = createScene(host, {
    fps,
    onMetrics: (metrics) => {
      notifyNative({
        type: 'metrics',
        chinYRatio: metrics.chinYRatio,
        collarboneYRatio: metrics.collarboneYRatio,
        width: metrics.width,
        height: metrics.height,
      });
    },
  });

  if (params.has('debug')) {
    hud.hidden = false;
    hudTimer = window.setInterval(() => (hud.textContent = scene!.describe()), 500);
  }

  // Bare procedural background is immediately ready even when no external Live2D pack is installed.
  status.hidden = true;
  notifyNative({ type: 'ready', hasCharacter: false, expressions: [], motions: [] });

  // Load character asynchronously so background renders immediately; ?model=0 skips character for background checks.
  if (params.get('model') !== '0') {
    const current = scene;
    if (!isNative) {
      status.textContent = '正在加载角色…';
      status.dataset.kind = 'info';
      status.hidden = false;
    }
    createCharacter().then(
      (next) => {
        if (scene !== current) {
          next.destroy();
          return;
        }
        character = next;
        current.attachCharacter(character);
        status.hidden = true;
        if (params.has('debug')) unmountDebug = mountDebugPanel(document.body, character);
        notifyNative({
          type: 'ready',
          hasCharacter: true,
          expressions: character.expressions(),
          motions: character.motions(),
        });
      },
    ).catch((error) => {
      if (scene !== current) return;
      if (error instanceof CharacterAssetUnavailableError) {
        status.hidden = true;
        console.info('Live2D character pack unavailable; running procedural background only:', error.message);
        return;
      }
      const detail = error instanceof Error ? error.message : String(error);
      console.error('角色加载', error);
      if (isNative) {
        status.hidden = true;
        notifyNative({ type: 'characterError', message: `角色加载失败：${detail}` });
      } else {
        status.textContent = `角色加载失败：${detail}`;
        status.dataset.kind = 'error';
        status.hidden = false;
      }
    });
  }
} catch (error) {
  showError('场景初始化', error);
}

// Release previous ticker and WebGL context on Vite hot reload.
import.meta.hot?.dispose(() => {
  dispose();
  if (window.amadeus === nativeAPI) delete window.amadeus;
});
