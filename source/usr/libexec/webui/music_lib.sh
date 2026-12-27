#!/bin/sh
# ============================================================
# LX06 v5k 自由听歌 helpers (XiaoMusic-inspired, lightweight)
# - Local library : /data/music  (served by busybox httpd 127.0.0.1:8090)
# - Presets/radio : /data/webui/music_presets.conf  (name|url or local:file)
# - Playback      : stock mediaplayer player_play_url (type=3)
# - Voice control : "自由听歌 X" / "播放歌单 X" / "播放本地歌曲 X" / "换一首"
# Used by: /usr/share/webui/cgi-bin/api and /usr/bin/mico_ai_bridge
# ============================================================

MUSIC_DIR="${MUSIC_DIR:-/data/music}"
MUSIC_PRESET_FILE="${MUSIC_PRESET_FILE:-/data/webui/music_presets.conf}"
MUSIC_LAST_FILE="${MUSIC_LAST_FILE:-/data/webui/music_last}"
MUSIC_DL_STATUS="${MUSIC_DL_STATUS:-/tmp/music_dl.status}"
MUSIC_HTTP_PORT="${MUSIC_HTTP_PORT:-8090}"
MUSIC_HTTP_BIN="${MUSIC_HTTP_BIN:-/usr/libexec/webui/busybox}"
[ -f /usr/libexec/webui/auth.sh ] && . /usr/libexec/webui/auth.sh

music_ensure() {
  mkdir -p "$MUSIC_DIR" 2>/dev/null
  mkdir -p "$(dirname "$MUSIC_PRESET_FILE")" 2>/dev/null
  [ -f "$MUSIC_PRESET_FILE" ] || : > "$MUSIC_PRESET_FILE" 2>/dev/null
}

# music_ip : prints current LAN IP (wlan0 first, then any non-loopback)
music_ip() {
  # v6: music httpd is loopback-only; mediaplayer runs on-box
  printf '%s' "127.0.0.1"
}

# percent-encode UTF-8 bytes for URL paths
music_url_encode() {
  LC_ALL=C printf '%s' "$1" | LC_ALL=C awk '
    BEGIN {
      for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i
      for (i = 48; i <= 57; i++) ok[sprintf("%c", i)] = 1
      for (i = 65; i <= 90; i++) ok[sprintf("%c", i)] = 1
      for (i = 97; i <= 122; i++) ok[sprintf("%c", i)] = 1
      ok["."] = 1; ok["_"] = 1; ok["-"] = 1; ok["~"] = 1
    }
    {
      out = ""
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (ok[c]) out = out c
        else out = out sprintf("%%%02X", ord[c])
      }
      printf "%s", out
    }'
}

music_http_running() {
  pgrep -f "httpd -p 127.0.0.1:${MUSIC_HTTP_PORT} " >/dev/null 2>&1 || pgrep -f "httpd -p 127.0.0.1:${MUSIC_HTTP_PORT}$" >/dev/null 2>&1
}

music_http_ensure() {
  music_http_running && return 0
  [ -x "$MUSIC_HTTP_BIN" ] || return 1
  music_ensure
  ( "$MUSIC_HTTP_BIN" httpd -p "127.0.0.1:$MUSIC_HTTP_PORT" -h "$MUSIC_DIR" </dev/null >/dev/null 2>&1 & ) 2>/dev/null
  return 0
}

# ---- JSON fragments ----
music_files_json() {
  music_ensure
  printf '['
  _first=1
  for _f in "$MUSIC_DIR"/*; do
    [ -f "$_f" ] || continue
    _bn=$(basename "$_f")
    case "$_bn" in .*) continue ;; esac
    _sz=$(wc -c < "$_f" 2>/dev/null | tr -d ' \t'); [ -z "$_sz" ] && _sz=0
    _mt=$(date -r "$_f" '+%Y-%m-%d %H:%M' 2>/dev/null)
    [ -z "$_mt" ] && _mt=$(${LX_STAT:-/usr/libexec/webui/busybox stat} -c '%y' "$_f" 2>/dev/null | cut -c1-16)
    [ "$_first" = "1" ] || printf ','
    _first=0
    printf '{"name":"%s","size":%s,"mtime":"%s"}' "$(printf '%s' "$_bn" | jesc)" "$_sz" "$(printf '%s' "$_mt" | jesc)"
  done
  printf ']'
}

music_presets_json() {
  music_ensure
  printf '['
  _first=1
  while IFS='|' read -r _pn _pu _prest; do
    [ -z "$_pn" ] && continue
    case "$_pn" in \#*) continue ;; esac
    [ -z "$_pu" ] && continue
    [ "$_first" = "1" ] || printf ','
    _first=0
    printf '{"name":"%s","url":"%s"}' "$(printf '%s' "$_pn" | jesc)" "$(printf '%s' "$_pu" | jesc)"
  done < "$MUSIC_PRESET_FILE"
  printf ']'
}

# music_preset_save <name> <url>
music_preset_save() {
  _pn=$(printf '%s' "$1" | tr -d '\r\n|' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  _pu=$(printf '%s' "$2" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  case "$_pn" in ''|'.'|'..') return 1 ;; esac
  [ "${#_pn}" -gt 60 ] && return 1
  case "$_pu" in
    http://*|https://*|local:?*) ;;
    *) return 2 ;;
  esac
  music_ensure
  _tmp="$MUSIC_PRESET_FILE.tmp.$$"
  if [ -f "$MUSIC_PRESET_FILE" ]; then
    awk -v n="$_pn" -F'|' '$1 != n { print }' "$MUSIC_PRESET_FILE" > "$_tmp" 2>/dev/null
  else
    : > "$_tmp"
  fi
  printf '%s|%s\n' "$_pn" "$_pu" >> "$_tmp" || { rm -f "$_tmp"; return 1; }
  mv -f "$_tmp" "$MUSIC_PRESET_FILE" 2>/dev/null || { rm -f "$_tmp"; return 1; }
  return 0
}

# music_preset_delete <name>
music_preset_delete() {
  _pn=$(printf '%s' "$1" | tr -d '\r\n')
  [ -z "$_pn" ] && return 1
  # rc2 = not found (deleting a nonexistent preset used to fake ok)
  [ -f "$MUSIC_PRESET_FILE" ] || return 2
  awk -F'|' -v n="$_pn" '$1==n{f=1} END{exit !f}' "$MUSIC_PRESET_FILE" 2>/dev/null || return 2
  _tmp="$MUSIC_PRESET_FILE.tmp.$$"
  awk -v n="$_pn" -F'|' '$1 != n { print }' "$MUSIC_PRESET_FILE" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$MUSIC_PRESET_FILE" 2>/dev/null || { rm -f "$_tmp"; return 1; }
  return 0
}

# ---- search helpers ----
music_find_preset() { # <query> -> MUSIC_HIT_KIND=preset, MUSIC_HIT_NAME, MUSIC_HIT_URL
  music_ensure
  _q=$(printf '%s' "$1" | tr -d '\r\n')
  _exact_n=""; _exact_u=""; _sub_n=""; _sub_u=""
  while IFS='|' read -r _pn _pu _prest; do
    [ -z "$_pn" ] && continue
    case "$_pn" in \#*) continue ;; esac
    [ -z "$_pu" ] && continue
    if [ -z "$_q" ] || [ "$_pn" = "$_q" ]; then
      _exact_n="$_pn"; _exact_u="$_pu"; break
    fi
    case "$_pn" in
      *"$_q"*) [ -z "$_sub_n" ] && { _sub_n="$_pn"; _sub_u="$_pu"; } ;;
    esac
  done < "$MUSIC_PRESET_FILE"
  [ -z "$_exact_n" ] && { _exact_n="$_sub_n"; _exact_u="$_sub_u"; }
  [ -z "$_exact_n" ] && return 1
  MUSIC_HIT_KIND="preset"; MUSIC_HIT_NAME="$_exact_n"; MUSIC_HIT_URL="$_exact_u"
  return 0
}

music_find_file() { # <query> -> MUSIC_HIT_KIND=local, MUSIC_HIT_NAME (basename)
  music_ensure
  _q=$(printf '%s' "$1" | tr -d '\r\n')
  _ql=$(printf '%s' "$_q" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
  _hit=""
  _exact=""
  for _f in "$MUSIC_DIR"/*; do
    [ -f "$_f" ] || continue
    _bn=$(basename "$_f")
    case "$_bn" in .*) continue ;; esac
    if [ -z "$_q" ]; then _hit="$_bn"; break; fi
    _nl=$(printf '%s' "$_bn" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
    _stem="${_nl%.*}"
    if [ "$_stem" = "$_ql" ] || [ "$_nl" = "$_ql" ]; then _exact="$_bn"; break; fi
    case "$_nl" in *"$_ql"*) [ -z "$_hit" ] && _hit="$_bn" ;; esac
  done
  [ -n "$_exact" ] && _hit="$_exact"
  [ -z "$_hit" ] && return 1
  MUSIC_HIT_KIND="local"; MUSIC_HIT_NAME="$_hit"
  return 0
}

# ---- playback ----
music_last_save() {
  mkdir -p "$(dirname "$MUSIC_LAST_FILE")" 2>/dev/null
  printf '%s|%s|%s\n' "$(printf '%s' "$1" | tr -d '|\r\n')" "$(printf '%s' "$2" | tr -d '\r\n')" "$(date +%s 2>/dev/null)" > "$MUSIC_LAST_FILE.tmp.$$" 2>/dev/null \
    && mv -f "$MUSIC_LAST_FILE.tmp.$$" "$MUSIC_LAST_FILE" 2>/dev/null \
    && { sync "$MUSIC_LAST_FILE" 2>/dev/null || sync 2>/dev/null; }
}

music_player_flat() {
  # -s KILL is load-bearing: ubus ignores SIGTERM while mediaplayer
  # is wedged, so a TERM timeout hung the full ubus 30s per poll
  # (media/status 31s, verify loop 84s on device 2026-12-27).
  timeout -s KILL -t 1 ubus call mediaplayer player_get_play_status 2>/dev/null | tr -d '\\'
}
# btcast output route (local|external|dual) for BT-specific handling
music_btcast_output() {
  _mbo=$(sed -n 's/^output=//p' /data/webui/btcast/btcast.conf 2>/dev/null | head -1)
  case "$_mbo" in external|dual) printf '%s' "$_mbo" ;; *) printf 'local' ;; esac
}
music_flat_field() { # <flat> <field>
  printf '%s' "$1" | sed -n "s/.*\"$2\":[ ]*\\([-0-9]*\\).*/\\1/p"
}

music_arbiter_acquire() { # rc0 ok (already media holder = ok, no ref pile-up)
  # external-only output does not touch the local PCM (same rule
  # as audio_hold): arbitrating there only false-rejects, because
  # our own A2DP-source transport registers as "bluetooth inbound"
  # with the arbiter and then blocks the next media click
  [ "$(music_btcast_output)" = "external" ] && return 0
  [ -x /usr/bin/audio_arbiter ] || return 0
  _mh=$(/usr/bin/audio_arbiter holder 2>/dev/null)
  [ "$_mh" = "media" ] && return 0
  _mout=$(/usr/bin/audio_arbiter acquire media music soft 2>/dev/null); _mrc=$?
  if [ "$_mrc" = "2" ]; then
    _mlbl=$(printf '%s' "$_mout" | sed -n 's/^holder_label=//p' | head -1)
    [ -n "$_mlbl" ] || _mlbl="其他音频源"
    printf '扬声器正被「%s」占用，本地/网盘播放已拒绝（未挂起等待），请先停止该占用源后重试' "$_mlbl"
    return 2
  fi
  [ "$_mrc" = "0" ] || [ "$_mrc" = "3" ] || { printf '音频仲裁失败（rc=%s），播放已拒绝' "$_mrc"; return 1; }
  return 0
}
music_arbiter_release() {
  [ -x /usr/bin/audio_arbiter ] && /usr/bin/audio_arbiter releaseall media music >/dev/null 2>&1
  return 0
}
music_play_url() { # <url> <label> : prints JSON line, returns 0/1
  _u="$1"; _lbl="$2"
  case "$_u" in
    http://*|https://*) ;;
    *) printf '{"ok":false,"handled":true,"error":"播放地址必须以 http:// 或 https:// 开头"}'; return 1 ;;
  esac
  _merr=$(music_arbiter_acquire); _mrc=$?
  if [ "$_mrc" != "0" ]; then
    printf '{"ok":false,"handled":true,"action":"music","code":"audio_busy","error":"%s"}' "$(printf '%s' "$_merr" | jesc)"
    return 1
  fi
  # latency: only stop when something is actually playing, and stop
  # both channels in parallel (was: 2 sequential ubus stops always)
  _pre_st=$(music_flat_field "$(music_player_flat)" status)
  if [ "$_pre_st" = "1" ] || [ "$_pre_st" = "2" ]; then
    timeout -s KILL -t 1 ubus call mediaplayer player_play_operation '{"action":"stop","media":"common"}' >/dev/null 2>&1 &
    timeout -s KILL -t 1 ubus call mediaplayer player_play_operation '{"action":"stop","media":"app_ios"}' >/dev/null 2>&1 &
    wait
  fi
  _out=$(timeout -s KILL -t 3 ubus call mediaplayer player_play_url "{\"url\":\"$(printf '%s' "$_u" | jesc)\",\"type\":3}" 2>&1 | tr -d '\n\r\t ')
  _code=$(printf '%s' "$_out" | sed -n 's/.*"code":\([-0-9]*\).*/\1/p')
  if [ "$_code" != "0" ]; then
    printf '{"ok":false,"handled":true,"action":"music","error":"播放失败（mediaplayer 返回 code=%s）：%s"}' \
      "${_code:-?}" "$(printf '%s' "$_out" | cut -c1-140 | jesc)"
    music_arbiter_release
    return 1
  fi
  # code=0 only means the request was accepted: a 404 / bad format
  # still returns 0 and never plays. Poll (hard budget: 8s total,
  # each status query KILL-capped at 1s) until status=1 AND
  # position actually advances; duration>0 alone fake-succeeds
  # (aout-open failure runs position straight to duration, and
  # the BT pause below leaves duration set while silent).
  # BT external/dual: our own A2DP-source transport going active
  # makes stock mibt post a "bluetooth play" into mediaplayer's
  # multi-player arbitration, which pauses the just-started
  # track at ~0.6-1.5s (status=2, position frozen; verified
  # 2026-12-27 on PULSE7MINI). Resume-kick via app_ios (common
  # does not resume) once that pause lands; transport is already
  # active by then so no second bluetooth event re-pauses it.
  # Requires the direct softvol->bluealsa default PCM (see
  # btcast_gen_asound): through plug->softvol->plug->bluealsa
  # the same pause deadlocks mediaplayer's looper (futex, ubus
  # status hangs, TX zero) and no kick can reach it.
  _vroute=$(music_btcast_output)
  # fast path: player_play_url already returned code=0 and status=1 means
  # audio is running. Return in ~0.2s instead of waiting the 2.5s BT
  # observation window; a detached watcher keeps the BT pause-kick guarantee.
  if [ "${LX_PLAY_FAST:-0}" = "1" ]; then
    _vf_i=0
    while [ "$_vf_i" -lt 3 ]; do
      _vf_flat=$(music_player_flat)
      _vf_st=$(music_flat_field "$_vf_flat" status)
      # status=1 -> playing; empty flat -> ubus congested, do NOT
      # block the CGI, the detached BT watcher guarantees the kick
      if [ "$_vf_st" = "1" ] || [ -z "$_vf_flat" ]; then
        _vf_pos=$(music_flat_field "$_vf_flat" position); case "$_vf_pos" in ''|*[!0-9-]*) _vf_pos=0 ;; esac
        _vf_dur=$(music_flat_field "$_vf_flat" duration); case "$_vf_dur" in ''|*[!0-9-]*) _vf_dur=0 ;; esac
        _vf_ver=false
        [ "$_vf_dur" -gt 0 ] || [ "$_vf_pos" -gt 0 ] && _vf_ver=true
        _mbw=/usr/libexec/webui/music_bt_watch.sh; [ -x "$_mbw" ] || _mbw=/data/webui/music_bt_watch.sh
        if [ "$_vroute" != "local" ] && [ -x "$_mbw" ]; then
          ( "$_mbw" "$_u" >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 &
        fi
        music_last_save "$_lbl" "$_u"
        printf '{"ok":true,"handled":true,"action":"music","verified":%s,"accepted":true,"fast":true,"status":1,"position_ms":%s,"duration_ms":%s,"message":"正在播放：%s","label":"%s","url":"%s"}' \
          "$_vf_ver" "$_vf_pos" "$_vf_dur" \
          "$(printf '%s' "$_lbl" | jesc)" "$(printf '%s' "$_lbl" | jesc)" "$(printf '%s' "$_u" | jesc)"
        return 0
      fi
      _vf_i=$((_vf_i + 1))
      [ "$_vf_i" -lt 3 ] && { sleep 0.05 2>/dev/null || sleep 1; }
    done
  fi
  _vi=0; _vok=0; _vst=""; _vpos=0; _vdur=0; _vpos0=""; _vkick=0; _vempty=0
  # transport-active pause can land >1.7s after play_url returns
  # (measured: verified at 1.77s, paused right after), so on BT
  # routes do not declare success before a 2.5s observation
  # window has passed with position still advancing
  _vmin_cs=0; [ "$_vroute" != "local" ] && _vmin_cs=250
  _vstart_cs=$(awk '{print int($1*100)}' /proc/uptime 2>/dev/null)
  case "$_vstart_cs" in ''|*[!0-9]*) _vstart_cs=0 ;; esac
  _vdeadline=$(( $(date +%s 2>/dev/null) + 8 ))
  while [ "$_vi" -lt 40 ]; do
    [ "$(date +%s 2>/dev/null)" -ge "$_vdeadline" ] && break
    [ "$_vi" -gt 0 ] && { sleep 0.3 2>/dev/null || sleep 1; }
    _vflat=$(music_player_flat)
    _vst=$(music_flat_field "$_vflat" status)
    _vpos=$(music_flat_field "$_vflat" position); case "$_vpos" in ''|*[!0-9-]*) _vpos=0 ;; esac
    _vdur=$(music_flat_field "$_vflat" duration); case "$_vdur" in ''|*[!0-9-]*) _vdur=0 ;; esac
    if [ -z "$_vst" ]; then
      _vempty=$((_vempty + 1))
      # two consecutive hung status queries = wedged looper;
      # further polling only burns the budget
      [ "$_vempty" -ge 2 ] && break
    else
      _vempty=0
    fi
    if [ "$_vst" = "2" ] && [ "$_vroute" != "local" ] && [ "$_vkick" -lt 2 ] \
       && { [ "$_vdur" -gt 0 ] || [ "$_vpos" -gt 0 ]; }; then
      _vkick=$((_vkick + 1))
      timeout -s KILL -t 1 ubus call mediaplayer player_play_operation '{"action":"play","media":"app_ios"}' >/dev/null 2>&1
      _vpos0=""
      _vstart_cs=$(awk '{print int($1*100)}' /proc/uptime 2>/dev/null)
      case "$_vstart_cs" in ''|*[!0-9]*) _vstart_cs=0 ;; esac
      _vmin_cs=100
    elif [ "$_vst" = "1" ]; then
      _vnow_cs=$(awk '{print int($1*100)}' /proc/uptime 2>/dev/null)
      case "$_vnow_cs" in ''|*[!0-9]*) _vnow_cs=0 ;; esac
      if [ $(( _vnow_cs - _vstart_cs )) -ge "$_vmin_cs" ]; then
        # baseline is taken after the window; success needs a
        # later poll with position beyond it (frozen/end
        # positions cannot pass on a pre-window baseline)
        if [ -n "$_vpos0" ] && [ "$_vpos" -gt "$_vpos0" ]; then
          _vok=1; break
        fi
        _vpos0="$_vpos"
      fi
    fi
    _vi=$((_vi + 1))
  done
  if [ "$_vok" != "1" ]; then
    _vmsg="播放未启动（地址可能 404/格式不支持/缓冲超时；回读 status=${_vst:-未知} position=$_vpos duration=$_vdur），未记录为最近播放"
    if [ -z "$_vst" ] && [ -x /etc/init.d/mediaplayer ]; then
      # wedged looper (status query hangs): only a mediaplayer
      # restart recovers idle; do it detached so this request
      # still fails fast, next click starts from a clean player
      ( /etc/init.d/mediaplayer restart >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 &
      _vmsg="播放器已挂死（状态查询无响应），已自动重启播放器，请重新点播"
    fi
    printf '{"ok":false,"handled":true,"action":"music","error":"%s"}' "$(printf '%s' "$_vmsg" | jesc)"
    music_arbiter_release
    return 1
  fi
  music_last_save "$_lbl" "$_u"
  printf '{"ok":true,"handled":true,"action":"music","verified":true,"status":1,"position_ms":%s,"duration_ms":%s,"message":"正在播放：%s","label":"%s","url":"%s"}' \
    "$_vpos" "$_vdur" \
    "$(printf '%s' "$_lbl" | jesc)" "$(printf '%s' "$_lbl" | jesc)" "$(printf '%s' "$_u" | jesc)"
  return 0
}

music_play_local() { # <basename>
  _bn=$(printf '%s' "$1" | tr -d '\r\n')
  case "$_bn" in ''|*/*|.*) printf '{"ok":false,"handled":true,"error":"非法文件名"}'; return 1 ;; esac
  if [ ! -f "$MUSIC_DIR/$_bn" ]; then
    printf '{"ok":false,"handled":true,"error":"本地曲库不存在该文件：%s"}' "$(printf '%s' "$_bn" | jesc)"
    return 1
  fi
  music_http_ensure
  _ip=$(music_ip)
  _url="http://${_ip}:${MUSIC_HTTP_PORT}/$(music_url_encode "$_bn")"
  music_play_url "$_url" "$_bn"
}

music_play_preset() { # <name>
  music_find_preset "$1" || { printf '{"ok":false,"handled":true,"error":"歌单不存在：%s"}' "$(printf '%s' "$1" | jesc)"; return 1; }
  case "$MUSIC_HIT_URL" in
    local:*)
      music_play_local "${MUSIC_HIT_URL#local:}"
      ;;
    *)
      music_play_url "$MUSIC_HIT_URL" "$MUSIC_HIT_NAME"
      ;;
  esac
}

# play next item among presets + local files, based on last label
music_play_next() {
  music_ensure
  _last=""
  if [ -f "$MUSIC_LAST_FILE" ]; then
    _last=$(cut -d'|' -f1 "$MUSIC_LAST_FILE" 2>/dev/null)
  fi
  _list=""
  while IFS='|' read -r _pn _pu _prest; do
    [ -z "$_pn" ] && continue
    case "$_pn" in \#*) continue ;; esac
    [ -z "$_pu" ] && continue
    _list="${_list}${_list:+
}preset|${_pn}"
  done < "$MUSIC_PRESET_FILE"
  for _f in "$MUSIC_DIR"/*; do
    [ -f "$_f" ] || continue
    _bn=$(basename "$_f")
    case "$_bn" in .*) continue ;; esac
    _list="${_list}${_list:+
}local|${_bn}"
  done
  [ -z "$_list" ] && { printf '{"ok":false,"handled":true,"action":"music","error":"曲库和歌单都是空的，请先在 Web 媒体页添加"}'; return 1; }
  _first_k=$(printf '%s\n' "$_list" | head -1)
  _pick="$_first_k"
  _found=0
  _prev=""
  _ot="$IFS"; IFS='
'
  set -f
  for _row in $_list; do
    if [ "$_found" = "1" ]; then _pick="$_row"; _found=0; break; fi
    _kind="${_row%%|*}"; _val="${_row#*|}"
    if [ "$_val" = "$_last" ]; then _found=1; fi
    _prev="$_row"
  done
  set +f; IFS="$_ot"
  if [ "$_found" = "1" ] && [ -n "$_pick" ] && [ "$_pick" = "$_first_k" ]; then
    # reached end: wrap to first
    _pick="$_first_k"
  fi
  _kind="${_pick%%|*}"; _val="${_pick#*|}"
  if [ "$_kind" = "preset" ]; then music_play_preset "$_val"; else music_play_local "$_val"; fi
}

# ---- download (curl, async) ----
music_download_start() { # <url> <name> : prints JSON line
  _url=$(printf '%s' "$1" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  _name=$(printf '%s' "$2" | tr -d '\r\n' | sed 's#.*/##' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  case "$_url" in http://*|https://*) ;; *) printf '{"ok":false,"error":"下载地址必须以 http:// 或 https:// 开头"}'; return 1 ;; esac
  if command -v url_guard >/dev/null 2>&1 && ! url_guard "$_url"; then
    printf '{"ok":false,"error":"下载地址被 SSRF 防护拒绝（内网/回环地址需加入 /data/webui/ssrf_allowlist）"}'; return 1
  fi
  if [ -z "$_name" ]; then
    _name=$(printf '%s' "$_url" | sed 's/[?#].*$//; s#.*/##')
  fi
  [ -z "$_name" ] && _name="music_$(date +%s 2>/dev/null).mp3"
  case "$_name" in .|..|.*) printf '{"ok":false,"error":"文件名非法"}'; return 1 ;; esac
  [ "${#_name}" -gt 120 ] && { printf '{"ok":false,"error":"文件名过长（最多 120 字节）"}'; return 1; }
  case "$_name" in *'/'*|*'\\'*) printf '{"ok":false,"error":"文件名不能包含路径分隔符"}'; return 1 ;; esac
  music_ensure
  # v6.3 quota: keep at least 1MB free on /data after download
  _free_kb=$(df -k /data 2>/dev/null | awk 'NR==2{print $4}')
  case "$_free_kb" in ''|*[!0-9]*) _free_kb=0 ;; esac
  _max_bytes=$(( (_free_kb - 1024) * 1024 ))
  [ "$_max_bytes" -gt 9000000 ] && _max_bytes=9000000
  if [ "$_max_bytes" -lt 524288 ]; then
    printf '{"ok":false,"error":"/data 空间不足（剩余 %sKB，需保留 1MB），请先清理或删除旧音乐/备份"}' "$_free_kb"; return 1
  fi
  printf '{"state":"downloading","name":"%s","ok":false}' "$(printf '%s' "$_name" | jesc)" > "$MUSIC_DL_STATUS" 2>/dev/null
  (
    _part="$MUSIC_DIR/.dl_$$.part"
    # manual redirect follow (max 3) with url_guard on every hop (anti-SSRF)
    _rc=1; _hop=0; _cur="$_url"
    while [ "$_hop" -le 3 ]; do
      _hdr="/tmp/music_dl_hdr.$$"
      _code=$(curl -sS --proto =http,https -m 180 --max-filesize "$_max_bytes" -D "$_hdr" -o "$_part" -w '%{http_code}' "$_cur" 2>/dev/null)
      _rc=$?
      case "$_code" in
        301|302|303|307|308)
          _loc=$(sed -n 's/^[Ll]ocation:[[:space:]]*//p' "$_hdr" 2>/dev/null | tr -d '\r' | head -1)
          rm -f "$_hdr" 2>/dev/null
          case "$_loc" in http://*|https://*) ;; *) _rc=1; break ;; esac
          if command -v url_guard >/dev/null 2>&1 && ! url_guard "$_loc"; then _rc=1; break; fi
          _cur="$_loc"; _hop=$((_hop + 1)); continue ;;
        2*) rm -f "$_hdr" 2>/dev/null; [ "$_rc" -eq 0 ] || _rc=0; break ;;
        *) rm -f "$_hdr" 2>/dev/null; _rc=1; break ;;
      esac
    done
    if [ "$_rc" -eq 0 ] && [ -s "$_part" ]; then
      if mv -f "$_part" "$MUSIC_DIR/$_name" 2>/dev/null; then
        printf '{"state":"done","ok":true,"name":"%s"}' "$(printf '%s' "$_name" | jesc)" > "$MUSIC_DL_STATUS.tmp.$$" 2>/dev/null
      else
        rm -f "$_part" 2>/dev/null
        printf '{"state":"done","ok":false,"name":"%s","error":"保存到 /data/music 失败（空间不足？）"}' "$(printf '%s' "$_name" | jesc)" > "$MUSIC_DL_STATUS.tmp.$$" 2>/dev/null
      fi
    else
      rm -f "$_part" 2>/dev/null
      printf '{"state":"done","ok":false,"name":"%s","error":"下载失败（rc=%s：链接无效、超过 9MB 或网络不可达）"}' "$(printf '%s' "$_name" | jesc)" "$_rc" > "$MUSIC_DL_STATUS.tmp.$$" 2>/dev/null
    fi
    mv -f "$MUSIC_DL_STATUS.tmp.$$" "$MUSIC_DL_STATUS" 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
  printf '{"ok":true,"state":"downloading","name":"%s","message":"已开始后台下载：%s（上限 9MB）"}' \
    "$(printf '%s' "$_name" | jesc)" "$(printf '%s' "$_name" | jesc)"
}

# speech helper (best effort; used by bridge for music errors)
music_say() {
  if command -v ai_speak_do >/dev/null 2>&1; then
    ai_speak_do "$1" >/dev/null 2>&1
  fi
}

# ---- voice command ----
# music_voice_try <text> : prints one JSON line, "handled":true/false
music_voice_try() {
  _vt=$(printf '%s' "$1" | tr '\r\n' '  ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  case "$_vt" in
    *网盘*|*播放无损*)
      if command -v cloud_voice_try >/dev/null 2>&1; then
        cloud_voice_try "$_vt"
        return $?
      fi
      ;;
  esac
  _kind=""; _q=""
  case "$_vt" in
    *自由听歌*) _kind=free; _q="${_vt#*自由听歌}" ;;
    *播放歌单*) _kind=preset; _q="${_vt#*播放歌单}" ;;
    *播放本地歌曲*) _kind=local; _q="${_vt#*播放本地歌曲}" ;;
    *播放本地音乐*) _kind=local; _q="${_vt#*播放本地音乐}" ;;
    *播放我的歌*) _kind=free; _q="${_vt#*播放我的歌}" ;;
    *换一首*|*下一首*)
      if [ -f "$MUSIC_LAST_FILE" ]; then
        _ts=$(cut -d'|' -f3 "$MUSIC_LAST_FILE" 2>/dev/null)
        _now=$(date +%s 2>/dev/null); [ -z "$_now" ] && _now=0
        case "$_ts" in ''|*[!0-9]*) _ts=0 ;; esac
        if [ $(( _now - _ts )) -lt 600 ] && [ $(( _now - _ts )) -ge 0 ]; then
          _kind=next
        fi
      fi
      [ -z "$_kind" ] && { printf '{"ok":true,"handled":false}'; return 0; }
      ;;
  esac
  if [ -z "$_kind" ]; then
    printf '{"ok":true,"handled":false}'
    return 0
  fi
  _q=$(printf '%s' "$_q" | sed 's/^[：:，,、 ]*//; s/[。！!？?，, ]*$//')
  if [ "$_kind" = "next" ]; then
    music_play_next
    return $?
  fi
  if [ "$_kind" = "preset" ]; then
    if music_find_preset "$_q"; then
      _r=$(music_play_preset "$MUSIC_HIT_NAME" 2>/dev/null)
      case "$_r" in
        *'"ok":true'*) printf '%s\n' "$_r"; return 0 ;;
        \{*) printf '%s\n' "$_r"; return 1 ;;
      esac
    fi
    _e=$(printf '没有找到歌单“%s”，请先在 Web 媒体页添加' "${_q:-默认}")
    printf '{"ok":false,"handled":true,"action":"music","error":"%s"}' "$(printf '%s' "$_e" | jesc)"
    music_say "$_e"
    return 1
  fi
  if [ "$_kind" = "local" ]; then
    if music_find_file "$_q"; then
      _r=$(music_play_local "$MUSIC_HIT_NAME" 2>/dev/null)
      case "$_r" in \{*) printf '%s\n' "$_r" ;; esac
      return 0
    fi
    _e="本地曲库没有找到“${_q:-歌曲}”，请在 Web 媒体页下载或添加"
    printf '{"ok":false,"handled":true,"action":"music","error":"%s"}' "$(printf '%s' "$_e" | jesc)"
    music_say "$_e"
    return 1
  fi
  # free: preset first, then local; empty query plays first available
  if [ -n "$_q" ]; then
    if music_find_preset "$_q"; then
      _r=$(music_play_preset "$MUSIC_HIT_NAME" 2>/dev/null)
      case "$_r" in \{*) printf '%s\n' "$_r" ;; esac
      return 0
    fi
    if music_find_file "$_q"; then
      _r=$(music_play_local "$MUSIC_HIT_NAME" 2>/dev/null)
      case "$_r" in \{*) printf '%s\n' "$_r" ;; esac
      return 0
    fi
    _e="没有找到“${_q}”，请先在 Web 媒体页添加歌单或下载歌曲"
    printf '{"ok":false,"handled":true,"action":"music","error":"%s"}' "$(printf '%s' "$_e" | jesc)"
    music_say "$_e"
    return 1
  fi
  if music_find_preset ""; then
    _r=$(music_play_preset "$MUSIC_HIT_NAME" 2>/dev/null)
    case "$_r" in \{*) printf '%s\n' "$_r" ;; esac
    return 0
  fi
  if music_find_file ""; then
    _r=$(music_play_local "$MUSIC_HIT_NAME" 2>/dev/null)
    case "$_r" in \{*) printf '%s\n' "$_r" ;; esac
    return 0
  fi
  _e="曲库和歌单都是空的，请先在 Web 媒体页添加"
  printf '{"ok":false,"handled":true,"action":"music","error":"%s"}' "$(printf '%s' "$_e" | jesc)"
  music_say "$_e"
  return 1
}

# ============================================================
# v6.7 网盘音乐 (WebDAV) + 无损播放
# - Config   : /data/webui/cloudmusic.conf (600, password masked in API)
# - Favorites: /data/webui/cloudmusic_fav.tsv   (path<TAB>name<TAB>size)
# - Queue    : /data/webui/cloudmusic_queue.tsv (same) + index file
# - Index    : /data/webui/cloudmusic_index.tsv (scan cache for search)
# - Playback : local loopback CGI proxy 127.0.0.1:8091 adds WebDAV
#   auth upstream (credentials never reach mediaplayer / logs), streams
#   sequentially; mediaplayer native decode verified on device for
#   FLAC 16/44.1, FLAC 24/96, WAV 24/96. ALAC/APE/DSD go through the
#   clouddecode helper (aarch64 static, baked into firmware at
#   /usr/bin/clouddecode since v6.7; a /data/webui/clouddecode copy,
#   if present, takes precedence for field updates; converts
#   to WAV PCM stream; DSD is decimated to PCM, not DoP, because the
#   TAS5805 chain is PCM 48kHz S16 dmix). Without the helper those
#   formats return an explicit error, never fake success.
# ============================================================

CLOUD_CONF="${CLOUD_CONF:-/data/webui/cloudmusic.conf}"
CLOUD_FAV="${CLOUD_FAV:-/data/webui/cloudmusic_fav.tsv}"
CLOUD_QUEUE="${CLOUD_QUEUE:-/data/webui/cloudmusic_queue.tsv}"
CLOUD_QIDX="${CLOUD_QIDX:-/data/webui/cloudmusic_queue.idx}"
CLOUD_INDEX="${CLOUD_INDEX:-/data/webui/cloudmusic_index.tsv}"
CLOUD_TMP="${CLOUD_TMP:-/tmp/cloudmusic}"
CLOUD_PROXY_PORT="${CLOUD_PROXY_PORT:-8091}"
if [ -z "${CLOUD_DECODE:-}" ]; then
  if [ -x /data/webui/clouddecode ]; then
    CLOUD_DECODE=/data/webui/clouddecode
  else
    CLOUD_DECODE=/usr/bin/clouddecode
  fi
fi
CLOUD_AUDIO_EXT="flac wav wave alac ape dsf dff m4a mp3 aac ogg opus wma aiff aif wv"

cloud_ensure() {
  mkdir -p "$(dirname "$CLOUD_CONF")" "$CLOUD_TMP/www/cgi-bin" 2>/dev/null
  [ -f "$CLOUD_FAV" ] || : > "$CLOUD_FAV" 2>/dev/null
  [ -f "$CLOUD_QUEUE" ] || : > "$CLOUD_QUEUE" 2>/dev/null
}

cloud_conf_get() { # <key> -> value
  [ -f "$CLOUD_CONF" ] || return 0
  sed -n "s/^$1=//p" "$CLOUD_CONF" 2>/dev/null | head -1
}

cloud_preset_url() {
  case "$1" in
    jianguoyun) printf '%s' 'https://dav.jianguoyun.com/dav/' ;;
    alist)      printf '%s' 'http://192.168.1.100:5244/dav/' ;;
    nas)        printf '%s' 'http://192.168.1.100:5005/' ;;
    *)          printf '%s' '' ;;
  esac
}

# Preset onboarding guide (v6.7): step-by-step for each preset --
# where to register / how to enable WebDAV / exactly what to fill in.
# The frontend renders steps/example/labels from this single source.
cloud_presets_json() {
  cat <<'JSON'
[{"id":"jianguoyun","label":"坚果云（免费 WebDAV）","url":"https://dav.jianguoyun.com/dav/","example":"https://dav.jianguoyun.com/dav/","hint":"账号填坚果云邮箱，密码填应用密码（不是登录密码）","user_label":"账号（坚果云邮箱）","pass_label":"应用密码（不是登录密码）","user_ph":"例如 you@example.com","pass_ph":"第三方应用管理里生成的应用密码","root_ph":"例如 音乐/无损（留空=根目录）","link":"https://www.jianguoyun.com/","link_label":"打开坚果云官网注册/登录","steps":["第1步 注册：打开 jianguoyun.com，用邮箱注册免费账号；先在网页版或坚果云客户端把音乐文件夹传上去（免费版每月约 1GB 上传 / 3GB 下载流量，听歌够用）。","第2步 生成应用密码：网页版登录后点右上角头像 → 账户信息 → 安全选项 → 第三方应用管理 → 添加应用（名称随便填，如 LX06）→ 生成应用密码，复制保存（只显示一次）。","第3步 回本页填：WebDAV 地址已预填 https://dav.jianguoyun.com/dav/ 不要改；账号填注册邮箱；密码填刚生成的应用密码（填登录密码会报 401）。","第4步 音乐根目录填坚果云里的文件夹名，如 音乐/无损，留空表示根目录；先点「测试连接」，成功再点「保存配置」，然后「扫描曲库建索引」。"]},
{"id":"alist","label":"AList 聚合网盘","url":"http://192.168.1.100:5244/dav/","example":"http://192.168.1.100:5244/dav/","hint":"把示例 IP 换成 AList 所在设备 IP；地址必须以 /dav/ 结尾","user_label":"账号（AList 用户名）","pass_label":"密码（AList 用户密码）","user_ph":"例如 lx06（建议新建只读用户）","pass_ph":"AList 里给该用户设的密码","root_ph":"例如 music（留空=AList 根目录）","link":"https://alistgo.com/","link_label":"AList 官网/文档","steps":["第1步 部署 AList：在 NAS、软路由或电脑上装 AList（官网 alistgo.com 有下载/Docker 方式），浏览器打开 http://设备IP:5244 登录管理后台。","第2步 挂载网盘：管理 → 存储 → 添加，把阿里云盘/夸克/百度/123 等按提示挂载（各网盘需填 refresh_token 等），挂载路径如 /music。","第3步 建只读用户：管理 → 用户 → 新建用户（如 lx06），基本路径设为挂载目录，务必勾选「WebDAV 读取」权限；不要直接用 admin 账号。","第4步 回本页填：地址 http://AList设备IP:5244/dav/（把示例 192.168.1.100 换成真实 IP，/dav/ 不能少）；账号密码填刚建的 AList 用户；先「测试连接」，成功再保存并扫描。"]},
{"id":"nas","label":"NAS WebDAV","url":"http://192.168.1.100:5005/","example":"http://192.168.1.100:5005/","hint":"把示例 IP/端口换成 NAS 的 WebDAV 地址（群晖 HTTP 5005 / HTTPS 5006）","user_label":"账号（NAS 用户名）","pass_label":"密码（NAS 用户密码）","user_ph":"例如 lx06（建议新建只读账号）","pass_ph":"NAS 里该账号的密码","root_ph":"例如 music（共享文件夹名，留空=根目录）","link":"","link_label":"","steps":["第1步 开 WebDAV：群晖在套件中心安装 WebDAV Server 并启用（HTTP 端口 5005 / HTTPS 5006）；威联通在控制台 → 网络服务 → WebDAV 启用；其他 NAS 在文件服务设置里找 WebDAV 开关。","第2步 授权文件夹：给音乐共享文件夹授权——群晖 控制面板 → 共享文件夹 → 选文件夹 → 权限，给要填的账号只读权限（没授权会报 403）。","第3步 确认 NAS 的 IP：在 NAS 设置或路由器里看，建议给 NAS 固定 IP，避免 IP 变了连不上。","第4步 回本页填：地址 http://NAS的IP:5005/（群晖 HTTPS 用 https://NAS的IP:5006/）；账号密码填 NAS 账号；音乐根目录填共享文件夹名如 music；先「测试连接」，成功再保存并扫描。"]},
{"id":"custom","label":"自定义 WebDAV","url":"","example":"https://example.com/remote.php/dav/files/你的用户名/","hint":"填完整的 WebDAV 入口地址，以 / 结尾；密码多为应用密码","user_label":"账号（WebDAV 用户名）","pass_label":"密码 / 应用密码","user_ph":"服务商给的 WebDAV 用户名","pass_ph":"应用密码/授权码（多不是登录密码）","root_ph":"例如 Music（留空=根目录）","link":"","link_label":"","steps":["第1步 确认支持 WebDAV：在服务商设置页找 WebDAV 地址（Nextcloud/ownCloud/InfiniCLOUD 等支持；阿里/夸克/百度网盘本身不支持，请改用 AList 预设挂载）。","第2步 抄完整入口地址：Nextcloud 形如 https://你的域名/remote.php/dav/files/用户名/；其他服务以设置页给的地址为准，必须以 / 结尾。","第3步 密码多为应用密码：在服务商安全设置里生成应用密码/授权码，登录密码通常会被拒绝（401）。","第4步 回本页填地址、账号、应用密码，音乐根目录按需填；先「测试连接」，成功再保存并扫描曲库。"]}]
JSON
}

# Effective config value: test-connection overrides win over saved conf,
# so a test never has to save (or clobber) the stored configuration.
cloud_cfg() { # <preset|url|user|pass|root>
  case "$1" in
    preset) [ -n "${CLOUD_OVR_PRESET:-}" ] && { printf '%s' "$CLOUD_OVR_PRESET"; return; } ;;
    url)    [ -n "${CLOUD_OVR_URL:-}" ] && { printf '%s' "$CLOUD_OVR_URL"; return; } ;;
    user)   [ -n "${CLOUD_OVR_USER:-}" ] && { printf '%s' "$CLOUD_OVR_USER"; return; } ;;
    pass)   [ -n "${CLOUD_OVR_PASS:-}" ] && { printf '%s' "$CLOUD_OVR_PASS"; return; } ;;
    root)   [ -n "${CLOUD_OVR_ROOT:-}" ] && { printf '%s' "$CLOUD_OVR_ROOT"; return; } ;;
  esac
  cloud_conf_get "$1"
}

# cloud_validate <preset> <url> <user> <pass> <root>
# rc=1 + CLOUD_VERR/CLOUD_VHINT set on a form-level problem.
# Placeholder example IP is only a warning (CLOUD_VWARN): it can be a
# real LAN address, so it must not hard-block saving/testing.
cloud_validate() {
  CLOUD_VERR=""; CLOUD_VHINT=""; CLOUD_VWARN=""
  case "$1" in jianguoyun|alist|nas|custom) ;; *)
    CLOUD_VERR="预设必须是 坚果云/AList/NAS/自定义 之一"
    CLOUD_VHINT="先在「网盘预设」里选一种网盘，再按下方分步引导填"; return 1 ;; esac
  case "$2" in
    http://*|https://*) ;;
    *) CLOUD_VERR="WebDAV 地址必须以 http:// 或 https:// 开头"
       CLOUD_VHINT="例如坚果云 https://dav.jianguoyun.com/dav/，AList http://192.168.1.100:5244/dav/"; return 1 ;;
  esac
  case "$2" in
    *' '*|*'	'*) CLOUD_VERR="WebDAV 地址里有空格"; CLOUD_VHINT="删掉地址中的空格后重试"; return 1 ;;
    *'@'*'/'*) CLOUD_VERR="地址里不要带账号密码"; CLOUD_VHINT="账号密码填在下面两栏，地址只填 http://主机:端口/路径/"; return 1 ;;
  esac
  [ "${#2}" -gt 300 ] && { CLOUD_VERR="WebDAV 地址过长"; CLOUD_VHINT="检查是不是把整段链接都粘进来了"; return 1; }
  case "$2" in *192.168.1.100*)
    CLOUD_VWARN="地址里还是示例 IP 192.168.1.100——如果这不是你设备的真实 IP，请先换掉再测" ;; esac
  case "$1" in
    jianguoyun)
      case "$2" in *dav.jianguoyun.com/dav*) ;;
        *) CLOUD_VERR="坚果云地址不对：应为 https://dav.jianguoyun.com/dav/"
           CLOUD_VHINT="不要填坚果云网页版地址；如确需其他地址请改选「自定义 WebDAV」"; return 1 ;; esac
      case "$3" in *@*.*) ;;
        *) CLOUD_VERR="坚果云账号要填注册邮箱"
           CLOUD_VHINT="账号栏填坚果云注册邮箱，密码栏填第三方应用管理里生成的应用密码"; return 1 ;; esac
      ;;
    alist)
      case "$2" in */dav|*/dav/) ;;
        *) CLOUD_VERR="AList 地址要以 /dav/ 结尾"
           CLOUD_VHINT="形如 http://AList设备IP:5244/dav/，少了 /dav/ 会连到网页版而不是 WebDAV"; return 1 ;; esac
      [ -z "$3" ] && { CLOUD_VERR="请填 AList 用户名"
        CLOUD_VHINT="在 AList 管理 → 用户 里新建只读用户并勾选 WebDAV 读取，再填这里"; return 1; }
      ;;
    nas)
      [ -z "$3" ] && { CLOUD_VERR="请填 NAS 用户名"
        CLOUD_VHINT="填 NAS 账号（建议新建只读账号），并确认音乐共享文件夹已给它只读权限"; return 1; }
      ;;
  esac
  if [ -n "$3" ] && [ -z "$4" ]; then
    case "$1" in
      jianguoyun) CLOUD_VERR="请填坚果云应用密码"
        CLOUD_VHINT="网页版 头像 → 账户信息 → 安全选项 → 第三方应用管理 → 添加应用生成；不是登录密码" ;;
      alist) CLOUD_VERR="请填 AList 用户密码"
        CLOUD_VHINT="密码是 AList 里给该用户设的密码；忘了就在 AList 管理 → 用户 里重置" ;;
      nas) CLOUD_VERR="请填 NAS 账号密码"
        CLOUD_VHINT="密码是 NAS 里该账号的密码" ;;
      *) CLOUD_VERR="请填 WebDAV 密码/应用密码"
        CLOUD_VHINT="多数服务要用应用密码/授权码，登录密码会被拒绝" ;;
    esac
    return 1
  fi
  return 0
}

# cloud_err_explain <preset> <http|curl> <code>
# Sets CLOUD_E_TITLE / CLOUD_E_HINT: what happened + exactly what to fix.
cloud_err_explain() {
  CLOUD_E_TITLE=""; CLOUD_E_HINT=""
  if [ "$2" = "curl" ]; then
    case "$3" in
      6)  CLOUD_E_TITLE="域名解析失败（连不上这个地址）"
          CLOUD_E_HINT="检查地址拼写和音箱网络；局域网地址（AList/NAS）请填 IP 不要填域名" ;;
      7)  CLOUD_E_TITLE="连接被拒绝：目标端口没开或服务没启动"
          case "$1" in
            alist) CLOUD_E_HINT="确认 AList 正在运行、IP 是 AList 设备 IP、端口 5244 没改过，且音箱和它在同一局域网" ;;
            nas)   CLOUD_E_HINT="确认 NAS 已安装并启用 WebDAV Server、端口填对（群晖 HTTP 5005 / HTTPS 5006）、IP 是 NAS 的 IP" ;;
            *)     CLOUD_E_HINT="确认服务器已开启 WebDAV、IP/端口填对，且音箱能访问该网络" ;;
          esac ;;
      28) CLOUD_E_TITLE="连接超时"
          CLOUD_E_HINT="设备可能关机/不在同一局域网，或 IP 已变化（建议给 AList/NAS 设备固定 IP）；坚果云超时多为网络问题，稍后重试" ;;
      35|60|51) CLOUD_E_TITLE="HTTPS 证书校验失败"
          CLOUD_E_HINT="NAS 自签名证书常见：改用 http 地址+HTTP 端口（群晖 5005），或给 NAS 配受信任证书" ;;
      47) CLOUD_E_TITLE="服务器重定向过多"
          CLOUD_E_HINT="地址可能少了路径或 http/https 写反了，核对完整 WebDAV 入口地址" ;;
      *)  CLOUD_E_TITLE="网络连接失败（curl 错误 $3）"
          CLOUD_E_HINT="检查音箱网络、地址和端口后重试" ;;
    esac
    return 0
  fi
  case "$3" in
    401) CLOUD_E_TITLE="账号或密码错误（服务器返回 401）"
      case "$1" in
        jianguoyun) CLOUD_E_HINT="坚果云必须用应用密码，不是登录密码：网页版 头像 → 账户信息 → 安全选项 → 第三方应用管理 → 添加应用生成；账号填注册邮箱" ;;
        alist) CLOUD_E_HINT="核对 AList 用户名/密码，并确认该用户已勾选 WebDAV 读取权限（管理 → 用户）" ;;
        nas)   CLOUD_E_HINT="核对 NAS 用户名/密码；群晖注意该账号是否被停用或开了两步验证（WebDAV 不支持两步验证，建议建专用只读账号）" ;;
        *)     CLOUD_E_HINT="核对用户名和应用密码/授权码，登录密码通常不能用于 WebDAV" ;;
      esac ;;
    403) CLOUD_E_TITLE="没有访问权限（服务器返回 403）"
      case "$1" in
        alist) CLOUD_E_HINT="AList 用户未勾 WebDAV 读取，或基本路径不含该目录：管理 → 用户 里改权限/基本路径" ;;
        nas)   CLOUD_E_HINT="该账号对音乐共享文件夹没有权限：在 NAS 共享文件夹权限里给它只读权限" ;;
        jianguoyun) CLOUD_E_HINT="多为应用密码被删或账号异常：重新生成应用密码再填" ;;
        *)     CLOUD_E_HINT="账号对该目录无权限，或服务商限制了 WebDAV 访问" ;;
      esac ;;
    404) CLOUD_E_TITLE="路径不存在（服务器返回 404）"
      case "$1" in
        jianguoyun) CLOUD_E_HINT="地址应为 https://dav.jianguoyun.com/dav/；音乐根目录填坚果云里真实存在的文件夹名" ;;
        alist) CLOUD_E_HINT="地址要以 /dav/ 结尾；音乐根目录填 AList 挂载路径下的真实目录" ;;
        nas)   CLOUD_E_HINT="音乐根目录填共享文件夹名（如 music），确认拼写与 NAS 里一致" ;;
        *)     CLOUD_E_HINT="核对 WebDAV 入口路径和音乐根目录拼写" ;;
      esac ;;
    405|501) CLOUD_E_TITLE="这个地址不是 WebDAV 入口（服务器返回 $3，不支持 PROPFIND）"
      case "$1" in
        alist) CLOUD_E_HINT="AList 地址要以 /dav/ 结尾，形如 http://IP:5244/dav/" ;;
        nas)   CLOUD_E_HINT="可能填成了 NAS 网页管理地址；WebDAV 是独立端口（群晖 5005/5006）且需先启用 WebDAV Server" ;;
        *)     CLOUD_E_HINT="确认填的是 WebDAV 入口而不是网页版地址" ;;
      esac ;;
    301|302|307|308) CLOUD_E_TITLE="服务器要求跳转（$3），地址可能写错了 http/https 或少了路径"
      CLOUD_E_HINT="按引导核对完整地址：坚果云 https://dav.jianguoyun.com/dav/，AList http://IP:5244/dav/，群晖 http://IP:5005/" ;;
    429) CLOUD_E_TITLE="请求太频繁被限流（429）"
      CLOUD_E_HINT="等一分钟再测；坚果云免费版有流量限制，播放大文件无损可能触发" ;;
    5*) CLOUD_E_TITLE="服务器内部错误（$3）"
      CLOUD_E_HINT="服务端问题：AList/NAS 重启 WebDAV 服务再试；坚果云稍后重试" ;;
    *)  CLOUD_E_TITLE="WebDAV 服务器返回 $3"
        CLOUD_E_HINT="核对地址、账号、密码和音乐根目录后重试" ;;
  esac
  return 0
}

# cloud_config_save <preset> <url> <user> <pass> <root> <buffer_kb>
# Empty pass keeps the stored password (masked-field convention).
cloud_config_save() {
  _cp_preset=$(printf '%s' "$1" | tr -d '\r\n')
  _cp_url=$(printf '%s' "$2" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  _cp_user=$(printf '%s' "$3" | tr -d '\r\n')
  _cp_pass=$(printf '%s' "$4" | tr -d '\r\n')
  _cp_root=$(printf '%s' "$5" | tr -d '\r\n' | sed 's#^/*##; s#/*$##')
  _cp_buf=$(printf '%s' "$6" | tr -d '\r\n ')
  [ -z "$_cp_url" ] && _cp_url=$(cloud_preset_url "$_cp_preset")
  case "$_cp_url" in */) ;; *) _cp_url="$_cp_url/" ;; esac
  _cp_eff_pass="$_cp_pass"
  if [ -z "$_cp_eff_pass" ] || [ "$_cp_eff_pass" = "********" ]; then
    _cp_eff_pass=$(cloud_conf_get pass)
  fi
  if ! cloud_validate "$_cp_preset" "$_cp_url" "$_cp_user" "$_cp_eff_pass" "$_cp_root"; then
    printf '{"ok":false,"error":"%s","hint":"%s"}' \
      "$(printf '%s' "$CLOUD_VERR" | jesc)" "$(printf '%s' "$CLOUD_VHINT" | jesc)"
    return 1
  fi
  case "$_cp_buf" in ''|*[!0-9]*) _cp_buf=2048 ;; esac
  [ "$_cp_buf" -lt 256 ] && _cp_buf=256
  [ "$_cp_buf" -gt 16384 ] && _cp_buf=16384
  if [ -z "$_cp_pass" ] || [ "$_cp_pass" = "********" ]; then
    _cp_pass=$(cloud_conf_get pass)
  fi
  cloud_ensure
  _cp_tmp="$CLOUD_CONF.tmp.$$"
  {
    printf 'preset=%s\n' "$_cp_preset"
    printf 'url=%s\n' "$_cp_url"
    printf 'user=%s\n' "$_cp_user"
    printf 'pass=%s\n' "$_cp_pass"
    printf 'root=%s\n' "$_cp_root"
    printf 'buffer_kb=%s\n' "$_cp_buf"
  } > "$_cp_tmp" 2>/dev/null && chmod 600 "$_cp_tmp" 2>/dev/null \
    && mv -f "$_cp_tmp" "$CLOUD_CONF" 2>/dev/null || {
      rm -f "$_cp_tmp" 2>/dev/null
      printf '{"ok":false,"error":"保存配置失败"}'; return 1; }
  chmod 600 "$CLOUD_CONF" 2>/dev/null
  sync "$CLOUD_CONF" 2>/dev/null || sync 2>/dev/null
  # readback
  [ "$(cloud_conf_get url)" = "$_cp_url" ] || {
    printf '{"ok":false,"error":"保存后回读不一致"}'; return 1; }
  printf '{"ok":true,"message":"网盘配置已保存","data":%s}' "$(cloud_status_json)"
  return 0
}

cloud_configured() {
  [ -n "$(cloud_conf_get url)" ]
}

# Clear saved WebDAV config + scan index + current-stream conf.
# Favorites/queue are user data and are kept (paths may need re-scan
# after configuring a different account).
cloud_config_clear() {
  cloud_ensure
  rm -f "$CLOUD_CONF" "$CLOUD_INDEX" "$CLOUD_TMP/current.conf" 2>/dev/null
  if [ -f "$CLOUD_CONF" ]; then
    printf '{"ok":false,"error":"清除网盘配置失败（文件仍存在）"}'
    return 1
  fi
  printf '{"ok":true,"message":"网盘配置已清除（账号/密码/索引已删，收藏与播放列表保留）","data":%s}' "$(cloud_status_json)"
  return 0
}

cloud_status_json() {
  cloud_ensure
  _cs_preset=$(cloud_conf_get preset); [ -z "$_cs_preset" ] && _cs_preset=custom
  _cs_url=$(cloud_conf_get url)
  _cs_user=$(cloud_conf_get user)
  _cs_pass=$(cloud_conf_get pass)
  _cs_root=$(cloud_conf_get root)
  _cs_buf=$(cloud_conf_get buffer_kb); [ -z "$_cs_buf" ] && _cs_buf=2048
  _cs_has=false; [ -n "$_cs_pass" ] && _cs_has=true
  _cs_dec=false; [ -x "$CLOUD_DECODE" ] && _cs_dec=true
  _cs_idx=0; [ -f "$CLOUD_INDEX" ] && _cs_idx=$(wc -l < "$CLOUD_INDEX" 2>/dev/null | tr -d ' ')
  case "$_cs_idx" in ''|*[!0-9]*) _cs_idx=0 ;; esac
  _cs_fav=$(wc -l < "$CLOUD_FAV" 2>/dev/null | tr -d ' '); case "$_cs_fav" in ''|*[!0-9]*) _cs_fav=0 ;; esac
  _cs_q=$(wc -l < "$CLOUD_QUEUE" 2>/dev/null | tr -d ' '); case "$_cs_q" in ''|*[!0-9]*) _cs_q=0 ;; esac
  printf '{"preset":"%s","url":"%s","user":"%s","has_pass":%s,"root":"%s","buffer_kb":%s,"configured":%s,"decoder":%s,"index_count":%s,"fav_count":%s,"queue_count":%s,"presets":%s}' \
    "$(printf '%s' "$_cs_preset" | jesc)" "$(printf '%s' "$_cs_url" | jesc)" \
    "$(printf '%s' "$_cs_user" | jesc)" "$_cs_has" \
    "$(printf '%s' "$_cs_root" | jesc)" "$_cs_buf" \
    "$([ -n "$_cs_url" ] && echo true || echo false)" "$_cs_dec" \
    "$_cs_idx" "$_cs_fav" "$_cs_q" "$(cloud_presets_json)"
}

# percent-encode a relative path keeping '/' separators
cloud_encode_path() {
  _cep_out=""
  _cep_rest="$1"
  while [ -n "$_cep_rest" ]; do
    case "$_cep_rest" in
      */*) _cep_seg="${_cep_rest%%/*}"; _cep_rest="${_cep_rest#*/}" ;;
      *)   _cep_seg="$_cep_rest"; _cep_rest="" ;;
    esac
    [ -n "$_cep_out" ] && _cep_out="$_cep_out/"
    _cep_out="$_cep_out$(music_url_encode "$_cep_seg")"
  done
  printf '%s' "$_cep_out"
}

cloud_url_decode() {
  printf '%s' "$1" | awk '
    BEGIN { for (i=0;i<16;i++) hex[sprintf("%x",i)]=i; for (i=0;i<16;i++) hex[sprintf("%X",i)]=i }
    { s=$0; out=""
      while (length(s)) {
        c=substr(s,1,1)
        if (c=="%" && length(s)>=3) {
          h1=substr(s,2,1); h2=substr(s,3,1)
          if ((h1 in hex) && (h2 in hex)) { out=out sprintf("%c", hex[h1]*16+hex[h2]); s=substr(s,4); continue }
        }
        if (c=="+") out=out " "; else out=out c
        s=substr(s,2)
      }
      printf "%s", out }'
}

cloud_full_url() { # <relpath> -> absolute WebDAV URL (no credentials)
  _cfu_base=$(cloud_cfg url)
  _cfu_root=$(cloud_cfg root)
  _cfu_rel=$(printf '%s' "$1" | sed 's#^/*##')
  _cfu_path=""
  [ -n "$_cfu_root" ] && _cfu_path="$_cfu_root"
  if [ -n "$_cfu_rel" ]; then
    [ -n "$_cfu_path" ] && _cfu_path="$_cfu_path/"
    _cfu_path="$_cfu_path$_cfu_rel"
  fi
  printf '%s%s' "$_cfu_base" "$(cloud_encode_path "$_cfu_path")"
}

cloud_curl() { # extra curl args... ; auth via -K config file (600),
  # never argv (-u leaked credentials in ps) and never in URL
  _cc_user=$(cloud_cfg user)
  _cc_pass=$(cloud_cfg pass)
  if [ -n "$_cc_user" ]; then
    _cc_cfg=$(mktemp /tmp/cloud_curl.XXXXXX 2>/dev/null) || return 1
    chmod 600 "$_cc_cfg" 2>/dev/null
    _cc_eu=$(printf '%s' "$_cc_user" | sed 's/\\/\\\\/g; s/"/\\"/g')
    _cc_ep=$(printf '%s' "$_cc_pass" | sed 's/\\/\\\\/g; s/"/\\"/g')
    printf 'user = "%s:%s"\n' "$_cc_eu" "$_cc_ep" > "$_cc_cfg" 2>/dev/null
    curl -sS --proto =http,https --connect-timeout 8 -K "$_cc_cfg" "$@"
    _cc_rc=$?
    rm -f "$_cc_cfg" 2>/dev/null
    return $_cc_rc
  else
    curl -sS --proto =http,https --connect-timeout 8 "$@"
  fi
}

cloud_is_audio() { # <name>
  _cia_ext=$(printf '%s' "$1" | sed 's/.*\.//' | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
  case " $CLOUD_AUDIO_EXT " in *" $_cia_ext "*) return 0 ;; esac
  return 1
}

cloud_ext() { printf '%s' "$1" | sed 's/.*\.//' | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz'; }

cloud_lossless() { # <name> -> 1 lossless, 0 lossy
  case "$(cloud_ext "$1")" in
    flac|wav|wave|alac|ape|dsf|dff|aiff|aif|wv) printf '1' ;;
    *) printf '0' ;;
  esac
}

# PROPFIND one directory; prints TSV: type<TAB>relpath<TAB>name<TAB>size
# type: dir|file. rc!=0 with message on stderr line CLOUD_ERR=...
cloud_propfind() { # <relpath>
  _cpf_rel=$(printf '%s' "$1" | sed 's#^/*##; s#/*$##')
  _cpf_url=$(cloud_full_url "$_cpf_rel")
  case "$_cpf_url" in */) ;; *) _cpf_url="$_cpf_url/" ;; esac
  _cpf_body="$CLOUD_TMP/propfind.$$.xml"
  cloud_ensure
  _cpf_code=$(cloud_curl -m 20 -X PROPFIND -H 'Depth: 1' \
    -H 'Content-Type: application/xml; charset=utf-8' \
    --data '<?xml version="1.0"?><propfind xmlns="DAV:"><prop><displayname/><getcontentlength/><resourcetype/></prop></propfind>' \
    -o "$_cpf_body" -w '%{http_code}' "$_cpf_url" 2>/dev/null)
  _cpf_rc=$?
  CLOUD_PF_CODE="$_cpf_code"; CLOUD_PF_RC="$_cpf_rc"
  if [ "$_cpf_rc" -ne 0 ] || [ -z "$_cpf_code" ] || [ "$_cpf_code" = "000" ]; then
    rm -f "$_cpf_body" 2>/dev/null
    cloud_err_explain "$(cloud_cfg preset)" curl "${_cpf_rc:-1}"
    printf 'CLOUD_ERR=%s。%s\n' "$CLOUD_E_TITLE" "$CLOUD_E_HINT" >&2
    return 1
  fi
  case "$_cpf_code" in
    207|200) ;;
    *)
      rm -f "$_cpf_body"
      cloud_err_explain "$(cloud_cfg preset)" http "$_cpf_code"
      printf 'CLOUD_ERR=%s。%s\n' "$CLOUD_E_TITLE" "$CLOUD_E_HINT" >&2
      return 1 ;;
  esac
  # base path prefix of the configured URL+root, to relativize hrefs
  _cpf_base=$(cloud_cfg url)
  _cpf_root=$(cloud_cfg root)
  _cpf_prefix=$(printf '%s' "$_cpf_base" | sed 's#^[a-z]*://[^/]*##')
  [ -n "$_cpf_root" ] && _cpf_prefix="$_cpf_prefix$(cloud_encode_path "$_cpf_root")/"
  awk -v prefix="$_cpf_prefix" -v cur="$_cpf_rel" '
    function decode(s,   out,i,c,h1,h2) {
      out=""
      while (length(s)) {
        c=substr(s,1,1)
        if (c=="%" && length(s)>=3) {
          h1=substr(s,2,1); h2=substr(s,3,1)
          if ((h1 in hex) && (h2 in hex)) { out=out sprintf("%c", hex[h1]*16+hex[h2]); s=substr(s,4); continue }
        }
        out=out c; s=substr(s,2)
      }
      return out
    }
    function tag(s, name,   re) {
      re="<[^>]*" name "[^>]*>[^<]*</[^>]*" name ">"
      if (match(s, re)) {
        t=substr(s, RSTART, RLENGTH)
        sub(/^<[^>]*>/, "", t); sub(/<\/[^>]*>$/, "", t)
        return t
      }
      return ""
    }
    BEGIN {
      for (i=0;i<16;i++) { hex[sprintf("%x",i)]=i; hex[sprintf("%X",i)]=i }
      RS="<[^>]*response[ >]"
    }
    NR==1 { next }
    {
      href=tag($0, "href")
      if (href=="") next
      gsub(/&lt;/, "<", href); gsub(/&gt;/, ">", href)
      gsub(/&quot;/, "\"", href); gsub(/&apos;/, "\047", href)
      gsub(/&amp;/, "\&", href)
      # strip scheme+host if absolute
      sub(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^\/]*/, "", href)
      size=tag($0, "getcontentlength")
      isdir=($0 ~ /<[^>]*collection[ \/>]/) ? 1 : 0
      rel=href
      if (index(rel, prefix)==1) rel=substr(rel, length(prefix)+1)
      rel=decode(rel)
      sub(/^\//, "", rel); sub(/\/$/, "", rel)
      if (rel==cur) next
      name=rel
      sub(/.*\//, "", name)
      if (name=="") next
      if (size !~ /^[0-9]+$/) size=0
      printf "%s\t%s\t%s\t%s\n", (isdir ? "dir" : "file"), rel, name, size
    }' "$_cpf_body" 2>/dev/null
  _cpf_rc=$?
  rm -f "$_cpf_body" 2>/dev/null
  return $_cpf_rc
}

# cloud_test_connection <preset> <url> <user> <pass> <root>
# Tests exactly what is in the form WITHOUT saving it (empty pass falls
# back to the saved password). Real PROPFIND on the music root; reports
# elapsed time + folder/file/audio counts, or a preset-specific fix.
cloud_test_connection() {
  _ct_preset=$(printf '%s' "$1" | tr -d '\r\n')
  _ct_url=$(printf '%s' "$2" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  _ct_user=$(printf '%s' "$3" | tr -d '\r\n')
  _ct_pass=$(printf '%s' "$4" | tr -d '\r\n')
  _ct_root=$(printf '%s' "$5" | tr -d '\r\n' | sed 's#^/*##; s#/*$##')
  [ -z "$_ct_url" ] && _ct_url=$(cloud_preset_url "$_ct_preset")
  case "$_ct_url" in */) ;; *) _ct_url="$_ct_url/" ;; esac
  if [ -z "$_ct_pass" ] || [ "$_ct_pass" = "********" ]; then
    _ct_pass=$(cloud_conf_get pass)
  fi
  if ! cloud_validate "$_ct_preset" "$_ct_url" "$_ct_user" "$_ct_pass" "$_ct_root"; then
    printf '{"ok":false,"error":"%s","hint":"%s","code":"validate"}' \
      "$(printf '%s' "$CLOUD_VERR" | jesc)" "$(printf '%s' "$CLOUD_VHINT" | jesc)"
    return 1
  fi
  cloud_ensure
  CLOUD_OVR_PRESET="$_ct_preset"; CLOUD_OVR_URL="$_ct_url"
  CLOUD_OVR_USER="$_ct_user"; CLOUD_OVR_PASS="$_ct_pass"; CLOUD_OVR_ROOT="$_ct_root"
  _ct_t0=$(awk '{print $1}' /proc/uptime 2>/dev/null)
  _ct_tsv_file="$CLOUD_TMP/test.$$.tsv"
  cloud_propfind "" > "$_ct_tsv_file" 2>"$CLOUD_TMP/test_err.$$"
  _ct_rc=$?
  _ct_t1=$(awk '{print $1}' /proc/uptime 2>/dev/null)
  _ct_ms=$(awk -v a="$_ct_t0" -v b="$_ct_t1" 'BEGIN{d=(b-a)*1000; if(d<0)d=0; printf "%d", d}')
  _ct_code="${CLOUD_PF_CODE:-}"; _ct_crc="${CLOUD_PF_RC:-}"
  CLOUD_OVR_PRESET=""; CLOUD_OVR_URL=""; CLOUD_OVR_USER=""; CLOUD_OVR_PASS=""; CLOUD_OVR_ROOT=""
  if [ "$_ct_rc" -ne 0 ]; then
    rm -f "$_ct_tsv_file" "$CLOUD_TMP/test_err.$$" 2>/dev/null
    if [ -n "$_ct_crc" ] && [ "$_ct_crc" != "0" ]; then
      cloud_err_explain "$_ct_preset" curl "$_ct_crc"
      printf '{"ok":false,"error":"%s","hint":"%s","code":"curl_%s","elapsed_ms":%s}' \
        "$(printf '%s' "$CLOUD_E_TITLE" | jesc)" "$(printf '%s' "$CLOUD_E_HINT" | jesc)" \
        "$_ct_crc" "${_ct_ms:-0}"
    else
      cloud_err_explain "$_ct_preset" http "${_ct_code:-0}"
      printf '{"ok":false,"error":"%s","hint":"%s","code":"http_%s","elapsed_ms":%s}' \
        "$(printf '%s' "$CLOUD_E_TITLE" | jesc)" "$(printf '%s' "$CLOUD_E_HINT" | jesc)" \
        "${_ct_code:-0}" "${_ct_ms:-0}"
    fi
    return 1
  fi
  rm -f "$CLOUD_TMP/test_err.$$" 2>/dev/null
  _ct_dirs=0; _ct_files=0; _ct_audio=0
  while IFS="$(printf '\t')" read -r _t _p _n _s; do
    [ -z "$_p" ] && continue
    if [ "$_t" = "dir" ]; then _ct_dirs=$((_ct_dirs + 1));
    else
      _ct_files=$((_ct_files + 1))
      cloud_is_audio "$_n" && _ct_audio=$((_ct_audio + 1))
    fi
  done < "$_ct_tsv_file"
  rm -f "$_ct_tsv_file" 2>/dev/null
  _ct_sec=$(awk -v m="${_ct_ms:-0}" 'BEGIN{printf "%.1f", m/1000}')
  _ct_msg="连接成功（${_ct_sec} 秒）：音乐根目录里有 ${_ct_dirs} 个文件夹、${_ct_files} 个文件，其中音频 ${_ct_audio} 个"
  [ "$_ct_audio" = "0" ] && _ct_msg="$_ct_msg。根目录这一层没看到音频——音乐在子文件夹里的话，保存后点「扫描曲库建索引」即可"
  printf '{"ok":true,"message":"%s","warning":"%s","data":{"elapsed_ms":%s,"http_code":"%s","dirs":%s,"files":%s,"audio":%s}}' \
    "$(printf '%s' "$_ct_msg" | jesc)" "$(printf '%s' "$CLOUD_VWARN" | jesc)" \
    "${_ct_ms:-0}" "${_ct_code:-207}" "$_ct_dirs" "$_ct_files" "$_ct_audio"
  return 0
}

cloud_list_json() { # <relpath>
  _clj_rel=$(printf '%s' "$1" | sed 's#^/*##; s#/*$##')
  if ! cloud_configured; then
    printf '{"ok":false,"error":"还没配置网盘：先选预设，填地址账号密码保存"}'
    return 1
  fi
  _clj_tsv=$(cloud_propfind "$_clj_rel" 2>"$CLOUD_TMP/err.$$")
  _clj_rc=$?
  if [ "$_clj_rc" -ne 0 ]; then
    _clj_err=$(sed -n 's/^CLOUD_ERR=//p' "$CLOUD_TMP/err.$$" | head -1)
    rm -f "$CLOUD_TMP/err.$$"
    printf '{"ok":false,"error":"%s"}' "$(printf '%s' "${_clj_err:-列目录失败}" | jesc)"
    return 1
  fi
  rm -f "$CLOUD_TMP/err.$$"
  _clj_parent=""
  case "$_clj_rel" in */*) _clj_parent="${_clj_rel%/*}" ;; esac
  printf '{"ok":true,"data":{"path":"%s","parent":"%s","items":[' \
    "$(printf '%s' "$_clj_rel" | jesc)" "$(printf '%s' "$_clj_parent" | jesc)"
  _clj_first=1
  printf '%s\n' "$_clj_tsv" | sort -t "$(printf '\t')" -k1,1 -k3,3 | \
  while IFS="$(printf '\t')" read -r _t _p _n _s; do
    [ -z "$_p" ] && continue
    [ "$_clj_first" = "1" ] || printf ','
    _clj_first=0
    _clj_audio=false; _clj_loss=false
    if [ "$_t" = "file" ] && cloud_is_audio "$_n"; then
      _clj_audio=true
      [ "$(cloud_lossless "$_n")" = "1" ] && _clj_loss=true
    fi
    _clj_fav=false
    grep -q "^$(printf '%s' "$_p" | sed 's/[][\.*^$/]/\\&/g')$(printf '\t')" "$CLOUD_FAV" 2>/dev/null && _clj_fav=true
    printf '{"type":"%s","path":"%s","name":"%s","size":%s,"audio":%s,"lossless":%s,"fav":%s}' \
      "$_t" "$(printf '%s' "$_p" | jesc)" "$(printf '%s' "$_n" | jesc)" \
      "${_s:-0}" "$_clj_audio" "$_clj_loss" "$_clj_fav"
  done
  printf ']}}'
  return 0
}

# recursive scan (BFS, depth<=4, dirs<=200) -> index TSV path name size
cloud_scan() {
  cloud_configured || { printf '{"ok":false,"error":"还没配置网盘"}'; return 1; }
  cloud_ensure
  _csc_queue="$CLOUD_TMP/scan_queue.$$"
  _csc_out="$CLOUD_INDEX.tmp.$$"
  printf '\n' > "$_csc_queue"
  : > "$_csc_out"
  _csc_dirs=0; _csc_files=0; _csc_errors=0; _csc_first_err=""
  _csc_old=0; [ -f "$CLOUD_INDEX" ] && _csc_old=$(wc -l < "$CLOUD_INDEX" 2>/dev/null | tr -d ' ')
  case "$_csc_old" in ''|*[!0-9]*) _csc_old=0 ;; esac
  while [ -s "$_csc_queue" ] && [ "$_csc_dirs" -lt 200 ]; do
    _csc_dir=$(head -1 "$_csc_queue")
    tail -n +2 "$_csc_queue" > "$_csc_queue.tmp" 2>/dev/null && mv -f "$_csc_queue.tmp" "$_csc_queue"
    _csc_dirs=$((_csc_dirs + 1))
    _csc_depth=$(printf '%s' "$_csc_dir" | awk -F/ '{print NF}')
    [ -z "$_csc_dir" ] && _csc_depth=0
    _csc_tsv=$(cloud_propfind "$_csc_dir" 2>"$CLOUD_TMP/scan_err.$$")
    if [ $? -ne 0 ]; then
      # 401/403/etc must not silently clear the index (old code
      # swallowed the error and overwrote the index with empty)
      _csc_errors=$((_csc_errors + 1))
      if [ -z "$_csc_first_err" ]; then
        _csc_first_err=$(sed -n 's/^CLOUD_ERR=//p' "$CLOUD_TMP/scan_err.$$" 2>/dev/null | head -1)
        [ -z "$_csc_first_err" ] && _csc_first_err="目录 ${_csc_dir:-/} 读取失败"
      fi
      continue
    fi
    printf '%s\n' "$_csc_tsv" | while IFS="$(printf '\t')" read -r _t _p _n _s; do
      [ -z "$_p" ] && continue
      if [ "$_t" = "dir" ]; then
        if [ "$_csc_depth" -lt 4 ]; then printf '%s\n' "$_p" >> "$_csc_queue"
        else : > "$_csc_queue.deep"; fi
      elif cloud_is_audio "$_n"; then
        printf '%s\t%s\t%s\n' "$_p" "$_n" "${_s:-0}" >> "$_csc_out"
      fi
    done
  done
  _csc_trunc=false
  { [ -s "$_csc_queue" ] || [ -f "$_csc_queue.deep" ]; } && _csc_trunc=true
  rm -f "$_csc_queue" "$_csc_queue.tmp" "$_csc_queue.deep" "$CLOUD_TMP/scan_err.$$" 2>/dev/null
  if [ "$_csc_errors" -gt 0 ]; then
    rm -f "$_csc_out" 2>/dev/null
    printf '{"ok":false,"error":"扫描失败（%s 个目录读取失败）：%s。索引未覆盖，保留旧索引 %s 首","data":{"errors":%s,"dirs":%s,"index_count":%s}}' \
      "$_csc_errors" "$(printf '%s' "$_csc_first_err" | jesc)" "$_csc_old" \
      "$_csc_errors" "$_csc_dirs" "$_csc_old"
    return 1
  fi
  _csc_files=$(wc -l < "$_csc_out" 2>/dev/null | tr -d ' ')
  case "$_csc_files" in ''|*[!0-9]*) _csc_files=0 ;; esac
  mv -f "$_csc_out" "$CLOUD_INDEX" 2>/dev/null || {
    rm -f "$_csc_out"; printf '{"ok":false,"error":"保存索引失败"}'; return 1; }
  _csc_msg="扫描完成：$_csc_files 个音频文件（$_csc_dirs 个目录）"
  [ "$_csc_trunc" = "true" ] && _csc_msg="$_csc_msg。注意：目录超过 200 个或深度超过 4 层，索引不完整——请把音乐根目录设到更具体的子文件夹再扫描"
  printf '{"ok":true,"message":"%s","data":{"count":%s,"dirs":%s,"truncated":%s}}' \
    "$(printf '%s' "$_csc_msg" | jesc)" "$_csc_files" "$_csc_dirs" "$_csc_trunc"
  return 0
}

cloud_search_json() { # <keyword>
  _csq_q=$(printf '%s' "$1" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  cloud_ensure
  if [ ! -s "$CLOUD_INDEX" ]; then
    _csq_r=$(cloud_scan 2>/dev/null)
    case "$_csq_r" in *'"ok":true'*) ;; *)
      [ -z "$_csq_r" ] && _csq_r='{"ok":false,"error":"扫描失败（还没配置网盘或索引为空）"}'
      printf '%s' "$_csq_r"; return 1 ;; esac
  fi
  _csq_ql=$(printf '%s' "$_csq_q" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
  printf '{"ok":true,"data":{"q":"%s","items":[' "$(printf '%s' "$_csq_q" | jesc)"
  _csq_first=1; _csq_n=0
  while IFS="$(printf '\t')" read -r _p _n _s; do
    [ -z "$_p" ] && continue
    if [ -n "$_csq_ql" ]; then
      _csq_nl=$(printf '%s' "$_n $_p" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
      case "$_csq_nl" in *"$_csq_ql"*) ;; *) continue ;; esac
    fi
    [ "$_csq_n" -ge 200 ] && break
    _csq_n=$((_csq_n + 1))
    [ "$_csq_first" = "1" ] || printf ','
    _csq_first=0
    _csq_loss=false; [ "$(cloud_lossless "$_n")" = "1" ] && _csq_loss=true
    _csq_fav=false
    grep -q "^$(printf '%s' "$_p" | sed 's/[][\.*^$/]/\\&/g')$(printf '\t')" "$CLOUD_FAV" 2>/dev/null && _csq_fav=true
    printf '{"type":"file","path":"%s","name":"%s","size":%s,"audio":true,"lossless":%s,"fav":%s}' \
      "$(printf '%s' "$_p" | jesc)" "$(printf '%s' "$_n" | jesc)" "${_s:-0}" "$_csq_loss" "$_csq_fav"
  done < "$CLOUD_INDEX"
  printf '],"count":%s}}' "$_csq_n"
  return 0
}

cloud_fav_toggle() { # <path> <name> <size>
  cloud_ensure
  _cft_p=$(printf '%s' "$1" | tr -d '\r\n\t')
  _cft_n=$(printf '%s' "$2" | tr -d '\r\n\t')
  _cft_s=$(printf '%s' "$3" | tr -d '\r\n '); case "$_cft_s" in ''|*[!0-9]*) _cft_s=0 ;; esac
  [ -z "$_cft_p" ] && { printf '{"ok":false,"error":"缺少 path"}'; return 1; }
  [ -z "$_cft_n" ] && _cft_n=$(basename "$_cft_p")
  if grep -q "^$(printf '%s' "$_cft_p" | sed 's/[][\.*^$/]/\\&/g')$(printf '\t')" "$CLOUD_FAV" 2>/dev/null; then
    awk -F'\t' -v p="$_cft_p" '$1 != p' "$CLOUD_FAV" > "$CLOUD_FAV.tmp.$$" \
      && mv -f "$CLOUD_FAV.tmp.$$" "$CLOUD_FAV"
    printf '{"ok":true,"message":"已取消收藏：%s","data":{"fav":false}}' "$(printf '%s' "$_cft_n" | jesc)"
  else
    printf '%s\t%s\t%s\n' "$_cft_p" "$_cft_n" "$_cft_s" >> "$CLOUD_FAV"
    printf '{"ok":true,"message":"已收藏：%s","data":{"fav":true}}' "$(printf '%s' "$_cft_n" | jesc)"
  fi
  return 0
}

cloud_tsv_json() { # <file> -> items array json
  printf '['
  _ctj_first=1
  if [ -f "$1" ]; then
    while IFS="$(printf '\t')" read -r _p _n _s; do
      [ -z "$_p" ] && continue
      [ "$_ctj_first" = "1" ] || printf ','
      _ctj_first=0
      _ctj_loss=false; [ "$(cloud_lossless "$_n")" = "1" ] && _ctj_loss=true
      printf '{"type":"file","path":"%s","name":"%s","size":%s,"audio":true,"lossless":%s}' \
        "$(printf '%s' "$_p" | jesc)" "$(printf '%s' "$_n" | jesc)" "${_s:-0}" "$_ctj_loss"
    done < "$1"
  fi
  printf ']'
}

cloud_queue_action() { # <action> <path> <name> <size>
  cloud_ensure
  case "$1" in
    add)
      _cqa_p=$(printf '%s' "$2" | tr -d '\r\n\t')
      _cqa_n=$(printf '%s' "$3" | tr -d '\r\n\t')
      _cqa_s=$(printf '%s' "$4" | tr -d '\r\n '); case "$_cqa_s" in ''|*[!0-9]*) _cqa_s=0 ;; esac
      [ -z "$_cqa_p" ] && { printf '{"ok":false,"error":"缺少 path"}'; return 1; }
      [ -z "$_cqa_n" ] && _cqa_n=$(basename "$_cqa_p")
      printf '%s\t%s\t%s\n' "$_cqa_p" "$_cqa_n" "$_cqa_s" >> "$CLOUD_QUEUE"
      _cqa_c=$(wc -l < "$CLOUD_QUEUE" | tr -d ' ')
      printf '{"ok":true,"message":"已加入播放列表（共 %s 首）：%s","data":{"count":%s}}' \
        "$_cqa_c" "$(printf '%s' "$_cqa_n" | jesc)" "$_cqa_c"
      ;;
    clear)
      : > "$CLOUD_QUEUE"; rm -f "$CLOUD_QIDX" 2>/dev/null
      printf '{"ok":true,"message":"播放列表已清空","data":{"count":0}}'
      ;;
    play)
      [ -s "$CLOUD_QUEUE" ] || { printf '{"ok":false,"error":"播放列表是空的，先把歌曲加入列表"}'; return 1; }
      printf '0\n' > "$CLOUD_QIDX"
      _cqa_line=$(head -1 "$CLOUD_QUEUE")
      _cqa_p=$(printf '%s' "$_cqa_line" | cut -f1)
      cloud_play_path "$_cqa_p" queue
      ;;
    list)
      _cqa_idx=0; [ -f "$CLOUD_QIDX" ] && _cqa_idx=$(head -1 "$CLOUD_QIDX" | tr -d ' \r\n')
      case "$_cqa_idx" in ''|*[!0-9]*) _cqa_idx=0 ;; esac
      printf '{"ok":true,"data":{"index":%s,"items":%s}}' "$_cqa_idx" "$(cloud_tsv_json "$CLOUD_QUEUE")"
      ;;
    *) printf '{"ok":false,"error":"未知队列动作: %s"}' "$(printf '%s' "$1" | jesc)"; return 1 ;;
  esac
  return 0
}

cloud_magic_ok() { # <ext> <file> -> 0 magic matches ext, 1 mismatch
  _cmo_hex=$(dd if="$2" bs=16 count=1 2>/dev/null | hexdump -v -e '1/1 "%02x"')
  [ -n "$_cmo_hex" ] || return 1
  case "$1" in
    flac) case "$_cmo_hex" in 664c6143*) return 0 ;; esac ;;
    wav|wave) case "$_cmo_hex" in 52494646????????57415645*) return 0 ;; esac ;;
    mp3) case "$_cmo_hex" in 494433*|ff[ef]*) return 0 ;; esac ;;
    ogg|opus) case "$_cmo_hex" in 4f676753*) return 0 ;; esac ;;
    dsf) case "$_cmo_hex" in 44534420*) return 0 ;; esac ;;
    dff) case "$_cmo_hex" in 46524d38*) return 0 ;; esac ;;
    m4a|alac) case "$_cmo_hex" in ????????66747970*) return 0 ;; esac ;;
    aac) case "$_cmo_hex" in 494433*|fff1*|fff9*) return 0 ;; esac ;;
    ape) case "$_cmo_hex" in 4d414320*) return 0 ;; esac ;;
    aiff|aif) case "$_cmo_hex" in 464f524d????????41494646*|464f524d????????41494643*) return 0 ;; esac ;;
    wv) case "$_cmo_hex" in 7776706b*) return 0 ;; esac ;;
    wma) case "$_cmo_hex" in 3026b275*) return 0 ;; esac ;;
    *) return 0 ;;
  esac
  return 1
}

# format probe: first 64KB, parse FLAC STREAMINFO / WAV fmt.
# Returns "codec rate bits channels http_code magic_ok" -- a 401
# error page used to parse as rate=0 and still report verified.
cloud_probe() { # <relpath>
  _cpr_p="$1"
  _cpr_ext=$(cloud_ext "$_cpr_p")
  _cpr_codec="$_cpr_ext"
  case "$_cpr_ext" in
    flac) _cpr_codec=FLAC ;; wav|wave) _cpr_codec=WAV ;;
    alac|m4a) _cpr_codec=ALAC ;; ape) _cpr_codec=APE ;;
    dsf|dff) _cpr_codec=DSD ;; mp3) _cpr_codec=MP3 ;;
    aac) _cpr_codec=AAC ;; ogg) _cpr_codec=Ogg ;; opus) _cpr_codec=Opus ;;
    aiff|aif) _cpr_codec=AIFF ;; wv) _cpr_codec=WavPack ;;
  esac
  _cpr_rate=0; _cpr_bits=0; _cpr_ch=0; _cpr_http=000; _cpr_magic=0
  _cpr_hdr="$CLOUD_TMP/probe.$$"
  cloud_ensure
  _cpr_http=$(cloud_curl -m 15 -H 'Range: bytes=0-65535' -o "$_cpr_hdr" -w '%{http_code}' "$(cloud_full_url "$_cpr_p")" 2>/dev/null)
  _cpr_rc=$?
  case "$_cpr_http" in ''|*[!0-9]*) _cpr_http=000 ;; esac
  if [ "$_cpr_rc" = "0" ] && { [ "$_cpr_http" = "200" ] || [ "$_cpr_http" = "206" ]; } && [ -s "$_cpr_hdr" ]; then
    cloud_magic_ok "$_cpr_ext" "$_cpr_hdr" && _cpr_magic=1
  fi
  if [ "$_cpr_magic" = "1" ] && [ -s "$_cpr_hdr" ]; then
    case "$_cpr_ext" in
      flac)
        # STREAMINFO at offset 8: 20-bit rate, 3-bit ch-1, 5-bit bps-1
        # (only when the fLaC magic is really there -- an ID3-tagged or
        # misnamed file must report 0, not garbage rate/bits)
        if [ "$(dd if="$_cpr_hdr" bs=4 count=1 2>/dev/null)" = "fLaC" ]; then
        set -- $(dd if="$_cpr_hdr" bs=1 skip=18 count=8 2>/dev/null | hexdump -v -e '1/1 "%u "')
        if [ "$#" -ge 8 ]; then
          _cpr_rate=$(( ($1 << 12) | ($2 << 4) | ($3 >> 4) ))
          _cpr_ch=$(( (($3 >> 1) & 7) + 1 ))
          _cpr_bits=$(( ((($3 & 1) << 4) | ($4 >> 4)) + 1 ))
        fi
        fi
        ;;
      wav|wave)
        # Walk RIFF chunks to the fmt chunk: extra chunks (LIST/fact/
        # bext) before fmt are common in hi-res WAVs, a fixed offset
        # reads garbage. Prints "rate bits channels" or nothing.
        set -- $(dd if="$_cpr_hdr" bs=1024 count=8 2>/dev/null | hexdump -v -e '1/1 "%u "' | awk '
          { for (i = 1; i <= NF; i++) b[++n] = $i }
          END {
            if (n < 44) exit
            if (!(b[1]==82 && b[2]==73 && b[3]==70 && b[4]==70)) exit
            pos = 13
            while (pos + 8 <= n) {
              sz = b[pos+4] + b[pos+5]*256 + b[pos+6]*65536 + b[pos+7]*16777216
              if (b[pos]==102 && b[pos+1]==109 && b[pos+2]==116 && b[pos+3]==32) {
                if (pos + 24 > n) exit
                ch = b[pos+10] + b[pos+11]*256
                rate = b[pos+12] + b[pos+13]*256 + b[pos+14]*65536 + b[pos+15]*16777216
                bits = b[pos+22] + b[pos+23]*256
                printf "%d %d %d", rate, bits, ch; exit
              }
              if (sz < 0) exit
              pos += 8 + sz + (sz % 2)
            }
          }')
        if [ "$#" -ge 3 ]; then _cpr_rate=$1; _cpr_bits=$2; _cpr_ch=$3; fi
        ;;
      dsf)
        # DSD64=2822400 etc: sample rate at offset 56 (u32le), ch at 52
        set -- $(dd if="$_cpr_hdr" bs=1 skip=52 count=8 2>/dev/null | hexdump -v -e '1/1 "%u "')
        if [ "$#" -ge 8 ]; then
          _cpr_ch=$(( $1 | ($2 << 8) | ($3 << 16) | ($4 << 24) ))
          _cpr_rate=$(( $5 | ($6 << 8) | ($7 << 16) | ($8 << 24) ))
          _cpr_bits=1
        fi
        ;;
    esac
  fi
  if [ "$_cpr_ext" = "m4a" ] && [ "$_cpr_magic" = "1" ]; then
    _cpr_codec=AAC
    if [ -s "$_cpr_hdr" ] && grep -q 'alac' "$_cpr_hdr" 2>/dev/null; then
      _cpr_codec=ALAC
    else
      # alac atom often sits in moov at file tail: probe last 64KB too
      _cpr_len=$(cloud_curl -m 10 -I "$(cloud_full_url "$_cpr_p")" 2>/dev/null | sed -n 's/^[Cc]ontent-[Ll]ength:[ ]*//p' | tr -d '\r' | head -1)
      case "$_cpr_len" in ''|*[!0-9]*) _cpr_len=0 ;; esac
      if [ "$_cpr_len" -gt 65536 ]; then
        cloud_curl -m 15 -H "Range: bytes=$((_cpr_len - 65536))-" -o "$_cpr_hdr.tail" "$(cloud_full_url "$_cpr_p")" >/dev/null 2>&1
        grep -q 'alac' "$_cpr_hdr.tail" 2>/dev/null && _cpr_codec=ALAC
        rm -f "$_cpr_hdr.tail" 2>/dev/null
      fi
    fi
  fi
  rm -f "$_cpr_hdr" 2>/dev/null
  # sanity: never report implausible rate/bits/channels as fact
  case "$_cpr_rate" in ''|*[!0-9]*) _cpr_rate=0 ;; esac
  _cpr_maxrate=1536000; [ "$_cpr_codec" = "DSD" ] && _cpr_maxrate=22579200
  [ "$_cpr_rate" -gt "$_cpr_maxrate" ] && _cpr_rate=0
  case "$_cpr_bits" in ''|*[!0-9]*) _cpr_bits=0 ;; esac
  [ "$_cpr_bits" -gt 32 ] && _cpr_bits=0
  case "$_cpr_ch" in ''|*[!0-9]*) _cpr_ch=0 ;; esac
  [ "$_cpr_ch" -gt 8 ] && _cpr_ch=0
  printf '%s %s %s %s %s %s' "$_cpr_codec" "$_cpr_rate" "$_cpr_bits" "$_cpr_ch" "$_cpr_http" "$_cpr_magic"
}

cloud_proxy_ensure() {
  cloud_ensure
  cat > "$CLOUD_TMP/www/cgi-bin/stream" <<'CLOUD_CGI_EOF'
#!/bin/sh
# LX06 cloud music loopback proxy: adds WebDAV auth upstream.
# Token + target in /tmp/cloudmusic/current.conf (written by cloud_play_path)
CONF=/tmp/cloudmusic/current.conf
tok=$(printf '%s' "$QUERY_STRING" | sed -n 's/.*t=\([A-Za-z0-9]*\).*/\1/p')
want=$(sed -n 's/^token=//p' "$CONF" 2>/dev/null | head -1)
if [ -z "$want" ] || [ "$tok" != "$want" ]; then
  printf 'Status: 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nforbidden'
  exit 0
fi
url=$(sed -n 's/^url=//p' "$CONF" | head -1)
user=$(sed -n 's/^user=//p' "$CONF" | head -1)
pass=$(sed -n 's/^pass=//p' "$CONF" | head -1)
ext=$(sed -n 's/^ext=//p' "$CONF" | head -1)
codec=$(sed -n 's/^codec=//p' "$CONF" | head -1)
bufkb=$(sed -n 's/^buffer_kb=//p' "$CONF" | head -1)
case "$bufkb" in ''|*[!0-9]*) bufkb=2048 ;; esac
case "$ext" in
  flac) ct=audio/flac ;; wav|wave) ct=audio/wav ;; mp3) ct=audio/mpeg ;;
  m4a|alac) ct=audio/mp4 ;; aac) ct=audio/aac ;; ogg|opus) ct=audio/ogg ;;
  *) ct=application/octet-stream ;;
esac
decode=0
decode_bin=/usr/bin/clouddecode
[ -x /data/webui/clouddecode ] && decode_bin=/data/webui/clouddecode
# Decode by probed codec, not extension: an AAC .m4a must pass through
# to the stock player (clouddecode rejects AAC), an ALAC .m4a must
# decode; AIFF PCM is supported by clouddecode but not the player.
case "$codec" in ALAC|APE|DSD|AIFF) [ -x "$decode_bin" ] && decode=1 ;; esac
case "$ext" in alac|ape|dsf|dff|aiff|aif) [ -x "$decode_bin" ] && decode=1 ;; esac
if [ "$decode" = "1" ]; then ct=audio/wav; fi
printf 'Content-Type: %s\r\n' "$ct"
printf 'Cache-Control: no-store\r\n\r\n'
# credentials via -K config file (600), never argv; --fail so a
# 401/404 error page is not streamed to the player as audio
cfg=""
if [ -n "$user" ]; then
  cfg=$(mktemp /tmp/cloud_stream.XXXXXX 2>/dev/null)
  if [ -n "$cfg" ]; then
    chmod 600 "$cfg" 2>/dev/null
    eu=$(printf '%s' "$user" | sed 's/\\/\\\\/g; s/"/\\"/g')
    ep=$(printf '%s' "$pass" | sed 's/\\/\\\\/g; s/"/\\"/g')
    printf 'user = "%s:%s"\n' "$eu" "$ep" > "$cfg" 2>/dev/null
  fi
fi
# batch output in buffer_kb chunks: smooths network jitter for mediaplayer
if [ "$decode" = "1" ]; then
  if [ -n "$cfg" ]; then
    curl -fsS --proto =http,https --connect-timeout 8 -K "$cfg" "$url" 2>/dev/null | "$decode_bin" 2>/dev/null | dd bs="${bufkb}k" 2>/dev/null
  else
    curl -fsS --proto =http,https --connect-timeout 8 "$url" 2>/dev/null | "$decode_bin" 2>/dev/null | dd bs="${bufkb}k" 2>/dev/null
  fi
else
  if [ -n "$cfg" ]; then
    curl -fsS --proto =http,https --connect-timeout 8 -K "$cfg" "$url" 2>/dev/null | dd bs="${bufkb}k" 2>/dev/null
  else
    curl -fsS --proto =http,https --connect-timeout 8 "$url" 2>/dev/null | dd bs="${bufkb}k" 2>/dev/null
  fi
fi
[ -n "$cfg" ] && rm -f "$cfg" 2>/dev/null
CLOUD_CGI_EOF
  chmod +x "$CLOUD_TMP/www/cgi-bin/stream" 2>/dev/null
  if pgrep -f "httpd -p 127.0.0.1:$CLOUD_PROXY_PORT " >/dev/null 2>&1; then
    return 0
  fi
  [ -x "$MUSIC_HTTP_BIN" ] || return 1
  ( "$MUSIC_HTTP_BIN" httpd -p "127.0.0.1:$CLOUD_PROXY_PORT" -h "$CLOUD_TMP/www" </dev/null >/dev/null 2>&1 & ) 2>/dev/null
  sleep 1
  pgrep -f "httpd -p 127.0.0.1:$CLOUD_PROXY_PORT " >/dev/null 2>&1
}

# cloud_play_path <relpath> [queue]
cloud_play_path() {
  _cpp_p=$(printf '%s' "$1" | tr -d '\r\n\t')
  _cpp_mode="${2:-single}"
  [ -z "$_cpp_p" ] && { printf '{"ok":false,"error":"缺少 path"}'; return 1; }
  cloud_configured || { printf '{"ok":false,"error":"还没配置网盘：先在网盘音乐页选预设填账号保存"}'; return 1; }
  _cpp_name=$(basename "$_cpp_p")
  _cpp_ext=$(cloud_ext "$_cpp_name")
  case "$_cpp_ext" in
    wv)
      printf '{"ok":false,"error":"WavPack (.wv) 暂不支持本地解码：请先转成 FLAC 再放网盘（FLAC/WAV/ALAC/APE/DSD/AIFF 可直接无损播放）"}'
      return 1 ;;
    alac|ape|dsf|dff|aiff|aif)
      if [ ! -x "$CLOUD_DECODE" ]; then
        printf '{"ok":false,"error":"%s 需要本地解码器 clouddecode（当前未安装）：FLAC/WAV 可直接无损播放；ALAC/APE/DSD 请先转 FLAC（v6.7 起解码器已固化 /usr/bin/clouddecode）"}' \
          "$(printf '%s' "$_cpp_ext" | tr 'abcdefghijklmnopqrstuvwxyz' 'ABCDEFGHIJKLMNOPQRSTUVWXYZ')"
        return 1
      fi
      ;;
  esac
  cloud_proxy_ensure || { printf '{"ok":false,"error":"本地代理启动失败"}'; return 1; }
  _cpp_probe=$(cloud_probe "$_cpp_p")
  _cpp_codec=$(printf '%s' "$_cpp_probe" | cut -d' ' -f1)
  _cpp_rate=$(printf '%s' "$_cpp_probe" | cut -d' ' -f2)
  _cpp_bits=$(printf '%s' "$_cpp_probe" | cut -d' ' -f3)
  _cpp_ch=$(printf '%s' "$_cpp_probe" | cut -d' ' -f4)
  _cpp_http=$(printf '%s' "$_cpp_probe" | cut -d' ' -f5)
  _cpp_magic=$(printf '%s' "$_cpp_probe" | cut -d' ' -f6)
  case "$_cpp_rate" in ''|*[!0-9]*) _cpp_rate=0 ;; esac
  case "$_cpp_bits" in ''|*[!0-9]*) _cpp_bits=0 ;; esac
  case "$_cpp_ch" in ''|*[!0-9]*) _cpp_ch=0 ;; esac
  if [ "$_cpp_http" != "200" ] && [ "$_cpp_http" != "206" ]; then
    cloud_err_explain "$(cloud_conf_get preset)" http "${_cpp_http:-000}"
    printf '{"ok":false,"error":"播放失败：%s。%s（HTTP %s）"}' \
      "$(printf '%s' "$CLOUD_E_TITLE" | jesc)" "$(printf '%s' "$CLOUD_E_HINT" | jesc)" "${_cpp_http:-000}"
    return 1
  fi
  if [ "$_cpp_magic" != "1" ]; then
    printf '{"ok":false,"error":"播放失败：文件头与扩展名 .%s 不匹配（可能不是音频文件或已损坏）：%s"}' \
      "$_cpp_ext" "$(printf '%s' "$_cpp_name" | jesc)"
    return 1
  fi
  case "$_cpp_ext" in
    flac|wav|wave|dsf)
      if [ "$_cpp_rate" = "0" ]; then
        printf '{"ok":false,"error":"播放失败：无法解析 %s 采样率（文件头损坏或截断）：%s"}' \
          "$_cpp_codec" "$(printf '%s' "$_cpp_name" | jesc)"
        return 1
      fi ;;
  esac
  case "$_cpp_codec" in
    ALAC|APE|DSD|AIFF)
      if [ ! -x "$CLOUD_DECODE" ]; then
        printf '{"ok":false,"error":"%s 需要本地解码器 clouddecode（当前未安装）：FLAC/WAV 可直接无损播放；ALAC/APE/DSD 请先转 FLAC（v6.7 起解码器已固化 /usr/bin/clouddecode）"}' "$_cpp_codec"
        return 1
      fi
      ;;
  esac
  _cpp_tok=$(head -c 16 /dev/urandom 2>/dev/null | hexdump -v -e '1/1 "%02x"')
  [ -z "$_cpp_tok" ] && _cpp_tok="$(date +%s)$$"
  _cpp_buf=$(cloud_conf_get buffer_kb); [ -z "$_cpp_buf" ] && _cpp_buf=2048
  {
    printf 'token=%s\n' "$_cpp_tok"
    printf 'url=%s\n' "$(cloud_full_url "$_cpp_p")"
    printf 'user=%s\n' "$(cloud_conf_get user)"
    printf 'pass=%s\n' "$(cloud_conf_get pass)"
    printf 'ext=%s\n' "$_cpp_ext"
    printf 'buffer_kb=%s\n' "$_cpp_buf"
    printf 'path=%s\n' "$_cpp_p"
    printf 'name=%s\n' "$_cpp_name"
    printf 'codec=%s\n' "$_cpp_codec"
    printf 'rate=%s\n' "$_cpp_rate"
    printf 'bits=%s\n' "$_cpp_bits"
    printf 'channels=%s\n' "$_cpp_ch"
    printf 'started=%s\n' "$(date +%s 2>/dev/null)"
  } > "$CLOUD_TMP/current.conf.tmp.$$" 2>/dev/null \
    && chmod 600 "$CLOUD_TMP/current.conf.tmp.$$" 2>/dev/null \
    && mv -f "$CLOUD_TMP/current.conf.tmp.$$" "$CLOUD_TMP/current.conf" 2>/dev/null
  _cpp_url="http://127.0.0.1:$CLOUD_PROXY_PORT/cgi-bin/stream?t=$_cpp_tok"
  _cpp_res=$(music_play_url "$_cpp_url" "$_cpp_name" 2>/dev/null)
  case "$_cpp_res" in
    *'"ok":true'*) ;;
    *) [ -z "$_cpp_res" ] && _cpp_res='{"ok":false,"error":"播放失败"}'
       printf '%s' "$_cpp_res"; return 1 ;;
  esac
  # verify playback actually started: status=1 AND position/duration
  # prove it (status alone could be the previous track)
  _cpp_verified=false; _cpp_try=0; _cpp_pos=0; _cpp_dur=0; _cpp_pos0=""
  while [ "$_cpp_try" -lt 12 ]; do
    sleep 0.5 2>/dev/null || sleep 1
    _cpp_flat=$(music_player_flat)
    _cpp_st=$(music_flat_field "$_cpp_flat" status)
    _cpp_pos=$(music_flat_field "$_cpp_flat" position); case "$_cpp_pos" in ''|*[!0-9-]*) _cpp_pos=0 ;; esac
    _cpp_dur=$(music_flat_field "$_cpp_flat" duration); case "$_cpp_dur" in ''|*[!0-9-]*) _cpp_dur=0 ;; esac
    if [ "$_cpp_st" = "1" ]; then
      if [ "$_cpp_dur" -gt 0 ] || [ "$_cpp_pos" -gt 0 ]; then _cpp_verified=true; break; fi
      if [ -n "$_cpp_pos0" ] && [ "$_cpp_pos" -gt "$_cpp_pos0" ]; then _cpp_verified=true; break; fi
      [ -z "$_cpp_pos0" ] && _cpp_pos0="$_cpp_pos"
    fi
    _cpp_try=$((_cpp_try + 1))
  done
  if [ "$_cpp_verified" != "true" ]; then
    case "$_cpp_ext" in
      alac|ape|dsf|dff|m4a)
        if [ ! -x "$CLOUD_DECODE" ]; then
          printf '{"ok":false,"error":"%s 播放未启动：原厂播放器不支持该格式且本地解码器 clouddecode 未安装（FLAC/WAV 可直接无损播放）"}' "$_cpp_codec"
          return 1
        fi
        ;;
    esac
    printf '{"ok":false,"error":"播放未启动（缓冲超时或格式不支持）：%s，请检查网络或换 FLAC/WAV"}' "$(printf '%s' "$_cpp_name" | jesc)"
    return 1
  fi
  if [ "$_cpp_mode" = "queue" ]; then
    cloud_queue_daemon_start
  fi
  _cpp_loss=false; [ "$(cloud_lossless "$_cpp_name")" = "1" ] && _cpp_loss=true
  [ "$_cpp_codec" = "ALAC" ] && _cpp_loss=true
  _cpp_fmt="$_cpp_codec"
  [ "$_cpp_rate" -gt 0 ] && _cpp_fmt="$_cpp_fmt ${_cpp_rate}Hz"
  [ "$_cpp_bits" -gt 0 ] && _cpp_fmt="$_cpp_fmt ${_cpp_bits}bit"
  printf '{"ok":true,"message":"正在播放网盘音乐：%s（%s）","data":{"name":"%s","path":"%s","codec":"%s","rate":%s,"bits":%s,"channels":%s,"lossless":%s,"verified":%s,"position_ms":%s,"duration_ms":%s,"buffer_kb":%s}}' \
    "$(printf '%s' "$_cpp_name" | jesc)" "$_cpp_fmt" \
    "$(printf '%s' "$_cpp_name" | jesc)" "$(printf '%s' "$_cpp_p" | jesc)" \
    "$_cpp_codec" "$_cpp_rate" "$_cpp_bits" "$_cpp_ch" \
    "$_cpp_loss" "$_cpp_verified" "$_cpp_pos" "$_cpp_dur" "$_cpp_buf"
  return 0
}

cloud_queue_daemon_start() {
  cloud_ensure
  if [ -f "$CLOUD_TMP/queue_daemon.pid" ]; then
    _cqd_old=$(cat "$CLOUD_TMP/queue_daemon.pid" 2>/dev/null)
    case "$_cqd_old" in ''|*[!0-9]*) ;; *)
      kill "$_cqd_old" 2>/dev/null ;; esac
  fi
  (
    echo $$ > "$CLOUD_TMP/queue_daemon.pid"
    _qd_seen_play=0
    while :; do
      sleep 3
      _qd_st=$(timeout -s KILL -t 2 ubus call mediaplayer player_get_play_status 2>/dev/null | tr -d '\\')
      _qd_status=$(printf '%s' "$_qd_st" | sed -n 's/.*"status":[ ]*\([-0-9]*\).*/\1/p')
      _qd_pos=$(printf '%s' "$_qd_st" | sed -n 's/.*"position":[ ]*\([-0-9]*\).*/\1/p')
      _qd_dur=$(printf '%s' "$_qd_st" | sed -n 's/.*"duration":[ ]*\([-0-9]*\).*/\1/p')
      if [ "$_qd_status" = "1" ]; then _qd_seen_play=1; continue; fi
      # finished: was playing, now stopped/paused at end
      if [ "$_qd_seen_play" = "1" ]; then
        case "$_qd_dur" in ''|*[!0-9]*) _qd_dur=0 ;; esac
        case "$_qd_pos" in ''|*[!0-9]*) _qd_pos=0 ;; esac
        if [ "$_qd_dur" -gt 0 ] && [ "$_qd_pos" -lt $((_qd_dur - 3000)) ] && [ "$_qd_status" = "2" ]; then
          continue  # user paused mid-track (status 2=paused): wait
        fi
        _qd_idx=0; [ -f "$CLOUD_QIDX" ] && _qd_idx=$(head -1 "$CLOUD_QIDX" | tr -d ' \r\n')
        case "$_qd_idx" in ''|*[!0-9]*) _qd_idx=0 ;; esac
        _qd_idx=$((_qd_idx + 1))
        _qd_total=$(wc -l < "$CLOUD_QUEUE" 2>/dev/null | tr -d ' ')
        if [ "$_qd_idx" -ge "${_qd_total:-0}" ]; then
          rm -f "$CLOUD_TMP/queue_daemon.pid" 2>/dev/null
          exit 0
        fi
        printf '%s\n' "$_qd_idx" > "$CLOUD_QIDX"
        _qd_line=$(sed -n "$((_qd_idx + 1))p" "$CLOUD_QUEUE")
        _qd_p=$(printf '%s' "$_qd_line" | cut -f1)
        [ -n "$_qd_p" ] && cloud_play_path "$_qd_p" queue >/dev/null 2>&1
        _qd_seen_play=0
      fi
    done
  ) </dev/null >/dev/null 2>&1 &
}

cloud_now_json() {
  cloud_ensure
  _cn_name=""; _cn_codec=""; _cn_rate=0; _cn_bits=0; _cn_ch=0; _cn_path=""
  if [ -f "$CLOUD_TMP/current.conf" ]; then
    _cn_name=$(sed -n 's/^name=//p' "$CLOUD_TMP/current.conf" | head -1)
    _cn_path=$(sed -n 's/^path=//p' "$CLOUD_TMP/current.conf" | head -1)
    _cn_codec=$(sed -n 's/^codec=//p' "$CLOUD_TMP/current.conf" | head -1)
    _cn_rate=$(sed -n 's/^rate=//p' "$CLOUD_TMP/current.conf" | head -1)
    _cn_bits=$(sed -n 's/^bits=//p' "$CLOUD_TMP/current.conf" | head -1)
    _cn_ch=$(sed -n 's/^channels=//p' "$CLOUD_TMP/current.conf" | head -1)
  fi
  case "$_cn_rate" in ''|*[!0-9]*) _cn_rate=0 ;; esac
  case "$_cn_bits" in ''|*[!0-9]*) _cn_bits=0 ;; esac
  case "$_cn_ch" in ''|*[!0-9]*) _cn_ch=0 ;; esac
  _cn_st=$(timeout -s KILL -t 2 ubus call mediaplayer player_get_play_status 2>/dev/null | tr -d '\\')
  _cn_status=$(printf '%s' "$_cn_st" | sed -n 's/.*"status":[ ]*\([-0-9]*\).*/\1/p')
  _cn_pos=$(printf '%s' "$_cn_st" | sed -n 's/.*"position":[ ]*\([-0-9]*\).*/\1/p')
  _cn_dur=$(printf '%s' "$_cn_st" | sed -n 's/.*"duration":[ ]*\([-0-9]*\).*/\1/p')
  case "$_cn_status" in ''|*[!0-9-]*) _cn_status=-1 ;; esac
  case "$_cn_pos" in ''|*[!0-9]*) _cn_pos=0 ;; esac
  case "$_cn_dur" in ''|*[!0-9]*) _cn_dur=0 ;; esac
  _cn_cpu=$(awk '{print $1}' /proc/loadavg 2>/dev/null)
  _cn_loss=false; [ -n "$_cn_name" ] && [ "$(cloud_lossless "$_cn_name")" = "1" ] && _cn_loss=true
  [ "$_cn_codec" = "ALAC" ] && _cn_loss=true
  printf '{"ok":true,"data":{"name":"%s","path":"%s","codec":"%s","rate":%s,"bits":%s,"channels":%s,"lossless":%s,"status":%s,"position_ms":%s,"duration_ms":%s,"load1":"%s","output":"PCM 48kHz S16 dmix（TAS5805 链路，源采样率由播放器重采样）"}}' \
    "$(printf '%s' "$_cn_name" | jesc)" "$(printf '%s' "$_cn_path" | jesc)" \
    "$(printf '%s' "$_cn_codec" | jesc)" "$_cn_rate" "$_cn_bits" "$_cn_ch" \
    "$_cn_loss" "$_cn_status" "$_cn_pos" "$_cn_dur" "$_cn_cpu"
}

# voice: 播放网盘音乐 X / 网盘点播 X / 播放无损 X
cloud_voice_try() { # <text> -> JSON handled true/false
  _cvt=$(printf '%s' "$1" | tr '\r\n' '  ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  _cvt_q=""
  case "$_cvt" in
    *播放网盘音乐*) _cvt_q="${_cvt#*播放网盘音乐}" ;;
    *网盘点播*) _cvt_q="${_cvt#*网盘点播}" ;;
    *播放无损音乐*) _cvt_q="${_cvt#*播放无损音乐}" ;;
    *播放无损*) _cvt_q="${_cvt#*播放无损}" ;;
    *网盘音乐*) _cvt_q="${_cvt#*网盘音乐}" ;;
    *) printf '{"ok":true,"handled":false}'; return 0 ;;
  esac
  _cvt_q=$(printf '%s' "$_cvt_q" | sed 's/^[：:，,、 ]*//; s/[。！!？?，, ]*$//')
  if ! cloud_configured; then
    _cvt_e="网盘音乐还没配置，请先在 Web 网盘音乐页填 WebDAV 账号"
    printf '{"ok":false,"handled":true,"action":"cloudmusic","error":"%s"}' "$(printf '%s' "$_cvt_e" | jesc)"
    music_say "$_cvt_e"
    return 1
  fi
  # favorites first, then index search
  _cvt_hit=""
  if [ -s "$CLOUD_FAV" ]; then
    if [ -z "$_cvt_q" ]; then
      _cvt_hit=$(head -1 "$CLOUD_FAV" | cut -f1)
    else
      _cvt_hit=$(awk -F'\t' -v q="$_cvt_q" 'index(tolower($2), tolower(q)) {print $1; exit}' "$CLOUD_FAV")
    fi
  fi
  if [ -z "$_cvt_hit" ]; then
    _cvt_s=$(cloud_search_json "$_cvt_q" 2>/dev/null)
    _cvt_hit=$(printf '%s' "$_cvt_s" | sed -n 's/.*"path":"\([^"]*\)".*/\1/p' | head -1)
  fi
  if [ -z "$_cvt_hit" ]; then
    _cvt_e="网盘里没有找到${_cvt_q:+“$_cvt_q”}，请先在 Web 网盘音乐页扫描曲库"
    printf '{"ok":false,"handled":true,"action":"cloudmusic","error":"%s"}' "$(printf '%s' "$_cvt_e" | jesc)"
    music_say "$_cvt_e"
    return 1
  fi
  cloud_play_path "$_cvt_hit"
}
