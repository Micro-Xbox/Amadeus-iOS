import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { registerHooks } from 'node:module';
import path from 'node:path';
import { beforeEach, describe, it } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

const testsDir = path.dirname(fileURLToPath(import.meta.url));
const srcDir = path.resolve(testsDir, '../src');

const bareHarness = {
  mode: 'unavailable' as 'unavailable' | 'corrupt',
  postedMessages: [] as Array<Record<string, unknown>>,
};

(globalThis as Record<string, unknown>).__amadeusBareHarness = bareHarness;

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === 'pixi.js') return { url: 'mock-bare:pixi.js', shortCircuit: true };
    if (specifier === './style.css') return { url: 'mock-bare:style.css', shortCircuit: true };
    if (specifier === './background') return { url: 'mock-bare:background', shortCircuit: true };
    if (specifier === './character') return { url: 'mock-bare:character', shortCircuit: true };
    if (specifier === './debug') return { url: 'mock-bare:debug', shortCircuit: true };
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
    if (url === 'mock-bare:pixi.js') {
      return {
        format: 'module',
        shortCircuit: true,
        source: `
          export const settings = { ROUND_PIXELS: false };
          export class Renderer {}
          export class Application {
            constructor(opts) {
              return {
                view: {},
                stage: { children: [], addChild(c) { this.children.push(c); } },
                renderer: { width: opts.width || 390, height: opts.height || 844, resize() {} },
                ticker: { maxFPS: 30, deltaMS: 16.6, add() {} },
                start() {},
                stop() {},
                render() {},
                destroy() {},
              };
            }
          }
        `,
      };
    }
    if (url === 'mock-bare:style.css') {
      return { format: 'module', shortCircuit: true, source: 'export default {};' };
    }
    if (url === 'mock-bare:background') {
      return {
        format: 'module',
        shortCircuit: true,
        source: `
          export const BACKGROUND_COLOR = 0x131313;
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
    if (url === 'mock-bare:character') {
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
            if (globalThis.__amadeusBareHarness.mode === 'unavailable') {
              throw new CharacterAssetUnavailableError('No Live2D pack installed');
            }
            throw new Error('Corrupt moc3 payload');
          }
        `,
      };
    }
    if (url === 'mock-bare:debug') {
      return {
        format: 'module',
        shortCircuit: true,
        source: 'export function mountDebugPanel() { return () => {}; }',
      };
    }
    return nextLoad(url, context);
  },
});

function installBareDOM() {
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
          postMessage(body: Record<string, unknown>) {
            bareHarness.postedMessages.push(body);
          },
        },
      },
    },
  };
  Object.assign(globalThis, {
    window: win,
    location: { search: '' },
    document: {
      hidden: false,
      getElementById(id: string) {
        return els.get(id) ?? null;
      },
      addEventListener() {},
      removeEventListener() {},
    },
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
  });
  return els;
}

describe('Phase C WebScene bare-shell degradation', () => {
  beforeEach(() => {
    bareHarness.postedMessages.length = 0;
  });

  it('emits bare ready immediately, stays silent on CharacterAssetUnavailableError, and safely rejects character commands', async () => {
    bareHarness.mode = 'unavailable';
    const els = installBareDOM();
    await import(`../src/main.ts?bare=unavailable`);
    await new Promise((resolve) => setTimeout(resolve, 10));

    assert.equal(bareHarness.postedMessages.length, 1);
    assert.deepEqual(bareHarness.postedMessages[0], {
      type: 'ready',
      hasCharacter: false,
      expressions: [],
      motions: [],
    });
    assert.equal(els.get('status')!.hidden, true, 'native mode should keep status hidden');

    const amadeus = (globalThis.window as {
      amadeus: { dispatch(cmd: Record<string, unknown>): Promise<{ accepted: boolean }> };
    }).amadeus;
    assert.deepEqual(await amadeus.dispatch({ type: 'expression', name: 'normal' }), { accepted: false });
    assert.deepEqual(await amadeus.dispatch({ type: 'resetExpression' }), { accepted: false });
    assert.deepEqual(await amadeus.dispatch({ type: 'motion', group: 'Idle', index: 0 }), { accepted: false });
    assert.deepEqual(await amadeus.dispatch({ type: 'pauseRender' }), { accepted: true });
    assert.deepEqual(await amadeus.dispatch({ type: 'resumeRender' }), { accepted: true });
    await amadeus.dispatch({ type: 'dispose' });
  });

  it('emits characterError when a real Live2D load failure occurs while keeping bare scene alive', async () => {
    bareHarness.mode = 'corrupt';
    const els = installBareDOM();
    await import(`../src/main.ts?bare=corrupt`);
    await new Promise((resolve) => setTimeout(resolve, 10));

    assert.equal(bareHarness.postedMessages.length, 2);
    assert.deepEqual(bareHarness.postedMessages[0], {
      type: 'ready',
      hasCharacter: false,
      expressions: [],
      motions: [],
    });
    assert.equal(bareHarness.postedMessages[1].type, 'characterError');
    assert.match(String(bareHarness.postedMessages[1].message), /Corrupt moc3 payload/);
    assert.equal(els.get('status')!.hidden, true);

    const amadeus = (globalThis.window as {
      amadeus: { dispatch(cmd: Record<string, unknown>): Promise<{ accepted: boolean }> };
    }).amadeus;
    await amadeus.dispatch({ type: 'dispose' });
  });
});
