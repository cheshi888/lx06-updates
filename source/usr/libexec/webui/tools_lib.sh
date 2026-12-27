#!/bin/sh
# LX06 v6.5 tool-calling layer: built-in speaker tools for the AI assistant.
#
# Source this file; public interface:
#   tools_registry_json          OpenAI "tools" array (enabled tools only)
#   tools_list_json              all tools for WebUI, each with "enabled"
#   tools_enabled_check <name>   rc 0 = enabled, rc 1 = disabled/unknown
#   tools_set_enabled <name> <0|1>
#                                persist switch, prints one-line JSON
#   tool_exec <name> <args_json> execute, prints ONE line of JSON:
#                                {"ok":true,"tool":"<name>","result":{...}}
#                                {"ok":false,"tool":"<name>","error":"..."}
#                                rc matches ok. Arguments are strictly
#                                validated (types/ranges/whitelists, unknown
#                                keys rejected) and every write is verified
#                                by reading the device state back; a readback
#                                mismatch is an explicit error, never a fake
#                                success.
#
# Switches live in /data/webui/tools.conf (name=0|1 per line). A missing
# file or missing key means enabled (default: everything on).
#
# The master switch is settings.conf tools_enabled in ai_lib.sh; this file
# only owns the per-tool switches.
#
# Env overrides (same pattern as AI_*/FEAT_* elsewhere; used by the host
# mock tests, defaults are the on-device paths):
#   WEBUI_DATA, TOOLS_CONF, TOOLS_JQ/AI_JQ, TOOLS_UBUS/AI_UBUS,
#   TOOLS_TAS_EQ, TOOLS_AUDIO_GAIN, TOOLS_DTS_CTL, TOOLS_FEATURES_LIB,
#   TOOLS_NET_LIB, TOOLS_CONF_ATOMIC, TOOLS_PROC, TOOLS_TIMEOUT,
#   TOOLS_SETTLE (seconds to wait before media/IR readback, default 0.2)

TOOLS_DATA="${WEBUI_DATA:-/data/webui}"
TOOLS_CONF="${TOOLS_CONF:-$TOOLS_DATA/tools.conf}"
TOOLS_JQ="${TOOLS_JQ:-${AI_JQ:-/usr/libexec/webui/jq}}"
if [ ! -x "$TOOLS_JQ" ] && command -v jq >/dev/null 2>&1; then
  TOOLS_JQ=jq
fi
TOOLS_UBUS="${TOOLS_UBUS:-${AI_UBUS:-ubus}}"
TOOLS_TAS_EQ="${TOOLS_TAS_EQ:-/usr/bin/tas_eq}"
TOOLS_AUDIO_GAIN="${TOOLS_AUDIO_GAIN:-/usr/bin/audio_gain}"
TOOLS_DTS_CTL="${TOOLS_DTS_CTL:-/usr/libexec/webui/dts_ctl.sh}"
TOOLS_FEATURES_LIB="${TOOLS_FEATURES_LIB:-/usr/libexec/webui/features_lib.sh}"
TOOLS_NET_LIB="${TOOLS_NET_LIB:-/usr/libexec/webui/net_lib.sh}"
TOOLS_CONF_ATOMIC="${TOOLS_CONF_ATOMIC:-/usr/libexec/webui/conf_atomic.sh}"
TOOLS_PROC="${TOOLS_PROC:-/proc}"
TOOLS_TIMEOUT="${TOOLS_TIMEOUT:-timeout}"
TOOLS_SETTLE="${TOOLS_SETTLE:-0.2}"

TOOLS_NAMES="get_device_status get_ip set_volume media_control set_eq_preset set_dts_mode set_gain ir_send_scene announce cloud_music"
TOOLS_EQ_PRESETS="stock bass vocal bright warm stock_pro bass_pro vocal_pro bright_pro warm_pro"

# ---------------------------------------------------------------- helpers

tools_jesc() {
  awk '
    BEGIN { ORS = ""; first = 1 }
    {
      if (!first) printf "\\n"
      first = 0
      gsub(/\\/, "\\\\")
      gsub(/"/, "\\\"")
      gsub(/\t/, "\\t")
      gsub(/\r/, "")
      printf "%s", $0
    }
  '
}

_tools_known() {
  case " $TOOLS_NAMES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

_tools_label() {
  case "$1" in
    get_device_status) printf '%s' '设备状态' ;;
    get_ip)            printf '%s' 'IP 地址' ;;
    set_volume)        printf '%s' '设置音量' ;;
    media_control)     printf '%s' '播放控制' ;;
    set_eq_preset)     printf '%s' '均衡预设' ;;
    set_dts_mode)      printf '%s' 'DTS 模式' ;;
    set_gain)          printf '%s' '输出增益' ;;
    ir_send_scene)     printf '%s' '红外场景' ;;
    announce)          printf '%s' '语音播报' ;;
    cloud_music)       printf '%s' '网盘音乐' ;;
    *)                 printf '%s' "$1" ;;
  esac
}

_tools_desc() {
  case "$1" in
    get_device_status) printf '%s' '查询音箱当前状态：IP、音量、播放状态、均衡预设、DTS、增益、内存与负载。用户问音箱状态/现在什么情况时调用。' ;;
    get_ip)            printf '%s' '查询音箱当前 IP 地址和 Web 后台地址。用户问 IP 地址/后台地址时调用。' ;;
    set_volume)        printf '%s' '设置播放音量。volume 为绝对音量 0-100，或用 delta 相对增减（-50 到 50，如大声点用 delta=10）。二选一。' ;;
    media_control)     printf '%s' '控制播放：play 播放/继续，pause 暂停，stop 停止，next 下一首，prev 上一首。' ;;
    set_eq_preset)     printf '%s' '切换 TAS5805 均衡预设：stock 原厂调音，bass 低音增强，vocal 人声增强，bright 明亮高音，warm 柔和夜间；加 _pro 后缀为专业版（电平 -6dB 归一化）。' ;;
    set_dts_mode)      printf '%s' '控制 DTS 音效：mode 0 温和模式，1 清澈人声，2 澎湃低音（给 mode 会自动开启 DTS）；enabled=false 关闭 DTS，enabled=true 只开启不改模式。' ;;
    set_gain)          printf '%s' '设置 TAS5805 输出增益 db，整数 0-8 dB。仅当用户明确要求增益/输出电平时调用，普通音量大小用 set_volume。' ;;
    ir_send_scene)     printf '%s' '执行一个已保存的红外场景（控制电视/空调等），name 为场景名。场景不存在时错误里会列出可用场景。' ;;
    cloud_music)       printf '%s' '播放用户网盘（WebDAV）里的音乐，支持无损 FLAC/WAV。action=play 时 query 为歌名关键词（留空播收藏第一首）；action=search 只搜索不播放；action=favorites 列收藏。用户说播放网盘音乐/无损音乐/我网盘里的歌时调用。' ;;
    announce)          printf '%s' '用音箱 TTS 朗读一段文字。仅当用户明确要求播报/提醒/喊话时调用；普通回答不要调用，回答本身会被朗读。' ;;
    *)                 printf '%s' '' ;;
  esac
}

_tools_params() {
  case "$1" in
    get_device_status|get_ip)
      printf '%s' '{"type":"object","properties":{},"additionalProperties":false}' ;;
    set_volume)
      printf '%s' '{"type":"object","properties":{"volume":{"type":"integer","minimum":0,"maximum":100,"description":"绝对音量 0-100"},"delta":{"type":"integer","minimum":-50,"maximum":50,"description":"相对增减 -50 到 50"}},"additionalProperties":false}' ;;
    media_control)
      printf '%s' '{"type":"object","properties":{"action":{"type":"string","enum":["play","pause","stop","next","prev"]}},"required":["action"],"additionalProperties":false}' ;;
    set_eq_preset)
      printf '%s' '{"type":"object","properties":{"preset":{"type":"string","enum":["stock","bass","vocal","bright","warm","stock_pro","bass_pro","vocal_pro","bright_pro","warm_pro"]}},"required":["preset"],"additionalProperties":false}' ;;
    set_dts_mode)
      printf '%s' '{"type":"object","properties":{"mode":{"type":"integer","enum":[0,1,2]},"enabled":{"type":"boolean"}},"additionalProperties":false}' ;;
    set_gain)
      printf '%s' '{"type":"object","properties":{"db":{"type":"integer","minimum":0,"maximum":8}},"required":["db"],"additionalProperties":false}' ;;
    ir_send_scene)
      printf '%s' '{"type":"object","properties":{"name":{"type":"string","description":"红外场景名，仅字母数字下划线连字符，最长 32"}},"required":["name"],"additionalProperties":false}' ;;
    cloud_music)
      printf '%s' '{"type":"object","properties":{"action":{"type":"string","enum":["play","search","favorites"]},"query":{"type":"string","description":"歌名关键词，可留空"}},"required":["action"],"additionalProperties":false}' ;;
    announce)
      printf '%s' '{"type":"object","properties":{"text":{"type":"string","description":"要朗读的文字，最长 200 字"}},"required":["text"],"additionalProperties":false}' ;;
    *) printf '%s' '{"type":"object","properties":{},"additionalProperties":false}' ;;
  esac
}

# allowed argument keys per tool (space separated, may be empty)
_tools_keys() {
  case "$1" in
    set_volume)    printf '%s' 'volume delta' ;;
    media_control) printf '%s' 'action' ;;
    set_eq_preset) printf '%s' 'preset' ;;
    set_dts_mode)  printf '%s' 'mode enabled' ;;
    set_gain)      printf '%s' 'db' ;;
    ir_send_scene) printf '%s' 'name' ;;
    announce)      printf '%s' 'text' ;;
    cloud_music)   printf '%s' 'action query' ;;
    *)             printf '%s' '' ;;
  esac
}

_tools_eq_name() {
  case "$1" in
    stock)      printf '%s' '原厂调音' ;;
    bass)       printf '%s' '低音增强' ;;
    vocal)      printf '%s' '人声增强' ;;
    bright)     printf '%s' '明亮高音' ;;
    warm)       printf '%s' '柔和夜间' ;;
    stock_pro)  printf '%s' '专业原厂' ;;
    bass_pro)   printf '%s' '专业低音' ;;
    vocal_pro)  printf '%s' '专业人声' ;;
    bright_pro) printf '%s' '专业明亮' ;;
    warm_pro)   printf '%s' '专业柔和' ;;
    *)          printf '%s' "$1" ;;
  esac
}

_tools_dts_name() {
  if command -v dts_mode_name >/dev/null 2>&1; then
    dts_mode_name "$1"
    return 0
  fi
  case "$1" in
    0) printf '%s' '温和模式' ;;
    1) printf '%s' '清澈人声' ;;
    2) printf '%s' '澎湃低音' ;;
    *) printf '%s' '未知' ;;
  esac
}

# lazy loaders: only source a lib when its functions are not already
# defined by the caller (api/ai_lib may have loaded them first).
_tools_load_net() {
  command -v net_current_ip >/dev/null 2>&1 && return 0
  [ -n "${NET_CONF:-}" ] || NET_CONF="$TOOLS_DATA/net.conf"
  [ -f "$TOOLS_NET_LIB" ] && . "$TOOLS_NET_LIB" 2>/dev/null
  command -v net_current_ip >/dev/null 2>&1
}

_tools_load_features() {
  command -v feat_ir_run_worker >/dev/null 2>&1 && return 0
  [ -n "${FEAT_DIR:-}" ] || FEAT_DIR="$TOOLS_DATA"
  [ -f "$TOOLS_FEATURES_LIB" ] && . "$TOOLS_FEATURES_LIB" 2>/dev/null
  command -v feat_ir_run_worker >/dev/null 2>&1
}

_tools_load_dts() {
  command -v dts_set_mode >/dev/null 2>&1 && return 0
  [ -f "$TOOLS_DTS_CTL" ] && . "$TOOLS_DTS_CTL" 2>/dev/null
  command -v dts_set_mode >/dev/null 2>&1
}

_tools_ubus() { # <object> <method> <json> -> flat stdout, rc of ubus
  # mediaplayer nests its payload as an escaped JSON string
  # ("info": "{ \"status\": 0, ... }"); strip backslashes like the
  # api media_flat does, or the field regexes never match
  "$TOOLS_TIMEOUT" -s KILL -t 2 "$TOOLS_UBUS" call "$1" "$2" "$3" 2>/dev/null | tr -d '\\' | tr -d '\n\t\r'
}

_tools_ubus_code() { # flat ubus output -> code value or empty
  # ubus prints "code": 0 (space after colon); tolerate it
  printf '%s' "$1" | sed -n 's/.*"code":[ ]*\([-0-9]*\).*/\1/p'
}

# Sets _MS_STATUS/_MS_VOLUME/_MS_STATE. rc 1 when status cannot be read.
_tools_media_status() {
  _MS_STATUS=""; _MS_VOLUME=""; _MS_STATE=""
  _ms_flat=$(_tools_ubus mediaplayer player_get_play_status '{}')
  _MS_STATUS=$(printf '%s' "$_ms_flat" | sed -n 's/.*"status":[ ]*\([-0-9]*\).*/\1/p')
  _MS_VOLUME=$(printf '%s' "$_ms_flat" | sed -n 's/.*"volume":[ ]*\([-0-9]*\).*/\1/p')
  case "$_MS_STATUS" in ''|*[!0-9-]*) return 1 ;; esac
  case "$_MS_STATUS" in
    1) _MS_STATE=playing ;;
    0) _MS_STATE=paused ;;
    2) _MS_STATE=stopped ;;
    *) _MS_STATE=idle ;;
  esac
  return 0
}

_tools_current_ip() {
  if _tools_load_net; then
    net_current_ip
    return 0
  fi
  _ci=$(ip -4 addr show wlan0 2>/dev/null | awk '/inet /{ split($2, a, "/"); print a[1]; exit }')
  if [ -z "$_ci" ]; then
    _ci=$(ifconfig wlan0 2>/dev/null | awk '/inet addr:/{ split($2, a, ":"); print a[2]; exit }')
  fi
  printf '%s' "$_ci"
}

_tools_valid_ip() {
  printf '%s' "$1" | awk -F. 'NF==4 { for (i=1; i<=4; i++) { if ($i !~ /^[0-9]+$/ || $i+0 > 255) exit 1 } exit 0 } { exit 1 }'
}

_tools_web_url() { # <ip>
  if _tools_load_net && command -v net_web_url >/dev/null 2>&1; then
    net_web_url "$1"
    return 0
  fi
  _tools_valid_ip "$1" && printf 'http://%s/' "$1"
  return 0
}

_tools_num_or_null() {
  # strict: "-" or "1-2" previously slipped through as invalid JSON
  if printf '%s' "$1" | grep -qE '^-?[0-9]+(\.[0-9]+)?$'; then
    printf '%s' "$1"
  else
    printf '%s' 'null'
  fi
}

_tools_settle() {
  case "$TOOLS_SETTLE" in ''|0|0.0) return 0 ;; esac
  sleep "$TOOLS_SETTLE" 2>/dev/null || true
}

# ------------------------------------------------------------- switches

tools_master_enabled() {
  # master switch: ai/settings.conf tools_enabled (default on).
  # Web /tools/exec used to ignore it and execute anyway.
  _tme_f="$TOOLS_DATA/ai/settings.conf"
  [ -f "$_tme_f" ] || return 0
  _tme_v=$(sed -n 's/^tools_enabled=//p' "$_tme_f" 2>/dev/null | head -1 | tr -d ' \r')
  case "$_tme_v" in
    0|false|off|no|FALSE|OFF|NO) return 1 ;;
    *) return 0 ;;
  esac
}

tools_enabled_check() {
  _tools_known "$1" || return 1
  [ -f "$TOOLS_CONF" ] || return 0
  _tec_v=$(sed -n "s/^$1=//p" "$TOOLS_CONF" 2>/dev/null | head -1 | tr -d ' \r')
  case "$_tec_v" in
    0|false|off|no|FALSE|OFF|NO) return 1 ;;
    *) return 0 ;;  # missing key / 1 / anything else: default on
  esac
}

tools_set_enabled() { # <name> <0|1>
  _tse_name="$1"; _tse_val="$2"
  if ! _tools_known "$_tse_name"; then
    printf '{"ok":false,"error":"未知工具: %s"}\n' "$(printf '%s' "$_tse_name" | tools_jesc)"
    return 1
  fi
  case "$_tse_val" in
    1|true|on|yes) _tse_val=1 ;;
    0|false|off|no) _tse_val=0 ;;
    *)
      printf '{"ok":false,"error":"enabled 必须为 0 或 1"}\n'
      return 1
      ;;
  esac
  mkdir -p "$(dirname "$TOOLS_CONF")" 2>/dev/null
  _tse_ok=0
  if ! command -v conf_set_atomic >/dev/null 2>&1 && [ -f "$TOOLS_CONF_ATOMIC" ]; then
    . "$TOOLS_CONF_ATOMIC" 2>/dev/null
  fi
  if command -v conf_set_atomic >/dev/null 2>&1; then
    conf_set_atomic "$TOOLS_CONF" "$_tse_name" "$_tse_val" && _tse_ok=1
  else
    _tse_tmp="$TOOLS_CONF.tmp.$$"
    { [ -f "$TOOLS_CONF" ] && grep -v "^${_tse_name}=" "$TOOLS_CONF" 2>/dev/null
      printf '%s=%s\n' "$_tse_name" "$_tse_val"
    } > "$_tse_tmp" 2>/dev/null && mv -f "$_tse_tmp" "$TOOLS_CONF" 2>/dev/null \
      && _tse_ok=1 || rm -f "$_tse_tmp" 2>/dev/null
  fi
  # readback: the persisted switch must match what was requested
  if [ "$_tse_ok" = "1" ]; then
    if [ "$_tse_val" = "1" ]; then
      tools_enabled_check "$_tse_name" || _tse_ok=0
    else
      tools_enabled_check "$_tse_name" && _tse_ok=0
    fi
  fi
  if [ "$_tse_ok" != "1" ]; then
    printf '{"ok":false,"error":"保存工具开关失败（回读不一致）: %s"}\n' "$_tse_name"
    return 1
  fi
  _tse_b=false; [ "$_tse_val" = "1" ] && _tse_b=true
  printf '{"ok":true,"name":"%s","enabled":%s}\n' "$_tse_name" "$_tse_b"
  return 0
}

# ------------------------------------------------------------- registry

tools_registry_json() {
  if ! tools_master_enabled; then printf '[]'; return 0; fi
  _tr_out=""; _tr_first=1
  for _tr_n in $TOOLS_NAMES; do
    tools_enabled_check "$_tr_n" || continue
    [ "$_tr_first" = "1" ] && _tr_first=0 || _tr_out="$_tr_out,"
    _tr_out="$_tr_out{\"type\":\"function\",\"function\":{\"name\":\"$_tr_n\",\"description\":\"$(printf '%s' "$(_tools_desc "$_tr_n")" | tools_jesc)\",\"parameters\":$(_tools_params "$_tr_n")}}"
  done
  printf '[%s]' "$_tr_out"
}

tools_list_json() {
  _tl_out=""; _tl_first=1
  for _tl_n in $TOOLS_NAMES; do
    _tl_b=false; tools_enabled_check "$_tl_n" && _tl_b=true
    [ "$_tl_first" = "1" ] && _tl_first=0 || _tl_out="$_tl_out,"
    _tl_out="$_tl_out{\"name\":\"$_tl_n\",\"label\":\"$(printf '%s' "$(_tools_label "$_tl_n")" | tools_jesc)\",\"description\":\"$(printf '%s' "$(_tools_desc "$_tl_n")" | tools_jesc)\",\"enabled\":$_tl_b,\"parameters\":$(_tools_params "$_tl_n")}"
  done
  printf '[%s]' "$_tl_out"
}

# ------------------------------------------------------------- executors
# Each _tool_<name> <args_json> sets _T_RESULT (JSON object text) on
# success or _T_ERROR (plain text) on failure; rc matches.

_tool_get_ip() {
  _gi_ip=$(_tools_current_ip)
  case "$_gi_ip" in ''|0.0.0.0|169.254.*) _gi_ip="" ;; esac
  if [ -z "$_gi_ip" ] || ! _tools_valid_ip "$_gi_ip"; then
    _T_ERROR="音箱尚未联网，暂时没有 IP 地址"
    return 1
  fi
  _gi_url=$(_tools_web_url "$_gi_ip")
  _gi_host=""
  if _tools_load_net && command -v net_hostname >/dev/null 2>&1; then
    _gi_host=$(net_hostname)
  else
    _gi_host=$(hostname 2>/dev/null | tr -d '\r\n')
  fi
  _T_RESULT="{\"ip\":\"$_gi_ip\",\"web_url\":\"$(printf '%s' "$_gi_url" | tools_jesc)\",\"hostname\":\"$(printf '%s' "$_gi_host" | tools_jesc)\"}"
  return 0
}

_tool_get_device_status() {
  _gd_ip=$(_tools_current_ip)
  case "$_gd_ip" in ''|0.0.0.0|169.254.*) _gd_ip="" ;; esac
  _tools_valid_ip "$_gd_ip" || _gd_ip=""
  _gd_url=""; [ -n "$_gd_ip" ] && _gd_url=$(_tools_web_url "$_gd_ip")
  _gd_vol=null; _gd_status=null; _gd_state=""
  if _tools_media_status; then
    _gd_status="$_MS_STATUS"; _gd_state="$_MS_STATE"
    _gd_vol=$(_tools_num_or_null "$_MS_VOLUME")
  fi
  _gd_eq=""
  if [ -x "$TOOLS_TAS_EQ" ]; then
    _gd_eq=$("$TOOLS_TAS_EQ" status 2>/dev/null | sed -n 's/.*preset=\([a-z_]*\).*/\1/p' | head -1)
  fi
  if [ -z "$_gd_eq" ] && [ -f "$TOOLS_DATA/tas_eq.conf" ]; then
    _gd_eq=$(sed -n 's/^[[:space:]]*preset[[:space:]]*=[[:space:]]*\([A-Za-z0-9_-]*\).*/\1/p' "$TOOLS_DATA/tas_eq.conf" 2>/dev/null | head -1)
  fi
  case " $TOOLS_EQ_PRESETS " in *" $_gd_eq "*) ;; *) _gd_eq="" ;; esac
  _gd_gain=null
  if [ -x "$TOOLS_AUDIO_GAIN" ]; then
    _gd_gain=$(_tools_num_or_null "$("$TOOLS_AUDIO_GAIN" getdb 2>/dev/null | tr -d ' \r\n')")
  fi
  _gd_dts_en=null; _gd_dts_mode=null; _gd_dts_name=""
  if _tools_load_dts; then
    _gd_e=$(dts_is_enabled 2>/dev/null); _gd_m=$(dts_get_mode 2>/dev/null)
    case "$_gd_e" in 0|1) _gd_dts_en="$_gd_e" ;; esac
    case "$_gd_m" in 0|1|2) _gd_dts_mode="$_gd_m"; _gd_dts_name=$(_tools_dts_name "$_gd_m") ;; esac
  elif [ -f "$TOOLS_DATA/dts.conf" ]; then
    _gd_e=$(sed -n 's/^enabled=//p' "$TOOLS_DATA/dts.conf" 2>/dev/null | head -1)
    _gd_m=$(sed -n 's/^mode=//p' "$TOOLS_DATA/dts.conf" 2>/dev/null | head -1)
    case "$_gd_e" in 0|1) _gd_dts_en="$_gd_e" ;; esac
    case "$_gd_m" in 0|1|2) _gd_dts_mode="$_gd_m"; _gd_dts_name=$(_tools_dts_name "$_gd_m") ;; esac
  fi
  _gd_memt=$(awk '/^MemTotal:/{print $2}' "$TOOLS_PROC/meminfo" 2>/dev/null)
  _gd_mema=$(awk '/^MemAvailable:/{print $2}' "$TOOLS_PROC/meminfo" 2>/dev/null)
  _gd_load=$(awk '{print $1","$2","$3}' "$TOOLS_PROC/loadavg" 2>/dev/null)
  case "$_gd_load" in ''|*[!0-9.,]*) _gd_load="0,0,0" ;; esac
  _gd_up=$(awk '{print int($1)}' "$TOOLS_PROC/uptime" 2>/dev/null)
  _T_RESULT="{\"ip\":\"$_gd_ip\",\"web_url\":\"$(printf '%s' "$_gd_url" | tools_jesc)\",\"volume\":$_gd_vol,\"media_status\":$_gd_status,\"media_state\":\"$_gd_state\",\"eq_preset\":\"$_gd_eq\",\"eq_name\":\"$(printf '%s' "$(_tools_eq_name "$_gd_eq")" | tools_jesc)\",\"dts_enabled\":$_gd_dts_en,\"dts_mode\":$_gd_dts_mode,\"dts_mode_name\":\"$(printf '%s' "$_gd_dts_name" | tools_jesc)\",\"gain_db\":$_gd_gain,\"uptime_sec\":$(_tools_num_or_null "$_gd_up"),\"mem_total_kb\":$(_tools_num_or_null "$_gd_memt"),\"mem_available_kb\":$(_tools_num_or_null "$_gd_mema"),\"load\":[$_gd_load]}"
  return 0
}

_tool_set_volume() {
  _sv_args="$1"
  _sv_has_vol=$(printf '%s' "$_sv_args" | "$TOOLS_JQ" -r 'if has("volume") then 1 else 0 end' 2>/dev/null)
  _sv_has_delta=$(printf '%s' "$_sv_args" | "$TOOLS_JQ" -r 'if has("delta") then 1 else 0 end' 2>/dev/null)
  if [ "$_sv_has_vol" = "1" ] && [ "$_sv_has_delta" = "1" ]; then
    _T_ERROR="volume 与 delta 只能给一个"
    return 1
  fi
  if [ "$_sv_has_vol" != "1" ] && [ "$_sv_has_delta" != "1" ]; then
    _T_ERROR="缺少参数 volume（0-100）或 delta（-50 到 50）"
    return 1
  fi
  if [ "$_sv_has_vol" = "1" ]; then
    if ! printf '%s' "$_sv_args" | "$TOOLS_JQ" -e '.volume | type == "number" and . == floor and . >= 0 and . <= 100' >/dev/null 2>&1; then
      _T_ERROR="volume 必须为 0-100 的整数"
      return 1
    fi
    _sv_target=$(printf '%s' "$_sv_args" | "$TOOLS_JQ" -r '.volume')
  else
    if ! printf '%s' "$_sv_args" | "$TOOLS_JQ" -e '.delta | type == "number" and . == floor and . >= -50 and . <= 50 and . != 0' >/dev/null 2>&1; then
      _T_ERROR="delta 必须为 -50 到 50 的非零整数"
      return 1
    fi
    _sv_delta=$(printf '%s' "$_sv_args" | "$TOOLS_JQ" -r '.delta')
    if ! _tools_media_status; then
      _T_ERROR="无法读取当前音量，相对调节失败"
      return 1
    fi
    case "$_MS_VOLUME" in ''|*[!0-9-]*)
      _T_ERROR="无法读取当前音量，相对调节失败"
      return 1 ;;
    esac
    _sv_target=$(( _MS_VOLUME + _sv_delta ))
    [ "$_sv_target" -lt 0 ] && _sv_target=0
    [ "$_sv_target" -gt 100 ] && _sv_target=100
  fi
  _sv_req="$_sv_target"; _sv_clamped=false
  # children volume cap (features_lib) wins over any caller, same as api
  if _tools_load_features && command -v feat_children_cap >/dev/null 2>&1; then
    _sv_cap=$(feat_children_cap 2>/dev/null)
    case "$_sv_cap" in ''|*[!0-9]*) ;;
      *) if [ "$_sv_target" -gt "$_sv_cap" ]; then
           _sv_target="$_sv_cap"; _sv_clamped=true
         fi ;;
    esac
  fi
  _sv_out=$(_tools_ubus mediaplayer player_set_volume "{\"volume\":$_sv_target,\"media\":\"common\"}")
  if [ "$(_tools_ubus_code "$_sv_out")" != "0" ]; then
    _T_ERROR="设置音量失败：$(printf '%s' "$_sv_out" | cut -c1-160)"
    return 1
  fi
  if ! _tools_media_status; then
    _T_ERROR="音量已发送但回读播放状态失败"
    return 1
  fi
  if [ "$_MS_VOLUME" != "$_sv_target" ]; then
    _T_ERROR="音量回读不一致：目标 $_sv_target，实际 ${_MS_VOLUME:-未知}"
    return 1
  fi
  _T_RESULT="{\"volume\":$_MS_VOLUME,\"requested\":$_sv_req,\"clamped\":$_sv_clamped}"
  return 0
}

_tool_media_control() {
  _mc_act=$(printf '%s' "$1" | "$TOOLS_JQ" -r 'if (.action | type) == "string" then .action else "" end' 2>/dev/null)
  case "$_mc_act" in
    play|pause|stop|next|prev) ;;
    previous) _mc_act=prev ;;
    *)
      _T_ERROR="action 必须为 play/pause/stop/next/prev"
      return 1
      ;;
  esac
  # same order as api handle_media_op: app_ios first, common as fallback
  _mc_out=$(_tools_ubus mediaplayer player_play_operation "{\"action\":\"$_mc_act\",\"media\":\"app_ios\"}")
  if [ "$(_tools_ubus_code "$_mc_out")" != "0" ]; then
    _mc_out=$(_tools_ubus mediaplayer player_play_operation "{\"action\":\"$_mc_act\",\"media\":\"common\"}")
  fi
  if [ "$(_tools_ubus_code "$_mc_out")" != "0" ]; then
    _T_ERROR="媒体操作失败（$_mc_act）：$(printf '%s' "$_mc_out" | cut -c1-160)"
    return 1
  fi
  _tools_settle
  if ! _tools_media_status; then
    _T_ERROR="媒体操作已发送（$_mc_act）但回读播放状态失败"
    return 1
  fi
  _mc_verified=true
  case "$_mc_act" in
    play)        [ "$_MS_STATUS" = "1" ] || _mc_verified=false ;;
    pause|stop)  [ "$_MS_STATUS" != "1" ] || _mc_verified=false ;;
    next|prev)   ;;  # no track identity to compare; status read is the check
  esac
  if [ "$_mc_verified" != "true" ]; then
    _T_ERROR="媒体操作回读不一致：已发送 $_mc_act，当前状态 $_MS_STATE（status=$_MS_STATUS）"
    return 1
  fi
  _T_RESULT="{\"action\":\"$_mc_act\",\"status\":$_MS_STATUS,\"state\":\"$_MS_STATE\",\"volume\":$(_tools_num_or_null "$_MS_VOLUME"),\"verified\":true}"
  return 0
}

_tool_set_eq_preset() {
  _eq_p=$(printf '%s' "$1" | "$TOOLS_JQ" -r 'if (.preset | type) == "string" then .preset else "" end' 2>/dev/null)
  case "$_eq_p" in
    原厂|原厂调音) _eq_p=stock ;;
    低音|低音增强) _eq_p=bass ;;
    人声|人声增强) _eq_p=vocal ;;
    明亮|明亮高音) _eq_p=bright ;;
    柔和|柔和夜间|夜间) _eq_p=warm ;;
    专业原厂) _eq_p=stock_pro ;;
    专业低音) _eq_p=bass_pro ;;
    专业人声) _eq_p=vocal_pro ;;
    专业明亮) _eq_p=bright_pro ;;
    专业柔和|专业夜间) _eq_p=warm_pro ;;
  esac
  case " $TOOLS_EQ_PRESETS " in
    *" $_eq_p "*) ;;
    *)
      _T_ERROR="preset 必须为 stock/bass/vocal/bright/warm 或 *_pro 专业预设"
      return 1
      ;;
  esac
  if [ ! -x "$TOOLS_TAS_EQ" ]; then
    _T_ERROR="均衡控制不可用（tas_eq 缺失）"
    return 1
  fi
  if ! "$TOOLS_TAS_EQ" set "$_eq_p" >/dev/null 2>&1; then
    _T_ERROR="切换均衡预设失败（TAS5805 不可用或写入失败）: $_eq_p"
    return 1
  fi
  if ! "$TOOLS_TAS_EQ" status 2>/dev/null | grep -q "preset=$_eq_p verified=1"; then
    _T_ERROR="均衡预设回读校验未通过: $_eq_p"
    return 1
  fi
  _T_RESULT="{\"preset\":\"$_eq_p\",\"name\":\"$(printf '%s' "$(_tools_eq_name "$_eq_p")" | tools_jesc)\",\"verified\":true}"
  return 0
}

_tool_set_dts_mode() {
  _dt_args="$1"
  _dt_has_mode=$(printf '%s' "$_dt_args" | "$TOOLS_JQ" -r 'if has("mode") then 1 else 0 end' 2>/dev/null)
  _dt_has_en=$(printf '%s' "$_dt_args" | "$TOOLS_JQ" -r 'if has("enabled") then 1 else 0 end' 2>/dev/null)
  if [ "$_dt_has_mode" != "1" ] && [ "$_dt_has_en" != "1" ]; then
    _T_ERROR="缺少参数 mode（0/1/2）或 enabled（true/false）"
    return 1
  fi
  _dt_mode=""; _dt_en=""
  if [ "$_dt_has_mode" = "1" ]; then
    if ! printf '%s' "$_dt_args" | "$TOOLS_JQ" -e '.mode | type == "number" and . == floor and (. == 0 or . == 1 or . == 2)' >/dev/null 2>&1; then
      _T_ERROR="mode 必须为 0（温和模式）/1（清澈人声）/2（澎湃低音）"
      return 1
    fi
    _dt_mode=$(printf '%s' "$_dt_args" | "$TOOLS_JQ" -r '.mode')
  fi
  if [ "$_dt_has_en" = "1" ]; then
    if ! printf '%s' "$_dt_args" | "$TOOLS_JQ" -e '.enabled | type == "boolean"' >/dev/null 2>&1; then
      _T_ERROR="enabled 必须为 true 或 false"
      return 1
    fi
    _dt_en=$(printf '%s' "$_dt_args" | "$TOOLS_JQ" -r '.enabled')
  fi
  if [ "$_dt_en" = "false" ] && [ -n "$_dt_mode" ]; then
    _T_ERROR="enabled=false 与 mode 不能同时给出"
    return 1
  fi
  if ! _tools_load_dts; then
    _T_ERROR="DTS 控制不可用（dts_ctl 缺失）"
    return 1
  fi
  if [ "$_dt_en" = "false" ]; then
    _dt_err=$(dts_disable 2>&1 >/dev/null)
    if [ "$(dts_is_enabled 2>/dev/null)" != "0" ]; then
      _T_ERROR="关闭 DTS 失败（回读仍为开启）${_dt_err:+：$_dt_err}"
      return 1
    fi
  else
    if [ "$(dts_is_enabled 2>/dev/null)" != "1" ]; then
      _dt_err=$(dts_enable 2>&1 >/dev/null)
      if [ "$(dts_is_enabled 2>/dev/null)" != "1" ]; then
        _T_ERROR="开启 DTS 失败（回读仍为关闭）${_dt_err:+：$_dt_err}"
        return 1
      fi
    fi
    if [ -n "$_dt_mode" ]; then
      _dt_err=$(dts_set_mode "$_dt_mode" 2>&1 >/dev/null)
      if [ "$(dts_get_mode 2>/dev/null)" != "$_dt_mode" ] \
         || [ "$(dts_is_enabled 2>/dev/null)" != "1" ]; then
        _T_ERROR="切换 DTS 模式失败（回读不一致）${_dt_err:+：$_dt_err}"
        return 1
      fi
    fi
  fi
  _dt_cur_en=$(dts_is_enabled 2>/dev/null)
  _dt_cur_mode=$(dts_get_mode 2>/dev/null)
  case "$_dt_cur_en" in 0|1) ;; *) _dt_cur_en=null ;; esac
  case "$_dt_cur_mode" in 0|1|2) ;; *) _dt_cur_mode=null ;; esac
  _dt_name=""
  [ "$_dt_cur_mode" != "null" ] && _dt_name=$(_tools_dts_name "$_dt_cur_mode")
  _dt_en_b=false; [ "$_dt_cur_en" = "1" ] && _dt_en_b=true
  _T_RESULT="{\"enabled\":$_dt_en_b,\"mode\":$_dt_cur_mode,\"mode_name\":\"$(printf '%s' "$_dt_name" | tools_jesc)\",\"verified\":true}"
  return 0
}

_tool_set_gain() {
  if ! printf '%s' "$1" | "$TOOLS_JQ" -e '.db | type == "number" and . == floor and . >= 0 and . <= 8' >/dev/null 2>&1; then
    _T_ERROR="db 必须为 0-8 的整数"
    return 1
  fi
  _gn_db=$(printf '%s' "$1" | "$TOOLS_JQ" -r '.db')
  if [ ! -x "$TOOLS_AUDIO_GAIN" ]; then
    _T_ERROR="增益控制不可用（audio_gain 缺失）"
    return 1
  fi
  if ! "$TOOLS_AUDIO_GAIN" set "$_gn_db" >/dev/null 2>&1 \
     || [ "$("$TOOLS_AUDIO_GAIN" getdb 2>/dev/null | tr -d ' \r\n')" != "$_gn_db" ] \
     || [ "$("$TOOLS_AUDIO_GAIN" actual 2>/dev/null | tr -d ' \r\n')" != "$("$TOOLS_AUDIO_GAIN" getreg 2>/dev/null | tr -d ' \r\n')" ]; then
    _T_ERROR="设置增益失败（TAS5805 不可用或回读不一致）: +${_gn_db}dB"
    return 1
  fi
  _T_RESULT="{\"db\":$_gn_db,\"verified\":true}"
  return 0
}

_tool_ir_send_scene() {
  _ir_name=$(printf '%s' "$1" | "$TOOLS_JQ" -r 'if (.name | type) == "string" then .name else "" end' 2>/dev/null)
  if ! _tools_load_features; then
    _T_ERROR="红外场景功能不可用（features_lib 缺失）"
    return 1
  fi
  if ! feat_name_ok "$_ir_name"; then
    _T_ERROR="name 格式非法（可用中文/字母/数字/下划线/连字符，不能含 / : 等符号）"
    return 1
  fi
  if [ ! -f "$(feat_ir_scene_file "$_ir_name")" ]; then
    _T_ERROR="红外场景不存在: $_ir_name"
    if command -v feat_ir_list_json >/dev/null 2>&1; then
      _T_EXTRA=",\"available\":$(feat_ir_list_json 2>/dev/null)"
      case "$_T_EXTRA" in *'['*']') ;; *) _T_EXTRA="" ;; esac
    fi
    return 1
  fi
  if feat_ir_running 2>/dev/null; then
    _T_ERROR="已有红外场景正在执行，请稍后再试"
    return 1
  fi
  _ir_tmp="${FEAT_TMP:-/tmp}"
  rm -f "$_ir_tmp/ir_scene.status" 2>/dev/null
  ( feat_ir_run_worker "$_ir_name" </dev/null >/dev/null 2>&1 & ) 2>/dev/null
  _tools_settle
  if feat_ir_running 2>/dev/null; then
    _T_RESULT="{\"name\":\"$_ir_name\",\"running\":true,\"completed\":false}"
    return 0
  fi
  _ir_st=$(head -1 "$_ir_tmp/ir_scene.status" 2>/dev/null)
  case "$_ir_st" in
    "ok $_ir_name "*|"ok $_ir_name")
      _T_RESULT="{\"name\":\"$_ir_name\",\"running\":false,\"completed\":true}"
      return 0
      ;;
    "busy "*)
      _T_ERROR="已有红外场景正在执行，请稍后再试"
      return 1
      ;;
    "fail $_ir_name "*|"fail $_ir_name")
      _T_ERROR="红外场景执行失败（红外硬件不可用或码库引用无效）: $_ir_name"
      return 1
      ;;
    *)
      _T_ERROR="红外场景启动失败: $_ir_name"
      return 1
      ;;
  esac
}

_tool_announce() {
  if ! printf '%s' "$1" | "$TOOLS_JQ" -e '.text | type == "string"' >/dev/null 2>&1; then
    _T_ERROR="text 必须为字符串"
    return 1
  fi
  _an_len=$(printf '%s' "$1" | "$TOOLS_JQ" -r '.text | length' 2>/dev/null)
  case "$_an_len" in ''|*[!0-9]*) _an_len=0 ;; esac
  _an_text=$(printf '%s' "$1" | "$TOOLS_JQ" -r '.text' 2>/dev/null | tr '\r\n\t' '   ' | sed 's/   */ /g; s/^ *//; s/ *$//')
  if [ -z "$_an_text" ]; then
    _T_ERROR="text 不能为空"
    return 1
  fi
  if [ "$_an_len" -gt 200 ]; then
    _T_ERROR="text 过长（最长 200 字，当前 $_an_len 字）"
    return 1
  fi
  # Prefer ai_lib's speaker (normalisation, truncation, ducking) when the
  # caller already loaded it; otherwise call the stock TTS directly.
  if command -v ai_speak_do >/dev/null 2>&1; then
    _an_out=$(ai_speak_do "$_an_text" 2>/dev/null)
    case "$_an_out" in
      *'"spoken":true'*)
        _T_RESULT="{\"text\":\"$(printf '%s' "$_an_text" | tools_jesc)\",\"spoken\":true}"
        return 0
        ;;
      *)
        _an_err=$(printf '%s' "$_an_out" | "$TOOLS_JQ" -r '.error // empty' 2>/dev/null)
        _T_ERROR="${_an_err:-TTS 播报失败}"
        return 1
        ;;
    esac
  fi
  _an_pay="{\"text\":\"$(printf '%s' "$_an_text" | tools_jesc)\",\"save\":0}"
  _an_out=$(_tools_ubus mibrain text_to_speech "$_an_pay")
  if [ "$(_tools_ubus_code "$_an_out")" != "0" ]; then
    _T_ERROR="TTS 播报失败（需联网；离线/未配网时会失败）：$(printf '%s' "$_an_out" | cut -c1-160)"
    return 1
  fi
  _T_RESULT="{\"text\":\"$(printf '%s' "$_an_text" | tools_jesc)\",\"spoken\":true}"
  return 0
}

_tool_cloud_music() {
  _cm_action=$(printf '%s' "$1" | "$TOOLS_JQ" -r 'if (.action | type) == "string" then .action else "" end' 2>/dev/null)
  _cm_q=$(printf '%s' "$1" | "$TOOLS_JQ" -r 'if (.query | type) == "string" then .query else "" end' 2>/dev/null | tr '\r\n\t' '   ' | sed 's/^ *//; s/ *$//')
  case "$_cm_action" in play|search|favorites) ;; *)
    _T_ERROR="action 必须是 play/search/favorites"; return 1 ;; esac
  if ! command -v cloud_voice_try >/dev/null 2>&1; then
    _cm_lib="${TOOLS_MUSIC_LIB:-/usr/libexec/webui/music_lib.sh}"
    [ -f "$_cm_lib" ] && . "$_cm_lib" 2>/dev/null
  fi
  if ! command -v cloud_search_json >/dev/null 2>&1; then
    _T_ERROR="网盘音乐功能不可用（music_lib 缺失）"; return 1
  fi
  if ! cloud_configured; then
    _T_ERROR="网盘音乐还没配置，请先在 Web 网盘音乐页填 WebDAV 账号"; return 1
  fi
  case "$_cm_action" in
    favorites)
      _T_RESULT="{\"items\":$(cloud_tsv_json "$CLOUD_FAV")}"
      return 0 ;;
    search)
      _cm_out=$(cloud_search_json "$_cm_q" 2>/dev/null)
      case "$_cm_out" in *'"ok":true'*)
        _cm_items=$(printf '%s' "$_cm_out" | "$TOOLS_JQ" -c '.data.items[0:10]' 2>/dev/null)
        [ -z "$_cm_items" ] && _cm_items='[]'
        _T_RESULT="{\"query\":\"$(printf '%s' "$_cm_q" | tools_jesc)\",\"items\":$_cm_items}"
        return 0 ;;
      *)
        _T_ERROR=$(printf '%s' "$_cm_out" | "$TOOLS_JQ" -r '.error // "搜索失败"' 2>/dev/null)
        return 1 ;;
      esac ;;
    play)
      _cm_out=$(cloud_voice_try "播放网盘音乐 $_cm_q" 2>/dev/null)
      case "$_cm_out" in *'"ok":true'*)
        _cm_name=$(printf '%s' "$_cm_out" | "$TOOLS_JQ" -r '.data.name // .message // ""' 2>/dev/null)
        _cm_codec=$(printf '%s' "$_cm_out" | "$TOOLS_JQ" -r '.data.codec // ""' 2>/dev/null)
        _cm_rate=$(_tools_num_or_null "$(printf '%s' "$_cm_out" | "$TOOLS_JQ" -r '.data.rate // 0' 2>/dev/null)")
        _cm_bits=$(_tools_num_or_null "$(printf '%s' "$_cm_out" | "$TOOLS_JQ" -r '.data.bits // 0' 2>/dev/null)")
        _T_RESULT="{\"playing\":\"$(printf '%s' "$_cm_name" | tools_jesc)\",\"codec\":\"$(printf '%s' "$_cm_codec" | tools_jesc)\",\"rate\":$_cm_rate,\"bits\":$_cm_bits,\"verified\":true}"
        return 0 ;;
      *)
        _T_ERROR=$(printf '%s' "$_cm_out" | "$TOOLS_JQ" -r '.error // "播放失败"' 2>/dev/null)
        return 1 ;;
      esac ;;
  esac
}

# ------------------------------------------------------------- dispatch

tool_exec() { # <name> <args_json>
  _te_name="$1"
  _te_args="${2:-}"
  [ -z "$_te_args" ] && _te_args='{}'
  _T_RESULT=""; _T_ERROR=""; _T_EXTRA=""
  if ! _tools_known "$_te_name"; then
    printf '{"ok":false,"tool":"%s","error":"未知工具: %s"}\n' \
      "$(printf '%s' "$_te_name" | tools_jesc)" \
      "$(printf '%s' "$_te_name" | tools_jesc)"
    return 1
  fi
  if ! tools_master_enabled; then
    printf '{"ok":false,"tool":"%s","error":"工具调用总开关已关闭（tools_enabled=0），请先在 AI/工具页开启总开关"}\n' "$_te_name"
    return 1
  fi
  if ! tools_enabled_check "$_te_name"; then
    printf '{"ok":false,"tool":"%s","error":"工具已禁用: %s（%s）"}\n' \
      "$_te_name" "$_te_name" "$(printf '%s' "$(_tools_label "$_te_name")" | tools_jesc)"
    return 1
  fi
  if ! printf '%s' "$_te_args" | "$TOOLS_JQ" -e 'type == "object"' >/dev/null 2>&1; then
    printf '{"ok":false,"tool":"%s","error":"args 必须是 JSON 对象"}\n' "$_te_name"
    return 1
  fi
  _te_allowed=" $(_tools_keys "$_te_name") "
  _te_keys=$(printf '%s' "$_te_args" | "$TOOLS_JQ" -r 'keys[]' 2>/dev/null)
  for _te_k in $_te_keys; do
    case "$_te_allowed" in
      *" $_te_k "*) ;;
      *)
        printf '{"ok":false,"tool":"%s","error":"未知参数: %s"}\n' \
          "$_te_name" "$(printf '%s' "$_te_k" | tools_jesc)"
        return 1
        ;;
    esac
  done
  "_tool_$_te_name" "$_te_args"
  _te_rc=$?
  if [ "$_te_rc" = "0" ] && [ -n "$_T_RESULT" ]; then
    printf '{"ok":true,"tool":"%s","result":%s}\n' "$_te_name" "$_T_RESULT"
    return 0
  fi
  [ -n "$_T_ERROR" ] || _T_ERROR="工具执行失败: $_te_name"
  printf '{"ok":false,"tool":"%s","error":"%s"%s}\n' \
    "$_te_name" "$(printf '%s' "$_T_ERROR" | tools_jesc)" "$_T_EXTRA"
  return 1
}
