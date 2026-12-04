#!/bin/sh
set -eu

web_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repo_root=$(CDPATH= cd -- "$web_dir/../../.." && pwd)
dest_dir="$repo_root/src/ios/Resources/WebResources"

if [ ! -d "$web_dir/node_modules" ]; then
  echo "请先在 WebScene 运行 npm ci。" >&2
  exit 1
fi

cd "$web_dir"
npm run build

mkdir -p "$dest_dir"
# Sync ONLY the bare procedural WebScene shell (exclude proprietary local/ Live2D assets & Cubism Core).
rsync -a --delete --exclude '/local' --exclude '/local/**' "$web_dir/dist/" "$dest_dir/"

if find "$dest_dir" \( -name 'live2dcubismcore.min.js' -o -name '*.moc3' -o -path '*/local*' \) | grep -q .; then
  echo "错误：裸背景输出中检测到外部 Live2D 资产，已中止！" >&2
  exit 1
fi

echo "裸背景 WebResources 已同步至 ${dest_dir}（不含 local/、Cubism Core 或 .moc3）。"
