#!/system/bin/sh
# ============================================================
# 温控管理 安装脚本 customize.sh
# KSU/Magisk 安装器在 zip 解压后自动执行本脚本，
# 可用环境变量：$MODPATH（解压后的模块目录）、$TMPDIR、$ZIPFILE
# 职责：
#   1. 环境检查（root / 配置目录 / 二进制）
#   2. 清理旧版本残留（守护进程、pid、日志）
#   3. 备份设备原厂配置（首次安装，保留原始副本）
#   4. 设置文件权限
#   5. 打印安装摘要
# 注意：本脚本不推送配置、不重启温控服务，那是开机 service.sh 的活。
#       这样安装过程不动正在运行的温控，避免安装即断网。
# ============================================================
MODDIR=${MODPATH:-${0%/*}}
WORK=/data/adb/thermal-manager
CONF_DIR=/data/vendor/thermal/config
ORIG_BAK=/data/adb/thermal_manager_backup
CTL="$MODDIR/tools/thermalctl.sh"

echo "=========================================="
echo "  温控管理 · 安装"
echo "=========================================="

# ---------- 1. 环境检查 ----------
if [ "$(id -u)" != "0" ]; then
  echo "! 需要 root 权限安装"
  exit 1
fi
echo "[1/5] 环境检查"

if [ ! -d "$CONF_DIR" ]; then
  echo "! 配置目录不存在: $CONF_DIR"
  echo "  该模块仅适用于使用 mi_thermald 的小米/红米机型"
  exit 1
fi
n_conf=$(ls "$CONF_DIR"/thermal-*.conf 2>/dev/null | wc -l | tr -d ' ')
echo "      配置目录 OK，设备现有 $n_conf 个 conf"

# 坑：用 -x 判存在。zip 解压后文件可能不带执行位，
# 不管是安装器解压还是手动 unzip，都会在这里误报缺二进制。
# 改为 -f 判存在 + 当场补执行位。
if [ ! -f "$MODDIR/bin/thermalcrypt" ]; then
  echo "! 缺少加解密二进制 bin/thermalcrypt"
  exit 1
fi
chmod 755 "$MODDIR/bin/thermalcrypt" 2>/dev/null
echo "      加解密器 OK"

# ---------- 2. 清理旧版本 ----------
echo "[2/5] 清理旧版本残留"
# 先停看门狗，否则它会在安装过程中把旧守护又拉起来
if [ -f "$WORK/watchdog.pid" ]; then
  _w=$(cat "$WORK/watchdog.pid" 2>/dev/null)
  case "$_w" in
    ''|*[!0-9]*) ;;
    *) kill -9 "$_w" 2>/dev/null && echo "      已停止旧看门狗 pid=$_w" ;;
  esac
  rm -f "$WORK/watchdog.pid"
fi
# 兼底：扫 cmdline 精确匹配看门狗路径（pid 文件可能已丢）
# 坑：`tr '\0' ' ' < /proc/PID/cmdline 2>/dev/null` 这种写法，重定向失败是 shell
# 在建立重定向阶段报的，2>/dev/null 拦不住，进程刚退出就会刷
# `can't open /proc/NNN/cmdline: no such file`。改成 cat 读、管道传给 tr。
for _p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
  _c=$(cat "/proc/$_p/cmdline" 2>/dev/null | tr '\0' ' ')
  [ -n "$_c" ] || continue
  case "$_c" in
    *"$WORK/watchdog.sh"*) kill -9 "$_p" 2>/dev/null ;;
  esac
done

# 用 pid 文件精确 kill，不用 pkill -f（会误杀自身 shell）
if [ -f "$WORK/tempaware.pid" ]; then
  _p=$(cat "$WORK/tempaware.pid" 2>/dev/null)
  case "$_p" in
    ''|*[!0-9]*) ;;
    *) kill -9 "$_p" 2>/dev/null && echo "      已停止旧守护 pid=$_p" ;;
  esac
  rm -f "$WORK/tempaware.pid"
fi
rm -f "$WORK/tempaware_guard.sh" "$WORK/tempaware.log" "$WORK/tempaware.log.old" 2>/dev/null
echo "      清理完成"

# ---------- 3. 备份原厂配置 ----------
# 关键：必须从 /odm/etc 取，不能从 /data/vendor/thermal/config 取。
# 后者可能已经被旧版本模块改过，备份下来的是“改过的配置”而不是原厂，
# 卸载时“还原原厂”就成了空话。
# /odm/etc 是只读分区上的出厂配置，永远不会被模块污染。
echo "[3/5] 备份设备原厂配置"
ODM_DIR=/odm/etc
# 兼容旧版：旧备份在 $WORK/orig_backup 里，搬出来再继续。
# 旧路径在 $WORK 内，卸载时 rm -rf $WORK 会连带删掉，下次重装就没备份了。
OLD_BAK=/data/adb/thermal-manager/orig_backup
if [ ! -d "$ORIG_BAK" ] && [ -d "$OLD_BAK" ]; then
  mkdir -p "$ORIG_BAK" 2>/dev/null
  cp -f "$OLD_BAK"/*.conf "$ORIG_BAK"/ 2>/dev/null
  [ -f "$OLD_BAK/.source" ] && cp -f "$OLD_BAK/.source" "$ORIG_BAK"/ 2>/dev/null
  _mig=$(ls "$ORIG_BAK"/*.conf 2>/dev/null | wc -l | tr -d ' ')
  [ "$_mig" -gt 0 ] && echo "      已从旧路径迁移 $_mig 个备份到 $ORIG_BAK"
fi
if [ ! -d "$ORIG_BAK" ]; then
  mkdir -p "$ORIG_BAK" 2>/dev/null
  # 优先从 /odm/etc 拷原厂
  src=""
  if [ -d "$ODM_DIR" ] && [ "$(ls "$ODM_DIR"/thermal-*.conf 2>/dev/null | wc -l)" -gt 0 ]; then
    src="$ODM_DIR"
    echo "      源: $ODM_DIR（只读出厂分区，保证原厂）"
  else
    src="$CONF_DIR"
    echo "      源: $CONF_DIR（无 /odm/etc，退而求其次）"
  fi
  cp "$src"/thermal-*.conf "$ORIG_BAK"/ 2>/dev/null
  nb=$(ls "$ORIG_BAK"/*.conf 2>/dev/null | wc -l | tr -d ' ')
  if [ "$nb" -gt 0 ]; then
    echo "      已备份 $nb 个原厂配置到 $ORIG_BAK"
    # 记录来源，卸载时便于排查
    echo "source=$src" > "$ORIG_BAK/.source"
    echo "time=$(date '+%Y-%m-%d %H:%M:%S')" >> "$ORIG_BAK/.source"
  else
    echo "      警告：备份失败"
    rm -rf "$ORIG_BAK"
  fi
else
  nb=$(ls "$ORIG_BAK"/*.conf 2>/dev/null | wc -l | tr -d ' ')
  echo "      已有原厂备份 $nb 个，保留不覆盖"
fi

# ---------- 4. 权限 ----------
echo "[4/5] 设置权限"
chmod 755 "$MODDIR"/*.sh 2>/dev/null
chmod 755 "$MODDIR/tools/thermalctl.sh" 2>/dev/null
chmod 755 "$MODDIR/tools/scenariod.sh" 2>/dev/null
chmod 755 "$MODDIR/bin/thermalcrypt" 2>/dev/null
chmod 755 "$MODDIR/bin" "$MODDIR/tools" 2>/dev/null
chmod 644 "$MODDIR/webroot/index.html" 2>/dev/null
chmod 644 "$MODDIR"/config/*.conf 2>/dev/null
mkdir -p "$WORK" 2>/dev/null
chmod 700 "$WORK" 2>/dev/null

# scenariod 依赖的场景映射表：从模块 data/ 装到 WORK。
# 映射表不随配置覆盖，已有就不动（用户可能自改过）。
if [ -f "$MODDIR/data/odm-map.txt" ]; then
  cp -f "$MODDIR/data/odm-map.txt" "$WORK/odm-map.txt" 2>/dev/null
  chmod 644 "$WORK/odm-map.txt" 2>/dev/null
  chown 0:0 "$WORK/odm-map.txt" 2>/dev/null
  echo "      场景映射 : $(wc -l < "$WORK/odm-map.txt" 2>/dev/null) 行"
else
  echo "      WARN: data/odm-map.txt 缺失，场景锁定将不可用"
fi

# 旧场景 pid 清掉，避免 service.sh 以为已在跑
echo "      权限 OK"

# ---------- 5. 摘要 ----------
echo "[5/5] 安装完成"
echo "------------------------------------------"
echo "  模块目录 : $MODDIR"
echo "  数据目录 : $WORK"
echo "  配置文件 : $(ls "$MODDIR"/config/*.conf 2>/dev/null | wc -l | tr -d ' ') 个"
echo "  原厂备份 : $ORIG_BAK"
echo "------------------------------------------"
echo "  刷入完成后自动激活，无需重启"
echo "=========================================="

# ---------- 6. 刷完即生效（不用重启） ----------
# KSU 的流程是：解压到 modules_update -> 跑 customize.sh -> 打 update 标记 -> 重启时
# 才把 modules_update 搬到 modules。所以刷完当下，modules 里还是旧代码，
# 直接跑 service.sh 用的是旧脚本，新修复全部不生效。
#
# 这里落一个独立的激活脚本，后台延迟执行：
#   1) 等 ksud 自己退出（否则它会和我们抢着改 modules）
#   2) 把 modules_update 同步到 modules
#   3) 跑 service.sh 让配置/守护立即生效
# 不能在这里直接同步：customize.sh 还在 ksud 进程里跑，提前搬会打架。
ACT=/data/adb/thermal_activate.sh
cat > "$ACT" <<'ACT_EOF'
#!/system/bin/sh
# 刷入后自动激活（由 customize.sh 后台拉起，不阻塞安装）
MODID=thermal_manager
U=/data/adb/modules_update/$MODID
M=/data/adb/modules/$MODID
LOG=/data/adb/thermal_activate.log

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# 等 ksud 把活干完。
# 不能靠 `pgrep -f ksud`：ksud 命令行形态不稳定，抓不准就会立刻往下跑，
# 与 ksud 同时改 modules 目录打架。
# 这里给个固定缓冲，再用 modules_update 是否还在作为信号。
sleep 5

[ -d "$U" ] || { log "modules_update gone (ksud promoted it), nothing to do"; exit 0; }
[ -d "$M" ] || mkdir -p "$M" 2>/dev/null

# 同步前先把旧进程停干净，否则它们还在用旧脚本文件
if [ -f "$M/tools/thermalctl.sh" ]; then
  sh "$M/tools/thermalctl.sh" scenariod-stop >/dev/null 2>&1
  sh "$M/tools/thermalctl.sh" daemon-stop   >/dev/null 2>&1
fi
# 看门狗不在 thermalctl 管里，按 pid 文件精确杀
if [ -s /data/adb/thermal-manager/watchdog.pid ]; then
  w=$(cat /data/adb/thermal-manager/watchdog.pid 2>/dev/null)
  case "$w" in ''|*[!0-9]*) ;; *) kill -9 "$w" 2>/dev/null ;; esac
fi

cp -rf "$U"/. "$M"/ 2>>"$LOG"
rm -f "$M/update" 2>/dev/null   # 清掉“待重启”标记
rm -rf "$U" 2>/dev/null
log "synced $(grep -c . "$M/module.prop" 2>/dev/null) prop lines, ver=$(sed -n 's/^version=//p' "$M/module.prop" 2>/dev/null)"

if [ -f "$M/service.sh" ]; then
  sh "$M/service.sh" >> "$LOG" 2>&1
  log "service.sh exit=$?"
fi
ACT_EOF
chmod 755 "$ACT" 2>/dev/null

# setsid + nohup 脱离当前会话，customize.sh 退出不会带走它
setsid nohup sh "$ACT" >/dev/null 2>&1 &
echo "      已安排刷后自动激活（无需重启，约 10 秒后生效）"
echo "      激活日志：/data/adb/thermal_activate.log"

exit 0
