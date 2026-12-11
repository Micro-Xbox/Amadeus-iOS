import { Application, settings, type Renderer } from 'pixi.js';
import { BACKGROUND_COLOR, createBackground } from './background';
import type { Character, CharacterLayoutMetrics } from './character';
import { createLipSyncController, type LipSyncController } from './lipSync';

export interface SceneOptions {
  /** Target frame rate for the unified PixiJS ticker (default 60 FPS). */
  fps: number;
  /** Optional callback fired whenever character layout metrics update on attach or resize. */
  onMetrics?: (metrics: CharacterLayoutMetrics) => void;
}

export interface Scene {
  /** Lip-sync timeline controller synchronized with this scene's ticker. */
  readonly lipSync: LipSyncController;
  /** Idempotent pause: halts updates, rendering, and active mouth animation. */
  pause(): void;
  setFrameRate(value: number): void;
  /** Idempotent resume: restarts ticker from current timestamp without large delta jumps. */
  resume(): void;
  /** Idempotent render-only pause: halts PixiJS ticker/rendering at 0 FPS while preserving lip-sync, expression, and motion state. */
  pauseRender(): void;
  /** Idempotent render-only resume: restarts PixiJS ticker when scene is otherwise active. */
  resumeRender(): void;
  /** Attach asynchronously loaded character; destroys character immediately if scene is already torn down. */
  attachCharacter(character: Character): void;
  /** Single-line telemetry summary for the ?debug HUD. */
  describe(): string;
  destroy(): void;
}

/**
 * Create the unified PixiJS WebGL scene driving background layers, Live2D model, and 30 Hz lip-sync
 * inside a single bounded ticker.
 *
 * @param host DOM container receiving the PixiJS WebGL canvas.
 * @param options Scene configuration options.
 * @returns Active `Scene` controller.
 */
export function createScene(host: HTMLElement, { fps, onMetrics }: SceneOptions): Scene {
  settings.ROUND_PIXELS = true;

  const resolution = Math.min(window.devicePixelRatio || 1, 2);
  const app = new Application({
    width: host.clientWidth,
    height: host.clientHeight,
    resolution,
    autoDensity: true,
    backgroundColor: BACKGROUND_COLOR,
    antialias: false,
    autoStart: false,
  });
  host.appendChild(app.view);

  const lipSync = createLipSyncController();

  // Single unified animation clock driving background, lip-sync interpolation, and Live2D update.
  app.ticker.maxFPS = fps;
  const background = createBackground(resolution);
  app.stage.addChild(background.container);
  let character: Character | undefined;
  let destroyed = false;
  let frames = 0;
  let sampleStart = performance.now();
  let lastStageWidth = 0;
  let lastStageHeight = 0;
  let lastCharacterWidth = 0;
  let lastCharacterHeight = 0;

  // Recompute character silhouette occluder asynchronously after resize settles.
  let occluderTimer: number | undefined;
  const updateOccluder = () => {
    occluderTimer = undefined;
    if (!character || destroyed) return;
    background.setOccluder(character.occluder(app.renderer as Renderer));
    app.render();
  };

  const resize = () => {
    const w = host.clientWidth;
    const h = host.clientHeight;
    if (w === 0 || h === 0) return;
    const stageChanged = w !== lastStageWidth || h !== lastStageHeight;
    const characterNeedsLayout =
      character !== undefined && (w !== lastCharacterWidth || h !== lastCharacterHeight);
    if (!stageChanged && !characterNeedsLayout) return;
    if (stageChanged) {
      lastStageWidth = w;
      lastStageHeight = h;
      app.renderer.resize(w, h);
      background.resize(w, h);
    }
    if (character) {
      lastCharacterWidth = w;
      lastCharacterHeight = h;
      const metrics = character.layout(w, h);
      onMetrics?.(metrics);
      window.clearTimeout(occluderTimer);
      occluderTimer = window.setTimeout(updateOccluder, 150);
    }
    app.render();
  };

  app.ticker.add(() => {
    frames++;
    const cw = host.clientWidth;
    const ch = host.clientHeight;
    if (
      cw > 0 &&
      ch > 0 &&
      (cw !== lastStageWidth ||
        ch !== lastStageHeight ||
        (character !== undefined && (cw !== lastCharacterWidth || ch !== lastCharacterHeight)))
    ) {
      resize();
    }
    const dtMs = Math.min(app.ticker.deltaMS, 100);
    background.update(dtMs / 1000);
    if (character) {
      const openness = lipSync.step(dtMs);
      character.setMouthState(openness, lipSync.isActive());
      character.update(dtMs);
    }
  });

  const observer = new ResizeObserver(resize);
  observer.observe(host);
  window.addEventListener?.('resize', resize);
  window.visualViewport?.addEventListener?.('resize', resize);
  resize();

  // Respect system reduced-motion setting for decorative background drift while keeping character idle alive.
  const motionQuery = window.matchMedia('(prefers-reduced-motion: reduce)');
  const applyMotion = () => background.setReducedMotion(motionQuery.matches);
  motionQuery.addEventListener('change', applyMotion);
  applyMotion();

  // Coordinate external Swift lifecycle pause state, fullscreen overlay render pause, and page visibility.
  let externallyPaused = false;
  let overlayPaused = false;
  let running = false;
  const sync = () => {
    const shouldRun = !externallyPaused && !overlayPaused && !document.hidden;
    if (shouldRun === running) return;
    running = shouldRun;
    if (shouldRun) app.start();
    else app.stop();
  };
  document.addEventListener('visibilitychange', sync);
  sync();

  return {
    lipSync,
    setFrameRate(value) {
      if (value !== 30 && value !== 60 && value !== 120) return;
      fps = value;
      app.ticker.maxFPS = value;
    },
    pause() {
      externallyPaused = true;
      lipSync.resetImmediate();
      character?.setMouthState(0, false);
      sync();
    },
    resume() {
      externallyPaused = false;
      sync();
    },
    pauseRender() {
      overlayPaused = true;
      sync();
    },
    resumeRender() {
      overlayPaused = false;
      sync();
    },
    attachCharacter(next) {
      if (destroyed) {
        next.destroy();
        return;
      }
      character = next;
      lastCharacterWidth = 0;
      lastCharacterHeight = 0;
      app.stage.addChild(next.container);
      resize();
      window.clearTimeout(occluderTimer);
      updateOccluder();
    },
    describe() {
      const { digitSprites, lights } = background.stats();
      const { width, height } = app.renderer;
      const now = performance.now();
      const measured = (frames * 1000) / Math.max(1, now - sampleStart);
      frames = 0;
      sampleStart = now;
      return [
        `${Math.round(width / resolution)}×${Math.round(height / resolution)} @${resolution}x`,
        `${measured.toFixed(0)}/${fps} FPS`,
        `digits ${digitSprites} · lights ${lights}`,
        character ? character.describe() : 'no model',
      ].join(' · ');
    },
    destroy() {
      destroyed = true;
      lipSync.resetImmediate();
      window.clearTimeout(occluderTimer);
      document.removeEventListener('visibilitychange', sync);
      motionQuery.removeEventListener('change', applyMotion);
      window.removeEventListener?.('resize', resize);
      window.visualViewport?.removeEventListener?.('resize', resize);
      observer.disconnect();
      app.stop();
      character?.destroy();
      background.destroy();
      app.destroy(true, { children: true });
    },
  };
}
