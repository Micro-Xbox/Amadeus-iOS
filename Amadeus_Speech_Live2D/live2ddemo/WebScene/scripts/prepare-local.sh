#!/bin/sh
# 把本机的角色素材（和 Cubism Core）复制到被 git 忽略的 public/local/，供开发和构建使用。
# 用法: scripts/prepare-local.sh <模型目录> [live2dcubismcore.min.js 的路径]
# 说明: LOCAL-ASSETS.md
set -eu

if [ $# -lt 1 ] || [ ! -d "$1" ]; then
  echo "用法: $0 <模型目录> [live2dcubismcore.min.js 的路径]" >&2
  exit 1
fi

root=$(cd "$(dirname "$0")/.." && pwd)
dest="$root/public/local"
mkdir -p "$dest/model"

# 保持文件名、大小写和相对路径不变
rsync -a --delete "$1"/ "$dest/model/"

if [ $# -ge 2 ]; then
  [ -f "$2" ] || { echo "找不到 Cubism Core: $2" >&2; exit 1; }
  cp "$2" "$dest/live2dcubismcore.min.js"
fi

# 修正动作文件里声明过小的 Meta.TotalSegmentCount（只改 public/local 里的副本，不动原目录）。
# 插件按这个数字预先分配线段数组，声明比实际少就会在解析时抛错，那个动作无法播放。
# 当前模型的 random2.motion3.json 声明为 1，实际有 180 段。
node - "$dest/model" <<'JS'
const fs = require('fs');
const path = require('path');
const dir = process.argv[2];
for (const name of fs.readdirSync(dir).filter((f) => f.endsWith('.motion3.json'))) {
  const file = path.join(dir, name);
  const json = JSON.parse(fs.readFileSync(file, 'utf8'));
  let actual = 0;
  for (const curve of json.Curves) {
    const s = curve.Segments;
    for (let i = 2; i < s.length; actual++) i += s[i] === 1 ? 7 : 3; // 贝塞尔段 7 个数，其余 3 个
  }
  if (json.Meta.TotalSegmentCount < actual) {
    console.log(`修正 ${name}: TotalSegmentCount ${json.Meta.TotalSegmentCount} → ${actual}`);
    json.Meta.TotalSegmentCount = actual;
    fs.writeFileSync(file, JSON.stringify(json));
  }
}
JS

# 核对 model3.json 引用的文件都在
node - "$dest/model" <<'JS'
const fs = require('fs');
const path = require('path');
const dir = process.argv[2];
const file = fs.readdirSync(dir).find((f) => f.endsWith('.model3.json'));
if (!file) { console.error('模型目录里没有 .model3.json'); process.exit(1); }
const ref = JSON.parse(fs.readFileSync(path.join(dir, file), 'utf8')).FileReferences;
const files = [ref.Moc, ref.Physics, ref.Pose, ref.DisplayInfo, ...(ref.Textures || []),
  ...(ref.Expressions || []).map((e) => e.File),
  ...Object.values(ref.Motions || {}).flat().map((m) => m.File)].filter(Boolean);
const missing = files.filter((f) => !fs.existsSync(path.join(dir, f)));
console.log(`${file}: 引用 ${files.length} 个文件，缺失 ${missing.length} 个`);
if (missing.length) { console.error(missing.join('\n')); process.exit(1); }
JS

[ -f "$dest/live2dcubismcore.min.js" ] && echo "Cubism Core: 已就位" || echo "Cubism Core: 尚未放置（见 LOCAL-ASSETS.md）"
