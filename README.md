# 温控管理 (thermal_manager)

针对小米 2304FPN6DC（Android 16 / API 36）的 mi_thermald 温控覆盖模块。
用 KSU/SukiSU 加载，提供加密配置读写、温度阈值自动放开充电限流、高温 WiFi 断网修复，以及 WebUI 可视化编辑。

- 模块 id：`thermal_manager`
- 作者：ccdsp
- 当前版本：v2.6（versionCode 260）

---

## 1. 它解决什么问题

这台机器的高温行为是三层叠加的，只改其中一层没用：

| 层 | 现象 | 本体 |
|---|---|---|
| 配置层 | 高温时 WiFi 被关、充电被限 | `/data/vendor/thermal/config/*.conf` 里的触发点 |
| 驱动层 | `charger_therm0` 超温后把 `temp_aware` 推到 9 | 内核节点 `/sys/class/power_debug/temp_aware` |
| 硬件层 | `temp_aware=9` 后 `input_current_limit` 被锁到 1.6~2A | 充电 IC 固件行为，只能靠写节点解 |

因此模块做了三件事：改配置、常驻守护盯 `temp_aware`、看门狗防守护被系统回收。

---

## 2. 核心机制

### 2.1 配置覆盖层

原厂配置在 `/odm/etc/thermal-*.conf`（42 个），是加密的。
模块把解密后的明文放一份到 `config/`，安装时推送到 `/data/vendor/thermal/config/`（41 个，本机没有的那一个跳过），`mi_thermald` 优先读这个目录。

推送时必须完整走一遍：

```
chattr -i target                      # 目标带 immutable 位
cp 源 target
chmod 0644 / chown root:system
chcon u:object_r:thermal_data_file:s0 # 缺这步 mi_thermald 静默不加载
chattr +i target
```

### 2.2 加密格式

`bin/thermalcrypt`（aarch64 静态）处理 `.conf`：

- 算法：AES-128-CBC + PKCS7
- key = IV = `thermalopenssl.h` 里的字符串
- 子命令：`dec` / `enc` / `chk` / `cat`

### 2.3 温度阈值回差

守护每轮读 `threshold.conf`：

```
OPEN=44000    # 毫摄氏度，>= 这个值放开
CLOSE=42000   # 毫摄氏度，<= 这个值收回
```

- 温度 `< CLOSE` → 写 `temp_aware=1`（放开）
- 温度 `> OPEN` → 写 `temp_aware=9`（限流）
- 落在 `CLOSE..OPEN` 之间 → 保持上一状态，避免边界抖动

校验：`CLOSE` 范围 25000–45000，`OPEN` 范围 25000–47000，且必须 `CLOSE < OPEN`。

`thresh-set` 的参数顺序是 **`<放开> <不放开>`**，别记反。

### 2.4 守护与看门狗

`tempaware_guard` 常驻轮询，`watchdog` 每 120 秒检查它是否还活着。

两个坑值得记下来：

1. **pid 取错**：`setsid nohup ... & echo $!` 拿到的是 `setsid` 的 pid，不是 guard 的。改成 guard 自己 `echo $$ > tempaware.pid`。
2. **cgroup 回收**：从 WebUI 启动的进程落在 app cgroup 里，页面一关整组被杀。启动后必须把 pid 写进 `/dev/cpuctl/system/tasks` 与 `/dev/cpuset/system-background/tasks`。

### 2.5 场景锁定

`/sys/class/thermal/thermal_message/sconfig` 决定 `mi_thermald` 读 `thermal-odm-map.conf` 里的哪一条，
进而决定 `/data/vendor/thermal/decrypt.txt` 的内容。实测对应关系：

```
sconfig=0  -> thermal-normal.conf      decrypt md5 = 388be545...
sconfig=50 -> thermal-per-normal.conf  decrypt md5 = 29774059...
```

`scenariod` 每 10 秒读一次 `scenario.lock`，把 `sconfig` 钉死在锁值上。

**最关键的一个坑：`mi_thermald` 只在 `sconfig` 数值发生变化时才重读配置。**
写同一个值等于什么都没做。开机时 `sconfig` 已经是持久化后的值，`mi_thermald` 启动却按默认加载了 `normal.conf`，
此时节点值对得上、配置却是错的。旧版只比节点值，永远发现不了。

正确做法是**按内容判定 + 强制重载**：

```
期望 md5 = thermalcrypt dec /data/vendor/thermal/config/<目标conf> | md5sum
实际 md5 = md5sum /data/vendor/thermal/decrypt.txt
不一致 -> 写一个别的合法场景号，再写回锁值（制造数值跳变）
```

判定标准只有一个：`scenario-now` 里的 `in_sync:1`。节点值等于锁值不算生效。

`scenariod` 跑在 `/system` cgroup，且读锁必须用 `dd`：ksu 域读 `adb_data_file` 时 `cat`/`head` 会被 SELinux 拒。

---

## 3. 目录结构

```
thermal_manager/
├── module.prop          模块元信息
├── customize.sh         安装脚本（备份 /odm/etc 的 42 个原厂配置）
├── service.sh           开机推送配置、拉起守护与看门狗
├── uninstall.sh         卸载：停进程 → 解锁 → 还原 → 清数据
├── action.sh            动作按钮，跳 WebUI 深链
├── bin/
│   └── thermalcrypt     加解密工具
├── tools/
│   └── thermalctl.sh    17 个子命令的 CLI
├── config/              41 个明文 conf
├── webroot/
│   └── index.html       单文件 WebUI（全部内联，无外部依赖）
└── docs/
    ├── CONFIG.md        配置项逐项说明
    ├── WEBUI.md         WebUI 使用说明
    ├── WEBUI-API.md     WebUI ↔ thermalctl 协议
    └── DAEMON-FIX.md    守护进程三个坑的完整排查记录
```

---

## 4. thermalctl.sh 命令

```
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
sconfig <n>                   切换场景（含强制重载）
sconfig-unlock                解除场景锁，跟随系统
scenario-map [n]              列出映射表 / 查单个场景号对应 conf
scenario-now                  当前场景一致性 JSON（看 in_sync）
scenariod-start|stop|status   场景锁定守护控制
backup | restore              备份/还原
verify                        校验全部配置可解密
```

场景相关要点：

- `sconfig <n>` 不只是写节点，它会同时写 `scenario.lock`，并在 `decrypt.txt` 内容与目标 conf 不一致时自动制造一次数值跳变强制重载。
- `scenario-now` 的 `in_sync` 是**唯一可靠**的生效判据，它比对 `decrypt.txt` 的 md5 与目标 conf 解密结果的 md5。节点值对得上不代表配置生效。
- 场景映射表在 `/data/adb/thermal-manager/odm-map.txt`，格式 `[场景号:conf文件名]`。

温度单位注意：`power_supply/battery/temp` 是 0.1°C，`thermal_zone/*/temp` 是 0.001°C，两者差 100 倍。`runtime` 返回的 `batt_temp` 用毫摄氏度统一。

---

## 5. 安装与卸载

安装：KSU 管理器里刷 zip，或

```sh
adb push thermal_manager.zip /sdcard/
# 管理器内安装后重启
```

`customize.sh` 会从 `/odm/etc` 备份 42 个原厂配置到 `/data/adb/thermal-manager/orig_backup`，并在 `.source` 里记录来源路径。

**不要**从 `/data/vendor/thermal/config` 备份，那个目录可能已经被本模块改过。

卸载顺序不能变：

1. 停看门狗（先停它，否则中途会把守护重新拉起来）
2. 停守护
3. `chattr -i` 解锁 41 个文件
4. 从 `orig_backup` 还原 42 个
5. 清空 `/data/adb/thermal-manager`

没有备份时直接删覆盖层目录，`mi_thermald` 会回落 `/odm/etc`。注意这会让 WiFi 修复和充电放宽一起失效。

---

## 6. 排障

```sh
# 守护状态
su -c 'sh /data/adb/modules/thermal_manager/tools/thermalctl.sh daemon-status'

# 当前阈值
su -c 'sh /data/adb/modules/thermal_manager/tools/thermalctl.sh thresh-get'

# 设备实际生效的配置（以这个为准，不看 config/）
su -c 'cat /data/vendor/thermal/decrypt.txt'

# 三个日志
/data/adb/thermal-manager.log          模块级
/data/adb/thermal-manager/tempaware.log 守护
/data/adb/thermal-manager/watchdog.log  看门狗
```

判断限流是否真的放开，看 `input_current_limit`，不要看 `temp_aware` 本身。
另外必须在 SOC < 60% 时测，接近满电时处于 CV 收尾阶段，`iil` 归零是正常现象，不能作为判据。

---

## 7. 版本历史

### v2.6 (versionCode 260)

- **修复** 开机后场景锁定了但配置没生效。现象：`sconfig=50`、`scenario.lock=50`，`/data/vendor/thermal/decrypt.txt` 却是 `thermal-normal.conf` 的内容（md5 `388be545`），`scenario-now` 输出 `in_sync:0`。
  根因：**`mi_thermald` 只在 `sconfig` 数值发生变化时才重读配置**。开机时 `sconfig` 已是持久化的 `50`，服务启动却按默认加载了 `normal.conf`；旧版 `scenariod` 只比较节点值（`cur == want` 就跳过），永远发现不了内容不对。
  实测证据：写 `0` → decrypt 变 normal；再写 `0` → mtime 不变（不重载）；写 `50` → 变 per-normal。
  修法：`scenariod` 增加**内容级校验 + 强制重载**。每轮用 `thermalcrypt dec` 解出目标 conf 的期望 md5，与 `decrypt.txt` 实际 md5 比对，不一致就写一个**别的合法场景号**再写回锁值，制造数值跳变逼 `mi_thermald` 重读。
- **修复** `calc_exp` 参数类型错误。原实现把**场景号**当文件名传进去（`[ -f .../config/50 ]` 必然为假），自愈逻辑静默失效、日志连一行都不打。改为先经 `scene_file()` 从内存映射表查出 conf 文件名再解密。
- **修复** `thermalctl.sh sconfig <n>` 撞同一个坑：节点本来就是这个值时，写一次不触发重载，命令却报 `locked=1`。现在同样做内容比对并按需强制重载。
- **优化** `scenariod` 的 md5 校验带缓存（`_last_act`/`_last_ok`），内容未变且已同步时跳过 `thermalcrypt` 解密，避免每 10 秒解一次 4KB。
- 版本号 250 → 260。

### v2.5 (versionCode 250)

- **新增** 场景锁定守护 `tools/scenariod.sh`。读 `/data/adb/thermal-manager/scenario.lock`，把 `sconfig` 钉死在指定场景号，每 10 秒复查一次，跑在 `/system` cgroup。
- **新增** `data/odm-map.txt`（167 条场景映射），随模块安装到 `/data/adb/thermal-manager/odm-map.txt`。
- **新增** `thermalctl.sh` 子命令：`sconfig-unlock`、`scenario-map [n]`、`scenario-now`、`scenariod-start/stop/status`。
- **修复** ksu 域下 `cat`/`head` 读 `adb_data_file` 被 SELinux 拒绝（`Permission denied`），但 `dd`/`od` 走 `read(2)` 能读。锁文件、映射表的读取全部改用 `dd`。这是「读锁失败→守护锁到 0」的根因。
- `service.sh` 启动 `scenariod`；`uninstall.sh` 先停 `scenariod` 再停看门狗和守护；`pack.sh` 纳入 `data/` 目录。

### v2.4 (versionCode 240)

- **修复** WebUI 顶栏被系统状态栏遮挡。`env(safe-area-inset-top)` 在 KSU WebView 里常返回 0，原来只剩 12px padding，标题被压住。改为 CSS 变量 + `max()` 兜底，另加 JS 探针实测真实安全区。
- **修复** `service.sh` 关键文件缺失时静默降级。原逻辑 `config` 目录丢了仍打印 `config pushed: 0 files` 然后 `service done`，`thermalctl.sh` 丢了整段跳过，日志看上去一切正常。现在引入失败计数，任何关键步骤失败都会打 `ERROR:` 并以 `service FAILED` 收尾。
- **修复** 守护启动后不校验存活。原来只打 `tempaware daemon: started`，现在读 pid 文件并确认进程存在，否则报错。
- **修复** 看门狗启动判断。原来 pid 文件没写出来也报 `started`，现在区分「没写 pid」和「写了但进程已死」。
- **新增** `pack.sh` 白名单打包，杜绝 `docs/`、`src/`、`.git` 混进安装包。
- 版本号 230 → 240。

### v2.3 (versionCode 230)

- **修复** 守护 pid 取错。`setsid` 会 fork，启动方的 `$!` 不是 guard 的 pid，导致 `daemon-status` 误判。改为 guard 自己写 pid。
- **修复** WebUI 启动的守护落在 app cgroup，页面关闭即被回收。启动后迁入 `/system` cgroup，日志记录实际 cgroup。
- **修复** WebUI 保存阈值时误重启守护。改为只写文件，守护下一轮自读，提示「5 秒内生效」。
- **新增** 看门狗，每 120 秒自查，守护死亡自动拉起。
- **修复** `service.sh` 的 `MODDIR=${0%/*}` 在 `$0` 无斜杠时解析错误。
- **修复** `[ -x "$CTL" ]` 改为 `[ -f ]` + `chmod 755`。zip 解压后文件默认无执行位，用 `-x` 判断会静默跳过整段。
- **修复** `uninstall.sh` 改为按 pid 文件 + `/proc/*/cmdline` 精确匹配，禁用 `pkill -f`（会误杀自身 su shell）。
- 新增 `docs/DAEMON-FIX.md`。

### v2.2 (versionCode 220)

- 清除「还原 CPU 频率表」功能（该机型无对应节点，纯噪音）。
- 新增 `docs/WEBUI-API.md`，明确 WebUI 与 `thermalctl.sh` 的调用协议。
- `pack.sh` 改为白名单。
- 重做安装与卸载流程。
- 去掉 `thermal-engine` 相关日志噪音（本机只有 `mi_thermald`）。
- WebUI 中文说明改为内联，避免 `file://` 下外部脚本被拦。

### v2.1 及更早

- WiFi 高温断网修复：`WIFI-LIMIT trig=41348 clr=39348`，覆盖 4k / camera / phone / videochat 及对应 newcharger 共 8 个文件。
- 充电放宽：`MONITOR-BAT` 触发点 38 → 46.5°C、target 4500 → 400mA；`SIC-BAT max` 抬到 15600。
- 建立加密配置读写链路（`thermalcrypt`）。

---

## 8. 已知坑

- `/root/workspace` 在某些环境里是软链接，往它下面 `rm -rf` 会打穿到真实目录。
- 推送 `config/` 目录会多套一层 `config/config`，要推 `config/*`。
- 清空 config 会让 `mi_thermald` 回落 `/odm`，所有修复失效。
- `temp_aware` 写 0 无效，要写 1。
- 外部 `<script src>` 在 WebView `file://` 下被拦，必须内联。
- `ksu.exec` 第三个参数必须传全局函数名字符串。
- `/sdcard` 是 noexec，二进制必须放 `/data/adb/modules/<id>/`。
- **`mi_thermald` 只在 `sconfig` 数值变化时才重载配置**。写同一个值等于什么都没做，`decrypt.txt` 不会刷新。判断是否生效只能比对 `decrypt.txt` 的 md5，不能只看节点值。
- **ksu 域 `u:r:ksu:s0` 读 `adb_data_file` 时 `cat`/`head`/`grep` 可能被 SELinux 拒绝，`dd`/`od` 可以**。读 `scenario.lock`、`odm-map.txt` 必须用 `dd`，否则读锁静默失败。
- `scenario.lock` 内容为纯数字才锁定；空文件或非数字表示跟随系统，不要用空文件表示「锁 0」。
- 别用 `sh -x 死循环脚本 | head` 这种接法，`head` 退出后管道断开、脚本行为不可控，会把终端搞死。调试循环体要么加最大轮次，要么用 `timeout`。
