#!/system/bin/sh
# thermalctl.sh - 温控配置控制器（纯 sh，供 KSU WebUI / 终端调用）
#
# 用法:
#   thermalctl.sh list                       列出所有配置文件
#   thermalctl.sh sections <conf>            列出配置内所有段
#   thermalctl.sh show <conf> <sec>          输出指定段明文
#   thermalctl.sh set <conf> <sec> <key> <v...>  修改段内某键（v 可为多值，空格分隔）
#   thermalctl.sh get <conf> <sec> <key>     读取段内某键的值
#   thermalctl.sh apply                      推送到设备并重启 mi_thermald
#   thermalctl.sh runtime                    输出实时状态 JSON
#   thermalctl.sh tempaware <0|9>            设置/恢复 temp_aware
#   thermalctl.sh daemon-start               启动 temp_aware 常驻守护
#   thermalctl.sh daemon-stop                停止守护
#   thermalctl.sh daemon-status              查看守护状态
#   thermalctl.sh sconfig <n>                切换温控场景
#   thermalctl.sh backup                     备份当前 config 目录
#   thermalctl.sh restore                    从备份还原

set -u

SELF_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
[ -n "$SELF_DIR" ] || SELF_DIR="."
if [ -d "$SELF_DIR/config" ]; then
    MODDIR="$SELF_DIR"
else
    MODDIR="$(cd "$SELF_DIR/.." 2>/dev/null && pwd)"
fi
[ -n "$MODDIR" ] || MODDIR="$SELF_DIR"

BIN="$MODDIR/bin/thermalcrypt"
CONFDIR="$MODDIR/config"
DEVCONF="/data/vendor/thermal/config"
WORK="/data/adb/thermal-manager"
BAK="$WORK/backup"
LOG="$WORK/thermalctl.log"
DAEMON_PID="$WORK/tempaware.pid"
DAEMON_LOG="$WORK/tempaware.log"
THRESH="$WORK/threshold.conf"
ACTIVE="/data/vendor/thermal/decrypt.txt"

mkdir -p "$WORK" 2>/dev/null

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null; }

die() { echo "ERR: $*" >&2; log "ERR: $*"; exit 1; }

need_bin() { [ -x "$BIN" ] || die "thermalcrypt 缺失: $BIN"; }

# 解密一个 conf 到临时文件并输出 md5。
# 必须定义在所有调用者之前：sh 是边解析边执行，定义在后面会 command not found。
_exp_md5() {
    _src=$1
    [ -f "$_src" ] || return 1
    _tmp="$WORK/.exp.$$"
    "$BIN" dec "$_src" "$_tmp" >/dev/null 2>&1 || { rm -f "$_tmp"; return 1; }
    _h=$(md5sum "$_tmp" 2>/dev/null | cut -d' ' -f1)
    rm -f "$_tmp"
    [ -n "$_h" ] && echo "$_h"
}

# 解密到 stdout（明文则原样输出）
dec_cat() { need_bin; "$BIN" cat "$1" 2>/dev/null; }

# 判断是否明文
is_plain() { need_bin; [ "$("$BIN" chk "$1" 2>/dev/null)" = "plain" ]; }

cmd_list() {
    for f in "$CONFDIR"/thermal-*.conf; do
        [ -f "$f" ] || continue
        n=$(basename "$f")
        sz=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
        typ=$(is_plain "$f" && echo plain || echo cipher)
        echo "$n|$sz|$typ"
    done
}

cmd_sections() {
    conf="$1"
    f="$CONFDIR/$conf"
    [ -f "$f" ] || die "文件不存在: $conf"
    dec_cat "$f" | grep -o '^\[[^]]*\]' | tr -d '[]'
}

cmd_show() {
    conf="$1"; sec="$2"
    f="$CONFDIR/$conf"
    [ -f "$f" ] || die "文件不存在: $conf"
    dec_cat "$f" | awk -v s="[$sec]" '
        $0 == s { p = 1; print; next }
        p && /^\[/ { exit }
        p { print }
    '
}

cmd_get() {
    conf="$1"; sec="$2"; key="$3"
    cmd_show "$conf" "$sec" | awk -v k="$key" '
        index($0, k"\t") == 1 || index($0, k" ") == 1 {
            sub(/^[^\t ]+[\t ]+/, ""); print; exit
        }
    '
}

# 修改段内某键；若键不存在则追加到段末
cmd_set() {
    conf="$1"; sec="$2"; key="$3"; shift 3
    vals="$*"
    [ -n "$vals" ] || die "缺少值"
    f="$CONFDIR/$conf"
    [ -f "$f" ] || die "文件不存在: $conf"

    tmpd="$WORK/tmp.$$"
    mkdir -p "$tmpd" || die "无法创建临时目录"
    plain="$tmpd/plain.conf"
    out="$tmpd/out.conf"

    dec_cat "$f" > "$plain" || { rm -rf "$tmpd"; die "解密失败"; }

    awk -v s="[$sec]" -v k="$key" -v v="$vals" '
        { L[NR] = $0 }
        END {
            n = NR; start = 0; end = 0
            for (i = 1; i <= n; i++) {
                if (L[i] == s) { start = i }
                else if (start > 0 && L[i] ~ /^\[/) { end = i - 1; break }
            }
            if (start == 0) { print "NOSEC" > "/dev/stderr"; exit 3 }
            if (end == 0) end = n

            found = 0
            for (i = start + 1; i <= end; i++) {
                if (L[i] ~ ("^" k "[ \t]")) { L[i] = k "\t" v; found = 1 }
            }

            if (!found) {
                m = 0
                for (i = 1; i <= n; i++) {
                    N[++m] = L[i]
                    if (i == end) N[++m] = k "\t" v
                }
                for (i = 1; i <= m; i++) print N[i]
            } else {
                for (i = 1; i <= n; i++) print L[i]
            }
        }
    ' "$plain" > "$out" 2>"$tmpd/err"

    if grep -q NOSEC "$tmpd/err" 2>/dev/null; then
        rm -rf "$tmpd"; die "段不存在: $sec"
    fi
    [ -s "$out" ] || { rm -rf "$tmpd"; die "改写结果为空"; }

    # 明文文件保持明文，密文文件重新加密
    if is_plain "$f"; then
        cp "$out" "$f"
    else
        need_bin
        "$BIN" enc "$out" "$f" 2>/dev/null || { rm -rf "$tmpd"; die "加密失败"; }
    fi
    rm -rf "$tmpd"
    log "set $conf [$sec] $key = $vals"
    echo "OK"
}

cmd_apply() {
    need_bin
    [ -d "$DEVCONF" ] || die "设备目录不存在: $DEVCONF"

    n=0
    for f in "$CONFDIR"/thermal-*.conf; do
        [ -f "$f" ] || continue
        name=$(basename "$f")
        tgt="$DEVCONF/$name"
        chattr -i "$tgt" 2>/dev/null
        cp "$f" "$tgt" || { log "cp fail $name"; continue; }
        chmod 0644 "$tgt" 2>/dev/null
        chown root:system "$tgt" 2>/dev/null
        chcon u:object_r:thermal_data_file:s0 "$tgt" 2>/dev/null
        chattr +i "$tgt" 2>/dev/null
        n=$((n + 1))
    done

    chcon u:object_r:thermal_data_file:s0 "$DEVCONF" 2>/dev/null

    stop mi_thermald 2>/dev/null
    sleep 1
    start mi_thermald 2>/dev/null
    sleep 3

    # 关键：重启 mi_thermald 会把 sconfig 复位（实测成 -1 或 0），
    # 而 mi_thermald 只在 sconfig 数值变化时才重读配置，
    # 结果就是刚推的配置不生效、场景跑到 normal。
    # 所以按现成的锁值重新拉一次，强制重载。
    _lk=$(dd if="$WORK/scenario.lock" bs=1 count=32 2>/dev/null | tr -d ' \t\r\n\000')
    case "$_lk" in
      ''|*[!0-9]*) ;;
      *)
        echo "$_lk" > /sys/class/thermal/thermal_message/sconfig 2>/dev/null
        sleep 1
        _fn=$(sed -n "s/^\[$_lk:\(.*\)\]$/\1/p" "$WORK/odm-map.txt" 2>/dev/null | head -1)
        _exp=$(_exp_md5 "$DEVCONF/$_fn" 2>/dev/null)
        _act=$(md5sum "$ACTIVE" 2>/dev/null | cut -d' ' -f1)
        if [ -n "$_exp" ] && [ "$_act" != "$_exp" ]; then
          _t=""
          for _s in $(sed -n 's/^\[\([0-9]\{1,\}\):.*/\1/p' "$WORK/odm-map.txt" 2>/dev/null); do
            [ "$_s" = "$_lk" ] && continue
            _t=$_s; break
          done
          if [ -n "$_t" ]; then
            echo "$_t" > /sys/class/thermal/thermal_message/sconfig 2>/dev/null
            sleep 1
            echo "$_lk" > /sys/class/thermal/thermal_message/sconfig 2>/dev/null
          fi
        fi
        log "apply relock $_lk${_fn:+ file=$_fn}"
      ;;
    esac

    log "apply $n files"
    echo "APPLIED=$n"
}

cmd_runtime() {
    rd() { cat "$1" 2>/dev/null; }

    # 电池温度统一输出毫摄氏度（与 threshold 一致）
    # power_supply/battery/temp 是 0.1°C，需 ×100
    bt=$(rd /sys/class/power_supply/battery/temp)
    case "$bt" in ''|*[!0-9-]*) bt=0 ;; *) bt=$((bt * 100)) ;; esac
    cur=$(rd /sys/class/power_supply/battery/current_now)
    ccc=$(rd /sys/class/power_supply/battery/constant_charge_current)
    soc=$(rd /sys/class/power_supply/battery/capacity)
    st=$(rd /sys/class/power_supply/battery/status)
    ta=$(rd /sys/class/power_debug/temp_aware)
    iil=$(rd /sys/class/power_supply/usb/input_current_limit)
    umax=$(rd /sys/class/power_supply/usb/current_max)
    uv=$(rd /sys/class/power_supply/usb/voltage_now)
    ctl=$(rd /sys/class/power_supply/battery/charge_control_limit)
    sc=$(rd /sys/class/thermal/thermal_message/sconfig)
    ctherm=""
    for z in /sys/class/thermal/thermal_zone*; do
        t=$(rd "$z/type")
        case "$t" in
            charger_therm0) ctherm=$(rd "$z/temp"); break ;;
        esac
    done
    [ -n "$ctherm" ] || ctherm=0

    cat <<EOF
{"batt_temp":${bt:-0},"current":${cur:-0},"ccc":${ccc:-0},"soc":${soc:-0},"status":"${st:-unknown}","temp_aware":${ta:-0},"iil":${iil:-0},"usb_max":${umax:-0},"usb_v":${uv:-0},"ctl":${ctl:-0},"sconfig":${sc:-0},"charger_therm":${ctherm:-0}}
EOF
}

cmd_tempaware() {
    v="$1"
    case "$v" in 0|9) ;; *) die "temp_aware 只接受 0 或 9";; esac
    if [ "$v" = "0" ]; then
        # 0 为驱动保留值，写入后会被改回 9，实际生效值用 1
        echo 1 > /sys/class/power_debug/temp_aware 2>/dev/null || die "写入失败（需 root）"
    else
        echo "$v" > /sys/class/power_debug/temp_aware 2>/dev/null || die "写入失败（需 root）"
    fi
    sleep 2
    echo "temp_aware write=$v read=$(cat /sys/class/power_debug/temp_aware 2>/dev/null) iil=$(cat /sys/class/power_supply/usb/input_current_limit 2>/dev/null)"
}

# ---------- temp_aware 常驻守护 ----------
# 驱动内部 work 会周期性把 temp_aware 改回 9，一次性写入无效，
# 需要后台进程持续回写。
#
# 历史坑（已修）：
#   1. 早期用 `setsid nohup sh guard & echo $! > pid`，
#      $! 是 setsid 的 pid 不是 guard 的，daemon-status 误判。
#      现在改为 guard 自己 echo $$ 写 pid 文件。
#   2. 从 WebUI（ksu.exec）启动时进程落在 app 的 cgroup 里，
#      页面一关就整组回收，日志停在某个时刻后无声消失。
#      现在启动后主动把进程迁到 system cgroup。

_daemon_alive() {
    [ -f "$DAEMON_PID" ] || return 1
    pid=$(cat "$DAEMON_PID" 2>/dev/null)
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    # 防 pid 复用误判
    cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ' | grep -q tempaware_guard || return 1
    return 0
}

cmd_daemon_start() {
    if _daemon_alive; then
        echo "ALREADY_RUNNING pid=$(cat "$DAEMON_PID")"
        return 0
    fi
    [ -w /sys/class/power_debug/temp_aware ] || die "temp_aware 不可写（需 root）"
    [ -x "$BIN" ] || die "thermalcrypt 缺失"

    # 直接用独立脚本运行，不依赖 & 的父进程存活
    GUARD="$WORK/tempaware_guard.sh"
    cat > "$GUARD" <<'GUARD_EOF'
#!/system/bin/sh
# tempaware_guard - 按温度阈值智能控制 temp_aware
#
# 逻辑（回差控制，防止临界点反复切换）：
# 温度阈值语义（毫摄氏度）：
#   CLOSE = 不放开温度，低于它才放开（默认 42000 = 42.0°C）
#   OPEN  = 放开温度，高于它才收回（默认 44000 = 44.0°C）
#   t < CLOSE          -> 放开（写 1）
#   CLOSE <= t <= OPEN -> 回差带，保持当前状态
#   t > OPEN           -> 收回（写 9）
#
# 关于取值：0 是驱动保留值，写入会被立即改回 9；
# “放开”的等效值是 1。
TARGET_OPEN=1
TARGET_CLOSE=9
INTERVAL=5
# 阈值硬边界（与 cmd_thresh_set 校验保持一致）
OPEN_MIN=25000   # 放开温度最小 25.0°C
OPEN_MAX_LIMIT=47000   # 放开温度封顶 47.0°C
CLOSE_MIN=25000  # 不放开温度最小 25.0°C
CLOSE_MAX=45000  # 不放开温度最大 45.0°C
LOG="/data/adb/thermal-manager/tempaware.log"
THRESH="/data/adb/thermal-manager/threshold.conf"
PIDFILE="/data/adb/thermal-manager/tempaware.pid"
NODE=/sys/class/power_debug/temp_aware
IIL=/sys/class/power_supply/usb/input_current_limit
CAP=/sys/class/power_supply/battery/capacity
VV=/sys/class/power_supply/battery/voltage_now

# 温度单位说明（关键）：
#   /sys/class/power_supply/battery/temp     单位 0.1°C   （403 = 40.3°C）
#   /sys/class/thermal/thermal_zone*/temp    单位 0.001°C （40300 = 40.3°C）
# 阈值统一用毫摄氏度（与 thermal.dump 一致），
# 因此必须读 thermal_zone 的 battery，不能读 power_supply 的 temp。

find_batt_zone() {
  for z in /sys/class/thermal/thermal_zone*; do
    t=$(cat "$z/type" 2>/dev/null)
    if [ "$t" = "battery" ]; then
      echo "$z/temp"
      return 0
    fi
  done
  return 1
}

TEMP=$(find_batt_zone 2>/dev/null)
if [ -z "$TEMP" ] || [ ! -r "$TEMP" ]; then
  # 回退：用 power_supply 的 0.1°C 节点，后续读取时乘 100
  TEMP=/sys/class/power_supply/battery/temp
  TEMP_SCALE=100
else
  TEMP_SCALE=1
fi

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

read_temp_mc() {
  v=$(cat "$TEMP" 2>/dev/null)
  case "$v" in ''|*[!0-9-]*) echo 0; return ;; esac
  echo $((v * TEMP_SCALE))
}

load_thresh() {
  TH_CLOSE=42000   # 不放开温度（低于它才放开）
  TH_OPEN=44000    # 放开温度（高于它才收回）
  if [ -f "$THRESH" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        OPEN)  case "$v" in ''|*[!0-9]*) ;; *) TH_OPEN=$v ;; esac ;;
        CLOSE) case "$v" in ''|*[!0-9]*) ;; *) TH_CLOSE=$v ;; esac ;;
      esac
    done < "$THRESH"
  fi
  # 硬约束：不放开温度必须小于放开温度，否则按默认回退
  if [ "$TH_CLOSE" -ge "$TH_OPEN" ]; then
    TH_CLOSE=42000
    TH_OPEN=44000
  fi
}

load_thresh
log "guard start pid=$$ close(不放开)=$TH_CLOSE open(放开)=$TH_OPEN"

[ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 262144 ] && mv "$LOG" "$LOG.old"

STATE=""   # open | close
CNT=0

# 启动时先用当前实际状态初始化，避免首次进入中间区误判为 open
_cur=$(cat "$NODE" 2>/dev/null)
if [ "$_cur" = "$TARGET_CLOSE" ]; then
  STATE=close
elif [ "$_cur" = "$TARGET_OPEN" ]; then
  STATE=open
fi
log "guard init: temp_aware=$_cur state=${STATE:-unknown}"

# 自己写 pid 文件。
# 不能用启动方的 $!：setsid 会 fork，$! 拿到的是 setsid 的 pid 而不是本脚本的 pid，
# 导致 daemon-status 误判。进程自己 $$ 写才准。
echo $$ > "$PIDFILE" 2>/dev/null

while true; do
  load_thresh
  t=$(read_temp_mc)

  # 回差判定
  if [ "$t" -lt "$TH_CLOSE" ]; then
    WANT=$TARGET_OPEN
    NEWSTATE=open
  elif [ "$t" -gt "$TH_OPEN" ]; then
    WANT=$TARGET_CLOSE
    NEWSTATE=close
  else
    # 回差带（CLOSE ~ OPEN）：保持当前状态，不主动改写
    WANT=""
    NEWSTATE="${STATE:-hold}"
  fi

  if [ -n "$WANT" ]; then
    cur=$(cat "$NODE" 2>/dev/null)
    if [ "$cur" != "$WANT" ]; then
      echo "$WANT" > "$NODE" 2>/dev/null
      new=$(cat "$NODE" 2>/dev/null)
      iil=$(cat "$IIL" 2>/dev/null)
      log "temp=$t $NEWSTATE write $WANT (read=$new iil=$iil)"
      STATE="$NEWSTATE"
    fi
  fi

  # 每 30 轮（约 150s）记一次心跳，便于事后排除 CV 收尾误判
  CNT=$((CNT + 1))
  if [ $((CNT % 30)) -eq 0 ]; then
    log "hb temp=$(read_temp_mc) soc=$(cat "$CAP" 2>/dev/null) v=$(cat "$VV" 2>/dev/null) ta=$(cat "$NODE" 2>/dev/null) iil=$(cat "$IIL" 2>/dev/null) state=$STATE"
  fi

  sleep "$INTERVAL"
done
GUARD_EOF
    chmod 755 "$GUARD"

    # 清掉旧 pid，否则等不到新 pid 文件时会误读旧值
    rm -f "$DAEMON_PID"

    # setsid 脱离控制终端，nohup 忽略 SIGHUP。
    # 注意：不能用 $! 存 pid（setsid 会 fork，$! 是 setsid 的 pid），
    # 等 guard 自己写 pid 文件。
    setsid nohup sh "$GUARD" >/dev/null 2>&1 &

    # 等 guard 自己写 pid（最多 5 秒，每 0.2 秒探一次）
    i=0
    while [ $i -lt 25 ]; do
        sleep 0.2 2>/dev/null || sleep 1
        [ -s "$DAEMON_PID" ] && break
        i=$((i + 1))
    done

    if [ ! -s "$DAEMON_PID" ]; then
        die "守护启动失败（未生成 pid 文件，看 $LOG）"
    fi

    npid=$(cat "$DAEMON_PID" 2>/dev/null)

    # 关键：把守护从 app 的 cgroup 迁到 system cgroup。
    # 从 WebUI（ksu.exec）启动时，进程会落在 app cgroup 里，
    # 页面一关就被整组回收，表现为“启动成功但几分钟后无声消失”。
    echo "$npid" > /dev/cpuctl/system/tasks 2>/dev/null
    echo "$npid" > /dev/cpuset/system-background/tasks 2>/dev/null

    # 再确认一次真的还活着（防 pid 复用、防秒退）
    sleep 1
    if _daemon_alive; then
        _cg=$(sed -n 's/.*cpu:\([^ ]*\).*/\1/p' "/proc/$npid/cgroup" 2>/dev/null)
        log "daemon started pid=$npid cgroup=cpu:$_cg"
        echo "STARTED pid=$npid cgroup=cpu:$_cg"
    else
        die "守护启动后立即退出（看 $LOG）"
    fi
}

cmd_daemon_stop() {
    if _daemon_alive; then
        pid=$(cat "$DAEMON_PID" 2>/dev/null)
        kill "$pid" 2>/dev/null
        sleep 1
        kill -9 "$pid" 2>/dev/null
        log "daemon stopped pid=$pid"
        rm -f "$DAEMON_PID"
        echo "STOPPED"
    else
        rm -f "$DAEMON_PID"
        echo "NOT_RUNNING"
    fi
}

cmd_daemon_status() {
    if _daemon_alive; then
        pid=$(cat "$DAEMON_PID" 2>/dev/null)
        iil=$(cat /sys/class/power_supply/usb/input_current_limit 2>/dev/null)
        ta=$(cat /sys/class/power_debug/temp_aware 2>/dev/null)
        echo "{\"running\":1,\"pid\":${pid:-0},\"temp_aware\":${ta:-0},\"iil\":${iil:-0}}"
    else
        iil=$(cat /sys/class/power_supply/usb/input_current_limit 2>/dev/null)
        ta=$(cat /sys/class/power_debug/temp_aware 2>/dev/null)
        echo "{\"running\":0,\"pid\":0,\"temp_aware\":${ta:-0},\"iil\":${iil:-0}}"
    fi
}

cmd_sconfig() {
    v="$1"
    case "$v" in ''|*[!0-9]*) die "sconfig 需为数字";; esac

    # 先查映射表，不存在的场景号写了也白写（mi_thermald 找不到文件会保持旧配置）
    fn=""
    if [ -f "$WORK/odm-map.txt" ]; then
        fn=$(sed -n "s/^\[$v:\(.*\)\]$/\1/p" "$WORK/odm-map.txt" | head -1)
        [ -n "$fn" ] || die "场景 $v 不在映射表（用 scenario-map 列全部）"
    fi

    echo "$v" > /sys/class/thermal/thermal_message/sconfig 2>/dev/null || die "写入失败"

    # 同时落锁：光写节点只能维持到下一次被系统覆盖，
    # 守护进程每 10s 复查一次，被改了就写回。
    echo "$v" > "$WORK/scenario.lock"

    # 关键：mi_thermald 只在 sconfig 数值「变了」的时候才重读配置。
    # 如果节点本来就是 v，上面这次写不会触发任何重载，decrypt.txt 可能还是旧内容。
    # 因此必须按内容比对，不一致就制造一次数值跳变把它顶回来。
    sleep 2
    if [ -n "$fn" ] && [ -f "$DEVCONF/$fn" ] && [ -x "$BIN" ]; then
        _exp=$(_exp_md5 "$DEVCONF/$fn")
        _act=$(md5sum "$ACTIVE" 2>/dev/null | cut -d' ' -f1)
        if [ -n "$_exp" ] && [ "$_act" != "$_exp" ]; then
            _t=""
            for _s in $(sed -n 's/^\[\([0-9]\{1,\}\):.*/\1/p' "$WORK/odm-map.txt"); do
                [ "$_s" = "$v" ] && continue
                _t=$_s; break
            done
            if [ -n "$_t" ]; then
                echo "$_t" > /sys/class/thermal/thermal_message/sconfig 2>/dev/null
                sleep 1
                echo "$v" > /sys/class/thermal/thermal_message/sconfig 2>/dev/null
                sleep 2
                log "sconfig force reload via $_t -> $v"
            fi
        fi
    fi

    cur=$(cat /sys/class/thermal/thermal_message/sconfig 2>/dev/null)
    echo "sconfig=$cur${fn:+ file=$fn} locked=1"
}

# 解密一个 conf 到临时文件并输出 md5（供 sconfig / scenario-now 复用）
# 解除锁定，恢复跟随系统
cmd_sconfig_unlock() {
    rm -f "$WORK/scenario.lock"
    echo "scenario lock released, now follow system"
}

# 列出场景映射表（编号 -> conf 文件名）
cmd_scenario_map() {
    if [ ! -f "$WORK/odm-map.txt" ]; then
        die "映射表缺失: $WORK/odm-map.txt"
    fi
    case "${1:-}" in
        '') cat "$WORK/odm-map.txt" ;;
        *)  sed -n "s/^\[$1:\(.*\)\]$/\1/p" "$WORK/odm-map.txt" | head -1 ;;
    esac
}

# 当前场景一致性：decrypt.txt 是否真的是该场景对应文件的内容
# 这是判断“场景锁定有没有生效”的唯一可靠依据。
cmd_scenario_now() {
    sc=$(cat /sys/class/thermal/thermal_message/sconfig 2>/dev/null)
    want=""
    if [ -f "$WORK/odm-map.txt" ]; then
        want=$(sed -n "s/^\[${sc:-x}:\(.*\)\]$/\1/p" "$WORK/odm-map.txt" | head -1)
    fi
    act=$(md5sum "$ACTIVE" 2>/dev/null | cut -d' ' -f1)
    exp=""
    if [ -n "$want" ] && [ -f "$DEVCONF/$want" ]; then
        tmp="$WORK/.exp.$$"
        if "$BIN" dec "$DEVCONF/$want" "$tmp" >/dev/null 2>&1; then
            exp=$(md5sum "$tmp" 2>/dev/null | cut -d' ' -f1)
        fi
        rm -f "$tmp"
    fi
    locked=0
    [ -n "$exp" ] && [ "$act" = "$exp" ] && locked=1
    lk=$(dd if="$WORK/scenario.lock" bs=1 count=32 2>/dev/null | tr -d ' \r\n\000')
    printf '{"sconfig":%s,"expect":"%s","lock":"%s","active_md5":"%s","expect_md5":"%s","in_sync":%s}\n' \
        "${sc:-0}" "$want" "${lk:-none}" "$act" "$exp" "$locked"
}

# 启动/停止场景守护
cmd_scenariod_start() {
    SCRIPT="$MODDIR/tools/scenariod.sh"
    [ -f "$SCRIPT" ] || die "缺少 $SCRIPT"
    chmod 755 "$SCRIPT" 2>/dev/null

    # 已在跑就不重复起
    if [ -s "$WORK/scenario.pid" ]; then
        p=$(cat "$WORK/scenario.pid" 2>/dev/null)
        case "$p" in ''|*[!0-9]*) ;; *)
            if [ -d "/proc/$p" ] && cat "/proc/$p/cmdline" 2>/dev/null | tr '\0' ' ' | grep -q scenariod; then
                echo "ALREADY_RUNNING pid=$p"
                return 0
            fi
        ;; esac
    fi

    setsid nohup sh "$SCRIPT" >/dev/null 2>&1 &
    i=0
    while [ $i -lt 20 ]; do
        [ -s "$WORK/scenario.pid" ] && break
        sleep 0.25
        i=$((i + 1))
    done
    p=$(cat "$WORK/scenario.pid" 2>/dev/null)
    if [ -n "$p" ] && [ -d "/proc/$p" ]; then
        echo "STARTED pid=$p cgroup=cpu:$(cat /proc/$p/cgroup 2>/dev/null | head -1 | cut -d: -f3)"
    else
        die "scenariod 启动失败"
    fi
}

cmd_scenariod_stop() {
    if [ -s "$WORK/scenario.pid" ]; then
        p=$(cat "$WORK/scenario.pid" 2>/dev/null)
        case "$p" in ''|*[!0-9]*) ;; *)
            [ -d "/proc/$p" ] && kill "$p" 2>/dev/null
        ;; esac
        rm -f "$WORK/scenario.pid"
        echo "stopped scenariod"
    else
        echo "scenariod not running"
    fi
}

cmd_scenariod_status() {
    p=$(cat "$WORK/scenario.pid" 2>/dev/null)
    running=0
    case "$p" in ''|*[!0-9]*) p=0 ;; *)
        [ -d "/proc/$p" ] && running=1
    ;; esac
    lk=$(dd if="$WORK/scenario.lock" bs=1 count=32 2>/dev/null | tr -d ' \r\n\000')
    cur=$(cat /sys/class/thermal/thermal_message/sconfig 2>/dev/null)
    printf '{"running":%s,"pid":%s,"lock":"%s","sconfig":%s}\n' \
        "$running" "${p:-0}" "${lk:-none}" "${cur:-0}"
}

# ---------- 温度阈值 ----------
# threshold.conf 格式（毫摄氏度）：
#   CLOSE=42000   不放开温度：低于它才放开（temp_aware 写 1）
#   OPEN=44000    放开温度：高于它才收回（temp_aware 写 9）
#   介于两者之间：保持上一状态（回差，避免频繁切换）
#
# 合法范围：
#   不放开温度 CLOSE：25.0°C ~ 45.0°C（25000 ~ 45000）
#   放开温度   OPEN ：25.0°C ~ 47.0°C（25000 ~ 47000）
#   且必须 CLOSE < OPEN（回差带不为负）

_TH_DEF_CLOSE=42000
_TH_DEF_OPEN=44000
_TH_CLOSE_MIN=25000
_TH_CLOSE_MAX=45000
_TH_OPEN_MIN=25000
_TH_OPEN_MAX=47000

_thresh_load() {
    TH_CLOSE=$_TH_DEF_CLOSE
    TH_OPEN=$_TH_DEF_OPEN
    if [ -f "$THRESH" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                OPEN)  case "$v" in ''|*[!0-9]*) ;; *) TH_OPEN=$v ;; esac ;;
                CLOSE) case "$v" in ''|*[!0-9]*) ;; *) TH_CLOSE=$v ;; esac ;;
            esac
        done < "$THRESH"
    fi
    # 越界或顺序错误 -> 整体回退默认值，避免脏配置导致行为异常
    if [ "$TH_CLOSE" -lt "$_TH_CLOSE_MIN" ] || [ "$TH_CLOSE" -gt "$_TH_CLOSE_MAX" ]; then
        TH_CLOSE=$_TH_DEF_CLOSE
    fi
    if [ "$TH_OPEN" -lt "$_TH_OPEN_MIN" ] || [ "$TH_OPEN" -gt "$_TH_OPEN_MAX" ]; then
        TH_OPEN=$_TH_DEF_OPEN
    fi
    if [ "$TH_CLOSE" -ge "$TH_OPEN" ]; then
        TH_CLOSE=$_TH_DEF_CLOSE
        TH_OPEN=$_TH_DEF_OPEN
    fi
}

cmd_thresh_get() {
    _thresh_load
    echo "{\"open\":$TH_OPEN,\"close\":$TH_CLOSE,\"open_min\":$_TH_OPEN_MIN,\"open_max\":$_TH_OPEN_MAX,\"close_min\":$_TH_CLOSE_MIN,\"close_max\":$_TH_CLOSE_MAX}"
}

cmd_thresh_set() {
    o="$1"; c="$2"
    # 参数顺序：thresh-set <放开温度 OPEN> <不放开温度 CLOSE>
    case "$o" in ''|*[!0-9]*) die "放开温度需为数字（毫摄氏度，如 44000）";; esac
    case "$c" in ''|*[!0-9]*) die "不放开温度需为数字（毫摄氏度，如 42000）";; esac

    if [ "$o" -lt "$_TH_OPEN_MIN" ] || [ "$o" -gt "$_TH_OPEN_MAX" ]; then
        die "放开温度超出范围 ${_TH_OPEN_MIN}~${_TH_OPEN_MAX}（25.0~47.0°C），当前 $o"
    fi
    if [ "$c" -lt "$_TH_CLOSE_MIN" ] || [ "$c" -gt "$_TH_CLOSE_MAX" ]; then
        die "不放开温度超出范围 ${_TH_CLOSE_MIN}~${_TH_CLOSE_MAX}（25.0~45.0°C），当前 $c"
    fi
    [ "$c" -lt "$o" ] || die "不放开温度($c) 必须小于 放开温度($o)"

    mkdir -p "$WORK" 2>/dev/null
    printf 'OPEN=%s\nCLOSE=%s\n' "$o" "$c" > "$THRESH"
    log "threshold set open(放开)=$o close(不放开)=$c"
    echo "OK 不放开=$(awk -v v=$c 'BEGIN{printf "%.1f",v/1000}')°C 放开=$(awk -v v=$o 'BEGIN{printf "%.1f",v/1000}')°C"
}

cmd_backup() {
    mkdir -p "$BAK" || die "无法创建备份目录"
    rm -f "$BAK"/*.conf 2>/dev/null
    cp "$CONFDIR"/thermal-*.conf "$BAK"/ 2>/dev/null
    n=$(ls "$BAK"/*.conf 2>/dev/null | wc -l | tr -d ' ')
    log "backup $n files"
    echo "BACKUP=$n"
}

cmd_restore() {
    [ -d "$BAK" ] || die "无备份"
    n=0
    for f in "$BAK"/thermal-*.conf; do
        [ -f "$f" ] || continue
        cp "$f" "$CONFDIR/$(basename "$f")"
        n=$((n + 1))
    done
    log "restore $n files"
    echo "RESTORE=$n"
}

cmd_verify() {
    need_bin
    ok=0; bad=0
    for f in "$CONFDIR"/thermal-*.conf; do
        [ -f "$f" ] || continue
        if "$BIN" cat "$f" >/dev/null 2>&1; then ok=$((ok + 1)); else bad=$((bad + 1)); echo "BAD: $(basename "$f")"; fi
    done
    echo "OK=$ok BAD=$bad"
}

case "${1:-}" in
    list)      cmd_list ;;
    sections)  shift; cmd_sections "$@" ;;
    show)      shift; cmd_show "$@" ;;
    get)       shift; cmd_get "$@" ;;
    set)       shift; cmd_set "$@" ;;
    apply)     cmd_apply ;;
    runtime)   cmd_runtime ;;
    tempaware) shift; cmd_tempaware "$@" ;;
    daemon-start)  cmd_daemon_start ;;
    daemon-stop)   cmd_daemon_stop ;;
    daemon-status) cmd_daemon_status ;;
    thresh-get)    cmd_thresh_get ;;
    thresh-set)    shift; cmd_thresh_set "$@" ;;
    sconfig)   shift; cmd_sconfig "$@" ;;
    sconfig-unlock)  cmd_sconfig_unlock ;;
    scenario-map)    shift; cmd_scenario_map "$@" ;;
    scenario-now)    cmd_scenario_now ;;
    scenariod-start) cmd_scenariod_start ;;
    scenariod-stop)  cmd_scenariod_stop ;;
    scenariod-status) cmd_scenariod_status ;;
    backup)    cmd_backup ;;
    restore)   cmd_restore ;;
    verify)    cmd_verify ;;
    *)
        cat <<'USAGE'
thermalctl.sh <命令>
  list                          列出配置文件
  sections <conf>               列出段
  show <conf> <sec>             显示段明文
  get <conf> <sec> <key>        读键值
  set <conf> <sec> <key> <v...> 改键值
  apply                         推送设备并重启 mi_thermald
  runtime                       实时状态 JSON
  tempaware <0|9>               设置 temp_aware
  daemon-start                  启动 temp_aware 常驻守护
  daemon-stop                   停止守护
  daemon-status                 守护状态 JSON
  thresh-get                    读温度阈值 JSON
  thresh-set <open> <close>     设温度阈值（毫摄氏度）
  sconfig <n>                   切换场景
  sconfig-unlock                解除场景锁定，跟随系统
  scenario-map [n]              列场景映射表 / 反查编号对应文件
  scenario-now                  当前场景一致性 JSON（看 in_sync）
  scenariod-start               启动场景锁定守护
  scenariod-stop                停止场景锁定守护
  scenariod-status              场景守护状态 JSON
  backup | restore              备份/还原
  verify                        校验全部配置可解密
USAGE
        exit 1
        ;;
esac
