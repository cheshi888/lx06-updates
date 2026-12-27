# LX06 全盘审查-1 拉取与基线（2026-12-27 13:32-13:36 CST，只读）

> ⚠️ 基线在动：审查期间另一 agent 正在板上工作（ps 见 tone 测试/api 进程；btcast.conf/asound.conf 13:33 改、btcast/lx06delay.so 13:34 新增、音量 35→36、load 0.24→1.92）。以下为 13:32 快照，overlay hash 须在打包前复拉。

## 1. 设备基线
- 基座固件 v7.9（/etc/lx06_version=7.9，8821cs-only），热更新 version=8.2.3，last_result state=ok（10:32 apply），backup=8.2.2。
- 128MB 板（MemTotal 118760kB），up 4:56，/data 13.4M 用 50% 剩 6.3M，swap 用 ~20M。
- btcast：PULSE7MINI <mac>，output=dual（非 external），sync_vol=1，vol 35→36（未锁 10），btcastvol 同步跟随。dual asound 链仍 btcast_extvol→btcast_out(plug)，未走 btcast_raw（与台账「dual 媒体仍坏」一致）。
- incoming 仅留 8.2.1/8.2.2 包；8.2.3 包不在板上（本地 your_files 有，MD5 与台账一致）。

## 2. 今日热更新（台账 your_files/LX06-热更新台账-2026-12-24.md，包 MD5 逐一核对一致）
| 版本 | 内容要点 | 包MD5核对 | 板端日志 |
|---|---|---|---|
| 8.1重打 | min_base 8.1→7.9 重打，5文件 | 04c1e638… ✓ | 08:50 拒包→08:51 apply ok |
| 8.2 | 移动端布局+毫秒反馈+gzip+ubus硬超时+PULSE7MINI出声，13文件 | 40bfa29b… ✓ | 09:22 ok |
| 8.2.1 | asound生成器 btcast_raw 落地，14文件 | b023a756… ✓ | 09:25 ok |
| 8.2.2 | gzip ?gz=1 真生效，14文件 | 3bd03445… ✓ | 09:26 ok |
| 8.2.3 | 音量锁10%修复+sync，15文件 | 58568a6a… ✓ | 10:31 ok |
- 注：lx06-v5u/HOTUPDATE_LEDGER.md 是过期副本（止于 7.4.5），勿用。
- 台账称 8.2.1/8.2.2 PAGE_VER 已升，实测双树+板端 index PAGE_VER 仍 ="8.2"，而 api page_version=hotupdate version=8.2.3 → 每新会话多一次 ?v=8.2.3 reload（sessionStorage 防循环）。台账与实物不符，须修正或升 PAGE_VER。

## 3. Overlay 清单 vs 双源码树（核心未合并项）
- 双树 rootfs-v6 与 rootfs-v62 全量 diff -rq = 0，彼此完全一致；树版本三件套：lx06_version=8.1、PAGE_VER=8.2、HU_DEFAULT_BASE_VERSION=8.1、tools/hotupdate_baseline.json version=8.1（43文件）。
- 板端 overlay 30 文件全部 bind-mount 生效。13 文件与双树一致（已合并）：bluetooth、bluetooth_aplay、audio_bridge、audiobook_guard、ai_lib、features_lib、features2_lib、features3_lib、features4_lib、frp_lib、hotupdate_lib、net_lib、tools_lib。
- **17 文件板端≠双树（未合并，下一包若含同路径将被 merge 覆盖丢失）**：
  - 8.2.3 后直改 overlay（mtime 11:28-12:49，未打包未入台账，疑 v8.3 在研）：api(263594B,cdc12377)、index.html(415409B,a7eb11d5)、music_lib.sh(86032B,069a2492)、lx_source_lib.sh(53855B,2deba525)。此 4 文件与 8.2.3 manifest 也不一致 → manifest 已不能代表板端。
  - 8.2 前后直改/早期包累积（双树仍旧版）：auth.sh(12523 vs 11605)、lx_runner.js(17376 vs 17336)、dts_ctl.sh、wireless、miplay、pns、audio_arbiter、button_guard、gen-tts、ip_notify、mibrain_level、mico_ai_bridge、voip_helper（后 13 个多为小幅 +8~231B）。
  - 配套 /data/webui 直改脚本不在任何源码树：vol_apply_bg.sh、music_bt_watch.sh，及备份目录 opt_slow/vol_fast/music_fast/music_fix/ubus/v83_backup_20261227。
- manifest baseline_files 仍是 8.1 的 43 文件 hash，baseline_version 字段却写 8.2.2 → 基线账实不符，下个包的 superset/pending 判定不可信，须先重建 baseline（以板端 overlay 实测 hash 为准）。

## 4. 功能清单
- Web 16 页签：概览/媒体/网盘音乐/音频/AI与路由/网络/蓝牙/红外/服务/日志/功能/工具与扩展/扩展二/扩展三/系统更新/高级。
- API：dispatch 约 60 路由模式 + 子路由（music: source/chart/playlist/song/cloud 全套；features: eq/ir-scene/backup/health/buttons/led/podcast/audiobook/children；frp/hotupdate/airplay/snapcast/nodes/tools/features2-4）。写操作 route_is_write 门禁+POST+CSRF Origin/Sec-Fetch 检查。
- 服务页 svc_list 仅 9 项：dropbear/webui/adbd/bluetoothd/dnsmasq/nano_httpd/mediaplayer/miio_client/airplay/snapcast（实为 10 行含 snapcast）。板端实际监听：80 webui（疑似两个 httpd 进程）、5000 AirPlay、22 dropbear、8090 music_http、8092 lx_proxy、8888 nano_httpd、8899 mpas、53 dnsmasq、5037 adbd(localhost)。未运行：snapclient/mpd/snapserver/squeezelite/DLNA（无监听）。
- 功能开关：features2 11（mqtt/ble/announce/thermostat/whitenoise/replaygain/netwatch/pomodoro/ambled/blefind/linein）+features3 11（wakeword/voicecmd/hasat/spotify/squeeze/roomcal/offlinetts/voicemail/soundlevel/tonedetect/sip）+features4 9（asr/voiceprint/envsound/doa/karaoke/sleep/subtitle/matter/sos）=31，默认 enabled=0；板端 features2/3/4 配置目录全空 → 全部默认关、从未配置。AI tools 9 个。AI agents：deepseek/xiaozhi 两档（settings.conf 18 键）。
- 毫秒响应实测：板内 CGI ping 100-146ms、auth/status 131-181ms、home?gz=1 123-159ms（119KB）；经隧道 TTFB 0.59-1.02s，首页静态 / 415KB 无 gzip 1.6-4.9s。结论：前端乐观反馈可达 <50ms，但 CGI 本身百毫秒级、隧道秒级，「毫秒级」只能指前端反馈，不能宣称端到端。

## 5. 老坑回归门禁逐项核对
| 老坑 | 结果 | 证据 |
|---|---|---|
| flock -w | ✅ 过 | 双树+板端代码零 flock -w（仅注释）；全 flock -n 轮询。板端 busybox flock usage 确认无 -w。残留：features2/3/4 conf 锁用阻塞 flock 8（无超时，持锁进程卡死则 CGI 挂死） |
| busybox awk | ⚠️ 部分 | 无 gensub/区间正则；strftime/length(array) 板端实测可用。但 **stat 命令板端不存在**（PATH 内无，自定义 busybox 有 applet 未被调用）：conf_atomic.sh:46、lx_source_lib 榜单/歌单缓存、features3、music_lib 共 5 处 stat -c 恒失败 → ①atomic_write 权限保留失效，600 密钥 conf 写后变 644（靠 /data/webui 700 目录兜底）②榜单/歌单 30min 缓存 mtime=0 恒过期，每次回源（拖慢搜歌/榜单）。另 features3 裸 nc -w 板端 nc 不支持（features2 用自定义 busybox nc 是对的） |
| preset user 空 | ✅ 过 | 双树+板端 frp_preset.conf user 非空、600、MD5 018fef43 与 baseline 一致；frp_validate strict 已含 user |
| 权限 | ⚠️ 部分 | overlay 29 可执行+index 644 正确；password.hash/token/frp.conf/net.conf 600，/data/webui 700。双树 init.d/usr/bin 仅 SetUp.ini 非可执行（正常）。但上行 stat 失效使 atomic 写降级 644；lx_source_lib.sh 双树 777 过宽 |
| speexrate_best | ✅ 过 | 全树+板端 asound 均为 speexrate_medium，零 best |
| 音量锁 | ✅ 过 | vol 35→36 跟随、sync_vol=1、btcastvol 同步；代码无 10 上限（children cap 为用户功能，板端 children.conf 不存在=未启用）。vol_apply_bg.sh 默认值 10 仅为无参兜底，须防被无参调用 |
| 假成功 | ⚠️ 部分 | 服务动作 3s 回读、音量空回复回读、f2/f3/f4 conf 写后回读、btcast disconnect/forget 查结果——好。弱项：热更新 health 仅首页非空（不验 API/版本/PAGE_VER）；PAGE_VER 与台账不符未被门禁发现；manifest 与板端 overlay 已分叉仍显示 8.2.3 ok |
| overlay 覆盖 | ❌ 风险 | apply 为 merge（新包文件覆盖同路径、其余保留）：17 个未合并文件下个包同路径即被覆盖；backup 仅上一版；baseline 账实不符（见 §3）。打包前必须先拉板端 overlay 全量回合并双树+重建 baseline |

## 6. 断电重启不丢失：配置落盘与恢复
### 落 /data（持久，ubi）✅
- 热更新 overlay+manifest+version+backup；Web 密码/token/ssrf_allowlist；btcast.conf+asound.conf（开机 bluetooth init bind-mount+重连，DTS 占用时让行）；dts.conf（tas_limiter init restore）、tas_eq.conf/tas_limiter.conf/audio_gain.conf（各自 init apply）、eq_custom_*+active（features init 重应用）、loudness_enabled（guard 自启）；AI settings+agents；cloudmusic.conf/fav/queue、music_presets、music_sources（js+current/last_source）、/data/music；features2/3/4 各 conf、children/buttons/led/podcast/audiobook_timer（timer deadline 跨重启恢复）、ir_scenes、tools.conf；frp.conf/toml（preset 种子+.preset_seeded 防覆盖、autostart 门禁）；airplay_* / snapcast_* / ssh_disabled（服务页停=落盘禁用）；net.conf/net_last_ip、wifi（原厂 /data/wifi）、dlna dlnaswitch.cfg、volume_muted、reboot_count、clock_saved、services/*.conf+run_*.sh（mpd/snapserver/squeeze 自启）、lx06delay.so（btcast 目录）。
### 落 tmpfs（重启丢）分类
- 正确用 tmpfs：锁/pid/state/缓存（lx_search/chart/url cache、bt_scan_cache）、日志、临时文件、arbiter 状态、auth_fail 计数、frpc_inhibit（30min 抑制，重启清除属预期）、net_static_applied 标记、shairport-sync.conf（由 /data/airplay_* 生成）、cloudmusic/current.conf（派生）。
- **误存/风险清单（修复项）**：
  1. /tmp/music_last（上次播放）重启丢——若要续播须迁 /data。
  2. 新 vol 快路径 /tmp/lx06_vol_desired+lx06_vol_state：断电瞬间音量意图丢（btcast.conf vol 已落盘兜底，player 音量靠原厂恢复，未验证）。
  3. conf 写入无 sync：f2/f3_set_raw、feat_kv_set/feat_atomic_write、btcast_cfg_set 仅 tmp+rename+回读，无 sync 文件/目录（f4/frp/conf_atomic 有 sync）→ 断电紧随保存可能丢最后一笔。统一补 sync。
  4. stat 缺失致 atomic_write 降级 644（见 §5），与落盘安全相关。
  5. AI session.state 落 /data 持久——会话跨重启保留，隐私/过期须确认是否有意。
  6. /data 仅剩 6.3M 且 backup+incoming+多份 *_backup_20261227 占空间，配置写满时 atomic 写失败路径须门禁（ENOSPC 已有 frp compact 前例）。
- 恢复逻辑总评：主要设置均有开机 reapply/seed/自启门禁；未实测项：512MB 板、/data 清空后种子全链（FRP/密码/btcast）、player 音量跨断电、dual 输出恢复。

## 7. 未合并/待办汇总（打包前门禁）
1. 拉板端 17 文件+2 直改脚本回合并双树，逐文件确认是 v8.3 意图还是临时调试；重建 hotupdate_baseline.json（现 8.1）与 manifest baseline_files。
2. PAGE_VER 升至与 hotupdate version 一致或改 page_version 语义，台账更正。
3. stat 修复：统一改 /usr/libexec/webui/busybox stat 或 ls/date 替代，5 处；features3 nc -w 改自定义 busybox nc；lx_source_lib 777→755。
4. conf 写统一 sync（f2/f3/features/btcast）；music_last 迁 /data 或明确不续播。
5. 热更新 health 加强：验 /ping+auth/status page_version+overlay hash 与 manifest 一致，分叉即报警。
6. 清理板端 *_backup_20261227/incoming 旧包（须用户/另一 agent 确认，勿擅删）；双 httpd 进程核查。
