#!/bin/sh

FEAT_DIR="${FEAT_DIR:-/data/webui}"
FEAT_IR_DIR="$FEAT_DIR/ir_scenes"
FEAT_POD_DIR="$FEAT_DIR/podcast"
FEAT_EQ_BASE="${FEAT_EQ_BASE:-/usr/share/tas5805m/eq_stock.txt}"
FEAT_TASEQ="${FEAT_TASEQ:-/usr/bin/taseq}"
FEAT_TAS_LOCK="${FEAT_TAS_LOCK:-/usr/bin/tas_lock}"
FEAT_TAS_SYS="${FEAT_TAS_SYS:-/sys/devices/i2c-2/2-002c}"
FEAT_IR_SYS="${FEAT_IR_SYS:-/sys/ir_tx_gpio/ir_data}"
FEAT_IR_DB="${FEAT_IR_DB:-/usr/share/ir/ir_db.tsv}"
feat_ir_db_cat() { if [ -f "$FEAT_IR_DB" ]; then cat "$FEAT_IR_DB" 2>/dev/null; else gzip -dc /usr/share/ir/ir_db.tsv.gz 2>/dev/null; fi; }
FEAT_IRCTL="${FEAT_IRCTL:-/usr/bin/irctl}"
FEAT_PROC="${FEAT_PROC:-/proc}"
FEAT_THERMAL="${FEAT_THERMAL:-/sys/class/thermal}"
FEAT_TMP="${FEAT_TMP:-/tmp}"
FEAT_CHILDREN_CONF="$FEAT_DIR/children.conf"
FEAT_BUTTONS_CONF="$FEAT_DIR/buttons.conf"
FEAT_LED_CONF="$FEAT_DIR/led.conf"
FEAT_POD_CONF="$FEAT_DIR/podcast.conf"
FEAT_TIMER_CONF="$FEAT_DIR/audiobook_timer.conf"

[ -f /usr/libexec/webui/conf_atomic.sh ] && . /usr/libexec/webui/conf_atomic.sh
[ -f /usr/libexec/webui/auth.sh ] && . /usr/libexec/webui/auth.sh

feat_ensure() {
  mkdir -p "$FEAT_DIR" "$FEAT_IR_DIR" "$FEAT_POD_DIR" 2>/dev/null
}

# Names may be ASCII or UTF-8 (e.g. Chinese scene/EQ names from the UI).
# On disk, non-ASCII names are hex-encoded with a "u~" prefix (a char the
# validator rejects in user input, so no collision with legacy names).
feat_name_ok() {
  [ -n "$1" ] && [ "${#1}" -le 96 ] || return 1
  case "$1" in
    .|..|*'~'*|*/*|*\\*|*'"'*|*"'"*|*'`'*|*'$'*|*';'*|*'&'*|*'|'*|*'<'*|*'>'*|*':'*|*'*'*|*'?'*|*'#'*) return 1 ;;
  esac
  # reject control bytes; allow ASCII alnum/-/_/space and UTF-8 bytes
  printf '%s' "$1" | awk '{ for (i=1;i<=length($0);i++) { c=substr($0,i,1);
    if (c ~ /[A-Za-z0-9_ -]/) continue; if (c >= "\200") continue; exit 1 } }'
}
feat_name_enc() { # <display name> -> stored filename component
  case "$1" in
    *[!A-Za-z0-9_-]*)
      if command -v hexdump >/dev/null 2>&1; then
        printf 'u~%s' "$(printf '%s' "$1" | hexdump -v -e '1/1 "%02x"')"
      else
        printf 'u~%s' "$(printf '%s' "$1" | od -An -tx1 | tr -d ' \n')"
      fi ;;
    *) printf '%s' "$1" ;;
  esac
}
feat_name_dec() { # <stored component> -> display name
  case "$1" in
    'u~'*)
      _h="${1#u~}"; _o=""
      while [ "${#_h}" -ge 2 ]; do
        _b="${_h%${_h#??}}"; _h="${_h#??}"
        _o="$_o\\$(printf '%03o' "0x$_b" 2>/dev/null)"
      done
      printf '%b' "$_o" ;;
    *) printf '%s' "$1" ;;
  esac
}
feat_name_trim() { printf '%s' "$1" | tr -d '\r\n' | sed 's/^ *//; s/ *$//'; }
feat_is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) [ "${#1}" -le 10 ] ;; esac; }
feat_kv_get() { # <file> <key> [default]
  _v=""
  [ -f "$1" ] && _v=$(sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1)
  if [ -n "$_v" ]; then printf '%s' "$_v"; else printf '%s' "$3"; fi
}
feat_kv_set() { # <file> <key> <value> : atomic, readback-verified
  case "$2" in ''|*[!A-Za-z0-9_]*) return 1 ;; esac
  _f="$1"; _k="$2"; _v=$(printf '%s' "$3" | tr -d '\r\n')
  mkdir -p "$(dirname "$_f")" 2>/dev/null
  _t="$_f.tmp.$$"
  : > "$_t" 2>/dev/null && chmod 600 "$_t" 2>/dev/null || { rm -f "$_t"; return 1; }
  { [ -f "$_f" ] && grep -v "^${_k}=" "$_f" 2>/dev/null; printf '%s=%s\n' "$_k" "$_v"; } > "$_t" 2>/dev/null \
    && mv -f "$_t" "$_f" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 1; }
  sync "$_f" 2>/dev/null || sync 2>/dev/null
  [ "$(feat_kv_get "$_f" "$_k")" = "$_v" ]
}
feat_atomic_write() { # <file> : stdin -> file, atomic
  _f="$1"; mkdir -p "$(dirname "$_f")" 2>/dev/null
  _t="$_f.tmp.$$"
  : > "$_t" 2>/dev/null && chmod 600 "$_t" 2>/dev/null || { rm -f "$_t"; return 1; }
  cat > "$_t" 2>/dev/null && mv -f "$_t" "$_f" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 1; }
  sync "$_f" 2>/dev/null || sync 2>/dev/null
}
feat_sha256() { printf '%s' "$1" | sha256sum 2>/dev/null | awk '{print $1}'; }
feat_now() { date +%s 2>/dev/null; }
feat_log() { logger -t "lx06-features" "$1" 2>/dev/null; }
feat_jesc() {
  if command -v jesc >/dev/null 2>&1; then printf '%s' "$1" | jesc;
  else printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n\t' '   '; fi
}
feat_bool() { [ "$1" = "1" ] && printf 'true' || printf 'false'; }

feat_guard_pid() { # <name> -> pid if alive
  _p=$(cat "$FEAT_TMP/${1}_guard.pid" 2>/dev/null)
  case "$_p" in ''|*[!0-9]*) return 1 ;; esac
  [ -d "/proc/$_p" ] || return 1
  printf '%s' "$_p"
}
feat_guard_sync() {
  _name="$1"; _bin="$2"; _want="$3"
  if [ "$_want" = "1" ]; then
    feat_guard_pid "$_name" >/dev/null && return 0
    [ -x "$_bin" ] || return 1
    ( "$_bin" daemon </dev/null >/dev/null 2>&1 & ) 2>/dev/null
    _i=0
    while [ "$_i" -lt 20 ]; do
      feat_guard_pid "$_name" >/dev/null && return 0
      sleep 0.1 2>/dev/null || sleep 1
      _i=$((_i + 1))
    done
    return 1
  else
    _p=$(feat_guard_pid "$_name") || return 0
    kill "$_p" 2>/dev/null
    _i=0
    while [ "$_i" -lt 20 ] && [ -d "/proc/$_p" ]; do
      sleep 0.1 2>/dev/null || sleep 1
      _i=$((_i + 1))
    done
    [ ! -d "/proc/$_p" ]
  fi
}

FEAT_EQ_FREQS="70 156 550 1180 4000 5000 7500 13000"
FEAT_EQ_SLOTS="2 3 4 7 11 8 9 10"
FEAT_EQ_QS="1.0 1.4 1.05 2.5 2.5 2.35 1.43 1.5"

feat_eq_gains_ok() {
  printf '%s' "$1" | awk -F, '
    NF != 8 { exit 1 }
    { for (i = 1; i <= 8; i++) {
        if ($i !~ /^-?[0-9]+(\.[0-9])?$/) exit 1
        if ($i + 0 < -6 || $i + 0 > 6) exit 1
      } }'
}

feat_eq_gen() {
  [ -f "$FEAT_EQ_BASE" ] || return 1
  awk -v gains="$1" -v slots="$FEAT_EQ_SLOTS" -v freqs="$FEAT_EQ_FREQS" -v qs="$FEAT_EQ_QS" '
    function hex32(v,   s, d, i) {
      v = int(v + (v >= 0 ? 0.5 : -0.5))
      if (v < 0) v += 4294967296
      s = ""
      for (i = 0; i < 8; i++) {
        d = v % 16; v = int(v / 16)
        s = substr("0123456789abcdef", d + 1, 1) s
      }
      return s
    }
    function coeff(g, f, q,   A, w, alpha, cw, b0, b1, b2, a0, a1, a2) {
      if (g == 0) return "08000000 00000000 00000000 00000000 00000000"
      A = 10 ^ (g / 40); w = 2 * 3.14159265358979 * f / 48000
      alpha = sin(w) / (2 * q); cw = cos(w)
      b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
      a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
      return hex32(b0 / a0 * 134217728) " " hex32(b1 / a0 * 134217728) " " \
             hex32(b2 / a0 * 134217728) " " hex32(-a1 / a0 * 134217728) " " \
             hex32(-a2 / a0 * 134217728)
    }
    BEGIN {
      ng = split(gains, G, ","); split(slots, S, " ")
      split(freqs, F, " "); split(qs, Q, " ")
      for (i = 1; i <= ng; i++) band[S[i]] = coeff(G[i] + 0, F[i] + 0, Q[i] + 0)
    }
    $1 == "L" && ($2 in band) { printf "L %2d %s\n", $2, band[$2]; next }
    { sub(/\r$/, ""); print }   # stock eq_*.txt are CRLF; emit LF
  ' "$FEAT_EQ_BASE" > "$2.tmp.$$" 2>/dev/null || { rm -f "$2.tmp.$$"; return 1; }
  [ "$(grep -cE '^[LR] *[0-9]+ [0-9a-f]{8}( [0-9a-f]{8}){4}$' "$2.tmp.$$" 2>/dev/null)" = "30" ] \
    || { rm -f "$2.tmp.$$"; return 1; }
  mv -f "$2.tmp.$$" "$2" 2>/dev/null
}

feat_eq_file() { printf '%s/eq_custom_%s.txt' "$FEAT_DIR" "$(feat_name_enc "$1")"; }
feat_eq_meta() { printf '%s/eq_custom_%s.meta' "$FEAT_DIR" "$(feat_name_enc "$1")"; }

feat_eq_apply_file() {
  [ -x "$FEAT_TASEQ" ] || return 1
  [ -e "$FEAT_TAS_SYS" ] || return 1
  if [ -f "$FEAT_DIR/loudness_enabled" ]; then
    case "$(feat_kv_get "$FEAT_DIR/tas_eq.conf" preset stock)" in
      *_pro) return 3 ;;
    esac
  fi
  [ -f "$FEAT_TAS_LOCK" ] && . "$FEAT_TAS_LOCK"
  command -v tas_lock_acquire >/dev/null 2>&1 || return 1
  tas_lock_acquire || return $?
  _rc=0
  i2cset -f -y 2 0x2c 0x00 0x00 >/dev/null 2>&1 || _rc=1
  [ "$_rc" = "0" ] && { i2cset -f -y 2 0x2c 0x7f 0x00 >/dev/null 2>&1 || _rc=1; }
  [ "$_rc" = "0" ] && { i2cset -f -y 2 0x2c 0x00 0x00 >/dev/null 2>&1 || _rc=1; }
  _m=""
  [ "$_rc" = "0" ] && _m=$(i2cget -f -y 2 0x2c 0x66 2>/dev/null)
  if [ "$_rc" = "0" ] && [ "$_m" != "0x84" ]; then
    i2cset -f -y 2 0x2c 0x66 0x84 >/dev/null 2>&1 || _rc=1
    _m=$(i2cget -f -y 2 0x2c 0x66 2>/dev/null)
    [ "$_m" = "0x84" ] || _rc=1
  fi
  if [ "$_rc" = "0" ]; then
    "$FEAT_TASEQ" write "$1" >/dev/null 2>&1 || _rc=1
    [ "$_rc" = "0" ] && { "$FEAT_TASEQ" verify "$1" >/dev/null 2>&1 || _rc=1; }
  fi
  if [ "$_rc" = "0" ]; then
    # gain re-assert also returns chip to Book0/Page0; failure is real
    if [ -x /usr/bin/audio_gain ]; then
      /usr/bin/audio_gain apply >/dev/null 2>&1 || _rc=1
    else
      _rc=1
    fi
  fi
  tas_lock_release
  return $_rc
}

feat_eq_active() { cat "$FEAT_DIR/eq_custom_active" 2>/dev/null | tr -d '\r\n'; }

feat_eq_list_json() {
  _out=""; _first=1
  for _meta in "$FEAT_DIR"/eq_custom_*.meta; do
    [ -f "$_meta" ] || continue
    _n=$(basename "$_meta" .meta); _n=$(feat_name_dec "${_n#eq_custom_}")
    feat_name_ok "$_n" || continue
    [ -f "$(feat_eq_file "$_n")" ] || continue
    _g=$(feat_kv_get "$_meta" gains "0,0,0,0,0,0,0,0")
    _act=false; [ "$(feat_eq_active)" = "$_n" ] && _act=true
    [ "$_first" = "1" ] && _first=0 || _out="$_out,"
    _out="$_out{\"name\":\"$(feat_jesc "$_n")\",\"gains\":\"$(feat_jesc "$_g")\",\"active\":$_act}"
  done
  printf '[%s]' "$_out"
}

# Normalize scene steps to canonical "code:delay_ms,code:delay_ms".
# Accepts comma / semicolon / newline separated steps (UI: one per line),
# delay optional (default 0). Code is cat/brand/device/key from the IR
# library (key may contain spaces, e.g. "Round points") or a RAW pulse
# list joined with '+'. Prints canonical form, or nothing on error.
feat_ir_steps_norm() {
  printf '%s' "$1" | tr '\r;\n' ',,' | awk -F, '
    function trim(s) { gsub(/^ +| +$/, "", s); return s }
    { n = 0; out = ""
      for (i = 1; i <= NF; i++) {
        t = trim($i); if (t == "") continue
        n++; if (n > 20) exit 1
        code = t; delay = 0
        if (match(t, /:[0-9]+$/)) {
          delay = substr(t, RSTART + 1) + 0
          code = trim(substr(t, 1, RSTART - 1))
        }
        if (code !~ /^[0-9A-Za-z_+\.\/-][0-9A-Za-z_+\.\/ :-]*$/) exit 1
        if (code ~ /\.\./) exit 1
        # Library code is cat/brand/device/key; the key itself may
        # contain / and : (373 keys like MD/TAPE, 12 like Mode: Clean
        # in ir_db) -- only the first three / are separators. A step
        # without / must be a RAW pulse list: even count, 1..1000000us
        # each, same rule as the /ir RAW endpoint. Garbage steps are
        # rejected at save time instead of failing silently at run.
        if (code ~ /\//) {
          if (code !~ /^[^\/]+\/[^\/]+\/[^\/]+\/.+$/) exit 1
        } else {
          np = split(code, pp, /\+/)
          if (np < 2 || np % 2 != 0) exit 1
          for (j = 1; j <= np; j++)
            if (pp[j] !~ /^[0-9]+$/ || pp[j] + 0 < 1 || pp[j] + 0 > 1000000) exit 1
        }
        if (delay > 10000) exit 1
        if (n > 1) out = out ","
        out = out code ":" delay
      }
      if (n < 1) exit 1
      print out }'
}
feat_ir_steps_ok() { [ -n "$(feat_ir_steps_norm "$1")" ]; }
feat_ir_scene_file() { printf '%s/%s.scene' "$FEAT_IR_DIR" "$(feat_name_enc "$1")"; }
feat_ir_list_json() {
  _out=""; _first=1
  for _f in "$FEAT_IR_DIR"/*.scene; do
    [ -f "$_f" ] || continue
    _n=$(feat_name_dec "$(basename "$_f" .scene)")
    feat_name_ok "$_n" || continue
    _steps=$(head -1 "$_f" 2>/dev/null | tr -d '\r\n')
    [ "$_first" = "1" ] && _first=0 || _out="$_out,"
    _out="$_out{\"name\":\"$(feat_jesc "$_n")\",\"steps\":\"$(feat_jesc "$_steps")\"}"
  done
  printf '[%s]' "$_out"
}
feat_ir_running() { [ -f "$FEAT_TMP/ir_scene.running" ] && kill -0 "$(cat "$FEAT_TMP/ir_scene.running" 2>/dev/null)" 2>/dev/null; }

feat_ir_send_one() {
  case "$1" in
    */*/*/*)
      [ -x "$FEAT_IRCTL" ] && { [ -f "$FEAT_IR_DB" ] || [ -f /usr/share/ir/ir_db.tsv.gz ]; } || return 1
      _cat="${1%%/*}"; _r="${1#*/}"; _brand="${_r%%/*}"; _r="${_r#*/}"
      _dev="${_r%%/*}"; _key="${_r#*/}"
      # key may itself contain / (e.g. MD/TAPE): first 3 / split only
      [ -n "$_cat" ] && [ -n "$_brand" ] && [ -n "$_dev" ] && [ -n "$_key" ] || return 1
      _out=$(feat_ir_db_cat | "$FEAT_IRCTL" send "$_cat" "$_brand" "$_dev" "$_key" 2>/dev/null)
      case "$_out" in *'"ok":true'*) return 0 ;; *) return 1 ;; esac
      ;;
    *)
      [ -w "$FEAT_IR_SYS" ] || return 1
      printf '%s' "$1" | tr '+' ',' > "$FEAT_IR_SYS" 2>/dev/null
      ;;
  esac
}

feat_ir_run_worker() {
  _name="$1"; _f=$(feat_ir_scene_file "$_name")
  exec 7>"$FEAT_TMP/ir_scene.lock" 2>/dev/null || return 1
  if ! flock -n 7 2>/dev/null; then
    printf 'busy %s %s\n' "$_name" "$(feat_now)" > "$FEAT_TMP/ir_scene.status" 2>/dev/null
    return 2
  fi
  printf '%s\n' "$$" > "$FEAT_TMP/ir_scene.running" 2>/dev/null
  _steps=$(head -1 "$_f" 2>/dev/null | tr -d '\r\n')
  _rc=0; _sent=0
  _oldifs="$IFS"; IFS=','
  for _step in $_steps; do
    IFS="$_oldifs"
    _code="${_step%:*}"; _delay="${_step##*:}"
    if feat_ir_send_one "$_code"; then _sent=$((_sent + 1)); else _rc=1; feat_log "ir_scene $_name step failed: $_code"; break; fi
    if [ "$_delay" -gt 0 ] 2>/dev/null; then
      sleep "$(awk -v d="$_delay" 'BEGIN{printf "%.3f", d/1000}')" 7>&- 2>/dev/null || sleep 1 7>&-
    fi
    IFS=','
  done
  IFS="$_oldifs"
  rm -f "$FEAT_TMP/ir_scene.running" 2>/dev/null
  if [ "$_rc" = "0" ]; then
    printf 'ok %s sent=%s %s\n' "$_name" "$_sent" "$(feat_now)" > "$FEAT_TMP/ir_scene.status" 2>/dev/null
  else
    printf 'fail %s sent=%s %s\n' "$_name" "$_sent" "$(feat_now)" > "$FEAT_TMP/ir_scene.status" 2>/dev/null
  fi
  flock -u 7 2>/dev/null; exec 7>&-
  return $_rc
}

feat_backup_rel_ok() {
  case "$1" in
    webui/*.conf|webui/*.meta|webui/*.txt|webui/ai/settings.conf|\
    webui/ai/agents/*.conf|webui/ai/agents/*.prompt|\
    webui/ir_scenes/*.scene|webui/podcast/*.episodes|webui/podcast/*.conf|webui/podcast/*.progress|\
    webui/frp/frp.conf|\
    webui/ssrf_allowlist|webui/allowed_host|\
    webui/health_enabled|webui/button_enabled|webui/led_enabled|\
    webui/loudness_enabled|webui/ssh_enabled|webui/ssh_disabled|webui/eq_custom_active)
      ;;
    *) return 1 ;;
  esac
  case "$1" in *..*|/*|*//*) return 1 ;; esac
  case "$1" in
    webui/token|webui/password.hash|webui/first_password.txt|\
    webui/backup_*.tar.gz|webui/MANIFEST.txt) return 1 ;;
  esac
  return 0
}
feat_backup_name_ok() {
  case "$1" in backup_*.tar.gz) ;; *) return 1 ;; esac
  case "$1" in */*|*..*) return 1 ;; esac
  printf '%s' "$1" | grep -Eq '^backup_[0-9]{8}_[0-9]{6}(_pre|_pre_restore)?\.tar\.gz$'
}

feat_backup_export() {
  feat_ensure
  _data_root=$(dirname "$FEAT_DIR")
  _ts=$(date '+%Y%m%d_%H%M%S' 2>/dev/null)
  _name="backup_${_ts}${1:-}.tar.gz"
  [ -f "$FEAT_DIR/$_name" ] && { sleep 1; _ts=$(date '+%Y%m%d_%H%M%S' 2>/dev/null); _name="backup_${_ts}${1:-}.tar.gz"; }
  _stage="$FEAT_TMP/features_backup.$$"
  rm -rf "$_stage" 2>/dev/null
  mkdir -p "$_stage/webui" 2>/dev/null || return 1
  chmod 700 "$_stage" "$_stage/webui" 2>/dev/null
  _count=0
  for _src in "$FEAT_DIR"/*.conf "$FEAT_DIR"/*.meta "$FEAT_DIR"/eq_custom_*.txt \
              "$FEAT_DIR"/ssrf_allowlist "$FEAT_DIR"/allowed_host \
              "$FEAT_DIR"/health_enabled "$FEAT_DIR"/button_enabled \
              "$FEAT_DIR"/led_enabled "$FEAT_DIR"/loudness_enabled \
              "$FEAT_DIR"/ssh_enabled "$FEAT_DIR"/ssh_disabled "$FEAT_DIR"/eq_custom_active \
              "$FEAT_DIR"/ai/settings.conf "$FEAT_DIR"/ai/agents/*.conf \
              "$FEAT_DIR"/ai/agents/*.prompt "$FEAT_IR_DIR"/*.scene \
              "$FEAT_POD_DIR"/*.episodes "$FEAT_POD_DIR"/*.conf \
              "$FEAT_POD_DIR"/*.progress "$FEAT_DIR/frp/frp.conf"; do
    [ -f "$_src" ] || continue
    _rel="webui/${_src#$FEAT_DIR/}"
    feat_backup_rel_ok "$_rel" || continue
    mkdir -p "$_stage/$(dirname "$_rel")" 2>/dev/null
    sed -e 's/^api_key=.*/api_key=****/' \
        -e 's/^pass=.*/pass=****/' \
        -e 's/^password=.*/password=****/' \
        -e 's/^passcode=.*/passcode=****/' \
        -e 's/^webhook_url=.*/webhook_url=****/' \
        -e 's/^proxy=.*/proxy=****/' \
        -e 's/^pin_hash=.*/pin_hash=****/' \
        -e 's/^pin_salt=.*/pin_salt=****/' \
        -e 's/^token=..*/token=****/' \
        -e 's/^client_secret=..*/client_secret=****/' \
        "$_src" > "$_stage/$_rel" 2>/dev/null || continue
    _count=$((_count + 1))
  done
  {
    printf 'LX06 v%s config backup\ncreated=%s\nfiles=%s\n' "$(head -1 /etc/lx06_version 2>/dev/null | tr -d '\r\n ')" "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$_count"
    printf 'note=api_key/pin_hash/frp token+client_secret/proxy masked (****); auth token/password excluded\n'
    ( cd "$_stage" && find webui -type f 2>/dev/null | sort | while read -r _r; do
        printf 'sha256 %s %s\n' "$(sha256sum "$_r" 2>/dev/null | awk '{print $1}')" "$_r"
      done )
  } > "$_stage/MANIFEST.txt" 2>/dev/null
  _tmp="$FEAT_DIR/.$_name.tmp.$$"
  if ! ( cd "$_stage" && tar -czf "$_tmp" MANIFEST.txt webui 2>/dev/null ); then
    rm -rf "$_stage" "$_tmp" 2>/dev/null; return 1
  fi
  rm -rf "$_stage" 2>/dev/null
  mv -f "$_tmp" "$FEAT_DIR/$_name" 2>/dev/null || { rm -f "$_tmp"; return 1; }
  chmod 600 "$FEAT_DIR/$_name" 2>/dev/null
  tar -tzf "$FEAT_DIR/$_name" 2>/dev/null | grep -qx 'MANIFEST.txt' \
    || { rm -f "$FEAT_DIR/$_name"; return 1; }
  _size=$(wc -c < "$FEAT_DIR/$_name" 2>/dev/null | tr -d ' ')
  printf '%s %s %s' "$_name" "${_size:-0}" "$_count"
}

feat_backup_list_json() {
  _out=""; _first=1
  for _f in "$FEAT_DIR"/backup_*.tar.gz; do
    [ -f "$_f" ] || continue
    _n=$(basename "$_f")
    feat_backup_name_ok "$_n" || continue
    _size=$(wc -c < "$_f" 2>/dev/null | tr -d ' ')
    _mt=$(date -r "$_f" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    [ "$_first" = "1" ] && _first=0 || _out="$_out,"
    _out="$_out{\"file\":\"$(feat_jesc "$_n")\",\"size\":${_size:-0},\"mtime\":\"$(feat_jesc "$_mt")\"}"
  done
  printf '[%s]' "$_out"
}

feat_backup_restore() {
  _name="$1"
  feat_backup_name_ok "$_name" || return 2
  _arc="$FEAT_DIR/$_name"
  [ -f "$_arc" ] || return 3
  _listing=$(tar -tzf "$_arc" 2>/dev/null) || return 4
  [ -n "$_listing" ] || return 4
  _bad=0
  printf '%s\n' "$_listing" | while IFS= read -r _e; do
    case "$_e" in
      MANIFEST.txt|webui/|webui/ai/|webui/ai/agents/|webui/ir_scenes/|webui/podcast/|webui/frp/) ;;
      *) feat_backup_rel_ok "$_e" || exit 1 ;;
    esac
  done || _bad=1
  [ "$_bad" = "0" ] || return 4
  _stage="$FEAT_TMP/features_restore.$$"
  rm -rf "$_stage" 2>/dev/null; mkdir -p "$_stage" 2>/dev/null || return 1
  chmod 700 "$_stage" 2>/dev/null
  tar -xzf "$_arc" -C "$_stage" 2>/dev/null || { rm -rf "$_stage"; return 4; }
  if [ -f "$_stage/MANIFEST.txt" ]; then
    _vbad=0
    sed -n 's/^sha256 \([0-9a-f]*\) \(.*\)$/\1 \2/p' "$_stage/MANIFEST.txt" | \
    while read -r _h _r; do
      feat_backup_rel_ok "$_r" || exit 1
      [ "$(sha256sum "$_stage/$_r" 2>/dev/null | awk '{print $1}')" = "$_h" ] || exit 1
    done || _vbad=1
    [ "$_vbad" = "0" ] || { rm -rf "$_stage"; return 4; }
  fi
  _pre=$(feat_backup_export _pre_restore) || { rm -rf "$_stage"; return 5; }
  _pre_name=$(printf '%s' "$_pre" | awk '{print $1}')
  _applied=0
  ( cd "$_stage" && find webui -type f 2>/dev/null ) | while IFS= read -r _r; do
    feat_backup_rel_ok "$_r" || continue
    _dst="$(dirname "$FEAT_DIR")/$_r"
    mkdir -p "$(dirname "$_dst")" 2>/dev/null
    if grep -qE '^(api_key|pin_hash|pin_salt|token|client_secret|pass|password|passcode|webhook_url|proxy)=\*\*\*\*$' "$_stage/$_r" 2>/dev/null && [ -f "$_dst" ]; then
      _merged="$_dst.merge.$$"
      awk '
        FNR == NR { if ($0 ~ /^(api_key|pin_hash|pin_salt|token|client_secret|pass|password|passcode|webhook_url|proxy)=/) { split($0, a, "="); keep[a[1]] = $0 } next }
        /^(api_key|pin_hash|pin_salt|token|client_secret|pass|password|passcode|webhook_url|proxy)=\*\*\*\*$/ { split($0, a, "="); if (a[1] in keep) { print keep[a[1]]; next } }
        { print }
      ' "$_dst" "$_stage/$_r" > "$_merged" 2>/dev/null && mv -f "$_merged" "$_dst" 2>/dev/null
    else
      cp "$_stage/$_r" "$_dst.tmp.$$" 2>/dev/null && mv -f "$_dst.tmp.$$" "$_dst" 2>/dev/null
    fi
    chmod 600 "$_dst" 2>/dev/null
  done
  rm -rf "$_stage" 2>/dev/null
  printf '%s' "$_pre_name"
  return 0
}

feat_health_svcs() {
  cat <<'EOF'
webui|busybox|webui
mediaplayer|mediaplayer|mediaplayer
mibrain|mibrain_service|mibrain_service
led|ledserver|led
dropbear|dropbear|dropbear
EOF
}
feat_svc_running() { # <id> <pgrep-name>
  if [ "$1" = "webui" ]; then
    ps 2>/dev/null | grep -v grep | grep -q "/usr/libexec/webui/busybox httpd -p 80"
  else
    pgrep -x "$2" >/dev/null 2>&1
  fi
}
feat_temp_c() { # first thermal zone, degrees C with 1 decimal, or empty
  for _z in "$FEAT_THERMAL"/thermal_zone*/temp; do
    [ -r "$_z" ] || continue
    _t=$(cat "$_z" 2>/dev/null | tr -d '\r\n ')
    case "$_t" in ''|*[!0-9-]*) continue ;; esac
    awk -v t="$_t" 'BEGIN{ if (t > 1000 || t < -1000) printf "%.1f", t/1000; else printf "%.1f", t }'
    return 0
  done
  return 1
}
feat_reboot_count() {
  _c=$(cat "$FEAT_DIR/reboot_count" 2>/dev/null | tr -d '\r\n ')
  case "$_c" in ''|*[!0-9]*) _c=0 ;; esac
  printf '%s' "$_c"
}
feat_reg066() {
  _st="$FEAT_TMP/tas_guard.state"
  _v=$(sed -n 's/^last_066=//p' "$_st" 2>/dev/null | head -1)
  _lc=$(sed -n 's/^last_check=//p' "$_st" 2>/dev/null | head -1)
  case "$_lc" in ''|*[!0-9]*) _lc=0 ;; esac
  _age=$(( $(feat_now) - _lc ))
  if [ -n "$_v" ] && [ "$_age" -lt 180 ]; then printf '%s' "$_v"; return 0; fi
  [ -e "$FEAT_TAS_SYS" ] || { printf '%s' "${_v:-unknown}"; return 0; }
  [ -f "$FEAT_TAS_LOCK" ] && . "$FEAT_TAS_LOCK"
  if command -v tas_lock_acquire >/dev/null 2>&1 && tas_lock_acquire; then
    _v=$(tas_read_066 2>/dev/null)
    tas_lock_release
  fi
  printf '%s' "${_v:-unknown}"
}
feat_health_json() {
  _memt=$(awk '/^MemTotal:/{print $2}' "$FEAT_PROC/meminfo" 2>/dev/null)
  _mema=$(awk '/^MemAvailable:/{print $2}' "$FEAT_PROC/meminfo" 2>/dev/null)
  [ -z "$_mema" ] && _mema=$(awk '/^MemFree:/{f=$2} /^Buffers:/{b=$2} /^Cached:/{c=$2} END{print f+b+c}' "$FEAT_PROC/meminfo" 2>/dev/null)
  case "$_memt" in ''|*[!0-9]*) _memt=0 ;; esac
  case "$_mema" in ''|*[!0-9]*) _mema=0 ;; esac
  _load=$(awk '{print $1","$2","$3}' "$FEAT_PROC/loadavg" 2>/dev/null)
  [ -z "$_load" ] && _load="0,0,0"
  _up=$(awk '{print int($1)}' "$FEAT_PROC/uptime" 2>/dev/null); [ -z "$_up" ] && _up=0
  _temp=$(feat_temp_c); [ -z "$_temp" ] && _temp=null
  _svcs=""; _first=1
  feat_health_svcs | while IFS='|' read -r _id _pat _init; do
    _run=false; feat_svc_running "$_id" "$_pat" && _run=true
    printf '%s{"id":"%s","running":%s}' "$([ "$_first" = 1 ] && echo '' || echo ',')" "$_id" "$_run"
    _first=0
  done > "$FEAT_TMP/.feat_svcs.$$" 2>/dev/null
  _svcs=$(cat "$FEAT_TMP/.feat_svcs.$$" 2>/dev/null); rm -f "$FEAT_TMP/.feat_svcs.$$"
  _tg="$FEAT_TMP/tas_guard.state"
  _tg_lc=$(sed -n 's/^last_check=//p' "$_tg" 2>/dev/null | head -1)
  _tg_rt=$(sed -n 's/^restore_total=//p' "$_tg" 2>/dev/null | head -1)
  _tg_bo=$(sed -n 's/^backoff=//p' "$_tg" 2>/dev/null | head -1)
  case "$_tg_lc" in ''|*[!0-9]*) _tg_lc=0 ;; esac
  case "$_tg_rt" in ''|*[!0-9]*) _tg_rt=0 ;; esac
  _guard=false; [ -f "$FEAT_DIR/health_enabled" ] && _guard=true
  _grun=false; feat_guard_pid health >/dev/null && _grun=true
  printf '{"mem_total_kb":%s,"mem_available_kb":%s,"mem_used_kb":%s,"load":[%s],"uptime":%s,"temp_c":%s,"reboot_count":%s,"reg_066":"%s","guard_enabled":%s,"guard_running":%s,"tas_guard":{"last_check":%s,"restore_total":%s,"backoff":%s},"services":[%s]}' \
    "$_memt" "$_mema" $((_memt - _mema)) "$_load" "$_up" "$_temp" \
    "$(feat_reboot_count)" "$(feat_reg066)" "$_guard" "$_grun" \
    "$_tg_lc" "$_tg_rt" "$(feat_bool "${_tg_bo:-0}")" "$_svcs"
}

feat_children_enabled() { [ "$(feat_kv_get "$FEAT_CHILDREN_CONF" enabled 0)" = "1" ]; }
feat_children_cap() { # prints cap when enabled, empty otherwise
  feat_children_enabled || return 0
  _c=$(feat_kv_get "$FEAT_CHILDREN_CONF" vol_cap 50)
  case "$_c" in ''|*[!0-9]*) _c=50 ;; esac
  [ "$_c" -lt 10 ] && _c=10; [ "$_c" -gt 100 ] && _c=100
  printf '%s' "$_c"
}
feat_children_pin_ok() { # <pin>
  _salt=$(feat_kv_get "$FEAT_CHILDREN_CONF" pin_salt "")
  _hash=$(feat_kv_get "$FEAT_CHILDREN_CONF" pin_hash "")
  [ -n "$_salt" ] && [ -n "$_hash" ] || return 1
  [ "$(feat_sha256 "$_salt:$1")" = "$_hash" ]
}
feat_children_json() {
  _en=false; feat_children_enabled && _en=true
  _cap=$(feat_kv_get "$FEAT_CHILDREN_CONF" vol_cap 50)
  case "$_cap" in ''|*[!0-9]*) _cap=50 ;; esac
  printf '{"enabled":%s,"vol_cap":%s}' "$_en" "$_cap"
}
feat_children_clamp_now() {
  _cap=$(feat_children_cap); [ -n "$_cap" ] || return 0
  _raw=$(( _cap * 255 / 100 ))
  # ubus first: mediaplayer rewrites mysoftvol/notifyvol with its
  # non-linear mapping (vol 40 -> raw 140 = 55%), so clamping the
  # mixers before the ubus call left them above the cap.
  timeout -s KILL -t 2 ubus call mediaplayer player_set_volume \
    "{\"volume\":$_cap,\"media\":\"common\"}" >/dev/null 2>&1
  for _mx in mysoftvol notifyvol bluetooth; do
    _cur=$(amixer get "$_mx" 2>/dev/null | awk '/Front Left:/{print $3; exit}')
    case "$_cur" in ''|*[!0-9]*) continue ;; esac
    [ "$_cur" -gt "$_raw" ] && amixer sset "$_mx" "$_raw" >/dev/null 2>&1
  done
  return 0
}

feat_button_action_ok() {
  case "$1" in
    none|toggle_source|voice_note) return 0 ;;
    ir_scene:*) feat_name_ok "${1#ir_scene:}" ;;
    *) return 1 ;;
  esac
}
feat_buttons_json() {
  _lp=$(feat_kv_get "$FEAT_BUTTONS_CONF" long_press none)
  _dc=$(feat_kv_get "$FEAT_BUTTONS_CONF" double_click none)
  feat_button_action_ok "$_lp" || _lp=none
  feat_button_action_ok "$_dc" || _dc=none
  _en=false; [ -f "$FEAT_DIR/button_enabled" ] && _en=true
  _run=false; feat_guard_pid button >/dev/null && _run=true
  printf '{"long_press":"%s","double_click":"%s","enabled":%s,"guard_running":%s}' \
    "$(feat_jesc "$_lp")" "$(feat_jesc "$_dc")" "$_en" "$_run"
}
feat_led_mode() {
  _m=$(feat_kv_get "$FEAT_LED_CONF" mode off)
  case "$_m" in off|breath|status|notify) printf '%s' "$_m" ;; *) printf 'off' ;; esac
}
feat_led_node() {
  for _n in ${FEAT_LED_NODES:-/sys/devices/i2c-0/0-003a/led_rgb /sys/devices/i2c-0/0-0023/led_rgb}; do
    [ -w "$_n" ] && { printf '%s' "$_n"; return 0; }
  done
  return 1
}
feat_led_brightness() { # 0-100, default 80 (v6.6: WebUI slider)
  _b=$(feat_kv_get "$FEAT_LED_CONF" brightness 80)
  case "$_b" in ''|*[!0-9]*) _b=80 ;; esac
  [ "$_b" -gt 100 ] && _b=100
  printf '%s' "$_b"
}
feat_led_json() {
  _hw=false; feat_led_node >/dev/null && _hw=true
  _run=false; feat_guard_pid led >/dev/null && _run=true
  printf '{"mode":"%s","brightness":%s,"hw_present":%s,"guard_running":%s}' \
    "$(feat_led_mode)" "$(feat_led_brightness)" "$_hw" "$_run"
}

feat_pod_id() { feat_sha256 "$1" | cut -c1-12; }
feat_pod_id_ok() { case "$1" in *[!0-9a-f]*|'') return 1 ;; *) [ "${#1}" = "12" ] ;; esac; }

feat_fetch_url() {
  _url="$1"; _out="$2"; _hop=0
  while [ "$_hop" -le 3 ]; do
    if command -v url_guard >/dev/null 2>&1 && ! url_guard "$_url"; then return 2; fi
    _hdr="$FEAT_TMP/.feat_fetch_hdr.$$"
    _code=$(curl -sS --proto =http,https --proto-redir =http,https --max-time 15 --max-filesize 2097152 \
      -A "LX06-podcast/$(head -1 /etc/lx06_version 2>/dev/null | tr -d '\r\n ')" -o "$_out" -D "$_hdr" -w '%{http_code}' "$_url" 2>/dev/null)
    case "$_code" in
      200) rm -f "$_hdr"; return 0 ;;
      301|302|303|307|308)
        _loc=$(sed -n 's/^[Ll]ocation:[[:space:]]*//p' "$_hdr" 2>/dev/null | head -1 | tr -d '\r\n')
        rm -f "$_hdr"
        case "$_loc" in http://*|https://*) _url="$_loc" ;; *) return 1 ;; esac
        _hop=$((_hop + 1)) ;;
      *) rm -f "$_hdr"; return 1 ;;
    esac
  done
  return 1
}

feat_pod_parse_rss() {
  awk '
    function clean(s) {
      gsub(/<!\[CDATA\[|\]\]>/, "", s)
      gsub(/<[^>]*>/, "", s)
      gsub(/&amp;/, "\\&", s); gsub(/&lt;/, "<", s); gsub(/&gt;/, ">", s)
      gsub(/&quot;/, "\"", s); gsub(/&#39;|&apos;/, "\x27", s)
      gsub(/[|\r\n\t]/, " ", s)
      sub(/^[ ]+/, "", s); sub(/[ ]+$/, "", s)
      return substr(s, 1, 120)
    }
    function tag(s, t,   a, b) {
      a = index(s, "<" t ">"); if (!a) a = index(s, "<" t " ")
      if (!a) return ""
      s = substr(s, a)
      a = index(s, ">"); s = substr(s, a + 1)
      b = index(s, "</" t ">"); if (!b) return ""
      return clean(substr(s, 1, b - 1))
    }
    { buf = buf $0 "\n" }
    END {
      head = buf; i = index(head, "<item"); if (i) head = substr(head, 1, i)
      print tag(head, "title")
      n = split(buf, items, "<item")
      cnt = 0
      for (k = 2; k <= n && cnt < 20; k++) {
        it = items[k]
        url = ""
        if (match(it, /<enclosure[^>]*url="[^"]*"/)) {
          url = substr(it, RSTART, RLENGTH)
          sub(/.*url="/, "", url); sub(/"$/, "", url)
        }
        if (url == "") url = tag(it, "link")
        gsub(/&amp;/, "\\&", url)
        if (url !~ /^https?:\/\//) continue
        t = tag(it, "title"); if (t == "") t = "未命名单集"
        print t "|" url
        cnt++
      }
    }' "$1" 2>/dev/null
}

feat_pod_progress_json() { # <id>
  _pf="$FEAT_POD_DIR/$1.progress"
  _ep=$(feat_kv_get "$_pf" ep_url "")
  _base=$(feat_kv_get "$_pf" base_sec 0)
  _started=$(feat_kv_get "$_pf" started_ts 0)
  case "$_base" in ''|*[!0-9]*) _base=0 ;; esac
  case "$_started" in ''|*[!0-9]*) _started=0 ;; esac
  _pos="$_base"
  if [ "$_started" -gt 0 ] && [ -n "$_ep" ]; then
    _st=$(timeout -s KILL -t 1 ubus call mediaplayer player_get_play_status '{}' 2>/dev/null \
      | sed -n 's/.*"status":[ ]*\([-0-9]*\).*/\1/p' | head -1)
    if [ "$_st" = "1" ]; then _pos=$((_base + $(feat_now) - _started)); fi
  fi
  printf '{"ep_url":"%s","position_sec":%s}' "$(feat_jesc "$_ep")" "$_pos"
}

feat_pod_list_json() {
  _out=""; _first=1
  for _cf in "$FEAT_POD_DIR"/*.conf; do
    [ -f "$_cf" ] || continue
    _id=$(basename "$_cf" .conf)
    feat_pod_id_ok "$_id" || continue
    _title=$(feat_kv_get "$_cf" title "未命名订阅")
    _url=$(feat_kv_get "$_cf" url "")
    _eps=""; _efirst=1; _idx=0
    if [ -f "$FEAT_POD_DIR/$_id.episodes" ]; then
      while IFS='|' read -r _et _eu; do
        [ -n "$_eu" ] || continue
        [ "$_efirst" = "1" ] && _efirst=0 || _eps="$_eps,"
        _eps="$_eps{\"index\":$_idx,\"title\":\"$(feat_jesc "$_et")\",\"url\":\"$(feat_jesc "$_eu")\"}"
        _idx=$((_idx + 1))
      done < "$FEAT_POD_DIR/$_id.episodes"
    fi
    [ "$_first" = "1" ] && _first=0 || _out="$_out,"
    _out="$_out{\"id\":\"$_id\",\"title\":\"$(feat_jesc "$_title")\",\"url\":\"$(feat_jesc "$_url")\",\"episodes\":[$_eps],\"progress\":$(feat_pod_progress_json "$_id")}"
  done
  _remain=0
  _dl=$(feat_kv_get "$FEAT_TIMER_CONF" deadline 0)
  case "$_dl" in ''|*[!0-9]*) _dl=0 ;; esac
  [ "$_dl" -gt 0 ] && { _remain=$((_dl - $(feat_now))); [ "$_remain" -lt 0 ] && _remain=0; }
  printf '{"subscriptions":[%s],"audiobook_timer_remaining_sec":%s}' "$_out" "$_remain"
}

feat_require_post() {
  [ "$METHOD" = "POST" ] || { err_only "写操作必须使用 POST"; return 1; }
}

feat_h_status() {
  feat_ensure
  _eq_active=$(feat_eq_active)
  _ir_run=false; feat_ir_running && _ir_run=true
  _ir_status=$(head -1 "$FEAT_TMP/ir_scene.status" 2>/dev/null | tr -d '\r\n')
  start_json
  printf '{"ok":true,"data":{'
  printf '"eq_editor":{"freqs":[70,156,550,1180,4000,5000,7500,13000],"active":"%s","custom":%s},' \
    "$(feat_jesc "$_eq_active")" "$(feat_eq_list_json)"
  printf '"ir_scenes":%s,"ir_running":%s,"ir_last":"%s",' \
    "$(feat_ir_list_json)" "$_ir_run" "$(feat_jesc "$_ir_status")"
  printf '"health":%s,' "$(feat_health_json)"
  printf '"led":%s,' "$(feat_led_json)"
  printf '"children":%s,' "$(feat_children_json)"
  printf '"podcast":%s,' "$(feat_pod_list_json)"
  printf '"buttons":%s' "$(feat_buttons_json)"
  printf '}}\n'
}

feat_h_eq_custom() { # POST {name,gains} save + apply
  feat_require_post || return
  feat_ensure
  _name=$(feat_name_trim "$(fval name)")
  _gains=$(fval gains | tr -d '\r\n ')
  feat_name_ok "$_name" || { err_only "name 不合法（可用中文/字母/数字/下划线/连字符，不能含 / : 等符号）"; return; }
  feat_eq_gains_ok "$_gains" || { err_only "gains 必须为 8 段逗号分隔增益，每段 -6..+6 dB"; return; }
  _file=$(feat_eq_file "$_name")
  feat_eq_gen "$_gains" "$_file" || { err_only "生成 EQ 系数文件失败（原厂系数文件缺失？）"; return; }
  feat_kv_set "$(feat_eq_meta "$_name")" gains "$_gains" \
    || { err_only "保存 EQ 元数据失败"; return; }
  feat_eq_apply_file "$_file"
  _rc=$?
  if [ "$_rc" = "3" ]; then
    err_only "已保存但未应用：响度补偿（loudness）开启中且为专业预设，它会覆盖自定义 EQ；请先关闭响度补偿"
    return
  fi
  [ "$_rc" = "75" ] && { err_only "音频设置正忙（另一项音频设置正在应用），自定义 EQ 已保存但未应用，当前音效未更改，请稍等几秒后点「应用」重试"; return; }
  [ "$_rc" = "0" ] || { err_only "已保存但写入 TAS5805 失败（硬件不可用或回读校验未通过）"; return; }
  printf '%s\n' "$_name" | feat_atomic_write "$FEAT_DIR/eq_custom_active" \
    || { err_only "EQ 已应用但记录当前预设失败"; return; }
  start_json
  printf '{"ok":true,"message":"自定义 EQ 已保存并应用（回读校验通过）","data":{"name":"%s","gains":"%s","file":"%s"}}\n' \
    "$(feat_jesc "$_name")" "$(feat_jesc "$_gains")" "$(feat_jesc "$_file")"
}

feat_h_eq_custom_list() {
  feat_ensure
  start_json
  printf '{"ok":true,"data":%s}\n' "$(feat_eq_list_json)"
}

feat_h_eq_custom_apply() {
  feat_require_post || return
  _name=$(feat_name_trim "$(fval name)")
  feat_name_ok "$_name" || { err_only "name 格式非法"; return; }
  _file=$(feat_eq_file "$_name")
  [ -f "$_file" ] || { err_only "自定义 EQ 不存在: $_name"; return; }
  feat_eq_apply_file "$_file"
  _rc=$?
  [ "$_rc" = "3" ] && { err_only "响度补偿开启中且为专业预设，会覆盖自定义 EQ；请先关闭响度补偿"; return; }
  [ "$_rc" = "75" ] && { err_only "音频设置正忙（另一项音频设置正在应用），当前音效未更改，请稍等几秒后重试"; return; }
  [ "$_rc" = "0" ] || { err_only "应用自定义 EQ 失败（TAS5805 不可用或回读校验未通过）"; return; }
  printf '%s\n' "$_name" | feat_atomic_write "$FEAT_DIR/eq_custom_active" \
    || { err_only "EQ 已应用但记录当前预设失败"; return; }
  msg_only "自定义 EQ 已应用: $_name（回读校验通过）"
}

feat_h_eq_custom_delete() {
  feat_require_post || return
  _name=$(feat_name_trim "$(fval name)")
  feat_name_ok "$_name" || { err_only "name 格式非法"; return; }
  [ -f "$(feat_eq_file "$_name")" ] || { err_only "自定义 EQ 不存在: $_name"; return; }
  rm -f "$(feat_eq_file "$_name")" "$(feat_eq_meta "$_name")" 2>/dev/null
  [ -f "$(feat_eq_file "$_name")" ] && { err_only "删除失败"; return; }
  if [ "$(feat_eq_active)" = "$_name" ]; then
    rm -f "$FEAT_DIR/eq_custom_active" 2>/dev/null
    if [ -x /usr/bin/tas_eq ] && /usr/bin/tas_eq apply >/dev/null 2>&1; then
      msg_only "已删除当前自定义 EQ 并恢复当前预设: $_name"
    else
      err_only "已删除自定义 EQ，但恢复当前预设失败（音频正忙或硬件不可用），请稍后在均衡页重新选择预设"
    fi
  else
    msg_only "已删除自定义 EQ: $_name"
  fi
}

feat_h_ir_scene_save() {
  feat_require_post || return
  feat_ensure
  _name=$(feat_name_trim "$(fval name)")
  _steps=$(feat_ir_steps_norm "$(fval steps)")
  feat_name_ok "$_name" || { err_only "name 不合法（可用中文/字母/数字/下划线/连字符，不能含 / : 等符号）"; return; }
  [ -n "$_steps" ] || { err_only "steps 格式非法（每行一步：类别/品牌/机型/按键:延时毫秒，如 ACs/GREE/GREE_YAPOF/Power_on:500；原始码用 + 连接各段；最多 20 步，延时 0-10000 可省）"; return; }
  printf '%s\n' "$_steps" | feat_atomic_write "$(feat_ir_scene_file "$_name")" \
    || { err_only "保存场景失败"; return; }
  [ "$(head -1 "$(feat_ir_scene_file "$_name")" 2>/dev/null)" = "$_steps" ] \
    || { err_only "保存场景回读不一致"; return; }
  msg_only "红外场景已保存: $_name"
}

feat_h_ir_scene_list() {
  feat_ensure
  start_json
  printf '{"ok":true,"data":%s}\n' "$(feat_ir_list_json)"
}

feat_h_ir_scene_run() {
  feat_require_post || return
  _name=$(feat_name_trim "$(fval name)")
  feat_name_ok "$_name" || { err_only "name 格式非法"; return; }
  [ -f "$(feat_ir_scene_file "$_name")" ] || { err_only "红外场景不存在: $_name"; return; }
  if feat_ir_running; then err_only "已有红外场景正在执行，请稍后再试"; return; fi
  rm -f "$FEAT_TMP/ir_scene.status" 2>/dev/null
  ( feat_ir_run_worker "$_name" </dev/null >/dev/null 2>&1 & ) 2>/dev/null
  sleep 0.2 2>/dev/null || true
  if feat_ir_running || grep -q "^ok $_name " "$FEAT_TMP/ir_scene.status" 2>/dev/null; then
    start_json
    printf '{"ok":true,"message":"红外场景执行中: %s","data":{"name":"%s","running":true}}\n' \
      "$(feat_jesc "$_name")" "$(feat_jesc "$_name")"
  elif grep -q "^fail $_name " "$FEAT_TMP/ir_scene.status" 2>/dev/null; then
    err_only "红外场景执行失败（红外硬件不可用或码库引用无效）: $_name"
  else
    err_only "红外场景启动失败: $_name"
  fi
}

feat_h_ir_scene_delete() {
  feat_require_post || return
  _name=$(feat_name_trim "$(fval name)")
  feat_name_ok "$_name" || { err_only "name 格式非法"; return; }
  [ -f "$(feat_ir_scene_file "$_name")" ] || { err_only "红外场景不存在: $_name"; return; }
  rm -f "$(feat_ir_scene_file "$_name")" 2>/dev/null
  [ -f "$(feat_ir_scene_file "$_name")" ] && { err_only "删除失败"; return; }
  msg_only "已删除红外场景: $_name"
}

feat_h_backup_export() {
  feat_require_post || return
  _res=$(feat_backup_export) || { err_only "导出备份失败"; return; }
  _file=$(printf '%s' "$_res" | awk '{print $1}')
  _size=$(printf '%s' "$_res" | awk '{print $2}')
  _count=$(printf '%s' "$_res" | awk '{print $3}')
  start_json
  printf '{"ok":true,"message":"备份已生成（API Key/PIN 已打码，登录凭据未包含）","data":{"file":"%s","size":%s,"files":%s}}\n' \
    "$(feat_jesc "$_file")" "${_size:-0}" "${_count:-0}"
}

feat_h_backup_list() {
  feat_ensure
  start_json
  printf '{"ok":true,"data":%s}\n' "$(feat_backup_list_json)"
}

feat_h_backup_restore() {
  feat_require_post || return
  _file=$(fval file | tr -d '\r\n ')
  feat_backup_name_ok "$_file" || { err_only "备份文件名非法"; return; }
  _pre=$(feat_backup_restore "$_file")
  _rc=$?
  case "$_rc" in
    0) start_json
       printf '{"ok":true,"message":"配置已恢复（恢复前自动备份: %s）","data":{"file":"%s","pre_backup":"%s"}}\n' \
         "$(feat_jesc "$_pre")" "$(feat_jesc "$_file")" "$(feat_jesc "$_pre")" ;;
    3) err_only "备份文件不存在: $_file" ;;
    4) err_only "备份校验失败（路径非法或清单哈希不一致），未做任何更改" ;;
    5) err_only "恢复前自动备份失败，已中止恢复" ;;
    *) err_only "恢复失败，未确认完成" ;;
  esac
}

feat_h_backup_delete() {
  feat_require_post || return
  _file=$(fval file | tr -d '\r\n ')
  feat_backup_name_ok "$_file" || { err_only "备份文件名非法"; return; }
  [ -f "$FEAT_DIR/$_file" ] || { err_only "备份文件不存在: $_file"; return; }
  rm -f "$FEAT_DIR/$_file" 2>/dev/null
  [ -f "$FEAT_DIR/$_file" ] && { err_only "删除失败"; return; }
  msg_only "已删除备份: $_file"
}

feat_h_health() {
  if [ "$METHOD" = "POST" ]; then
    _en=$(fval enabled)
    case "$_en" in 1|true|on) _en=1 ;; 0|false|off) _en=0 ;; *) err_only "enabled 必须为 0 或 1"; return ;; esac
    feat_ensure
    if [ "$_en" = "1" ]; then
      : > "$FEAT_DIR/health_enabled" 2>/dev/null
      feat_guard_sync health /usr/bin/health_guard 1 \
        || { err_only "健康守护启动失败"; return; }
      msg_only "健康守护已开启（异常时自动重启单个服务）"
    else
      rm -f "$FEAT_DIR/health_enabled" 2>/dev/null
      feat_guard_sync health /usr/bin/health_guard 0
      msg_only "健康守护已关闭"
    fi
    return
  fi
  start_json
  printf '{"ok":true,"data":%s}\n' "$(feat_health_json)"
}

feat_h_buttons() {
  if [ "$METHOD" = "POST" ]; then
    feat_ensure
    _lp=$(fval long_press | tr -d '\r\n ')
    _dc=$(fval double_click | tr -d '\r\n ')
    [ -z "$_lp" ] && _lp=$(feat_kv_get "$FEAT_BUTTONS_CONF" long_press none)
    [ -z "$_dc" ] && _dc=$(feat_kv_get "$FEAT_BUTTONS_CONF" double_click none)
    feat_button_action_ok "$_lp" || { err_only "long_press 动作非法（none/ir_scene:<name>/toggle_source/voice_note）"; return; }
    feat_button_action_ok "$_dc" || { err_only "double_click 动作非法（none/ir_scene:<name>/toggle_source/voice_note）"; return; }
    case "$_lp" in ir_scene:*) [ -f "$(feat_ir_scene_file "${_lp#ir_scene:}")" ] || { err_only "红外场景不存在: ${_lp#ir_scene:}"; return; } ;; esac
    case "$_dc" in ir_scene:*) [ -f "$(feat_ir_scene_file "${_dc#ir_scene:}")" ] || { err_only "红外场景不存在: ${_dc#ir_scene:}"; return; } ;; esac
    feat_kv_set "$FEAT_BUTTONS_CONF" long_press "$_lp" \
      && feat_kv_set "$FEAT_BUTTONS_CONF" double_click "$_dc" \
      || { err_only "保存按键配置失败"; return; }
    if [ "$_lp" = "none" ] && [ "$_dc" = "none" ]; then
      rm -f "$FEAT_DIR/button_enabled" 2>/dev/null
      feat_guard_sync button /usr/bin/button_guard 0
    else
      : > "$FEAT_DIR/button_enabled" 2>/dev/null
      feat_guard_sync button /usr/bin/button_guard 1 \
        || { err_only "配置已保存但按键守护启动失败（getevent/输入设备不可用？）"; return; }
    fi
    start_json
    printf '{"ok":true,"message":"按键配置已保存","data":%s}\n' "$(feat_buttons_json)"
    return
  fi
  start_json
  printf '{"ok":true,"data":%s}\n' "$(feat_buttons_json)"
}

feat_h_led() {
  if [ "$METHOD" = "POST" ]; then
    feat_ensure
    _mode=$(fval mode | tr -d '\r\n ')
    [ -z "$_mode" ] && _mode=$(feat_led_mode)
    case "$_mode" in off|breath|status|notify) ;; *) err_only "mode 必须为 off/breath/status/notify"; return ;; esac
    _bright=$(fval brightness | tr -d '\r\n ')
    if [ -n "$_bright" ]; then
      case "$_bright" in *[!0-9]*) err_only "brightness 必须为 0-100 的整数"; return ;; esac
      if [ "${#_bright}" -gt 3 ] || [ "$_bright" -gt 100 ]; then
        err_only "brightness 必须为 0-100 的整数"; return
      fi
    fi
    if [ "$_mode" != "off" ]; then
      feat_led_node >/dev/null || { err_only "未找到 LED sysfs 节点，此机型不支持灯效"; return; }
    fi
    feat_kv_set "$FEAT_LED_CONF" mode "$_mode" || { err_only "保存 LED 配置失败"; return; }
    if [ -n "$_bright" ]; then
      feat_kv_set "$FEAT_LED_CONF" brightness "$_bright" \
        || { err_only "保存 LED 亮度失败"; return; }
    fi
    if [ "$_mode" = "off" ]; then
      rm -f "$FEAT_DIR/led_enabled" "$FEAT_DIR/led_notify" 2>/dev/null
      feat_guard_sync led /usr/bin/led_guard 0
      start_json
      printf '{"ok":true,"message":"LED 灯效已关闭（交还原厂灯效）","data":%s}\n' "$(feat_led_json)"
    else
      : > "$FEAT_DIR/led_enabled" 2>/dev/null
      [ "$_mode" = "notify" ] && : > "$FEAT_DIR/led_notify" 2>/dev/null
      feat_guard_sync led /usr/bin/led_guard 1 \
        || { err_only "LED 守护启动失败"; return; }
      start_json
      printf '{"ok":true,"message":"LED 灯效已切换: %s","data":%s}\n' "$_mode" "$(feat_led_json)"
    fi
    return
  fi
  start_json
  printf '{"ok":true,"data":%s}\n' "$(feat_led_json)"
}

feat_h_podcast_subscribe() {
  feat_require_post || return
  feat_ensure
  _url=$(fval url | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  case "$_url" in http://*|https://*) ;; *) err_only "url 必须以 http:// 或 https:// 开头"; return ;; esac
  [ "${#_url}" -le 1024 ] || { err_only "url 过长"; return; }
  if command -v url_guard >/dev/null 2>&1 && ! url_guard "$_url"; then
    err_only "url 未通过安全校验（内网/本地地址默认拒绝，可在 ssrf_allowlist 放行）"; return
  fi
  _id=$(feat_pod_id "$_url")
  _title=""; _eps_file="$FEAT_POD_DIR/$_id.episodes"
  case "$_url" in
    *.mp3|*.m4a|*.aac|*.ogg|*.wav|*.flac|*.mp3\?*|*.m4a\?*)
      _title=$(basename "${_url%%\?*}" | tr '|\r\n' '   ')
      printf '%s|%s\n' "$_title" "$_url" | feat_atomic_write "$_eps_file" \
        || { err_only "保存订阅失败"; return; }
      ;;
    *)
      _feed="$FEAT_TMP/.feat_feed.$$"
      if ! feat_fetch_url "$_url" "$_feed"; then
        rm -f "$_feed"; err_only "抓取 RSS 失败（网络不可达或地址被安全校验拒绝）"; return
      fi
      _parsed=$(feat_pod_parse_rss "$_feed")
      rm -f "$_feed"
      _title=$(printf '%s\n' "$_parsed" | head -1)
      _eps=$(printf '%s\n' "$_parsed" | tail -n +2)
      [ -n "$_eps" ] || { err_only "RSS 中未找到可播放单集（enclosure/link）"; return; }
      [ -z "$_title" ] && _title="未命名订阅"
      printf '%s\n' "$_eps" | feat_atomic_write "$_eps_file" \
        || { err_only "保存单集列表失败"; return; }
      ;;
  esac
  feat_kv_set "$FEAT_POD_DIR/$_id.conf" url "$_url" \
    && feat_kv_set "$FEAT_POD_DIR/$_id.conf" title "$_title" \
    && feat_kv_set "$FEAT_POD_DIR/$_id.conf" added "$(feat_now)" \
    || { err_only "保存订阅失败"; return; }
  _n=$(grep -c '|' "$_eps_file" 2>/dev/null)
  start_json
  printf '{"ok":true,"message":"订阅成功: %s（%s 集）","data":{"id":"%s","title":"%s","episodes":%s}}\n' \
    "$(feat_jesc "$_title")" "${_n:-0}" "$_id" "$(feat_jesc "$_title")" "${_n:-0}"
}

feat_h_podcast_list() {
  feat_ensure
  start_json
  printf '{"ok":true,"data":%s}\n' "$(feat_pod_list_json)"
}

feat_h_podcast_play() {
  feat_require_post || return
  _id=$(fval id | tr -d '\r\n ')
  feat_pod_id_ok "$_id" || { err_only "id 格式非法"; return; }
  [ -f "$FEAT_POD_DIR/$_id.conf" ] || { err_only "订阅不存在: $_id"; return; }
  _ep=$(fval episode | tr -d '\r\n '); [ -z "$_ep" ] && _ep=0
  feat_is_uint "$_ep" && [ "$_ep" -lt 20 ] || { err_only "episode 必须为 0-19 的整数"; return; }
  _line=$(sed -n "$((_ep + 1))p" "$FEAT_POD_DIR/$_id.episodes" 2>/dev/null)
  [ -n "$_line" ] || { err_only "单集不存在（episode=$_ep）"; return; }
  _et="${_line%%|*}"; _eu="${_line#*|}"
  if command -v url_guard >/dev/null 2>&1 && ! url_guard "$_eu"; then
    err_only "单集地址未通过安全校验"; return
  fi
  feat_children_clamp_now
  if command -v music_play_url >/dev/null 2>&1; then
    _res=$(music_play_url "$_eu" "$_et" 2>/dev/null)
    case "$_res" in *'"ok":true'*) ;; *) err_only "播放失败（mediaplayer 拒绝或网络不可达）"; return ;; esac
  else
    _out=$(timeout -s KILL -t 3 ubus call mediaplayer player_play_url \
      "{\"url\":\"$(feat_jesc "$_eu")\",\"type\":3}" 2>/dev/null | tr -d '\n\r\t ')
    case "$_out" in *'"code":0'*) ;; *) err_only "播放失败（mediaplayer 拒绝或网络不可达）"; return ;; esac
  fi
  _pf="$FEAT_POD_DIR/$_id.progress"
  _base=0
  if [ "$(feat_kv_get "$_pf" ep_url "")" = "$_eu" ]; then
    _base=$(feat_kv_get "$_pf" base_sec 0)
    case "$_base" in ''|*[!0-9]*) _base=0 ;; esac
  fi
  feat_kv_set "$_pf" ep_url "$_eu" \
    && feat_kv_set "$_pf" base_sec "$_base" \
    && feat_kv_set "$_pf" started_ts "$(feat_now)" \
    || { err_only "已开始播放但进度保存失败"; return; }
  start_json
  printf '{"ok":true,"message":"正在播放: %s","data":{"id":"%s","episode":%s,"title":"%s","position_sec":%s}}\n' \
    "$(feat_jesc "$_et")" "$_id" "$_ep" "$(feat_jesc "$_et")" "$_base"
}

feat_h_podcast_delete() {
  feat_require_post || return
  _id=$(fval id | tr -d '\r\n ')
  feat_pod_id_ok "$_id" || { err_only "id 格式非法"; return; }
  [ -f "$FEAT_POD_DIR/$_id.conf" ] || { err_only "订阅不存在: $_id"; return; }
  rm -f "$FEAT_POD_DIR/$_id.conf" "$FEAT_POD_DIR/$_id.episodes" "$FEAT_POD_DIR/$_id.progress" 2>/dev/null
  [ -f "$FEAT_POD_DIR/$_id.conf" ] && { err_only "删除失败"; return; }
  msg_only "已删除订阅: $_id"
}

feat_h_audiobook_timer() {
  feat_ensure
  if [ "$METHOD" = "GET" ]; then
    _dl=$(feat_kv_get "$FEAT_TIMER_CONF" deadline 0)
    _min0=$(feat_kv_get "$FEAT_TIMER_CONF" minutes 0)
    case "$_dl" in ''|*[!0-9]*) _dl=0 ;; esac
    _now=$(feat_now); _remain=0; _active=false
    if [ "$_dl" -gt "$_now" ] 2>/dev/null; then
      _remain=$(( (_dl - _now + 59) / 60 )); _active=true
    fi
    start_json
    printf '{"ok":true,"data":{"active":%s,"remaining_min":%s,"minutes":%s,"deadline":%s}}\n' \
      "$_active" "$_remain" "${_min0:-0}" "$_dl"
    return
  fi
  feat_require_post || return
  _min=$(fval minutes | tr -d '\r\n ')
  feat_is_uint "$_min" && [ "$_min" -le 240 ] || { err_only "minutes 必须为 0-240 的整数（0=取消）"; return; }
  if [ "$_min" = "0" ]; then
    feat_kv_set "$FEAT_TIMER_CONF" deadline 0
    feat_guard_sync audiobook /usr/bin/audiobook_guard 0
    msg_only "睡眠定时已取消"
    return
  fi
  _deadline=$(( $(feat_now) + _min * 60 ))
  feat_kv_set "$FEAT_TIMER_CONF" deadline "$_deadline" \
    && feat_kv_set "$FEAT_TIMER_CONF" minutes "$_min" \
    || { err_only "保存睡眠定时失败"; return; }
  feat_guard_sync audiobook /usr/bin/audiobook_guard 1 \
    || { err_only "睡眠定时守护启动失败"; return; }
  start_json
  printf '{"ok":true,"message":"睡眠定时已设置: %s 分钟后渐弱并暂停","data":{"minutes":%s,"deadline":%s}}\n' \
    "$_min" "$_min" "$_deadline"
}

feat_h_children() {
  if [ "$METHOD" = "POST" ]; then
    feat_ensure
    _en=$(fval enabled | tr -d '\r\n ')
    _cap=$(fval vol_cap | tr -d '\r\n ')
    _pin=$(fval pin | tr -d '\r\n ')
    case "$_en" in 1|true|on) _en=1 ;; 0|false|off) _en=0 ;; *) err_only "enabled 必须为 0 或 1"; return ;; esac
    if feat_children_enabled; then
      feat_children_pin_ok "$_pin" || { err_only "儿童模式已启用，修改或退出需要正确 PIN"; return; }
    fi
    if [ "$_en" = "1" ]; then
      [ -z "$_cap" ] && _cap=$(feat_kv_get "$FEAT_CHILDREN_CONF" vol_cap 50)
      feat_is_uint "$_cap" && [ "$_cap" -ge 10 ] && [ "$_cap" -le 100 ] \
        || { err_only "vol_cap 必须为 10-100 的整数"; return; }
      if ! feat_children_enabled; then
        printf '%s' "$_pin" | grep -Eq '^[0-9]{4,8}$' \
          || { err_only "启用儿童模式需要设置 4-8 位数字 PIN"; return; }
        _salt=$(head -c 8 /dev/urandom 2>/dev/null | hexdump -v -e '1/1 "%02x"' 2>/dev/null)
        [ -n "$_salt" ] || _salt="$(feat_now)$$"
        feat_kv_set "$FEAT_CHILDREN_CONF" pin_salt "$_salt" \
          && feat_kv_set "$FEAT_CHILDREN_CONF" pin_hash "$(feat_sha256 "$_salt:$_pin")" \
          || { err_only "保存 PIN 失败"; return; }
        chmod 600 "$FEAT_CHILDREN_CONF" 2>/dev/null
      fi
      feat_kv_set "$FEAT_CHILDREN_CONF" vol_cap "$_cap" \
        && feat_kv_set "$FEAT_CHILDREN_CONF" enabled 1 \
        || { err_only "保存儿童模式失败"; return; }
      feat_children_clamp_now
      start_json
      printf '{"ok":true,"message":"儿童模式已启用（音量上限 %s%%，当前音量已钳制）","data":%s}\n' \
        "$_cap" "$(feat_children_json)"
    else
      # Persist vol_cap too: saving a cap while disabled must survive
      # reboot (was silently dropped, only enabled=0 was written).
      if [ -n "$_cap" ]; then
        feat_is_uint "$_cap" && [ "$_cap" -ge 10 ] && [ "$_cap" -le 100 ] \
          || { err_only "vol_cap 必须为 10-100 的整数"; return; }
        feat_kv_set "$FEAT_CHILDREN_CONF" vol_cap "$_cap" \
          || { err_only "保存儿童模式失败"; return; }
      fi
      feat_kv_set "$FEAT_CHILDREN_CONF" enabled 0 || { err_only "保存儿童模式失败"; return; }
      msg_only "儿童模式已退出"
    fi
    return
  fi
  start_json
  printf '{"ok":true,"data":%s}\n' "$(feat_children_json)"
}
