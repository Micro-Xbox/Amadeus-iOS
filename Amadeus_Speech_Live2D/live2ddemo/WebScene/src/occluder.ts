// ===== 角色轮廓 =====
// 角色画在背景前面，会挡住一部分背景。手机竖屏上她占满画面宽度，被挡住的光点、亮斑和数字就白白浪费了，
// 所以背景需要知道角色挡在哪里，把装饰放在看得见的地方。
// 轮廓是一张粗网格（每格若干 CSS 像素），由角色模块实际渲染得到。长度单位为 CSS 像素。
export interface Occluder {
  cell: number;
  cols: number;
  rows: number;
  /** 1 = 被角色遮住（已向外扩了一圈，留出动作和头发摆动的余量）。 */
  data: Uint8Array;
}

/** 没有轮廓时一律视为没被遮住。画面之外也不算被遮住。 */
export function isCovered(o: Occluder | undefined, x: number, y: number): boolean {
  if (!o) return false;
  const cx = Math.floor(x / o.cell);
  const cy = Math.floor(y / o.cell);
  if (cx < 0 || cy < 0 || cx >= o.cols || cy >= o.rows) return false;
  return o.data[cy * o.cols + cx] === 1;
}

/** 矩形范围内被遮住的面积（按格子累计）。 */
export function coveredArea(o: Occluder | undefined, x: number, y: number, w: number, h: number): number {
  if (!o) return 0;
  const c0 = Math.max(0, Math.floor(x / o.cell));
  const c1 = Math.min(o.cols - 1, Math.floor((x + w) / o.cell));
  const r0 = Math.max(0, Math.floor(y / o.cell));
  const r1 = Math.min(o.rows - 1, Math.floor((y + h) / o.cell));
  let cells = 0;
  for (let r = r0; r <= r1; r++) for (let c = c0; c <= c1; c++) cells += o.data[r * o.cols + c];
  return cells * o.cell * o.cell;
}

/** 整个画面里没被遮住的面积。 */
export function visibleArea(o: Occluder | undefined, width: number, height: number): number {
  return Math.max(0, width * height - coveredArea(o, 0, 0, width, height));
}
