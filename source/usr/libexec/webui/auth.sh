#!/bin/sh
# LX06 v6 WebUI auth / CSRF / SSRF common library.
# Sourced by cgi-bin/api, music_lib.sh, net_lib.sh, init.d/webui.
# State in /data/webui: token, password.hash, must_change (600).
# First login default password: admin123, forced change before main UI.
# Recovery (never lock the owner out): ADB/SSH/serial shell can
#   rm /data/webui/password.hash then reboot; default admin123 restored.

AUTH_DIR="${AUTH_DIR:-/data/webui}"
AUTH_TOKEN_FILE="$AUTH_DIR/token"
AUTH_HASH_FILE="$AUTH_DIR/password.hash"
AUTH_FIRST_FILE="$AUTH_DIR/first_password.txt"
AUTH_MUST_CHANGE_FILE="$AUTH_DIR/must_change"
AUTH_ALLOW_FILE="$AUTH_DIR/ssrf_allowlist"
AUTH_FAIL_FILE="/tmp/webui_auth_fail"

auth_rand_hex() { # <bytes> -> 2*<bytes> hex chars; sha256 fallback so a
  # missing/broken hexdump can never degrade the token to a timestamp
  _rh=$(head -c "$1" /dev/urandom 2>/dev/null | hexdump -v -e '1/1 "%02x"' 2>/dev/null | tr -d '\n')
  if [ "${#_rh}" -ne $(($1 * 2)) ]; then
    _rh=$(head -c 64 /dev/urandom 2>/dev/null | sha256sum 2>/dev/null | awk '{print $1}')
    _rh=$(printf '%s' "$_rh" | cut -c1-$(($1 * 2)))
  fi
  printf '%s' "$_rh"
}

auth_hash_pw() { # <password> -> sha256 hex (busybox sha256sum)
  printf '%s' "$1" | sha256sum 2>/dev/null | awk '{print $1}'
}

# auth_ensure: create token / first password if missing.
# Sets AUTH_FIRST_GENERATED=1 when a first password was just created.
auth_ensure() {
  AUTH_FIRST_GENERATED=0
  mkdir -p "$AUTH_DIR" 2>/dev/null
  chmod 700 "$AUTH_DIR" 2>/dev/null
  if [ ! -s "$AUTH_TOKEN_FILE" ]; then
    _t=$(auth_rand_hex 32)
    [ "${#_t}" -ge 32 ] || _t=$(auth_rand_hex 32)
    printf '%s\n' "$_t" > "$AUTH_TOKEN_FILE.tmp.$$" 2>/dev/null \
      && mv -f "$AUTH_TOKEN_FILE.tmp.$$" "$AUTH_TOKEN_FILE" 2>/dev/null
    chmod 600 "$AUTH_TOKEN_FILE" 2>/dev/null
  fi
  if [ ! -s "$AUTH_HASH_FILE" ]; then
    # v6.4.1: known default password, forced change on first login
    _pw="admin123"
    auth_hash_pw "$_pw" > "$AUTH_HASH_FILE" 2>/dev/null
    chmod 600 "$AUTH_HASH_FILE" 2>/dev/null
    : > "$AUTH_MUST_CHANGE_FILE" 2>/dev/null
    chmod 600 "$AUTH_MUST_CHANGE_FILE" 2>/dev/null
    rm -f "$AUTH_FIRST_FILE" 2>/dev/null
    AUTH_FIRST_GENERATED=1
    AUTH_FIRST_PW="$_pw"
  fi
  # legacy/pending first password: reset to known default admin123 so the
  # owner can always log in; already-changed passwords are untouched
  # Only the legacy random-first-password file triggers a reset to the
  # known default. must_change alone must NOT reset the hash on every
  # auth_ensure call: a password changed by any other route while the
  # flag lingered would silently revert to admin123.
  if [ -f "$AUTH_FIRST_FILE" ]; then
    auth_hash_pw "admin123" > "$AUTH_HASH_FILE" 2>/dev/null
    chmod 600 "$AUTH_HASH_FILE" 2>/dev/null
    : > "$AUTH_MUST_CHANGE_FILE" 2>/dev/null; chmod 600 "$AUTH_MUST_CHANGE_FILE" 2>/dev/null
    rm -f "$AUTH_FIRST_FILE" 2>/dev/null
  fi
}

auth_must_change() { [ -f "$AUTH_MUST_CHANGE_FILE" ] || [ -f "$AUTH_FIRST_FILE" ]; }

auth_token() { cat "$AUTH_TOKEN_FILE" 2>/dev/null | tr -d '\r\n'; }

# constant-time-ish compare (length first, then char by char)
auth_ct_eq() {
  [ "${#1}" -eq "${#2}" ] || return 1
  _a="$1"; _b="$2"; _bad=0
  while [ -n "$_a" ]; do
    [ "${_a%"${_a#?}"}" = "${_b%"${_b#?}"}" ] || _bad=1
    _a="${_a#?}"; _b="${_b#?}"
  done
  [ "$_bad" -eq 0 ]
}

# auth_check_token: X-LX06-Token header or lx06_token cookie
auth_check_token() {
  auth_ensure
  _want=$(auth_token)
  [ -n "$_want" ] || return 1
  # Accept EITHER header or cookie: a stale localStorage token in the
  # header (e.g. after password change rotated the token in another
  # tab/device) must not shadow a still-valid cookie, or the UI pops
  # the login dialog mid-edit even though the session is alive.
  _got="${HTTP_X_LX06_TOKEN:-}"
  if [ -n "$_got" ] && auth_ct_eq "$_got" "$_want"; then return 0; fi
  if [ -n "${HTTP_COOKIE:-}" ]; then
    _got=$(printf '%s' "$HTTP_COOKIE" | sed -n 's/.*lx06_token=\([A-Za-z0-9]*\).*/\1/p' | head -1)
    if [ -n "$_got" ] && auth_ct_eq "$_got" "$_want"; then return 0; fi
  fi
  return 1
}

# auth_host_ok: anti DNS-rebinding. Allow IP literals, localhost, *.local,
# the box hostname, usb RNDIS address, and hosts listed in allowed_host.
auth_host_ok() {
  _h="${HTTP_HOST:-}"
  [ -z "$_h" ] && return 0
  # bracketed IPv6 literal: only loopback is a local access path
  case "$_h" in
    '[::1]'|'[::1]:'*) return 0 ;;
    '['*) return 1 ;;
  esac
  _h="${_h%%:*}"
  _h=$(printf '%s' "$_h" | tr 'A-Z' 'a-z'); _h="${_h%.}"
  case "$_h" in
    localhost|127.0.0.1|172.16.233.1|*.local) return 0 ;;
  esac
  # IPv4 literal
  if printf '%s' "$_h" | awk -F. 'NF==4{for(i=1;i<=4;i++){if($i!~/^[0-9]+$/||$i+0>255)exit 1}exit 0}{exit 1}'; then
    return 0
  fi
  _hn=$(cat /proc/sys/kernel/hostname 2>/dev/null)
  [ -n "$_hn" ] && [ "$_h" = "$_hn" ] && return 0
  if [ -f "$AUTH_DIR/allowed_host" ]; then
    grep -qxF "$_h" "$AUTH_DIR/allowed_host" 2>/dev/null && return 0
  fi
  # AFRP/FRP remote access: the user reaches the WebUI via the FRP
  # server hostname they configured (e.g. hk.afrp.net:<web-port>), so that
  # exact server_addr is implicitly allowed. Without this the page
  # loads but every API call is rejected as DNS-rebinding.
  for _fc in /data/frp/frp.conf "$AUTH_DIR/frp/frp.conf"; do
    [ -f "$_fc" ] || continue
    _fa=$(sed -n 's/^server_addr=//p' "$_fc" 2>/dev/null | head -1 | tr -d ' \r\n' | tr 'A-Z' 'a-z'); _fa="${_fa%.}"
    [ -n "$_fa" ] && [ "$_h" = "$_fa" ] && return 0
  done
  return 1
}

# login rate limit: 5 failures -> 60s lock (state in /tmp)
auth_login_locked() {
  [ -f "$AUTH_FAIL_FILE" ] || return 1
  _n=$(cut -d' ' -f1 "$AUTH_FAIL_FILE" 2>/dev/null)
  _t=$(cut -d' ' -f2 "$AUTH_FAIL_FILE" 2>/dev/null)
  case "$_n" in ''|*[!0-9]*) return 1 ;; esac
  case "$_t" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_n" -ge 5 ] || return 1
  _now=$(date +%s 2>/dev/null)
  case "$_now" in ''|*[!0-9]*) return 1 ;; esac
  # clock stepped backwards (RTC reset) must not lock login forever
  _d=$((_now - _t)); [ "$_d" -ge 0 ] && [ "$_d" -lt 60 ]
}

auth_login_fail() {
  _n=0; _t=$(date +%s 2>/dev/null)
  if [ -f "$AUTH_FAIL_FILE" ]; then
    _n=$(cut -d' ' -f1 "$AUTH_FAIL_FILE" 2>/dev/null)
    _lt=$(cut -d' ' -f2 "$AUTH_FAIL_FILE" 2>/dev/null)
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    case "$_lt" in ''|*[!0-9]*) _lt=0 ;; esac
    # decay: failures older than 10 min do not accumulate forever
    [ $((_t - _lt)) -gt 600 ] && _n=0
  fi
  printf '%s %s\n' $((_n + 1)) "$_t" > "$AUTH_FAIL_FILE" 2>/dev/null
}

auth_login_ok_reset() { rm -f "$AUTH_FAIL_FILE" 2>/dev/null; }

# auth_verify_password <pw>
auth_verify_password() {
  auth_ensure
  _want=$(cat "$AUTH_HASH_FILE" 2>/dev/null | tr -d '\r\n')
  [ -n "$_want" ] || return 1
  auth_ct_eq "$(auth_hash_pw "$1")" "$_want"
}

# auth_set_password <newpw>: set hash, rotate token, drop first-password file
auth_set_password() {
  [ "${#1}" -ge 6 ] || return 1
  [ "$1" = "admin123" ] && return 1
  # rotate the token first and fail closed: if no strong token can be
  # generated the password must not change while old sessions stay valid
  _t=$(auth_rand_hex 32)
  [ "${#_t}" -ge 32 ] || return 1
  auth_hash_pw "$1" > "$AUTH_HASH_FILE.tmp.$$" 2>/dev/null \
    && mv -f "$AUTH_HASH_FILE.tmp.$$" "$AUTH_HASH_FILE" 2>/dev/null || return 1
  chmod 600 "$AUTH_HASH_FILE" 2>/dev/null
  printf '%s\n' "$_t" > "$AUTH_TOKEN_FILE.tmp.$$" 2>/dev/null \
    && mv -f "$AUTH_TOKEN_FILE.tmp.$$" "$AUTH_TOKEN_FILE" 2>/dev/null
  chmod 600 "$AUTH_TOKEN_FILE" 2>/dev/null
  rm -f "$AUTH_FIRST_FILE" "$AUTH_MUST_CHANGE_FILE" 2>/dev/null
  return 0
}

# speak first password via stock TTS (best effort, background-safe)
auth_speak_first() {
  [ -n "${AUTH_FIRST_PW:-}" ] || return 0
  _sp=$(printf '%s' "$AUTH_FIRST_PW" | sed 's/./& /g')
  timeout -s KILL -t 12 ubus call mibrain text_to_speech \
    "{\"text\":\"控制台首次密码是 ${_sp}，请登录网页控制台后立即修改\",\"save\":0}" \
    >/dev/null 2>&1
}

# ---------------- SSRF guard ----------------
# ip_is_private <ipv4>
ip_is_private() {
  case "$1" in
    127.*|10.*|192.168.*|169.254.*|0.*) return 0 ;;
    172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;;
    192.0.0.*|192.0.2.*|198.18.*|198.19.*|198.51.100.*|203.0.113.*) return 0 ;;
    22[4-9].*|2[3-9][0-9].*) return 0 ;;  # multicast + reserved
  esac
  return 1
}

# url_host <url> -> host part (no userinfo/port/path); empty on bad input
url_host() {
  _u="$1"
  case "$_u" in http://*|https://*) ;; *) return 1 ;; esac
  _rest="${_u#*://}"
  _rest="${_rest%%/*}"; _rest="${_rest%%\?*}"; _rest="${_rest%%#*}"
  case "$_rest" in *@*) _rest="${_rest##*@}" ;; esac
  case "$_rest" in '['*) return 1 ;; esac   # IPv6 literal: refuse (fail closed)
  case "$_rest" in *%*|*' '*|*'"'*) return 1 ;; esac  # encoded/odd hosts: refuse
  _rest="${_rest%%:*}"
  [ -n "$_rest" ] || return 1
  printf '%s' "$_rest"
}

# url_guard <url>: 0 allow, 1 refuse. Fail closed.
# Private/loopback/link-local refused unless host is in ssrf_allowlist
# (one host per line, managed by the owner via shell/WebUI settings file).
url_guard() {
  _host=$(url_host "$1") || return 1
  _host=$(printf '%s' "$_host" | tr 'A-Z' 'a-z'); _host="${_host%.}"
  case "$_host" in
    localhost|*.local|*.lan|*.home|*.internal) 
      grep -qxF "$_host" "$AUTH_ALLOW_FILE" 2>/dev/null && return 0
      return 1 ;;
  esac
  if grep -qxF "$_host" "$AUTH_ALLOW_FILE" 2>/dev/null; then
    return 0
  fi
  # Non-canonical numeric hosts (2130706433, 0x7f000001, 127.1,
  # 0177.0.0.1 octal) are parsed as IPs by curl but not by the dotted
  # check below: refuse anything all-numeric/hex that is not a plain
  # canonical dotted quad with no leading zeros.
  case "$_host" in
    *[!0-9.]*)
      case "$_host" in 0[xX]*) return 1 ;; esac ;;
    *)
      printf '%s' "$_host" | awk -F. 'NF==4{for(i=1;i<=4;i++){if($i!~/^(0|[1-9][0-9]*)$/||$i+0>255)exit 1}exit 0}{exit 1}' || return 1
      ip_is_private "$_host" && return 1
      case "$_host" in 192.0.0.*|192.0.2.*|198.18.*|198.19.*|198.51.100.*|203.0.113.*|2[2-9][0-9].*|2[3-9][0-9].*) return 1 ;; esac
      return 0 ;;
  esac
  # hostname: resolve all A records, refuse if any is private or none resolve
  _ips=$(nslookup "$_host" 2>/dev/null | sed -n 's/^Address[^:]*: *//p' | grep -v '#')
  [ -n "$_ips" ] || return 1
  for _ip in $_ips; do
    case "$_ip" in
      *:*)
        # AAAA answer: curl may prefer it; fail closed on private v6
        _ip6=$(printf '%s' "$_ip" | tr 'A-F' 'a-f')
        case "$_ip6" in ::1|::|fe[89ab]*|fc*|fd*|::ffff:127.*|::ffff:10.*|::ffff:192.168.*) return 1 ;; esac
        continue ;;
      *[!0-9.]*) continue ;;
    esac
    ip_is_private "$_ip" && return 1
  done
  return 0
}

# numeric length guard: num_len_ok <value> <maxlen>
num_len_ok() {
  case "$1" in ''|*[!0-9-]*) return 1 ;; esac
  [ "${#1}" -le "$2" ]
}

# JSON string escape incl. C0 control chars (stdin -> stdout, no quotes).
# Overrides the jesc from ai_lib.sh when auth.sh is sourced after it.
# v8.2: pure-shell fast path avoids an awk fork per field (~15-20ms each),
# with exact awk fallback for embedded newlines / C0 controls.
_JESC_TAB=$(printf '\t')
_JESC_CR=$(printf '\r')
_JESC_NL='
'
_JESC_C0=$(printf '\001\002\003\004\005\006\007\010\013\014\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037')
jesc_awk() {
  LC_ALL=C awk '
    BEGIN { ORS=""; first=1
      for (i=1;i<32;i++) ctl[sprintf("%c",i)]=sprintf("\\u%04x",i)
    }
    {
      if (!first) printf "\\n"
      first=0
      n=length($0)
      for (i=1;i<=n;i++) {
        c=substr($0,i,1)
        if (c=="\\") printf "\\\\"
        else if (c=="\"") printf "\\\""
        else if (c=="\t") printf "\\t"
        else if (c=="\r") printf "\\r"
        else if (c in ctl) printf "%s", ctl[c]
        else printf "%s", c
      }
    }'
}
jesc_var() { # <str> -> sets JESC_OUT (0 fork on normal single-line strings)
  _jv_s="$1"
  case "$_jv_s" in
    *"$_JESC_NL"*|*"$_JESC_C0"*) JESC_OUT=$(printf '%s' "$_jv_s" | jesc_awk); return ;;
  esac
  _jv_s=${_jv_s//\\/\\\\}
  _jv_s=${_jv_s//\"/\\\"}
  _jv_s=${_jv_s//"$_JESC_TAB"/\\t}
  _jv_s=${_jv_s//"$_JESC_CR"/\\r}
  JESC_OUT=$_jv_s
}
jesc() { # stdin -> stdout (no quotes)
  _je_s=""
  while IFS= read -r _je_l || [ -n "$_je_l" ]; do
    [ -z "$_je_s" ] || _je_s="$_je_s$_JESC_NL"
    _je_s="$_je_s$_je_l"
  done
  jesc_var "$_je_s"
  printf '%s' "$JESC_OUT"
}
