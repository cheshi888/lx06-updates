#!/bin/sh

JQ="${AI_JQ:-/usr/libexec/webui/jq}"
if [ -z "${AI_JQ:-}" ]; then
  LD_LIBRARY_PATH="/usr/libexec/webui:/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export LD_LIBRARY_PATH
fi
UBUS_BIN="${AI_UBUS:-ubus}"
AMIXER_BIN="${AI_AMIXER:-amixer}"
CURL_BIN="${AI_CURL:-curl}"
ARBITER_BIN="${AI_ARBITER:-/usr/bin/audio_arbiter}"
DATA_ROOT="${WEBUI_DATA:-/data/webui}"
AI_DIR="$DATA_ROOT/ai"
AG_DIR="$AI_DIR/agents"
AI_TOOLS_LIB="${AI_TOOLS_LIB:-/usr/libexec/webui/tools_lib.sh}"

DEFAULT_PROMPT='你是小爱智能音箱里的语音助手。回答要简洁、口语化、直接说结论，一般不超过 100 字，适合朗读；不要使用 Markdown 列表或代码块。'

jesc() {
  LC_ALL=C awk '
    BEGIN { ORS = ""; first = 1
      for (i = 1; i < 32; i++) ctl[sprintf("%c", i)] = sprintf("\\u%04x", i) }
    {
      if (!first) printf "\\n"
      first = 0
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (c == "\\") printf "\\\\"
        else if (c == "\"") printf "\\\""
        else if (c == "\t") printf "\\t"
        else if (c == "\r") printf "\\r"
        else if (c in ctl) printf "%s", ctl[c]
        else printf "%s", c
      }
    }
  '
}

err_json() {
  printf '{"ok":false,"error":"%s"}\n' "$(printf '%s' "$1" | jesc)"
}

norm01() {
  case "$1" in 1|on|true|yes|TRUE|ON) echo 1 ;; *) echo 0 ;; esac
}

oneline() {
  printf '%s' "$1" | tr '\r\n' '  '
}

num_or() { # $1 value, $2 default, $3 min, $4 max
  case "$1" in ''|*[!0-9]*) echo "$2"; return ;; esac
  [ "${#1}" -gt 9 ] && { echo "$4"; return; }
  _v=$(( $1 + 0 ))
  [ "$_v" -lt "$3" ] && _v="$3"
  [ "$_v" -gt "$4" ] && _v="$4"
  echo "$_v"
}

now_ms() {
  awk '{ printf "%d", $1 * 1000 }' /proc/uptime 2>/dev/null
}

ensure_ai_dirs() {
  [ "${AI_ENSURE_DONE:-0}" = "1" ] && return 0
  mkdir -p "$AG_DIR" 2>/dev/null
  chmod 700 "$AI_DIR" "$AG_DIR" 2>/dev/null
  if [ ! -f "$AI_DIR/settings.conf" ]; then
    {
      printf '%s\n' "enabled=0"
      printf '%s\n' "mode=smart"
      printf '%s\n' "default_agent="
      printf '%s\n' "active_timeout=20"
      printf '%s\n' "tts_enabled=1"
      printf '%s\n' "tts_max_chars=220"
      printf '%s\n' "stop_words=闭嘴,别说了,停一下,别吵了,停止播报,取消播报"
      printf '%s\n' "proxy="
      printf '%s\n' "parallel_mode=1"
      printf '%s\n' "interrupt_native=1"
      printf '%s\n' "interrupt_wait=2"
      printf '%s\n' "conversation_timeout=20"
      printf '%s\n' "exit_words=退出对话,结束对话,再见,不聊了"
      printf '%s\n' "conversation_resident=0"
      printf '%s\n' "fallback_agent="
      printf '%s\n' "stream_tts=1"
      printf '%s\n' "intent_passthrough=1"
      printf '%s\n' "ducking_enabled=1"
      printf '%s\n' "ducking_level=30"
      printf '%s\n' "tools_enabled=1"
    } > "$AI_DIR/settings.conf" 2>/dev/null
  fi
  for _kv in "parallel_mode=1" "interrupt_native=1" "interrupt_wait=2" "conversation_timeout=20" "exit_words=退出对话,结束对话,再见,不聊了" "conversation_resident=0" "fallback_agent=" "stream_tts=1" "intent_passthrough=1" "ducking_enabled=1" "ducking_level=30" "tools_enabled=1"; do
    _k="${_kv%%=*}"
    if ! grep -q "^${_k}=" "$AI_DIR/settings.conf" 2>/dev/null; then
      printf '%s\n' "$_kv" >> "$AI_DIR/settings.conf" 2>/dev/null
    fi
  done
  if [ -z "$(ls "$AG_DIR"/*.conf 2>/dev/null)" ]; then
    printf '%s' "$DEFAULT_PROMPT" > "$AG_DIR/deepseek.prompt" 2>/dev/null
    printf '%s' "$DEFAULT_PROMPT" > "$AG_DIR/xiaozhi.prompt" 2>/dev/null
    agent_save "deepseek" "DeepSeek" 0 "https://api.deepseek.com/v1" "deepseek-chat" "" "0.7" "300" "大模型,deepseek,迪普西克,问一下大模型" 2>/dev/null
    agent_save "xiaozhi" "本地模型" 0 "http://192.168.1.100:11434/v1" "qwen2.5:7b" "" "0.7" "300" "本地模型,小智,问一下小智" 2>/dev/null
  fi
  AI_ENSURE_DONE=1
  return 0
}

cfg() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1
}

setting() {
  ensure_ai_dirs
  cfg "$AI_DIR/settings.conf" "$1"
}

agent_save() {
  _id="$1"
  case "$_id" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  mkdir -p "$AG_DIR" 2>/dev/null || return 1
  _f="$AG_DIR/$_id.conf"
  _t="$_f.tmp.$$"
  _trig=$(printf '%s' "${9}" | tr -d '\r\n' | sed 's/[[:space:]]*,[[:space:]]*/,/g; s/,,*/,/g; s/^,//; s/,$//; s/^[[:space:]]*//; s/[[:space:]]*$//')
  _name=$(oneline "$2")
  [ -z "$_name" ] && _name="$_id"
  _temp=$(printf '%s' "${7:-0.7}" | awk '{ v=$1+0; if (v<0) v=0; if (v>2) v=2; printf "%.2f", v }')
  _mt=$(num_or "${8:-400}" 400 32 4096)
  {
    printf 'id=%s\n' "$_id"
    printf 'name=%s\n' "$_name"
    printf 'enabled=%s\n' "$(norm01 "$3")"
    printf 'base_url=%s\n' "$(oneline "$4")"
    printf 'model=%s\n' "$(oneline "$5")"
    printf 'api_key=%s\n' "$(oneline "$6")"
    printf 'temperature=%s\n' "$_temp"
    printf 'max_tokens=%s\n' "$_mt"
    printf 'triggers=%s\n' "$_trig"
  } > "$_t" 2>/dev/null && chmod 600 "$_t" 2>/dev/null && mv "$_t" "$_f" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 1; }
  return 0
}

agent_json() {
  _id="$1"
  _f="$AG_DIR/$_id.conf"
  [ -f "$_f" ] || return 1
  _name=$(cfg "$_f" name)
  _en=$(cfg "$_f" enabled)
  _base=$(cfg "$_f" base_url)
  _model=$(cfg "$_f" model)
  _key=$(cfg "$_f" api_key)
  _temp=$(cfg "$_f" temperature)
  _mt=$(cfg "$_f" max_tokens)
  _trig=$(cfg "$_f" triggers)
  _prompte=""
  [ -f "$AG_DIR/$_id.prompt" ] && _prompte=$(jesc < "$AG_DIR/$_id.prompt" 2>/dev/null)
  _hint=""; _has=false
  if [ -n "$_key" ]; then
    _has=true
    # never echo a short key back in full via the hint
    _hint=$(printf '%s' "$_key" | awk '{ n=length($0); if (n>8) print "****" substr($0, n-3); else print "****" }')
  fi
  _en_bool=false; [ "$_en" = "1" ] && _en_bool=true
  _da=$(cfg "$AI_DIR/settings.conf" default_agent)
  _isdef=false; [ "$_da" = "$_id" ] && _isdef=true
  _tnum=$(printf '%s' "${_temp:-0.7}" | awk '{ v=$1+0; if (v<0) v=0; if (v>2) v=2; printf "%.2f", v }')
  _mnum=$(num_or "${_mt:-400}" 400 32 4096)
  _tarr=""
  _ot="$IFS"; IFS=','; set -f
  for _t in $_trig; do
    [ -z "$_t" ] && continue
    _te=$(printf '%s' "$_t" | jesc)
    _tarr="${_tarr:+$_tarr,}\"$_te\""
  done
  set +f; IFS="$_ot"
  printf '{"id":"%s","name":"%s","enabled":%s,"base_url":"%s","model":"%s","has_key":%s,"key_hint":"%s","prompt":"%s","temperature":%s,"max_tokens":%s,"triggers":[%s],"triggers_text":"%s","is_default":%s}' \
    "$_id" "$(printf '%s' "$_name" | jesc)" "$_en_bool" \
    "$(printf '%s' "$_base" | jesc)" "$(printf '%s' "$_model" | jesc)" \
    "$_has" "$(printf '%s' "$_hint" | jesc)" "$_prompte" \
    "$_tnum" "$_mnum" "$_tarr" "$(printf '%s' "$_trig" | jesc)" "$_isdef"
}

ai_agents_json() {
  ensure_ai_dirs
  _out=""
  for _f in "$AG_DIR"/*.conf; do
    [ -f "$_f" ] || continue
    _aid=$(basename "$_f" .conf)
    _j=$(agent_json "$_aid" 2>/dev/null)
    [ -z "$_j" ] && continue
    if [ -z "$_out" ]; then _out="$_j"; else _out="$_out,$_j"; fi
  done
  printf '[%s]' "$_out"
}

ai_settings_out() {
  ensure_ai_dirs
  _sc="$AI_DIR/settings.conf"
  _en=$(cfg "$_sc" enabled); _enb=false; [ "$_en" = "1" ] && _enb=true
  _mode=$(cfg "$_sc" mode); [ "$_mode" = "all" ] || _mode=smart
  _da=$(cfg "$_sc" default_agent)
  _at=$(num_or "$(cfg "$_sc" active_timeout)" 20 5 120)
  _te=$(cfg "$_sc" tts_enabled); _teb=false; [ "$_te" = "1" ] && _teb=true
  _tm=$(num_or "$(cfg "$_sc" tts_max_chars)" 220 20 800)
  _sw=$(cfg "$_sc" stop_words)
  _px=$(cfg "$_sc" proxy)
  _pm=$(cfg "$_sc" parallel_mode); [ -z "$_pm" ] && _pm=1; _pmb=false; [ "$_pm" = "1" ] && _pmb=true
  _int=$(cfg "$_sc" interrupt_native); [ -z "$_int" ] && _int=1; _intb=false; [ "$_int" = "1" ] && _intb=true
  _iw=$(num_or "$(cfg "$_sc" interrupt_wait)" 2 1 5)
  _ct=$(num_or "$(cfg "$_sc" conversation_timeout)" 20 0 600)
  _ew=$(cfg "$_sc" exit_words); [ -z "$_ew" ] && _ew="退出对话,结束对话,再见,不聊了"
  _res=$(cfg "$_sc" conversation_resident); _resb=false; [ "$_res" = "1" ] && _resb=true
  _fb=$(cfg "$_sc" fallback_agent)
  _st=$(cfg "$_sc" stream_tts); [ -z "$_st" ] && _st=1; _stb=false; [ "$_st" = "1" ] && _stb=true
  _ip=$(cfg "$_sc" intent_passthrough); [ -z "$_ip" ] && _ip=1; _ipb=false; [ "$_ip" = "1" ] && _ipb=true
  _dk=$(cfg "$_sc" ducking_enabled); [ -z "$_dk" ] && _dk=1; _dkb=false; [ "$_dk" = "1" ] && _dkb=true
  _dl=$(num_or "$(cfg "$_sc" ducking_level)" 30 0 100)
  _tl=$(cfg "$_sc" tools_enabled); [ -z "$_tl" ] && _tl=1; _tlb=false; [ "$_tl" = "1" ] && _tlb=true
  _arr=""
  _ot="$IFS"; IFS=','; set -f
  for _w in $_sw; do
    [ -z "$_w" ] && continue
    _we=$(printf '%s' "$_w" | jesc)
    _arr="${_arr:+$_arr,}\"$_we\""
  done
  _ewarr=""
  for _w in $_ew; do
    [ -z "$_w" ] && continue
    _we=$(printf '%s' "$_w" | jesc)
    _ewarr="${_ewarr:+$_ewarr,}\"$_we\""
  done
  set +f; IFS="$_ot"
  printf '{"ok":true,"data":{"enabled":%s,"mode":"%s","default_agent":"%s","active_timeout":%s,"tts_enabled":%s,"tts_max_chars":%s,"stop_words":[%s],"stop_words_text":"%s","proxy":"%s","parallel_mode":%s,"interrupt_native":%s,"interrupt_wait":%s,"conversation_timeout":%s,"exit_words":[%s],"exit_words_text":"%s","conversation_resident":%s,"fallback_agent":"%s","stream_tts":%s,"intent_passthrough":%s,"ducking_enabled":%s,"ducking_level":%s,"tools_enabled":%s}}' \
    "$_enb" "$_mode" "$(printf '%s' "$_da" | jesc)" "$_at" "$_teb" "$_tm" "$_arr" \
    "$(printf '%s' "$_sw" | jesc)" "$(printf '%s' "$_px" | jesc)" \
    "$_pmb" "$_intb" "$_iw" "$_ct" "$_ewarr" "$(printf '%s' "$_ew" | jesc)" "$_resb" "$(printf '%s' "$_fb" | jesc)" "$_stb" "$_ipb" "$_dkb" "$_dl" "$_tlb"
}

settings_save() {
  ensure_ai_dirs
  _sc="$AI_DIR/settings.conf"
  _opm=$(cfg "$_sc" parallel_mode); [ -z "$_opm" ] && _opm=1
  _oint=$(cfg "$_sc" interrupt_native); [ -z "$_oint" ] && _oint=1
  _oiw=$(cfg "$_sc" interrupt_wait); [ -z "$_oiw" ] && _oiw=2
  _oct=$(cfg "$_sc" conversation_timeout); [ -z "$_oct" ] && _oct=20
  _oew=$(cfg "$_sc" exit_words); [ -z "$_oew" ] && _oew="退出对话,结束对话,再见,不聊了"
  _pm="${9:-$_opm}"; [ -z "$_pm" ] && _pm="$_opm"
  _int="${10:-$_oint}"; [ -z "$_int" ] && _int="$_oint"
  _iw="${11:-$_oiw}"; [ -z "$_iw" ] && _iw="$_oiw"
  _ct="${12:-$_oct}"; case "$_ct" in ''|*[!0-9]*) _ct="$_oct" ;; esac
  _ew="${13:-$_oew}"; [ -z "$_ew" ] && _ew="$_oew"
  _ores=$(cfg "$_sc" conversation_resident); _ofb=$(cfg "$_sc" fallback_agent)
  _ost=$(cfg "$_sc" stream_tts); [ -z "$_ost" ] && _ost=1
  _oip=$(cfg "$_sc" intent_passthrough); [ -z "$_oip" ] && _oip=1
  # $15 fallback_agent: empty is a real value (clear = no fallback);
  # ${15-...} not ${15:-...} so clearing it in the WebUI actually sticks.
  _res="${14:-$_ores}"; _fb="${15-$_ofb}"; _st="${16:-$_ost}"; _ip="${17:-$_oip}"
  _odk=$(cfg "$_sc" ducking_enabled); [ -z "$_odk" ] && _odk=1
  _odl=$(cfg "$_sc" ducking_level); [ -z "$_odl" ] && _odl=30
  _dk="${18:-$_odk}"; [ -z "$_dk" ] && _dk="$_odk"
  _dl="${19:-$_odl}"; [ -z "$_dl" ] && _dl="$_odl"
  # $20 tools_enabled: optional, omitted = keep existing (default 1) so
  # callers that do not know the field never reset it.
  _otl=$(cfg "$_sc" tools_enabled); [ -z "$_otl" ] && _otl=1
  _tl="${20:-$_otl}"; [ -z "$_tl" ] && _tl="$_otl"
  _t="$AI_DIR/settings.conf.tmp.$$"
  {
    printf 'enabled=%s\n' "$(norm01 "$1")"
    printf 'mode=%s\n' "$(oneline "$2")"
    printf 'default_agent=%s\n' "$(oneline "$3")"
    printf 'active_timeout=%s\n' "$(num_or "$4" 20 5 120)"
    printf 'tts_enabled=%s\n' "$(norm01 "$5")"
    printf 'tts_max_chars=%s\n' "$(num_or "$6" 220 20 800)"
    printf 'stop_words=%s\n' "$(oneline "$7")"
    printf 'proxy=%s\n' "$(oneline "$8")"
    printf 'parallel_mode=%s\n' "$(norm01 "$_pm")"
    printf 'interrupt_native=%s\n' "$(norm01 "$_int")"
    printf 'interrupt_wait=%s\n' "$(num_or "$_iw" 2 1 5)"
    printf 'conversation_timeout=%s\n' "$(num_or "$_ct" 20 0 600)"
    printf 'exit_words=%s\n' "$(printf '%s' "$_ew" | tr -d '\r\n' | cut -c1-200)"
    printf 'conversation_resident=%s\n' "$(norm01 "$_res")"
    printf 'fallback_agent=%s\n' "$(oneline "$_fb")"
    printf 'stream_tts=%s\n' "$(norm01 "$_st")"
    printf 'intent_passthrough=%s\n' "$(norm01 "$_ip")"
    printf 'ducking_enabled=%s\n' "$(norm01 "$_dk")"
    printf 'ducking_level=%s\n' "$(num_or "$_dl" 30 0 100)"
    printf 'tools_enabled=%s\n' "$(norm01 "$_tl")"
  } > "$_t" 2>/dev/null && chmod 600 "$_t" 2>/dev/null && mv "$_t" "$_sc" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 1; }
  sync "$_sc" 2>/dev/null || sync 2>/dev/null
  return 0
}

route_lookup() {
  R_AGENT=""
  R_TRIGGER=""
  _text="$1"
  ensure_ai_dirs
  # Longest matching trigger wins across ALL agents (a generic trigger
  # like 模型 in the alphabetically-first conf must not shadow the
  # specific 本地模型 of another agent). Agent id is the filename,
  # never the id= field inside the file (path traversal via conf).
  _best_len=0
  for _f in "$AG_DIR"/*.conf; do
    [ -f "$_f" ] || continue
    [ "$(cfg "$_f" enabled)" = "1" ] || continue
    _trigs=$(cfg "$_f" triggers)
    [ -z "$_trigs" ] && continue
    _aid=$(basename "$_f" .conf)
    case "$_aid" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
    _ot="$IFS"
    IFS=','
    set -f
    for _t in $_trigs; do
      [ -z "$_t" ] && continue
      case "$_text" in
        *"$_t"*)
          if [ "${#_t}" -gt "$_best_len" ]; then
            _best_len=${#_t}
            R_AGENT="$_aid"
            R_TRIGGER="$_t"
          fi
          ;;
      esac
    done
    set +f
    IFS="$_ot"
  done
  [ -n "$R_AGENT" ] && return 0
  if [ "$(cfg "$AI_DIR/settings.conf" mode)" = "all" ]; then
    _d=$(cfg "$AI_DIR/settings.conf" default_agent)
    if [ -n "$_d" ] && [ -f "$AG_DIR/$_d.conf" ] && [ "$(cfg "$AG_DIR/$_d.conf" enabled)" = "1" ]; then
      R_AGENT="$_d"
      R_TRIGGER="(mode=all)"
    fi
  fi
  return 0
}

AI_SESS_FILE="$AI_DIR/session.state"

ai_session_get() {
  SESS_AGENT=""; SESS_TRIGGER=""; SESS_LEFT=0
  [ -f "$AI_SESS_FILE" ] || return 1
  _s=$(head -1 "$AI_SESS_FILE" 2>/dev/null | tr -d '\r\n')
  [ -z "$_s" ] && return 1
  _ag="${_s%%|*}"; _r="${_s#*|}"; _ex="${_r%%|*}"; _tg="${_r#*|}"
  case "$_ag" in ''|*[!A-Za-z0-9_-]*) rm -f "$AI_SESS_FILE" 2>/dev/null; return 1 ;; esac
  case "$_ex" in ''|*[!0-9]*) rm -f "$AI_SESS_FILE" 2>/dev/null; return 1 ;; esac
  _now=$(date +%s 2>/dev/null); [ -z "$_now" ] && return 1
  if [ "$_ex" = "0" ]; then _left=999999; else _left=$(( _ex - _now )); fi
  if [ "$_left" -le 0 ]; then rm -f "$AI_SESS_FILE" 2>/dev/null; return 1; fi
  if [ ! -f "$AG_DIR/$_ag.conf" ] || [ "$(cfg "$AG_DIR/$_ag.conf" enabled)" != "1" ]; then
    rm -f "$AI_SESS_FILE" 2>/dev/null; return 1
  fi
  SESS_AGENT="$_ag"; SESS_TRIGGER="$_tg"; SESS_LEFT="$_left"
  return 0
}

ai_session_set() { # $1 agent $2 trigger $3 timeout_sec
  _ag="$1"; _tg="$2"; _to="$3"
  case "$_to" in ''|*[!0-9]*) return 1 ;; esac
  _now=$(date +%s 2>/dev/null); [ -z "$_now" ] && return 1
  if [ "$_to" = "0" ]; then _ex=0; else _ex=$(( _now + _to )); fi
  printf '%s|%s|%s\n' "$_ag" "$_ex" "$(printf '%s' "$_tg" | tr -d '|\r\n')" > "$AI_SESS_FILE.tmp.$$" 2>/dev/null \
    && mv "$AI_SESS_FILE.tmp.$$" "$AI_SESS_FILE" 2>/dev/null
}

ai_session_clear() { rm -f "$AI_SESS_FILE" 2>/dev/null; return 0; }

ai_session_json() {
  if ai_session_get; then
    printf '{"active":true,"agent":"%s","trigger":"%s","left":%s}' \
      "$SESS_AGENT" "$(printf '%s' "$SESS_TRIGGER" | jesc)" "$SESS_LEFT"
  else
    printf '{"active":false,"agent":"","trigger":"","left":0}'
  fi
}

ai_exit_words_match() {
  EXIT_WORD=""
  _t="$1"
  [ "${#_t}" -gt 40 ] && return 1
  _ew=$(cfg "$AI_DIR/settings.conf" exit_words); [ -z "$_ew" ] && _ew="退出对话,结束对话,再见,不聊了"
  _ot="$IFS"; IFS=','; set -f
  for _w in $_ew; do
    [ -z "$_w" ] && continue
    case "$_t" in
      *"$_w"*)
        EXIT_WORD="$_w"; set +f; IFS="$_ot"; return 0 ;;
    esac
  done
  set +f; IFS="$_ot"
  return 1
}

ai_interrupt_native() {
  _pm=$(cfg "$AI_DIR/settings.conf" parallel_mode); [ -z "$_pm" ] && _pm=1
  [ "$_pm" = "1" ] || return 1
  _int=$(cfg "$AI_DIR/settings.conf" interrupt_native); [ -z "$_int" ] && _int=1
  [ "$_int" = "1" ] || return 1
  /etc/init.d/mico_aivs_lab restart >/dev/null 2>&1
  _w=$(num_or "$(cfg "$AI_DIR/settings.conf" interrupt_wait)" 2 1 5)
  sleep "$_w"
  return 0
}

stop_words_match() {
  _t="$1"
  STOP_WORD=""
  [ "${#_t}" -gt 54 ] && return 1
  _sw=$(cfg "$AI_DIR/settings.conf" stop_words)
  [ -z "$_sw" ] && return 1
  _ot="$IFS"
  IFS=','
  set -f
  for _w in $_sw; do
    [ -z "$_w" ] && continue
    case "$_t" in
      *"$_w"*)
        STOP_WORD="$_w"
        set +f
        IFS="$_ot"
        return 0
        ;;
    esac
  done
  set +f
  IFS="$_ot"
  return 1
}

ai_char_count() {
  _n=$(printf '%s' "$1" | tr -d '\200-\277' | wc -c)
  set -- $_n
  echo "${1:-0}"
}

tts_normalize() {
  sed \
    -e '/^[[:space:]]*```/d' \
    -e '/^[[:space:]]*~~~/d' \
    -e '/^[[:space:]]*[-|:=][-|:= ]\{2,\}$/d' \
    -e 's/!\[[^]]*\]([^)]*)//g' \
    -e 's/\[\([^]]*\)\]([^)]*)/\1/g' \
    -e 's|https\{0,1\}://[^[:space:]]*||g' \
    -e 's|www\.[^[:space:]]*||g' \
    -e 's/<\/\{0,1\}[A-Za-z][^>]*>//g' \
    -e 's/^[[:space:]]*#\{1,\}[[:space:]]*//' \
    -e 's/^[[:space:]]*>[[:space:]]*//' \
    -e 's/^[[:space:]]*[-*+][[:space:]]\{1,\}//' \
    -e 's/^[[:space:]]*[0-9]\{1,\}[.)][[:space:]]\{1,\}//' \
    -e 's/\*\*\([^*]*\)\*\*/\1/g' \
    -e 's/__\([^_]*\)__/\1/g' \
    -e 's/~~\([^~]*\)~~/\1/g' \
    -e 's/\*\([^*]*\)\*/\1/g' \
    -e 's/`\([^`]*\)`/\1/g' \
    -e 's/`//g' \
    -e 's/|/ /g' \
    -e 's/#\{1,\}/ /g' \
  | LC_ALL=C awk '
      {
        out = ""; n = length($0); i = 1
        while (i <= n) {
          c = substr($0, i, 1)
          if (c == "\360" && index("\234\235\236\237", substr($0, i + 1, 1)) > 0) { i += 4; continue }
          if (c == "\342") {
            c2 = substr($0, i + 1, 1); c3 = substr($0, i + 2, 1)
            if (index("\234\235\236\255", c2) > 0) { i += 3; continue }
            if (c2 == "\200" && c3 == "\215") { i += 3; continue }
            if (c2 == "\203" && c3 == "\243") { i += 3; continue }
          }
          if (c == "\357" && substr($0, i + 1, 1) == "\270" && substr($0, i + 2, 1) == "\217") { i += 3; continue }
          out = out c; i++
        }
        print out
      }' \
  | tr '\r\n\t' '   ' \
  | sed -e 's/   */ /g' -e 's/^ //' -e 's/ $//' \
        -e 's/ 。/。/g' -e 's/ ，/，/g' -e 's/ ！/！/g' -e 's/ ？/？/g' \
        -e 's/ ；/；/g' -e 's/ ：/：/g' -e 's/ 、/、/g'
}

tts_truncate() {
  _tt="$1"; _tmx="$2"
  case "$_tmx" in ''|*[!0-9]*) _tmx=220 ;; esac
  [ "$(ai_char_count "$_tt")" -le "$_tmx" ] && { printf '%s' "$_tt"; return 0; }
  _cut=$(printf '%s' "$_tt" | "$JQ" -Rrs --argjson n "$_tmx" '.[0:$n]' 2>/dev/null)
  [ -z "$_cut" ] && _cut=$(printf '%s' "$_tt" | cut -c1-$(( _tmx * 3 )))
  case "$_cut" in *。|*！|*？|*；|*…|*'!'|*'?'|*';') printf '%s' "$_cut"; return 0 ;; esac
  _cl=${#_cut}
  _thr=5
  for _grp in '。 ！ ？ ； … ! ? ;' '， 、 ： , :'; do
    _best=""; _beste=""; _bl=0
    for _e in $_grp; do
      case "$_cut" in *"$_e"*)
        _h=${_cut%"$_e"*}
        if [ "${#_h}" -gt "$_bl" ]; then _bl=${#_h}; _best="$_h"; _beste="$_e"; fi ;;
      esac
    done
    if [ -n "$_best" ] && [ $(( _bl * 10 )) -ge $(( _cl * _thr )) ]; then
      printf '%s%s' "$_best" "$_beste"; return 0
    fi
    _thr=6
  done
  printf '%s…' "$_cut"
}

DUCK_STATE="$AI_DIR/duck.state"
DUCK_LOCK="/tmp/ai_duck.lockdir"

_duck_lock() {
  _n=0
  while ! mkdir "$DUCK_LOCK" 2>/dev/null; do
    _n=$(( _n + 1 ))
    [ "$_n" -ge 50 ] && return 1
    sleep 0.1 2>/dev/null || sleep 1
  done
  return 0
}
_duck_unlock() { rmdir "$DUCK_LOCK" 2>/dev/null; }

_duck_get() { sed -n "s/^$1=//p" "$DUCK_STATE" 2>/dev/null | head -1; }

_duck_restore_locked() {
  [ -f "$DUCK_STATE" ] || return 0
  _mode=$(_duck_get mode)
  case "$_mode" in
    volume)
      _orig=$(_duck_get media_vol); _ducked=$(_duck_get duck_vol)
      _cur=$(timeout -s KILL -t 1 "$UBUS_BIN" call mediaplayer player_get_play_status '{}' 2>/dev/null \
        | tr -d '\\' | tr -d '\n\t\r ' | sed -n 's/.*"volume":\(-*[0-9]*\).*/\1/p')
      if [ -z "$_cur" ] || [ "$_cur" = "$_ducked" ]; then
        case "$_orig" in ''|*[!0-9]*) ;; *)
          timeout -s KILL -t 2 "$UBUS_BIN" call mediaplayer player_set_volume \
            "{\"volume\":$_orig,\"media\":\"common\"}" >/dev/null 2>&1 ;;
        esac
      fi
      ;;
    pause)
      timeout -s KILL -t 2 "$UBUS_BIN" call mediaplayer player_play_operation \
        '{"action":"play","media":"common"}' >/dev/null 2>&1
      ;;
  esac
  rm -f "$DUCK_STATE" 2>/dev/null
}

ai_duck_begin() {
  [ "$(cfg "$AI_DIR/settings.conf" ducking_enabled)" = "0" ] && return 0
  ensure_ai_dirs
  _duck_lock || return 0
  if [ -f "$DUCK_STATE" ]; then
    _ref=$(_duck_get ref); _ts=$(_duck_get ts); _pid=$(_duck_get pid)
    _now=$(date +%s 2>/dev/null)
    _stale=0
    case "$_ts" in ''|*[!0-9]*) _stale=1 ;;
      *) [ -n "$_now" ] && [ $(( _now - _ts )) -gt 300 ] && _stale=1 ;;
    esac
    case "$_pid" in ''|*[!0-9]*) _stale=1 ;;
      *) [ -d "/proc/$_pid" ] || _stale=1 ;;
    esac
    if [ "$_stale" = "1" ]; then
      _duck_restore_locked
    else
      case "$_ref" in ''|*[!0-9]*) _ref=1 ;; esac
      sed -i "s/^ref=.*/ref=$(( _ref + 1 ))/" "$DUCK_STATE" 2>/dev/null
      _duck_unlock; return 0
    fi
  fi
  _lvl=$(num_or "$(cfg "$AI_DIR/settings.conf" ducking_level)" 30 0 100)
  _myvol=$("$AMIXER_BIN" get mysoftvol 2>/dev/null | awk '/Front Left:/{print $3; exit}')
  case "$_myvol" in ''|*[!0-9]*) _myvol="" ;; esac
  _holder=""
  [ -x "$ARBITER_BIN" ] && _holder=$("$ARBITER_BIN" status 2>/dev/null | sed -n 's/^holder=//p' | head -1)
  _mode=none; _mvol=""; _dvol=""
  case "$_holder" in
    ap|sc|bt|dlna|linein) _mode=none ;;  # 外部源占 PCM, 不抢
    *)
      _flat=$(timeout -s KILL -t 1 "$UBUS_BIN" call mediaplayer player_get_play_status '{}' 2>/dev/null | tr -d '\\' | tr -d '\n\t\r ')
      _mst=$(printf '%s' "$_flat" | sed -n 's/.*"status":\(-*[0-9]*\).*/\1/p')
      _mvol=$(printf '%s' "$_flat" | sed -n 's/.*"volume":\(-*[0-9]*\).*/\1/p')
      if [ "$_mst" = "1" ]; then
        case "$_mvol" in ''|*[!0-9]*)
          timeout -s KILL -t 2 "$UBUS_BIN" call mediaplayer player_play_operation \
            '{"action":"pause","media":"common"}' >/dev/null 2>&1 && _mode=pause
          _mvol="" ;;
        *)
          _dvol=$(( _mvol * _lvl / 100 ))
          if [ "$_dvol" -lt "$_mvol" ]; then
            timeout -s KILL -t 2 "$UBUS_BIN" call mediaplayer player_set_volume \
              "{\"volume\":$_dvol,\"media\":\"common\"}" >/dev/null 2>&1 && _mode=volume
          fi ;;
        esac
      fi
      ;;
  esac
  {
    printf 'ref=1\npid=%s\nts=%s\nmode=%s\nmedia_vol=%s\nduck_vol=%s\nmysoftvol_raw=%s\nholder=%s\nlevel=%s\n' \
      "$$" "$(date +%s 2>/dev/null)" "$_mode" "$_mvol" "$_dvol" "$_myvol" "$_holder" "$_lvl"
  } > "$DUCK_STATE.tmp.$$" 2>/dev/null && mv "$DUCK_STATE.tmp.$$" "$DUCK_STATE" 2>/dev/null
  _duck_unlock
  return 0
}

ai_duck_end() {
  [ -f "$DUCK_STATE" ] || return 0
  _duck_lock || return 0
  if [ -f "$DUCK_STATE" ]; then
    _ref=$(_duck_get ref)
    case "$_ref" in ''|*[!0-9]*) _ref=1 ;; esac
    if [ "$_ref" -gt 1 ]; then
      sed -i "s/^ref=.*/ref=$(( _ref - 1 ))/" "$DUCK_STATE" 2>/dev/null
    else
      _duck_restore_locked
    fi
  fi
  _duck_unlock
  return 0
}

ai_duck_force() {
  [ -f "$DUCK_STATE" ] || return 0
  _duck_lock || { rm -f "$DUCK_STATE" 2>/dev/null; return 0; }
  _duck_restore_locked
  _duck_unlock
  return 0
}

ai_duck_recover() {
  [ -f "$DUCK_STATE" ] || return 0
  _pid=$(_duck_get pid); _ts=$(_duck_get ts); _now=$(date +%s 2>/dev/null)
  case "$_pid" in ''|*[!0-9]*) ai_duck_force; return 0 ;; esac
  [ -d "/proc/$_pid" ] || { ai_duck_force; return 0; }
  case "$_ts" in ''|*[!0-9]*) ai_duck_force ;;
    *) [ -n "$_now" ] && [ $(( _now - _ts )) -gt 300 ] && ai_duck_force ;;
  esac
  return 0
}

AI_STREAM_STATE="$AI_DIR/ai_stream.state"
AI_STREAM_STOP="$AI_DIR/ai_stream.stop"

ai_stream_stop() {
  ensure_ai_dirs
  : > "$AI_STREAM_STOP" 2>/dev/null
  if [ -f "$AI_STREAM_STATE" ]; then
    for _k in curl_pid worker_pid; do
      _p=$(sed -n "s/^$_k=//p" "$AI_STREAM_STATE" 2>/dev/null | head -1)
      case "$_p" in ''|*[!0-9]*) ;; *) kill "$_p" 2>/dev/null ;; esac
    done
  fi
  return 0
}

ai_stop_all() {
  ai_stream_stop
  ai_duck_force
  timeout -s KILL -t 2 "$UBUS_BIN" call mediaplayer player_play_operation '{"action":"stop","media":"common"}' >/dev/null 2>&1
  timeout -s KILL -t 2 "$UBUS_BIN" call mediaplayer player_play_operation '{"action":"stop","media":"app_ios"}' >/dev/null 2>&1
  ai_session_clear
  return 0
}

_AI_NL='
'

ai_cut_soft() {
  _rs=$(printf '\036')
  _o=$(printf '%s' "$1" | LC_ALL=C awk '
    { s = $0 }
    END {
      n = length(s); chars = 0; cut40 = 0; soft = 0; i = 1
      while (i <= n && chars < 60) {
        c = substr(s, i, 1)
        if (c < "\200") len = 1
        else if (c < "\340") len = 2
        else if (c < "\360") len = 3
        else len = 4
        if (i + len - 1 > n) len = n - i + 1
        chars++
        tri = substr(s, i, 3)
        if ((tri == "\357\274\214" || tri == "\343\200\201" || tri == "\357\274\232" \
             || c == "," || c == ":" || c == " ") && chars >= 20) soft = i + len - 1
        if (chars == 40) cut40 = i + len - 1
        i += len
      }
      cut = (soft > 0 ? soft : cut40)
      if (cut <= 0 || cut >= n) { printf "%s\036", s; exit }
      printf "%s\036%s", substr(s, 1, cut), substr(s, cut + 1)
    }')
  case "$_o" in *"$_rs"*)
    _CUT_HEAD=${_o%%"$_rs"*}; _CUT_REST=${_o#*"$_rs"} ;;
  *) _CUT_HEAD="$1"; _CUT_REST="" ;;
  esac
}

ai_queue_sentence() {
  [ -z "$(printf '%s' "$1" | tr -d ' \t\r\n')" ] && return 0
  _QSEQ=$(( _QSEQ + 1 ))
  _qf=$(printf '%s/%04d.txt' "$_QDIR" "$_QSEQ")
  printf '%s' "$1" > "$_qf.tmp" 2>/dev/null && mv "$_qf.tmp" "$_qf" 2>/dev/null
  if [ -z "${_FIRST_MS:-}" ]; then
    _now=$(now_ms); [ -z "$_now" ] && _now=0
    _FIRST_MS=$(( _now - _T0MS ))
    [ "$_FIRST_MS" -lt 0 ] && _FIRST_MS=0
  fi
  return 0
}

ai_flush_sentences() {
  _final="$1"
  while [ -n "$_SBUF" ]; do
    _best=""; _bl=-1; _ender=""
    for _e in "。" "！" "？" "；" "…" "!" "?" ";" "$_AI_NL"; do
      case "$_SBUF" in *"$_e"*)
        _h=${_SBUF%%"$_e"*}
        if [ "$_bl" -lt 0 ] || [ "${#_h}" -lt "$_bl" ]; then
          _bl=${#_h}; _best="$_h"; _ender="$_e"
        fi ;;
      esac
    done
    if [ -n "$_ender" ]; then
      _rest=${_SBUF#*"$_ender"}
      _sent="$_best$_ender"
      while [ -n "$_rest" ]; do
        case "$_rest" in
          。*) _sent="${_sent}。"; _rest=${_rest#。} ;;
          ！*) _sent="${_sent}！"; _rest=${_rest#！} ;;
          ？*) _sent="${_sent}？"; _rest=${_rest#？} ;;
          ；*) _sent="${_sent}；"; _rest=${_rest#；} ;;
          …*) _sent="${_sent}…"; _rest=${_rest#…} ;;
          '!'*) _sent="${_sent}!"; _rest=${_rest#!} ;;
          '?'*) _sent="${_sent}?"; _rest=${_rest#?} ;;
          '」'*) _sent="${_sent}」"; _rest=${_rest#」} ;;
          '』'*) _sent="${_sent}』"; _rest=${_rest#』} ;;
          '）'*) _sent="${_sent}）"; _rest=${_rest#）} ;;
          '】'*) _sent="${_sent}】"; _rest=${_rest#】} ;;
          ')'*) _sent="${_sent})"; _rest=${_rest#)} ;;
          '"'*) _sent="${_sent}\""; _rest=${_rest#\"} ;;
          *) break ;;
        esac
      done
      ai_queue_sentence "$_sent"
      _SBUF="$_rest"
      while :; do
        case "$_SBUF" in
          ' '*) _SBUF=${_SBUF#?} ;;
          "$_AI_NL"*) _SBUF=${_SBUF#?} ;;
          *) break ;;
        esac
      done
      continue
    fi
    if [ "$_final" = "1" ]; then
      ai_queue_sentence "$_SBUF"
      _SBUF=""
      break
    fi
    if [ "${#_SBUF}" -ge 40 ] && [ "$(ai_char_count "$_SBUF")" -ge 40 ]; then
      ai_cut_soft "$_SBUF"
      if [ -n "$_CUT_HEAD" ] && [ "$_CUT_HEAD" != "$_SBUF" ]; then
        ai_queue_sentence "$_CUT_HEAD"
        _SBUF="$_CUT_REST"
        while :; do
          case "$_SBUF" in
            ' '*) _SBUF=${_SBUF#?} ;;
            "$_AI_NL"*) _SBUF=${_SBUF#?} ;;
            *) break ;;
          esac
        done
        continue
      fi
    fi
    break
  done
  return 0
}

ai_sse_delta() {
  _DELTA=""
  # Anchor on { or , before "content": a bare '"content":"' search also
  # matches inside "reasoning_content":" and would speak the model's
  # chain-of-thought aloud on reasoning models.
  case "$1" in
    *'{"content":"'*) _s=${1#*'{"content":"'} ;;
    *',"content":"'*) _s=${1#*',"content":"'} ;;
    *'{"content": "'*) _s=${1#*'{"content": "'} ;;
    *',"content": "'*) _s=${1#*',"content": "'} ;;
    *) return 1 ;;
  esac
  _out=""
  while [ -n "$_s" ]; do
    _c=${_s%"${_s#?}"}; _s=${_s#?}
    case "$_c" in
      '"') _DELTA="$_out"; return 0 ;;
      '\')
        [ -z "$_s" ] && break
        _e=${_s%"${_s#?}"}; _s=${_s#?}
        case "$_e" in
          n) _out="$_out$_AI_NL" ;;
          r) ;;
          t) _out="$_out	" ;;
          b|f) _out="$_out " ;;
          u)
            _hex=$(printf '%.4s' "$_s")
            case "$_hex" in *[!0-9A-Fa-f]*|'') _out="${_out}u"; continue ;; esac
            _s=${_s#????}
            _cp=$(( 0x$_hex ))
            if [ "$_cp" -ge 55296 ] && [ "$_cp" -le 56319 ]; then
              case "$_s" in '\u'*)
                _hex2=$(printf '%.4s' "${_s#??}")
                case "$_hex2" in *[!0-9A-Fa-f]*|'') ;;
                  *)
                    _lo=$(( 0x$_hex2 ))
                    if [ "$_lo" -ge 56320 ] && [ "$_lo" -le 57343 ]; then
                      _cp=$(( 65536 + (_cp - 55296) * 1024 + (_lo - 56320) ))
                      _s=${_s#??????}
                    fi ;;
                esac ;;
              esac
            fi
            if [ "$_cp" -eq 10 ]; then
              _out="$_out$_AI_NL"
            elif [ "$_cp" -gt 0 ]; then
              if [ "$_cp" -lt 128 ]; then
                _out="$_out$(printf "\\$(printf '%03o' "$_cp")")"
              elif [ "$_cp" -lt 2048 ]; then
                _out="$_out$(printf "\\$(printf '%03o' $(( 192 + _cp / 64 )))\\$(printf '%03o' $(( 128 + _cp % 64 )))")"
              elif [ "$_cp" -lt 65536 ]; then
                _out="$_out$(printf "\\$(printf '%03o' $(( 224 + _cp / 4096 )))\\$(printf '%03o' $(( 128 + (_cp / 64) % 64 )))\\$(printf '%03o' $(( 128 + _cp % 64 )))")"
              else
                _out="$_out$(printf "\\$(printf '%03o' $(( 240 + _cp / 262144 )))\\$(printf '%03o' $(( 128 + (_cp / 4096) % 64 )))\\$(printf '%03o' $(( 128 + (_cp / 64) % 64 )))\\$(printf '%03o' $(( 128 + _cp % 64 )))")"
              fi
            fi
            ;;
          *) _out="$_out$_e" ;;
        esac
        ;;
      *) _out="$_out$_c" ;;
    esac
  done
  return 1
}

ai_tts_worker() {
  _qdir="$1"
  _seq=1; _ducked=0; _spoken_chars=0
  _max=$(num_or "$(cfg "$AI_DIR/settings.conf" tts_max_chars)" 220 20 800)
  trap '[ "$_ducked" = "1" ] && ai_duck_end; : > "$_qdir/worker.done" 2>/dev/null; exit 0' TERM INT
  while :; do
    _qf=$(printf '%s/%04d.txt' "$_qdir" "$_seq")
    if [ -f "$_qf" ]; then
      _sent=$(cat "$_qf" 2>/dev/null)
      rm -f "$_qf" 2>/dev/null
      _seq=$(( _seq + 1 ))
      [ -f "$AI_STREAM_STOP" ] && break
      if [ "$_spoken_chars" -ge "$_max" ]; then
        printf 'skipped\n' >> "$_qdir/spoken.log" 2>/dev/null
        continue
      fi
      if [ "$_ducked" = "0" ]; then ai_duck_begin; _ducked=1; fi
      _res=$(ai_speak_do "$_sent" 2>/dev/null)
      case "$_res" in
        *'"spoken":true'*)
          printf 'ok\n' >> "$_qdir/spoken.log" 2>/dev/null
          _spoken_chars=$(( _spoken_chars + $(ai_char_count "$_sent") )) ;;
        *) printf 'fail\n' >> "$_qdir/spoken.log" 2>/dev/null ;;
      esac
    elif [ -f "$_qdir/eof" ]; then
      break
    elif [ -f "$AI_STREAM_STOP" ]; then
      break
    else
      sleep 0.2 2>/dev/null || sleep 1
    fi
  done
  [ "$_ducked" = "1" ] && ai_duck_end
  : > "$_qdir/worker.done" 2>/dev/null
  return 0
}

ai_speak_do() {
  _txt=$(printf '%s' "$1" | tts_normalize)
  if [ -z "$_txt" ]; then
    printf '{"ok":true,"spoken":false,"skipped":true,"message":"规范化后无可朗读文本"}'
    return 0
  fi
  _max=$(num_or "$(cfg "$AI_DIR/settings.conf" tts_max_chars)" 220 20 800)
  _short=$(tts_truncate "$_txt" "$_max")
  _pay="{\"text\":\"$(printf '%s' "$_short" | jesc)\",\"save\":0}"
  ai_duck_begin
  _out=$(timeout -t 12 "$UBUS_BIN" call mibrain text_to_speech "$_pay" 2>&1)
  _rc=$?
  ai_duck_end
  _flat=$(printf '%s' "$_out" | tr -d '\n\t\r ')
  _code=$(printf '%s' "$_flat" | sed -n 's/.*"code":\([-0-9]*\).*/\1/p')
  if [ "$_code" = "0" ]; then
    printf '{"ok":true,"spoken":true,"message":"已通过原厂 TTS 播报"}'
    return 0
  fi
  _detail=$(printf '%s' "$_flat" | cut -c1-160)
  printf '{"ok":false,"spoken":false,"error":"%s"}' \
    "原厂 TTS 未能播报（需联网；离线/未配网时会失败）：$(printf '%s' "$_detail" | jesc)"
  return 1
}

# _ai_curl_cfg <proxy> <key> -> path of a 600 curl -K config holding
# the Authorization header / proxy, so secrets never appear in argv
# (visible to any local process via /proc/*/cmdline). Caller rm -f it.
_ai_curl_cfg() {
  _acc_f=$(mktemp /tmp/ai_curlcfg.XXXXXX 2>/dev/null) || return 1
  chmod 600 "$_acc_f" 2>/dev/null
  {
    if [ -n "$1" ]; then
      printf 'proxy = "%s"\n' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    fi
    if [ -n "$2" ]; then
      printf 'header = "Authorization: Bearer %s"\n' "$(printf '%s' "$2" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    fi
  } > "$_acc_f" 2>/dev/null || { rm -f "$_acc_f"; return 1; }
  printf '%s' "$_acc_f"
}

ai_chat_stream_attempt() {
  _qd="$1"; _url="$2"; _proxy="$3"; _key="$4"
  CHAT_STREAMED=0; CHAT_FIRST_MS=0; CHAT_QUEUED=0; CHAT_SPOKEN=0
  CHAT_TRUNCATED=0; CHAT_STOPPED=0
  if [ -f "$AI_STREAM_STATE" ]; then
    for _k in curl_pid worker_pid; do
      _p=$(sed -n "s/^$_k=//p" "$AI_STREAM_STATE" 2>/dev/null | head -1)
      case "$_p" in ''|*[!0-9]*) ;; *)
        if [ -d "/proc/$_p" ]; then return 2; fi ;;
      esac
    done
  fi
  _QDIR="/tmp/ai_tts_q_$$"
  _raw="/tmp/ai_sse_$$.raw"; _hdr="/tmp/ai_sse_$$.hdr"
  _meta="/tmp/ai_sse_$$.meta"; _replyf="/tmp/ai_sse_$$.reply"
  _curlrc="/tmp/ai_sse_$$.rc"; _curle="/tmp/ai_sse_$$.err"
  rm -rf "$_QDIR" 2>/dev/null; mkdir -p "$_QDIR" 2>/dev/null || return 2
  rm -f "$_raw" "$_hdr" "$_meta" "$_replyf" "$_curlrc" "$_curle" "$AI_STREAM_STOP" 2>/dev/null
  _T0MS=$(now_ms); [ -z "$_T0MS" ] && _T0MS=0
  ai_tts_worker "$_QDIR" &
  _wpid=$!
  printf 'worker_pid=%s\nqueue_dir=%s\nstarted=%s\n' "$_wpid" "$_QDIR" "$(date +%s 2>/dev/null)" \
    > "$AI_STREAM_STATE" 2>/dev/null
  _cfgf=$(_ai_curl_cfg "$_proxy" "$_key")
  set -- -sS -N --proto =http,https --proto-redir =http,https --connect-timeout 10 -m 180
  [ -n "$_cfgf" ] && set -- "$@" -K "$_cfgf"
  set -- "$@" -H "Content-Type: application/json" -H "Accept: text/event-stream" \
    --data-binary "@$_qd" -D "$_hdr" "$_url"
  _cr=$(printf '\r')
  {
    "$CURL_BIN" "$@" 2>"$_curle" &
    _cp=$!
    printf 'curl_pid=%s\n' "$_cp" >> "$AI_STREAM_STATE" 2>/dev/null
    wait "$_cp" 2>/dev/null
    echo $? > "$_curlrc"
  } | {
    _SBUF=""; _FULL=""; _QSEQ=0; _FIRST_MS=""
    _saw_done=0; _saw_finish=0; _saw_delta=0; _stopped=0; _saw_tool=0
    while IFS= read -r _line || [ -n "$_line" ]; do
      _line=${_line%"$_cr"}
      printf '%s\n' "$_line" >> "$_raw" 2>/dev/null
      if [ -f "$AI_STREAM_STOP" ]; then _stopped=1; break; fi
      # cap a runaway stream: reply/TTS queue must stay bounded
      if [ "${#_FULL}" -gt 20000 ]; then _stopped=1; break; fi
      case "$_line" in
        data:*)
          _pay=${_line#data:}; _pay=${_pay# }
          if [ "$_pay" = "[DONE]" ]; then _saw_done=1; continue; fi
          case "$_pay" in
            *'"finish_reason":"'*|*'"finish_reason": "'*) _saw_finish=1 ;;
          esac
          # Model wants a tool: this streaming parser only speaks content
          # deltas, so stop here and let ai_chat_run redo the turn through
          # the non-streaming tool loop (rc 3). Partial content is dropped;
          # complete sentences already queued still speak.
          case "$_pay" in
            *'"tool_calls":[{'*|*'"tool_calls": [{'*|*'"finish_reason":"tool_calls"'*|*'"finish_reason": "tool_calls"'*)
              _saw_tool=1; break ;;
          esac
          if ai_sse_delta "$_pay"; then
            _saw_delta=1
            _FULL="$_FULL$_DELTA"
            _SBUF="$_SBUF$_DELTA"
            ai_flush_sentences 0
          fi
          ;;
      esac
    done
    [ -f "$AI_STREAM_STOP" ] && _stopped=1
    if [ "$_stopped" = "1" ] || [ "$_saw_tool" = "1" ]; then
      _cp2=$(sed -n 's/^curl_pid=//p' "$AI_STREAM_STATE" 2>/dev/null | head -1)
      case "$_cp2" in ''|*[!0-9]*) ;; *) kill "$_cp2" 2>/dev/null ;; esac
    fi
    [ "$_stopped" = "0" ] && [ "$_saw_tool" = "0" ] && ai_flush_sentences 1
    printf '%s' "$_FULL" > "$_replyf" 2>/dev/null
    {
      printf 'saw_done=%s\nsaw_finish=%s\nsaw_delta=%s\nstopped=%s\nqueued=%s\nfirst_ms=%s\nsaw_tool=%s\n' \
        "$_saw_done" "$_saw_finish" "$_saw_delta" "$_stopped" "$_QSEQ" "${_FIRST_MS:-}" "$_saw_tool"
    } > "$_meta" 2>/dev/null
    : > "$_QDIR/eof" 2>/dev/null
  }
  : > "$_QDIR/eof" 2>/dev/null
  _w=0
  while [ ! -f "$_QDIR/worker.done" ] && [ "$_w" -lt 1200 ]; do
    [ -d "/proc/$_wpid" ] || break
    sleep 0.2 2>/dev/null || sleep 1
    _w=$(( _w + 1 ))
  done
  [ -f "$_QDIR/worker.done" ] || kill "$_wpid" 2>/dev/null
  wait "$_wpid" 2>/dev/null
  _t1=$(now_ms); [ -z "$_t1" ] && _t1=0
  CHAT_LATENCY=$(( _t1 - _T0MS ))
  [ "$CHAT_LATENCY" -lt 1 ] && CHAT_LATENCY=1
  _reply=$(cat "$_replyf" 2>/dev/null)
  _saw_done=$(sed -n 's/^saw_done=//p' "$_meta" 2>/dev/null | head -1)
  _saw_finish=$(sed -n 's/^saw_finish=//p' "$_meta" 2>/dev/null | head -1)
  _saw_delta=$(sed -n 's/^saw_delta=//p' "$_meta" 2>/dev/null | head -1)
  _stopped=$(sed -n 's/^stopped=//p' "$_meta" 2>/dev/null | head -1)
  _saw_tool=$(sed -n 's/^saw_tool=//p' "$_meta" 2>/dev/null | head -1)
  CHAT_QUEUED=$(sed -n 's/^queued=//p' "$_meta" 2>/dev/null | head -1)
  case "$CHAT_QUEUED" in ''|*[!0-9]*) CHAT_QUEUED=0 ;; esac
  _fm=$(sed -n 's/^first_ms=//p' "$_meta" 2>/dev/null | head -1)
  case "$_fm" in ''|*[!0-9]*) CHAT_FIRST_MS=0 ;; *) CHAT_FIRST_MS="$_fm" ;; esac
  CHAT_SPOKEN=0
  [ -f "$_QDIR/spoken.log" ] && CHAT_SPOKEN=$(grep -c '^ok$' "$_QDIR/spoken.log" 2>/dev/null)
  case "$CHAT_SPOKEN" in ''|*[!0-9]*) CHAT_SPOKEN=0 ;; esac
  _http=$(awk '/^HTTP\//{c=$2} END{print c}' "$_hdr" 2>/dev/null)
  _crc=$(cat "$_curlrc" 2>/dev/null); case "$_crc" in ''|*[!0-9]*) _crc=1 ;; esac
  rm -f "$AI_STREAM_STATE" 2>/dev/null
  logger -t mico_ai_bridge "stream http=$_http curl_rc=$_crc queued=$CHAT_QUEUED spoken=$CHAT_SPOKEN first_ms=$CHAT_FIRST_MS latency_ms=$CHAT_LATENCY" 2>/dev/null
  _cleanup_stream() { rm -rf "$_QDIR" 2>/dev/null; rm -f "$_raw" "$_hdr" "$_meta" "$_replyf" "$_curlrc" "$_curle" "${_cfgf:-}" 2>/dev/null; }
  if [ "$_stopped" = "1" ] || [ -f "$AI_STREAM_STOP" ]; then
    CHAT_STOPPED=1; CHAT_STREAMED=1; CHAT_ERROR="已打断"
    _reply=$(printf '%s' "$_reply" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    _cleanup_stream
    return 1
  fi
  if [ "$_saw_tool" = "1" ]; then
    # tool_calls in stream: caller re-runs non-streaming with tools.
    # CHAT_QUEUED/CHAT_SPOKEN keep what was already spoken, if anything.
    _cleanup_stream
    return 3
  fi
  _http_ok=0
  case "$_http" in 2[0-9][0-9]) _http_ok=1 ;; esac
  if [ "$_saw_delta" != "1" ] && [ "$_http_ok" = "1" ]; then
    _jr=$("$JQ" -r '(.choices[0].message.content // empty)' "$_raw" 2>/dev/null)
    if [ -n "$_jr" ]; then
      _reply=$(printf '%s' "$_jr" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
      CHAT_STREAMED=0
      _cleanup_stream
      return 0
    fi
  fi
  _reply=$(printf '%s' "$_reply" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  if [ -n "$_reply" ] && [ "$_http_ok" = "1" ] && { [ "$_saw_done" = "1" ] || [ "$_saw_finish" = "1" ]; }; then
    CHAT_STREAMED=1; _cleanup_stream; return 0
  fi
  if [ -n "$_reply" ] && [ "$CHAT_QUEUED" -gt 0 ]; then
    CHAT_STREAMED=1; CHAT_TRUNCATED=1; _cleanup_stream; return 0
  fi
  if [ -z "$_reply" ] && [ "$_http_ok" = "1" ] && { [ "$_saw_done" = "1" ] || [ "$_saw_finish" = "1" ]; }; then
    CHAT_ERROR="模型响应缺少 choices[0].message.content（流式无正文）"
    _cleanup_stream; return 1
  fi
  _cleanup_stream
  return 2
}

# --- v6.5 tool calling -------------------------------------------------
# tools_lib.sh owns the tool registry/executor and per-tool switches
# (/data/webui/tools.conf); settings.conf tools_enabled (default 1) is
# the master switch here. _ai_tools_prepare sets AI_TOOLS_JSON to the
# OpenAI tools array and returns 0 only when tools should be offered.
_ai_load_tools() {
  command -v tool_exec >/dev/null 2>&1 && return 0
  [ -f "$AI_TOOLS_LIB" ] && . "$AI_TOOLS_LIB" 2>/dev/null
  command -v tool_exec >/dev/null 2>&1
}

_ai_tools_prepare() {
  AI_TOOLS_JSON=""
  [ "$(cfg "$AI_DIR/settings.conf" tools_enabled)" = "0" ] && return 1
  _ai_load_tools || return 1
  AI_TOOLS_JSON=$(tools_registry_json 2>/dev/null)
  case "$AI_TOOLS_JSON" in
    '[{'*'}]') return 0 ;;
    *) AI_TOOLS_JSON=""; return 1 ;;
  esac
}

# One non-streaming chat request. Uses caller globals _qd/_bd/_ed/_url/
# _proxy/_key; sets _code (HTTP) and returns curl's rc.
_ai_curl_once() {
  _cfgf=$(_ai_curl_cfg "$_proxy" "$_key")
  set -- -sS --proto =http,https --proto-redir =http,https --connect-timeout 10 -m 45 --max-filesize 1048576
  [ -n "$_cfgf" ] && set -- "$@" -K "$_cfgf"
  set -- "$@" -H "Content-Type: application/json" --data-binary "@$_qd" -o "$_bd" -w '%{http_code}' "$_url"
  _code=$("$CURL_BIN" "$@" 2>"$_ed")
  _crc2=$?
  [ -n "$_cfgf" ] && rm -f "$_cfgf"
  return $_crc2
}

ai_chat_run() {
  CHAT_OK=0; CHAT_REPLY=""; CHAT_ERROR=""; CHAT_NAME=""; CHAT_MODEL=""; CHAT_LATENCY=1
  CHAT_STREAMED=0; CHAT_FIRST_MS=0; CHAT_QUEUED=0; CHAT_SPOKEN=0; CHAT_TRUNCATED=0; CHAT_STOPPED=0
  CHAT_TOOLS_USED=""; CHAT_TOOLS_FALLBACK=0
  _aid="$1"; _msg="$2"; _hist="$3"; _sess="$4"
  ensure_ai_dirs
  case "$_aid" in ''|*[!A-Za-z0-9_-]*) CHAT_ERROR="无效的 Agent ID"; return 1 ;; esac
  _f="$AG_DIR/$_aid.conf"
  if [ ! -f "$_f" ]; then CHAT_ERROR="Agent 不存在: $_aid"; return 1; fi
  if [ "$(cfg "$_f" enabled)" != "1" ]; then CHAT_ERROR="该 Agent 已停用，请先在配置中启用"; return 1; fi
  _msg=$(printf '%s' "$_msg" | tr '\r\n' '  ' | sed 's/   */ /g; s/^ *//; s/ *$//')
  [ -z "$_msg" ] && { CHAT_ERROR="消息不能为空"; return 1; }
  _base=$(cfg "$_f" base_url)
  _model=$(cfg "$_f" model)
  _key=$(cfg "$_f" api_key)
  if [ -z "$_base" ] || [ -z "$_model" ]; then CHAT_ERROR="Agent 未配置完整（需要 base_url 与 model）"; return 1; fi
  case "$_base" in http://*|https://*) ;; *) CHAT_ERROR="base_url 必须以 http:// 或 https:// 开头"; return 1 ;; esac
  case "$_base" in *[[:space:]]*|*'?'*|*'#'*|*'"'*)
    CHAT_ERROR="base_url 不能含空格、?、# 或引号"; return 1 ;; esac
  _temp=$(cfg "$_f" temperature)
  _temp=$(printf '%s' "${_temp:-0.7}" | awk '{ v=$1+0; if (v<0) v=0; if (v>2) v=2; print v }')
  case "$_temp" in ''|*[!0-9.]*) _temp=0.7 ;; esac
  _maxt=$(num_or "$(cfg "$_f" max_tokens)" 400 32 4096)
  _prompt=""
  [ -f "$AG_DIR/$_aid.prompt" ] && _prompt=$(cat "$AG_DIR/$_aid.prompt" 2>/dev/null)

  _hist_json=""
  _hf=""
  if [ "$_sess" = "voice" ]; then
    _hf="$AI_DIR/history_${_aid}_voice.log"
    if [ -f "$_hf" ]; then
      _hist_json=$(tail -n 12 "$_hf" 2>/dev/null | awk '
        BEGIN { ORS = "" }
        /^user: / { role = "user"; content = substr($0, 7) }
        /^assistant: / { role = "assistant"; content = substr($0, 12) }
        !/^user: / && !/^assistant: / { next }
        {
          gsub(/\\/, "\\\\", content)
          gsub(/"/, "\\\"", content)
          gsub(/\t/, " ", content)
          printf "%s{\"role\":\"%s\",\"content\":\"%s\"}", (n++ ? "," : ""), role, content
        }')
    fi
  else
    # Caller-supplied history is untrusted JSON: keep only plain
    # user/assistant turns (no injected system/tool roles), cap count
    # and per-turn length, drop anything unparseable.
    _hist_json=$(printf '%s' "$_hist" | "$JQ" -c '
      if type != "array" then []
      else [ .[] | select(type == "object"
              and (.role == "user" or .role == "assistant")
              and (.content | type == "string"))
             | {role, content: .content[0:2000]} ] | .[-12:] end' 2>/dev/null)
    case "$_hist_json" in \[*\]) _hist_json=${_hist_json#[}; _hist_json=${_hist_json%]} ;;
      *) _hist_json="" ;; esac
  fi

  _tools_on=0; _tools_field=""
  if _ai_tools_prepare; then
    _tools_on=1
    _tools_field=",\"tools\":$AI_TOOLS_JSON,\"tool_choice\":\"auto\""
    _tool_hint='你可以调用工具操作这台音箱（查状态/IP、音量、播放控制、均衡预设、DTS模式、输出增益、红外场景、语音播报）。需要操作或查询设备时直接调用工具，不要假装已经执行；工具返回失败就如实告诉用户原因。'
    if [ -n "$_prompt" ]; then
      _prompt="$_prompt $_tool_hint"
    else
      _prompt="$_tool_hint"
    fi
  fi
  _msgs=""
  if [ -n "$_prompt" ]; then
    _msgs="{\"role\":\"system\",\"content\":\"$(printf '%s' "$_prompt" | jesc)\"}"
  fi
  if [ -n "$_hist_json" ] && [ "$_hist_json" != "[]" ]; then
    _msgs="${_msgs:+$_msgs,}$_hist_json"
  fi
  # _msgs_all is the mutable conversation for the tool loop: assistant
  # tool_calls messages and role=tool results get appended to it.
  _msgs_all="[${_msgs:+$_msgs,}{\"role\":\"user\",\"content\":\"$(printf '%s' "$_msg" | jesc)\"}]"
  _req="{\"model\":\"$(printf '%s' "$_model" | jesc)\",\"temperature\":$_temp,\"max_tokens\":$_maxt,\"messages\":$_msgs_all$_tools_field}"

  while [ "${_base%/}" != "$_base" ]; do _base=${_base%/}; done
  case "$_base" in
    */chat/completions) _url="$_base" ;;
    *) _url="$_base/chat/completions" ;;
  esac

  _qd=$(mktemp /tmp/ai_req.XXXXXX 2>/dev/null) || { CHAT_ERROR="无法创建临时文件"; return 1; }
  _bd=$(mktemp /tmp/ai_resp.XXXXXX 2>/dev/null) || { rm -f "$_qd"; CHAT_ERROR="无法创建临时文件"; return 1; }
  _ed=$(mktemp /tmp/ai_err.XXXXXX 2>/dev/null) || { rm -f "$_qd" "$_bd"; CHAT_ERROR="无法创建临时文件"; return 1; }
  _proxy=$(cfg "$AI_DIR/settings.conf" proxy)
  _want_stream=0
  if [ "$_sess" = "voice" ] && [ "${AI_STREAM_SPEAK:-1}" != "0" ] \
     && [ "$(cfg "$AI_DIR/settings.conf" stream_tts)" = "1" ] \
     && [ "$(cfg "$AI_DIR/settings.conf" tts_enabled)" = "1" ]; then
    _want_stream=1
  fi
  if [ "$_want_stream" = "1" ]; then
    printf '%s,"stream":true}' "${_req%\}}" > "$_qd" 2>/dev/null \
      || { CHAT_ERROR="无法写入临时请求文件"; return 1; }
    ai_chat_stream_attempt "$_qd" "$_url" "$_proxy" "$_key"
    _src=$?
    if [ "$_src" = "0" ]; then
      rm -f "$_qd"
      if [ "$_sess" = "voice" ] && [ -n "$_hf" ]; then
        _cl=$(printf '%s' "$_msg" | tr '\r\n' '  ')
        _cr=$(printf '%s' "$_reply" | tr '\r\n' '  ')
        {
          [ -f "$_hf" ] && tail -n 10 "$_hf" 2>/dev/null
          printf 'user: %s\nassistant: %s\n' "$_cl" "$_cr"
        } > "$_hf.tmp.$$" 2>/dev/null && mv "$_hf.tmp.$$" "$_hf" 2>/dev/null
      fi
      CHAT_OK=1; CHAT_REPLY="$_reply"
      CHAT_NAME=$(cfg "$_f" name); CHAT_MODEL="$_model"
      return 0
    elif [ "$_src" = "1" ]; then
      rm -f "$_qd"
      [ -n "$_reply" ] && CHAT_REPLY="$_reply"
      return 1
    fi
    # rc 2 = stream failed, rc 3 = model asked for a tool mid-stream;
    # both continue into the non-streaming path below.
    logger -t mico_ai_bridge "stream fallback to non-stream agent=$_aid rc=$_src" 2>/dev/null
  fi
  # Non-streaming path with the OpenAI function-calling loop: at most 3
  # rounds of tool execution; the 4th request carries no tools so the
  # model must answer in text. A model/endpoint that rejects tools
  # (HTTP 400/422, or an error mentioning tool/function) is retried once
  # without tools and tools stay off for the rest of this turn.
  _t0=$(now_ms); [ -z "$_t0" ] && _t0=0
  _reply=""; _round=0
  while :; do
    _with_tools=0
    [ "$_tools_on" = "1" ] && [ "$_round" -lt 3 ] && _with_tools=1
    if [ "$_with_tools" = "1" ]; then
      _req="{\"model\":\"$(printf '%s' "$_model" | jesc)\",\"temperature\":$_temp,\"max_tokens\":$_maxt,\"messages\":$_msgs_all$_tools_field}"
    else
      _req="{\"model\":\"$(printf '%s' "$_model" | jesc)\",\"temperature\":$_temp,\"max_tokens\":$_maxt,\"messages\":$_msgs_all}"
    fi
    printf '%s' "$_req" > "$_qd" 2>/dev/null || { CHAT_ERROR="无法写入临时请求文件"; return 1; }
    _ai_curl_once
    _rc=$?
    if [ "$_rc" -ne 0 ] || ! printf '%s' "$_code" | grep -qE '^2[0-9][0-9]$'; then
      _apierr=$("$JQ" -r '.error.message // .error // .message // empty' "$_bd" 2>/dev/null | head -c 300)
      if [ "$_with_tools" = "1" ] && [ "$CHAT_TOOLS_FALLBACK" = "0" ]; then
        _tool_reject=0
        case "$_code" in 400|422) _tool_reject=1 ;; esac
        case "$_apierr" in *[Tt]ool*|*[Ff]unction*) _tool_reject=1 ;; esac
        if [ "$_tool_reject" = "1" ]; then
          logger -t mico_ai_bridge "tools rejected http=$_code agent=$_aid, retry without tools" 2>/dev/null
          _tools_on=0; CHAT_TOOLS_FALLBACK=1
          continue
        fi
      fi
      _net=$(tr '\n' ' ' < "$_ed" 2>/dev/null | cut -c1-200)
      case "$_code" in
        401) _hint="API Key 无效或未授权 (HTTP 401)" ;;
        403) _hint="无权访问或余额不足 (HTTP 403)" ;;
        404) _hint="接口地址或模型不存在 (HTTP 404)" ;;
        429) _hint="请求过于频繁或额度不足 (HTTP 429)" ;;
        000|'') _hint="无法连接模型接口（设备需联网，或配置全局 HTTP 代理）" ;;
        *) _hint="模型接口返回错误 (HTTP $_code)" ;;
      esac
      _emsg="$_hint"
      if [ -n "$_apierr" ]; then
        _emsg="$_emsg：$_apierr"
      elif [ -n "$_net" ]; then
        _emsg="$_emsg：$_net"
      fi
      _t1=$(now_ms); [ -z "$_t1" ] && _t1=0
      CHAT_LATENCY=$(( _t1 - _t0 )); [ "$CHAT_LATENCY" -lt 1 ] && CHAT_LATENCY=1
      rm -f "$_qd" "$_bd" "$_ed"
      CHAT_ERROR="$_emsg"
      return 1
    fi
    _ntc=$("$JQ" -r '(.choices[0].message.tool_calls // []) | length' "$_bd" 2>/dev/null)
    case "$_ntc" in ''|*[!0-9]*) _ntc=0 ;; esac
    if [ "$_with_tools" = "1" ] && [ "$_ntc" -gt 0 ]; then
      # cap fan-out: a model returning dozens of tool_calls must not
      # execute them all (repeated next/announce/IR side effects)
      if [ "$_ntc" -gt 8 ]; then _ntc=8; fi
      _asst=$("$JQ" -c '.choices[0].message | .tool_calls = .tool_calls[0:8]' "$_bd" 2>/dev/null)
      if [ -z "$_asst" ]; then
        rm -f "$_qd" "$_bd" "$_ed"
        CHAT_ERROR="模型响应 tool_calls 解析失败"
        return 1
      fi
      _msgs_all="${_msgs_all%]},$_asst]"
      _i=0
      while [ "$_i" -lt "$_ntc" ]; do
        _tc_id=$("$JQ" -r ".choices[0].message.tool_calls[$_i].id // \"call_$_i\"" "$_bd" 2>/dev/null)
        _tc_name=$("$JQ" -r ".choices[0].message.tool_calls[$_i].function.name // empty" "$_bd" 2>/dev/null)
        _tc_args=$("$JQ" -r ".choices[0].message.tool_calls[$_i].function.arguments // \"{}\"
          | if type == \"string\" then . else tojson end" "$_bd" 2>/dev/null)
        [ -z "$_tc_args" ] && _tc_args='{}'
        case "$_tc_name" in
          ''|*[!A-Za-z0-9_-]*)
            _tc_out='{"ok":false,"error":"tool_calls 缺少合法的 function.name"}'
            ;;
          *)
            _tc_out=$(tool_exec "$_tc_name" "$_tc_args" 2>/dev/null | head -1)
            [ -z "$_tc_out" ] && _tc_out='{"ok":false,"error":"工具执行无输出"}'
            CHAT_TOOLS_USED="${CHAT_TOOLS_USED:+$CHAT_TOOLS_USED,}$_tc_name"
            logger -t mico_ai_bridge "tool_exec $_tc_name -> $(printf '%s' "$_tc_out" | cut -c1-120)" 2>/dev/null
            ;;
        esac
        _msgs_all="${_msgs_all%]},{\"role\":\"tool\",\"tool_call_id\":\"$(printf '%s' "$_tc_id" | jesc)\",\"content\":\"$(printf '%s' "$_tc_out" | jesc)\"}]"
        _i=$(( _i + 1 ))
      done
      _round=$(( _round + 1 ))
      continue
    fi
    _reply=$("$JQ" -r '(.choices[0].message.content // empty)' "$_bd" 2>/dev/null)
    _reply=$(printf '%s' "$_reply" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    break
  done
  _t1=$(now_ms); [ -z "$_t1" ] && _t1=0
  CHAT_LATENCY=$(( _t1 - _t0 ))
  [ "$CHAT_LATENCY" -lt 1 ] && CHAT_LATENCY=1
  if [ -n "$CHAT_TOOLS_USED" ]; then
    # Final answer after tool execution still needs speaking even if a
    # streaming attempt queued a sentence before asking for the tool.
    CHAT_QUEUED=0; CHAT_STREAMED=0
  fi
  if [ -z "$_reply" ]; then
    _pv=$(head -c 220 "$_bd" 2>/dev/null | tr '\n' ' ')
    rm -f "$_qd" "$_bd" "$_ed"
    CHAT_ERROR="模型响应缺少 choices[0].message.content：$_pv"
    return 1
  fi
  rm -f "$_qd" "$_bd" "$_ed"

  if [ "$_sess" = "voice" ] && [ -n "$_hf" ]; then
    _cl=$(printf '%s' "$_msg" | tr '\r\n' '  ')
    _cr=$(printf '%s' "$_reply" | tr '\r\n' '  ')
    {
      [ -f "$_hf" ] && tail -n 10 "$_hf" 2>/dev/null
      printf 'user: %s\nassistant: %s\n' "$_cl" "$_cr"
    } > "$_hf.tmp.$$" 2>/dev/null && mv "$_hf.tmp.$$" "$_hf" 2>/dev/null
  fi

  CHAT_OK=1
  CHAT_REPLY="$_reply"
  CHAT_NAME=$(cfg "$_f" name)
  CHAT_MODEL="$_model"
  return 0
}

ai_chat_core() {
  if ! ai_chat_run "$1" "$2" "$3" "$4"; then
    err_json "$CHAT_ERROR"
    return 1
  fi
  _tu_arr=""
  _ot="$IFS"; IFS=','; set -f
  for _tu in $CHAT_TOOLS_USED; do
    [ -z "$_tu" ] && continue
    _tu_arr="${_tu_arr:+$_tu_arr,}\"$_tu\""
  done
  set +f; IFS="$_ot"
  printf '{"ok":true,"data":{"agent":"%s","name":"%s","model":"%s","reply":"%s","latency_ms":%s,"tools_used":[%s]}}' \
    "$1" "$(printf '%s' "$CHAT_NAME" | jesc)" "$(printf '%s' "$CHAT_MODEL" | jesc)" \
    "$(printf '%s' "$CHAT_REPLY" | jesc)" "$CHAT_LATENCY" "$_tu_arr"
  return 0
}


ai_control_intent() {
  case "$1" in
    *开灯*|*关灯*|*打开空调*|*关闭空调*|*调到*度*|*音量*|*大声点*|*小声点*|*播放*|*暂停*|*下一首*|*上一首*|*闹钟*|*定时*|*打开窗帘*|*关闭窗帘*|*扫地机*|*热水器*) return 0 ;;
    *) return 1 ;;
  esac
}
ai_switch_command() { # sets SW_AGENT, returns 0 if pure switch command
  SW_AGENT=""
  case "$1" in *切换*|*换到*|*转到*|*用*模型*|*进入*对话*) ;; *) return 1 ;; esac
  [ "${#1}" -gt 60 ] && return 1
  route_lookup "$1"
  [ -n "$R_AGENT" ] || return 1
  SW_AGENT="$R_AGENT"; return 0
}

# --- Local IP / Web后台 address query (no LLM, works with AI switch off) ---
# Called by mico_ai_bridge before its enabled gate, and again at the top of
# voice_pipeline for direct/api callers. Prints {"handled":false} when the
# utterance is not this command; on a match it speaks the current IP + Web
# address via stock TTS and prints handled:true JSON. Never touches the
# conversation session. $2=1 is simulate mode (no TTS, no native interrupt).
local_net_query_try() {
  _ln_raw="$1"
  _ln_sim="${2:-0}"
  # Normalize: drop spaces/punctuation, lowercase ASCII (IP -> ip), strip wake words
  # (per-char sed subs below: a bracket class would byte-mangle UTF-8 on busybox)
  _ln_t=$(printf '%s' "$_ln_raw" | tr 'A-Z' 'a-z' | tr -d ' \t\r\n' \
    | sed 's/。//g; s/！//g; s/？//g; s/，//g; s/、//g; s/：//g; s/；//g; s/[!?,:;.]//g; s/^小爱同学//; s/^小爱//')
  # Short commands only; long sentences are conversation, not this command
  if [ -z "$_ln_t" ] || [ "${#_ln_t}" -gt 60 ]; then
    printf '{"ok":true,"handled":false}'
    return 0
  fi
  # Not about this device / not a plain ask: leave to native/LLM
  case "$_ln_t" in
    *路由器*|*网关*|*手机*|*电脑*|*打印机*|*怎么改*|*修改*|*设置*|*为什么*)
      printf '{"ok":true,"handled":false}'
      return 0
      ;;
  esac
  case "$_ln_t" in
    *后台地址*|*管理地址*|*网页地址*|*登录地址*|*web地址*|*后台是多少*|\
    *管理页面*|*网页后台*|*ip地址*|*ip是多少*|*你的ip*|*爱皮地址*|*爱屁地址*)
      ;;
    *)
      printf '{"ok":true,"handled":false}'
      return 0
      ;;
  esac
  # TTS master off: do not swallow the query silently, let native answer
  if [ "$_ln_sim" != "1" ] && [ "$(cfg "$AI_DIR/settings.conf" tts_enabled)" = "0" ]; then
    printf '{"ok":true,"handled":false}'
    return 0
  fi
  if [ -f /usr/libexec/webui/net_lib.sh ]; then
    . /usr/libexec/webui/net_lib.sh
  fi
  if ! command -v net_announce_text >/dev/null 2>&1; then
    printf '{"ok":true,"handled":false}'
    return 0
  fi
  _ln_ip=$(net_current_ip)
  case "$_ln_ip" in ''|0.0.0.0|169.254.*) _ln_ip="" ;; esac
  _ln_text=$(net_announce_text "$_ln_ip" query)
  _ln_url=""
  [ -n "$_ln_ip" ] && _ln_url=$(net_web_url "$_ln_ip")
  _ln_spoken=false
  if [ "$_ln_sim" != "1" ]; then
    # Same native-interrupt as the switch command: brief, and only when the
    # parallel/interrupt settings allow it; then one short TTS sentence.
    ai_interrupt_native >/dev/null 2>&1
    _ln_tts=$(ai_speak_do "$_ln_text" 2>/dev/null)
    case "$_ln_tts" in *'"spoken":true'*) _ln_spoken=true ;; esac
  fi
  printf '{"ok":true,"handled":true,"action":"local_net","query":"%s","ip":"%s","web_url":"%s","reply":"%s","tts":{"spoken":%s},"session":{"active":false}}' \
    "$(printf '%s' "$_ln_raw" | jesc)" "$_ln_ip" "$_ln_url" \
    "$(printf '%s' "$_ln_text" | jesc)" "$_ln_spoken"
  return 0
}

# --- v6.5 local intent rules -------------------------------------------
# Explicit speaker commands are matched locally and executed through
# tool_exec without calling the model (no tokens, works when the model
# endpoint is down). Only unambiguous short commands match: questions
# and "播放<歌名>" style requests fall through to native/model as before.
# ai_intent_match <text> [trigger] sets INTENT_TOOL / INTENT_ARGS.

_ai_cn_num() { # Chinese numeral 0-999 (零一二三四五六七八九十百两) -> digits
  printf '%s' "$1" | LC_ALL=C awk '
    BEGIN {
      d["\351\233\266"]=0; d["\344\270\200"]=1; d["\344\272\214"]=2
      d["\344\270\211"]=3; d["\345\233\233"]=4; d["\344\272\224"]=5
      d["\345\205\255"]=6; d["\344\270\203"]=7; d["\345\205\253"]=8
      d["\344\271\235"]=9; d["\344\270\244"]=2
      ten="\345\215\201"; hun="\347\231\276"
    }
    {
      s=$0; n=length(s)
      if (n==0 || n%3!=0) exit 1
      total=0; last=-1
      for (i=1; i<=n; i+=3) {
        c=substr(s,i,3)
        if (c in d) { last=d[c] }
        else if (c==ten) { total+=(last<0?1:last)*10; last=-1 }
        else if (c==hun) { total+=(last<0?1:last)*100; last=-1 }
        else exit 1
      }
      if (last>=0) total+=last
      print total
    }'
}

_ai_num_prefix() { # leading Arabic or Chinese number in $1 -> digits or empty
  _np_s="$1"
  case "$_np_s" in 百分之*) _np_s=${_np_s#百分之} ;; esac
  case "$_np_s" in
    [0-9]*)
      printf '%s' "$_np_s" | sed 's/^\([0-9][0-9]*\).*/\1/'
      return 0
      ;;
  esac
  _np_cn=$(printf '%s' "$_np_s" | LC_ALL=C awk '
    BEGIN {
      ok["\351\233\266"]=1; ok["\344\270\200"]=1; ok["\344\272\214"]=1
      ok["\344\270\211"]=1; ok["\345\233\233"]=1; ok["\344\272\224"]=1
      ok["\345\205\255"]=1; ok["\344\270\203"]=1; ok["\345\205\253"]=1
      ok["\344\271\235"]=1; ok["\344\270\244"]=1
      ok["\345\215\201"]=1; ok["\347\231\276"]=1
    }
    {
      s=$0; out=""
      for (i=1; i+2<=length(s); i+=3) {
        c=substr(s,i,3)
        if (!(c in ok)) break
        out=out c
      }
      printf "%s", out
    }')
  [ -n "$_np_cn" ] && _ai_cn_num "$_np_cn"
  return 0
}

ai_intent_match() {
  INTENT_TOOL=""; INTENT_ARGS=""
  _im_t=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -d ' \t\r\n' \
    | sed 's/。//g; s/！//g; s/？//g; s/，//g; s/、//g; s/：//g; s/；//g; s/[!?,:;.]//g')
  if [ -n "${2:-}" ]; then
    case "$_im_t" in "$2"*) _im_t=${_im_t#"$2"} ;; esac
  fi
  case "$_im_t" in 小爱同学*) _im_t=${_im_t#小爱同学} ;; 小爱*) _im_t=${_im_t#小爱} ;; esac
  # strip filler prefixes/suffixes repeatedly (请帮我暂停一下吧 -> 暂停)
  _im_changed=1
  while [ "$_im_changed" = "1" ]; do
    _im_changed=0
    case "$_im_t" in
      请帮我*) _im_t=${_im_t#请帮我}; _im_changed=1 ;;
      麻烦你*) _im_t=${_im_t#麻烦你}; _im_changed=1 ;;
      帮我*)   _im_t=${_im_t#帮我};   _im_changed=1 ;;
      请*)     _im_t=${_im_t#请};     _im_changed=1 ;;
      把*)     _im_t=${_im_t#把};     _im_changed=1 ;;
    esac
    case "$_im_t" in
      *一下) _im_t=${_im_t%一下}; _im_changed=1 ;;
      *吧)   _im_t=${_im_t%吧};   _im_changed=1 ;;
      *啊)   _im_t=${_im_t%啊};   _im_changed=1 ;;
      *呀)   _im_t=${_im_t%呀};   _im_changed=1 ;;
    esac
  done
  [ -z "$_im_t" ] && return 1
  [ "${#_im_t}" -gt 90 ] && return 1
  case "$_im_t" in
    *为什么*|*怎么回事*|*是不是*|*有没有*) return 1 ;;
  esac

  # IP / 后台地址 (local_net_query_try normally catches this first)
  case "$_im_t" in
    *ip地址*|*ip是多少*|*你的ip*|*后台地址*|*管理地址*|*网页地址*|*web地址*|*爱皮地址*|*爱屁地址*)
      INTENT_TOOL=get_ip; INTENT_ARGS='{}'; return 0 ;;
  esac

  # volume: absolute, max/min, relative
  case "$_im_t" in
    *大声点*|*大声一点*|*声音大一点*|*音量大一点*|*音量调大*|*调大音量*|*音量加大*)
      INTENT_TOOL=set_volume; INTENT_ARGS='{"delta":10}'; return 0 ;;
    *小声点*|*小声一点*|*声音小一点*|*音量小一点*|*音量调小*|*调小音量*|*音量减小*)
      INTENT_TOOL=set_volume; INTENT_ARGS='{"delta":-10}'; return 0 ;;
    *音量最大*|*音量调到最大*|*音量开到最大*)
      INTENT_TOOL=set_volume; INTENT_ARGS='{"volume":100}'; return 0 ;;
    *音量最小*|*音量调到最小*)
      INTENT_TOOL=set_volume; INTENT_ARGS='{"volume":0}'; return 0 ;;
  esac
  case "$_im_t" in
    *音量*)
      _im_rest=${_im_t##*音量}
      case "$_im_rest" in
        调到*) _im_rest=${_im_rest#调到} ;;
        调至*) _im_rest=${_im_rest#调至} ;;
        设置为*) _im_rest=${_im_rest#设置为} ;;
        设为*) _im_rest=${_im_rest#设为} ;;
        改到*) _im_rest=${_im_rest#改到} ;;
        开到*) _im_rest=${_im_rest#开到} ;;
        调*)   _im_rest=${_im_rest#调} ;;
        到*)   _im_rest=${_im_rest#到} ;;
        为*)   _im_rest=${_im_rest#为} ;;
      esac
      _im_num=$(_ai_num_prefix "$_im_rest")
      case "$_im_num" in ''|*[!0-9]*) return 1 ;; esac
      [ "$_im_num" -gt 100 ] && _im_num=100
      INTENT_TOOL=set_volume; INTENT_ARGS="{\"volume\":$_im_num}"
      return 0
      ;;
  esac

  # DTS: explicit dts word, or bare stock mode names
  case "$_im_t" in
    *dts*)
      case "$_im_t" in
        *关闭*|*关掉*|*关了*|*dts关*)
          INTENT_TOOL=set_dts_mode; INTENT_ARGS='{"enabled":false}'; return 0 ;;
        *澎湃*) INTENT_TOOL=set_dts_mode; INTENT_ARGS='{"mode":2}'; return 0 ;;
        *清澈*) INTENT_TOOL=set_dts_mode; INTENT_ARGS='{"mode":1}'; return 0 ;;
        *温和*) INTENT_TOOL=set_dts_mode; INTENT_ARGS='{"mode":0}'; return 0 ;;
        *模式0*) INTENT_TOOL=set_dts_mode; INTENT_ARGS='{"mode":0}'; return 0 ;;
        *模式1*) INTENT_TOOL=set_dts_mode; INTENT_ARGS='{"mode":1}'; return 0 ;;
        *模式2*) INTENT_TOOL=set_dts_mode; INTENT_ARGS='{"mode":2}'; return 0 ;;
        *打开*|*开启*|*开开*|*dts开*)
          INTENT_TOOL=set_dts_mode; INTENT_ARGS='{"enabled":true}'; return 0 ;;
      esac
      return 1
      ;;
    *清澈人声*|*澎湃低音*|*温和模式*)
      case "$_im_t" in
        *模式*|*音效*|*切换*|*换到*|*调到*|清澈人声|澎湃低音)
          case "$_im_t" in
            *清澈人声*) INTENT_ARGS='{"mode":1}' ;;
            *澎湃低音*) INTENT_ARGS='{"mode":2}' ;;
            *)          INTENT_ARGS='{"mode":0}' ;;
          esac
          INTENT_TOOL=set_dts_mode; return 0
          ;;
      esac
      ;;
  esac

  # EQ presets: 均衡/eq context, or bare preset names with switch context
  _im_eq_ctx=0
  case "$_im_t" in *均衡*|*eq*) _im_eq_ctx=1 ;; esac
  if [ "$_im_eq_ctx" = "0" ]; then
    case "$_im_t" in
      *人声增强*|*低音增强*|*明亮高音*|*柔和夜间*|*原厂调音*)
        case "$_im_t" in
          *切换*|*模式*|*预设*|*调到*|*换到*|人声增强|低音增强|明亮高音|柔和夜间|原厂调音)
            _im_eq_ctx=1 ;;
        esac
        ;;
    esac
  fi
  if [ "$_im_eq_ctx" = "1" ]; then
    case "$_im_t" in
      *专业低音*) INTENT_ARGS='{"preset":"bass_pro"}' ;;
      *专业人声*) INTENT_ARGS='{"preset":"vocal_pro"}' ;;
      *专业明亮*) INTENT_ARGS='{"preset":"bright_pro"}' ;;
      *专业柔和*|*专业夜间*) INTENT_ARGS='{"preset":"warm_pro"}' ;;
      *专业原厂*) INTENT_ARGS='{"preset":"stock_pro"}' ;;
      *人声*) INTENT_ARGS='{"preset":"vocal"}' ;;
      *低音*) INTENT_ARGS='{"preset":"bass"}' ;;
      *明亮*) INTENT_ARGS='{"preset":"bright"}' ;;
      *柔和*|*夜间*) INTENT_ARGS='{"preset":"warm"}' ;;
      *原厂*) INTENT_ARGS='{"preset":"stock"}' ;;
      *) return 1 ;;
    esac
    INTENT_TOOL=set_eq_preset
    return 0
  fi

  # media: exact commands only, so 播放周杰伦的歌 falls through
  case "$_im_t" in
    暂停|暂停播放|先暂停)
      INTENT_TOOL=media_control; INTENT_ARGS='{"action":"pause"}'; return 0 ;;
    播放|开始播放|继续播放|接着播放|恢复播放|继续放|接着放)
      INTENT_TOOL=media_control; INTENT_ARGS='{"action":"play"}'; return 0 ;;
    停止|停止播放|别放|别播|停止音乐)
      INTENT_TOOL=media_control; INTENT_ARGS='{"action":"stop"}'; return 0 ;;
    下一首|下一曲|切歌|换一首|换首歌|下首歌)
      INTENT_TOOL=media_control; INTENT_ARGS='{"action":"next"}'; return 0 ;;
    上一首|上一曲|上首歌)
      INTENT_TOOL=media_control; INTENT_ARGS='{"action":"prev"}'; return 0 ;;
  esac
  return 1
}

# Confirmation sentence for a local tool result (also used in simulate).
_ai_tool_reply() { # <tool> <tool_exec_json>
  _tr_tool="$1"; _tr_out="$2"
  _tr_ok=$(printf '%s' "$_tr_out" | "$JQ" -r 'if .ok then 1 else 0 end' 2>/dev/null)
  if [ "$_tr_ok" != "1" ]; then
    _tr_err=$(printf '%s' "$_tr_out" | "$JQ" -r '.error // "执行失败"' 2>/dev/null)
    printf '没成功，%s' "$_tr_err"
    return 0
  fi
  case "$_tr_tool" in
    set_volume)
      printf '音量已调到%s' "$(printf '%s' "$_tr_out" | "$JQ" -r '.result.volume // ""' 2>/dev/null)" ;;
    media_control)
      case "$(printf '%s' "$_tr_out" | "$JQ" -r '.result.action // ""' 2>/dev/null)" in
        play)  printf '%s' '开始播放' ;;
        pause) printf '%s' '已暂停' ;;
        stop)  printf '%s' '已停止播放' ;;
        next)  printf '%s' '下一首' ;;
        prev)  printf '%s' '上一首' ;;
        *)     printf '%s' '好的' ;;
      esac ;;
    set_eq_preset)
      printf '均衡已切换到%s' "$(printf '%s' "$_tr_out" | "$JQ" -r '.result.name // .result.preset // ""' 2>/dev/null)" ;;
    set_dts_mode)
      if [ "$(printf '%s' "$_tr_out" | "$JQ" -r '.result.enabled' 2>/dev/null)" = "true" ]; then
        printf 'DTS已切换到%s' "$(printf '%s' "$_tr_out" | "$JQ" -r '.result.mode_name // ""' 2>/dev/null)"
      else
        printf '%s' 'DTS已关闭'
      fi ;;
    set_gain)
      printf '输出增益已设为%s分贝' "$(printf '%s' "$_tr_out" | "$JQ" -r '.result.db // ""' 2>/dev/null)" ;;
    get_ip)
      _tr_ip=$(printf '%s' "$_tr_out" | "$JQ" -r '.result.ip // ""' 2>/dev/null)
      if command -v net_announce_text >/dev/null 2>&1; then
        net_announce_text "$_tr_ip" query
      else
        printf '我的IP地址是%s，后台地址是%s，浏览器打开即可登录' \
          "$_tr_ip" "$(printf '%s' "$_tr_out" | "$JQ" -r '.result.web_url // ""' 2>/dev/null)"
      fi ;;
    ir_send_scene)
      printf '红外场景%s已执行' "$(printf '%s' "$_tr_out" | "$JQ" -r '.result.name // ""' 2>/dev/null)" ;;
    announce)
      printf '%s' '' ;;
    *)
      printf '%s' '好的' ;;
  esac
}

# voice_pipeline entry: prints {"handled":false} to fall through to the
# normal native/model routing, or a handled:true local_tool result.
# Simulate mode ($2=1) only matches and reports; it never executes or
# speaks, so the WebUI pipeline simulator stays side-effect free.
ai_local_intent_try() { # <text> <sim> [trigger]
  _lt_text="$1"; _lt_sim="${2:-0}"; _lt_trig="${3:-}"
  if [ "$(cfg "$AI_DIR/settings.conf" tools_enabled)" = "0" ]; then
    printf '{"ok":true,"handled":false}'
    return 0
  fi
  if ! _ai_load_tools; then
    printf '{"ok":true,"handled":false}'
    return 0
  fi
  if ! ai_intent_match "$_lt_text" "$_lt_trig"; then
    printf '{"ok":true,"handled":false}'
    return 0
  fi
  if ! tools_enabled_check "$INTENT_TOOL"; then
    printf '{"ok":true,"handled":false}'
    return 0
  fi
  _lt_qe=$(printf '%s' "$_lt_text" | jesc)
  if [ "$_lt_sim" = "1" ]; then
    printf '{"ok":true,"handled":true,"action":"local_tool","query":"%s","tool":"%s","args":%s,"tool_ok":false,"result":null,"error":"","reply":"（模拟）将执行工具 %s","tts":{"spoken":false},"simulated":true}' \
      "$_lt_qe" "$INTENT_TOOL" "$INTENT_ARGS" "$INTENT_TOOL"
    return 0
  fi
  # Stop the native assistant from also acting on the same utterance.
  ai_interrupt_native >/dev/null 2>&1
  _lt_out=$(tool_exec "$INTENT_TOOL" "$INTENT_ARGS" 2>/dev/null | head -1)
  [ -z "$_lt_out" ] && _lt_out='{"ok":false,"error":"工具执行无输出"}'
  _lt_ok=$(printf '%s' "$_lt_out" | "$JQ" -r 'if .ok then 1 else 0 end' 2>/dev/null)
  _lt_result=$(printf '%s' "$_lt_out" | "$JQ" -c '.result // null' 2>/dev/null)
  [ -z "$_lt_result" ] && _lt_result=null
  _lt_err=$(printf '%s' "$_lt_out" | "$JQ" -r '.error // ""' 2>/dev/null)
  _lt_reply=$(_ai_tool_reply "$INTENT_TOOL" "$_lt_out")
  _lt_spoken=false
  if [ -n "$_lt_reply" ] && [ "$(cfg "$AI_DIR/settings.conf" tts_enabled)" = "1" ]; then
    _lt_tts=$(ai_speak_do "$_lt_reply" 2>/dev/null)
    case "$_lt_tts" in *'"spoken":true'*) _lt_spoken=true ;; esac
  fi
  _lt_okb=false; [ "$_lt_ok" = "1" ] && _lt_okb=true
  logger -t mico_ai_bridge "local_tool $INTENT_TOOL ok=$_lt_okb" 2>/dev/null
  printf '{"ok":true,"handled":true,"action":"local_tool","query":"%s","tool":"%s","args":%s,"tool_ok":%s,"result":%s,"error":"%s","reply":"%s","tts":{"spoken":%s},"simulated":false}' \
    "$_lt_qe" "$INTENT_TOOL" "$INTENT_ARGS" "$_lt_okb" "$_lt_result" \
    "$(printf '%s' "$_lt_err" | jesc)" "$(printf '%s' "$_lt_reply" | jesc)" "$_lt_spoken"
  return 0
}

voice_pipeline() {
  _vt="$1"
  _sim="${2:-0}"
  ensure_ai_dirs
  _vt=$(printf '%s' "$_vt" | tr '\r\n' '  ' | sed 's/   */ /g; s/^ *//; s/ *$//')
  _qe=$(printf '%s' "$_vt" | jesc)
  # Local IP/后台地址 command first: no LLM, no session, answers even with
  # the AI master switch off (bridge normally intercepts it earlier).
  _ln_res=$(local_net_query_try "$_vt" "$_sim" 2>/dev/null)
  case "$_ln_res" in
    *'"handled":true'*) printf '%s' "$_ln_res"; return 0 ;;
  esac
  if [ "$(cfg "$AI_DIR/settings.conf" enabled)" != "1" ]; then
    printf '{"ok":true,"action":"disabled","query":"%s","reason":"AI 语音未启用"}' "$_qe"
    return 0
  fi
  if stop_words_match "$_vt"; then
    [ "$_sim" != "1" ] && ai_stop_all
    printf '{"ok":true,"action":"stop","query":"%s","matched_word":"%s","session_cleared":true,"tts":{"spoken":false}}' \
      "$_qe" "$(printf '%s' "$STOP_WORD" | jesc)"
    return 0
  fi

  _pm=$(cfg "$AI_DIR/settings.conf" parallel_mode); [ -z "$_pm" ] && _pm=1
  _ct=$(num_or "$(cfg "$AI_DIR/settings.conf" conversation_timeout)" 20 0 600)
  _resident=$(cfg "$AI_DIR/settings.conf" conversation_resident)
  [ "$_pm" = "1" ] || { _ct=0; _resident=0; }
  _sess_to="$_ct"; [ "$_resident" = "1" ] && _sess_to=0
  _use_agent=""; _use_trig=""; _in_sess=0
  if ai_switch_command "$_vt"; then
    [ "$_sim" != "1" ] && ai_session_set "$SW_AGENT" "switch" "$_sess_to"
    _swname=$(cfg "$AG_DIR/$SW_AGENT.conf" name); [ -z "$_swname" ] && _swname="$SW_AGENT"
    if [ "$_sim" != "1" ] && [ "$(cfg "$AI_DIR/settings.conf" tts_enabled)" = "1" ]; then
      ai_interrupt_native >/dev/null 2>&1
      ai_speak_do "已切换到${_swname}，请讲" >/dev/null 2>&1
    fi
    printf '{"ok":true,"action":"switch","query":"%s","agent":"%s","name":"%s","session":{"active":true,"agent":"%s","left":%s}}' \
      "$_qe" "$SW_AGENT" "$(printf '%s' "$_swname" | jesc)" "$SW_AGENT" "$_sess_to"
    return 0
  fi
  # v6.5 local intent: explicit speaker commands (音量/暂停/播放/下一首/
  # EQ预设/DTS模式/IP) run through tool_exec locally, no model call.
  # Placed before intent_passthrough so whitelisted commands are not
  # handed to the native assistant when AI + tools are enabled; anything
  # not matched falls through to the existing native/model routing.
  route_lookup "$_vt"
  _lt_route_agent="$R_AGENT"; _lt_route_trig="$R_TRIGGER"
  _lt_sess_agent=""
  if { [ "$_ct" -gt 0 ] || [ "$_resident" = "1" ]; } && ai_session_get; then
    _lt_sess_agent="$SESS_AGENT"
  fi
  _lt_res=$(ai_local_intent_try "$_vt" "$_sim" "$_lt_route_trig" 2>/dev/null)
  case "$_lt_res" in
    *'"handled":true'*)
      # A bare local command must not start an AI conversation by
      # itself: only refresh a session that a trigger word or an
      # already-active conversation owns.
      _lt_sess_active=false; _lt_sess_agent_out=""; _lt_sess_left=0
      if [ "$_sim" != "1" ] && { [ "$_ct" -gt 0 ] || [ "$_resident" = "1" ]; }; then
        if [ -n "$_lt_route_agent" ]; then
          if ai_session_set "$_lt_route_agent" "$_lt_route_trig" "$_sess_to"; then
            _lt_sess_active=true; _lt_sess_agent_out="$_lt_route_agent"; _lt_sess_left="$_sess_to"
          fi
        elif [ -n "$_lt_sess_agent" ]; then
          if ai_session_set "$_lt_sess_agent" "(local_tool)" "$_sess_to"; then
            _lt_sess_active=true; _lt_sess_agent_out="$_lt_sess_agent"; _lt_sess_left="$_sess_to"
          fi
        fi
      fi
      printf '%s,"session":{"active":%s,"agent":"%s","left":%s}}' \
        "${_lt_res%\}}" "$_lt_sess_active" "$_lt_sess_agent_out" "$_lt_sess_left"
      return 0
      ;;
  esac
  if [ "$(cfg "$AI_DIR/settings.conf" intent_passthrough)" = "1" ] && ai_control_intent "$_vt"; then
    route_lookup "$_vt"
    if [ -z "$R_AGENT" ]; then
      printf '{"ok":true,"action":"native","query":"%s","reason":"控制类指令穿透原厂"}' "$_qe"
      return 0
    fi
  fi
  if { [ "$_ct" -gt 0 ] || [ "$_resident" = "1" ]; } && ai_session_get; then
    _in_sess=1
    if ai_exit_words_match "$_vt"; then
      [ "$_sim" != "1" ] && ai_session_clear
      printf '{"ok":true,"action":"exit_session","query":"%s","matched_word":"%s","message":"已退出连续对话","tts":{"spoken":false}}' \
        "$_qe" "$(printf '%s' "$EXIT_WORD" | jesc)"
      return 0
    fi
    route_lookup "$_vt"
    if [ -n "$R_AGENT" ] && [ "$R_AGENT" != "$SESS_AGENT" ]; then
      _use_agent="$R_AGENT"; _use_trig="$R_TRIGGER"
    else
      _use_agent="$SESS_AGENT"
      _use_trig="${R_AGENT:+$R_TRIGGER}"
      [ -z "$_use_trig" ] && _use_trig="(连续对话:${SESS_TRIGGER})"
    fi
  else
    route_lookup "$_vt"
    if [ -z "$R_AGENT" ]; then
      printf '{"ok":true,"action":"native","query":"%s","reason":"未命中任何唤醒词/触发词，交由原厂小爱"}' "$_qe"
      return 0
    fi
    _use_agent="$R_AGENT"; _use_trig="$R_TRIGGER"
  fi

  _interrupted=false
  if [ "$_sim" != "1" ]; then
    if ai_interrupt_native; then _interrupted=true; fi
  fi

  AI_STREAM_SPEAK=1; [ "$_sim" = "1" ] && AI_STREAM_SPEAK=0
  export AI_STREAM_SPEAK
  if ! ai_chat_run "$_use_agent" "$_vt" "[]" voice; then
    if [ "${CHAT_STOPPED:-0}" = "1" ]; then
      printf '{"ok":true,"action":"stop","query":"%s","agent":"%s","session_cleared":true,"tts":{"spoken":false,"stream":true,"sentences":%s}}' \
        "$_qe" "$_use_agent" "${CHAT_SPOKEN:-0}"
      return 0
    fi
    _fb=$(cfg "$AI_DIR/settings.conf" fallback_agent)
    case "$_fb" in *[!A-Za-z0-9_-]*) _fb="" ;; esac
    # Never re-run the turn on the fallback agent after the primary
    # already executed tools or spoke streamed sentences: side effects
    # (next track, volume delta, announce) would happen twice.
    if [ -n "$CHAT_TOOLS_USED" ] || [ "${CHAT_QUEUED:-0}" -gt 0 ]; then _fb=""; fi
    if [ -n "$_fb" ] && [ "$_fb" != "$_use_agent" ] && [ -f "$AG_DIR/$_fb.conf" ]; then
      if ai_chat_run "$_fb" "$_vt" "[]" voice; then
        _use_agent="$_fb"; _use_trig="$_use_trig(fallback)"
      elif [ "${CHAT_STOPPED:-0}" = "1" ]; then
        printf '{"ok":true,"action":"stop","query":"%s","agent":"%s","session_cleared":true,"tts":{"spoken":false,"stream":true,"sentences":%s}}' \
          "$_qe" "$_fb" "${CHAT_SPOKEN:-0}"
        return 0
      else
        printf '{"ok":false,"action":"error","query":"%s","agent":"%s","trigger":"%s","parallel":true,"error":"%s"}' \
      "$_qe" "$_use_agent" "$(printf '%s' "$_use_trig" | jesc)" "$(printf '%s' "$CHAT_ERROR" | jesc)"
        return 1
      fi
    else
      printf '{"ok":false,"action":"error","query":"%s","agent":"%s","trigger":"%s","parallel":true,"error":"%s"}' \
        "$_qe" "$_use_agent" "$(printf '%s' "$_use_trig" | jesc)" "$(printf '%s' "$CHAT_ERROR" | jesc)"
      return 1
    fi
  fi

  _sess_active=false; _sess_left=0
  if [ "$_sim" != "1" ] && { [ "$_ct" -gt 0 ] || [ "$_resident" = "1" ]; }; then
    if ai_session_set "$_use_agent" "$_use_trig" "$_sess_to"; then
      _sess_active=true; _sess_left="$_sess_to"
    fi
  fi

  _tts_json='{"spoken":false,"skipped":true}'
  _stream_b=false; [ "${CHAT_STREAMED:-0}" = "1" ] && _stream_b=true
  _trunc_b=false; [ "${CHAT_TRUNCATED:-0}" = "1" ] && _trunc_b=true
  if [ "${CHAT_QUEUED:-0}" -gt 0 ]; then
    _spoken_b=false; [ "${CHAT_SPOKEN:-0}" -gt 0 ] && _spoken_b=true
    _tts_json=$(printf '{"spoken":%s,"stream":true,"sentences":%s,"queued":%s,"first_sentence_ms":%s,"truncated":%s}' \
      "$_spoken_b" "${CHAT_SPOKEN:-0}" "${CHAT_QUEUED:-0}" "${CHAT_FIRST_MS:-0}" "$_trunc_b")
  elif [ "$_sim" = "1" ]; then
    # Simulate must stay side-effect free: never speak the reply.
    _tts_json='{"spoken":false,"skipped":true,"simulated":true}'
  elif [ "$(cfg "$AI_DIR/settings.conf" tts_enabled)" = "1" ]; then
    _tts_raw=$(ai_speak_do "$CHAT_REPLY" 2>/dev/null | head -1)
    case "$_tts_raw" in \{*) _tts_json="$_tts_raw" ;; esac
  fi
  _tu_arr=""
  _ot="$IFS"; IFS=','; set -f
  for _tu in $CHAT_TOOLS_USED; do
    [ -z "$_tu" ] && continue
    _tu_arr="${_tu_arr:+$_tu_arr,}\"$_tu\""
  done
  set +f; IFS="$_ot"
  printf '{"ok":true,"action":"ai","query":"%s","agent":"%s","name":"%s","trigger":"%s","reply":"%s","latency_ms":%s,"stream":%s,"first_sentence_ms":%s,"parallel":true,"interrupted":%s,"tools_used":[%s],"session":{"active":%s,"agent":"%s","left":%s},"tts":%s}' \
    "$_qe" "$_use_agent" "$(printf '%s' "$CHAT_NAME" | jesc)" "$(printf '%s' "$_use_trig" | jesc)" \
    "$(printf '%s' "$CHAT_REPLY" | jesc)" "${CHAT_LATENCY:-1}" "$_stream_b" "${CHAT_FIRST_MS:-0}" "$_interrupted" \
    "$_tu_arr" "$_sess_active" "$_use_agent" "$_sess_left" "$_tts_json"
  return 0
}
