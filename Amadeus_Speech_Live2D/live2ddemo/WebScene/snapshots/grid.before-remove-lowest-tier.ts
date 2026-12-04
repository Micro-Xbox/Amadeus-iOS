import { Container, NineSlicePlane, Sprite, Texture } from 'pixi.js';
import { makeCanvas, mulberry32, range, smoothstep, TAU, toBaseTexture, type RGB } from './util';

// ===== 激光网格 =====
// 参考图里的网格不是均匀的细实线：线条柔和发散，一段断开、一段又亮起来，个别亮斑偏绿。
// 这里以“单个正方形的周长”为单位决定亮灭，再烘焙进一张画面大小的纹理：
//   第二档  周长上一段连续的弧（占 10%–50%）
//   最低档  其余部分里随机一半
//   熄灭    其余部分里的另一半
// 相邻正方形共用的边取较亮的一档。亮斑（第三档）整个画面只有 3–5 段，单独绘制，并缓慢明暗。
// 长度单位为 CSS 像素；alpha 为线心的不透明度。
const GRID = {
  seed: 7311, // 每个正方形单独取种子：窗口尺寸变化时，已有的线段保持不变
  cell: 128, // 横纵间距相同，保证是正方形；面积是原来 64px 小格的 4 倍
  unitsPerEdge: 5, // 每条边分成 5 小段（25.6px），亮灭以小段为单位，交界落在统一的刻度上
  gray: [143, 179, 162] as RGB,
  spot: [85, 128, 76] as RGB, // 亮斑，参考图取色

  // 线的横截面：约 1px 的亮线心 + 柔和光晕
  glowWidth: 19, // 取奇数，让线心落在像素中央
  glowSigma: 2.8,
  glowGain: 0.5, // 光晕相对线心的强度
  endFade: 14, // 线段两端的淡出长度；相邻线段重叠这么长，亮度平滑交接

  // 每个正方形的周长
  litShare: [0.1, 0.5], // 第二档占周长的比例，是一段连续的弧
  restPieceUnits: [1, 4], // 其余部分按 1–4 小段一块，各自随机熄灭或最低档
  restDarkChance: 0.5,
  levelAlpha: [0, 0.042, 0.072], // 熄灭 / 最低档 / 第二档

  // 亮斑
  spotCount: [3, 5], // 整个画面的数量
  spotUnits: [2, 4], // 长度，单位为小段
  spotAlpha: [0.6, 0.8],
  spotPeriod: [14, 30],
  spotPulse: 0.2, // 缓慢明暗的幅度（占自身亮度的比例），不会熄灭
};

const EDGE = GRID.unitsPerEdge;
const LOOP = 4 * EDGE; // 一个正方形周长上的小段数
const UNIT = GRID.cell / EDGE;
const HALF_FADE = GRID.endFade / 2;

/**
 * 正方形 (i, j) 周长上每一小段的档位（0 熄灭 / 1 最低档 / 2 第二档），
 * 顺序为：上边左→右、右边上→下、下边右→左、左边下→上。
 */
function squareLevels(i: number, j: number): Uint8Array {
  const rng = mulberry32(GRID.seed ^ Math.imul(i, 73856093) ^ Math.imul(j, 19349663));
  const levels = new Uint8Array(LOOP);
  const lit = Math.round(range(rng, GRID.litShare) * LOOP);
  const start = Math.floor(rng() * LOOP);
  for (let t = 0; t < lit; t++) levels[(start + t) % LOOP] = 2;

  // 亮弧之外的部分接在它后面，分块决定熄灭还是最低档
  const [pieceMin, pieceMax] = GRID.restPieceUnits;
  for (let t = lit; t < LOOP; ) {
    const length = Math.min(LOOP - t, pieceMin + Math.floor(rng() * (pieceMax - pieceMin + 1)));
    const level = rng() < GRID.restDarkChance ? 0 : 1;
    for (let q = 0; q < length; q++) levels[(start + t + q) % LOOP] = level;
    t += length;
  }
  return levels;
}

/**
 * 一条线的横截面素材（竖直方向：上端淡出 / 中段可拉伸 / 下端淡出）。
 * 烘焙时按长度拉伸中段；水平线旋转 90° 使用。
 */
function buildStrip(color: RGB, resolution: number) {
  const width = GRID.glowWidth * resolution;
  const cap = GRID.endFade * resolution;
  const height = 2 * cap + 4 * resolution;
  const canvas = document.createElement('canvas');
  canvas.width = width;
  canvas.height = height;
  const ctx = canvas.getContext('2d')!;
  const image = ctx.createImageData(width, height);
  const [r, g, b] = color;
  for (let y = 0; y < height; y++) {
    const along = Math.min(smoothstep(0, cap, y + 0.5), smoothstep(height, height - cap, y + 0.5));
    for (let x = 0; x < width; x++) {
      const dx = (x + 0.5 - width / 2) / resolution; // 到线心的距离，CSS 像素
      const core = 1 - smoothstep(0.35, 0.65, Math.abs(dx));
      const glow = Math.exp(-(dx * dx) / (2 * GRID.glowSigma ** 2));
      const alpha = Math.min(1, 0.62 * core + GRID.glowGain * glow) * along;
      const i = (y * width + x) * 4;
      image.data[i] = r;
      image.data[i + 1] = g;
      image.data[i + 2] = b;
      image.data[i + 3] = Math.round(alpha * 255);
    }
  }
  ctx.putImageData(image, 0, 0);
  return { canvas, width, cap };
}
type Strip = ReturnType<typeof buildStrip>;

/** 在局部坐标（横向 ±宽/2，沿线方向 0..length，单位设备像素）里画一段线。 */
function blitSegment(ctx: CanvasRenderingContext2D, strip: Strip, length: number, alpha: number) {
  const { canvas, width, cap } = strip;
  const capDst = Math.min(cap, Math.floor(length / 2));
  const mid = length - 2 * capDst;
  const x = -Math.floor(width / 2);
  ctx.globalAlpha = alpha;
  ctx.drawImage(canvas, 0, 0, width, cap, x, 0, width, capDst);
  if (mid > 0) ctx.drawImage(canvas, 0, cap, width, canvas.height - 2 * cap, x, capDst, width, mid);
  ctx.drawImage(canvas, 0, canvas.height - cap, width, cap, x, length - capDst, width, capDst);
}

interface Spot {
  vertical: boolean;
  k: number; // 第几条线（以画面中心为 0）
  px: number; // 线心位置，设备像素
  m: number; // 起始小段序号（沿线方向，以画面中心为 0）
  n: number; // 小段数
}

interface SpotLight {
  plane: NineSlicePlane;
  peak: number;
  period: number;
  phase: number;
}

export interface Grid {
  container: Container;
  resize(width: number, height: number): void;
  /** clock 为场景累计运动时间（秒）。 */
  update(clock: number): void;
  destroy(): void;
}

export function createGrid(resolution: number): Grid {
  const strips = { gray: buildStrip(GRID.gray, resolution), spot: buildStrip(GRID.spot, resolution) };
  const stripTextures = {
    gray: new Texture(toBaseTexture(strips.gray.canvas, resolution)),
    spot: new Texture(toBaseTexture(strips.spot.canvas, resolution)),
  };

  const container = new Container();
  const baked = new Sprite();
  const spotLayer = new Container();
  container.addChild(baked, spotLayer);
  let spotLights: SpotLight[] = [];
  let bakedTexture: Texture | undefined;
  const squares = new Map<string, Uint8Array>();

  const square = (i: number, j: number) => {
    const key = `${i},${j}`;
    let levels = squares.get(key);
    if (!levels) squares.set(key, (levels = squareLevels(i, j)));
    return levels;
  };

  /** 线心在设备像素上对齐：窗口中心为原点向两侧铺，左右对称。 */
  const linePositions = (total: number) => {
    const c = total / 2;
    const out: { k: number; px: number }[] = [];
    for (let k = -Math.ceil(c / GRID.cell); k <= Math.ceil((total - c) / GRID.cell); k++) {
      out.push({ k, px: Math.round((c + k * GRID.cell) * resolution) });
    }
    return out;
  };

  /** 竖线 k 的第 m 小段（自上而下）：左侧正方形的右边与右侧正方形的左边取较亮者。 */
  const verticalLevel = (k: number, m: number) => {
    const j = Math.floor(m / EDGE);
    const s = m - j * EDGE;
    return Math.max(square(k - 1, j)[EDGE + s], square(k, j)[LOOP - 1 - s]);
  };
  /** 横线 k 的第 m 小段（自左而右）：上方正方形的下边与下方正方形的上边取较亮者。 */
  const horizontalLevel = (k: number, m: number) => {
    const i = Math.floor(m / EDGE);
    const s = m - i * EDGE;
    return Math.max(square(i, k - 1)[3 * EDGE - 1 - s], square(i, k)[s]);
  };

  /** 亮斑的位置：随机挑几条线上的几小段，彼此不重叠。 */
  function pickSpots(width: number, height: number): Spot[] {
    const rng = mulberry32(GRID.seed + 99);
    const count = Math.floor(range(rng, [GRID.spotCount[0], GRID.spotCount[1] + 1]));
    const spots: Spot[] = [];
    for (let attempt = 0; spots.length < count && attempt < 60; attempt++) {
      const vertical = rng() < 0.5;
      const total = vertical ? width : height;
      const along = vertical ? height : width;
      const lines = linePositions(total).filter(({ px }) => px > 0 && px < total * resolution);
      if (lines.length === 0) continue;
      const { k, px } = lines[Math.floor(rng() * lines.length)];
      const n = Math.floor(range(rng, [GRID.spotUnits[0], GRID.spotUnits[1] + 1]));
      const first = Math.ceil(-along / 2 / UNIT);
      const last = Math.floor(along / 2 / UNIT) - n;
      if (last < first) continue;
      const m = first + Math.floor(rng() * (last - first + 1));
      if (spots.some((s) => s.vertical === vertical && s.k === k && Math.abs(s.m - m) < Math.max(s.n, n) + 1)) continue;
      spots.push({ vertical, k, px, m, n });
    }
    return spots;
  }

  function bake(width: number, height: number, spots: Spot[]) {
    const { canvas, ctx } = makeCanvas(width, height, resolution);
    ctx.setTransform(1, 0, 0, 1, 0, 0); // 以下全部用设备像素
    ctx.globalCompositeOperation = 'lighter'; // 光晕叠加而不是覆盖

    for (const vertical of [true, false]) {
      const along = vertical ? height : width;
      const origin = along / 2;
      const first = Math.floor(-origin / UNIT) - 1;
      const last = Math.ceil((along - origin) / UNIT) + 1;
      const toDevice = (m: number, extra: number) => Math.round((origin + m * UNIT + extra) * resolution);

      for (const { k, px } of linePositions(vertical ? width : height)) {
        // 亮斑所在的小段由亮斑自己绘制，这里留空，不叠加
        const taken = new Set<number>();
        for (const s of spots) {
          if (s.vertical === vertical && s.k === k) for (let q = 0; q < s.n; q++) taken.add(s.m + q);
        }
        const levelAt = (m: number) => (taken.has(m) ? 0 : vertical ? verticalLevel(k, m) : horizontalLevel(k, m));

        // 同档位的相邻小段合成一条线段；两端各外延半个淡出长度，相邻线段在交界处交叉淡化
        for (let m = first; m <= last; ) {
          const level = levelAt(m);
          let end = m + 1;
          if (level > 0) {
            while (end <= last && levelAt(end) === level) end++;
            const start = toDevice(m, -HALF_FADE);
            ctx.save();
            if (vertical) {
              ctx.translate(px, start);
            } else {
              ctx.translate(start, px);
              ctx.rotate(-Math.PI / 2); // 局部“沿线方向”转为向右
            }
            blitSegment(ctx, strips.gray, toDevice(end, HALF_FADE) - start, GRID.levelAlpha[level]);
            ctx.restore();
          }
          m = end;
        }
      }
    }

    bakedTexture?.destroy(true);
    bakedTexture = new Texture(toBaseTexture(canvas, resolution));
    baked.texture = bakedTexture;
  }

  function layoutSpots(width: number, height: number, spots: Spot[]) {
    for (const s of spotLayer.removeChildren()) s.destroy();
    spotLights = [];
    const rng = mulberry32(GRID.seed + 7);
    const offset = Math.floor(strips.spot.width / 2) / resolution; // 线心到素材左缘的距离
    for (const s of spots) {
      const origin = (s.vertical ? height : width) / 2;
      const a = Math.round((origin + s.m * UNIT - HALF_FADE) * resolution) / resolution;
      const b = Math.round((origin + (s.m + s.n) * UNIT + HALF_FADE) * resolution) / resolution;

      const plane = new NineSlicePlane(stripTextures.spot, 3, GRID.endFade, 3, GRID.endFade);
      plane.height = b - a;
      if (s.vertical) {
        plane.position.set(s.px / resolution - offset, a);
      } else {
        plane.pivot.set(offset, 0);
        plane.position.set(a, s.px / resolution);
        plane.rotation = -Math.PI / 2;
      }
      spotLayer.addChild(plane);
      spotLights.push({ plane, peak: range(rng, GRID.spotAlpha), period: range(rng, GRID.spotPeriod), phase: rng() * TAU });
    }
  }

  function update(clock: number) {
    for (const s of spotLights) {
      // 最亮处是取色值，缓慢暗下去一点再回来，始终可见
      const dim = 0.5 - 0.5 * Math.sin((TAU * clock) / s.period + s.phase);
      s.plane.alpha = s.peak * (1 - GRID.spotPulse * dim);
    }
  }

  return {
    container,
    resize(width, height) {
      const spots = pickSpots(width, height);
      bake(width, height, spots);
      layoutSpots(width, height, spots);
    },
    update,
    destroy() {
      container.destroy({ children: true });
      bakedTexture?.destroy(true);
      stripTextures.gray.destroy(true);
      stripTextures.spot.destroy(true);
    },
  };
}
