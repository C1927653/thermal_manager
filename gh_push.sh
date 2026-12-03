#!/bin/bash
# 用 gh api 把工作区文件全量推到一个 GitHub 仓库（不用 git 命令）。
# Contents API 一次只能写一个文件，所以这里循环 PUT。
set -u
REPO="C1927653/thermal_manager"
BRANCH="main"
SRC="/root/W3/U1/A4/thermal_manager"

cd "$SRC" || exit 1

# 要上传的文件：排除本地产物与临时文件
FILES=$(find . -type f \
  -not -path './.git/*' \
  -not -name '*.dec.conf' \
  -not -name 'decrypt_now.txt' \
  -not -name 'odm-map.txt' \
  | sed 's|^\./||' | sort)

ok=0; fail=0; failed_list=""

for f in $FILES; do
  # 取现有 sha（存在则更新，不存在则新建）
  sha=$(gh api "repos/$REPO/contents/$f?ref=$BRANCH" --jq '.sha' 2>/dev/null)
  b64=$(base64 -w0 "$f")
  if [ -n "$sha" ]; then
    args=(-X PUT -f "message=update $f" -f "content=$b64" -f "sha=$sha" -f "branch=$BRANCH")
  else
    args=(-X PUT -f "message=add $f" -f "content=$b64" -f "branch=$BRANCH")
  fi
  if gh api "repos/$REPO/contents/$f" "${args[@]}" >/dev/null 2>&1; then
    ok=$((ok+1)); echo "OK   $f"
  else
    fail=$((fail+1)); failed_list="$failed_list $f"; echo "FAIL $f"
  fi
done

echo "-----------------------------------"
echo "ok=$ok fail=$fail"
[ -n "$failed_list" ] && echo "failed:$failed_list"
