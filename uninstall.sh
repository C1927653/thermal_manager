#!/system/bin/sh
# ============================================================
# 温控管理 卸载脚本（KSU/Magisk 卸载时执行，模块目录即将被删）
# 职责：
#   1. 停守护进程
#   2. 解锁全部配置（否则残留 chattr +i，原厂温控无法接管）
#   3. 还原原厂配置
#   4. 清理数据目录
# 顺序不能变：先停守护 → 再解锁 → 再还原 → 最后清理。
# 若先删数据目录，pid 文件没了就杀不掉守护，守护会继续改写 temp_aware。
# ============================================================
MODDIR=${0%/*}
WORK=/data/adb/thermal-manager
CONF_DIR=/data/vendor/thermal/config
ORIG_BAK=/data/adb/thermal_manager_backup
CTL="$MODDIR/tools/thermalctl.sh"

echo "=========================================="
echo "  温控管理 · 卸载"
echo "=========================================="

# ---------- 1. 停守护 ----------
echo "[1/4] 停止守护进程"

# 先停 scenariod：它会周期性写 sconfig，必须先死，
# 否则下面改配置时它会持续干预。
if [ -f "$CTL" ]; then
  sh "$CTL" scenariod-stop >/dev/null 2>&1
fi
# 兜底：pid 文件 + cmdline 双路杀
if [ -f "$WORK/scenario.pid" ]; then
  _s=$(cat "$WORK/scenario.pid" 2>/dev/null)
  case "$_s" in
    ''|*[!0-9]*) ;;
    *) kill -9 "$_s" 2>/dev/null && echo "      已停止场景守护 pid=$_s" ;;
  esac
  rm -f "$WORK/scenario.pid"
fi
for _p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
  _c=$(cat "/proc/$_p/cmdline" 2>/dev/null | tr '\0' ' ')
  [ -n "$_c" ] || continue
  case "$_c" in
    *"scenariod.sh"*) kill -9 "$_p" 2>/dev/null ;;
  esac
done

# 先停看门狗，否则它会在 uninstall 中途把守护又拉起来。
# 看门狗 pid 由它自己写（setsid 会 fork，启动方拿不到）。
if [ -f "$WORK/watchdog.pid" ]; then
  _w=$(cat "$WORK/watchdog.pid" 2>/dev/null)
  case "$_w" in
    ''|*[!0-9]*) ;;
    *) kill -9 "$_w" 2>/dev/null && echo "      已停止看门狗 pid=$_w" ;;
  esac
  rm -f "$WORK/watchdog.pid"
fi
# 兜底：扫 cmdline 精确匹配看门狗路径
for _p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
  _c=$(cat "/proc/$_p/cmdline" 2>/dev/null | tr '\0' ' ')
  [ -n "$_c" ] || continue
  case "$_c" in
    *"$WORK/watchdog.sh"*) kill -9 "$_p" 2>/dev/null ;;
  esac
done

# 优先用 thermalctl 自带的 stop（它按 pid 文件精确 kill）
if [ -f "$CTL" ]; then
  sh "$CTL" daemon-stop 2>/dev/null
fi
# 兜底：pid 文件直接 kill
if [ -f "$WORK/tempaware.pid" ]; then
  _p=$(cat "$WORK/tempaware.pid" 2>/dev/null)
  case "$_p" in
    ''|*[!0-9]*) ;;
    *) kill -9 "$_p" 2>/dev/null && echo "      已停止守护 pid=$_p" ;;
  esac
fi
# 再兜底：精确匹配脚本路径，不用 pkill -f tempaware_guard
# （pkill -f 会连自己这条 su shell 一起匹配杀掉）
for _p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
  _c=$(cat "/proc/$_p/cmdline" 2>/dev/null | tr '\0' ' ')
  [ -n "$_c" ] || continue
  case "$_c" in
    *"$WORK/tempaware_guard.sh"*) kill -9 "$_p" 2>/dev/null ;;
    *"$WORK/watchdog.sh"*) kill -9 "$_p" 2>/dev/null ;;
  esac
done
echo "      守护已停止"

# ---------- 2. 解锁全部配置 ----------
echo "[2/4] 解锁配置"
nu=0
for f in "$CONF_DIR"/*.conf; do
  [ -f "$f" ] || continue
  chattr -i "$f" 2>/dev/null && nu=$((nu + 1))
done
chattr -i "$CONF_DIR" 2>/dev/null
echo "      已解锁 $nu 个文件"

# ---------- 3. 还原原厂配置 ----------
# 为什么不再“删掉覆盖层让系统回落”：
#   早期实现是「无备份就把 /data/vendor/thermal/config 里的 conf 全删了」。
#   实际踩到：卸载被中断过一次，第二次跑时 orig_backup 已随 $WORK 被删，
#   于是走删除分支，把 42 个原厂 conf 删成 0 个，设备温控直接失去覆盖层。
#   现在改成：备份缺失就从 /odm/etc（只读出厂分区）直接拉，永远不删。
echo "[3/4] 还原原厂配置"

restore_from() {
  _src=$1
  _n=0
  for f in "$_src"/thermal-*.conf; do
    [ -f "$f" ] || continue
    name=$(basename "$f")
    tgt="$CONF_DIR/$name"
    chattr -i "$tgt" 2>/dev/null
    cp -f "$f" "$tgt" 2>/dev/null || continue
    chown root:system "$tgt" 2>/dev/null
    chmod 0644 "$tgt" 2>/dev/null
    chcon u:object_r:thermal_data_file:s0 "$tgt" 2>/dev/null
    _n=$((_n + 1))
  done
  echo "$_n"
}

n_bak=0
[ -d "$ORIG_BAK" ] && n_bak=$(ls "$ORIG_BAK"/*.conf 2>/dev/null | wc -l | tr -d ' ')
n_odm=0
[ -d /odm/etc ] && n_odm=$(ls /odm/etc/thermal-*.conf 2>/dev/null | wc -l | tr -d ' ')

if [ "$n_bak" -gt 0 ]; then
  [ -f "$ORIG_BAK/.source" ] && grep '^source=' "$ORIG_BAK/.source" | sed 's/^/      /'
  nr=$(restore_from "$ORIG_BAK")
  echo "      已从备份还原 $nr 个原厂配置"
  # 备份比 /odm 少时（例如旧版本只备份了部分），用 /odm 补齐，避免缺口
  if [ "$n_odm" -gt "$nr" ]; then
    nf=$(restore_from /odm/etc)
    echo "      已从 /odm/etc 补齐（共 $nf 个）"
  fi
elif [ "$n_odm" -gt 0 ]; then
  nr=$(restore_from /odm/etc)
  echo "      无备份，直接从 /odm/etc 还原 $nr 个原厂配置"
else
  # 两边都拿不到原厂文件：只解锁，不删任何东西。
  # 删了就是彻底失温控，比留着改过的配置危险得多。
  echo "      警告：备份与 /odm/etc 均不可用，仅解锁，不删除任何文件"
fi

chcon u:object_r:thermal_data_file:s0 "$CONF_DIR" 2>/dev/null
# 重新上锁，保持与系统原状一致
for f in "$CONF_DIR"/*.conf; do
  [ -f "$f" ] || continue
  chattr +i "$f" 2>/dev/null
done
echo "      当前覆盖层：$(ls "$CONF_DIR"/*.conf 2>/dev/null | wc -l | tr -d ' ') 个 conf"

# 重启温控让原厂配置接管
stop mi_thermald 2>/dev/null
sleep 1
start mi_thermald 2>/dev/null
echo "      已重启 mi_thermald"

# ---------- 4. 清理 ----------
# 注意顺序：备份目录在 $WORK 之外，这里删 $WORK 不会带走它。
# 备份留着，下次重装可复用；用户想彻底清可以手动删 $ORIG_BAK。
echo "[4/4] 清理数据目录"
rm -f /data/adb/thermal-manager.log
rm -rf "$WORK"
echo "      清理完成（原厂备份保留在 $ORIG_BAK）"
echo "=========================================="
echo "  卸载完成。如需彻底移除，重启即可。"
echo "=========================================="
exit 0
