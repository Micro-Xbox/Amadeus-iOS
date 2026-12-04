import { Container, Rectangle, Sprite, Texture } from 'pixi.js';
import { createGrid } from './grid';
import { createLights } from './lights';
import { coveredArea, visibleArea, type Occluder } from './occluder';
import { TAU, clamp, fract, hashInt, lerp, makeCanvas, mulberry32, range, smoothstep, toBaseTexture, type Rng } from './util';

// ===== 视觉参数：都是调试起点，以真机观感为准 =====
// 长度单位为 CSS 像素；速度单位为 CSS 像素/秒；alpha 范围 0–1。
// 网格与光点的参数分别在 grid.ts、lights.ts 顶部。

/** 中性深灰底色（RGB 19 19 19），由渲染器直接作为清屏色，不额外绘制一层。 */
export const BACKGROUND_COLOR = 0x131313;

const DIGITS = {
  seed: 20251025, // 固定种子：同一尺寸下布局稳定，缩放窗口不会整体重排
  fontPx: 11,
  rowH: 15,
  segmentCount: 72, // 够多才不会在窄屏上重复出现同一段
  segmentLen: [6, 44], // 一段数字的字符数
  // 数字块数量 = base + 看得见的面积 / areaPer：小屏幕底数占大头，手机竖屏也有足够的数字块；1440×900 仍是 6 个
  clusters: { base: 5, areaPer: 1000000, max: 8 },
  occludedWeight: 4, // 数字块被角色遮住的面积在选位置时的惩罚权重（相对于与其他数字块的重叠）
  extraTries: 24, // 有角色轮廓时，多试这么多个全屏范围内的候选位置
  clusterRowsFrac: [0.14, 0.4], // 数字块高度占屏高比例
  placementTries: 12, // 每个数字块尝试若干候选位置，取与已有数字块重叠、被角色遮住最少的
  clusterWidth: [0.3, 0.5], // 占屏宽比例
  minClusterWidth: 200,
  rowFill: 0.85, // 数字块内有内容的行占比
  twoSegmentChance: 0.45, // 一行放两段数字的概率
  alpha: [0.12, 0.39], // 比第一版高 50%
  clearRowChance: 0.1, // 少量更清晰的行
  clearRowBoost: 1.5,
  maxAlpha: 0.54,
  tints: [0xa6c9b6, 0xa6c9b6, 0xa6c9b6, 0xb8d6a2, 0x9cc7c4],
  vx: [4.5, 21],
  vy: [3, 9],
  // 内容刷新：每一行隔一会儿换成另一段 0/1，换的瞬间稍微亮一下
  refreshRate: [0.2, 1.0], // 每秒换几次，每行各取一个
  refreshWidth: [0.7, 1.4], // 换成长度相近的一段，行的长短不会突变
  refreshFlash: 0.5, // 换的瞬间额外增亮的比例
  refreshFlashTime: 0.25, // 秒
};

const VIGNETTE = { inner: 0.55, edgeAlpha: 0.68 };

// ===== 素材生成 =====
const MONO_FONT = 'ui-monospace, Menlo, "SF Mono", Consolas, monospace';

function digitString(rng: Rng, length: number): string {
  let text = '';
  let prev = rng() < 0.5 ? '0' : '1';
  for (let i = 0; i < length; i++) {
    const r = rng();
    if (r < 0.06) {
      text += ' '; // 偶尔缺位
    } else if (r < 0.58) {
      text += prev; // 同数字连续出现，类似原作里的 1111
    } else {
      prev = prev === '0' ? '1' : '0';
      text += prev;
    }
  }
  return text;
}

function drawDigits(
  ctx: CanvasRenderingContext2D,
  text: string,
  x: number,
  midY: number,
  cell: number,
  fontPx: number,
  alpha: number,
  rng: Rng,
) {
  ctx.font = `${fontPx}px ${MONO_FONT}`;
  ctx.textAlign = 'center';
  ctx.textBaseline = 'middle';
  ctx.fillStyle = '#fff'; // 颜色在精灵上用 tint 决定
  const last = Math.max(1, text.length - 1);
  for (let i = 0; i < text.length; i++) {
    if (text[i] === ' ') continue;
    const t = i / last;
    const edge = 0.35 + 0.65 * Math.min(smoothstep(0, 0.18, t), smoothstep(1, 0.82, t));
    ctx.globalAlpha = alpha * edge * (0.45 + 0.55 * rng());
    ctx.fillText(text[i], x + (i + 0.5) * cell, midY);
  }
  ctx.globalAlpha = 1;
}

/** 一张图集里放多条长短、明暗、清晰度各异的数字段，所有数字精灵共用一次批处理。 */
function buildDigitAtlas(resolution: number) {
  const rng = mulberry32(DIGITS.seed);
  const { fontPx, rowH } = DIGITS;
  const cell = fontPx * 0.6;
  const pad = 2;
  const lengths = Array.from({ length: DIGITS.segmentCount }, () =>
    Math.round(lerp(DIGITS.segmentLen[0], DIGITS.segmentLen[1], rng())),
  );
  const atlasW = Math.ceil(Math.max(...lengths) * cell + pad * 2);
  const { canvas, ctx } = makeCanvas(atlasW, lengths.length * rowH, resolution);
  const base = toBaseTexture(canvas, resolution);

  const textures = lengths.map((length, i) => {
    const w = length * cell + pad * 2;
    const y = i * rowH;
    const text = digitString(rng, length);
    const style = i % 3; // 0 清晰 / 1 常规 / 2 柔和
    if (style === 2) {
      // 柔和：半尺寸绘制再放大，不使用实时模糊滤镜，也不依赖 ctx.filter
      const small = makeCanvas(w / 2, rowH / 2, resolution);
      drawDigits(small.ctx, text, pad / 2, rowH / 4, cell / 2, fontPx / 2, 0.9, rng);
      ctx.imageSmoothingEnabled = true;
      ctx.imageSmoothingQuality = 'high';
      ctx.drawImage(small.canvas, 0, 0, small.canvas.width, small.canvas.height, 0, y, w, rowH);
    } else {
      drawDigits(ctx, text, pad, y + rowH / 2, cell, fontPx, style === 0 ? 1 : 0.7, rng);
    }
    return new Texture(base, new Rectangle(0, y, w, rowH));
  });
  return { base, textures };
}

function buildVignetteTexture() {
  // 暗部渐变在 8 位帧缓冲里会出现同心色带；逐像素加一点噪声做抖动，幅度约半个色阶，肉眼不可见
  const size = 512;
  const { canvas, ctx } = makeCanvas(size, size, 1);
  const image = ctx.createImageData(size, size);
  const c = (size - 1) / 2;
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const d = Math.hypot(x - c, y - c) / (c * Math.SQRT2); // 中心 0，四角 1
      const profile = lerp(0.12, VIGNETTE.edgeAlpha, smoothstep(VIGNETTE.inner, 1, d)) * smoothstep(0, VIGNETTE.inner, d);
      const alpha = clamp(profile + (Math.random() - 0.5) * 0.09, 0, 1);
      image.data[(y * size + x) * 4 + 3] = Math.round(alpha * 255);
    }
  }
  ctx.putImageData(image, 0, 0);
  return new Texture(toBaseTexture(canvas, 1));
}

// ===== 数字墙对象 =====
interface DigitRow {
  sprite: Sprite;
  width: number;
  row: number;
  u: number; // 沿数字块宽度的起始位置 0–1
  vx: number;
  alpha: number;
  pool: Texture[]; // 刷新时从这些长度相近的数字段里挑
  rate: number;
  phase: number;
  seed: number;
  step: number; // 已经换到第几次
}

interface DigitCluster {
  x0: number;
  y0: number;
  w: number;
  rows: number;
  vy: number;
  period: number;
  phase: number;
  items: DigitRow[];
}

export interface Background {
  /** 位于人物后方的整套背景。 */
  container: Container;
  resize(width: number, height: number): void;
  /** dtSec 为距上一帧的秒数；调用方负责限制过大的值。 */
  update(dtSec: number): void;
  setReducedMotion(reduced: boolean): void;
  /** 角色遮住的区域；光点、亮斑、数字块会尽量放在露出来的地方。传 undefined 表示没有角色。 */
  setOccluder(occluder: Occluder | undefined): void;
  stats(): { digitSprites: number; lights: number };
  destroy(): void;
}

export function createBackground(resolution: number): Background {
  const atlas = buildDigitAtlas(resolution);
  const vignetteTexture = buildVignetteTexture();
  const grid = createGrid(resolution);
  const lights = createLights(resolution);

  // 从后到前：数字墙 → 网格 → 光点 → 暗角
  const root = new Container();
  const digitLayer = new Container();
  const vignette = new Sprite(vignetteTexture);
  root.addChild(digitLayer, grid.container, lights.container, vignette);
  root.interactiveChildren = false;

  let width = 0;
  let height = 0;
  let clock = 0; // 只在运动开启时前进，所有位置都是它的函数，暂停/恢复不会产生跳变
  let motion = 1;
  let clusters: DigitCluster[] = [];
  let occluder: Occluder | undefined;

  // --- 数字墙 ---
  function layoutDigits() {
    for (const s of digitLayer.removeChildren()) s.destroy();
    clusters = [];
    const rng = mulberry32(DIGITS.seed);
    const { rowH } = DIGITS;
    const { base, areaPer, max } = DIGITS.clusters;
    const count = clamp(Math.round(base + visibleArea(occluder, width, height) / areaPer), base, max);
    const extra = mulberry32(DIGITS.seed ^ 0x5eed); // 新增的随机数用单独的序列，不改变主序列，没有角色时布局与之前一致

    const placed: DigitCluster[] = [];
    const overlap = (x0: number, y0: number, w: number, h: number) =>
      placed.reduce((sum, p) => {
        const ox = Math.min(x0 + w, p.x0 + p.w) - Math.max(x0, p.x0);
        const oy = Math.min(y0 + h, p.y0 + p.rows * rowH) - Math.max(y0, p.y0);
        return ox > 0 && oy > 0 ? sum + ox * oy : sum;
      }, 0);

    for (let i = 0; i < count; i++) {
      const w = Math.max(DIGITS.minClusterWidth, range(rng, DIGITS.clusterWidth) * width);
      const rows = Math.max(5, Math.round((range(rng, DIGITS.clusterRowsFrac) * height) / rowH));
      const h = rows * rowH;

      // 数字块偏向左右两侧、中间留白，与参考图一致；多试几个位置，尽量不叠在一起。
      // 起始 y 对齐到统一的行网格，不同数字块的行不会互相错位半行。
      let best = { x0: 0, y0: 0, score: Infinity };
      for (let attempt = 0; attempt < DIGITS.placementTries; attempt++) {
        const side = rng() < 0.5 ? -1 : 1;
        const cx = width / 2 + side * lerp(0.18, 0.5, rng()) * width;
        const x0 = cx - w / 2;
        const y0 = Math.round((rng() * height - h / 2) / rowH) * rowH;
        const score = overlap(x0, y0, w, h) + DIGITS.occludedWeight * coveredArea(occluder, x0, y0, w, h);
        if (score < best.score) best = { x0, y0, score };
      }
      if (occluder) {
        // 手机竖屏上露出来的只有头顶和两侧，再在全屏范围里多试几个位置
        for (let attempt = 0; attempt < DIGITS.extraTries; attempt++) {
          const x0 = lerp(-0.1, 0.9, extra()) * width;
          const y0 = Math.round((extra() * height - h / 2) / rowH) * rowH;
          const score = overlap(x0, y0, w, h) + DIGITS.occludedWeight * coveredArea(occluder, x0, y0, w, h);
          if (score < best.score) best = { x0, y0, score };
        }
      }

      const flow = rng() < 0.5 ? -1 : 1; // 同一数字块内整体朝一个方向流动，速度各行不同
      const brightness = 0.25 + 0.75 * rng() ** 1.4;
      const cluster: DigitCluster = {
        x0: best.x0,
        y0: best.y0,
        w,
        rows,
        vy: (rng() < 0.5 ? -1 : 1) * range(rng, DIGITS.vy),
        period: lerp(14, 30, rng()),
        phase: rng() * TAU,
        items: [],
      };
      placed.push(cluster);

      for (let r = 0; r < rows; r++) {
        if (rng() > DIGITS.rowFill) continue;
        const perRow = rng() < DIGITS.twoSegmentChance ? 2 : 1;
        const maxWidth = (perRow === 2 ? 0.46 : 0.9) * w;
        const vx = (rng() < 0.15 ? -flow : flow) * range(rng, DIGITS.vx);
        const clear = rng() < DIGITS.clearRowChance ? DIGITS.clearRowBoost : 1;
        const rowAlpha = Math.min(DIGITS.maxAlpha, range(rng, DIGITS.alpha) * brightness * clear);
        const tint = DIGITS.tints[Math.floor(rng() * DIGITS.tints.length)];
        const u0 = rng();
        for (let k = 0; k < perRow; k++) {
          const fits = atlas.textures.filter((t) => t.width <= maxWidth);
          if (fits.length === 0) continue;
          const texture = fits[Math.floor(rng() * fits.length)];
          const sprite = new Sprite(texture);
          sprite.tint = tint;
          sprite.alpha = 0;
          digitLayer.addChild(sprite);
          const near = fits.filter((t) => t.width >= texture.width * DIGITS.refreshWidth[0] && t.width <= texture.width * DIGITS.refreshWidth[1]);
          cluster.items.push({
            sprite,
            width: texture.width,
            row: r,
            u: fract(u0 + k * 0.5),
            vx,
            alpha: rowAlpha,
            pool: near.length >= 4 ? near : fits,
            rate: range(extra, DIGITS.refreshRate),
            phase: extra() * 1000,
            seed: Math.floor(extra() * 1e9),
            step: NaN,
          });
        }
      }
    }
    clusters = placed;
  }

  function updateDigits() {
    const { rowH } = DIGITS;
    for (const c of clusters) {
      const breathe = 0.7 + 0.3 * Math.sin((TAU * clock) / c.period + c.phase);
      const scroll = (c.vy * clock) / rowH; // 已经滚过的行数
      for (const it of c.items) {
        const tx = fract(it.u + (it.vx * clock) / c.w);
        const ty = fract((it.row + scroll) / c.rows);
        // 数字块边缘淡入淡出：回绕发生在完全透明处，看不到跳变
        const fade = smoothstep(0, 0.2, tx) * smoothstep(1, 0.8, tx) * smoothstep(0, 0.15, ty) * smoothstep(1, 0.85, ty);
        const s = it.sprite;
        s.visible = fade > 0.004;
        if (!s.visible) continue;

        // 内容刷新：时间到了就换成另一段；时间只由 clock 决定，暂停时不会变
        const progress = clock * it.rate + it.phase;
        const step = Math.floor(progress);
        if (step !== it.step) {
          it.step = step;
          const next = it.pool[hashInt(it.seed, step) % it.pool.length];
          s.texture = next;
          it.width = next.width;
        }
        const flash = 1 + DIGITS.refreshFlash * Math.max(0, 1 - (progress - step) / it.rate / DIGITS.refreshFlashTime);

        s.position.set(c.x0 + tx * c.w - it.width / 2, c.y0 + ty * c.rows * rowH);
        s.alpha = Math.min(1, it.alpha * breathe * fade * flash);
      }
    }
  }

  function renderFrameState() {
    updateDigits();
    grid.update(clock);
    lights.update(clock);
  }

  return {
    container: root,
    resize(w, h) {
      width = w;
      height = h;
      vignette.width = w;
      vignette.height = h;
      grid.resize(w, h);
      lights.resize(w, h);
      layoutDigits();
      renderFrameState();
    },
    update(dtSec) {
      clock += dtSec * motion;
      renderFrameState();
    },
    setReducedMotion(reduced) {
      motion = reduced ? 0 : 1;
    },
    setOccluder(next) {
      occluder = next;
      grid.setOccluder(next);
      lights.setOccluder(next);
      layoutDigits();
      renderFrameState();
    },
    stats() {
      return { digitSprites: clusters.reduce((n, c) => n + c.items.length, 0), lights: lights.active };
    },
    destroy() {
      // 先让子模块销毁自己的容器和纹理，它们会从 root 上摘下来，再销毁剩余部分
      grid.destroy();
      lights.destroy();
      root.destroy({ children: true });
      atlas.textures.forEach((t) => t.destroy());
      atlas.base.destroy();
      vignetteTexture.destroy(true);
    },
  };
}
