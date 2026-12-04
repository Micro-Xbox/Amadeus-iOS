import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { registerHooks } from 'node:module';
import path from 'node:path';
import { before, beforeEach, describe, it } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

const testsDir = path.dirname(fileURLToPath(import.meta.url));
const srcDir = path.resolve(testsDir, '../src');

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === 'pixi.js') return { url: 'mock-char-entry:pixi.js', shortCircuit: true };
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
    if (url === 'mock-char-entry:pixi.js') {
      return {
        format: 'module',
        shortCircuit: true,
        source: 'export class Matrix {} export class RenderTexture {}',
      };
    }
    return nextLoad(url, context);
  },
});

describe('WebScene character entry & Cubism Core error classification', () => {
  let resolveCharacterEntry: typeof import('../src/character.ts').resolveCharacterEntry;
  let ensureCubismCore: typeof import('../src/character.ts').ensureCubismCore;
  let CharacterAssetUnavailableError: typeof import('../src/character.ts').CharacterAssetUnavailableError;

  let mockResponse: { ok: boolean; status: number; json: () => Promise<unknown> } = {
    ok: true,
    status: 200,
    json: async () => ({ available: false }),
  };

  before(async () => {
    Object.assign(globalThis, {
      window: {},
      document: {
        baseURI: 'amadeus://scene/index.html',
        head: {
          appendChild(el: { onerror?: () => void }) {
            queueMicrotask(() => el.onerror?.());
          },
        },
        createElement() {
          return { src: '', onload: undefined, onerror: undefined };
        },
      },
      fetch: async () => mockResponse,
    });
    ({ resolveCharacterEntry, ensureCubismCore, CharacterAssetUnavailableError } = await import('../src/character.ts'));
  });

  beforeEach(() => {
    delete (globalThis.window as unknown as Record<string, unknown>).Live2DCubismCore;
  });

  it('treats HTTP 404 on model-entry.json as CharacterAssetUnavailableError', async () => {
    mockResponse = { ok: false, status: 404, json: async () => ({}) };
    await assert.rejects(() => resolveCharacterEntry(), CharacterAssetUnavailableError);
  });

  it('treats HTTP 0 and HTTP 500 on model-entry.json as real Error (not CharacterAssetUnavailableError)', async () => {
    for (const status of [0, 500]) {
      mockResponse = { ok: false, status, json: async () => ({}) };
      await assert.rejects(
        () => resolveCharacterEntry(),
        (err: unknown) => {
          assert.ok(err instanceof Error);
          assert.ok(!(err instanceof CharacterAssetUnavailableError), `status ${status} must not be swallowed`);
          assert.match(err.message, new RegExp(`HTTP ${status}`));
          return true;
        },
      );
    }
  });

  it('treats available:false as CharacterAssetUnavailableError and available:true as valid entry', async () => {
    mockResponse = { ok: true, status: 200, json: async () => ({ available: false }) };
    await assert.rejects(() => resolveCharacterEntry(), CharacterAssetUnavailableError);

    mockResponse = {
      ok: true,
      status: 200,
      json: async () => ({
        available: true,
        coreUrl: 'local/_v/v1/live2dcubismcore.min.js',
        modelUrl: 'local/_v/v1/model/kurisu.model3.json',
      }),
    };
    const entry = await resolveCharacterEntry();
    assert.deepEqual(entry, {
      coreUrl: 'local/_v/v1/live2dcubismcore.min.js',
      modelUrl: 'local/_v/v1/model/kurisu.model3.json',
    });
  });

  it('throws a real Error (not CharacterAssetUnavailableError) when Cubism Core fails after entry.available===true', async () => {
    await assert.rejects(
      () => ensureCubismCore('local/_v/v1/live2dcubismcore.min.js'),
      (err: unknown) => {
        assert.ok(err instanceof Error);
        assert.ok(!(err instanceof CharacterAssetUnavailableError), 'post-available core failure must surface as real error');
        assert.match(err.message, /Cubism Core 加载失败/);
        return true;
      },
    );
  });
});
