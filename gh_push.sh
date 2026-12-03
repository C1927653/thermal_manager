#!/bin/bash
# 用 gh api 把工作区文件全量推到一个 GitHub 仓库（不用 git 命令）。
#
# 两个坑：
#   1. Contents API 一次只能写一个文件，必须循环 PUT。
#   2. bin/thermalcrypt 有 556KB，base64 后 741KB，直接 `-f content=$b64`
#      会撞上命令行参数长度上限（Argument list too long）。
#      所以大于 100KB 的文件改走 python 生成 JSON，用 --input 传。
set -u
REPO="C1927653/thermal_manager"
BRANCH="main"
SRC="/root/W3/U1/A4/thermal_manager"

cd "$SRC" || exit 1

# 排除本地产物与临时文件。
# 注意：只排根目录的 odm-map.txt，data/odm-map.txt 是模块要用的，必须传。
FILES=$(find . -type f \
  -not -path './.git/*' \
  -not -name '*.dec.conf' \
  -not -name 'decrypt_now.txt' \
  -not -path './odm-map.txt' \
  | sed 's|^\./||' | sort)

ok=0; fail=0; failed_list=""

put_file() {
  f=$1
  sha=$(gh api "repos/$REPO/contents/$f?ref=$BRANCH" --jq '.sha' 2>/dev/null)
  size=$(wc -c < "$f")
  msg="update $f"; [ -z "$sha" ] && msg="add $f"

  if [ "$size" -gt 102400 ]; then
    # 大文件走 JSON 文件，避免参数过长
    python3 - "$f" "$msg" "$sha" "$BRANCH" <<'PY'
import base64, json, sys
f, msg, sha, branch = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"message": msg, "content": base64.b64encode(open(f,'rb').read()).decode(), "branch": branch}
if sha: d["sha"] = sha
json.dump(d, open('/tmp/.ghput.json','w'))
PY
    gh api "repos/$REPO/contents/$f" -X PUT --input /tmp/.ghput.json >/dev/null 2>&1
  else
    b64=$(base64 -w0 "$f")
    if [ -n "$sha" ]; then
      gh api "repos/$REPO/contents/$f" -X PUT -f "message=$msg" -f "content=$b64" -f "sha=$sha" -f "branch=$BRANCH" >/dev/null 2>&1
    else
      gh api "repos/$REPO/contents/$f" -X PUT -f "message=$msg" -f "content=$b64" -f "branch=$BRANCH" >/dev/null 2>&1
    fi
  fi
}

for f in $FILES; do
  if put_file "$f"; then
    ok=$((ok+1)); echo "OK   $f"
  else
    fail=$((fail+1)); failed_list="$failed_list $f"; echo "FAIL $f"
  fi
done

rm -f /tmp/.ghput.json
echo "-----------------------------------"
echo "ok=$ok fail=$fail"
[ -n "$failed_list" ] && echo "failed:$failed_list"
exit 0
