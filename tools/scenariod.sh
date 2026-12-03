#!/system/bin/sh
# 场景锁定守护 scenariod
#
# 为什么需要它：
#   /sys/class/thermal/thermal_message/sconfig 决定 mi_thermald 读取
#   thermal-odm-map.conf 里的哪一个 [编号:文件] 条目，进而决定
#   /data/vendor/thermal/decrypt.txt 的内容。
#   实测：写 sconfig=0  -> decrypt.txt = thermal-normal.conf (388be545)
#         写 sconfig=50 -> decrypt.txt = thermal-per-normal.conf (29774059)
#   即场景切换确实会重载。但系统与应用会自行改写 sconfig，
#   手写一次只能维持到下一次被覆盖，所以必须常驻盯住。
#
# 锁文件语义：
#   scenario.lock 存在且第一行是纯数字 N -> 锁定到 N
#   scenario.lock 不存在，或第一行为空/非数字 -> 不干预，跟随系统
#   用空文件表示"跟随"而不是"锁 0"，避免误把场景锁死到 normal。

WORK=/data/adb/thermal-manager
NODE=/sys/class/thermal/thermal_message/sconfig
LOCKF=$WORK/scenario.lock
PIDF=$WORK/scenario.pid
LOG=$WORK/scenario.log
MAP=$WORK/odm-map.txt
INTERVAL=10

# 强制重载用的工具：decrypt.txt 的 md5 比对 + 解密设备端 conf 求期望 md5。
# mi_thermald 只在 sconfig 数值「变了」的时候才重读配置：
#   实测 写0->decrypt变normal  再写0->mtime不变(不重载)  写50->变per-normal
# 所以「cur 已经等于锁值」并不代表 decrypt.txt 就是对的（开机就是这么错的），
# 必须按内容比对，不一致就制造一次数值变化把它顶回去。
BIN=""
for b in /data/adb/modules/thermal_manager/bin/thermalcrypt; do
  [ -f "$b" ] && BIN=$b && break
done
ACTIVE=/data/vendor/thermal/decrypt.txt
DEVCONF=/data/vendor/thermal/config

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

mkdir -p "$WORK" 2>/dev/null

# 自己写 pid（不能用启动方 $!，setsid 会 fork）
echo $$ > "$PIDF" 2>/dev/null
echo $$ > /dev/cpuctl/system/tasks 2>/dev/null
echo $$ > /dev/cpuset/system-background/tasks 2>/dev/null

# 日志超 256KB 轮转
[ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 262144 ] && mv "$LOG" "$LOG.old"

log "scenariod start pid=$$"

# 已知场景号缓存，用于校验锁值是否有效
# 同样不能用 grep 直读：ksu 域下 grep 读 adb_data_file 会被 SELinux 拒。
# 启动时用 dd 把映射表读进变量，后续纯字符串匹配。
MAPDATA=""
[ -f "$MAP" ] && MAPDATA=$(dd if="$MAP" bs=4096 count=8 2>/dev/null)

valid_scene() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$MAPDATA" ] || return 0      # 映射表没读到就不校验，放行
  case "$MAPDATA" in
    *"[$1:"*) return 0 ;;
    *) return 1 ;;
  esac
}

# 从映射表里挑一个和锁值不同的合法场景号，用来制造数值跳变。
# 注意：不能 grep 文件（ksu 域读 adb_data_file 会被拒），只能对已读入内存的变量处理。
toggle_scene() {
  _want=$1
  [ -n "$MAPDATA" ] || { echo 0; return; }
  printf '%s\n' "$MAPDATA" | sed -n 's/^\[\([0-9]\{1,\}\):.*/\1/p' | while read -r _s; do
    [ "$_s" = "$_want" ] && continue
    echo "$_s"; break
  done
}

# 场景号 -> conf 文件名（如 50 -> thermal-per-normal.conf）
# 必须从已读入内存的 MAPDATA 里取，不碰文件（ksu 域读 adb_data_file 不可靠）。
scene_file() {
  [ -n "$MAPDATA" ] || return 1
  printf '%s\n' "$MAPDATA" | sed -n "s/^\[$1:\(.*\)\]$/\1/p" | head -1
}

# 解密设备端 conf，输出期望的 decrypt.txt md5
# 参数是「场景号」，内部转成文件名；直接传文件名会变成 [ -f .../50 ] 永远假。
calc_exp() {
  [ -n "$BIN" ] || return 1
  _fn=$(scene_file "$1")
  [ -n "$_fn" ] || return 1
  [ -f "$DEVCONF/$_fn" ] || return 1
  _tmp="$WORK/.exp.scenariod.$$"
  "$BIN" dec "$DEVCONF/$_fn" "$_tmp" >/dev/null 2>&1 || { rm -f "$_tmp"; return 1; }
  _r=$(md5sum "$_tmp" 2>/dev/null | cut -d' ' -f1)
  rm -f "$_tmp"
  [ -n "$_r" ] && echo "$_r"
}

# 强制重载：先写一个别的场景号，再写回目标值。
# 只在「节点值已经等于目标、但 decrypt.txt 与目标 conf 不一致」时使用。
force_reload() {
  _w=$1
  _t=$(toggle_scene "$_w")
  case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
  [ "$_t" = "$_w" ] && return 1
  echo "$_t" > "$NODE" 2>/dev/null
  sleep 1
  echo "$_w" > "$NODE" 2>/dev/null
  sleep 2
  cur=$(cat "$NODE" 2>/dev/null)
  [ "$cur" = "$_w" ] || { log "force_reload FAILED node=$cur want=$_w"; return 1; }
  log "force_reload $_t -> $_w"
  return 0
}

# 节点值对得上、但内容对不上时自愈
# 开销控制：每 10 秒跑一次 md5 无所谓，但 thermalcrypt 解密 4KB 不便宜；
# 所以先比对 md5，act 没变且上次已同步过就直接跳过。
_last_act=""
_last_ok=0
ensure_sync() {
  want=$1
  act=$(md5sum "$ACTIVE" 2>/dev/null | cut -d' ' -f1)
  if [ -n "$act" ] && [ "$act" = "$_last_act" ] && [ "$_last_ok" = "1" ]; then
    return 0
  fi
  exp=$(calc_exp "$want")
  _last_act=$act
  if [ -z "$exp" ]; then
    _last_ok=0
    return 0
  fi
  if [ "$act" = "$exp" ]; then
    _last_ok=1
    return 0
  fi
  _last_ok=0
  log "decrypt stale (act=${act:-none} exp=$exp), reloading"
  if force_reload "$want"; then
    sleep 1
    act2=$(md5sum "$ACTIVE" 2>/dev/null | cut -d' ' -f1)
    if [ "$act2" = "$exp" ]; then
      _last_act=$act2
      _last_ok=1
      log "reload ok md5=$act2"
    else
      log "reload still stale act=${act2:-none} exp=$exp"
    fi
  fi
  return 0
}

# 读锁必须用 dd，不能用 head/cat：
#   本机 Enforcing，ksu 域(u:r:ksu:s0) 读 adb_data_file 时 cat/head 被 SELinux 拒绝，
#   但 dd/od 走 read(2) 直读，能拿到内容。用 head 会导致 read_lock 静默失败，
#   守护以为锁不存在 -> 不干预，或读到残留 0 -> 把场景锁死到 0。
read_lock() {
  [ -s "$LOCKF" ] || return 1
  v=$(dd if="$LOCKF" bs=1 count=32 2>/dev/null | tr -d ' \t\r\n\000')
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  echo "$v"
}

log "lock=$(read_lock 2>/dev/null || echo none) cur=$(cat "$NODE" 2>/dev/null)"

# 启动即校验一次：开机时 mi_thermald 可能在 sconfig 落定前就加载了默认配置，
# 此时节点值已经等于锁值，光看节点永远发现不了，必须看 decrypt.txt 内容。
if _w=$(read_lock); then
  valid_scene "$_w" && ensure_sync "$_w"
fi

while true; do
  # 每轮重新迁 cgroup（重启后可能丢）
  echo $$ > /dev/cpuctl/system/tasks 2>/dev/null

  if want=$(read_lock); then
    if ! valid_scene "$want"; then
      log "lock value $want not in odm-map, ignore"
    else
      cur=$(cat "$NODE" 2>/dev/null)
      if [ "$cur" != "$want" ]; then
        echo "$want" > "$NODE" 2>/dev/null
        sleep 1
        new=$(cat "$NODE" 2>/dev/null)
        if [ "$new" = "$want" ]; then
          log "relock $cur -> $want"
        else
          log "relock FAILED $cur -> $want (read=$new)"
        fi
      else
        # 数值已经一致，仍要按内容确认是否真的加载了对应 conf
        ensure_sync "$want"
      fi
    fi
  fi

  sleep "$INTERVAL"
done
