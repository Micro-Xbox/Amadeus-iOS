import { BaseTexture, MIPMAP_MODES } from 'pixi.js';

export const TAU = Math.PI * 2;

/** 参考图取色：亮青色（大圆点、条形光头部）与蓝色（小圆点、星点、条形光尾部）。 */
export type RGB = readonly [number, number, number];
export const CYAN: RGB = [149, 238, 247];
export const BLUE: RGB = [66, 100, 170];

export const lerp = (a: number, b: number, t: number) => a + (b - a) * t;
export const clamp = (v: number, lo: number, hi: number) => Math.min(hi, Math.max(lo, v));
export const fract = (x: number) => x - Math.floor(x);
/** 平滑阶梯；edge0 > edge1 时为下降沿。 */
export const smoothstep = (e0: number, e1: number, x: number) => {
  const t = clamp((x - e0) / (e1 - e0), 0, 1);
  return t * t * (3 - 2 * t);
};
export const mixColor = (a: RGB, b: RGB, t: number): RGB => [lerp(a[0], b[0], t), lerp(a[1], b[1], t), lerp(a[2], b[2], t)];
export const rgba = ([r, g, b]: RGB, a: number) => `rgba(${Math.round(r)},${Math.round(g)},${Math.round(b)},${a})`;

export type Rng = () => number;
export function mulberry32(seed: number): Rng {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), a | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
export const range = (rng: Rng, [lo, hi]: readonly number[]) => lerp(lo, hi, rng());

/** 两个整数的哈希，用在每帧都要调用的地方（不分配闭包）。 */
export function hashInt(a: number, b: number): number {
  let h = Math.imul(a ^ 0x9e3779b9, 0x85ebca6b) ^ Math.imul(b + 0x7f4a7c15, 0xc2b2ae35);
  h ^= h >>> 15;
  h = Math.imul(h, 0x2c1b3c6d);
  h ^= h >>> 12;
  return h >>> 0;
}

/** 离屏画布只用来生成素材；坐标按 CSS 像素书写，内部按 resolution 放大。 */
export function makeCanvas(width: number, height: number, resolution: number) {
  const canvas = document.createElement('canvas');
  canvas.width = Math.ceil(width * resolution);
  canvas.height = Math.ceil(height * resolution);
  const ctx = canvas.getContext('2d')!;
  ctx.scale(resolution, resolution);
  return { canvas, ctx };
}

export function toBaseTexture(canvas: HTMLCanvasElement, resolution: number) {
  return new BaseTexture(canvas, { resolution, mipmap: MIPMAP_MODES.OFF });
}
