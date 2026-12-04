import { Container, Sprite, Texture } from 'pixi.js';
import { isCovered, visibleArea, type Occluder } from './occluder';
import { BLUE, CYAN, clamp, lerp, makeCanvas, mixColor, range, rgba, smoothstep, toBaseTexture, type RGB } from './util';

// ===== 青蓝光点与条形光 =====
// 参考图里的光点是实心的小圆点，只带很窄的一圈光晕，大小有明显层次，
// 大圆点用亮青色、小点和星点用蓝色；条形光是“彗星形”，尾部偏蓝、头部亮青。
// 它们基本静止，只在出现/消失时缓慢淡入淡出，没有周期性呼吸。
// 长度单位为 CSS 像素；速度单位为 CSS 像素/秒；时间单位为秒。
type Kind = 'large' | 'medium' | 'small' | 'star' | 'bar';
type DotKind = Exclude<Kind, 'bar'>;

const LIGHTS = {
  // 数量 = base + 看得见的面积 / areaPer：小屏幕（手机竖屏）底数占大头，所以密度更高；
  // 1440×900 桌面带角色时约 24 个，与之前一致；手机竖屏约 16 个（之前是 8 个，其中约三分之一被角色挡住）
  count: { base: 14, areaPer: 100000, max: 36 },
  placeTries: 30, // 找不被角色挡住的位置的最多尝试次数
  avoidCenter: 0.17, // 没有角色轮廓时的后备：中央避让带半宽（占屏宽比例），给角色留出面部区域
  // 各类占比；按“欠缺最多者优先”交错分配，所以任何数量下比例都接近这个值
  share: { star: 0.3, small: 0.22, medium: 0.15, large: 0.1, bar: 0.23 } as Record<Kind, number>,

  dots: {
    large: { diameter: 8, color: CYAN },
    medium: { diameter: 5.5, color: mixColor(CYAN, BLUE, 0.25) },
    small: { diameter: 3.4, color: mixColor(BLUE, CYAN, 0.35) },
    star: { diameter: 2.2, color: mixColor(BLUE, CYAN, 0.25) },
  } as Record<DotKind, { diameter: number; color: RGB }>,
  halo: 1.4, // 光晕比实心核心边缘外扩的宽度
  haloAlpha: 0.3, // 核心边缘处的光晕强度，向外衰减到 0

  bar: { length: [9, 42], thickness: [4, 5.5], halo: 2.2, speed: [3, 9] },
  barTextureLengths: [14, 28, 48], // 按目标长度挑最接近的素材，缩放只做微调，圆头不会被压扁

  life: [30, 80],
  fadeIn: [1.5, 3],
  fadeOut: [2, 4],
  gap: [0, 6], // 消失后到重新出现的间隔
  peak: [0.92, 1],
  drift: 1.6, // 圆点缓慢漂移的最大速度
};

/** 条形光素材的基准粗细与留边（头部朝右）。 */
const BAR = { thickness: 5, pad: 4 };

function buildDotTexture(diameter: number, color: RGB, resolution: number) {
  const r = diameter / 2;
  const haloR = r + LIGHTS.halo;
  const size = Math.ceil(haloR * 2) + 2;
  const { canvas, ctx } = makeCanvas(size, size, resolution);
  const c = size / 2;
  const g = ctx.createRadialGradient(c, c, 0, c, c, haloR);
  g.addColorStop(0, rgba(color, 1));
  g.addColorStop(clamp((r - 0.45) / haloR, 0, 1), rgba(color, 1)); // 实心核心，边缘只留不到 1px 的抗锯齿
  g.addColorStop(clamp((r + 0.45) / haloR, 0, 1), rgba(color, LIGHTS.haloAlpha));
  g.addColorStop(1, rgba(color, 0));
  ctx.fillStyle = g;
  ctx.fillRect(0, 0, size, size);
  return new Texture(toBaseTexture(canvas, resolution));
}

function buildBarTexture(length: number, resolution: number) {
  const { thickness, pad } = BAR;
  const { canvas, ctx } = makeCanvas(length + pad * 2, thickness + pad * 2, resolution);
  const g = ctx.createLinearGradient(pad, 0, pad + length, 0);
  g.addColorStop(0, rgba(BLUE, 0));
  g.addColorStop(0.3, rgba(BLUE, 0.6));
  g.addColorStop(0.7, rgba(mixColor(BLUE, CYAN, 0.55), 0.92));
  g.addColorStop(1, rgba(CYAN, 1));
  ctx.fillStyle = g;
  ctx.shadowColor = rgba(mixColor(BLUE, CYAN, 0.3), 0.55);
  ctx.shadowBlur = LIGHTS.bar.halo * resolution; // shadowBlur 不受坐标缩放影响
  ctx.beginPath();
  ctx.roundRect(pad, pad, length, thickness, thickness / 2);
  ctx.fill();
  return new Texture(toBaseTexture(canvas, resolution));
}

function assignKinds(count: number): Kind[] {
  const kinds = Object.keys(LIGHTS.share) as Kind[];
  const made = Object.fromEntries(kinds.map((k) => [k, 0])) as Record<Kind, number>;
  const out: Kind[] = [];
  for (let i = 0; i < count; i++) {
    let best = kinds[0];
    let bestDeficit = -Infinity;
    for (const k of kinds) {
      const deficit = LIGHTS.share[k] * (i + 1) - made[k];
      if (deficit > bestDeficit) {
        best = k;
        bestDeficit = deficit;
      }
    }
    made[best]++;
    out.push(best);
  }
  return out;
}

interface Light {
  kind: Kind;
  sprite: Sprite;
  nx: number; // 归一化起始位置，窗口尺寸变化时跟随
  ny: number;
  vx: number;
  vy: number;
  bornAt: number;
  life: number;
  fadeIn: number;
  fadeOut: number;
  peak: number;
}

export interface Lights {
  container: Container;
  resize(width: number, height: number): void;
  /** 角色遮住的区域；光点会重新选位置，避开它。传 undefined 表示没有角色。 */
  setOccluder(occluder: Occluder | undefined): void;
  /** clock 为场景累计运动时间（秒）。 */
  update(clock: number): void;
  readonly active: number;
  destroy(): void;
}

export function createLights(resolution: number): Lights {
  const barTextures = LIGHTS.barTextureLengths.map((length) => ({ length, texture: buildBarTexture(length, resolution) }));
  const textures: Record<DotKind, Texture> = {
    large: buildDotTexture(LIGHTS.dots.large.diameter, LIGHTS.dots.large.color, resolution),
    medium: buildDotTexture(LIGHTS.dots.medium.diameter, LIGHTS.dots.medium.color, resolution),
    small: buildDotTexture(LIGHTS.dots.small.diameter, LIGHTS.dots.small.color, resolution),
    star: buildDotTexture(LIGHTS.dots.star.diameter, LIGHTS.dots.star.color, resolution),
  };

  const container = new Container();
  let width = 0;
  let height = 0;
  let active = 0;
  let occluder: Occluder | undefined;

  const lights: Light[] = assignKinds(LIGHTS.count.max).map((kind) => {
    const sprite = new Sprite(kind === 'bar' ? barTextures[0].texture : textures[kind]);
    sprite.anchor.set(0.5);
    sprite.alpha = 0;
    container.addChild(sprite);
    return { kind, sprite, nx: 0, ny: 0, vx: 0, vy: 0, bornAt: 0, life: 1, fadeIn: 1, fadeOut: 1, peak: 1 };
  });

  /** 整个生命周期里（开头、中途、结尾）都不能落在角色后面。 */
  const pathClear = (nx: number, ny: number, vx: number, vy: number, life: number) =>
    [0, 0.5, 1].every((t) => !isCovered(occluder, nx * width + vx * life * t, ny * height + vy * life * t));

  /** 重新决定位置和运动方向（寿命不变）。有角色轮廓时在看得见的地方里挑，没有时用中央避让带。 */
  function place(l: Light) {
    const r = Math.random;
    let nx = 0;
    let ny = 0;
    let vx = 0;
    let vy = 0;
    let bar: { angle: number; length: number; thickness: number } | undefined;

    for (let attempt = 0; attempt < LIGHTS.placeTries; attempt++) {
      if (occluder) {
        nx = r();
      } else {
        // 大部分出现在中央避让带之外，避免盖在面部上方
        const band = LIGHTS.avoidCenter;
        nx = r() < 0.88 ? (r() < 0.5 ? r() * (0.5 - band) : 0.5 + band + r() * (0.5 - band)) : r();
      }
      ny = r();

      if (l.kind === 'bar') {
        // 条形光：头部朝向运动方向，沿长轴缓慢移动；横向居多，少量竖向
        const dir = r() < 0.5 ? -1 : 1;
        const angle = r() < 0.35 ? (dir * Math.PI) / 2 : dir < 0 ? Math.PI : 0;
        const speed = range(r, LIGHTS.bar.speed);
        vx = Math.cos(angle) * speed;
        vy = Math.sin(angle) * speed;
        bar = {
          angle,
          length: lerp(LIGHTS.bar.length[0], LIGHTS.bar.length[1], r() ** 1.8), // 短的多、长的少
          thickness: range(r, LIGHTS.bar.thickness),
        };
      } else {
        vx = lerp(-1, 1, r()) * LIGHTS.drift;
        vy = lerp(-1, 1, r()) * LIGHTS.drift;
      }
      if (!occluder || pathClear(nx, ny, vx, vy, l.life)) break;
    }

    l.nx = nx;
    l.ny = ny;
    l.vx = vx;
    l.vy = vy;
    if (bar) {
      const variant = barTextures.reduce((best, t) => (Math.abs(t.length - bar.length) < Math.abs(best.length - bar.length) ? t : best));
      l.sprite.texture = variant.texture;
      l.sprite.rotation = bar.angle;
      l.sprite.scale.set(bar.length / variant.length, bar.thickness / BAR.thickness);
    }
  }

  function spawn(l: Light, bornAt: number) {
    const r = Math.random;
    l.bornAt = bornAt;
    l.life = range(r, LIGHTS.life);
    l.fadeIn = range(r, LIGHTS.fadeIn);
    l.fadeOut = range(r, LIGHTS.fadeOut);
    l.peak = range(r, LIGHTS.peak);
    place(l);
  }

  for (const l of lights) {
    spawn(l, 0);
    l.bornAt = -Math.random() * l.life; // 错开初始相位，开场各光点处于不同阶段
  }

  function recount() {
    const visible = visibleArea(occluder, width, height);
    active = clamp(Math.round(LIGHTS.count.base + visible / LIGHTS.count.areaPer), LIGHTS.count.base, LIGHTS.count.max);
  }

  function update(clock: number) {
    for (let i = 0; i < lights.length; i++) {
      const l = lights[i];
      l.sprite.visible = i < active;
      if (!l.sprite.visible) continue;
      let age = clock - l.bornAt;
      if (age >= l.life) {
        spawn(l, clock + range(Math.random, LIGHTS.gap));
        age = clock - l.bornAt;
      }
      if (age < 0) {
        l.sprite.alpha = 0;
        continue;
      }
      l.sprite.position.set(l.nx * width + l.vx * age, l.ny * height + l.vy * age);
      // 淡入 → 保持不变 → 淡出，没有周期性明暗变化
      l.sprite.alpha = l.peak * smoothstep(0, l.fadeIn, age) * smoothstep(l.life, l.life - l.fadeOut, age);
    }
  }

  return {
    container,
    resize(w, h) {
      width = w;
      height = h;
      recount();
    },
    setOccluder(next) {
      occluder = next;
      recount();
      for (const l of lights) place(l); // 已经亮着的光点保持当前的淡入淡出进度，只换位置
    },
    update,
    get active() {
      return active;
    },
    destroy() {
      container.destroy({ children: true });
      for (const t of Object.values(textures)) t.destroy(true);
      for (const { texture } of barTextures) texture.destroy(true);
    },
  };
}
