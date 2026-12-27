#!/bin/sh
# LX06 v6.5 features2 backend (batch 1). Source this file.
# Unified interface (all print one JSON object):
#   features2_status_json
#   features2_config_get <feature>
#   features2_config_set <feature> k=v [k=v...]     (validated, readback)
#   features2_action <feature> <action> [args...]
#   announce_event <level> <text>                   (HTTP trigger entry)
#   features2_daemon                                (periodic worker)
# Config: $F2_DIR/<feature>.conf (default /data/webui/features2),
# every feature defaults to enabled=0. Failures are explicit JSON
# errors (never fake success); missing binaries report binary_missing.
#
# Device binary reality (checked in rootfs): NO mosquitto_pub/sub,
# NO sox, NO ffmpeg. Present: nc, hcitool, hcidump, arecord, aplay,
# wpa_cli, ping, amixer, ubus, audio_arbiter, irctl.
#  - MQTT publish: minimal MQTT 3.1.1 over nc when mosquitto_pub absent.
#  - White noise: awk-synthesised WAV loop (no sox/ffmpeg needed).
#  - ReplayGain: requires ffmpeg volumedetect -> binary_missing w/o it.

F2_DIR="${F2_DIR:-/data/webui/features2}"
F2_TMP="${F2_TMP:-/tmp}"
F2_DATA="${F2_DATA:-/data/webui}"
F2_FEATURES="mqtt ble announce thermostat whitenoise replaygain netwatch pomodoro ambled blefind linein"
F2_LED_NODES="${F2_LED_NODES:-/sys/devices/i2c-0/0-003a/led_rgb /sys/devices/i2c-0/0-0023/led_rgb}"
F2_PCM_STATUS="${F2_PCM_STATUS:-/proc/asound/card0/pcm2p/sub0/status}"
F2_FEATURES_LIB="${F2_FEATURES_LIB:-/usr/libexec/webui/features_lib.sh}"
F2_ARBITER="${F2_ARBITER:-audio_arbiter}"

f2_ensure() { mkdir -p "$F2_DIR" "$F2_TMP/features2" 2>/dev/null; }
f2_now() { date +%s 2>/dev/null; }
f2_log() { mkdir -p "$F2_TMP/features2" 2>/dev/null; logger -t lx06-features2 "$1" 2>/dev/null; printf '%s %s\n' "$(f2_now)" "$1" >> "$F2_TMP/features2/features2.log" 2>/dev/null; }
f2_jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n\t' '   '; }
f2_bool() { [ "$1" = "1" ] && printf 'true' || printf 'false'; }
f2_ok() { printf '{"ok":true,"message":"%s","data":%s}\n' "$(f2_jesc "$1")" "${2:-null}"; }
f2_err() { printf '{"ok":false,"error":"%s","code":"%s"}\n' "$(f2_jesc "$1")" "${2:-error}"; return 1; }
f2_is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) [ "${#1}" -le 10 ] ;; esac; }
f2_is_num() { printf '%s' "$1" | grep -qE '^-?[0-9]+(\.[0-9]+)?$'; }
f2_in_range() { # <val> <min> <max> (numeric, awk compare)
  f2_is_num "$1" && awk -v v="$1" -v a="$2" -v b="$3" 'BEGIN{exit !(v>=a && v<=b)}'
}
f2_mac_ok() { printf '%s' "$1" | grep -qiE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'; }
f2_have() { command -v "$1" >/dev/null 2>&1; }
f2_timeout() { # <secs> cmd... (busybox timeout needs -t, GNU rejects it)
  _tos="$1"; shift
  if timeout -t 1 true 2>/dev/null; then timeout -t "$_tos" "$@"; else timeout "$_tos" "$@"; fi
}

f2_conf() { printf '%s/%s.conf' "$F2_DIR" "$1"; }
f2_get() { # <feature> <key> [default]
  _fgv=""; [ -f "$(f2_conf "$1")" ] && _fgv=$(sed -n "s/^$2=//p" "$(f2_conf "$1")" 2>/dev/null | head -1)
  if [ -n "$_fgv" ]; then printf '%s' "$_fgv"; else printf '%s' "${3:-}"; fi
}
f2_set_raw() { # <feature> <key> <value> atomic + readback
  case "$2" in ''|*[!A-Za-z0-9_]*) return 1 ;; esac
  f2_ensure; _srf=$(f2_conf "$1"); _srv=$(printf '%s' "$3" | tr -d '\r\n')
  _srt="$_srf.tmp.$$"
  : > "$_srt" 2>/dev/null && chmod 600 "$_srt" 2>/dev/null || return 1
  # serialize read-modify-write across CGI/daemon/parallel writers
  exec 8>"$_srf.lock" 2>/dev/null || return 1
  _fl_n=0
  while ! flock -n 8 2>/dev/null; do
    _fl_n=$((_fl_n + 1))
    if [ "$_fl_n" -ge 50 ]; then exec 8>&-; return 1; fi
    sleep 0.1 2>/dev/null || sleep 1
  done
  { [ -f "$_srf" ] && grep -v "^$2=" "$_srf" 2>/dev/null; printf '%s=%s\n' "$2" "$_srv"; } > "$_srt" 2>/dev/null \
    && mv -f "$_srt" "$_srf" 2>/dev/null
  _src=$?
  [ "$_src" = "0" ] && { sync "$_srf" 2>/dev/null || sync 2>/dev/null; }
  [ "$_src" = "0" ] && [ "$(f2_get "$1" "$2")" = "$_srv" ]; _src=$?
  [ "$_src" = "0" ] || rm -f "$_srt" 2>/dev/null
  flock -u 8 2>/dev/null; exec 8>&-
  return $_src
}
f2_enabled() { [ "$(f2_get "$1" enabled 0)" = "1" ]; }
f2_state_get() { _sgv=""; [ -f "$F2_TMP/features2/$1.state" ] && _sgv=$(sed -n "s/^$2=//p" "$F2_TMP/features2/$1.state" 2>/dev/null | head -1); printf '%s' "${_sgv:-${3:-}}"; }
f2_state_set() {
  f2_ensure; _ssf="$F2_TMP/features2/$1.state"; _sst="$_ssf.tmp.$$"
  { [ -f "$_ssf" ] && grep -v "^$2=" "$_ssf" 2>/dev/null; printf '%s=%s\n' "$2" "$(printf '%s' "$3" | tr -d '\r\n')"; } > "$_sst" 2>/dev/null \
    && mv -f "$_sst" "$_ssf" 2>/dev/null || { rm -f "$_sst" 2>/dev/null; return 1; }
  [ "$(f2_state_get "$1" "$2")" = "$3" ]
}
f2_pid_alive() { # <pidfile> -> pid
  _p=$(cat "$1" 2>/dev/null); case "$_p" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$_p" 2>/dev/null || return 1; printf '%s' "$_p"
}

# ---- config schema: defaults (enabled=0 everywhere) ----
f2_defaults() {
  case "$1" in
  mqtt) cat <<'EOF'
enabled=0
broker=
port=1883
user=
pass=
topic_prefix=lx06
client_id=lx06-speaker
ha_discovery=1
publish_interval=60
EOF
    ;;
  ble) cat <<'EOF'
enabled=0
scan_seconds=15
interval=300
hci=hci0
EOF
    ;;
  announce) cat <<'EOF'
enabled=0
vol_info=40
vol_warn=60
vol_alert=85
night_start=23
night_end=7
night_vol_cap=25
ducking=1
duck_level=30
EOF
    ;;
  thermostat) cat <<'EOF'
enabled=0
target_temp=26
hysteresis=1
source=ble
sensor_mac=
manual_temp=
mode=cool
ir_scene_cool=
ir_scene_heat=
ir_scene_off=
check_interval=120
EOF
    ;;
  whitenoise) cat <<'EOF'
enabled=0
kind=pink
volume=30
timer_minutes=0
fade_seconds=30
EOF
    ;;
  replaygain) cat <<'EOF'
enabled=0
music_dir=/data/music
target_db=-14
max_offset_db=12
EOF
    ;;
  netwatch) cat <<'EOF'
enabled=0
interval=60
fail_threshold=3
dns_target=223.5.5.5
gateway=
iface=wlan0
reconnect=1
EOF
    ;;
  pomodoro) cat <<'EOF'
enabled=0
work_minutes=25
break_minutes=5
cycles=4
led=1
voice=1
EOF
    ;;
  ambled) cat <<'EOF'
enabled=0
source=temp
sensor_mac=
brightness=60
interval=30
EOF
    ;;
  blefind) cat <<'EOF'
enabled=0
mac=
scan_seconds=10
voice=1
EOF
    ;;
  linein) cat <<'EOF'
enabled=0
mode=file
device=default
http_port=18080
max_minutes=30
max_mb=200
out_dir=
EOF
    ;;
  *) return 1 ;;
  esac
}
f2_feature_ok() { case " $F2_FEATURES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

f2_validate() { # <feature> <key> <value> -> 0 ok, else prints reason
  _vaf="$1"; _vak="$2"; _vav="$3"
  f2_defaults "$_vaf" | grep -q "^${_vak}=" || { printf 'unknown key %s for %s' "$_vak" "$_vaf"; return 1; }
  case "$_vak" in
    enabled|ha_discovery|ducking|reconnect|led|voice)
      case "$_vav" in 0|1) ;; *) printf '%s must be 0 or 1' "$_vak"; return 1 ;; esac ;;
    port|http_port)
      f2_in_range "$_vav" 1 65535 || { printf '%s out of range' "$_vak"; return 1; }
      if [ "$_vak" = "http_port" ]; then
        _vrp=$(f2_reserved_port "$_vav")
        [ -z "$_vrp" ] || { printf '端口 %s 与本机已占用服务冲突：%s，请换一个本地监听端口（保存已拒绝，未落盘）' "$_vav" "$_vrp"; return 1; }
      fi ;;
    publish_interval|interval|check_interval) f2_in_range "$_vav" 5 86400 || { printf '%s out of range 5..86400' "$_vak"; return 1; } ;;
    scan_seconds) f2_in_range "$_vav" 3 120 || { printf 'scan_seconds out of range 3..120'; return 1; } ;;
    vol_info|vol_warn|vol_alert|night_vol_cap|duck_level|volume|brightness)
      f2_in_range "$_vav" 0 100 || { printf '%s out of range 0..100' "$_vak"; return 1; } ;;
    night_start|night_end) f2_in_range "$_vav" 0 23 || { printf '%s out of range 0..23' "$_vak"; return 1; } ;;
    target_temp) f2_in_range "$_vav" 10 35 || { printf 'target_temp out of range 10..35'; return 1; } ;;
    hysteresis) f2_in_range "$_vav" 0.2 5 || { printf 'hysteresis out of range 0.2..5'; return 1; } ;;
    manual_temp) [ -z "$_vav" ] || f2_in_range "$_vav" -20 60 || { printf 'manual_temp out of range'; return 1; } ;;
    source)
      case "$_vaf" in
        thermostat) case "$_vav" in ble|manual) ;; *) printf 'source must be ble/manual'; return 1 ;; esac ;;
        ambled) case "$_vav" in temp|air|play) ;; *) printf 'source must be temp/air/play'; return 1 ;; esac ;;
      esac ;;
    mode)
      case "$_vaf" in
        thermostat) case "$_vav" in cool|heat|auto) ;; *) printf 'mode must be cool/heat/auto'; return 1 ;; esac ;;
        linein) case "$_vav" in file|http) ;; *) printf 'mode must be file/http'; return 1 ;; esac ;;
      esac ;;
    kind) case "$_vav" in pink|rain|white) ;; *) printf 'kind must be pink/rain/white'; return 1 ;; esac ;;
    sensor_mac|mac) [ -z "$_vav" ] || f2_mac_ok "$_vav" || { printf '%s must be a MAC <mac>' "$_vak"; return 1; } ;;
    timer_minutes|max_minutes) f2_in_range "$_vav" 0 1440 || { printf '%s out of range 0..1440' "$_vak"; return 1; } ;;
    fade_seconds) f2_in_range "$_vav" 0 600 || { printf 'fade_seconds out of range'; return 1; } ;;
    work_minutes|break_minutes) f2_in_range "$_vav" 1 240 || { printf '%s out of range 1..240' "$_vak"; return 1; } ;;
    cycles) f2_in_range "$_vav" 1 24 || { printf 'cycles out of range 1..24'; return 1; } ;;
    fail_threshold) f2_in_range "$_vav" 1 20 || { printf 'fail_threshold out of range'; return 1; } ;;
    target_db) f2_in_range "$_vav" -30 0 || { printf 'target_db out of range -30..0'; return 1; } ;;
    max_offset_db) f2_in_range "$_vav" 0 24 || { printf 'max_offset_db out of range'; return 1; } ;;
    max_mb) f2_in_range "$_vav" 1 4096 || { printf 'max_mb out of range'; return 1; } ;;
    broker|gateway|dns_target)
      case "$_vav" in *[!A-Za-z0-9._:-]*) printf '%s has invalid characters' "$_vak"; return 1 ;; esac ;;
    topic_prefix|client_id|hci|iface|device)
      case "$_vav" in *[!A-Za-z0-9_/-]*) printf '%s has invalid characters' "$_vak"; return 1 ;; esac ;;
    ir_scene_cool|ir_scene_heat|ir_scene_off)
      # scene names may be Chinese (features_lib hex-encodes them);
      # only path/control characters are unsafe here
      case "$_vav" in */*|*\\*|*..*) printf '%s has invalid characters' "$_vak"; return 1 ;; esac
      [ "${#_vav}" -le 64 ] || { printf '%s too long' "$_vak"; return 1; } ;;
    music_dir|out_dir)
      case "$_vav" in ''|/*) ;; *) printf '%s must be an absolute path' "$_vak"; return 1 ;; esac
      case "$_vav" in *'..'*) printf '%s must not contain ..' "$_vak"; return 1 ;; esac ;;
    user) [ "${#_vav}" -le 128 ] || { printf 'user too long'; return 1; } ;;
    pass) [ "${#_vav}" -le 256 ] || { printf 'pass too long'; return 1; } ;;
  esac
  [ "${#_vav}" -le 512 ] || { printf 'value too long'; return 1; }
  return 0
}

features2_config_get() { # <feature> -> JSON (pass masked)
  f2_feature_ok "$1" || { f2_err "unknown feature: $1" unknown_feature; return 1; }
  _cgout=""; _cgfirst=1
  _cgdefs=$(f2_defaults "$1")
  for _cgk in $(printf '%s\n' "$_cgdefs" | sed -n 's/^\([A-Za-z0-9_]*\)=.*/\1/p'); do
    _cgdef=$(printf '%s\n' "$_cgdefs" | sed -n "s/^${_cgk}=//p" | head -1)
    _cgv=$(f2_get "$1" "$_cgk" "$_cgdef")
    if [ "$_cgk" = "pass" ] && [ -n "$_cgv" ]; then _cgv="********"; fi
    [ "$_cgfirst" = "1" ] && _cgfirst=0 || _cgout="$_cgout,"
    case "$_cgv" in
      ''|*[!0-9.-]*|.*|*-*.*) _cgout="$_cgout\"$_cgk\":\"$(f2_jesc "$_cgv")\"" ;;
      *) if f2_is_num "$_cgv"; then _cgout="$_cgout\"$_cgk\":$_cgv"; else _cgout="$_cgout\"$_cgk\":\"$(f2_jesc "$_cgv")\""; fi ;;
    esac
  done
  printf '{"ok":true,"data":{"feature":"%s","config":{%s}}}\n' "$1" "$_cgout"
}

features2_config_set() { # <feature> k=v...
  _csf="$1"; shift
  f2_feature_ok "$_csf" || { f2_err "unknown feature: $_csf" unknown_feature; return 1; }
  [ $# -ge 1 ] || { f2_err "no k=v given" bad_args; return 1; }
  for _cgkv in "$@"; do
    case "$_cgkv" in *=*) ;; *) f2_err "bad argument: $_cgkv (want k=v)" bad_args; return 1 ;; esac
    _cgk="${_cgkv%%=*}"; _cgv="${_cgkv#*=}"
    _cswhy=$(f2_validate "$_csf" "$_cgk" "$_cgv") || { f2_err "$_cswhy" invalid_config; return 1; }
  done
  _csnewen=$(f2_get "$_csf" enabled 0)
  for _cgkv in "$@"; do case "$_cgkv" in enabled=*) _csnewen="${_cgkv#enabled=}" ;; esac; done
  if [ "$_csnewen" = "1" ]; then
    _csmiss=""
    case "$_csf" in
      replaygain) f2_have ffmpeg || _csmiss="ffmpeg" ;;
      ble|blefind) f2_have hcitool || _csmiss="hcitool"; f2_have hcidump || _csmiss="${_csmiss:+$_csmiss,}hcidump" ;;
      linein) f2_have arecord || _csmiss="arecord" ;;
      whitenoise) f2_have aplay || _csmiss="aplay" ;;
    esac
    if [ -n "$_csmiss" ]; then
      f2_err "无法启用：缺少二进制 $_csmiss（未安装），enabled 未落盘；请先安装后再启用" binary_missing; return 1
    fi
  fi
  if [ "$_csf" = "mqtt" ]; then
    _csen=$(f2_get mqtt enabled 0); _csbr=$(f2_get mqtt broker "")
    for _cgkv in "$@"; do case "$_cgkv" in enabled=*) _csen="${_cgkv#enabled=}" ;; broker=*) _csbr="${_cgkv#broker=}" ;; esac; done
    if [ "$_csen" = "1" ] && [ -z "$_csbr" ]; then f2_err "启用 MQTT 前请先填写 broker 地址" invalid_config; return 1; fi
  fi
  if [ "$_csf" = "blefind" ]; then
    _csen=$(f2_get blefind enabled 0); _csmac=$(f2_get blefind mac "")
    for _cgkv in "$@"; do case "$_cgkv" in enabled=*) _csen="${_cgkv#enabled=}" ;; mac=*) _csmac="${_cgkv#mac=}" ;; esac; done
    if [ "$_csen" = "1" ] && [ -z "$_csmac" ]; then f2_err "启用蓝牙找物前请先填写设备 MAC" invalid_config; return 1; fi
  fi
  for _cgkv in "$@"; do
    _cgk="${_cgkv%%=*}"; _cgv="${_cgkv#*=}"
    f2_set_raw "$_csf" "$_cgk" "$_cgv" || { f2_err "config write/readback failed: $_cgk" write_failed; return 1; }
  done
  _cslog=""; for _cgkv in "$@"; do
    case "$_cgkv" in pass=*) _cslog="$_cslog pass=********" ;; *) _cslog="$_cslog $_cgkv" ;; esac
  done
  f2_log "config $_csf updated:$_cslog"
  features2_config_get "$_csf"
}

# ---- shared device helpers ----
f2_vol_get() { # notifyvol raw 0-255 -> percent, empty if unknown
  f2_have amixer || return 1
  _r=$(amixer get notifyvol 2>/dev/null | awk '/Front Left:/{print $3; exit}')
  case "$_r" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' $((_r * 100 / 255))
}
f2_vol_set() { # <percent 0-100> with readback
  f2_have amixer || return 1
  _raw=$(($1 * 255 / 100))
  amixer sset notifyvol "$_raw" >/dev/null 2>&1 || return 1
  amixer sset mysoftvol "$_raw" >/dev/null 2>&1
  _now=$(f2_vol_get) || return 1
  awk -v a="$_now" -v b="$1" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(d<=2)}'
}
f2_playing() { [ -r "$F2_PCM_STATUS" ] && grep -q '^state:[[:space:]]*RUNNING' "$F2_PCM_STATUS" 2>/dev/null; }
f2_tts() { # <text> stock TTS via ubus (needs network on device)
  f2_have ubus || { printf 'binary_missing:ubus'; return 1; }
  # 占用归因：独占源占用时语音引擎已被仲裁暂停，TTS 必失败，
  # 直接点名占用源，不报含糊的 tts_failed。
  if f2_have "$F2_ARBITER"; then
    _th=$("$F2_ARBITER" holder 2>/dev/null)
    case "$_th" in
      ap|sc|squeeze|mpd|bt|karaoke|dlna|features|test)
        printf '语音播报失败：扬声器正被「%s」占用，语音引擎已暂停，请先停止该占用源' "$("$F2_ARBITER" label "$_th" 2>/dev/null)"
        return 1 ;;
    esac
  fi
  _pay="{\"text\":\"$(f2_jesc "$1")\",\"save\":0}"
  _out=$(f2_timeout 12 ubus call mibrain text_to_speech "$_pay" 2>&1); _rc=$?
  _code=$(printf '%s' "$_out" | tr -d '\n\t\r ' | sed -n 's/.*"code":\([-0-9]*\).*/\1/p')
  if [ "$_code" = "0" ]; then return 0; fi
  printf 'tts_failed rc=%s %s' "$_rc" "$(printf '%s' "$_out" | tr '\n' ' ' | cut -c1-120)"
  return 1
}
f2_led_node() {
  for _n in $F2_LED_NODES; do [ -w "$_n" ] && { printf '%s' "$_n"; return 0; }; done
  return 1
}
f2_led_write() { # <r> <g> <b> same format as led_guard (18 leds)
  _node=$(f2_led_node) || return 1
  _rgb=$(printf '0x%02x%02x%02x' "$1" "$2" "$3")
  _i=0
  while [ "$_i" -lt 18 ]; do
    printf '%s %s\n' "$_i" "$_rgb" > "$_node" 2>/dev/null || return 1
    _i=$((_i + 1))
  done
  return 0
}
f2_ir_scene_run() { # <scene name> via features_lib worker if present
  [ -n "$1" ] || { printf 'no_scene_configured'; return 1; }
  [ -f "$F2_FEATURES_LIB" ] || { printf 'features_lib_missing'; return 1; }
  ( . "$F2_FEATURES_LIB" 2>/dev/null
    feat_name_ok "$1" || exit 2
    [ -f "$(feat_ir_scene_file "$1")" ] || exit 3
    feat_ir_run_worker "$1" ) >/dev/null 2>&1
  case $? in
    0) return 0 ;;
    2) printf 'bad_scene_name'; return 1 ;;
    3) printf 'scene_not_found:%s' "$1"; return 1 ;;
    *) printf 'ir_scene_failed:%s' "$1"; return 1 ;;
  esac
}
f2_arbiter() { # acquire|release <src> [owner] [soft]
  f2_have "$F2_ARBITER" || return 0
  "$F2_ARBITER" "$1" "$2" "${3:-features2}" "$4" >/dev/null 2>&1
}
f2_arbiter_acquire() { # <src> <owner> [soft]
  f2_have "$F2_ARBITER" || return 0
  _f2ao=$("$F2_ARBITER" acquire "$1" "$2" "$3" 2>/dev/null); _f2arc=$?
  if [ "$_f2arc" = "2" ]; then
    _f2al=$(printf '%s' "$_f2ao" | sed -n 's/^holder_label=//p' | head -1)
    printf '扬声器正被「%s」占用，本功能已拒绝启动（未挂起等待），请先停止该占用源后重试' "${_f2al:-其他音频源}"
    return 2
  fi
  [ "$_f2arc" = "0" ] || [ "$_f2arc" = "3" ] || { printf '音频仲裁失败（rc=%s），已拒绝启动' "$_f2arc"; return 1; }
  return 0
}
# ---- 7.2.3 conflict helpers: reserved local ports / mic singleton ----
f2_reserved_port() { # <port> -> label if reserved local listen port
  case "$1" in
    80) echo "Web 控制台(80)" ;; 22) echo "SSH(22)" ;;
    5000) echo "AirPlay(5000)" ;; 8090) echo "音乐HTTP(8090)" ;;
    8091) echo "音乐HTTP备用(8091)" ;; 8888) echo "原厂nano_httpd(8888)" ;;
    8899) echo "原厂mpas(8899)" ;; 53) echo "DNS(53)" ;;
    6600) echo "MPD(6600)" ;; 1704) echo "Snapserver流(1704)" ;;
    1705) echo "Snapserver控制(1705)" ;; 1780) echo "Snapserver HTTP(1780)" ;;
    *) echo "" ;;
  esac
}
f2_mic_acquire() { # <owner> singleton capture lock, stale-pid steal
  _md="/tmp/lx06_mic.lockdir"
  if mkdir "$_md" 2>/dev/null; then
    printf '%s %s\n' "$1" "$$" > "$_md/owner" 2>/dev/null; return 0
  fi
  _mo=$(cat "$_md/owner" 2>/dev/null); _mpid=$(printf '%s' "$_mo" | awk '{print $2}')
  case "$_mpid" in ''|*[!0-9]*) _mpid="" ;; esac
  if [ -z "$_mpid" ] || [ ! -d "/proc/$_mpid" ]; then
    rm -rf "$_md" 2>/dev/null
    if mkdir "$_md" 2>/dev/null; then
      printf '%s %s\n' "$1" "$$" > "$_md/owner" 2>/dev/null; return 0
    fi
  fi
  printf '麦克风正被「%s」占用采集（单例锁，共享清单：唤醒词/HA卫星/声级/音调检测/睡眠监测/字幕/卡拉OK/Line-in/语音留言/房间校正/DOA/环境音/ASR/声纹），请先停止该功能后重试' "$(printf '%s' "$_mo" | awk '{print $1}')"
  return 1
}
f2_mic_release() { # <owner>
  _md="/tmp/lx06_mic.lockdir"
  case "$(cat "$_md/owner" 2>/dev/null)" in "$1 "*) rm -rf "$_md" 2>/dev/null ;; esac
  return 0
}
f2_mem_avail_mb() { awk '/^MemAvailable:/{printf "%d", $2/1024; f=1} END{if(!f) print -1}' /proc/meminfo 2>/dev/null; }

f2_mem_budget_warn() {
  _bt=0; _bl=""
  for _bf in $F2_FEATURES; do
    if f2_enabled "$_bf" 2>/dev/null; then _bt=$((_bt + 15)); _bl="$_bl $_bf"; fi
  done
  _ba=$(f2_mem_avail_mb); case "$_ba" in ''|*[!0-9-]*) _ba=0 ;; esac
  if [ "$_bt" -gt 0 ] && [ "$_bt" -gt "$_ba" ]; then
    printf '内存预算警告：已启用功能估算合计约 %sMB（%s）超过当前可用内存 %sMB（128MB 板），同时运行可能触发 OOM，请减少同时启用的功能' "$_bt" "$_bl" "$_ba"
  fi
}


# ================= 1. MQTT bridge + HA discovery =================
# Minimal MQTT 3.1.1 CONNECT+PUBLISH(QoS0) over nc when mosquitto_pub
# is absent (it is absent in this rootfs). Packet built by awk binary
# output; CONNACK verified from nc reply bytes.
# Stock busybox awk drops NUL bytes from printf "%c",0, which corrupts
# MQTT packets (length prefixes/keepalive). WebUI busybox awk is fine.
f2_awk_bin() { if [ -x /usr/libexec/webui/busybox ]; then printf '%s' '/usr/libexec/webui/busybox awk'; else printf '%s' 'awk'; fi; }
f2_mqtt_packet() { # <client> <user> <pass> <topic> <payload> <retain 0/1>
  LC_ALL=C $(f2_awk_bin) -v client="$1" -v user="$2" -v pass="$3" -v topic="$4" \
               -v payload="$5" -v retain="$6" '
    function u16(n){ printf "%c%c", int(n/256), n%256 }
    function str(s){ u16(length(s)); printf "%s", s }
    function varlen(n,   b){ do { b=n%128; n=int(n/128); if(n>0) b+=128; printf "%c", b } while(n>0) }
    BEGIN{
      flags=2; if(user!="") flags+=128; if(pass!="") flags+=64
      body=10+2+length(client); if(user!="") body+=2+length(user); if(pass!="") body+=2+length(pass)
      printf "%c", 16; varlen(body)
      str("MQTT"); printf "%c%c%c%c", 4, flags, 0, 60
      str(client); if(user!="") str(user); if(pass!="") str(pass)
      pbody=2+length(topic)+length(payload)
      printf "%c", 48 + (retain?1:0); varlen(pbody)
      str(topic); printf "%s", payload
      printf "%c%c", 224, 0
    }'
}
f2_mqtt_publish() { # <topic> <payload> [retain]
  _broker=$(f2_get mqtt broker ""); _port=$(f2_get mqtt port 1883)
  _user=$(f2_get mqtt user ""); _pass=$(f2_get mqtt pass "")
  _client=$(f2_get mqtt client_id lx06-speaker)
  [ -n "$_broker" ] || { printf 'broker_not_configured'; return 1; }
  if f2_have mosquitto_pub; then
    set -- -h "$_broker" -p "$_port" -i "$_client" -t "$1" -m "$2" -q 0
    [ -n "$_user" ] && set -- "$@" -u "$_user" -P "$_pass"
    [ "${3:-0}" = "1" ] && set -- "$@" -r
    f2_timeout 8 mosquitto_pub "$@" >/dev/null 2>&1 \
      || { printf 'mosquitto_pub_failed'; return 1; }
    return 0
  fi
  f2_have nc || { printf 'binary_missing:nc (and no mosquitto_pub)'; return 1; }
  f2_ensure; _resp="$F2_TMP/features2/.mqtt_resp.$$"
  # Stock busybox nc (1.27) has no -w and exits with usage; the WebUI
  # busybox (1.36) nc supports it. Prefer that, else plain nc (the
  # DISCONNECT in the packet makes the broker close the connection).
  if [ -x /usr/libexec/webui/busybox ]; then
    f2_mqtt_packet "$_client" "$_user" "$_pass" "$1" "$2" "${3:-0}" \
      | f2_timeout 8 /usr/libexec/webui/busybox nc -w 5 "$_broker" "$_port" > "$_resp" 2>/dev/null
  else
    f2_mqtt_packet "$_client" "$_user" "$_pass" "$1" "$2" "${3:-0}" \
      | f2_timeout 8 nc "$_broker" "$_port" > "$_resp" 2>/dev/null
  fi
  _hex=$(hexdump -v -e '1/1 "%02x"' "$_resp" 2>/dev/null | tr -d ' \n'); rm -f "$_resp"
  case "$_hex" in
    2002??00*) return 0 ;;                       # CONNACK accepted
    2002??0[1-5]*) printf 'mqtt_connack_refused:%s' "$_hex"; return 1 ;;
    '') printf 'mqtt_no_response (broker unreachable?)'; return 1 ;;
    *) printf 'mqtt_bad_response:%s' "$(printf '%s' "$_hex" | cut -c1-16)"; return 1 ;;
  esac
}
f2_mqtt_state_json() {
  _vol=$(f2_vol_get); case "$_vol" in ''|*[!0-9]*) _vol=null ;; esac
  _play=false; f2_playing && _play=true
  _eq=$(sed -n 's/^preset=//p' "$F2_DATA/eq.conf" 2>/dev/null | head -1)
  printf '{"volume":%s,"playing":%s,"eq_preset":"%s","ts":%s}' \
    "$_vol" "$_play" "$(f2_jesc "$_eq")" "$(f2_now)"
}
f2_mqtt_ha_discovery() {
  _p=$(f2_get mqtt topic_prefix lx06)
  _dev="\"device\":{\"identifiers\":[\"lx06_speaker\"],\"name\":\"LX06 Speaker\",\"model\":\"LX06\",\"manufacturer\":\"Xiaomi (patched)\"}"
  _fails=""
  _e=$(f2_mqtt_publish "homeassistant/sensor/lx06/state/config" \
    "{\"name\":\"LX06 State\",\"unique_id\":\"lx06_state\",\"state_topic\":\"$_p/state\",\"value_template\":\"{{ value_json.playing }}\",$_dev}" 1) \
    || _fails="$_fails sensor:$_e"
  _e=$(f2_mqtt_publish "homeassistant/number/lx06/volume/config" \
    "{\"name\":\"LX06 Volume\",\"unique_id\":\"lx06_volume\",\"command_topic\":\"$_p/cmd\",\"command_template\":\"{\\\"volume\\\":{{ value }}}\",\"state_topic\":\"$_p/state\",\"value_template\":\"{{ value_json.volume }}\",\"min\":0,\"max\":100,$_dev}" 1) \
    || _fails="$_fails number:$_e"
  _e=$(f2_mqtt_publish "homeassistant/button/lx06/announce/config" \
    "{\"name\":\"LX06 Announce\",\"unique_id\":\"lx06_announce\",\"command_topic\":\"$_p/cmd\",\"payload_press\":\"{\\\"announce\\\":\\\"hello\\\"}\",$_dev}" 1) \
    || _fails="$_fails button:$_e"
  [ -z "$_fails" ] || { printf 'ha_discovery_failed:%s' "$_fails"; return 1; }
  return 0
}
# Command subscription framework: mosquitto_sub if present, else a raw
# nc SUBSCRIBE stream; printable payloads are extracted and dispatched
# to f2_mqtt_handle_cmd. Runs in background from the daemon.
f2_mqtt_subscribe_packet() { # <client> <user> <pass> <topic>
  LC_ALL=C $(f2_awk_bin) -v client="$1" -v user="$2" -v pass="$3" -v topic="$4" '
    function u16(n){ printf "%c%c", int(n/256), n%256 }
    function str(s){ u16(length(s)); printf "%s", s }
    function varlen(n,   b){ do { b=n%128; n=int(n/128); if(n>0) b+=128; printf "%c", b } while(n>0) }
    BEGIN{
      flags=2; if(user!="") flags+=128; if(pass!="") flags+=64
      body=10+2+length(client); if(user!="") body+=2+length(user); if(pass!="") body+=2+length(pass)
      printf "%c", 16; varlen(body); str("MQTT"); printf "%c%c%c%c", 4, flags, 0, 60
      str(client); if(user!="") str(user); if(pass!="") str(pass)
      printf "%c", 130; varlen(2+2+length(topic)+1); u16(1); str(topic); printf "%c", 0
    }'
}
f2_mqtt_handle_cmd() { # <payload text> : {"volume":N}|{"announce":".."}|{"eq":".."}|{"play":..}
  _pl="$1"; f2_log "mqtt cmd: $_pl"
  _vol=$(printf '%s' "$_pl" | sed -n 's/.*"volume"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p')
  if [ -n "$_vol" ]; then f2_in_range "$_vol" 0 100 && f2_vol_set "$_vol"; return $?; fi
  _txt=$(printf '%s' "$_pl" | sed -n 's/.*"announce"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  if [ -n "$_txt" ]; then announce_event info "$_txt" >/dev/null; return $?; fi
  _eq=$(printf '%s' "$_pl" | sed -n 's/.*"eq"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  if [ -n "$_eq" ]; then
    # EQ preset application stays with features_lib/dts_ctl; record intent
    f2_state_set mqtt eq_requested "$_eq"; f2_log "mqtt eq requested: $_eq (apply via EQ API)"; return 0
  fi
  f2_log "mqtt cmd unrecognised, ignored"; return 1
}
f2_mqtt_subscriber() { # long-running; daemon respawns it
  _broker=$(f2_get mqtt broker ""); _port=$(f2_get mqtt port 1883)
  _p=$(f2_get mqtt topic_prefix lx06)
  [ -n "$_broker" ] || return 1
  if f2_have mosquitto_sub; then
    set -- -h "$_broker" -p "$_port" -t "$_p/cmd" -q 0
    _u=$(f2_get mqtt user ""); [ -n "$_u" ] && set -- "$@" -u "$_u" -P "$(f2_get mqtt pass "")"
    f2_timeout 3600 mosquitto_sub "$@" 2>/dev/null | while IFS= read -r _line; do
      f2_mqtt_handle_cmd "$_line"
    done
  else
    f2_have nc || return 1
    { f2_mqtt_subscribe_packet "$(f2_get mqtt client_id lx06-speaker)" \
        "$(f2_get mqtt user "")" "$(f2_get mqtt pass "")" "$_p/cmd"; sleep 3600; } \
      | f2_timeout 3600 nc "$_broker" "$_port" 2>/dev/null \
      | tr -cd '\11\12\15\40-\176' | tr '{}' '\n\n' \
      | while IFS= read -r _line; do
          case "$_line" in *'"volume"'*|*'"announce"'*|*'"eq"'*)
            f2_mqtt_handle_cmd "{$_line}" ;; esac
        done
  fi
}
f2_act_mqtt() {
  case "$1" in
    publish_state)
      _p=$(f2_get mqtt topic_prefix lx06); _st=$(f2_mqtt_state_json)
      _e=$(f2_mqtt_publish "$_p/state" "$_st" 0) \
        || { f2_err "MQTT publish failed: $_e" mqtt_failed; return 1; }
      f2_state_set mqtt last_publish "$(f2_now)"
      f2_ok "state published to $_p/state" "{\"topic\":\"$_p/state\",\"state\":$_st}" ;;
    ha_discovery)
      _e=$(f2_mqtt_ha_discovery) || { f2_err "HA discovery failed: $_e" mqtt_failed; return 1; }
      f2_ok "HA discovery configs published (retained)" '{"entities":["sensor.lx06_state","number.lx06_volume","button.lx06_announce"]}' ;;
    test)
      _p=$(f2_get mqtt topic_prefix lx06)
      _e=$(f2_mqtt_publish "$_p/test" "{\"ping\":$(f2_now)}" 0) \
        || { f2_err "MQTT test failed: $_e" mqtt_failed; return 1; }
      f2_ok "broker reachable, test message published" "{\"topic\":\"$_p/test\"}" ;;
    handle_cmd) shift; f2_mqtt_handle_cmd "$*" \
        && f2_ok "command handled" 'null' || { f2_err "command not recognised or failed" bad_cmd; return 1; } ;;
    *) f2_err "mqtt action must be publish_state/ha_discovery/test/handle_cmd" bad_action; return 1 ;;
  esac
}

# ================= 2. BLE passive scan (MiBeacon) =================
# Capture: hcitool lescan (enables scan) + hcidump --raw in parallel.
# Parser is pure awk over hcidump hex lines so it is unit-testable.
# MiBeacon service data UUID 0xFE95, objects: 1004 temp(i16/10),
# 1006 humidity(u16/10), 100D temp+hum, 100A battery(u8).
f2_ble_parse() { # <hcidump-raw-file> -> TSV mac rssi temp hum batt name
  awk '
    function hexv(s,   v,i,c){ v=0; for(i=1;i<=length(s);i++){ c=index("0123456789ABCDEF", substr(s,i,1))-1; v=v*16+c } return v }
    function le16(a,b){ return hexv(b)*256+hexv(a) }
    function flush(   n,t,i){
      if(buf=="") return
      n=split(buf, t, " "); delete b; m=0
      for(i=1;i<=n;i++){ if(t[i] ~ /^[0-9A-Fa-f][0-9A-Fa-f]$/) b[++m]=toupper(t[i]) }
      buf=""
      emit()
    }
    function emit(){
      # HCI LE Advertising Report: 04 3E len 02 nreports evtype addrtype addr(6 LE) datalen data... rssi
      if(!(b[1]=="04" && b[2]=="3E" && b[4]=="02")) return
      mac=b[13]":"b[12]":"b[11]":"b[10]":"b[9]":"b[8]
      dlen=hexv(b[14]); rssi=hexv(b[15+dlen]); if(rssi>127) rssi-=256
      temp=""; hum=""; batt=""; name=""
      i=15; end=14+dlen
      while(i<end){ alen=hexv(b[i]); if(alen==0) break; atype=b[i+1]
        if(atype=="09" || atype=="08"){ name=""; for(j=i+2;j<i+1+alen;j++) name=name sprintf("%c", hexv(b[j])) }
        if(atype=="16" && b[i+2]=="95" && b[i+3]=="FE"){
          # MiBeacon: framectl(2) prodid(2) counter(1) [mac(6)] [cap(1)] objects...
          fc=le16(b[i+4], b[i+5]); p=i+4+5
          if(int(fc/16)%2) p+=6                       # MAC present
          if(int(fc/32)%2){ cap=hexv(b[p]); p+=1      # capability byte
            if(int(cap/32)%2) p+=2 }                  # IO capability
          while(p+2 < i+1+alen){ oid=le16(b[p],b[p+1]); olen=hexv(b[p+2])
            if(oid==4100 && olen>=2){ v=le16(b[p+3],b[p+4]); if(v>32767)v-=65536; temp=v/10 }
            else if(oid==4102 && olen>=2){ hum=le16(b[p+3],b[p+4])/10 }
            else if(oid==4109 && olen>=4){ v=le16(b[p+3],b[p+4]); if(v>32767)v-=65536; temp=v/10; hum=le16(b[p+5],b[p+6])/10 }
            else if(oid==4106 && olen>=1){ batt=hexv(b[p+3]) }
            p+=3+olen }
        }
        i+=alen+1 }
      printf "%s\t%d\t%s\t%s\t%s\t%s\n", mac, rssi, temp, hum, batt, name
    }
    /^>/ { flush(); buf=substr($0,2); next }
    /^</ { flush(); next }
    { if(buf!="") buf=buf " " $0 }
    END{ flush() }' "$1" 2>/dev/null
}
f2_ble_cache_write() { # <tsv-file> merge into cache json, keep last values
  f2_ensure; _cache="$F2_DIR/ble_cache.json"; _ts=$(f2_now)
  awk -F'\t' -v ts="$_ts" '
    { mac=$1; rssi[mac]=$2; if($3!="")temp[mac]=$3; if($4!="")hum[mac]=$4;
      if($5!="")batt[mac]=$5; if($6!="")name[mac]=$6; seen[mac]=ts }
    END{ printf "{\"updated\":%d,\"devices\":[", ts; first=1
      for(m in seen){ if(!first)printf ","; first=0
        printf "{\"mac\":\"%s\",\"rssi\":%d,\"temp\":%s,\"humidity\":%s,\"battery\":%s,\"name\":\"%s\",\"seen\":%d}",
          m, rssi[m], (m in temp?temp[m]:"null"), (m in hum?hum[m]:"null"),
          (m in batt?batt[m]:"null"), name[m], seen[m] }
      printf "]}\n" }' "$1" > "$_cache.tmp.$$" 2>/dev/null \
    && mv -f "$_cache.tmp.$$" "$_cache" 2>/dev/null
}
f2_ble_scan_once() { # <seconds> -> 0 ok (cache updated), else prints reason
  _secs="$1"; f2_have hcitool || { printf 'binary_missing:hcitool'; return 1; }
  f2_have hcidump || { printf 'binary_missing:hcidump'; return 1; }
  f2_ensure
  # do not fight the Mesh stack: if mibt_mesh is up, shorten + back off on failure
  _mesh=0; pidof mibt_mesh >/dev/null 2>&1 && _mesh=1
  [ "$_mesh" = "1" ] && [ "$_secs" -gt 8 ] && _secs=8
  exec 7>"/tmp/lx06_bt_scan.lock" 2>/dev/null || { printf 'lock_failed'; return 1; }
  if ! flock -n 7 2>/dev/null; then exec 7>&-; printf '蓝牙扫描正忙（另一扫描正在进行：Web蓝牙扫描/BLE传感器扫描/蓝牙找物共用统一锁），请等它完成'; return 1; fi
  _raw="$F2_TMP/features2/.ble_raw.$$"; _tsv="$F2_TMP/features2/.ble_tsv.$$"
  _hci=$(f2_get ble hci hci0)
  f2_timeout $((_secs + 2)) hcidump -i "$_hci" --raw > "$_raw" 2>/dev/null &
  _dump_pid=$!
  f2_timeout "$_secs" hcitool -i "$_hci" lescan --duplicates >/dev/null 2>&1
  _rc=$?
  kill "$_dump_pid" 2>/dev/null; wait "$_dump_pid" 2>/dev/null
  flock -u 7 2>/dev/null; exec 7>&-
  if [ ! -s "$_raw" ]; then
    rm -f "$_raw"
    _bo=$(f2_state_get ble backoff 0); case "$_bo" in ''|*[!0-9]*) _bo=0 ;; esac
    _bo=$((_bo + 1)); [ "$_bo" -gt 5 ] && _bo=5
    f2_state_set ble backoff "$_bo"; f2_state_set ble last_error "no_advertisements rc=$_rc mesh=$_mesh"
    printf 'no_advertisements (hcitool rc=%s, mesh=%s, backoff=%s)' "$_rc" "$_mesh" "$_bo"
    return 1
  fi
  f2_ble_parse "$_raw" > "$_tsv" 2>/dev/null; rm -f "$_raw"
  _n=$(wc -l < "$_tsv" 2>/dev/null | tr -d ' ')
  f2_ble_cache_write "$_tsv" || { rm -f "$_tsv"; printf 'cache_write_failed'; return 1; }
  rm -f "$_tsv"
  f2_state_set ble backoff 0; f2_state_set ble last_scan "$(f2_now)"
  f2_state_set ble last_count "${_n:-0}"; f2_state_set ble last_error ""
  return 0
}
f2_ble_cache_json() {
  # count + most recent 30 only: the full cache (hundreds of devices)
  # made status JSON huge and tunnel truncation likely. The cache
  # file itself is untouched (f2_ble_sensor reads it directly).
  if [ ! -s "$F2_DIR/ble_cache.json" ]; then
    printf '{"updated":0,"count":0,"returned":0,"truncated":false,"devices":[]}'
    return
  fi
  awk '
    { s = s $0 }
    END {
      upd = 0
      if (match(s, /"updated":[0-9]+/)) upd = substr(s, RSTART+10, RLENGTH-10)
      i = index(s, "\"devices\":[")
      if (!i) { printf "{\"updated\":%d,\"count\":0,\"returned\":0,\"truncated\":false,\"devices\":[]}", upd; exit }
      rest = substr(s, i+11)
      sub(/\]}\s*$/, "", rest)
      if (rest == "") { printf "{\"updated\":%d,\"count\":0,\"returned\":0,\"truncated\":false,\"devices\":[]}", upd; exit }
      n = split(rest, parts, /\},\{/)
      for (k=1;k<=n;k++) {
        o = parts[k]
        if (substr(o,1,1) != "{") o = "{" o
        if (substr(o,length(o),1) != "}") o = o "}"
        obj[k] = o; seen[k] = 0
        if (match(o, /"seen":[0-9]+/)) seen[k] = substr(o, RSTART+7, RLENGTH-7) + 0
      }
      # selection sort by seen desc (cache sizes are modest)
      for (a=1;a<=n;a++) { mx=a; for (b=a+1;b<=n;b++) if (seen[b]>seen[mx]) mx=b
        if (mx!=a) { t=obj[a]; obj[a]=obj[mx]; obj[mx]=t; ts=seen[a]; seen[a]=seen[mx]; seen[mx]=ts } }
      ret = n>30 ? 30 : n
      printf "{\"updated\":%d,\"count\":%d,\"returned\":%d,\"truncated\":%s,\"devices\":[", upd, n, ret, (n>30?"true":"false")
      for (k=1;k<=ret;k++) printf "%s%s", (k>1?",":""), obj[k]
      printf "]}"
    }' "$F2_DIR/ble_cache.json" 2>/dev/null
}
f2_ble_sensor() { # <mac> -> "temp hum batt rssi" from cache (fields may be empty)
  [ -s "$F2_DIR/ble_cache.json" ] || return 1
  _mac=$(printf '%s' "$1" | tr 'a-f' 'A-F')
  _dev=$(tr ',' '\n' < "$F2_DIR/ble_cache.json" 2>/dev/null | grep -i "\"mac\":\"$_mac\"" -A0 | head -1)
  # device object spans commas; re-extract from flattened json instead
  _flat=$(cat "$F2_DIR/ble_cache.json" 2>/dev/null)
  printf '%s' "$_flat" | awk -v mac="$_mac" '
    { s=$0; i=index(toupper(s), "\"MAC\":\"" mac "\""); if(!i) exit 1
      rest=substr(s, i, 220)
      temp=""; hum=""; batt=""; rssi=""
      if(match(rest, /"temp":-?[0-9.]+/)) temp=substr(rest,RSTART+7,RLENGTH-7)
      if(match(rest, /"humidity":-?[0-9.]+/)) hum=substr(rest,RSTART+11,RLENGTH-11)
      if(match(rest, /"battery":[0-9]+/)) batt=substr(rest,RSTART+10,RLENGTH-10)
      if(match(rest, /"rssi":-?[0-9]+/)) rssi=substr(rest,RSTART+7,RLENGTH-7)
      printf "%s %s %s %s", temp, hum, batt, rssi }'
}
f2_act_ble() {
  case "$1" in
    scan)
      _secs=$(f2_get ble scan_seconds 15)
      _e=$(f2_ble_scan_once "$_secs") || { f2_err "BLE scan failed: $_e" ble_scan_failed; return 1; }
      f2_ok "BLE scan done" "$(f2_ble_cache_json)" ;;
    cache) f2_ok "BLE cache" "$(f2_ble_cache_json)" ;;
    parse_file) # test/debug: parse an hcidump --raw capture into cache
      [ -f "$2" ] || { f2_err "file not found: $2" bad_args; return 1; }
      _tsv="$F2_TMP/features2/.ble_parse.$$"; f2_ensure
      f2_ble_parse "$2" > "$_tsv"
      f2_ble_cache_write "$_tsv"; rm -f "$_tsv"
      f2_ok "parsed capture into cache" "$(f2_ble_cache_json)" ;;
    *) f2_err "ble action must be scan/cache" bad_action; return 1 ;;
  esac
}

# ================= 3. Event announce =================
# Queue dir serialises playback (no overlap); per-level volume,
# night cap, ducking lowers notifyvol during TTS then restores.
f2_announce_vol() { # <level> -> percent after night cap
  case "$1" in
    warn) _v=$(f2_get announce vol_warn 60) ;;
    alert) _v=$(f2_get announce vol_alert 85) ;;
    *) _v=$(f2_get announce vol_info 40) ;;
  esac
  _h=$(date +%H 2>/dev/null | sed 's/^0//'); case "$_h" in ''|*[!0-9]*) _h=12 ;; esac
  _ns=$(f2_get announce night_start 23); _ne=$(f2_get announce night_end 7)
  _night=0
  if [ "$_ns" -gt "$_ne" ]; then { [ "$_h" -ge "$_ns" ] || [ "$_h" -lt "$_ne" ]; } && _night=1
  else { [ "$_h" -ge "$_ns" ] && [ "$_h" -lt "$_ne" ]; } && _night=1; fi
  if [ "$_night" = "1" ] && [ "$1" != "alert" ]; then
    _cap=$(f2_get announce night_vol_cap 25); [ "$_v" -gt "$_cap" ] && _v="$_cap"
  fi
  printf '%s' "$_v"
}
f2_announce_worker() {
  f2_ensure; _q="$F2_TMP/features2/announce_q"; mkdir -p "$_q" 2>/dev/null
  exec 7>"$F2_TMP/features2/announce.lock" 2>/dev/null || return 1
  flock -n 7 2>/dev/null || { exec 7>&-; return 0; }   # another worker drains
  printf '%s\n' "$$" > "$F2_TMP/features2/announce.pid" 2>/dev/null
  while :; do
    _item=$(ls "$_q" 2>/dev/null | sort | head -1)
    [ -n "$_item" ] || break
    _level=$(sed -n '1p' "$_q/$_item" 2>/dev/null)
    _text=$(sed -n '2p' "$_q/$_item" 2>/dev/null)
    rm -f "$_q/$_item"
    _vol=$(f2_announce_vol "$_level")
    _saved=$(f2_vol_get)
    _duck=0; _duck_saved=""
    # Ducking must lower the *media* volume to duck_level% of its
    # current value during TTS and restore it after. Previously it
    # only recorded last_ducked=1 (PCM RUNNING is always true with
    # the dmix zombie stream) and never touched any volume.
    if [ "$(f2_get announce ducking 1)" = "1" ]; then
      _mflat=$(timeout -s KILL -t 1 ubus call mediaplayer player_get_play_status '{}' 2>/dev/null | tr -d '\\' | tr -d '\n\t\r ')
      _mst=$(printf '%s' "$_mflat" | sed -n 's/.*"status":\([-0-9]*\).*/\1/p')
      _mvol=$(printf '%s' "$_mflat" | sed -n 's/.*"volume":\([-0-9]*\).*/\1/p')
      if [ "$_mst" = "1" ]; then
        case "$_mvol" in ''|*[!0-9]*) ;;
          *)
            _dlvl=$(f2_get announce duck_level 30)
            case "$_dlvl" in ''|*[!0-9]*) _dlvl=30 ;; esac
            _dvol=$(( _mvol * _dlvl / 100 ))
            if [ "$_dvol" -lt "$_mvol" ] && timeout -s KILL -t 2 ubus call mediaplayer player_set_volume \
                "{\"volume\":$_dvol,\"media\":\"common\"}" >/dev/null 2>&1; then
              _duck=1; _duck_saved="$_mvol"
            fi ;;
        esac
      fi
    fi
    f2_vol_set "$_vol" >/dev/null 2>&1
    _e=$(f2_tts "$_text"); _rc=$?
    if [ -n "$_duck_saved" ]; then
      timeout -s KILL -t 2 ubus call mediaplayer player_set_volume \
        "{\"volume\":$_duck_saved,\"media\":\"common\"}" >/dev/null 2>&1
    fi
    if [ -n "$_saved" ]; then f2_vol_set "$_saved" >/dev/null 2>&1; fi
    f2_state_set announce last_level "$_level"
    f2_state_set announce last_text "$_text"
    f2_state_set announce last_vol "$_vol"
    f2_state_set announce last_ducked "$_duck"
    f2_state_set announce last_ts "$(f2_now)"
    if [ "$_rc" = "0" ]; then f2_state_set announce last_error ""
    else f2_state_set announce last_error "$_e"; f2_log "announce failed: $_e"; fi
  done
  rm -f "$F2_TMP/features2/announce.pid" 2>/dev/null
  flock -u 7 2>/dev/null; exec 7>&-
  return 0
}
announce_event() { # <level info|warn|alert> <text>  (HTTP trigger entry)
  _level="$1"; shift; _text="$*"
  case "$_level" in info|warn|alert) ;; *) f2_err "level must be info/warn/alert" bad_args; return 1 ;; esac
  [ -n "$_text" ] || { f2_err "text is empty" bad_args; return 1; }
  [ "${#_text}" -le 300 ] || { f2_err "text too long (max 300)" bad_args; return 1; }
  if f2_have "$F2_ARBITER"; then
    _ah=$("$F2_ARBITER" holder 2>/dev/null)
    case "$_ah" in
      ap|sc|squeeze|mpd|bt|karaoke|dlna|features|test)
        f2_err "语音播报已拒绝：扬声器正被「$("$F2_ARBITER" label "$_ah" 2>/dev/null)」占用，语音引擎已暂停，请先停止该占用源" audio_busy; return 1 ;;
    esac
  fi
  f2_ensure; _q="$F2_TMP/features2/announce_q"; mkdir -p "$_q" 2>/dev/null
  _n=$(ls "$_q" 2>/dev/null | wc -l | tr -d ' ')
  [ "${_n:-0}" -lt 20 ] || { f2_err "announce queue full" queue_full; return 1; }
  _item="$(f2_now)-$$-$(printf '%s' "$_text" | md5sum 2>/dev/null | cut -c1-8)"
  printf '%s\n%s\n' "$_level" "$_text" > "$_q/$_item.tmp" 2>/dev/null \
    && mv -f "$_q/$_item.tmp" "$_q/$_item" 2>/dev/null \
    || { f2_err "queue write failed" write_failed; return 1; }
  if [ "${F2_ANNOUNCE_SYNC:-0}" = "1" ]; then
    f2_announce_worker
    _e=$(f2_state_get announce last_error "")
    [ -z "$_e" ] || { f2_err "announce failed: $_e" tts_failed; return 1; }
  else
    ( f2_announce_worker </dev/null >/dev/null 2>&1 & ) 2>/dev/null
  fi
  f2_ok "announce queued" "{\"level\":\"$_level\",\"volume\":$(f2_announce_vol "$_level"),\"queue_depth\":$((_n + 1))}"
}
f2_act_announce() {
  case "$1" in
    say) shift; _level="$1"; shift; announce_event "$_level" "$*" ;;
    queue) _n=$(ls "$F2_TMP/features2/announce_q" 2>/dev/null | wc -l | tr -d ' ')
      f2_ok "announce queue" "{\"depth\":${_n:-0}}" ;;
    clear) rm -f "$F2_TMP/features2/announce_q"/* 2>/dev/null; f2_ok "announce queue cleared" 'null' ;;
    *) f2_err "announce action must be say/queue/clear" bad_action; return 1 ;;
  esac
}

# ================= 4. Thermostat (AC via IR scenes) =================
f2_thermostat_temp() { # -> temp or empty; sets F2_TH_SRC
  if [ "$(f2_get thermostat source ble)" = "manual" ]; then
    F2_TH_SRC=manual; f2_get thermostat manual_temp ""; return 0
  fi
  F2_TH_SRC=ble
  _mac=$(f2_get thermostat sensor_mac "")
  [ -n "$_mac" ] || return 1
  _vals=$(f2_ble_sensor "$_mac") || return 1
  printf '%s' "$_vals" | awk '{print $1}'
}
f2_thermostat_check() { # one hysteresis evaluation; prints JSON data
  _temp=$(f2_thermostat_temp)
  if ! f2_is_num "$_temp"; then
    f2_state_set thermostat last_error "no_temperature (source=$(f2_get thermostat source ble))"
    printf '{"temp":null,"decision":"none","error":"no_temperature"}'; return 1
  fi
  _target=$(f2_get thermostat target_temp 26); _hyst=$(f2_get thermostat hysteresis 1)
  _mode=$(f2_get thermostat mode cool); _last=$(f2_state_get thermostat last_action none)
  _decision=$(awk -v t="$_temp" -v tg="$_target" -v h="$_hyst" -v mode="$_mode" -v last="$_last" 'BEGIN{
    if((mode=="cool"||mode=="auto") && t >= tg+h) print "cool"
    else if((mode=="heat"||mode=="auto") && t <= tg-h) print "heat"
    else if(last=="cool" && t <= tg) print "off"
    else if(last=="heat" && t >= tg) print "off"
    else print "hold" }')
  _acted=false; _err=""
  if [ "$_decision" != "hold" ] && [ "$_decision" != "$_last" ]; then
    case "$_decision" in
      cool) _scene=$(f2_get thermostat ir_scene_cool "") ;;
      heat) _scene=$(f2_get thermostat ir_scene_heat "") ;;
      off) _scene=$(f2_get thermostat ir_scene_off "") ;;
    esac
    if [ -n "$_scene" ]; then
      _e=$(f2_ir_scene_run "$_scene")
      if [ $? = 0 ]; then _acted=true; f2_state_set thermostat last_action "$_decision"
      else _err="$_e"; fi
    else
      _err="no_ir_scene_for_$_decision"
    fi
  fi
  f2_state_set thermostat last_temp "$_temp"
  f2_state_set thermostat last_decision "$_decision"
  f2_state_set thermostat last_check "$(f2_now)"
  f2_state_set thermostat last_error "$_err"
  f2_log "thermostat temp=$_temp target=$_target decision=$_decision acted=$_acted err=$_err"
  printf '{"temp":%s,"target":%s,"hysteresis":%s,"mode":"%s","decision":"%s","acted":%s,"error":"%s"}' \
    "$_temp" "$_target" "$_hyst" "$_mode" "$_decision" "$_acted" "$(f2_jesc "$_err")"
  [ -z "$_err" ]
}
f2_act_thermostat() {
  case "$1" in
    check) _d=$(f2_thermostat_check); _rc=$?
      if [ "$_rc" = "0" ]; then f2_ok "thermostat checked" "$_d"
      else printf '{"ok":false,"error":"thermostat check issue","code":"thermostat","data":%s}\n' "$_d"; return 1; fi ;;
    set_manual_temp) f2_in_range "$2" -20 60 || { f2_err "temp out of range" bad_args; return 1; }
      features2_config_set thermostat "manual_temp=$2" "source=manual" ;;
    *) f2_err "thermostat action must be check/set_manual_temp" bad_action; return 1 ;;
  esac
}

# ================= 5. White noise sleep =================
# No sox/ffmpeg on device: awk synthesises a 30s 16kHz mono WAV
# (pink via Kellet filter, rain = lowpassed noise + patter, white).
f2_whitenoise_gen() { # <kind> <outfile>
  LC_ALL=C awk -v kind="$1" '
    function u32(n){ printf "%c%c%c%c", n%256, int(n/256)%256, int(n/65536)%256, int(n/16777216)%256 }
    function u16(n){ printf "%c%c", n%256, int(n/256)%256 }
    BEGIN{
      rate=16000; secs=30; n=rate*secs; data=n*2
      printf "RIFF"; u32(36+data); printf "WAVEfmt "; u32(16); u16(1); u16(1)
      u32(rate); u32(rate*2); u16(2); u16(16); printf "data"; u32(data)
      srand(42); b0=b1=b2=0; lp=0
      for(i=0;i<n;i++){
        w=rand()*2-1
        if(kind=="pink"){ b0=0.997*b0+0.029591*w; b1=0.985*b1+0.032534*w; b2=0.95*b2+0.048056*w
          v=(b0+b1+b2+w*0.05)*3.2 }
        else if(kind=="rain"){ lp=lp+0.08*(w-lp); v=lp*2.4
          if(rand()<0.0006) pat=0.5; if(pat>0.01){ v+=pat*(rand()*2-1); pat*=0.92 } }
        else v=w*0.5
        # 0.5s crossfade head/tail so the loop is seamless-ish
        g=1; if(i<8000) g=i/8000; if(i>n-8000) g=(n-i)/8000
        s=int(v*g*9000); if(s>30000)s=30000; if(s<-30000)s=-30000; if(s<0)s+=65536
        printf "%c%c", s%256, int(s/256)%256
      }
    }' > "$2.tmp.$$" 2>/dev/null || { rm -f "$2.tmp.$$"; return 1; }
  _sz=$(wc -c < "$2.tmp.$$" 2>/dev/null | tr -d ' ')
  [ "${_sz:-0}" -gt 900000 ] || { rm -f "$2.tmp.$$"; return 1; }
  mv -f "$2.tmp.$$" "$2" 2>/dev/null
}
f2_whitenoise_stop() { # [fade]
  _pid=$(f2_pid_alive "$F2_TMP/features2/whitenoise.pid")
  if [ -n "$_pid" ]; then
    if [ "${1:-}" = "fade" ]; then
      _fade=$(f2_get whitenoise fade_seconds 30); _vol=$(f2_vol_get)
      case "$_vol" in ''|*[!0-9]*) _vol=30 ;; esac
      _steps=10; [ "$_fade" -gt 0 ] || _steps=1
      _i=1
      while [ "$_i" -le "$_steps" ]; do
        f2_vol_set $((_vol * (_steps - _i) / _steps)) >/dev/null 2>&1
        [ "$_fade" -gt 0 ] && sleep $((_fade / _steps > 0 ? _fade / _steps : 1)) 2>/dev/null
        _i=$((_i + 1))
      done
    fi
    kill "$_pid" 2>/dev/null
    _i=0; while [ "$_i" -lt 20 ] && kill -0 "$_pid" 2>/dev/null; do sleep 0.1 2>/dev/null || sleep 1; _i=$((_i+1)); done
    kill -9 "$_pid" 2>/dev/null
  fi
  rm -f "$F2_TMP/features2/whitenoise.pid" 2>/dev/null
  f2_arbiter release whitenoise features2_whitenoise
  _wsv=$(cat "$F2_TMP/features2/whitenoise.saved_vol" 2>/dev/null)
  case "$_wsv" in ''|*[!0-9]*) ;; *) f2_vol_set "$_wsv" >/dev/null 2>&1; rm -f "$F2_TMP/features2/whitenoise.saved_vol" ;; esac
  f2_state_set whitenoise playing 0; f2_state_set whitenoise deadline 0
  return 0
}
f2_act_whitenoise() {
  case "$1" in
    start)
      f2_have aplay || { f2_err "binary_missing: aplay" binary_missing; return 1; }
      _kind=$(f2_get whitenoise kind pink); f2_ensure
      # v7.3 slimming: 960KB wav lives in tmpfs, regenerated per boot;
      # legacy /data copy is removed (config in $F2_DIR is kept).
      mkdir -p "$F2_TMP/features2" 2>/dev/null; rm -f "$F2_DIR"/whitenoise_*.wav 2>/dev/null
      _wav="$F2_TMP/features2/whitenoise_${_kind}.wav"
      if [ ! -s "$_wav" ]; then
        f2_whitenoise_gen "$_kind" "$_wav" || { f2_err "noise synthesis failed" synth_failed; return 1; }
      fi
      f2_whitenoise_stop >/dev/null 2>&1
      # soft acquire: 白噪音走 dmix 混音，不停语音助手/唤醒；但与
      # 投播等独占源互斥，占用时明确中文拒绝点名占用源。
      # external output: whitenoise plays on external speaker via
      # default PCM, local arbiter must not block it (2026-12-27)
      if [ "$(sed -n 's/^output=//p' /data/webui/btcast/btcast.conf 2>/dev/null | head -1)" != "external" ]; then
        _werr=$(f2_arbiter_acquire whitenoise features2_whitenoise soft) \
          || { f2_err "$_werr" audio_busy; return 1; }
      fi
      _wcur=$(f2_vol_get); case "$_wcur" in ''|*[!0-9]*) _wcur="" ;; esac
      [ -n "$_wcur" ] && printf '%s\n' "$_wcur" > "$F2_TMP/features2/whitenoise.saved_vol" 2>/dev/null
      f2_vol_set "$(f2_get whitenoise volume 30)" >/dev/null 2>&1
      ( while :; do aplay -q "$_wav" 2>/dev/null || break; done ) </dev/null >/dev/null 2>&1 &
      _pid=$!
      printf '%s\n' "$_pid" > "$F2_TMP/features2/whitenoise.pid" 2>/dev/null
      sleep 0.3 2>/dev/null || sleep 1
      if ! kill -0 "$_pid" 2>/dev/null; then
        f2_arbiter release whitenoise features2_whitenoise
        f2_err "白噪音播放失败：aplay 立即退出（PCM 被占用？）" play_failed; return 1
      fi
      _timer=$(f2_get whitenoise timer_minutes 0); _dl=0
      [ "$_timer" -gt 0 ] && _dl=$(($(f2_now) + _timer * 60))
      f2_state_set whitenoise playing 1; f2_state_set whitenoise kind "$_kind"
      f2_state_set whitenoise deadline "$_dl"; f2_state_set whitenoise started "$(f2_now)"
      f2_ok "白噪音播放中（$_kind，不停语音助手；停止后恢复原音量）" "{\"kind\":\"$_kind\",\"pid\":$_pid,\"deadline\":$_dl,\"wav\":\"$(f2_jesc "$_wav")\"}" ;;
    stop) f2_whitenoise_stop; f2_ok "白噪音已停止，原音量已恢复" 'null' ;;
    stop_fade) f2_whitenoise_stop fade; f2_ok "白噪音已淡出停止，原音量已恢复" 'null' ;;
    gen) _kind="${2:-$(f2_get whitenoise kind pink)}"
      case "$_kind" in pink|rain|white) ;; *) f2_err "kind must be pink/rain/white" bad_args; return 1 ;; esac
      f2_ensure; mkdir -p "$F2_TMP/features2" 2>/dev/null; rm -f "$F2_DIR"/whitenoise_*.wav 2>/dev/null; _wav="$F2_TMP/features2/whitenoise_${_kind}.wav"
      f2_whitenoise_gen "$_kind" "$_wav" || { f2_err "noise synthesis failed" synth_failed; return 1; }
      f2_ok "noise wav generated" "{\"wav\":\"$(f2_jesc "$_wav")\",\"bytes\":$(wc -c < "$_wav" | tr -d ' ')}" ;;
    *) f2_err "whitenoise action must be start/stop/stop_fade/gen" bad_action; return 1 ;;
  esac
}

# ================= 6. ReplayGain =================
f2_rg_table() { printf '%s/replaygain.tsv' "$F2_DIR"; }
f2_act_replaygain() {
  case "$1" in
    scan)
      f2_have ffmpeg || { f2_err "binary_missing: ffmpeg (volumedetect) not in rootfs; ReplayGain scan unavailable" binary_missing; return 1; }
      _dir="${2:-$(f2_get replaygain music_dir /data/music)}"
      [ -d "$_dir" ] || { f2_err "music dir not found: $_dir" bad_args; return 1; }
      _target=$(f2_get replaygain target_db -14); _max=$(f2_get replaygain max_offset_db 12)
      f2_ensure; _tbl=$(f2_rg_table); _tmp="$_tbl.tmp.$$"; : > "$_tmp"
      _n=0; _fail=0
      for _f in "$_dir"/*.mp3 "$_dir"/*.m4a "$_dir"/*.aac "$_dir"/*.ogg "$_dir"/*.wav "$_dir"/*.flac; do
        [ -f "$_f" ] || continue
        _mean=$(ffmpeg -i "$_f" -af volumedetect -f null - 2>&1 \
          | sed -n 's/.*mean_volume:[[:space:]]*\([-0-9.]*\) dB.*/\1/p' | head -1)
        if f2_is_num "$_mean"; then
          _off=$(awk -v t="$_target" -v m="$_mean" -v mx="$_max" \
            'BEGIN{o=t-m; if(o>mx)o=mx; if(o<-mx)o=-mx; printf "%.1f", o}')
          printf '%s\t%s\t%s\n' "$_f" "$_mean" "$_off" >> "$_tmp"; _n=$((_n+1))
        else _fail=$((_fail+1)); fi
      done
      mv -f "$_tmp" "$_tbl" 2>/dev/null || { f2_err "table write failed" write_failed; return 1; }
      f2_state_set replaygain last_scan "$(f2_now)"; f2_state_set replaygain count "$_n"
      f2_ok "ReplayGain scan done" "{\"scanned\":$_n,\"failed\":$_fail,\"table\":\"$(f2_jesc "$_tbl")\"}" ;;
    offset) # <file> -> offset db from table
      [ -n "$2" ] || { f2_err "file argument required" bad_args; return 1; }
      _off=$(awk -F'\t' -v f="$2" '$1==f{print $3; exit}' "$(f2_rg_table)" 2>/dev/null)
      [ -n "$_off" ] || { f2_err "no ReplayGain entry for: $2 (scan first)" not_found; return 1; }
      f2_ok "offset found" "{\"file\":\"$(f2_jesc "$2")\",\"offset_db\":$_off}" ;;
    apply) # <file> <base_volume_percent> -> sets volume base+offset(approx 1dB=4%)
      _off=$(awk -F'\t' -v f="$2" '$1==f{print $3; exit}' "$(f2_rg_table)" 2>/dev/null)
      [ -n "$_off" ] || { f2_err "no ReplayGain entry for: $2" not_found; return 1; }
      f2_in_range "$3" 0 100 || { f2_err "base volume must be 0..100" bad_args; return 1; }
      _vol=$(awk -v b="$3" -v o="$_off" 'BEGIN{v=int(b+o*4+0.5); if(v<0)v=0; if(v>100)v=100; print v}')
      f2_vol_set "$_vol" || { f2_err "volume set/readback failed" volume_failed; return 1; }
      f2_ok "volume adjusted by ReplayGain offset" "{\"offset_db\":$_off,\"volume\":$_vol}" ;;
    table)
      _rows=""; _first=1
      if [ -f "$(f2_rg_table)" ]; then
        while IFS="$(printf '\t')" read -r _f _m _o; do
          [ -n "$_f" ] || continue
          [ "$_first" = "1" ] && _first=0 || _rows="$_rows,"
          _rows="$_rows{\"file\":\"$(f2_jesc "$_f")\",\"mean_db\":$_m,\"offset_db\":$_o}"
        done < "$(f2_rg_table)"
      fi
      f2_ok "ReplayGain table" "{\"entries\":[$_rows]}" ;;
    *) f2_err "replaygain action must be scan/offset/apply/table" bad_action; return 1 ;;
  esac
}

# ================= 7. Network watchdog =================
f2_netwatch_gateway() {
  _g=$(f2_get netwatch gateway "")
  [ -n "$_g" ] && { printf '%s' "$_g"; return 0; }
  route -n 2>/dev/null | awk '$1=="0.0.0.0"{print $2; exit}'
}
f2_netwatch_check() { # prints JSON data; reconnects after threshold
  f2_have ping || { printf '{"error":"binary_missing:ping"}'; return 1; }
  _gw=$(f2_netwatch_gateway); _dns=$(f2_get netwatch dns_target 223.5.5.5)
  _gw_ok=false; _dns_ok=false
  [ -n "$_gw" ] && ping -c 1 -W 2 "$_gw" >/dev/null 2>&1 && _gw_ok=true
  ping -c 1 -W 2 "$_dns" >/dev/null 2>&1 && _dns_ok=true
  _fails=$(f2_state_get netwatch fails 0); case "$_fails" in ''|*[!0-9]*) _fails=0 ;; esac
  _action=none
  if [ "$_gw_ok" = "true" ] || [ "$_dns_ok" = "true" ]; then
    _fails=0
  else
    _fails=$((_fails + 1))
    if [ "$_fails" -ge "$(f2_get netwatch fail_threshold 3)" ] \
       && [ "$(f2_get netwatch reconnect 1)" = "1" ]; then
      if f2_have wpa_cli; then
        _iface=$(f2_get netwatch iface wlan0)
        if f2_timeout 5 wpa_cli -i "$_iface" reconnect >/dev/null 2>&1 \
           || f2_timeout 5 wpa_cli -i "$_iface" reassociate >/dev/null 2>&1; then
          _action=reconnected; _fails=0
          f2_state_set netwatch last_reconnect "$(f2_now)"
        else _action=reconnect_failed; fi
      else _action="binary_missing:wpa_cli"; fi
    fi
  fi
  f2_state_set netwatch fails "$_fails"
  f2_state_set netwatch last_check "$(f2_now)"
  f2_state_set netwatch gw_ok "$_gw_ok"; f2_state_set netwatch dns_ok "$_dns_ok"
  f2_log "netwatch gw=$_gw:$_gw_ok dns=$_dns:$_dns_ok fails=$_fails action=$_action"
  printf '{"gateway":"%s","gateway_ok":%s,"dns":"%s","dns_ok":%s,"consecutive_fails":%s,"action":"%s"}' \
    "$(f2_jesc "$_gw")" "$_gw_ok" "$(f2_jesc "$_dns")" "$_dns_ok" "$_fails" "$_action"
  return 0
}
f2_act_netwatch() {
  case "$1" in
    check) _d=$(f2_netwatch_check) || { f2_err "netwatch check failed: $_d" netwatch_failed; return 1; }
      f2_ok "netwatch checked" "$_d" ;;
    reconnect)
      f2_have wpa_cli || { f2_err "binary_missing: wpa_cli" binary_missing; return 1; }
      _iface=$(f2_get netwatch iface wlan0)
      f2_timeout 5 wpa_cli -i "$_iface" reconnect >/dev/null 2>&1 \
        || f2_timeout 5 wpa_cli -i "$_iface" reassociate >/dev/null 2>&1 \
        || { f2_err "wpa_cli reconnect failed on $_iface" reconnect_failed; return 1; }
      f2_state_set netwatch last_reconnect "$(f2_now)"
      f2_ok "WiFi reconnect requested on $_iface" 'null' ;;
    *) f2_err "netwatch action must be check/reconnect" bad_action; return 1 ;;
  esac
}

# ================= 8. Pomodoro =================
f2_pomodoro_state() { # prints JSON data, advances phase when due (daemon/action)
  _phase=$(f2_state_get pomodoro phase idle)
  _end=$(f2_state_get pomodoro end 0); case "$_end" in ''|*[!0-9]*) _end=0 ;; esac
  _cycle=$(f2_state_get pomodoro cycle 0); case "$_cycle" in ''|*[!0-9]*) _cycle=0 ;; esac
  _now=$(f2_now); _remain=0
  [ "$_end" -gt "$_now" ] && _remain=$((_end - _now))
  printf '{"phase":"%s","cycle":%s,"cycles":%s,"end":%s,"remain_seconds":%s}' \
    "$_phase" "$_cycle" "$(f2_get pomodoro cycles 4)" "$_end" "$_remain"
}
f2_pomodoro_tick() { # called by daemon; transitions + announce/LED
  _phase=$(f2_state_get pomodoro phase idle)
  [ "$_phase" = "idle" ] && return 0
  _end=$(f2_state_get pomodoro end 0); case "$_end" in ''|*[!0-9]*) _end=0 ;; esac
  [ "$(f2_now)" -ge "$_end" ] || return 0
  _cycle=$(f2_state_get pomodoro cycle 1); case "$_cycle" in ''|*[!0-9]*) _cycle=1 ;; esac
  _cycles=$(f2_get pomodoro cycles 4)
  if [ "$_phase" = "work" ]; then
    [ "$(f2_get pomodoro voice 1)" = "1" ] && announce_event warn "专注结束，休息一下" >/dev/null
    [ "$(f2_get pomodoro led 1)" = "1" ] && f2_led_write 0 80 0 >/dev/null 2>&1
    if [ "$_cycle" -ge "$_cycles" ]; then
      f2_state_set pomodoro phase done; f2_state_set pomodoro end 0
      [ "$(f2_get pomodoro voice 1)" = "1" ] && announce_event info "番茄钟全部完成" >/dev/null
    else
      f2_state_set pomodoro phase break
      f2_state_set pomodoro end $(($(f2_now) + $(f2_get pomodoro break_minutes 5) * 60))
    fi
  else
    _cycle=$((_cycle + 1))
    f2_state_set pomodoro cycle "$_cycle"; f2_state_set pomodoro phase work
    f2_state_set pomodoro end $(($(f2_now) + $(f2_get pomodoro work_minutes 25) * 60))
    [ "$(f2_get pomodoro voice 1)" = "1" ] && announce_event info "休息结束，开始专注" >/dev/null
    [ "$(f2_get pomodoro led 1)" = "1" ] && f2_led_write 80 0 0 >/dev/null 2>&1
  fi
  f2_log "pomodoro tick -> $(f2_state_get pomodoro phase) cycle=$_cycle"
  return 0
}
f2_act_pomodoro() {
  case "$1" in
    start)
      f2_state_set pomodoro phase work; f2_state_set pomodoro cycle 1
      f2_state_set pomodoro end $(($(f2_now) + $(f2_get pomodoro work_minutes 25) * 60))
      [ "$(f2_get pomodoro led 1)" = "1" ] && f2_led_write 80 0 0 >/dev/null 2>&1
      f2_ok "pomodoro started" "$(f2_pomodoro_state)" ;;
    stop)
      f2_state_set pomodoro phase idle; f2_state_set pomodoro end 0; f2_state_set pomodoro cycle 0
      [ "$(f2_get pomodoro led 1)" = "1" ] && f2_led_write 0 0 0 >/dev/null 2>&1
      f2_ok "pomodoro stopped" "$(f2_pomodoro_state)" ;;
    status) f2_pomodoro_tick; f2_ok "pomodoro" "$(f2_pomodoro_state)" ;;
    tick) f2_pomodoro_tick; f2_ok "pomodoro ticked" "$(f2_pomodoro_state)" ;;
    *) f2_err "pomodoro action must be start/stop/status" bad_action; return 1 ;;
  esac
}

# ================= 9. Ambient data LED =================
f2_ambled_color() { # prints "r g b label"
  _src=$(f2_get ambled source temp); _bri=$(f2_get ambled brightness 60)
  case "$_src" in
    play)
      if f2_playing; then awk -v b="$_bri" 'BEGIN{printf "0 %d %d playing", b*0.6, b}'
      else awk -v b="$_bri" 'BEGIN{printf "%d %d %d idle", b*0.2, b*0.2, b*0.2}'; fi ;;
    air) # humidity as air-comfort proxy (no AQ sensor on device)
      _mac=$(f2_get ambled sensor_mac ""); _hum=""
      [ -n "$_mac" ] && _hum=$(f2_ble_sensor "$_mac" | awk '{print $2}')
      f2_is_num "$_hum" || { printf ''; return 1; }
      awk -v h="$_hum" -v b="$_bri" 'BEGIN{
        if(h<30) printf "%d %d 0 dry", b, b*0.5
        else if(h<=60) printf "0 %d 0 comfortable", b
        else printf "0 %d %d humid", b*0.4, b }' ;;
    *) # temp: blue cold -> green comfy -> red hot
      _mac=$(f2_get ambled sensor_mac ""); _temp=""
      [ -n "$_mac" ] && _temp=$(f2_ble_sensor "$_mac" | awk '{print $1}')
      [ -n "$_temp" ] || _temp=$(f2_thermostat_temp)
      f2_is_num "$_temp" || { printf ''; return 1; }
      awk -v t="$_temp" -v b="$_bri" 'BEGIN{
        if(t<18) printf "0 %d %d cold", b*0.3, b
        else if(t<24) printf "0 %d %d cool", b, b*0.5
        else if(t<28) printf "0 %d 0 comfortable", b
        else if(t<32) printf "%d %d 0 warm", b, b*0.45
        else printf "%d 0 0 hot", b }' ;;
  esac
}
f2_act_ambled() {
  case "$1" in
    apply)
      f2_led_node >/dev/null || { f2_err "LED sysfs node not found (led_rgb); this model may not support it" hw_missing; return 1; }
      if [ -f "$F2_DATA/led_enabled" ]; then
        f2_err "led_guard owns the ring (led_enabled marker); disable LED effects first" led_busy; return 1
      fi
      _c=$(f2_ambled_color)
      [ -n "$_c" ] || { f2_err "no sensor data for source=$(f2_get ambled source temp) (BLE cache empty?)" no_data; return 1; }
      set -- $_c
      f2_led_write "$1" "$2" "$3" || { f2_err "LED write failed" hw_failed; return 1; }
      f2_state_set ambled last_color "$1 $2 $3"; f2_state_set ambled last_label "$4"
      f2_state_set ambled last_apply "$(f2_now)"
      f2_ok "ambient LED applied" "{\"rgb\":[$1,$2,$3],\"label\":\"$4\",\"source\":\"$(f2_get ambled source temp)\"}" ;;
    off) f2_led_write 0 0 0 || { f2_err "LED write failed" hw_failed; return 1; }
      f2_ok "ambient LED off" 'null' ;;
    preview) _c=$(f2_ambled_color)
      [ -n "$_c" ] || { f2_err "no sensor data" no_data; return 1; }
      set -- $_c; f2_ok "ambient LED preview" "{\"rgb\":[$1,$2,$3],\"label\":\"$4\"}" ;;
    *) f2_err "ambled action must be apply/off/preview" bad_action; return 1 ;;
  esac
}

# ================= 10. BLE find-my =================
f2_act_blefind() {
  case "$1" in
    locate)
      _mac="${2:-$(f2_get blefind mac "")}"
      f2_mac_ok "$_mac" || { f2_err "valid MAC required (config blefind.mac or arg)" bad_args; return 1; }
      _e=$(f2_ble_scan_once "$(f2_get blefind scan_seconds 10)") \
        || { f2_err "BLE scan failed: $_e" ble_scan_failed; return 1; }
      _vals=$(f2_ble_sensor "$_mac")
      _rssi=$(printf '%s' "$_vals" | awk '{print $4}')
      case "$_rssi" in ''|*[!0-9-]*) 
        [ "$(f2_get blefind voice 1)" = "1" ] && announce_event warn "没有找到该蓝牙设备" >/dev/null
        f2_err "device $_mac not seen in scan" not_found; return 1 ;;
      esac
      _dist=$(awk -v r="$_rssi" 'BEGIN{
        if(r>=-55) print "very_close 近在咫尺"
        else if(r>=-70) print "near 附近"
        else if(r>=-85) print "far 较远"
        else print "very_far 很远" }')
      _key=$(printf '%s' "$_dist" | awk '{print $1}'); _zh=$(printf '%s' "$_dist" | awk '{print $2}')
      f2_state_set blefind last_mac "$_mac"; f2_state_set blefind last_rssi "$_rssi"
      f2_state_set blefind last_ts "$(f2_now)"
      [ "$(f2_get blefind voice 1)" = "1" ] && announce_event info "设备${_zh}，信号强度 ${_rssi}" >/dev/null
      f2_ok "device located" "{\"mac\":\"$_mac\",\"rssi\":$_rssi,\"distance\":\"$_key\",\"label\":\"$_zh\"}" ;;
    *) f2_err "blefind action must be locate" bad_action; return 1 ;;
  esac
}

# ================= 11. Line-in restream =================
# Default OFF; start requires confirm=1. File mode is space-capped;
# HTTP mode serves one client via nc (raw WAV stream).
f2_act_linein() {
  case "$1" in
    start)
      [ "${2:-}" = "confirm=1" ] || { f2_err "line-in capture requires confirm=1 (records AUX IN; check space/privacy)" confirm_required; return 1; }
      f2_have arecord || { f2_err "binary_missing: arecord" binary_missing; return 1; }
      f2_pid_alive "$F2_TMP/features2/linein.pid" >/dev/null \
        && { f2_err "line-in already running" already_running; return 1; }
      _lerr=$(f2_mic_acquire features2_linein) || { f2_err "$_lerr" mic_busy; return 1; }
      _mode=$(f2_get linein mode file); _dev=$(f2_get linein device default)
      _maxmin=$(f2_get linein max_minutes 30); _maxmb=$(f2_get linein max_mb 200)
      f2_ensure
      if [ "$_mode" = "http" ]; then
        f2_have nc || { f2_err "binary_missing: nc (HTTP mode)" binary_missing; return 1; }
        _port=$(f2_get linein http_port 18080)
        _rp=$(f2_reserved_port "$_port")
        [ -z "$_rp" ] || { f2_mic_release features2_linein; f2_err "Line-in HTTP 端口 $_port 与本机已占用服务冲突：$_rp，请改 http_port 后重试" port_conflict; return 1; }
        ( f2_timeout $((_maxmin * 60)) sh -c \
            "arecord -D '$_dev' -f S16_LE -r 16000 -c 1 -t wav 2>/dev/null | nc -l -p $_port" \
        ) </dev/null >/dev/null 2>&1 &
        _pid=$!; _target="http://<device-ip>:$_port/ (single client, raw WAV)"
      else
        _dir=$(f2_get linein out_dir ""); [ -n "$_dir" ] || _dir="$F2_DIR/linein"
        mkdir -p "$_dir" 2>/dev/null || { f2_err "cannot create out_dir $_dir" write_failed; return 1; }
        _free_kb=$(df -k "$_dir" 2>/dev/null | awk 'NR==2{print $4}')
        case "$_free_kb" in ''|*[!0-9]*) _free_kb=0 ;; esac
        [ "$_free_kb" -gt $((_maxmb * 1024)) ] \
          || { f2_err "insufficient free space in $_dir (${_free_kb}KB free, cap ${_maxmb}MB)" no_space; return 1; }
        _target="$_dir/linein_$(f2_now).wav"
        ( f2_timeout $((_maxmin * 60)) arecord -D "$_dev" -f S16_LE -r 16000 -c 1 \
            -t wav "$_target" >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 &
        _pid=$!
      fi
      printf '%s\n' "$_pid" > "$F2_TMP/features2/linein.pid" 2>/dev/null
      sleep 0.3 2>/dev/null || sleep 1
      kill -0 "$_pid" 2>/dev/null || { rm -f "$F2_TMP/features2/linein.pid"; f2_mic_release features2_linein
        f2_err "Line-in 采集失败：arecord 立即退出（AUX 设备 $_dev 不可用？）" capture_failed; return 1; }
      f2_state_set linein mode "$_mode"; f2_state_set linein target "$_target"
      f2_state_set linein started "$(f2_now)"
      f2_ok "line-in capture started (auto-stop ${_maxmin}min, cap ${_maxmb}MB)" \
        "{\"mode\":\"$_mode\",\"pid\":$_pid,\"target\":\"$(f2_jesc "$_target")\",\"warning\":\"AUX IN audio is being captured/streamed\"}" ;;
    stop)
      _pid=$(f2_pid_alive "$F2_TMP/features2/linein.pid")
      [ -n "$_pid" ] && kill "$_pid" 2>/dev/null
      rm -f "$F2_TMP/features2/linein.pid" 2>/dev/null
      f2_mic_release features2_linein
      f2_ok "Line-in 采集已停止" 'null' ;;
    *) f2_err "linein action must be start/stop" bad_action; return 1 ;;
  esac
}

# ================= status + dispatch + daemon =================
f2_feature_status() { # <feature> -> JSON object
  _f="$1"; _en=false; f2_enabled "$_f" && _en=true
  _extra=""
  case "$_f" in
    mqtt) _extra=",\"broker\":\"$(f2_jesc "$(f2_get mqtt broker "")")\",\"last_publish\":$(f2_state_get mqtt last_publish 0),\"backend\":\"$(f2_have mosquitto_pub && echo mosquitto_pub || echo nc-minimal)\"" ;;
    ble) _extra=",\"last_scan\":$(f2_state_get ble last_scan 0),\"last_count\":$(f2_state_get ble last_count 0),\"backoff\":$(f2_state_get ble backoff 0),\"last_error\":\"$(f2_jesc "$(f2_state_get ble last_error "")")\",\"cache\":$(f2_ble_cache_json)" ;;
    announce) _n=$(ls "$F2_TMP/features2/announce_q" 2>/dev/null | wc -l | tr -d ' ')
      _extra=",\"queue_depth\":${_n:-0},\"last_level\":\"$(f2_state_get announce last_level "")\",\"last_vol\":$(f2_state_get announce last_vol 0),\"last_error\":\"$(f2_jesc "$(f2_state_get announce last_error "")")\"" ;;
    thermostat) _extra=",\"last_temp\":\"$(f2_state_get thermostat last_temp "")\",\"last_decision\":\"$(f2_state_get thermostat last_decision "")\",\"last_action\":\"$(f2_state_get thermostat last_action none)\",\"last_error\":\"$(f2_jesc "$(f2_state_get thermostat last_error "")")\"" ;;
    whitenoise) _run=false; f2_pid_alive "$F2_TMP/features2/whitenoise.pid" >/dev/null && _run=true
      _extra=",\"playing\":$_run,\"kind\":\"$(f2_state_get whitenoise kind "")\",\"deadline\":$(f2_state_get whitenoise deadline 0)" ;;
    replaygain) _extra=",\"ffmpeg\":$(f2_have ffmpeg && echo true || echo false),\"entries\":$(f2_state_get replaygain count 0),\"last_scan\":$(f2_state_get replaygain last_scan 0)" ;;
    netwatch) _extra=",\"fails\":$(f2_state_get netwatch fails 0),\"last_check\":$(f2_state_get netwatch last_check 0),\"last_reconnect\":$(f2_state_get netwatch last_reconnect 0)" ;;
    pomodoro) _extra=",\"state\":$(f2_pomodoro_state)" ;;
    ambled) _hw=false; f2_led_node >/dev/null && _hw=true
      _extra=",\"hw_present\":$_hw,\"last_color\":\"$(f2_state_get ambled last_color "")\",\"last_label\":\"$(f2_state_get ambled last_label "")\"" ;;
    blefind) _extra=",\"last_mac\":\"$(f2_state_get blefind last_mac "")\",\"last_rssi\":\"$(f2_state_get blefind last_rssi "")\"" ;;
    linein) _run=false; f2_pid_alive "$F2_TMP/features2/linein.pid" >/dev/null && _run=true
      _extra=",\"running\":$_run,\"mode\":\"$(f2_state_get linein mode "")\",\"target\":\"$(f2_jesc "$(f2_state_get linein target "")")\"" ;;
  esac
  printf '{"enabled":%s%s}' "$_en" "$_extra"
}
features2_status_json() {
  _out=""; _first=1
  for _f in $F2_FEATURES; do
    [ "$_first" = "1" ] && _first=0 || _out="$_out,"
    _out="$_out\"$_f\":$(f2_feature_status "$_f")"
  done
  _daemon=false; f2_pid_alive "$F2_TMP/features2/daemon.pid" >/dev/null && _daemon=true
  printf '{"ok":true,"data":{"daemon_running":%s,"mem_available_mb":%s,"mem_budget_warning":"%s","mic_shared_users":"唤醒词/HA卫星/声级/音调检测/睡眠监测/字幕/卡拉OK/Line-in/语音留言/房间校正/DOA/环境音/ASR/声纹（采集单例锁）","features":{%s}}}\n' "$_daemon" "$(f2_mem_avail_mb)" "$(f2_jesc "$(f2_mem_budget_warn)")" "$_out"
}
features2_action() { # <feature> <action> [args...]
  _f="$1"; _a="$2"; shift 2 2>/dev/null
  f2_feature_ok "$_f" || { f2_err "unknown feature: $_f" unknown_feature; return 1; }
  [ -n "$_a" ] || { f2_err "action required" bad_action; return 1; }
  case "$_f" in
    mqtt) f2_act_mqtt "$_a" "$@" ;;
    ble) f2_act_ble "$_a" "$@" ;;
    announce) f2_act_announce "$_a" "$@" ;;
    thermostat) f2_act_thermostat "$_a" "$@" ;;
    whitenoise) f2_act_whitenoise "$_a" "$@" ;;
    replaygain) f2_act_replaygain "$_a" "$@" ;;
    netwatch) f2_act_netwatch "$_a" "$@" ;;
    pomodoro) f2_act_pomodoro "$_a" "$@" ;;
    ambled) f2_act_ambled "$_a" "$@" ;;
    blefind) f2_act_blefind "$_a" "$@" ;;
    linein) f2_act_linein "$_a" "$@" ;;
  esac
}
f2_any_enabled() {
  for _f in $F2_FEATURES; do f2_enabled "$_f" && return 0; done
  return 1
}
f2_due() { # <now> <last> <interval>: due also when clock stepped back
  case "$2" in ''|*[!0-9]*) return 0 ;; esac
  [ "$2" -gt "$1" ] && return 0
  [ $(($1 - $2)) -ge "$3" ]
}

features2_daemon() { # periodic worker; exits when nothing enabled
  f2_ensure
  exec 6>"$F2_TMP/features2/daemon.lock" 2>/dev/null || return 1
  flock -n 6 2>/dev/null || { exec 6>&-; return 0; }
  printf '%s\n' "$$" > "$F2_TMP/features2/daemon.pid" 2>/dev/null
  trap 'rm -f "$F2_TMP/features2/daemon.pid"; exit 0' TERM INT
  f2_log "features2 daemon started"
  _mqtt_sub_pid=""
  while f2_any_enabled; do
    _now=$(f2_now)
    if f2_enabled mqtt && [ -n "$(f2_get mqtt broker "")" ]; then
      if [ -z "$_mqtt_sub_pid" ] || ! kill -0 "$_mqtt_sub_pid" 2>/dev/null; then
        ( f2_mqtt_subscriber </dev/null >/dev/null 2>&1 ) 6>&- &
        _mqtt_sub_pid=$!
      fi
      _last=$(f2_state_get mqtt last_publish 0)
      if f2_due "$_now" "$_last" "$(f2_get mqtt publish_interval 60)"; then
        features2_action mqtt publish_state >/dev/null 2>&1
      fi
    fi
    if f2_enabled ble; then
      _last=$(f2_state_get ble last_scan 0); _bo=$(f2_state_get ble backoff 0)
      case "$_bo" in ''|*[!0-9]*) _bo=0 ;; esac
      _wait=$(( $(f2_get ble interval 300) * (_bo + 1) ))
      f2_due "$_now" "$_last" "$_wait" && features2_action ble scan >/dev/null 2>&1
    fi
    if f2_enabled thermostat; then
      _last=$(f2_state_get thermostat last_check 0)
      f2_due "$_now" "$_last" "$(f2_get thermostat check_interval 120)" \
        && features2_action thermostat check >/dev/null 2>&1
    fi
    if f2_enabled netwatch; then
      _last=$(f2_state_get netwatch last_check 0)
      f2_due "$_now" "$_last" "$(f2_get netwatch interval 60)" \
        && features2_action netwatch check >/dev/null 2>&1
    fi
    f2_enabled pomodoro && f2_pomodoro_tick
    if f2_enabled whitenoise; then
      _dl=$(f2_state_get whitenoise deadline 0)
      if [ "${_dl:-0}" -gt 0 ] && [ "$_now" -ge "$_dl" ]; then
        f2_whitenoise_stop fade; f2_log "whitenoise timer stop (faded)"
      fi
    fi
    if f2_enabled ambled; then
      _last=$(f2_state_get ambled last_apply 0)
      f2_due "$_now" "$_last" "$(f2_get ambled interval 30)" \
        && features2_action ambled apply >/dev/null 2>&1
    fi
    sleep 5 6>&- 2>/dev/null & wait $! 2>/dev/null
  done
  [ -n "$_mqtt_sub_pid" ] && kill "$_mqtt_sub_pid" 2>/dev/null
  rm -f "$F2_TMP/features2/daemon.pid" 2>/dev/null
  f2_log "features2 daemon stopped (nothing enabled)"
  return 0
}
