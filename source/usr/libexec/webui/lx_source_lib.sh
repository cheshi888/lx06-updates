# LX06 on-box LX-Music source manager + voice control
# Loaded by /usr/share/webui/cgi-bin/api and /usr/bin/mico_ai_bridge.
# Data lives in /data/webui/music_sources (survives reboot, cleared by reflash).

LX_SRC_DIR="${LX_SRC_DIR:-/data/webui/music_sources}"
LX_SRC_IDX="$LX_SRC_DIR/index.tsv"      # id \t name \t url \t enabled \t status \t updated
LX_SRC_CUR="$LX_SRC_DIR/current"        # active source id
LX_SRC_BUILTIN="feichangdao"
LX_QJS="${LX_QJS:-/usr/bin/qjs}"
LX_RUNNER="${LX_RUNNER:-/usr/libexec/webui/lx_runner.js}"
LX_JQ="${LX_JQ:-${JQ:-/usr/libexec/webui/jq}}"
LX_PROXY_DIR="/tmp/lx_proxy"
LX_PROXY_PORT="8092"

lx_timeout() { _lt_s="$1"; shift; if timeout -t 1 true 2>/dev/null; then timeout -t "$_lt_s" "$@"; else timeout "$_lt_s" "$@"; fi; }
# NOTE (2026-12-26 search-timeout root cause): every jq invocation costs
# ~520ms on this box (libjq+libonig startup under memory pressure), while
# qjs starts in ~10ms. The old serial search ran ~25 jq calls (~13s of a
# 15s search). Keep jq OUT of the search/play hot path: the runner
# normalizes results, job JSON is printf-built, fields are parsed with
# shell parameter expansion. jq remains only as a legacy-format fallback.
lx_now_ms() { awk '{print int($1*1000)}' /proc/uptime 2>/dev/null || printf '0'; }
lx_jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n\r\t' '   '; }
lx_json_count() { # <json with "count":N early> -> N
  _jc_rest=${1#*\"count\":}; _jc_n=${_jc_rest%%[!0-9]*}
  case "$_jc_n" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$_jc_n" ;; esac
}
lx_json_songs() { # <json ending ..."songs":[...]}> -> [...] or []
  _js_s=${1#*\"songs\":}; _js_s=${_js_s%\}}
  case "$_js_s" in '['*']') printf '%s' "$_js_s" ;; *) printf '[]' ;; esac
}
lx_src_valid_id() { case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; *) return 0 ;; esac; }

lx_src_voice_try() { # <text> -> JSON with handled:true/false
  _v_raw="$1"
  _v_t=$(_lxv_norm "$_v_raw")
  case "$_v_t" in 小爱同学*) _v_t=${_v_t#小爱同学} ;; 小爱*) _v_t=${_v_t#小爱} ;; esac
  _v_changed=1
  while [ "$_v_changed" = "1" ]; do
    _v_changed=0
    case "$_v_t" in
      请帮我*) _v_t=${_v_t#请帮我}; _v_changed=1 ;;
      麻烦你*) _v_t=${_v_t#麻烦你}; _v_changed=1 ;;
      帮我*)   _v_t=${_v_t#帮我};   _v_changed=1 ;;
      请*)     _v_t=${_v_t#请};     _v_changed=1 ;;
      把*)     _v_t=${_v_t#把};     _v_changed=1 ;;
    esac
    case "$_v_t" in
      *一下) _v_t=${_v_t%一下}; _v_changed=1 ;;
      *吧) _v_t=${_v_t%吧}; _v_changed=1 ;;
      *啊) _v_t=${_v_t%啊}; _v_changed=1 ;;
      *呀) _v_t=${_v_t%呀}; _v_changed=1 ;;
    esac
  done
  [ -n "$_v_t" ] || { printf '{"ok":true,"handled":false}'; return 0; }
  lx_src_ensure || { printf '{"ok":true,"handled":false}'; return 0; }

  # --- 1. source switching / querying ---
  case "$_v_t" in
    *切换*播放源*|*切换*音源*|*换*播放源*|*换*音源*|*播放源*换*|*音源*换*|*用*源*播放*|*切换到*源*|*当前*播放源*|*当前*音源*|*有哪些*音源*|*有哪些*播放源*|*音源列表*|*播放源列表*)
      _v_cur=$(lx_src_current)
      _v_curname=$(lx_src_field "$_v_cur" name); [ -n "$_v_curname" ] || _v_curname="$_v_cur"
      case "$_v_t" in
        *当前*|*有哪些*|*列表*)
          _v_names=$(awk -F'\t' '$4=="1"{printf "%s、",$2}' "$LX_SRC_IDX" 2>/dev/null)
          _v_names=$(printf '%s' "$_v_names" | sed 's/、$//')
          _v_say="当前播放源是${_v_curname}。可用播放源：${_v_names}"
          ai_interrupt_native >/dev/null 2>&1
          music_say "$_v_say"
          printf '{"ok":true,"handled":true,"action":"lx_source_status","current":"%s","name":"%s","say":"%s"}' \
            "$_v_cur" "$(printf '%s' "$_v_curname" | jesc)" "$(printf '%s' "$_v_say" | jesc)"
          return 0 ;;
      esac
      _v_hit=$(lx_src_match_name "$_v_t")
      if [ -z "$_v_hit" ]; then
        # try to explain target from "切换到X音源/播放源"
        _v_want="$_v_t"
        case "$_v_want" in
          *切换到*) _v_want=${_v_want##*切换到} ;;
          *切换*)   _v_want=${_v_want##*切换} ;;
          *换成*)   _v_want=${_v_want##*换成} ;;
          *换到*)   _v_want=${_v_want##*换到} ;;
        esac
        case "$_v_want" in
          *播放源) _v_want=${_v_want%播放源} ;;
          *音源)   _v_want=${_v_want%音源} ;;
          *源)     _v_want=${_v_want%源} ;;
        esac
        _v_say="没有找到名为${_v_want}的播放源，请先在网页端添加"
        music_say "$_v_say"
        printf '{"ok":false,"handled":true,"action":"lx_source_switch","error":"%s"}' "$(printf '%s' "$_v_say" | jesc)"
        return 1
      fi
      if lx_src_select "$_v_hit"; then
        _v_name=$(lx_src_field "$_v_hit" name); [ -n "$_v_name" ] || _v_name="$_v_hit"
        _v_say="已切换到${_v_name}播放源"
        ai_interrupt_native >/dev/null 2>&1
        music_say "$_v_say"
        printf '{"ok":true,"handled":true,"action":"lx_source_switch","source":"%s","name":"%s","say":"%s"}' \
          "$_v_hit" "$(printf '%s' "$_v_name" | jesc)" "$(printf '%s' "$_v_say" | jesc)"
        return 0
      fi
      printf '{"ok":false,"handled":true,"action":"lx_source_switch","error":"音源已停用"}'
      return 1 ;;
  esac

  # --- 2. play a song with active source ---
  case "$_v_t" in
    *播放*|*来一首*|*来首*|*听*歌*)
      # leave library / preset / cloud / native intents to music_voice_try
      case "$_v_t" in
        *歌单*|*本地歌曲*|*本地音乐*|*我的歌*|*网盘*|*无损*|*蓝牙*|*电台*) printf '{"ok":true,"handled":false}'; return 0 ;;
      esac
      _v_explicit=$(lx_src_match_name "$_v_t")
      _v_kw="$_v_t"
      case "$_v_kw" in
        给我播放*) _v_kw=${_v_kw#给我播放} ;;
        播放*)    _v_kw=${_v_kw#播放} ;;
        来一首*)  _v_kw=${_v_kw#来一首} ;;
        来首*)    _v_kw=${_v_kw#来首} ;;
        放*)      _v_kw=${_v_kw#放} ;;
      esac
      case "$_v_kw" in 用*播放*) _v_kw=${_v_kw#*播放} ;; 用*听*) _v_kw=${_v_kw#*听} ;; esac
      case "$_v_kw" in
        *的歌曲) _v_kw=${_v_kw%的歌曲} ;;
        *歌曲)   _v_kw=${_v_kw%歌曲} ;;
        *的歌)   _v_kw=${_v_kw%的歌} ;;
        *的音乐) _v_kw=${_v_kw%的音乐} ;;
        *音乐)   _v_kw=${_v_kw%音乐} ;;
        *给我听) _v_kw=${_v_kw%给我听} ;;
        *一下)   _v_kw=${_v_kw%一下} ;;
      esac
      [ -n "$_v_kw" ] || { printf '{"ok":true,"handled":false}'; return 0; }
      if [ -n "$_v_explicit" ] && [ "$_v_explicit" = "$(lx_src_current)" ]; then _v_explicit=""; fi
      ai_interrupt_native >/dev/null 2>&1
      _v_res=$(LX_PLAY_FAST=1 lx_src_play "$_v_kw" "$_v_explicit")
      case "$_v_res" in
        *'"verified":true'*|*'"accepted":true'*)
          _v_ns=$(printf '%s' "$_v_res" | "$LX_JQ" -r '[(.name // ""), (.singer // "")] | @tsv' 2>/dev/null)
          _v_name=$(printf '%s' "$_v_ns" | cut -f1); _v_singer=$(printf '%s' "$_v_ns" | cut -f2)
          _v_say="正在播放${_v_name}${_v_singer:+，$_v_singer}"
          music_say "$_v_say"
          printf '{"ok":true,"handled":true,"action":"lx_music_play","say":"%s","data":"%s"}' \
            "$(printf '%s' "$_v_say" | jesc)" "$(printf '%s' "$_v_res" | jesc)"
          return 0 ;;
        *)
          _v_say="没有找到歌曲${_v_kw}，或者播放源暂时不可用"
          music_say "$_v_say"
          printf '{"ok":false,"handled":true,"action":"lx_music_play","error":"%s"}' "$(printf '%s' "$_v_say" | jesc)"
          return 1 ;;
      esac ;;
  esac
  printf '{"ok":true,"handled":false}'
  return 0
}

lx_src_ensure() {
  mkdir -p "$LX_SRC_DIR" 2>/dev/null || return 1
  # Restored after reflash / /data wipe from the built-in squashfs source
  if [ ! -f "$LX_SRC_DIR/$LX_SRC_BUILTIN.js" ]; then
    cp "/usr/libexec/webui/music_sources/$LX_SRC_BUILTIN.js" "$LX_SRC_DIR/$LX_SRC_BUILTIN.js" 2>/dev/null
  fi
  if [ ! -f "$LX_SRC_IDX" ]; then
    printf 'feichangdao\t非常刀\thttps://gh-proxy.org/raw.githubusercontent.com/pdone/lx-music-source/main/feichangdao/latest.js\t1\tok\tbuiltin\n' > "$LX_SRC_IDX" 2>/dev/null
  fi
  if [ ! -s "$LX_SRC_CUR" ]; then
    printf '%s' "$LX_SRC_BUILTIN" > "$LX_SRC_CUR" 2>/dev/null
  fi
  return 0
}

lx_src_field() { # <id> <field: name|url|enabled|status>
  _f_id="$1"; _f_key="$2"
  case "$_f_key" in name) _f_n=2 ;; url) _f_n=3 ;; enabled) _f_n=4 ;; status) _f_n=5 ;; *) return 1 ;; esac
  awk -F'\t' -v id="$_f_id" -v n="$_f_n" '$1==id{print $n; exit}' "$LX_SRC_IDX" 2>/dev/null
}

lx_src_exists() {
  [ -f "$LX_SRC_DIR/$1.js" ] || return 1
  awk -F'\t' -v id="$1" '$1==id{f=1} END{exit !f}' "$LX_SRC_IDX" 2>/dev/null
}

lx_src_set_field() { # <id> <field> <value>
  _s_id="$1"; _s_key="$2"; _s_val="$3"
  case "$_s_key" in name) _s_n=2 ;; url) _s_n=3 ;; enabled) _s_n=4 ;; status) _s_n=5 ;; *) return 1 ;; esac
  [ -f "$LX_SRC_IDX" ] || return 1
  awk -F'\t' -v id="$_s_id" -v n="$_s_n" -v val="$_s_val" -v now="$(date '+%Y-%m-%d %H:%M:%S')" \
    'BEGIN{OFS="\t"} $1==id{$n=val; $6=now} {print}' "$LX_SRC_IDX" > "$LX_SRC_IDX.tmp.$$" \
    && mv -f "$LX_SRC_IDX.tmp.$$" "$LX_SRC_IDX"
}

lx_src_current() {
  lx_src_ensure || return 1
  _cid=$(cat "$LX_SRC_CUR" 2>/dev/null | tr -d '\r\n ')
  if [ -z "$_cid" ] || ! lx_src_exists "$_cid"; then
    _cid="$LX_SRC_BUILTIN"
    printf '%s' "$_cid" > "$LX_SRC_CUR" 2>/dev/null
  fi
  printf '%s' "$_cid"
}

lx_src_select() { # <id>
  lx_src_ensure || return 1
  _sel_id=$(printf '%s' "$1" | tr -d '\r\n ')
  lx_src_exists "$_sel_id" || return 1
  [ "$(lx_src_field "$_sel_id" enabled)" = "1" ] || return 1
  printf '%s' "$_sel_id" > "$LX_SRC_CUR" 2>/dev/null || return 1
  [ "$(cat "$LX_SRC_CUR" 2>/dev/null)" = "$_sel_id" ]
}

lx_src_list_json() {
  lx_src_ensure || { printf '[]'; return 0; }
  _cur=$(lx_src_current)
  awk -F'\t' -v q="$LX_JQ" -v cur="$_cur" '
    BEGIN{print "["; first=1}
    NF>=4 && $1!="" {
      if(!first) printf ",\n"; first=0
      printf "{\"id\":%s,\"name\":%s,\"url\":%s,\"enabled\":%s,\"status\":%s,\"builtin\":%s,\"current\":%s}", \
        qstr($1), qstr($2), qstr($3), ($4=="1"?"true":"false"), qstr($5), \
        ($1=="feichangdao"?"true":"false"), ($1==cur?"true":"false")
    }
    END{print "\n]"}
    function qstr(s){ gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); return "\"" s "\"" }
  ' "$LX_SRC_IDX" 2>/dev/null
}

lx_src_run() { # <id> <action> <source> <info_json> [timeout]
  _r_id="$1"; lx_src_valid_id "$_r_id" || { printf '{"ok":false,"error":"非法音源 id"}'; return 1; }
  _r_action="$2"; _r_source="$3"; _r_info="$4"; _r_to="${5:-18}"
  [ -n "$_r_info" ] || _r_info='{}'
  [ -x "$LX_QJS" ] || { printf '{"ok":false,"error":"qjs 不存在"}'; return 1; }
  [ -f "$LX_SRC_DIR/$_r_id.js" ] || { printf '{"ok":false,"error":"音源不存在: %s"}' "$_r_id"; return 1; }
  if [ "${LX_SRC_ALLOW_DISABLED:-0}" != "1" ] && [ "$(lx_src_field "$_r_id" enabled)" != "1" ]; then
    printf '{"ok":false,"error":"音源已停用: %s"}' "$_r_id"; return 1
  fi
  case "$_r_to" in ''|*[!0-9]*) _r_to=18 ;; esac
  # Unique job file per invocation: parallel platform races must not
  # share /tmp/lx_job.$$.json ($$ is the parent pid in every subshell;
  # proven on-device: 6 parallel runs all executed the last platform).
  _r_job="${LX_JOB_FILE:-}"
  [ -n "$_r_job" ] || _r_job=$(mktemp /tmp/lx_job.XXXXXX 2>/dev/null) || _r_job="/tmp/lx_job.$$_r_source"
  printf '{"action":"%s","source":"%s","info":%s,"source_id":"%s","timeout":%s}' \
    "$_r_action" "$_r_source" "$_r_info" "$_r_id" "$_r_to" > "$_r_job" 2>/dev/null \
    || { rm -f "$_r_job"; printf '{"ok":false,"error":"job 构建失败"}'; return 1; }
  _r_out=$(lx_timeout $(( _r_to + 3 )) "$LX_QJS" "$LX_RUNNER" "$_r_job" "$LX_SRC_DIR/$_r_id.js" 2>/dev/null)
  rm -f "$_r_job" 2>/dev/null
  # qjs SIGKILL on timeout leaves /tmp/lx_h_/lx_b_ pairs; cap leftovers
  ls -t /tmp/lx_h_* /tmp/lx_b_* 2>/dev/null | tail -n +21 | while IFS= read -r _r_old; do
    rm -f "$_r_old" 2>/dev/null
  done
  [ -n "$_r_out" ] || _r_out='{"ok":false,"error":"执行器无输出"}'
  printf '%s' "$_r_out"
  return 0
}

lx_src_normalize_songs() { # <runner_json> -> normalized songs array JSON
  _n_in="$1"
  case "$_n_in" in *'"songs":['*) lx_json_songs "$_n_in"; return 0 ;; esac
  printf '%s' "$_n_in" | "$LX_JQ" -c '
    if .ok == true then
      (.result.songs? // .result.list? // .result.data? // .result | if type=="array" then . else [] end)
      | map({
          id: (.id // .songId // .hash // .mid // "" | tostring),
          name: (.name // .title // .songname // "" | tostring),
          singer: ((.singer // .artists // .author // .artist // "") | if type=="array" then map(if type=="object" then (.name//"") else tostring end) | join(" / ") else tostring end),
          album: (.albumName // .album // "" | tostring),
          source: (.source // "kw" | tostring),
          meta: (.meta // {}), hash: (.hash // ""), songmid: (.songmid // ""), interval: (.interval // ""), img: (.img // "")
        })
      | .[0:12]
    else [] end' 2>/dev/null || printf '[]'
}

lx_src_search_via() { # <keyword> <source_id> <platforms...> -> "count unsupported total\nsongs"
  # Parallel race, first non-empty wins (150ms grace for a higher-priority
  # platform still running). 2026-12-26 round 2: the poll loop must parse
  # each platform ONCE and never run jq -- the old loop re-ran
  # normalize|jq (~520ms) for every empty platform every 100ms, which
  # alone added 1-2s. Platform capability memory (.platcap_<id>, keyed
  # by script md5) skips platforms that explicitly answered unsupported
  # (feichangdao tx/kg), cutting parallel curl contention.
  _sv_kw="$1"; _sv_id="$2"; shift 2
  _sv_info="{\"keyword\":\"$(lx_jesc "$_sv_kw")\",\"page\":1,\"limit\":10}"
  _sv_jsmd5=$(lx_src_js_md5 "$_sv_id")
  _sv_cap="$LX_SRC_DIR/.platcap_$_sv_id"
  _sv_skip=""
  if [ -n "$_sv_jsmd5" ] && [ -f "$_sv_cap" ] && [ "$(sed -n '1p' "$_sv_cap" 2>/dev/null)" = "$_sv_jsmd5" ]; then
    _sv_skip=" $(sed -n '2p' "$_sv_cap" 2>/dev/null) "
  fi
  _sv_plats=""; _sv_total=0
  for _sv_plat in "$@"; do
    case "$_sv_plat" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
    case "$_sv_skip" in *" $_sv_plat "*) continue ;; esac
    _sv_plats="$_sv_plats $_sv_plat"; _sv_total=$((_sv_total + 1))
  done
  [ -n "$_sv_plats" ] || { _sv_plats=" $1"; _sv_total=1; }
  # enabled check once here; children skip the per-run awk field lookup
  if [ "${LX_SRC_ALLOW_DISABLED:-0}" != "1" ] && [ "$(lx_src_field "$_sv_id" enabled)" != "1" ]; then
    printf '0 %s %s\n[]' "$_sv_total" "$_sv_total"; return 1
  fi
  _sv_dir=$(mktemp -d /tmp/lx_search.XXXXXX 2>/dev/null) || { printf '0 0 0\n[]'; return 1; }
  _sv_pids=""
  for _sv_plat in $_sv_plats; do
    ( LX_JOB_FILE="$_sv_dir/$_sv_plat.job"; export LX_JOB_FILE
      LX_SRC_ALLOW_DISABLED=1 lx_src_run "$_sv_id" search "$_sv_plat" "$_sv_info" 5 > "$_sv_dir/$_sv_plat.out" 2>/dev/null
      printf 'done' > "$_sv_dir/$_sv_plat.done" ) </dev/null >/dev/null 2>&1 &
    _sv_pids="$_sv_pids $!:$_sv_plat"
    eval "_sv_cnt_$_sv_plat=-1"
  done
  _sv_win=""; _sv_win_cnt=0; _sv_grace=0; _sv_waited=0
  while [ "$_sv_waited" -lt 90 ]; do
    _sv_all_done=1; _sv_cand=""; _sv_cand_cnt=0; _sv_higher_running=0
    for _sv_plat in $_sv_plats; do
      eval "_sv_c=\$_sv_cnt_$_sv_plat"
      if [ "$_sv_c" -lt 0 ]; then
        if [ ! -f "$_sv_dir/$_sv_plat.done" ]; then
          _sv_all_done=0
          [ -z "$_sv_cand" ] && _sv_higher_running=1
          continue
        fi
        _sv_c=$(lx_json_count "$(cat "$_sv_dir/$_sv_plat.out" 2>/dev/null)")
        eval "_sv_cnt_$_sv_plat=$_sv_c"
      fi
      if [ -z "$_sv_cand" ] && [ "$_sv_c" -gt 0 ]; then _sv_cand="$_sv_plat"; _sv_cand_cnt="$_sv_c"; fi
    done
    if [ -n "$_sv_cand" ]; then
      if [ "$_sv_higher_running" = "1" ] && [ "$_sv_grace" -lt 15 ] && [ "$_sv_all_done" = "0" ]; then
        _sv_grace=$((_sv_grace + 1))
      else
        _sv_win="$_sv_cand"; _sv_win_cnt="$_sv_cand_cnt"; break
      fi
    fi
    [ "$_sv_all_done" = "1" ] && break
    sleep 0.1 2>/dev/null || sleep 1
    _sv_waited=$((_sv_waited + 1))
  done
  for _sv_pp in $_sv_pids; do
    _sv_pid=${_sv_pp%%:*}; _sv_plat=${_sv_pp##*:}
    [ "$_sv_plat" = "$_sv_win" ] && continue
    [ -f "$_sv_dir/$_sv_plat.done" ] && continue
    pkill -f "$_sv_dir/$_sv_plat.job" >/dev/null 2>&1
    kill "$_sv_pid" >/dev/null 2>&1
  done
  # record explicitly-unsupported platforms for next time
  _sv_unsup=0; _sv_unsup_list=""
  for _sv_plat in $_sv_plats; do
    [ -f "$_sv_dir/$_sv_plat.done" ] || continue
    case "$(cat "$_sv_dir/$_sv_plat.out" 2>/dev/null)" in
      *不支持*|*仅支持*|*no_handler*|*'not support'*) _sv_unsup=$((_sv_unsup + 1)); _sv_unsup_list="$_sv_unsup_list $_sv_plat" ;;
    esac
  done
  if [ -n "$_sv_unsup_list" ] && [ -n "$_sv_jsmd5" ]; then
    _sv_old=""
    [ -f "$_sv_cap" ] && [ "$(sed -n '1p' "$_sv_cap" 2>/dev/null)" = "$_sv_jsmd5" ] && _sv_old=$(sed -n '2p' "$_sv_cap" 2>/dev/null)
    for _sv_plat in $_sv_unsup_list; do
      case " $_sv_old " in *" $_sv_plat "*) ;; *) _sv_old="$_sv_old $_sv_plat" ;; esac
    done
    printf '%s\n%s\n' "$_sv_jsmd5" "${_sv_old# }" > "$_sv_cap" 2>/dev/null
  fi
  if [ -n "$_sv_win" ]; then
    _sv_songs=$(lx_src_normalize_songs "$(cat "$_sv_dir/$_sv_win.out" 2>/dev/null)")
    rm -rf "$_sv_dir" 2>/dev/null
    printf '%s 0 %s\n%s' "$_sv_win_cnt" "$_sv_total" "$_sv_songs"
    return 0
  fi
  # legacy runner output without count: one normalize pass, only now
  for _sv_plat in $_sv_plats; do
    [ -f "$_sv_dir/$_sv_plat.out" ] || continue
    _sv_songs=$(lx_src_normalize_songs "$(cat "$_sv_dir/$_sv_plat.out" 2>/dev/null)")
    case "$_sv_songs" in '[]'|'') continue ;; esac
    _sv_c=$(printf '%s' "$_sv_songs" | "$LX_JQ" 'length' 2>/dev/null)
    case "$_sv_c" in ''|*[!0-9]*|0) continue ;; esac
    rm -rf "$_sv_dir" 2>/dev/null
    printf '%s 0 %s\n%s' "$_sv_c" "$_sv_total" "$_sv_songs"
    return 0
  done
  rm -rf "$_sv_dir" 2>/dev/null
  printf '0 %s %s\n[]' "$_sv_unsup" "$_sv_total"
  return 1
}

LX_SEARCH_CACHE_DIR="${LX_SEARCH_CACHE_DIR:-/tmp/lx_search_cache}"
LX_SEARCH_CACHE_TTL=600
lx_src_js_md5() { md5sum "$LX_SRC_DIR/$1.js" 2>/dev/null | awk '{print $1}'; }

lx_src_search() { # <keyword> [source_id] -> {"ok":true,"source":id,"songs":[...]}
  _q_start=$(lx_now_ms)
  _q_kw="$1"; _q_id="${2:-$(lx_src_current)}"
  _q_jsmd5=$(lx_src_js_md5 "$_q_id")
  # --- result cache (10min, non-empty only; key includes source js md5) ---
  _q_ckey=$(printf '%s|%s|%s' "$_q_id" "$_q_kw" "$_q_jsmd5" | md5sum 2>/dev/null | awk '{print $1}')
  _q_cfile="$LX_SEARCH_CACHE_DIR/$_q_ckey"
  if [ -n "$_q_ckey" ] && [ -f "$_q_cfile" ]; then
    _q_cts=$(sed -n '1p' "$_q_cfile" 2>/dev/null)
    case "$_q_cts" in ''|*[!0-9]*) _q_cts=0 ;; esac
    if [ $(( $(date +%s 2>/dev/null || echo 0) - _q_cts )) -lt "$LX_SEARCH_CACHE_TTL" ]; then
      _q_via=$(sed -n '2p' "$_q_cfile" 2>/dev/null); [ -n "$_q_via" ] || _q_via="$_q_id"
      _q_songs=$(sed -n '3p' "$_q_cfile" 2>/dev/null)
      _q_cnt=$(sed -n '4p' "$_q_cfile" 2>/dev/null)
      case "$_q_cnt" in ''|*[!0-9]*) _q_cnt=0 ;; esac
      if [ "$_q_cnt" -gt 0 ] && [ -n "$_q_songs" ]; then
        printf '{"ok":true,"source":"%s","search_via":"%s","count":%s,"cached":true,"elapsed_ms":%s,"songs":%s}' \
          "$_q_id" "$_q_via" "$_q_cnt" "$(( $(lx_now_ms) - _q_start ))" "$_q_songs"
        return 0
      fi
    fi
  fi
  # --- capability memory: standard LX sources only implement musicUrl;
  # once every platform answered "unsupported", skip straight to the
  # builtin search instead of burning 6 doomed runs on every search.
  # Flag stores the js md5, so an updated script is re-probed. ---
  _q_skip=0
  if [ "$_q_id" != "$LX_SRC_BUILTIN" ] && [ -f "$LX_SRC_DIR/.nosearch_$_q_id" ] \
     && [ "$(cat "$LX_SRC_DIR/.nosearch_$_q_id" 2>/dev/null)" = "$_q_jsmd5" ]; then
    _q_skip=1
  fi
  _q_songs='[]'; _q_cnt=0; _q_via="$_q_id"
  if [ "$_q_skip" = "0" ]; then
    # staged race (2026-12-26 latency): kw+qs are the live/fast
    # platforms; racing all 6 qjs+curl on the loaded 128MB board
    # thrashes CPU/memory and made search take 10s+. Only fall
    # through to the slow/dead platforms when stage 1 is empty.
    _q_res=$(lx_src_search_via "$_q_kw" "$_q_id" kw)
    _q_hdr=$(printf '%s' "$_q_res" | sed -n '1p')
    _q_songs=$(printf '%s' "$_q_res" | sed -n '2p'); [ -n "$_q_songs" ] || _q_songs='[]'
    _q_cnt=$(printf '%s' "$_q_hdr" | awk '{print $1+0}')
    _q_unsup=$(printf '%s' "$_q_hdr" | awk '{print $2+0}')
    _q_total=$(printf '%s' "$_q_hdr" | awk '{print $3+0}')
    if [ "$_q_cnt" -eq 0 ]; then
      _q_res=$(lx_src_search_via "$_q_kw" "$_q_id" wy mg tx kg)
      _q_hdr=$(printf '%s' "$_q_res" | sed -n '1p')
      _q_songs2=$(printf '%s' "$_q_res" | sed -n '2p')
      _q_cnt=$(printf '%s' "$_q_hdr" | awk '{print $1+0}')
      [ "$_q_cnt" -gt 0 ] && _q_songs="$_q_songs2"
      _q_unsup=$((_q_unsup + $(printf '%s' "$_q_hdr" | awk '{print $2+0}')))
      _q_total=$((_q_total + $(printf '%s' "$_q_hdr" | awk '{print $3+0}')))
    fi
    if [ "$_q_cnt" -eq 0 ] && [ "$_q_total" -gt 0 ] && [ "$_q_unsup" -eq "$_q_total" ] \
       && [ "$_q_id" != "$LX_SRC_BUILTIN" ] && [ -n "$_q_jsmd5" ]; then
      printf '%s' "$_q_jsmd5" > "$LX_SRC_DIR/.nosearch_$_q_id" 2>/dev/null
    fi
  fi
  if [ "$_q_cnt" -eq 0 ] && [ "$_q_id" != "$LX_SRC_BUILTIN" ]; then
    # Search metadata from the builtin source, play URL from the
    # selected source (existing semantics, now parallel + cached).
    _q_res=$(LX_SRC_ALLOW_DISABLED=1 lx_src_search_via "$_q_kw" "$LX_SRC_BUILTIN" kw)
    _q_hdr=$(printf '%s' "$_q_res" | sed -n '1p')
    _q_songs=$(printf '%s' "$_q_res" | sed -n '2p'); [ -n "$_q_songs" ] || _q_songs='[]'
    _q_cnt=$(printf '%s' "$_q_hdr" | awk '{print $1+0}')
    if [ "$_q_cnt" -eq 0 ]; then
      _q_res=$(LX_SRC_ALLOW_DISABLED=1 lx_src_search_via "$_q_kw" "$LX_SRC_BUILTIN" wy mg tx kg)
      _q_hdr=$(printf '%s' "$_q_res" | sed -n '1p')
      _q_songs=$(printf '%s' "$_q_res" | sed -n '2p'); [ -n "$_q_songs" ] || _q_songs='[]'
      _q_cnt=$(printf '%s' "$_q_hdr" | awk '{print $1+0}')
    fi
    _q_via="$LX_SRC_BUILTIN"
  fi
  if [ "$_q_cnt" -gt 0 ] && [ -n "$_q_ckey" ]; then
    mkdir -p "$LX_SEARCH_CACHE_DIR" 2>/dev/null
    printf '%s\n%s\n%s\n%s\n' "$(date +%s 2>/dev/null || echo 0)" "$_q_via" "$_q_songs" "$_q_cnt" > "$_q_cfile" 2>/dev/null
    case "$(date +%s 2>/dev/null)" in *0) ls -t "$LX_SEARCH_CACHE_DIR" 2>/dev/null | tail -n +51 | while read -r _q_old; do rm -f "$LX_SEARCH_CACHE_DIR/$_q_old" 2>/dev/null; done ;; esac
  fi
  printf '{"ok":%s,"source":"%s","search_via":"%s","count":%s,"cached":false,"elapsed_ms":%s,"songs":%s}' \
    "$([ "$_q_cnt" -gt 0 ] && echo true || echo false)" "$_q_id" "$_q_via" "$_q_cnt" \
    "$(( $(lx_now_ms) - _q_start ))" "$_q_songs"
  [ "$_q_cnt" -gt 0 ]
}

lx_src_song_url() { # <id> <song_json> [quality] -> prints url string
  _u_id="$1"; _u_song="$2"; _u_q="${3:-${LX_QUALITY:-128k}}"
  case "$_u_q" in 128k|320k|flac|flac24bit) ;; *) _u_q=128k ;; esac
  _u_rest=${_u_song#*\"source\":\"}; _u_src=${_u_rest%%\"*}
  case "$_u_src" in ''|*[!A-Za-z0-9_-]*) _u_src=kw ;; esac
  _u_info="{\"musicInfo\":$_u_song,\"type\":\"$_u_q\"}"
  _u_raw=$(lx_src_run "$_u_id" musicUrl "$_u_src" "$_u_info" 3)
  _u_rest=${_u_raw#*\"url\":\"}; _u_url=${_u_rest%%\"*}
  case "$_u_url" in
    http://*|https://*) printf '%s' "$_u_url" | sed 's#\\/#/#g' ;;
    *) _u_rest=${_u_raw#*\"result\":}; _u_url=${_u_rest%%\"*}
       case "$_u_url" in
         http://*|https://*) printf '%s' "$_u_url" | sed 's#\\/#/#g' ;;
         *) printf '' ;;
       esac ;;
  esac
}

lx_src_proxy_ensure() {
  mkdir -p "$LX_PROXY_DIR/www/cgi-bin" 2>/dev/null || return 1
  [ -f "$LX_PROXY_DIR/www/cgi-bin/stream" ] || cat > "$LX_PROXY_DIR/www/cgi-bin/stream" <<'LX_PROXY_EOF'
#!/bin/sh
# LX06 local HTTP bridge for https/redirect audio URLs (mediaplayer only accepts plain http)
tok=$(printf '%s' "$QUERY_STRING" | sed -n 's/.*t=\([0-9a-f]\{16,64\}\).*/\1/p')
CONF=/tmp/lx_proxy/$tok.conf
url=$(sed -n 's/^url=//p' "$CONF" 2>/dev/null | head -1)
if [ -z "$tok" ] || [ -z "$url" ]; then
  printf 'Status: 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nforbidden'; exit 0
fi
printf 'Content-Type: audio/mpeg\r\nCache-Control: no-store\r\n\r\n'
curl -fsSL --proto =http,https --proto-redir =http,https --connect-timeout 5 -m 1800 "$url" 2>/dev/null
LX_PROXY_EOF
  chmod +x "$LX_PROXY_DIR/www/cgi-bin/stream" 2>/dev/null
  if ! pgrep -f "httpd -p 127.0.0.1:$LX_PROXY_PORT " >/dev/null 2>&1; then
    ( /usr/libexec/webui/busybox httpd -p "127.0.0.1:$LX_PROXY_PORT" -h "$LX_PROXY_DIR/www" </dev/null >/dev/null 2>&1 & ) 2>/dev/null
    _pe_i=0; while [ "$_pe_i" -lt 20 ]; do pgrep -f "httpd -p 127.0.0.1:$LX_PROXY_PORT " >/dev/null 2>&1 && break; sleep 0.05 2>/dev/null || sleep 1; _pe_i=$((_pe_i + 1)); done
  fi
  pgrep -f "httpd -p 127.0.0.1:$LX_PROXY_PORT " >/dev/null 2>&1
}

lx_src_proxy_url() { # <upstream_url> -> local http url
  _pu_url="$1"
  lx_src_proxy_ensure || { printf '%s' "$_pu_url"; return 1; }
  _pu_tok=$(head -c 16 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d " \n"); [ -n "$_pu_tok" ] || _pu_tok=$(date +%s 2>/dev/null)_$$
  printf 'url=%s\n' "$_pu_url" > "$LX_PROXY_DIR/$_pu_tok.conf" 2>/dev/null; chmod 600 "$LX_PROXY_DIR/$_pu_tok.conf" 2>/dev/null
  printf 'http://127.0.0.1:%s/cgi-bin/stream?t=%s' "$LX_PROXY_PORT" "$_pu_tok"
}

lx_src_play() { # <keyword> [source_id] [quality] -> verified playback JSON
  _p_kw="$1"; _p_id="${2:-$(lx_src_current)}"; _p_q="${3:-${LX_QUALITY:-128k}}"
  case "$_p_q" in 128k|320k|flac|flac24bit) ;; *) _p_q=128k ;; esac
  _p_s=$(lx_src_search "$_p_kw" "$_p_id")
  _p_songs=$(lx_json_songs "$_p_s"); _p_cnt=$(lx_json_count "$_p_s")
  if [ "$_p_cnt" -eq 0 ] && [ -z "$2" ]; then
    _p_alts=0
    for _p_alt in $(awk -F'\t' '$4=="1"{print $1}' "$LX_SRC_IDX" 2>/dev/null); do
      [ "$_p_alt" = "$_p_id" ] && continue
      _p_alts=$((_p_alts + 1)); [ "$_p_alts" -gt 2 ] && break
      _p_s=$(lx_src_search "$_p_kw" "$_p_alt")
      _p_songs=$(lx_json_songs "$_p_s"); _p_cnt=$(lx_json_count "$_p_s")
      [ "$_p_cnt" -gt 0 ] && { _p_id="$_p_alt"; break; }
    done
  fi
  if [ "$_p_cnt" -eq 0 ]; then
    printf '{"ok":false,"handled":true,"action":"lx_music","error":"没有找到歌曲：%s"}' "$(printf '%s' "$_p_kw" | jesc)"
    return 1
  fi
  _p_song=''; _p_url=''
  # one jq splits the first 3 songs to lines (was: 1 jq per try + counts)
  printf '%s' "$_p_songs" | "$LX_JQ" -c '.[0:3][]' 2>/dev/null > "/tmp/lx_play_songs.$$"
  while IFS= read -r _p_try; do
    [ -n "$_p_try" ] || continue
    _p_r=$(LX_NO_PF_WAIT=1 lx_src_resolve_url "$_p_try" "$_p_id" "$_p_q" </dev/null)
    [ -n "$_p_r" ] || continue
    _p_win=$(printf '%s' "$_p_r" | cut -f1)
    _p_try_url=$(printf '%s' "$_p_r" | cut -f2)
    [ -n "$_p_win" ] && _p_id="$_p_win"
    case "$_p_try_url" in http://*|https://*) _p_song="$_p_try"; _p_url="$_p_try_url"; break ;; esac
  done < "/tmp/lx_play_songs.$$"
  rm -f "/tmp/lx_play_songs.$$" 2>/dev/null
  case "$_p_url" in
    http://*) _p_play="$_p_url" ;;
    https://*) _p_play=$(lx_src_proxy_url "$_p_url") ;;
    *) printf '{"ok":false,"handled":true,"action":"lx_music","error":"音源未返回有效直链"}'; return 1 ;;
  esac
  _p_ns=$(printf '%s' "$_p_song" | "$LX_JQ" -r '[(.name // ""), (.singer // "")] | @tsv' 2>/dev/null)
  _p_name=$(printf '%s' "$_p_ns" | cut -f1); _p_singer=$(printf '%s' "$_p_ns" | cut -f2)
  _p_label="${_p_name}${_p_singer:+ - $_p_singer}"
  _p_res=$(music_play_url "$_p_play" "$_p_label" 2>/dev/null)
  case "$_p_res" in
    *'"verified":true'*|*'"accepted":true'*)
      printf '%s' "$_p_song" > "$LX_SRC_DIR/last_song.json" 2>/dev/null
      printf '%s' "$_p_id" > "$LX_SRC_DIR/last_source" 2>/dev/null
      printf '{"ok":true,"handled":true,"action":"lx_music","verified":true,"source":"%s","name":"%s","singer":"%s","label":"%s","proxied":%s,"detail":"%s"}' \
        "$_p_id" "$(printf '%s' "$_p_name" | jesc)" "$(printf '%s' "$_p_singer" | jesc)" \
        "$(printf '%s' "$_p_label" | jesc)" \
        "$([ "$_p_play" != "$_p_url" ] && echo true || echo false)" \
        "$(printf '%s' "$_p_res" | jesc)"
      return 0 ;;
    *)
      # plain http direct failed (e.g. 302): retry through local proxy
      case "$_p_play" in
        http://127.0.0.1:$LX_PROXY_PORT/*) ;;
        *)
          _p_play2=$(lx_src_proxy_url "$_p_url")
          _p_res2=$(music_play_url "$_p_play2" "$_p_label" 2>/dev/null)
          case "$_p_res2" in
            *'"verified":true'*|*'"accepted":true'*)
              printf '%s' "$_p_song" > "$LX_SRC_DIR/last_song.json" 2>/dev/null
              printf '{"ok":true,"handled":true,"action":"lx_music","verified":true,"source":"%s","name":"%s","singer":"%s","label":"%s","proxied":true,"detail":"%s"}' \
                "$_p_id" "$(printf '%s' "$_p_name" | jesc)" "$(printf '%s' "$_p_singer" | jesc)" \
                "$(printf '%s' "$_p_label" | jesc)" "$(printf '%s' "$_p_res2" | jesc)"
              return 0 ;;
          esac ;;
      esac
      printf '{"ok":false,"handled":true,"action":"lx_music","error":"播放未启动","detail":"%s"}' "$(printf '%s' "$_p_res" | jesc)"
      return 1 ;;
  esac
}

lx_src_add() { # <url> [name]
  _a_url=$(printf '%s' "$1" | tr -d '\r\n \t')
  _a_name="$2"
  case "$_a_url" in https://*|http://*) ;; *) printf '{"ok":false,"error":"仅支持 http(s) 链接"}'; return 1 ;; esac
  _a_host=$(printf '%s' "$_a_url" | sed -n 's#^[a-z]*://\([^/@:]*\).*#\1#p' | tr 'A-Z' 'a-z')
  case "$_a_host" in
    ''|localhost|*.local|127.*|10.*|192.168.*|169.254.*|0.*|::1|\[::1\]) printf '{"ok":false,"error":"不允许内网/本机地址"}'; return 1 ;;
    172.1[6-9].*|172.2[0-9].*|172.3[01].*) printf '{"ok":false,"error":"不允许内网地址"}'; return 1 ;;
  esac
  lx_src_ensure || return 1
  _a_tmp="/tmp/lx_src_dl.$$.js"
  curl -fsSL --proto =http,https --proto-redir =http,https --max-redirs 5 --max-filesize 2097152 --connect-timeout 8 -m 30 -L -o "$_a_tmp" -- "$_a_url" 2>/dev/null
  _a_rc=$?
  if [ "$_a_rc" -ne 0 ] || [ ! -s "$_a_tmp" ]; then
    rm -f "$_a_tmp" 2>/dev/null
    printf '{"ok":false,"error":"下载失败，请检查链接或加速地址"}'; return 1
  fi
  _a_sz=$(wc -c < "$_a_tmp" 2>/dev/null)
  case "$_a_sz" in ''|*[!0-9]*) _a_sz=0 ;; esac
  if [ "$_a_sz" -lt 200 ] || [ "$_a_sz" -gt 2097152 ]; then
    rm -f "$_a_tmp" 2>/dev/null
    printf '{"ok":false,"error":"脚本大小异常(%s 字节)"}' "$_a_sz"; return 1
  fi
  if ! grep -qE 'globalThis\.lx|lx\.on|lx\.EVENT_NAMES' "$_a_tmp"; then
    rm -f "$_a_tmp" 2>/dev/null
    printf '{"ok":false,"error":"不是合法的 LX Music 音源脚本"}'; return 1
  fi
  _a_id=$(printf '%s' "$_a_url" | sed -n 's#.*/\([A-Za-z0-9_-]*\)/latest\.js.*#\1#p' | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9_-')
  [ -n "$_a_id" ] || _a_id="src$(date +%s 2>/dev/null)"
  # avoid collision
  if lx_src_exists "$_a_id"; then _a_id="${_a_id}_$(date +%s 2>/dev/null | tail -c 4)"; fi
  [ -n "$_a_name" ] || _a_name="$_a_id"
  _a_name=$(printf '%s' "$_a_name" | tr '\t\r\n' '   ')
  mv -f "$_a_tmp" "$LX_SRC_DIR/$_a_id.js" 2>/dev/null || { printf '{"ok":false,"error":"落盘失败"}'; return 1; }
  printf '%s\t%s\t%s\t0\tnew\t%s\n' "$_a_id" "$_a_name" "$_a_url" "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LX_SRC_IDX" 2>/dev/null \
    || { rm -f "$LX_SRC_DIR/$_a_id.js"; printf '{"ok":false,"error":"索引写入失败"}'; return 1; }
  [ -s "$LX_SRC_CUR" ] || printf '%s' "$_a_id" > "$LX_SRC_CUR" 2>/dev/null
  printf '{"ok":true,"id":"%s","name":"%s","url":"%s","size":%s}' \
    "$_a_id" "$(printf '%s' "$_a_name" | jesc)" "$(printf '%s' "$_a_url" | jesc)" "$_a_sz"
}

lx_src_del() { # <id>
  _d_id="$1"
  case "$_d_id" in ''|*[!A-Za-z0-9_-]*) printf '{"ok":false,"error":"非法 id"}'; return 1 ;; esac
  [ "$_d_id" != "$LX_SRC_BUILTIN" ] || { printf '{"ok":false,"error":"内置兜底源不可删除"}'; return 1; }
  lx_src_exists "$_d_id" || { printf '{"ok":false,"error":"音源不存在"}'; return 1; }
  _d_cur=$(cat "$LX_SRC_CUR" 2>/dev/null | tr -d '\r\n ')
  awk -F'\t' -v id="$_d_id" '$1!=id{print}' "$LX_SRC_IDX" > "$LX_SRC_IDX.tmp.$$" \
    && mv -f "$LX_SRC_IDX.tmp.$$" "$LX_SRC_IDX"
  rm -f "$LX_SRC_DIR/$_d_id.js" "$LX_SRC_DIR/.nosearch_$_d_id" "$LX_SRC_DIR/.platcap_$_d_id" 2>/dev/null
  if [ "$_d_cur" = "$_d_id" ]; then
    printf '%s' "$LX_SRC_BUILTIN" > "$LX_SRC_CUR" 2>/dev/null
  fi
  printf '{"ok":true,"deleted":"%s"}' "$_d_id"
}

lx_src_test() { # <id> [keyword]
  _t_id="$1"; _t_kw="${2:-周杰伦 晴天}"
  lx_src_exists "$_t_id" || { printf '{"ok":false,"error":"音源不存在"}'; return 1; }
  _t_s=$(LX_SRC_ALLOW_DISABLED=1 lx_src_search "$_t_kw" "$_t_id")
  _t_cnt=$(lx_json_count "$_t_s")
  _t_url=""
  if [ "$_t_cnt" -gt 0 ]; then
    printf '%s' "$(lx_json_songs "$_t_s")" | "$LX_JQ" -c '.[0:3][]' 2>/dev/null > "/tmp/lx_test_songs.$$"
    while IFS= read -r _t_song; do
      [ -n "$_t_song" ] || continue
      _t_url=$(LX_SRC_ALLOW_DISABLED=1 lx_src_song_url "$_t_id" "$_t_song")
      case "$_t_url" in http://*|https://*) break ;; esac
      _t_url=''
    done < "/tmp/lx_test_songs.$$"
    rm -f "/tmp/lx_test_songs.$$" 2>/dev/null
  fi
  case "$_t_url" in http://*|https://*) ;; *) _t_url="" ;; esac
  if [ "$_t_cnt" -gt 0 ] && [ -n "$_t_url" ]; then
    lx_src_set_field "$_t_id" status ok
    printf '{"ok":true,"source":"%s","status":"ok","songs":%s,"url":"%s"}' \
      "$_t_id" "$_t_cnt" "$(printf '%s' "$_t_url" | jesc)"
  else
    lx_src_set_field "$_t_id" status fail
    printf '{"ok":false,"source":"%s","status":"fail","songs":%s}' "$_t_id" "$_t_cnt"
  fi
}

# ---- voice semantics ----
_lxv_norm() {
  # ASCII-only normalization: BusyBox sed mangles UTF-8 Chinese punctuation,
  # so keep CJK characters intact (case globs tolerate them between keywords).
  printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -d ' \t\r\n' \
    | sed 's/[!?,:;.]//g'
}

lx_src_match_name() { # <normalized_text> -> prints id (best match)
  _m_txt="$1"; _m_best=""; _m_len=0
  lx_src_ensure || return 1
  while IFS="$(printf '\t')" read -r _m_id _m_name _m_url _m_en _m_st _m_up; do
    [ "$_m_en" = "1" ] || continue
    [ -n "$_m_id" ] || continue
    for _m_cand in "$_m_name" "$_m_id"; do
      _m_c=$(_lxv_norm "$_m_cand")
      [ -n "$_m_c" ] || continue
      case "$_m_txt" in
        *"$_m_c"*)
          _m_l=${#_m_c}
          if [ "$_m_l" -gt "$_m_len" ]; then _m_len="$_m_l"; _m_best="$_m_id"; fi
          ;;
      esac
    done
  done < "$LX_SRC_IDX" 2>/dev/null
  printf '%s' "$_m_best"
}


# alias: older callers used this name (voice was silently dead)
lx_source_voice_try() { lx_src_voice_try "$@"; }

# ---- song lists: leaderboard / recommended playlists (2026-12-26) ----
# Standard LX custom sources only implement musicUrl (some add search);
# they carry NO song-list API. In LX Music desktop the lists come from
# the platform APIs directly, so we do the same here: chart/playlist
# metadata from wy/tx/kw/kg public endpoints, play URL still resolved
# by the user's current LX source (builtin fallback), playback through
# the same music_play_url arbitration path as search play.
LX_CHART_CACHE_DIR="${LX_CHART_CACHE_DIR:-/tmp/lx_chart_cache}"
LX_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"

lx_chart_catalog_json() {
  printf '%s' '{"ok":true,"platforms":['
  printf '%s' '{"id":"wy","name":"网易云","charts":[{"id":"3778678","name":"热歌榜"},{"id":"3779629","name":"新歌榜"},{"id":"19723756","name":"飙升榜"},{"id":"2884035","name":"原创榜"}]},'
  printf '%s' '{"id":"tx","name":"QQ音乐","charts":[{"id":"26","name":"热歌榜"},{"id":"27","name":"新歌榜"},{"id":"62","name":"飙升榜"},{"id":"4","name":"流行指数榜"},{"id":"28","name":"网络歌曲榜"}]},'
  printf '%s' '{"id":"kw","name":"酷我","charts":[{"id":"16","name":"热歌榜"},{"id":"17","name":"新歌榜"},{"id":"93","name":"飙升榜"},{"id":"26","name":"经典榜"},{"id":"158","name":"短视频热歌榜"}]},'
  printf '%s' '{"id":"kg","name":"酷狗","charts":[{"id":"8888","name":"TOP500"},{"id":"6666","name":"飙升榜"}]}'
  printf '%s' '],"playlist_cats":["推荐","华语","流行","摇滚","民谣","电子","说唱","轻音乐","影视原声","怀旧","治愈","夜晚","运动"]}'
}

_lx_chart_fetch() { # <platform> <chart_id> <limit> -> normalized JSON or empty
  _cf_plat="$1"; _cf_id="$2"; _cf_lim="$3"
  case "$_cf_plat" in
    wy)
      curl -s -m 12 -A "$LX_UA" -e "https://music.163.com/" \
        "https://music.163.com/api/playlist/detail?id=$_cf_id" 2>/dev/null | "$LX_JQ" -c --arg lim "$_cf_lim" --arg chart "$_cf_id" '
        def mmss: ((. // 0) / 1000 | floor) as $s | "\(($s/60|floor)):\(if ($s%60)<10 then "0" else "" end)\($s%60)";
        {ok:true, platform:"wy", chart:$chart, title:(.result.name // "网易云榜单"),
         songs: [(.result.tracks // [])[:($lim|tonumber)][] | {
           id:(.id|tostring), name:(.name // ""), singer:([.artists[]?.name] | join(" / ")),
           album:(.album.name // ""), source:"wy",
           meta:{picture:(.album.picUrl // ""), wy:{id:.id, url_id:.id, lyric_id:.id}},
           hash:"", songmid:"", interval:(.duration|mmss), img:(.album.picUrl // "")}]}
        | .count = (.songs|length)' 2>/dev/null ;;
    tx)
      curl -s -m 12 -A "$LX_UA" -e "https://y.qq.com/" \
        "https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg?format=json&platform=h5&needNewCode=1&tpl=3&page=detail&type=top&topid=$_cf_id" 2>/dev/null | "$LX_JQ" -c --arg lim "$_cf_lim" --arg chart "$_cf_id" '
        def mmss: (. // 0) as $s | "\(($s/60|floor)):\(if ($s%60)<10 then "0" else "" end)\($s%60)";
        {ok:true, platform:"tx", chart:$chart, title:(.topinfo.ListName // "QQ音乐榜单"),
         songs: [(.songlist // [])[:($lim|tonumber)][] | .data | {
           id:(.songmid // (.songid|tostring)), name:(.songname // ""),
           singer:([.singer[]?.name] | join(" / ")), album:(.albumname // ""), source:"tx",
           meta:{qq:{mid:(.songmid // ""), songid:(.songid // "")}, mid:(.songmid // "")},
           hash:"", songmid:(.songmid // ""), interval:(.interval|mmss), img:""}]}
        | .count = (.songs|length)' 2>/dev/null ;;
    kw)
      curl -s -m 12 -A "$LX_UA" \
        "http://kbangserver.kuwo.cn/ksong.s?from=pc&fmt=json&pn=0&rn=$_cf_lim&type=bang&data=content&id=$_cf_id&show_copyright_off=1&pcmp4=1&isbang=1" 2>/dev/null | "$LX_JQ" -c --arg chart "$_cf_id" '
        {ok:true, platform:"kw", chart:$chart, title:(.name // "酷我榜单"),
         songs: [(.musiclist // [])[] | {
           id:(.id|tostring), name:(.name // ""), singer:(.artist // ""),
           album:(.album // ""), source:"kw", meta:{kw:{id:.id}},
           hash:"", songmid:"", interval:"", img:""}]}
        | .count = (.songs|length)' 2>/dev/null ;;
    kg)
      curl -s -m 12 -A "$LX_UA" \
        "http://mobilecdn.kugou.com/api/v3/rank/song?version=9108&ranktype=1&plat=0&pagesize=$_cf_lim&area_code=1&page=1&rankid=$_cf_id&with_res_tag=1" 2>/dev/null | sed 's/<!--KG_TAG_RES_START-->//' | "$LX_JQ" -c --arg chart "$_cf_id" '
        def mmss: (. // 0) as $s | "\(($s/60|floor)):\(if ($s%60)<10 then "0" else "" end)\($s%60)";
        {ok:true, platform:"kg", chart:$chart, title:"酷狗榜单",
         songs: [(.data.info // [])[] | {
           id:(.hash // ""), name:(.songname // ""),
           singer:(([.authors[]?.author_name] | join(" / ")) as $a | if $a == "" then ((.filename // "") | split(" - ")[0]) else $a end),
           album:(.album_name // ""), source:"kg", meta:{kg:{hash:(.hash // "")}},
           hash:(.hash // ""), songmid:"", interval:(.duration|mmss), img:""}]}
        | .count = (.songs|length)' 2>/dev/null ;;
  esac
}

lx_chart_songs() { # <platform> <chart_id> [limit]
  _cs_plat="$1"; _cs_id="$2"; _cs_lim="${3:-30}"
  case "$_cs_plat" in wy|tx|kw|kg) ;; *) printf '{"ok":false,"error":"不支持的平台"}'; return 1 ;; esac
  case "$_cs_id" in ''|*[!0-9]*) printf '{"ok":false,"error":"非法榜单 id"}'; return 1 ;; esac
  case "$_cs_lim" in ''|*[!0-9]*) _cs_lim=30 ;; esac
  [ "$_cs_lim" -gt 50 ] && _cs_lim=50; [ "$_cs_lim" -lt 1 ] && _cs_lim=30
  mkdir -p "$LX_CHART_CACHE_DIR" 2>/dev/null
  _cs_cache="$LX_CHART_CACHE_DIR/${_cs_plat}_${_cs_id}_${_cs_lim}.json"
  _cs_now=$(date +%s 2>/dev/null); _cs_mt=$(${LX_STAT:-/usr/libexec/webui/busybox stat} -c %Y "$_cs_cache" 2>/dev/null || echo 0)
  if [ -s "$_cs_cache" ] && [ $(( _cs_now - _cs_mt )) -lt 1800 ]; then
    cat "$_cs_cache"; return 0
  fi
  _cs_out=$(_lx_chart_fetch "$_cs_plat" "$_cs_id" "$_cs_lim")
  case "$_cs_out" in
    *'"count":'[1-9]*)
      printf '%s' "$_cs_out" > "$_cs_cache" 2>/dev/null
      printf '%s' "$_cs_out" ;;
    *)
      if [ -s "$_cs_cache" ]; then cat "$_cs_cache"
      else printf '{"ok":false,"error":"榜单拉取失败，请稍后重试","platform":"%s","chart":"%s"}' "$_cs_plat" "$_cs_id"; return 1; fi ;;
  esac
}

lx_playlist_recommend() { # [cat] [limit]  (NetEase playlists)
  _pr_cat="${1:-推荐}"; _pr_lim="${2:-20}"
  case "$_pr_lim" in ''|*[!0-9]*) _pr_lim=20 ;; esac
  [ "$_pr_lim" -gt 30 ] && _pr_lim=30; [ "$_pr_lim" -lt 1 ] && _pr_lim=20
  case "$_pr_cat" in
    推荐|华语|流行|摇滚|民谣|电子|说唱|轻音乐|影视原声|怀旧|治愈|夜晚|运动) ;;
    *) printf '{"ok":false,"error":"不支持的分类"}'; return 1 ;;
  esac
  mkdir -p "$LX_CHART_CACHE_DIR" 2>/dev/null
  _pr_cache="$LX_CHART_CACHE_DIR/pl_$(printf '%s' "$_pr_cat" | md5sum | cut -c1-8)_${_pr_lim}.json"
  _pr_now=$(date +%s 2>/dev/null); _pr_mt=$(${LX_STAT:-/usr/libexec/webui/busybox stat} -c %Y "$_pr_cache" 2>/dev/null || echo 0)
  if [ -s "$_pr_cache" ] && [ $(( _pr_now - _pr_mt )) -lt 1800 ]; then
    cat "$_pr_cache"; return 0
  fi
  if [ "$_pr_cat" = "推荐" ]; then
    _pr_out=$(curl -s -m 12 -A "$LX_UA" -e "https://music.163.com/" \
      "https://music.163.com/api/personalized/playlist?limit=$_pr_lim" 2>/dev/null | "$LX_JQ" -c --arg cat "$_pr_cat" '
      {ok:true, cat:$cat, playlists:[(.result // [])[] | {
        id:(.id|tostring), name:(.name // ""), playCount:(.playCount // 0 | floor),
        trackCount:(.trackCount // 0), img:(.picUrl // ""), creator:""}]}
      | .count = (.playlists|length)' 2>/dev/null)
  else
    _pr_out=$(curl -s -m 12 -A "$LX_UA" -e "https://music.163.com/" -G \
      "https://music.163.com/api/playlist/list" \
      --data-urlencode "cat=$_pr_cat" --data-urlencode "order=hot" \
      --data-urlencode "limit=$_pr_lim" --data-urlencode "offset=0" 2>/dev/null | "$LX_JQ" -c --arg cat "$_pr_cat" '
      {ok:true, cat:$cat, playlists:[(.playlists // [])[] | {
        id:(.id|tostring), name:(.name // ""), playCount:(.playCount // 0 | floor),
        trackCount:(.trackCount // 0), img:(.coverImgUrl // ""),
        creator:(.creator.nickname // "")}]}
      | .count = (.playlists|length)' 2>/dev/null)
  fi
  case "$_pr_out" in
    *'"count":'[1-9]*)
      printf '%s' "$_pr_out" > "$_pr_cache" 2>/dev/null
      printf '%s' "$_pr_out" ;;
    *)
      if [ -s "$_pr_cache" ]; then cat "$_pr_cache"
      else printf '{"ok":false,"error":"歌单拉取失败，请稍后重试"}'; return 1; fi ;;
  esac
}

lx_playlist_songs() { # <netease_playlist_id> [limit]
  _ps_id="$1"; _ps_lim="${2:-50}"
  case "$_ps_id" in ''|*[!0-9]*) printf '{"ok":false,"error":"非法歌单 id"}'; return 1 ;; esac
  case "$_ps_lim" in ''|*[!0-9]*) _ps_lim=50 ;; esac
  [ "$_ps_lim" -gt 100 ] && _ps_lim=100; [ "$_ps_lim" -lt 1 ] && _ps_lim=50
  _ps_out=$(_lx_chart_fetch wy "$_ps_id" "$_ps_lim")
  case "$_ps_out" in
    *'"count":'[1-9]*) printf '%s' "$_ps_out" ;;
    *) printf '{"ok":false,"error":"歌单歌曲拉取失败（可能为空或已下架）"}'; return 1 ;;
  esac
}

_lx_url_alive() { # <url> -> rc0 if CDN actually serves audio bytes
  # 2026-12-26: qdy returns HTTP 200 with a 17-byte error body; a
  # code-only check let it win the source race and playback then
  # burned the full verify timeout. Require real bytes too.
  _ua_out=$(curl -s --connect-timeout 2 -m 2 -r 0-8191 -o /dev/null -w '%{http_code}:%{size_download}' -- "$1" 2>/dev/null)
  _ua_code=${_ua_out%%:*}; _ua_size=${_ua_out##*:}
  case "$_ua_size" in ''|*[!0-9]*) _ua_size=0 ;; esac
  case "$_ua_code" in 200|206) [ "$_ua_size" -ge 512 ] ;; *) return 1 ;; esac
}

# --- play-url cache + parallel source race + prefetch (2026-12-26) ---
# Measured on device: sequential chain feichangdao(20s empty) ->
# qdy(url 3.5s, alive fail 7.9s) -> allinone = 21s to first sound.
# Fixes: race every enabled source in parallel (first alive wins),
# cache the winning signed URL 5min, and prefetch top list songs in
# the background while the user is still reading the list, so the
# click path is cache -> player only.
LX_URL_CACHE_DIR="${LX_URL_CACHE_DIR:-/tmp/lx_url_cache2}"
LX_URL_CACHE_TTL=300
lx_url_key() { printf '%s|%s' "$1" "$2" | md5sum 2>/dev/null | awk '{print $1}'; }
lx_url_cache_get() { # <song_json> <quality> -> "src<TAB>url" or empty
  _cg_f="$LX_URL_CACHE_DIR/$(lx_url_key "$1" "$2")"
  [ -f "$_cg_f" ] || return 1
  _cg_ts=$(sed -n '1p' "$_cg_f" 2>/dev/null); case "$_cg_ts" in ''|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s 2>/dev/null || echo 0) - _cg_ts )) -lt "$LX_URL_CACHE_TTL" ] || return 1
  _cg_src=$(sed -n '2p' "$_cg_f" 2>/dev/null); _cg_url=$(sed -n '3p' "$_cg_f" 2>/dev/null)
  case "$_cg_url" in http://*|https://*) printf '%s\t%s' "$_cg_src" "$_cg_url" ;; *) return 1 ;; esac
}
lx_url_cache_put() { # <song_json> <quality> <src> <url>
  mkdir -p "$LX_URL_CACHE_DIR" 2>/dev/null || return 1
  printf '%s\n%s\n%s\n' "$(date +%s 2>/dev/null || echo 0)" "$3" "$4" \
    > "$LX_URL_CACHE_DIR/$(lx_url_key "$1" "$2")" 2>/dev/null
}
lx_url_cache_del() { rm -f "$LX_URL_CACHE_DIR/$(lx_url_key "$1" "$2")" 2>/dev/null; }
lx_src_chain() { # <preferred_id> -> enabled sources, preferred first, builtin last
  _ch="$1"
  for _ch_alt in $(awk -F'\t' '$4=="1"{print $1}' "$LX_SRC_IDX" 2>/dev/null) "$LX_SRC_BUILTIN"; do
    case " $_ch " in *" $_ch_alt "*) ;; *) _ch="$_ch $_ch_alt" ;; esac
  done
  printf '%s' "$_ch"
}
lx_src_resolve_url() { # <song_json> <preferred_id> <quality> -> "src<TAB>url<TAB>cached01"
  _rs_song="$1"; _rs_id="$2"; _rs_q="$3"
  _rs_hit=$(lx_url_cache_get "$_rs_song" "$_rs_q")
  if [ -n "$_rs_hit" ]; then printf '%s\t1' "$_rs_hit"; return 0; fi
  # click during prefetch of the same list: wait for its cache
  # instead of starting a second 4-source race (load collapse)
  # Foreground click never waits for the background prefetch lock (that
  # wait added up to 6s to song/play). Just check cache and proceed.
  _rs_hit=$(lx_url_cache_get "$_rs_song" "$_rs_q")
  [ -n "$_rs_hit" ] && { printf '%s\t1' "$_rs_hit"; return 0; }
  _rs_dir=$(mktemp -d /tmp/lx_resolve.XXXXXX 2>/dev/null) || return 1
  _rs_pids=""
  _rs_n=0
  _rs_max=2; [ "${LX_PF_MAX_SRC:-0}" = "1" ] && _rs_max=1
  for _rs_src in $(lx_src_chain "$_rs_id"); do
    # cap parallel qjs storms on the 128MB board (prefetch=1, foreground=2)
    [ "$_rs_n" -ge "$_rs_max" ] && break
    _rs_n=$((_rs_n + 1))
    ( LX_JOB_FILE="$_rs_dir/$_rs_src.job"; export LX_JOB_FILE
      if [ "$_rs_src" = "$LX_SRC_BUILTIN" ]; then
        _rs_url=$(LX_SRC_ALLOW_DISABLED=1 lx_src_song_url "$_rs_src" "$_rs_song" "$_rs_q")
      else
        _rs_url=$(lx_src_song_url "$_rs_src" "$_rs_song" "$_rs_q")
      fi
      case "$_rs_url" in
        http://*|https://*) _lx_url_alive "$_rs_url" && printf '%s\t%s' "$_rs_src" "$_rs_url" > "$_rs_dir/$_rs_src.out" ;;
      esac
      printf 'done' > "$_rs_dir/$_rs_src.done" ) </dev/null >/dev/null 2>&1 &
    _rs_pids="$_rs_pids $!:$_rs_src"
  done
  _rs_win=""; _rs_waited=0
  while [ "$_rs_waited" -lt 30 ]; do
    _rs_all=1
    for _rs_pp in $_rs_pids; do
      _rs_src=${_rs_pp##*:}
      if [ -s "$_rs_dir/$_rs_src.out" ]; then _rs_win=$(cat "$_rs_dir/$_rs_src.out" 2>/dev/null); break; fi
      [ -f "$_rs_dir/$_rs_src.done" ] || _rs_all=0
    done
    [ -n "$_rs_win" ] && break
    [ "$_rs_all" = "1" ] && break
    sleep 0.1 2>/dev/null || sleep 1
    _rs_waited=$((_rs_waited + 1))
  done
  for _rs_pp in $_rs_pids; do
    _rs_pid=${_rs_pp%%:*}; _rs_src=${_rs_pp##*:}
    [ -f "$_rs_dir/$_rs_src.done" ] && continue
    pkill -f "$_rs_dir/$_rs_src.job" >/dev/null 2>&1
    kill "$_rs_pid" >/dev/null 2>&1
  done
  rm -rf "$_rs_dir" 2>/dev/null
  [ -n "$_rs_win" ] || return 1
  lx_url_cache_put "$_rs_song" "$_rs_q" "${_rs_win%%	*}" "${_rs_win#*	}"
  printf '%s\t0' "$_rs_win"
}
lx_src_prefetch_songs() { # <songs_json_array> <quality> [limit] [preferred_id]
  # Fire-and-forget: resolve top songs (parallel source race each,
  # sequential across songs to bound load) + warm the https proxy,
  # while the user reads the list. One prefetch at a time.
  _pf_songs="$1"; _pf_q="${2:-128k}"; _pf_lim="${3:-5}"; _pf_id="${4:-$(lx_src_current)}"
  case "$_pf_q" in 128k|320k|flac|flac24bit) ;; *) _pf_q=128k ;; esac
  case "$_pf_lim" in ''|*[!0-9]*) _pf_lim=5 ;; esac
  [ "$_pf_lim" -gt 8 ] && _pf_lim=8
  ( trap '' HUP
    _pf_lock=/tmp/lx_prefetch.lock
    if ! mkdir "$_pf_lock" 2>/dev/null; then
      # stale lock from a killed prefetch: steal after 120s
      _pf_age=$(( $(date +%s 2>/dev/null || echo 0) - $(date -r "$_pf_lock" +%s 2>/dev/null || echo 0) ))
      [ "$_pf_age" -lt 120 ] && exit 0
      rmdir "$_pf_lock" 2>/dev/null; mkdir "$_pf_lock" 2>/dev/null || exit 0
    fi
    lx_src_proxy_ensure >/dev/null 2>&1
    printf '%s' "$_pf_songs" | "$LX_JQ" -c ".[0:$_pf_lim][]" 2>/dev/null > /tmp/lx_pf_songs.$$
    # sequential across songs, single source each; abort immediately if a
    # foreground search/play happened in the last 3s (128MB board CPU guard)
    while IFS= read -r _pf_song; do
      [ -n "$_pf_song" ] || continue
      [ -d /tmp/lx_play.lock ] && break
      _pf_fg=$(cat /tmp/lx_fg_busy 2>/dev/null)
      case "$_pf_fg" in ''|*[!0-9]*) ;; *)
        _pf_now=$(date +%s 2>/dev/null || echo 0)
        [ $(( _pf_now - _pf_fg )) -le 3 ] && break ;;
      esac
      lx_url_cache_get "$_pf_song" "$_pf_q" >/dev/null 2>&1 && continue
      LX_PF_MAX_SRC=1 LX_NO_PF_WAIT=1 lx_src_resolve_url "$_pf_song" "$_pf_id" "$_pf_q" >/dev/null 2>&1
    done < /tmp/lx_pf_songs.$$
    rm -f /tmp/lx_pf_songs.$$ 2>/dev/null
    rmdir "$_pf_lock" 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
  printf '{"ok":true,"prefetching":%s,"quality":"%s"}' "$_pf_lim" "$_pf_q"
}

lx_src_play_song() { # <song_json> [source_id] [quality] -> verified playback JSON
  _pp_start=$(lx_now_ms)
  _pp_song="$1"; _pp_id="${2:-$(lx_src_current)}"; _pp_q="${3:-128k}"
  case "$_pp_q" in 128k|320k|flac|flac24bit) ;; *) _pp_q=128k ;; esac
  # no jq in click path (~520ms startup): fields via expansion
  case "$_pp_song" in '{'*'}') ;; *) printf '{"ok":false,"error":"歌曲信息非法"}'; return 1 ;; esac
  _pp_rest=${_pp_song#*\"name\":\"}; _pp_name=${_pp_rest%%\"*};
  case "$_pp_rest" in "$_pp_song") _pp_name="" ;; esac
  _pp_rest=${_pp_song#*\"singer\":\"}; _pp_singer=${_pp_rest%%\"*};
  case "$_pp_rest" in "$_pp_song") _pp_singer="" ;; esac
  [ -n "$_pp_name" ] || { printf '{"ok":false,"error":"歌曲信息缺少歌名"}'; return 1; }
  _pp_label="${_pp_name}${_pp_singer:+ - $_pp_singer}"
  _pp_try=0
  while [ "$_pp_try" -lt 2 ]; do
    _pp_try=$((_pp_try + 1))
    # parallel source race / prefetched cache (was: sequential chain,
    # measured 21s when early sources timed out)
    _pp_resolved=$(lx_src_resolve_url "$_pp_song" "$_pp_id" "$_pp_q")
    [ -n "$_pp_resolved" ] || break
    _pp_try_src=$(printf '%s' "$_pp_resolved" | cut -f1)
    _pp_url=$(printf '%s' "$_pp_resolved" | cut -f2)
    _pp_cached=$(printf '%s' "$_pp_resolved" | cut -f3)
    case "$_pp_url" in
      http://*) _pp_play="$_pp_url" ;;
      https://*) _pp_play=$(lx_src_proxy_url "$_pp_url") ;;
      *) break ;;
    esac
    _pp_res=$(music_play_url "$_pp_play" "$_pp_label" 2>/dev/null)
    case "$_pp_res" in
      *'"verified":true'*|*'"accepted":true'*) ;;
      *)
        case "$_pp_play" in
          http://127.0.0.1:$LX_PROXY_PORT/*) ;;
          *) _pp_play=$(lx_src_proxy_url "$_pp_url")
             _pp_res=$(music_play_url "$_pp_play" "$_pp_label" 2>/dev/null) ;;
        esac ;;
    esac
    case "$_pp_res" in
      *'"verified":true'*|*'"accepted":true'*)
        printf '%s' "$_pp_song" > "$LX_SRC_DIR/last_song.json" 2>/dev/null
        printf '%s' "$_pp_try_src" > "$LX_SRC_DIR/last_source" 2>/dev/null
        printf '{"ok":true,"verified":true,"source":"%s","quality":"%s","cached_url":%s,"elapsed_ms":%s,"name":"%s","singer":"%s","label":"%s"}' \
          "$_pp_try_src" "$_pp_q" "$([ "$_pp_cached" = "1" ] && echo true || echo false)" \
          "$(( $(lx_now_ms) - _pp_start ))" \
          "$(printf '%s' "$_pp_name" | jesc)" "$(printf '%s' "$_pp_singer" | jesc)" "$(printf '%s' "$_pp_label" | jesc)"
        return 0 ;;
    esac
    # cached signed URL died between prefetch and click: drop it and
    # resolve fresh once; a fresh URL failing playback is final.
    if [ "$_pp_cached" = "1" ]; then lx_url_cache_del "$_pp_song" "$_pp_q"; else break; fi
  done
  # all sources failed for this exact song: search by name+singer and
  # play the best match through the same chain (guarded, no recursion)
  if [ "${LX_NO_FALLBACK:-0}" != "1" ]; then
    _pp_s=$(lx_src_search "$_pp_name $_pp_singer" 2>/dev/null)
    printf '%s' "$(lx_json_songs "$_pp_s")" | "$LX_JQ" -c '.[0:3][]' 2>/dev/null > "/tmp/lx_pp_songs.$$"
    while IFS= read -r _pp_alt_song; do
      [ -n "$_pp_alt_song" ] || continue
      _pp_fb=$(LX_NO_FALLBACK=1 lx_src_play_song "$_pp_alt_song" "$_pp_id" "$_pp_q" 2>/dev/null)
      case "$_pp_fb" in
        *'"verified":true'*|*'"accepted":true'*) rm -f "/tmp/lx_pp_songs.$$"; printf '%s' "$_pp_fb"; return 0 ;;
      esac
    done < "/tmp/lx_pp_songs.$$"
    rm -f "/tmp/lx_pp_songs.$$"
  fi
  printf '{"ok":false,"error":"所有音源均未返回可用直链（该歌可能需会员或已下架）"}'
  return 1
}
