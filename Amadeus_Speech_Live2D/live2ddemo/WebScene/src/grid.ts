import { Container, NineSlicePlane, Sprite, Texture } from 'pixi.js';
import { isCovered, type Occluder } from './occluder';
import { clamp, lerp, makeCanvas, mixColor, mulberry32, range, rgba, smoothstep, TAU, toBaseTexture, type Rng, type RGB } from './util';

// ===== 激光网格 =====
// 参考图里的网格是细而淡的激光线：只有一部分线段亮着，线段长短不一，亮度、粗细、颜色沿线渐变，
// 偶尔拐一个角，几乎不会围成完整的正方形。这里每条线独立随机生成“亮段 / 暗段”交替的序列，
// 线与线之间只靠少量“吸附到交点 + 拐角短段”产生关联。亮线整体烘焙进一张画面大小的纹理，
// 亮斑单独绘制：每隔一小会儿在看得见的地方亮起一条，几秒后熄灭、换个地方。长度单位为 CSS 像素；alpha 为线心的不透明度。
const GRID = {
  seed: 7311, // 每条线单独取种子，并从固定坐标起算：窗口尺寸变化时，已有的线段保持不变
  cell: 128, // 线间距，横纵相同；线与线交叉处才是网格点

  // 线段排布：亮段长度在 runLen 内对数均匀分布，暗段 = gapMin + 指数分布
  runLen: [24, 200],
  gapMin: 60, // 要大于 2 × snapDist，吸附之后相邻线段也不会重叠
  gapMean: 260,
  activity: [0.4, 1.6], // 每条线的活跃度：越大，暗段越短、线越密
  quietChance: 0.2, // 一部分线几乎全暗
  quietActivity: 0.15,
  snapDist: 28, // 线段端点离交点这么近时，有一定概率吸附到交点上
  snapChance: 0.6,
  stubChance: 0.4, // 吸附到交点的端点再往垂直方向伸出一小段，形成 L 或 T
  stubLen: [24, 110],
  stubClear: 12, // 拐角短段与目标线上已有线段的最小间隔

  // 亮度与粗细：线段内的亮度在 dip–1 之间缓慢起伏；暗处变宽变虚，亮处细而锐
  alpha: [0.09, 0.16],
  dip: 0.35,
  wobble: [14, 40], // 起伏的空间尺度
  softGain: 0.55, // 暗处宽光晕层的强度
  endFade: 12, // 线段两端的淡出长度
  bakeBoost: 4, // 烘焙时把亮度放大几倍，显示时再乘回来：低 alpha 在 8 位纹理里不会出现色阶

  // 颜色随“热度”渐变：蓝灰 → 薄荷灰 → 黄绿；越亮、越靠近亮斑越偏绿
  ramp: [
    [112, 150, 184],
    [143, 179, 162],
    [150, 190, 96],
  ] as RGB[],
  heatBase: 0.55, // 每段线自己的底色在渐变上的位置
  heatLevel: 0.35, // 亮度起伏带来的偏移
  heatSpot: 0.6, // 靠近亮斑时的偏移
  heatRadius: 32, // 亮斑影响的范围

  // 亮斑：亮起几秒后熄灭，再换到别处（原作里它们隐现得很快）。
  // spotSlots 是同时轮流点亮的“槽位”数；淡入淡出和间隔占去约四分之一的时间，
  // 实测同一时刻平均亮着 3.3 条，最多 5 条（原先规定的 3–5 条）
  spot: [85, 128, 76] as RGB,
  spotSlots: 5,
  spotLen: [16, 40],
  spotMinRun: 70, // 优先选这么长的亮段；不够再选线上任意位置
  spotFade: 14, // 亮斑素材两端的淡出长度
  spotAlpha: [0.6, 0.8],
  spotFadeIn: [0.3, 0.8],
  spotHold: [1.2, 3.5],
  spotFadeOut: [0.5, 1.2],
  spotGap: [0.1, 0.9], // 熄灭到下一次亮起之间
  spotPoolFactor: 3, // 候选位置是同时亮着的条数的几倍
  spotPoolMin: 8,
  spotTries: 160,
};

/**
 * 线的横截面：线心按设备像素定义（保证够细），光晕按 CSS 像素定义。
 * 粗细档位只是线心宽度、光晕半径和强度不同；soft 是暗处才显出来的宽光晕层。
 */
interface Tier {
  coreCss: number; // 线心宽度，CSS 像素（设备像素下不小于 1）
  coreAlpha: number;
  sigma: number; // 光晕高斯半径，CSS 像素
  gain: number; // 光晕强度（相对线心）
}
const TIERS = {
  fine: { coreCss: 0.75, coreAlpha: 1, sigma: 0.8, gain: 0.2 },
  normal: { coreCss: 1, coreAlpha: 0.9, sigma: 1.15, gain: 0.26 },
  bold: { coreCss: 1.6, coreAlpha: 0.8, sigma: 1.5, gain: 0.3 },
} satisfies Record<string, Tier>;
type TierName = keyof typeof TIERS;
const TIER_SHARE: [TierName, number][] = [
  ['fine', 0.5],
  ['normal', 0.38],
  ['bold', 0.12],
];
const SOFT: Tier = { coreCss: 2, coreAlpha: 0.35, sigma: 2, gain: 0.4 };
const SPOT: Tier = { coreCss: 1, coreAlpha: 0.75, sigma: 1, gain: 0.3 };

/** 横截面采样：d = -R..R（设备像素）处的 alpha。 */
function crossSection(tier: Tier, resolution: number) {
  const R = Math.ceil(3 * tier.sigma * resolution) + 1;
  const coreDev = Math.max(1, tier.coreCss * resolution);
  const alpha: number[] = [];
  for (let d = -R; d <= R; d++) {
    const core = clamp(coreDev / 2 + 0.5 - Math.abs(d), 0, 1);
    const glow = Math.exp(-((d / resolution) ** 2) / (2 * tier.sigma ** 2));
    alpha.push(Math.min(1, tier.coreAlpha * core + tier.gain * glow));
  }
  return { R, alpha };
}

const hash = (...parts: number[]) => {
  let h = GRID.seed;
  for (const v of parts) h = Math.imul(h ^ (v | 0), 0x9e3779b1);
  h = Math.imul(h ^ (h >>> 16), 0x85ebca6b);
  return (h ^ (h >>> 13)) >>> 0;
};

// ===== 线段生成 =====
export interface Run {
  a: number; // 沿线坐标，以画面中心为 0
  b: number;
  snapA: boolean; // 端点是否吸附在交点上
  snapB: boolean;
  tier: TierName;
  alpha: number;
  heat: number;
  wobble: number;
  p1: number;
  p2: number;
}

export interface Line {
  vertical: boolean;
  k: number; // 第几条线，以画面中心为 0
  px: number; // 线心位置，设备像素
  runs: Run[];
}

const SPAN = 4096; // 每条线固定从这里起算，窗口放大时已有线段不变

function makeRun(rng: Rng, a: number, b: number, snapA: boolean, snapB: boolean): Run {
  let r = rng();
  let tier: TierName = TIER_SHARE[TIER_SHARE.length - 1][0];
  for (const [name, share] of TIER_SHARE) {
    if ((r -= share) < 0) {
      tier = name;
      break;
    }
  }
  return {
    a,
    b,
    snapA,
    snapB,
    tier,
    alpha: range(rng, GRID.alpha),
    heat: rng(),
    wobble: range(rng, GRID.wobble),
    p1: rng() * TAU,
    p2: rng() * TAU,
  };
}

function baseRuns(vertical: boolean, k: number): Run[] {
  const rng = mulberry32(hash(vertical ? 1 : 2, k));
  const activity = rng() < GRID.quietChance ? GRID.quietActivity : range(rng, GRID.activity);
  const snap = (e: number) => {
    const q = Math.round(e / GRID.cell) * GRID.cell;
    return Math.abs(q - e) < GRID.snapDist && rng() < GRID.snapChance ? q : null;
  };
  const [lo, hi] = GRID.runLen.map(Math.log);
  const runs: Run[] = [];
  for (let p = -SPAN; p < SPAN; ) {
    p += GRID.gapMin - Math.log(1 - rng()) * (GRID.gapMean / activity);
    let a = p;
    let b = p + Math.exp(lo + (hi - lo) * rng());
    const qa = snap(a);
    const qb = snap(b);
    if (qa !== null) a = qa;
    if (qb !== null) b = qb;
    if (b - a > 10) runs.push(makeRun(rng, a, b, qa !== null, qb !== null));
    p = b;
  }
  return runs;
}

/** 线心的设备像素位置：画面中心为原点向两侧铺，左右对称。 */
function linePositions(total: number, resolution: number) {
  const c = total / 2;
  const out: { k: number; px: number }[] = [];
  for (let k = -Math.ceil(c / GRID.cell); k <= Math.ceil((total - c) / GRID.cell); k++) {
    out.push({ k, px: Math.round((c + k * GRID.cell) * resolution) });
  }
  return out;
}

/** 整个画面的所有线与线段；导出仅供调试脚本统计密度。 */
export function layoutGrid(width: number, height: number, resolution: number): Line[] {
  const lines: Line[] = [];
  for (const vertical of [true, false]) {
    for (const { k, px } of linePositions(vertical ? width : height, resolution)) {
      lines.push({ vertical, k, px, runs: baseRuns(vertical, k) });
    }
  }
  const find = (vertical: boolean, k: number) => lines.find((l) => l.vertical === vertical && l.k === k);

  // 拐角短段：吸附在交点上的端点，有一定概率在垂直方向的线上伸出一小段
  const stubs: { line: Line; run: Run }[] = [];
  for (const line of lines) {
    for (const run of line.runs) {
      for (const atA of [true, false]) {
        if (!(atA ? run.snapA : run.snapB)) continue;
        const at = atA ? run.a : run.b; // 交点沿本线的位置
        const j = Math.round(at / GRID.cell); // 垂直方向那条线的编号
        const target = find(!line.vertical, j);
        const rng = mulberry32(hash(line.vertical ? 3 : 4, line.k, j, atA ? 0 : 1));
        if (!target || rng() >= GRID.stubChance) continue;

        const start = line.k * GRID.cell; // 交点沿目标线的位置
        const end = start + (rng() < 0.5 ? -1 : 1) * range(rng, GRID.stubLen);
        const a = Math.min(start, end);
        const b = Math.max(start, end);
        if (target.runs.some((r) => r.a - GRID.stubClear < b && r.b + GRID.stubClear > a)) continue;
        stubs.push({ line: target, run: makeRun(rng, a, b, false, false) });
      }
    }
  }
  for (const { line, run } of stubs) line.runs.push(run);
  return lines;
}

// ===== 素材与烘焙 =====
/** 亮斑素材：竖直方向上端淡出 / 中段可拉伸 / 下端淡出；横向是 SPOT 横截面。 */
function buildSpotStrip(resolution: number) {
  const { R, alpha } = crossSection(SPOT, resolution);
  const width = 2 * R + 1;
  const cap = GRID.spotFade * resolution;
  const height = 2 * cap + 4 * resolution;
  const canvas = document.createElement('canvas');
  canvas.width = width;
  canvas.height = height;
  const ctx = canvas.getContext('2d')!;
  const image = ctx.createImageData(width, height);
  const [r, g, b] = GRID.spot;
  for (let y = 0; y < height; y++) {
    const along = Math.min(smoothstep(0, cap, y + 0.5), smoothstep(height, height - cap, y + 0.5));
    for (let x = 0; x < width; x++) {
      const i = (y * width + x) * 4;
      image.data[i] = r;
      image.data[i + 1] = g;
      image.data[i + 2] = b;
      image.data[i + 3] = Math.round(alpha[x] * along * 255);
    }
  }
  ctx.putImageData(image, 0, 0);
  return { canvas, R };
}

const rampColor = (heat: number): RGB => {
  const t = clamp(heat, 0, 1) * (GRID.ramp.length - 1);
  const i = Math.min(Math.floor(t), GRID.ramp.length - 2);
  return mixColor(GRID.ramp[i], GRID.ramp[i + 1], t - i);
};

interface SpotMark {
  line: Line;
  run: Run | undefined; // 落在亮段里时是那一段，落在暗处时为空
  center: number; // 沿线坐标
  length: number;
}

/** 一个候选位置：同一时刻只有几个在亮。 */
interface SpotSite {
  mark: SpotMark;
  plane: NineSlicePlane;
  peak: number;
}

/** 一个“槽位”：轮流点亮候选位置。 */
interface SpotSlot {
  site: SpotSite | undefined;
  start: number;
  fadeIn: number;
  hold: number;
  fadeOut: number;
  nextAt: number; // site 为空时，下一次亮起的时间
}

export interface Grid {
  container: Container;
  resize(width: number, height: number): void;
  /** 角色遮住的区域；亮斑只会出现在露出来的地方。传 undefined 表示没有角色。 */
  setOccluder(occluder: Occluder | undefined): void;
  /** clock 为场景累计运动时间（秒）。 */
  update(clock: number): void;
  destroy(): void;
}

export function createGrid(resolution: number): Grid {
  const taps = Object.fromEntries(
    [...Object.entries(TIERS), ['soft', SOFT] as const].map(([name, tier]) => {
      const { R, alpha } = crossSection(tier, resolution);
      return [name, alpha.map((al, i) => ({ d: i - R, al })).filter((t) => t.al > 0.004)];
    }),
  ) as Record<TierName | 'soft', { d: number; al: number }[]>;
  const spotStrip = buildSpotStrip(resolution);
  const spotTexture = new Texture(toBaseTexture(spotStrip.canvas, resolution));

  const container = new Container();
  const baked = new Sprite();
  const spotLayer = new Container();
  container.addChild(baked, spotLayer);
  let sites: SpotSite[] = [];
  let slots: SpotSlot[] = [];
  let bakedTexture: Texture | undefined;
  let occluder: Occluder | undefined;
  let size = { width: 0, height: 0 };
  let lastClock = 0;
  baked.alpha = 1 / GRID.bakeBoost;

  function bakeRun(ctx: CanvasRenderingContext2D, line: Line, run: Run, origin: number, marks: SpotMark[]) {
    const vertical = line.vertical;
    const a = Math.round((origin + run.a) * resolution);
    const b = Math.round((origin + run.b) * resolution);
    if (b <= a) return;
    const length = run.b - run.a;
    const gradient = () => (vertical ? ctx.createLinearGradient(0, a, 0, b) : ctx.createLinearGradient(a, 0, b, 0));
    const sharp = gradient();
    const soft = gradient();

    const steps = Math.max(2, Math.ceil(length / 5));
    for (let s = 0; s <= steps; s++) {
      const u = s / steps;
      const d = u * length;
      const level = 0.5 + 0.5 * Math.sin(d / run.wobble + run.p1) * Math.cos(d / (2.3 * run.wobble) + run.p2);
      const end = Math.min(smoothstep(0, GRID.endFade, d), smoothstep(length, length - GRID.endFade, d));
      let heat = GRID.heatBase * run.heat + GRID.heatLevel * level;
      for (const m of marks) heat += GRID.heatSpot * Math.max(0, 1 - Math.abs(run.a + d - m.center) / GRID.heatRadius);
      const color = rampColor(heat);
      const k = run.alpha * GRID.bakeBoost * end;
      sharp.addColorStop(u, rgba(color, k * (GRID.dip + (1 - GRID.dip) * level)));
      soft.addColorStop(u, rgba(color, k * GRID.softGain * (1 - level)));
    }

    for (const [fill, rows] of [
      [sharp, taps[run.tier]],
      [soft, taps.soft],
    ] as const) {
      ctx.fillStyle = fill;
      for (const { d, al } of rows) {
        ctx.globalAlpha = al;
        if (vertical) ctx.fillRect(line.px + d, a, 1, b - a);
        else ctx.fillRect(a, line.px + d, b - a, 1);
      }
    }
  }

  /** 亮斑在画面坐标里的位置（CSS 像素）。 */
  const spotPoint = (m: SpotMark, along: number) => {
    const o = (m.line.vertical ? size.height : size.width) / 2;
    const px = m.line.px / resolution;
    return m.line.vertical ? { x: px, y: o + along } : { x: o + along, y: px };
  };
  /** 亮斑所占的一小段线是否完全露在角色之外。 */
  const spotVisible = (m: SpotMark) => {
    const reach = m.length / 2 + GRID.spotFade;
    for (let d = -reach; d <= reach; d += 6) {
      const { x, y } = spotPoint(m, m.center + d);
      if (isCovered(occluder, x, y)) return false;
    }
    return true;
  };

  /**
   * 挑一批候选位置：优先落在足够长的亮段里（线本来就亮着，亮斑像是线的一部分变亮），
   * 不够再取线上任意位置；全部在画面内，并且露在角色之外。
   */
  function pickSpotSites(lines: Line[], count: number): SpotMark[] {
    const rng = mulberry32(GRID.seed + 99);
    const want = Math.max(GRID.spotPoolMin, count * GRID.spotPoolFactor);
    const margin = GRID.spotLen[1] / 2 + GRID.spotFade; // 亮斑整段要落在画面内
    const onScreen = lines.filter((line) => {
      const total = line.vertical ? size.width : size.height;
      return line.px > 0 && line.px < total * resolution;
    });

    const marks: SpotMark[] = [];
    const clashes = (m: SpotMark) =>
      marks.some((o) => o.line === m.line && Math.abs(o.center - m.center) < (o.length + m.length) / 2 + GRID.heatRadius);

    // 先抽方向再抽线，横竖线被选中的机会才相当
    for (let attempt = 0; attempt < GRID.spotTries && marks.length < want; attempt++) {
      const vertical = rng() < 0.5;
      const pool = onScreen.filter((line) => line.vertical === vertical);
      if (pool.length === 0) continue;
      const line = pool[Math.floor(rng() * pool.length)];
      const along = line.vertical ? size.height : size.width;
      const length = range(rng, GRID.spotLen);

      // 前一半的尝试只在长亮段里找，后一半放宽到线上任意位置
      const strict = attempt < GRID.spotTries / 2;
      let run: Run | undefined;
      let center: number;
      if (strict) {
        const longRuns = line.runs.filter((r) => r.b - r.a >= GRID.spotMinRun && r.a > -along / 2 + margin && r.b < along / 2 - margin);
        if (longRuns.length === 0) continue;
        run = longRuns[Math.floor(rng() * longRuns.length)];
        const lo = run.a + length / 2 + GRID.endFade;
        const hi = run.b - length / 2 - GRID.endFade;
        center = lo + (hi - lo) * rng();
      } else {
        center = lerp(-along / 2 + margin, along / 2 - margin, rng());
        run = line.runs.find((r) => r.a + GRID.endFade < center - length / 2 && r.b - GRID.endFade > center + length / 2);
      }
      const mark: SpotMark = { line, run, center, length };
      if (spotVisible(mark) && !clashes(mark)) marks.push(mark);
    }
    return marks;
  }

  function bake(lines: Line[], marks: SpotMark[], width: number, height: number) {
    const { canvas, ctx } = makeCanvas(width, height, resolution);
    ctx.setTransform(1, 0, 0, 1, 0, 0); // 以下全部用设备像素
    ctx.globalCompositeOperation = 'lighter'; // 光晕叠加而不是覆盖

    for (const line of lines) {
      const total = line.vertical ? width : height;
      if (line.px < -16 || line.px > total * resolution + 16) continue;
      const along = line.vertical ? height : width;
      for (const run of line.runs) {
        if (run.b < -along / 2 - 20 || run.a > along / 2 + 20) continue;
        bakeRun(ctx, line, run, along / 2, marks.filter((m) => m.run === run));
      }
    }

    bakedTexture?.destroy(true);
    bakedTexture = new Texture(toBaseTexture(canvas, resolution));
    baked.texture = bakedTexture;
  }

  function layoutSpots(marks: SpotMark[], count: number) {
    for (const p of spotLayer.removeChildren()) p.destroy();
    const rng = mulberry32(GRID.seed + 7);
    const pad = GRID.spotFade / 2;
    sites = marks.map((m) => {
      const origin = (m.line.vertical ? size.height : size.width) / 2;
      const a = Math.round((origin + m.center - m.length / 2 - pad) * resolution) / resolution;
      const b = Math.round((origin + m.center + m.length / 2 + pad) * resolution) / resolution;

      const plane = new NineSlicePlane(spotTexture, 3, GRID.spotFade, 3, GRID.spotFade);
      plane.height = b - a;
      if (m.line.vertical) {
        plane.position.set((m.line.px - spotStrip.R) / resolution, a);
      } else {
        // 旋转 -90° 后素材横向朝上，线心所在列要落在 px 这一行
        plane.pivot.set((spotStrip.R + 1) / resolution, 0);
        plane.position.set(a, m.line.px / resolution);
        plane.rotation = -Math.PI / 2;
      }
      plane.visible = false;
      spotLayer.addChild(plane);
      return { mark: m, plane, peak: range(rng, GRID.spotAlpha) };
    });
    // 一开始就让各槽位亮着，处在各自持续阶段的不同位置：开场不会同时熄灭，
    // 开启“减少动态效果”（时钟不走）时也有亮斑静止在那里
    const order = [...sites].sort(() => Math.random() - 0.5);
    slots = order.slice(0, Math.min(count, sites.length)).map((site) => {
      const slot: SpotSlot = {
        site,
        start: 0,
        fadeIn: range(Math.random, GRID.spotFadeIn),
        hold: range(Math.random, GRID.spotHold),
        fadeOut: range(Math.random, GRID.spotFadeOut),
        nextAt: 0,
      };
      slot.start = lastClock - slot.fadeIn - Math.random() * slot.hold;
      site.plane.visible = true;
      site.plane.alpha = site.peak;
      return slot;
    });
  }

  function update(clock: number) {
    lastClock = clock;
    for (const slot of slots) {
      if (slot.site) {
        const age = clock - slot.start;
        const total = slot.fadeIn + slot.hold + slot.fadeOut;
        if (age >= total) {
          slot.site.plane.visible = false;
          slot.site = undefined;
          slot.nextAt = clock + range(Math.random, GRID.spotGap);
        } else {
          slot.site.plane.alpha = slot.site.peak * smoothstep(0, slot.fadeIn, age) * smoothstep(total, total - slot.fadeOut, age);
          continue;
        }
      }
      if (clock < slot.nextAt) continue;
      // 挑一个当前没在亮的候选位置
      const free = sites.filter((st) => !st.plane.visible);
      if (free.length === 0) continue;
      const site = free[Math.floor(Math.random() * free.length)];
      slot.site = site;
      slot.start = clock;
      slot.fadeIn = range(Math.random, GRID.spotFadeIn);
      slot.hold = range(Math.random, GRID.spotHold);
      slot.fadeOut = range(Math.random, GRID.spotFadeOut);
      site.plane.alpha = 0;
      site.plane.visible = true;
    }
  }

  function rebuild() {
    const { width, height } = size;
    if (width === 0 || height === 0) return;
    const lines = layoutGrid(width, height, resolution);
    const marks = pickSpotSites(lines, GRID.spotSlots);
    bake(lines, marks.filter((m) => m.run), width, height);
    layoutSpots(marks, GRID.spotSlots);
  }

  return {
    container,
    resize(width, height) {
      size = { width, height };
      rebuild();
    },
    setOccluder(next) {
      occluder = next;
      rebuild();
    },
    update,
    destroy() {
      container.destroy({ children: true });
      bakedTexture?.destroy(true);
      spotTexture.destroy(true);
    },
  };
}
