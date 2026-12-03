#!/system/bin/sh
# 温控修复模块 service.sh
#
# 坑：${0%/*} 在 $0 不带斜杠时（cd 到目录后 sh service.sh）返回的是
# "service.sh" 本身，导致 MODDIR 错、config 推送 0 个文件、CTL 找不到。
# KSU 正常会用绝对路径调用，但手动调试很容易踩。加个兜底。
case "$0" in
  */*) MODDIR=${0%/*} ;;
  *)   MODDIR=/data/adb/modules/thermal_manager ;;
esac
[ -d "$MODDIR/config" ] || MODDIR=/data/adb/modules/thermal_manager

LOG=/data/adb/thermal-manager.log
WORK=/data/adb/thermal-manager
CONF_DIR=/data/vendor/thermal/config
CTL="$MODDIR/tools/thermalctl.sh"
DAEMON_PID="$WORK/tempaware.pid"

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# 失败计数：关键步骤出问题必须让日志里留痕，不能默默跳过然后打 service done。
# 之前踩的坑：config 目录丢了、thermalctl.sh 丢了，日志里只有
# "config pushed: 0 files" 然后就 "service done"，看上去一切正常，
# 实际上 WiFi 修复和守护全没生效。
FAIL=0
fail() { log "ERROR: $*"; FAIL=$((FAIL + 1)); }

mkdir -p "$WORK" 2>/dev/null
log "service start"
log "MODDIR=$MODDIR"

for i in $(seq 1 60); do
  [ "$(getprop sys.boot_completed)" = "1" ] && break
  sleep 2
done
sleep 5

# ---------- 1. 推送配置 ----------
if [ ! -d "$MODDIR/config" ]; then
  fail "config dir missing: $MODDIR/config"
fi
if [ ! -d "$CONF_DIR" ]; then
  fail "conf target dir missing: $CONF_DIR"
fi
n=0
skip=0
for f in "$MODDIR"/config/*.conf; do
  [ -f "$f" ] || continue
  name=$(basename "$f")
  target="$CONF_DIR/$name"
  # 目标不存在说明该场景文件本机没有，跳过是正常的，但也记个数便于排障
  [ -f "$target" ] || { skip=$((skip + 1)); continue; }
  chattr -i "$target" 2>>"$LOG"
  cp "$f" "$target" 2>>"$LOG" || { fail "copy failed: $name"; continue; }
  chmod 0644 "$target" 2>>"$LOG"
  chown root:system "$target" 2>>"$LOG"
  chcon u:object_r:thermal_data_file:s0 "$target" 2>>"$LOG"
  chattr +i "$target" 2>>"$LOG"
  n=$((n + 1))
done
chcon u:object_r:thermal_data_file:s0 "$CONF_DIR" 2>>"$LOG"
log "config pushed: $n files (skipped $skip not present on device)"
# 一个都没推成功 = 覆盖层没建立，mi_thermald 会回落 /odm，
# WiFi 修复和充电放宽全部失效。这必须是硬错误。
[ "$n" -gt 0 ] || fail "config push wrote 0 files, overlay NOT established"

# ---------- 2. 重启温控服务 ----------
stop mi_thermald 2>>"$LOG"
sleep 1
start mi_thermald 2>>"$LOG"

# 本机型只有 mi_thermald，没有 thermal-engine（旧机型才有）。
# 直接 stop 会往日志里刷 "Unable to stop service" 噪音，先做存在性判断。
if service list 2>/dev/null | grep -q "thermal-engine"; then
  stop thermal-engine 2>>"$LOG"
  start thermal-engine 2>>"$LOG"
  log "restarted mi_thermald + thermal-engine"
else
  log "restarted mi_thermald (thermal-engine not present)"
fi

sleep 3

# ---------- 3. 启动 temp_aware 守护 ----------
# 平台在 charger_therm 高温时把 temp_aware 推到 9，
# 硬件层锁死 usb/input_current_limit，充电电流掉到 1.6~2A。
# 该节点重启复位且会被驱动内部 work 周期性改写，必须常驻守护。
#
# 坑：用 -x 判存在会踩坑。zip 解压后文件默认不带执行位，
# 一旦漏掉 chmod，守护静默不启动（日志里连一行都没有）。
# 改为 -f 判存在 + 补 chmod。
if [ -f "$CTL" ]; then
  chmod 755 "$CTL" 2>>"$LOG"
  sh "$CTL" daemon-start 2>>"$LOG"
  sleep 2
  _dp=$(cat "$DAEMON_PID" 2>/dev/null)
  if [ -n "$_dp" ] && [ -d "/proc/$_dp" ]; then
    log "tempaware daemon: started pid=$_dp"
  else
    fail "tempaware daemon did NOT start (pid file empty or process gone)"
  fi
else
  fail "missing $CTL — daemon cannot start"
fi

# ---------- 4. 自检 ----------
sleep 3
if [ -f "$CTL" ]; then
  v=$(sh "$CTL" verify 2>/dev/null | tail -1)
  if [ -n "$v" ]; then
    log "verify: $v"
  else
    fail "verify produced no output"
  fi
  iil=$(cat /sys/class/power_supply/usb/input_current_limit 2>/dev/null)
  ta=$(cat /sys/class/power_debug/temp_aware 2>/dev/null)
  log "input_current_limit=$iil temp_aware=$ta"
else
  fail "skip verify — $CTL missing"
fi

# ---------- 5. 启动看门狗 ----------
# 为什么需要：守护进程可能被系统回收（内存紧张、cgroup 清理、
# 或从 WebUI 启动时落在 app cgroup 里，页面关掉就整组回收）。
# 表现是日志停在某个时刻后无声无息，温度再低也不会自动放开。
# 看门狗每 2 分钟查一次，死了就拉起，logs 里留痕。
WATCHDOG="$WORK/watchdog.sh"
cat > "$WATCHDOG" <<'WD_EOF'
#!/system/bin/sh
WORK=/data/adb/thermal-manager
CTL=/data/adb/modules/thermal_manager/tools/thermalctl.sh
LOG=/data/adb/thermal-manager/watchdog.log
PIDFILE=$WORK/tempaware.pid
WDPID=$WORK/watchdog.pid
SCPID=$WORK/scenario.pid
NODE=/sys/class/thermal/thermal_message/sconfig
LOCKF=$WORK/scenario.lock

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# 读锁必须用 dd：ksu 域读 adb_data_file 时 cat/head 会被 SELinux 拒
read_lock() {
  [ -s "$LOCKF" ] || return 1
  v=$(dd if="$LOCKF" bs=1 count=32 2>/dev/null | tr -d ' \t\r\n\000')
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  echo "$v"
}

# 自己写 pid（不能用启动方的 $!：setsid 会 fork，$! 是 setsid 的 pid）
echo $$ > "$WDPID" 2>/dev/null

# 还必须迁出 app cgroup，否则从 WebUI 触发的场景会被整组回收
echo $$ > /dev/cpuctl/system/tasks 2>/dev/null
echo $$ > /dev/cpuset/system-background/tasks 2>/dev/null

log "watchdog start pid=$$"

alive_check() {
  [ -s "$PIDFILE" ] || return 1
  p=$(cat "$PIDFILE" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  [ -d "/proc/$p" ] || return 1
  cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ' | grep -q tempaware_guard || return 1
  return 0
}

# scenariod 存活检查：按 cmdline 精确匹配，不只看 pid 文件
scenariod_alive() {
  [ -s "$SCPID" ] || return 1
  p=$(cat "$SCPID" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  [ -d "/proc/$p" ] || return 1
  cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ' | grep -q scenariod || return 1
  return 0
}

while true; do
  sleep 120
  # 看门狗自身也要在 system cgroup（重启后可能丢）
  echo $$ > /dev/cpuctl/system/tasks 2>/dev/null

  if ! alive_check; then
    log "guard dead, restarting"
    sh "$CTL" daemon-start >> "$LOG" 2>&1
    # daemon-start 已迁 cgroup，这里只留痕
    if alive_check; then
      log "guard restarted pid=$(cat "$PIDFILE")"
    else
      log "guard restart FAILED"
    fi
  fi

  # scenariod 死了必须拉起来。
  # 以前只看 tempaware，scenariod 挂了锁就彻底失效、场景被系统随便改，
  # 而且没有任何告警——用户在 WebUI 里只看到 sconfig 乱跳。
  if ! scenariod_alive; then
    rm -f "$SCPID"
    if [ -n "$(read_lock 2>/dev/null)" ]; then
      log "scenariod dead, restarting"
      sh "$CTL" scenariod-start >> "$LOG" 2>&1
      if scenariod_alive; then
        log "scenariod restarted pid=$(cat "$SCPID")"
      else
        log "scenariod restart FAILED"
      fi
    fi
  fi

  # 锁值兜底：scenariod 在跑但 sconfig 被拉回 0（常见于 apply/重启 mi_thermald），
  # 它自己会在 10 秒内顶回去，这里只负责当它彻底失效时补一刀。
  w=$(read_lock 2>/dev/null)
  if [ -n "$w" ]; then
    c=$(cat "$NODE" 2>/dev/null)
    if [ "$c" != "$w" ]; then
      echo "$w" > "$NODE" 2>/dev/null
      sleep 1
      n=$(cat "$NODE" 2>/dev/null)
      log "scenario drift $c -> $n (want $w)"
    fi
  fi
done
WD_EOF
chmod 755 "$WATCHDOG"

# 先杀掉旧看门狗，避免重启反复启动多个
# 注意：watchdog.pid 由看门狗自己写（同 guard 的理由），
# 启动方无法用 $! 取到。这里先等一秒让新看门狗写 pid 之前先清旧的。
if [ -f "$WORK/watchdog.pid" ]; then
  _w=$(cat "$WORK/watchdog.pid" 2>/dev/null)
  [ -n "$_w" ] && kill -9 "$_w" 2>/dev/null
  rm -f "$WORK/watchdog.pid"
fi
setsid nohup sh "$WATCHDOG" >/dev/null 2>&1 &
sleep 2
if [ -s "$WORK/watchdog.pid" ]; then
  _wp=$(cat "$WORK/watchdog.pid" 2>/dev/null)
  if [ -n "$_wp" ] && [ -d "/proc/$_wp" ]; then
    log "watchdog: started pid=$_wp"
  else
    fail "watchdog pid file exists but process $_wp is gone"
  fi
else
  fail "watchdog did not write pid file"
fi

if [ "$FAIL" -eq 0 ]; then
  log "service done"
else
  log "service FAILED: $FAIL error(s) — module is NOT fully active"
fi

# ---------- 场景锁定守护 ----------
# scenariod 把 sconfig 钉死在 scenario.lock 指定的场景号上。
# 它依赖 data/odm-map.txt 校验锁值，映射表缺失时退化为不校验（仍可锁）。
if [ -f "$WORK/odm-map.txt" ]; then
  if [ -f "$MODDIR/tools/scenariod.sh" ]; then
    sh "$MODDIR/tools/thermalctl.sh" scenariod-stop >/dev/null 2>&1
    rm -f "$WORK/scenario.pid"
    if sh "$MODDIR/tools/thermalctl.sh" scenariod-start >> "$LOG" 2>&1; then
      log "scenariod: started pid=$(cat "$WORK/scenario.pid" 2>/dev/null)"
    else
      fail "scenariod failed to start"
    fi
  else
    fail "missing $MODDIR/tools/scenariod.sh — scenario lock unavailable"
  fi
else
  fail "missing $WORK/odm-map.txt — scenario lock unavailable"
fi

if [ "$FAIL" -eq 0 ]; then
  log "service complete"
else
  log "service FAILED: $FAIL error(s) — module is NOT fully active"
fi
