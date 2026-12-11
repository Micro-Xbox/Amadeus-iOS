import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { registerHooks } from 'node:module';
import path from 'node:path';
import { before, beforeEach, describe, it } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

const testsDir = path.dirname(fileURLToPath(import.meta.url));
const srcDir = path.resolve(testsDir, '../src');

interface MockAppRecord {
  app: {
    view: Record<string, unknown>;
    stage: { children: unknown[]; addChild(child: unknown): void };
    renderer: { width: number; height: number; resize(w: number, h: number): void };
    ticker: { maxFPS: number; deltaMS: number; add(cb: () => void): void };
    start(): void;
    stop(): void;
    render(): void;
    destroy(): void;
  };
  running: boolean;
  startCalls: number;
  stopCalls: number;
  renderCalls: number;
  stepFrame(deltaMS?: number): void;
}

interface MockCharacterState {
  mouthCalls: Array<{ openness: number; active: boolean }>;
  updateDts: number[];
  resetExpressionCalls: number;
  destroyed: boolean;
  character: {
    container: Record<string, unknown>;
    setMouthState(openness: number, active: boolean): void;
    update(dtMs: number): void;
    occluder(): null;
    layout(w: number, h: number): { chinYRatio: number; collarboneYRatio: number; width: number; height: number };
    expressions(): string[];
    setExpression(name: string): Promise<boolean>;
    resetExpression(): void;
    motions(): Array<{ group: string; count: number }>;
    playMotion(group: string, index: number): Promise<boolean>;
    describe(): string;
    destroy(): void;
  };
}

const mockHarness = {
  apps: [] as MockAppRecord[],
  characters: [] as MockCharacterState[],
  postedMessages: [] as unknown[],
  visibilityListeners: new Set<() => void>(),
  documentHidden: false,
};

function makeCharacter(): MockCharacterState {
  const state: MockCharacterState = {
    mouthCalls: [],
    updateDts: [],
    resetExpressionCalls: 0,
    destroyed: false,
    character: {
      container: {},
      setMouthState(openness: number, active: boolean) {
        state.mouthCalls.push({ openness, active });
      },
      update(dtMs: number) {
        state.updateDts.push(dtMs);
      },
      occluder() {
        return null;
      },
      layout(w: number, h: number) {
        return { chinYRatio: 0.4, collarboneYRatio: 0.52, width: w, height: h };
      },
      expressions() {
        return ['normal', 'smile'];
      },
      async setExpression() {
        return true;
      },
      resetExpression() {
        state.resetExpressionCalls += 1;
      },
      motions() {
        return [{ group: 'Idle', count: 1 }];
      },
      async playMotion() {
        return true;
      },
      describe() {
        return 'mock-kurisu';
      },
      destroy() {
        state.destroyed = true;
      },
    },
  };
  mockHarness.characters.push(state);
  return state;
}

(globalThis as Record<string, unknown>).__amadeusTestHarness = mockHarness;
(globalThis as Record<string, unknown>).__amadeusMakeCharacter = makeCharacter;

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === 'pixi.js') {
      return { url: 'mock:pixi.js', shortCircuit: true };
    }
    if (specifier === './style.css') {
      return { url: 'mock:style.css', shortCircuit: true };
    }
    if (specifier === './background') {
      return { url: 'mock:background', shortCircuit: true };
    }
    if (specifier === './character') {
      return { url: 'mock:character', shortCircuit: true };
    }
    if (specifier === './debug') {
      return { url: 'mock:debug', shortCircuit: true };
    }
    if (specifier.startsWith('./') && context.parentURL?.startsWith(pathToFileURL(srcDir).href)) {
      const parentPath = fileURLToPath(context.parentURL);
      const candidateTs = path.resolve(path.dirname(parentPath), `${specifier}.ts`);
      if (existsSync(candidateTs)) {
        return { url: pathToFileURL(candidateTs).href, shortCircuit: true };
      }
    }
    return nextResolve(specifier, context);
  },
  load(url, context, nextLoad) {
    if (url === 'mock:pixi.js') {
      return {
        format: 'module',
        shortCircuit: true,
        source: `
          export const settings = { ROUND_PIXELS: false };
          export class Renderer {}
          export class Application {
            constructor(opts) {
              const callbacks = [];
              const rec = {
                running: false,
                startCalls: 0,
                stopCalls: 0,
                renderCalls: 0,
                app: {
                  view: {},
                  stage: { children: [], addChild(c) { this.children.push(c); } },
                  renderer: {
                    width: opts.width || 390,
                    height: opts.height || 844,
                    resize(w, h) { this.width = w; this.height = h; },
                  },
                  ticker: {
                    maxFPS: 30,
                    deltaMS: 16.6,
                    add(cb) { callbacks.push(cb); },
                  },
                  start() {
                    rec.running = true;
                    rec.startCalls += 1;
                  },
                  stop() {
                    rec.running = false;
                    rec.stopCalls += 1;
                  },
                  render() {
                    rec.renderCalls += 1;
                  },
                  destroy() {},
                },
                stepFrame(deltaMS = 16.6) {
                  rec.app.ticker.deltaMS = deltaMS;
                  for (const cb of callbacks) cb();
                },
              };
              globalThis.__amadeusTestHarness.apps.push(rec);
              return rec.app;
            }
          }
        `,
      };
    }
    if (url === 'mock:style.css') {
      return { format: 'module', shortCircuit: true, source: 'export default {};' };
    }
    if (url === 'mock:background') {
      return {
        format: 'module',
        shortCircuit: true,
        source: `
          export const BACKGROUND_COLOR = 0x000000;
          export function createBackground() {
            return {
              container: {},
              update() {},
              resize() {},
              setOccluder() {},
              setReducedMotion() {},
              stats() { return { digitSprites: 0, lights: 0 }; },
              destroy() {},
            };
          }
        `,
      };
    }
    if (url === 'mock:character') {
      return {
        format: 'module',
        shortCircuit: true,
        source: `
          export class CharacterAssetUnavailableError extends Error {
            constructor(message) {
              super(message);
              this.name = 'CharacterAssetUnavailableError';
            }
          }
          export async function createCharacter() {
            return globalThis.__amadeusMakeCharacter().character;
          }
        `,
      };
    }
    if (url === 'mock:debug') {
      return {
        format: 'module',
        shortCircuit: true,
        source: 'export function mountDebugPanel() { return () => {}; }',
      };
    }
    return nextLoad(url, context);
  },
});

function installMockDOM() {
  const makeEl = (id: string) => ({
    id,
    clientWidth: 390,
    clientHeight: 844,
    hidden: false,
    dataset: {} as Record<string, string>,
    textContent: '',
    appendChild() {},
  });
  const els = new Map<string, ReturnType<typeof makeEl>>([
    ['stage', makeEl('stage')],
    ['status', makeEl('status')],
    ['hud', makeEl('hud')],
  ]);

  const win: Record<string, unknown> = {
    devicePixelRatio: 2,
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    setInterval: globalThis.setInterval.bind(globalThis),
    clearInterval: globalThis.clearInterval.bind(globalThis),
    matchMedia: () => ({
      matches: false,
      addEventListener() {},
      removeEventListener() {},
    }),
    webkit: {
      messageHandlers: {
        amadeus: {
          postMessage(body: unknown) {
            mockHarness.postedMessages.push(body);
          },
        },
      },
    },
  };
  Object.assign(globalThis, {
    window: win,
    location: { search: '' },
    document: {
      get hidden() {
        return mockHarness.documentHidden;
      },
      getElementById(id: string) {
        return els.get(id) ?? null;
      },
      addEventListener(type: string, cb: () => void) {
        if (type === 'visibilitychange') mockHarness.visibilityListeners.add(cb);
      },
      removeEventListener(type: string, cb: () => void) {
        if (type === 'visibilitychange') mockHarness.visibilityListeners.delete(cb);
      },
    },
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
  });
  return els;
}

describe('Phase 3 WebScene render-only pause/resume', () => {
  let createScene: typeof import('../src/scene.ts').createScene;
  let els: ReturnType<typeof installMockDOM>;

  before(async () => {
    els = installMockDOM();
    ({ createScene } = await import('../src/scene.ts'));
  });

  beforeEach(() => {
    mockHarness.apps.length = 0;
    mockHarness.characters.length = 0;
    mockHarness.postedMessages.length = 0;
    mockHarness.documentHidden = false;
  });

  it('pauseRender() and resumeRender() toggle ticker at 0 FPS without resetting active lip-sync state', () => {
    const host = els.get('stage')! as unknown as HTMLElement;
    const scene = createScene(host, { fps: 30 });
    const appRec = mockHarness.apps[0];
    const charState = makeCharacter();
    scene.attachCharacter(charState.character as unknown as import('../src/character.ts').Character);

    assert.equal(appRec.running, true);
    assert.equal(appRec.startCalls, 1);

    // Seed active lip-sync speech state.
    scene.lipSync.start({ type: 'lipSyncStart', utteranceId: 'utt-1' });
    scene.lipSync.pushChunk({
      type: 'lipSyncChunk',
      utteranceId: 'utt-1',
      chunkIndex: 0,
      startSample: 0,
      sampleRate: 32_000,
      sampleCount: 16_000,
      envelopeHz: 30,
      mouth: new Array(15).fill(0.85),
    });
    scene.lipSync.updateAnchor({
      type: 'lipSyncAnchor',
      utteranceId: 'utt-1',
      playedSamples: 3_200,
      scheduledSamples: 16_000,
      outputLatencySec: 0,
      isPlaying: true,
      isStarved: false,
    });
    appRec.stepFrame(16.6);
    assert.equal(scene.lipSync.isActive(), true);
    assert.ok(scene.lipSync.currentOpenness() > 0.8);

    for (const fps of [120, 30, 60]) {
      scene.setFrameRate(fps);
      assert.equal(appRec.app.ticker.maxFPS, fps);
      assert.equal(scene.lipSync.isActive(), true);
      assert.equal(appRec.startCalls, 1);
    }
    const mouthCallsBeforePauseRender = charState.mouthCalls.length;
    scene.pauseRender();
    scene.setFrameRate(120);
    assert.equal(appRec.app.ticker.maxFPS, 120);
    assert.equal(appRec.running, false);
    assert.equal(appRec.stopCalls, 1);
    assert.equal(charState.mouthCalls.length, mouthCallsBeforePauseRender, 'pauseRender must not snap mouth closed');
    assert.equal(scene.lipSync.isActive(), true, 'pauseRender must keep active lipSync state intact');
    assert.ok(scene.lipSync.currentOpenness() > 0.8);

    // Idempotent second pauseRender call should not double-stop.
    scene.pauseRender();
    assert.equal(appRec.stopCalls, 1);

    // Incoming audio chunks and anchors while overlay-paused remain intact.
    scene.lipSync.pushChunk({
      type: 'lipSyncChunk',
      utteranceId: 'utt-1',
      chunkIndex: 1,
      startSample: 16_000,
      sampleRate: 32_000,
      sampleCount: 16_000,
      envelopeHz: 30,
      mouth: new Array(15).fill(0.42),
    });
    scene.lipSync.updateAnchor({
      type: 'lipSyncAnchor',
      utteranceId: 'utt-1',
      playedSamples: 18_000,
      scheduledSamples: 32_000,
      outputLatencySec: 0,
      isPlaying: true,
      isStarved: false,
    });

    scene.resumeRender();
    assert.equal(appRec.running, true);
    assert.equal(appRec.startCalls, 2);

    // First frame after long pause clamps deltaMS <= 100 and evaluates latest anchored envelope.
    appRec.stepFrame(5_000);
    assert.equal(charState.updateDts.at(-1), 100);
    assert.equal(scene.lipSync.isActive(), true);
    assert.ok(Math.abs(scene.lipSync.currentOpenness() - 0.42) < 0.05);

    scene.destroy();
  });

  it('keeps pause() / resume() and document.hidden strictly dominant over pauseRender() / resumeRender()', () => {
    const host = els.get('stage')! as unknown as HTMLElement;
    const scene = createScene(host, { fps: 30 });
    const appRec = mockHarness.apps[0];
    const charState = makeCharacter();
    scene.attachCharacter(charState.character as unknown as import('../src/character.ts').Character);

    scene.lipSync.start({ type: 'lipSyncStart', utteranceId: 'utt-2' });
    scene.lipSync.pushChunk({
      type: 'lipSyncChunk',
      utteranceId: 'utt-2',
      chunkIndex: 0,
      startSample: 0,
      sampleRate: 32_000,
      sampleCount: 16_000,
      envelopeHz: 30,
      mouth: new Array(15).fill(0.7),
    });
    scene.lipSync.updateAnchor({
      type: 'lipSyncAnchor',
      utteranceId: 'utt-2',
      playedSamples: 1_000,
      scheduledSamples: 16_000,
      outputLatencySec: 0,
      isPlaying: true,
      isStarved: false,
    });
    appRec.stepFrame(16.6);
    assert.equal(scene.lipSync.isActive(), true);

    // Pause render first, then full background pause() resets lip-sync and closes mouth.
    scene.pauseRender();
    assert.equal(appRec.running, false);
    assert.equal(scene.lipSync.isActive(), true);

    scene.pause();
    assert.equal(scene.lipSync.isActive(), false);
    assert.equal(scene.lipSync.currentOpenness(), 0);
    assert.deepEqual(charState.mouthCalls.at(-1), { openness: 0, active: false });

    // Resuming render while externally paused keeps app stopped.
    scene.resumeRender();
    assert.equal(appRec.running, false);

    // Full resume() restarts now that both flags are clear.
    scene.resume();
    assert.equal(appRec.running, true);

    // Re-pause render, then resume() / visibilitychange must NOT restart until resumeRender().
    scene.pauseRender();
    assert.equal(appRec.running, false);
    mockHarness.documentHidden = true;
    for (const cb of mockHarness.visibilityListeners) cb();
    mockHarness.documentHidden = false;
    for (const cb of mockHarness.visibilityListeners) cb();
    assert.equal(appRec.running, false);

    scene.resumeRender();
    assert.equal(appRec.running, true);

    scene.destroy();
  });

  it('dispatches pauseRender and resumeRender native commands in main.ts without clearing lipSync', async () => {
    await import('../src/main.ts');
    // Allow microtask attachCharacter promise from createCharacter() to settle.
    await new Promise((resolve) => setTimeout(resolve, 0));

    const amadeus = (globalThis.window as {
      amadeus: { dispatch(cmd: Record<string, unknown>): Promise<{ accepted: boolean }> };
    }).amadeus;
    const appRec = mockHarness.apps[0];
    assert.ok(appRec);
    assert.equal(appRec.running, true);

    const startRes = await amadeus.dispatch({ type: 'lipSyncStart', utteranceId: 'utt-main' });
    assert.deepEqual(startRes, { accepted: true });
    await amadeus.dispatch({
      type: 'lipSyncChunk',
      utteranceId: 'utt-main',
      chunkIndex: 0,
      startSample: 0,
      sampleRate: 32_000,
      sampleCount: 16_000,
      envelopeHz: 30,
      mouth: new Array(15).fill(0.6),
    });
    await amadeus.dispatch({
      type: 'lipSyncAnchor',
      utteranceId: 'utt-main',
      playedSamples: 2_000,
      scheduledSamples: 16_000,
      outputLatencySec: 0,
      isPlaying: true,
      isStarved: false,
    });
    appRec.stepFrame(16.6);
    const charBefore = mockHarness.characters[0];
    const mouthCountBefore = charBefore.mouthCalls.length;

    const pauseRenderRes = await amadeus.dispatch({ type: 'pauseRender' });
    assert.deepEqual(pauseRenderRes, { accepted: true });
    assert.equal(appRec.running, false);
    assert.equal(charBefore.mouthCalls.length, mouthCountBefore);

    const resumeRenderRes = await amadeus.dispatch({ type: 'resumeRender' });
    assert.deepEqual(resumeRenderRes, { accepted: true });
    assert.equal(appRec.running, true);

    await amadeus.dispatch({ type: 'dispose' });
  });
});
