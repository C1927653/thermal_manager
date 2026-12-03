#!/bin/sh
# 打包脚本 —— 只把「设备端运行需要的文件」放进 zip。
#
# 为什么用白名单而不是黑名单：
# 早前用 `zip -r` 全打包，把 docs/、src/、build.sh、.git 全塞进去了，
# 包从 300KB 涨到 800KB+，安装时还要多解压几百个无用文件。
# 更糟的是 src/ 里有 thermalcrypt 源码和密钥，随模块发出去等于泄密。
#
# 白名单 = 明确列出每个要发的东西，新增文件时必须手动加一行，
# 漏了会立刻在设备上暴露成「文件不存在」，而不是悄悄混进包里。
set -e

cd "$(dirname "$0")"

MODID=thermal_manager
OUT=/tmp/${MODID}.zip
VERSION=$(sed -n 's/^version=//p' module.prop)
CODE=$(sed -n 's/^versionCode=//p' module.prop)

echo "== pack $MODID $VERSION ($CODE) =="

# ---- 白名单：模块根级文件 ----
ROOT_FILES="module.prop service.sh customize.sh uninstall.sh action.sh"

# ---- 白名单：目录 ----
DIRS="bin tools webroot config data"

# 完整性预检：任何一个缺失直接中止，不打半残包
miss=0
for f in $ROOT_FILES; do
  [ -f "$f" ] || { echo "MISSING file: $f"; miss=$((miss + 1)); }
done
for d in $DIRS; do
  [ -d "$d" ] || { echo "MISSING dir : $d"; miss=$((miss + 1)); }
done
[ -f bin/thermalcrypt ]   || { echo "MISSING bin/thermalcrypt"; miss=$((miss + 1)); }
[ -f tools/thermalctl.sh ] || { echo "MISSING tools/thermalctl.sh"; miss=$((miss + 1)); }
[ -f webroot/index.html ]  || { echo "MISSING webroot/index.html"; miss=$((miss + 1)); }
[ -f data/odm-map.txt ]    || { echo "MISSING data/odm-map.txt"; miss=$((miss + 1)); }
[ -f tools/scenariod.sh ]  || { echo "MISSING tools/scenariod.sh"; miss=$((miss + 1)); }
nconf=$(ls config/*.conf 2>/dev/null | wc -l)
[ "$nconf" -gt 0 ] || { echo "MISSING config/*.conf"; miss=$((miss + 1)); }
[ "$miss" -eq 0 ] || { echo "ABORT: $miss missing item(s)"; exit 1; }

rm -f "$OUT"
zip -q -9 "$OUT" $ROOT_FILES
zip -q -9 -r "$OUT" $DIRS

# ---- 校验：包内必须正好是白名单内容 ----
echo "-- contents --"
unzip -l "$OUT" | awk 'NR>3 && $4!="" {print $4}' | grep -v '/$' | sort > /tmp/.pack_actual
n=$(wc -l < /tmp/.pack_actual)
echo "files in zip: $n  (conf: $nconf)"

# 反查：不该出现的路径
bad=$(grep -E '^(docs|src|\.git|build\.sh|pack\.sh|README)' /tmp/.pack_actual || true)
if [ -n "$bad" ]; then
  echo "WARN: unexpected entries in zip:"
  echo "$bad"
else
  echo "whitelist check: OK"
fi

SIZE=$(wc -c < "$OUT")
MD5=$(md5sum "$OUT" | cut -d' ' -f1)
echo "size: $SIZE bytes"
echo "md5 : $MD5"
echo "$MD5  $OUT  $SIZE bytes" > /tmp/${MODID}.zip.md5
echo "done -> $OUT"
