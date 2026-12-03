#!/system/bin/sh
# action.sh - 模块操作按钮：直接打开本模块的 WebUI
#
# KernelSU / SukiSU 在模块详情页提供「执行」按钮，点击后以 root 执行本脚本。
#
# 旧做法（SECRET_CODE 广播）只会拉起管理器主界面，不会跳到本模块 WebUI。
# 正确做法是用管理器的深链协议：
#
#   ksu://webui?id=<模块ID>&token=<intentToken>
#
# 其中 token 必须与管理器 settings.xml 里的 intent_token 完全一致，
# 否则 IntentDispatcher.parseValidatedDeepLink 会直接返回 null 并忽略。
#
# 该 token 由管理器首次运行时随机生成（32 字节 hex），
# 存放在 /data/data/<管理器包名>/shared_prefs/settings.xml。

MODULE_ID="thermal_manager"

# ---- 定位管理器包名 ----
# SukiSU Ultra / KernelSU / APatch 的包名各不相同，按优先级探测
detect_pkg() {
  for p in com.sukisu.nova me.weishu.kernelsu com.rifsxd.ksunext com.apatch.apatch; do
    if [ -d "/data/data/$p" ]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

PKG=$(detect_pkg)
if [ -z "$PKG" ]; then
  echo "未找到管理器（KernelSU / SukiSU / APatch）"
  exit 1
fi

# ---- 读取 intent_token ----
PREFS="/data/data/$PKG/shared_prefs/settings.xml"
TOKEN=""
if [ -r "$PREFS" ]; then
  TOKEN=$(grep -o 'name="intent_token">[0-9a-fA-F]*' "$PREFS" 2>/dev/null | sed 's/.*>//')
fi

if [ -z "$TOKEN" ]; then
  echo "读取 intent_token 失败：$PREFS"
  echo "请先手动打开一次管理器，让它生成 token。"
  exit 1
fi

# ---- 拉起 WebUI ----
am start -a android.intent.action.VIEW \
  -d "ksu://webui?id=$MODULE_ID&token=$TOKEN" \
  >/dev/null 2>&1

if [ $? -eq 0 ]; then
  echo "已打开 $MODULE_ID 的 WebUI"
else
  echo "启动失败，尝试直接打开管理器"
  monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
fi
