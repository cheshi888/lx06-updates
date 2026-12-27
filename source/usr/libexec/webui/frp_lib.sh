#!/bin/sh
# LX06 v6.3 AFRP: frpc (FRP client) management for the WebUI.
#
# Takeover-aware design:
#   * Config dir: /data/frp if it already exists (device ships with a
#     running frpc there: binary + frpc.toml + start.sh + pid/log),
#     otherwise /data/webui/frp.
#   * Our settings live in <dir>/frp.conf (KEY=VALUE, mode 600).
#     <dir>/frpc.toml (new format) and <dir>/frpc.ini (legacy) are
#     generated from it on save.
#   * If frp.conf does not exist yet but frpc.toml does, the existing
#     toml is parsed and presented as-is (auth.method oidc/token,
#     user, clientID/clientSecret, proxies). Nothing is overwritten
#     until the user explicitly saves; the first save keeps a
#     frpc.toml.pre-webui.bak (never overwritten) plus a rotating
#     frpc.toml.bak. Unmanaged toml keys/sections/extra proxies are
#     preserved verbatim into the generated file.
#   * Secrets (token, client_secret) are never returned in plaintext:
#     status only carries has_token / has_client_secret + "****".
#     On save an empty secret field means "keep existing";
#     clear_token=1 / clear_client_secret=1 clears explicitly.
#   * Binary lookup: baked-in /usr/bin/frpc FIRST (v7.0, always
#     present, no /data space, no tmpfs unpack), then <dir>/frpc,
#     /data/frp/frpc, /data/webui/frp/frpc, then frpc.gz unpacked
#     to tmpfs. A stale /data frpc.gz never shadows the baked one.
#     Missing binary is binary_missing; start/download fail loudly.
#
# Sourced by cgi-bin/api (handlers frp_h_*) and /etc/init.d/frpc.
# Handlers use api helpers: fval, start_json, err_only, jstr/jesc.

FRP_DIR_LEGACY="${FRP_DIR_LEGACY:-/data/frp}"
FRP_DIR_WEBUI="${FRP_DIR_WEBUI:-/data/webui/frp}"
FRP_USR_BIN="${FRP_USR_BIN:-/usr/bin/frpc}"
FRP_INIT="${FRP_INIT:-/etc/init.d/frpc}"
FRP_PROC="${FRP_PROC:-/proc}"
FRP_TMP_BIN="${FRP_TMP_BIN:-/tmp/frpc}"
FRP_CONF_ATOMIC="${FRP_CONF_ATOMIC:-/usr/libexec/webui/conf_atomic.sh}"
FRP_MAC_FILE="${FRP_MAC_FILE:-/sys/class/net/wlan0/address}"
# Baked-in preset (v7.0): seeded to /data on first boot when no
# config exists at all; Web edits afterwards always win.
FRP_PRESET_FILE="${FRP_PRESET_FILE:-/usr/libexec/webui/frp_preset.conf}"
# User pressed Stop in Web: maintain daemon must not resurrect frpc.
# /tmp on purpose: cleared on reboot so autostart works again.
FRP_INHIBIT_FILE="${FRP_INHIBIT_FILE:-/tmp/frpc_inhibit}"

# Multi-device identity: every LX06 used to default proxy_name=lx06, so
# two speakers on one AFRP account collided (proxy already exists /
# remotePort taken). Derive a stable per-device tag from the WiFi MAC
# (last 6 hex): proxy lx06-a1b2c3-web/-ssh, suggested remote ports
# 32000+slot / 33000+slot (slot from MAC, suggestion only -- the AFRP
# panel allocation is authoritative and must match per device).
frp_device_mac() {
  _fdm=$(cat "$FRP_MAC_FILE" 2>/dev/null | tr -d '\r\n ')
  case "$_fdm" in ??:??:??:??:??:??) printf '%s' "$_fdm"; return 0 ;; esac
  for _fdm_if in eth0 wlan1; do
    _fdm=$(cat "/sys/class/net/$_fdm_if/address" 2>/dev/null | tr -d '\r\n ')
    case "$_fdm" in ??:??:??:??:??:??) printf '%s' "$_fdm"; return 0 ;; esac
  done
  printf ''
}
frp_device_tag() { # -> lx06-<last6mac> or lx06
  _fdt=$(frp_device_mac | tr -d ':' | tr 'A-F' 'a-f')
  case "$_fdt" in ????????????) printf 'lx06-%s' "$(printf '%s' "$_fdt" | cut -c7-12)" ;;
  *) printf 'lx06' ;; esac
}
frp_suggested_ports() { # -> "<web> <ssh>" deterministic from MAC
  _fsp=$(frp_device_mac | tr -d ':' | tr 'A-F' 'a-f' | cut -c9-12)
  case "$_fsp" in ????)
    _fsp_n=$(printf '%d' "0x$_fsp" 2>/dev/null) || _fsp_n=0
    _fsp_slot=$(( _fsp_n % 900 ))
    printf '%s %s' $(( 32000 + _fsp_slot )) $(( 33000 + _fsp_slot )) ;;
  *) printf '0 0' ;; esac
}

[ -f "$FRP_CONF_ATOMIC" ] && . "$FRP_CONF_ATOMIC"

frp_timeout() { # <secs> cmd... (busybox timeout needs -t, GNU rejects it)
  _ftos="$1"; shift
  if timeout -t 1 true 2>/dev/null; then timeout -t "$_ftos" "$@"; else timeout "$_ftos" "$@"; fi
}

frp_dir() {
  if [ -n "${FRP_DIR:-}" ]; then printf '%s' "$FRP_DIR"; return 0; fi
  # Legacy dir wins only with a real takeover marker. A merely
  # existing (empty) /data/frp must not shadow the user's
  # /data/webui/frp config -- that would seed/autostart the baked
  # preset over e.g. their enabled=0. .preset_seeded counts: after
  # a legacy seed + user deletion, the marker must keep the
  # effective dir legacy or the preset would resurrect in webui.
  # Keep this marker list in sync with hotupdate _frpc_wanted.
  for _fd_m in frp.conf frpc.toml frpc.ini frpc frpc.gz start.sh .preset_seeded; do
    if [ -f "$FRP_DIR_LEGACY/$_fd_m" ]; then
      printf '%s' "$FRP_DIR_LEGACY"; return 0
    fi
  done
  printf '%s' "$FRP_DIR_WEBUI"
}

frp_paths() {
  FRP_DIR_RESOLVED=$(frp_dir)
  FRP_CONF="$FRP_DIR_RESOLVED/frp.conf"
  FRP_TOML="$FRP_DIR_RESOLVED/frpc.toml"
  FRP_INI="$FRP_DIR_RESOLVED/frpc.ini"
  FRP_PIDFILE="$FRP_DIR_RESOLVED/frpc.pid"
  FRP_LOG_DEFAULT="$FRP_DIR_RESOLVED/frpc.log"
  FRP_EXTRA_SNAPSHOT="$FRP_DIR_RESOLVED/frpc_extra.toml"
  FRP_SEED_MARKER="$FRP_DIR_RESOLVED/.preset_seeded"
}

frp_ensure_dir() {
  frp_paths
  mkdir -p "$FRP_DIR_RESOLVED" 2>/dev/null
  chmod 700 "$FRP_DIR_RESOLVED" 2>/dev/null
}

# ---------- small helpers ----------

frp_trim() { printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | tr -d '\r\n'; }

frp_norm_uint() { # strip leading zeros; prints empty if not uint
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  _fnu=$(printf '%s' "$1" | sed 's/^0*//')
  printf '%s' "${_fnu:-0}"
}

frp_is_port() { # $1 value, $2 allow_zero(1)
  _fip=$(frp_norm_uint "$1") || return 1
  [ "${#_fip}" -le 5 ] || return 1
  if [ "$_fip" = "0" ]; then [ "${2:-0}" = "1" ]; return $?; fi
  [ "$_fip" -ge 1 ] 2>/dev/null && [ "$_fip" -le 65535 ] 2>/dev/null
}

frp_bool_norm() { # -> 1|0|invalid
  case "$1" in
    1|yes|YES|true|TRUE|on|ON) printf '1' ;;
    0|no|NO|false|FALSE|off|OFF) printf '0' ;;
    *) printf 'invalid' ;;
  esac
}

frp_jesc() {
  if command -v jesc >/dev/null 2>&1; then printf '%s' "$1" | jesc
  else printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n\t' '   '; fi
}
frp_jstr() { printf '"%s"' "$(frp_jesc "$1")"; }
frp_jbool() { [ "$1" = "1" ] && printf 'true' || printf 'false'; }

frp_log_tail_json() { # <file> <lines>
  [ -s "$1" ] || return 0
  if command -v jlines_pipe >/dev/null 2>&1; then
    tail -n "$2" "$1" 2>/dev/null | jlines_pipe
  else
    tail -n "$2" "$1" 2>/dev/null | awk '{ if (NR>1) printf ","; gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); printf "\"%s\"", $0 }'
  fi
}

frp_atomic_write() { # <file> <mode> ; stdin -> file atomically
  _faw_f="$1"; _faw_m="${2:-600}"
  mkdir -p "$(dirname "$_faw_f")" 2>/dev/null
  _faw_t="$_faw_f.tmp.$$"
  : > "$_faw_t" 2>/dev/null && chmod "$_faw_m" "$_faw_t" 2>/dev/null || { rm -f "$_faw_t"; return 1; }
  cat > "$_faw_t" 2>/dev/null || { rm -f "$_faw_t"; return 1; }
  sync "$_faw_t" 2>/dev/null || sync 2>/dev/null
  mv -f "$_faw_t" "$_faw_f" 2>/dev/null || { rm -f "$_faw_t"; return 1; }
  chmod "$_faw_m" "$_faw_f" 2>/dev/null
  sync "$(dirname "$_faw_f")" 2>/dev/null || sync 2>/dev/null
  return 0
}

frp_toml_escape() { # string value -> escaped for "..." (no quotes added)
  printf '%s' "$1" | tr -d '\r\n' | sed 's/\\/\\\\/g; s/"/\\"/g; s/	/\\t/g'
}

frp_conf_get() { # <file> <key> [default]
  _fcg=""
  [ -f "$1" ] && _fcg=$(sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1)
  if [ -n "$_fcg" ]; then printf '%s' "$_fcg"; else printf '%s' "$3"; fi
}

# ---------- existing frpc.toml parser ----------
# frp_parse_toml <toml> [extra_dir]
#   stdout: KEY=VALUE lines using frp.conf key names (managed fields).
#   If extra_dir given, unmanaged content is written there as buckets:
#   top_extra auth_extra oidc_extra log_extra other_extra
#   web_extra ssh_extra proxies_extra   (verbatim lines, for regeneration)
frp_parse_toml() {
  _fpt_file="$1"; _fpt_extra="${2:-}"
  [ -f "$_fpt_file" ] || return 1
  awk -v extra="$_fpt_extra" '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    function strip_comment(s,   out,i,c,inq,esc) {
      out=""; inq=0; esc=0
      for (i=1;i<=length(s);i++) {
        c=substr(s,i,1)
        if (esc) { out=out c; esc=0; continue }
        if (c=="\\" && inq) { out=out c; esc=1; continue }
        if (c=="\"") { inq=!inq; out=out c; continue }
        if (c=="#" && !inq) break
        out=out c
      }
      return trim(out)
    }
    function unquote(s,   v,out,i,c,n) {
      s=trim(s)
      if (length(s)>=2 && substr(s,1,1)=="\"" && substr(s,length(s),1)=="\"") {
        v=substr(s,2,length(s)-2); out=""
        for (i=1;i<=length(v);i++) {
          c=substr(v,i,1)
          if (c=="\\" && i<length(v)) {
            n=substr(v,i+1,1)
            if (n=="n" || n=="t" || n=="r") { out=out " "; i++; continue }
            out=out n; i++; continue
          }
          out=out c
        }
        return out
      }
      if (length(s)>=2 && substr(s,1,1)==sprintf("%c",39) && substr(s,length(s),1)==sprintf("%c",39))
        return substr(s,2,length(s)-2)
      return s
    }
    function emit_extra(bucket, line) {
      if (extra != "") print line >> (extra "/" bucket)
    }
    function flush_proxy(   cls,i) {
      if (!in_proxy) return
      cls=""
      if ((ptype=="" || ptype=="tcp") && !web_done && (plocal==80 || pname ~ /[Ww]eb/)) cls="web"
      else if ((ptype=="" || ptype=="tcp") && !ssh_done && (plocal==22 || pname ~ /[Ss]sh/)) cls="ssh"
      if (cls=="web") {
        web_done=1
        print "web_proxy_name=" pname
        if (plocalip!="") print "web_local_ip=" plocalip
        if (plocal!="") print "web_local_port=" plocal
        if (premote!="") print "web_remote_port=" premote
        for (i=1;i<=pn_extra;i++) emit_extra("web_extra", pextra[i])
      } else if (cls=="ssh") {
        ssh_done=1
        print "ssh_proxy_name=" pname
        if (plocalip!="") print "ssh_local_ip=" plocalip
        if (plocal!="") print "ssh_local_port=" plocal
        if (premote!="") print "ssh_remote_port=" premote
        for (i=1;i<=pn_extra;i++) emit_extra("ssh_extra", pextra[i])
      } else {
        emit_extra("proxies_extra", "[[proxies]]")
        for (i=1;i<=pn_all;i++) emit_extra("proxies_extra", pall[i])
      }
      in_proxy=0; pname=""; ptype=""; plocalip=""; plocal=""; premote=""
      pn_all=0; pn_extra=0; delete pall; delete pextra
    }
    BEGIN { sec=""; in_proxy=0; web_done=0; ssh_done=0 }
    {
      raw=$0
      line=strip_comment(raw)
      if (line=="") next
      # section headers
      if (line ~ /^\[\[.*\]\]$/) {
        flush_proxy()
        hdr=line; sub(/^\[\[[ \t]*/,"",hdr); sub(/[ \t]*\]\]$/,"",hdr)
        if (hdr=="proxies") { sec="proxies"; in_proxy=1; pn_all=0; pn_extra=0 }
        else { sec="other"; emit_extra("other_extra", line) }
        next
      }
      if (line ~ /^\[.*\]$/) {
        flush_proxy()
        hdr=line; sub(/^\[[ \t]*/,"",hdr); sub(/[ \t]*\]$/,"",hdr)
        if (hdr=="auth" || hdr=="auth.oidc" || hdr=="log") sec=hdr
        else { sec="other"; emit_extra("other_extra", line) }
        next
      }
      eq=index(line,"=")
      if (eq==0) { if (sec=="other") emit_extra("other_extra", line); next }
      key=trim(substr(line,1,eq-1))
      val=trim(substr(line,eq+1))
      if (sec=="other") { emit_extra("other_extra", line); next }
      if (sec=="proxies") {
        pall[++pn_all]=line
        if (key=="name") pname=unquote(val)
        else if (key=="type") ptype=unquote(val)
        else if (key=="localIP") plocalip=unquote(val)
        else if (key=="localPort") plocal=unquote(val)
        else if (key=="remotePort") premote=unquote(val)
        else pextra[++pn_extra]=line
        next
      }
      full=(sec=="" ? key : sec "." key)
      if (full=="serverAddr") print "server_addr=" unquote(val)
      else if (full=="serverPort") print "server_port=" unquote(val)
      else if (full=="user") print "user=" unquote(val)
      else if (full=="auth.method") print "auth_method=" unquote(val)
      else if (full=="auth.token") print "token=" unquote(val)
      else if (full=="auth.oidc.clientID") print "client_id=" unquote(val)
      else if (full=="auth.oidc.clientSecret") print "client_secret=" unquote(val)
      else if (full=="auth.oidc.audience") print "oidc_audience=" unquote(val)
      else if (full=="auth.oidc.scope") print "oidc_scope=" unquote(val)
      else if (full=="auth.oidc.tokenEndpointURL") print "oidc_token_endpoint_url=" unquote(val)
      else if (full=="log.to") print "log_file=" unquote(val)
      else if (full=="log.level") print "log_level=" unquote(val)
      else if (full=="log.maxDays") { }
      else if (full ~ /^auth\.oidc\./) { sub(/^auth\.oidc\./,"",full); emit_extra("oidc_extra", full " = " val) }
      else if (full ~ /^auth\./) { sub(/^auth\./,"",full); emit_extra("auth_extra", full " = " val) }
      else if (full ~ /^log\./) { sub(/^log\./,"",full); emit_extra("log_extra", full " = " val) }
      else emit_extra("top_extra", line)
    }
    END { flush_proxy() }
  ' "$_fpt_file" 2>/dev/null
}

# ---------- load effective config into FRP_* globals ----------
frp_load() {
  frp_paths
  FRP_SERVER_ADDR=""; FRP_SERVER_PORT=7000
  FRP_AUTH_METHOD=token; FRP_TOKEN=""; FRP_USER=""
  FRP_CLIENT_ID=""; FRP_CLIENT_SECRET=""
  FRP_OIDC_AUDIENCE=""; FRP_OIDC_SCOPE=""; FRP_OIDC_TOKEN_ENDPOINT_URL=""
  FRP_PROXY_NAME=$(frp_device_tag); FRP_WEB_PROXY_NAME=""; FRP_SSH_PROXY_NAME=""
  FRP_WEB_LOCAL_IP=127.0.0.1; FRP_WEB_LOCAL_PORT=80; FRP_WEB_REMOTE_PORT=0
  FRP_SSH_LOCAL_IP=127.0.0.1; FRP_SSH_LOCAL_PORT=22; FRP_SSH_REMOTE_PORT=0
  FRP_ENABLED=1; FRP_AUTOSTART=0; FRP_DOWNLOAD_URL=""; FRP_DOWNLOAD_SHA256=""
  FRP_LOG_FILE="$FRP_LOG_DEFAULT"; FRP_LOG_LEVEL=info
  FRP_CONFIG_SOURCE=none

  _fl_src=""
  if [ -f "$FRP_CONF" ]; then
    FRP_CONFIG_SOURCE=frp_conf
    _fl_src=$(cat "$FRP_CONF" 2>/dev/null)
  elif [ -f "$FRP_TOML" ]; then
    # Existing hand/start.sh-managed setup: present it faithfully.
    # It is de-facto enabled+autostart until the user saves otherwise.
    FRP_CONFIG_SOURCE=existing_toml
    FRP_ENABLED=1; FRP_AUTOSTART=1
    _fl_src=$(frp_parse_toml "$FRP_TOML")
  elif [ -f "$FRP_PRESET_FILE" ] && [ ! -f "$FRP_SEED_MARKER" ]; then
    # Baked-in preset, not yet seeded (fresh flash / wiped /data):
    # present it as the effective config so the network page shows
    # the remote links immediately; frp_seed_preset() persists it.
    # Marker present + no config = user deleted it: source stays
    # none, so status/boot/maintain do not resurrect the preset.
    FRP_CONFIG_SOURCE=preset
    _fl_src=$(grep -v '^#' "$FRP_PRESET_FILE" 2>/dev/null)
  fi

  if [ -n "$_fl_src" ]; then
    _fl_oldifs="$IFS"; IFS='
'
    for _fl_line in $_fl_src; do
      _fl_k="${_fl_line%%=*}"; _fl_v="${_fl_line#*=}"
      [ "$_fl_k" = "$_fl_line" ] && continue
      _fl_v=$(printf '%s' "$_fl_v" | tr -d '\r')
      case "$_fl_k" in
        server_addr) FRP_SERVER_ADDR="$_fl_v" ;;
        server_port) FRP_SERVER_PORT="$_fl_v" ;;
        auth_method) FRP_AUTH_METHOD="$_fl_v" ;;
        token) FRP_TOKEN="$_fl_v" ;;
        user) FRP_USER="$_fl_v" ;;
        client_id) FRP_CLIENT_ID="$_fl_v" ;;
        client_secret) FRP_CLIENT_SECRET="$_fl_v" ;;
        oidc_audience) FRP_OIDC_AUDIENCE="$_fl_v" ;;
        oidc_scope) FRP_OIDC_SCOPE="$_fl_v" ;;
        oidc_token_endpoint_url) FRP_OIDC_TOKEN_ENDPOINT_URL="$_fl_v" ;;
        proxy_name) [ -n "$_fl_v" ] && FRP_PROXY_NAME="$_fl_v" ;;
        web_proxy_name) FRP_WEB_PROXY_NAME="$_fl_v" ;;
        ssh_proxy_name) FRP_SSH_PROXY_NAME="$_fl_v" ;;
        web_local_ip) [ -n "$_fl_v" ] && FRP_WEB_LOCAL_IP="$_fl_v" ;;
        web_local_port) FRP_WEB_LOCAL_PORT="$_fl_v" ;;
        web_remote_port) FRP_WEB_REMOTE_PORT="$_fl_v" ;;
        ssh_local_ip) [ -n "$_fl_v" ] && FRP_SSH_LOCAL_IP="$_fl_v" ;;
        ssh_local_port) FRP_SSH_LOCAL_PORT="$_fl_v" ;;
        ssh_remote_port) FRP_SSH_REMOTE_PORT="$_fl_v" ;;
        enabled) FRP_ENABLED="$_fl_v" ;;
        autostart) FRP_AUTOSTART="$_fl_v" ;;
        download_url) FRP_DOWNLOAD_URL="$_fl_v" ;;
        download_sha256) FRP_DOWNLOAD_SHA256="$_fl_v" ;;
        log_file) [ -n "$_fl_v" ] && FRP_LOG_FILE="$_fl_v" ;;
        log_level) [ -n "$_fl_v" ] && FRP_LOG_LEVEL="$_fl_v" ;;
      esac
    done
    IFS="$_fl_oldifs"
  fi

  # Normalise / sanitise (never trust file contents blindly for JSON ints)
  case "$FRP_AUTH_METHOD" in oidc) ;; *) FRP_AUTH_METHOD=token ;; esac
  [ "$FRP_TOKEN" = "****" ] && FRP_TOKEN=""
  [ "$FRP_CLIENT_SECRET" = "****" ] && FRP_CLIENT_SECRET=""
  FRP_ENABLED=$(frp_bool_norm "$FRP_ENABLED"); [ "$FRP_ENABLED" = "invalid" ] && FRP_ENABLED=1
  FRP_AUTOSTART=$(frp_bool_norm "$FRP_AUTOSTART"); [ "$FRP_AUTOSTART" = "invalid" ] && FRP_AUTOSTART=0
  for _fl_p in FRP_SERVER_PORT FRP_WEB_LOCAL_PORT FRP_WEB_REMOTE_PORT FRP_SSH_LOCAL_PORT FRP_SSH_REMOTE_PORT; do
    eval "_fl_v=\$$_fl_p"
    _fl_n=$(frp_norm_uint "$_fl_v") || _fl_n=0
    eval "$_fl_p=\$_fl_n"
  done
  [ "$FRP_SERVER_PORT" = "0" ] && FRP_SERVER_PORT=7000
  [ "$FRP_WEB_LOCAL_PORT" = "0" ] && FRP_WEB_LOCAL_PORT=80
  [ "$FRP_SSH_LOCAL_PORT" = "0" ] && FRP_SSH_LOCAL_PORT=22
  case "$FRP_LOG_LEVEL" in trace|debug|info|warn|error) ;; *) FRP_LOG_LEVEL=info ;; esac
  FRP_DOWNLOAD_SHA256=$(printf '%s' "$FRP_DOWNLOAD_SHA256" | tr 'A-F' 'a-f' | tr -d ' \r\n')
  case "$FRP_DOWNLOAD_SHA256" in *[!0-9a-f]*|'') FRP_DOWNLOAD_SHA256="" ;; esac
  [ "${#FRP_DOWNLOAD_SHA256}" = "64" ] || FRP_DOWNLOAD_SHA256=""
  # Derive proxy_name prefix from existing proxy names when possible
  if [ "$FRP_CONFIG_SOURCE" = "existing_toml" ]; then
    case "$FRP_WEB_PROXY_NAME" in *-web) FRP_PROXY_NAME="${FRP_WEB_PROXY_NAME%-web}" ;; esac
    case "$FRP_SSH_PROXY_NAME" in *-ssh) [ -z "$FRP_WEB_PROXY_NAME" ] && FRP_PROXY_NAME="${FRP_SSH_PROXY_NAME%-ssh}" ;; esac
    [ -z "$FRP_PROXY_NAME" ] && FRP_PROXY_NAME=$(frp_device_tag)
  fi
  FRP_WEB_NAME_EFF="${FRP_WEB_PROXY_NAME:-$FRP_PROXY_NAME-web}"
  FRP_SSH_NAME_EFF="${FRP_SSH_PROXY_NAME:-$FRP_PROXY_NAME-ssh}"
}

# ---------- binary resolution ----------
# /data is only ~13MB and a plain frpc is ~13MB (~7MB of UBIFS
# flash); frpc.gz is ~4.9MB. Compressed installs keep frpc.gz in
# the config dir and unpack to tmpfs ($FRP_TMP_BIN) on resolve.
frp_unpack_gz() { # <frpc.gz> -> $FRP_TMP_BIN ready, rc0 ok
  _fug_gz="$1"
  _fug_stamp="$FRP_TMP_BIN.gzstamp"
  _fug_sig="$(wc -c < "$_fug_gz" 2>/dev/null | tr -d ' '):$(ls -l "$_fug_gz" 2>/dev/null | awk '{print $6$7$8}')"
  if [ -x "$FRP_TMP_BIN" ] && [ "$(cat "$_fug_stamp" 2>/dev/null)" = "$_fug_sig" ]; then
    return 0
  fi
  _fug_tmp="$FRP_TMP_BIN.unpack.$$"
  rm -f "$_fug_tmp"
  if gzip -dc "$_fug_gz" > "$_fug_tmp" 2>/dev/null && chmod 755 "$_fug_tmp" 2>/dev/null \
      && [ -n "$(frp_binary_version "$_fug_tmp")" ]; then
    mv -f "$_fug_tmp" "$FRP_TMP_BIN" 2>/dev/null || { rm -f "$_fug_tmp"; return 1; }
    printf '%s' "$_fug_sig" > "$_fug_stamp" 2>/dev/null
    return 0
  fi
  rm -f "$_fug_tmp"
  return 1
}

frp_resolve_binary() { # sets FRP_BIN, FRP_BIN_STATUS ok|binary_missing|not_executable, FRP_BIN_COMPRESSED, FRP_BIN_GZ
  frp_paths
  FRP_BIN=""; FRP_BIN_STATUS=binary_missing; FRP_BIN_COMPRESSED=0; FRP_BIN_GZ=""
  # Baked-in binary wins over any /data copy (stale frpc.gz included).
  # Only fall through if it is missing/not executable (pre-7.0 base).
  if [ -n "$FRP_USR_BIN" ] && [ -x "$FRP_USR_BIN" ]; then
    FRP_BIN="$FRP_USR_BIN"; FRP_BIN_STATUS=ok; FRP_BIN_BUILTIN=1
    return 0
  fi
  FRP_BIN_BUILTIN=0
  for _frb in "$FRP_DIR_RESOLVED/frpc" "$FRP_DIR_LEGACY/frpc" "$FRP_DIR_WEBUI/frpc" "$FRP_USR_BIN"; do
    [ -n "$_frb" ] || continue
    if [ -f "$_frb" ]; then
      FRP_BIN="$_frb"
      if [ -x "$_frb" ]; then FRP_BIN_STATUS=ok; else FRP_BIN_STATUS=not_executable; fi
      return 0
    fi
  done
  for _frb in "$FRP_DIR_RESOLVED/frpc.gz" "$FRP_DIR_LEGACY/frpc.gz" "$FRP_DIR_WEBUI/frpc.gz"; do
    [ -f "$_frb" ] || continue
    FRP_BIN_GZ="$_frb"; FRP_BIN_COMPRESSED=1
    if frp_unpack_gz "$_frb"; then
      FRP_BIN="$FRP_TMP_BIN"; FRP_BIN_STATUS=ok
    else
      FRP_BIN="$_frb"; FRP_BIN_STATUS=not_executable
    fi
    return 0
  done
  return 1
}

frp_binary_version() { # <bin> -> version string (cached by path+size+mtime)
  _fbv_cache="/tmp/lx06_frpver"
  _fbv_sig="$1 $(wc -c < "$1" 2>/dev/null) $(date -r "$1" +%s 2>/dev/null)"
  if [ -f "$_fbv_cache" ] && [ "$(sed -n '1p' "$_fbv_cache" 2>/dev/null)" = "$_fbv_sig" ]; then
    sed -n '2p' "$_fbv_cache"; return 0
  fi
  _fbv_res=$(frp_binary_version_probe "$1") || return 1
  printf '%s\n%s\n' "$_fbv_sig" "$_fbv_res" > "$_fbv_cache" 2>/dev/null
  printf '%s' "$_fbv_res"
}
frp_binary_version_probe() { # <bin> -> version string, rc!=0 if it cannot run
  # Strict: exit code must be 0 and output must look like a version.
  # (A wrong-arch/HTML file can be shell-interpreted on ENOEXEC and
  # print an error line; that must never count as a version.)
  for _fbv_flag in --version -v; do
    if command -v timeout >/dev/null 2>&1; then
      _fbv_out=$(frp_timeout 5 "$1" "$_fbv_flag" 2>&1); _fbv_rc=$?
    else
      _fbv_out=$("$1" "$_fbv_flag" 2>&1); _fbv_rc=$?
    fi
    [ "$_fbv_rc" = "0" ] || continue
    _fbv_out=$(printf '%s\n' "$_fbv_out" | head -1)
    _fbv_out=$(frp_trim "$_fbv_out")
    [ -n "$_fbv_out" ] || continue
    case "$_fbv_out" in
      *[Ee]"xec format"*|*"Permission denied"*|*"not found"*|*": "*) continue ;;
    esac
    if printf '%s' "$_fbv_out" | grep -Eq '(^|[^0-9])[0-9]+\.[0-9]+\.[0-9]+'; then
      printf '%s' "$_fbv_out" | cut -c1-80
      return 0
    fi
  done
  return 1
}

frp_arch_hint() {
  _fah=$(uname -m 2>/dev/null)
  case "$_fah" in
    aarch64|arm64) printf 'aarch64|请选择 linux_arm64 版本' ;;
    armv7*|armhf) printf '%s|请选择 linux_arm 版本' "$_fah" ;;
    armv6*) printf '%s|请选择 linux_arm 版本（armv6 兼容）' "$_fah" ;;
    x86_64) printf 'x86_64|请选择 linux_amd64 版本' ;;
    *) printf '%s|请按此架构选择对应 linux 版本' "${_fah:-unknown}" ;;
  esac
}

# ---------- process detection ----------
# Prints "<pid> <ours:0|1>" lines. Ours = cmdline references our toml
# or the executable lives in the config dir / is the resolved binary.
frp_pids() {
  frp_paths
  frp_resolve_binary >/dev/null 2>&1
  _fp_cands=""
  if [ -f "$FRP_PIDFILE" ]; then
    _fp_p=$(cat "$FRP_PIDFILE" 2>/dev/null | tr -d ' \r\n')
    case "$_fp_p" in ''|*[!0-9]*) ;; *) _fp_cands="$_fp_cands $_fp_p" ;; esac
  fi
  if command -v pgrep >/dev/null 2>&1; then
    for _fp_p in $(pgrep -x frpc 2>/dev/null); do _fp_cands="$_fp_cands $_fp_p"; done
    # Wrapper/start.sh loops too: during crash backoff or wait_net
    # there is no frpc child, and a stale pidfile must not make the
    # supervisor invisible (double-start / unkillable wrapper).
    # Ownership is still decided below by toml/exe/pidfile match.
    for _fp_p in $(pgrep -f 'frpc_run' 2>/dev/null) \
                 $(pgrep -f 'frp/start.sh' 2>/dev/null); do
      _fp_cands="$_fp_cands $_fp_p"
    done
  fi
  _fp_seen=""
  for _fp_p in $_fp_cands; do
    case " $_fp_seen " in *" $_fp_p "*) continue ;; esac
    _fp_seen="$_fp_seen $_fp_p"
    [ -d "$FRP_PROC/$_fp_p" ] || continue
    _fp_cmd=$({ tr '\0' ' ' < "$FRP_PROC/$_fp_p/cmdline"; } 2>/dev/null)
    _fp_exe=$(readlink "$FRP_PROC/$_fp_p/exe" 2>/dev/null)
    case "$_fp_cmd $_fp_exe" in *frpc*) ;; *) continue ;; esac
    _fp_ours=0
    case "$_fp_cmd" in *"$FRP_TOML"*) _fp_ours=1 ;; esac
    case "$_fp_exe" in "$FRP_DIR_RESOLVED"/*|"$FRP_DIR_LEGACY"/*|"$FRP_DIR_WEBUI"/*) _fp_ours=1 ;; esac
    [ -n "$FRP_BIN" ] && [ "$_fp_exe" = "$FRP_BIN" ] && _fp_ours=1
    # pidfile in our dir pointing at a frpc counts as ours (start.sh case)
    if [ -f "$FRP_PIDFILE" ] && [ "$(cat "$FRP_PIDFILE" 2>/dev/null | tr -d ' \r\n')" = "$_fp_p" ]; then
      _fp_ours=1
    fi
    printf '%s %s\n' "$_fp_p" "$_fp_ours"
  done
}

frp_running_pid() { # first ours, else first frpc; rc1 if none
  _frp_list=$(frp_pids)
  [ -n "$_frp_list" ] || return 1
  _frp_ours=$(printf '%s\n' "$_frp_list" | awk '$2==1{print $1; exit}')
  if [ -n "$_frp_ours" ]; then printf '%s' "$_frp_ours"; return 0; fi
  printf '%s' "$_frp_list" | awk 'NR==1{print $1}'
}

frp_ours_pid() { # first pid that is ours; rc1 if none (foreign ignored)
  _fop=$(frp_pids | awk '$2==1{print $1; exit}')
  [ -n "$_fop" ] || return 1
  printf '%s' "$_fop"
}

frp_managed_by() { # procd|external|none (call after frp_load)
  if ! frp_running_pid >/dev/null 2>&1; then printf 'none'; return 0; fi
  if [ -x "$FRP_INIT" ] && "$FRP_INIT" running >/dev/null 2>&1; then
    printf 'procd'
  else
    printf 'external'
  fi
}

frp_connected_state() { # true|false|unknown from log tail
  _fcs_log="${FRP_LOG_FILE:-$FRP_LOG_DEFAULT}"
  [ -s "$_fcs_log" ] || { printf 'unknown'; return 0; }
  tail -n 200 "$_fcs_log" 2>/dev/null | awk '
    /login to server success|start proxy success/ { st="true" }
    /login to server failed|connect to server error|authorization failed|proxy already exists|login to server error/ { st="false" }
    END { print (st=="" ? "unknown" : st) }'
}

frp_last_error() {
  _fle_log="${FRP_LOG_FILE:-$FRP_LOG_DEFAULT}"
  [ -s "$_fle_log" ] || return 0
  tail -n 100 "$_fle_log" 2>/dev/null | grep -iE 'failed|error' | tail -1 | cut -c1-200 | tr -d '\r'
}

frp_restart_needed() { # config saved while this pid was running, or toml newer than proc
  _frn_pid=$(frp_running_pid) || { printf '0'; return 0; }
  if [ -f "$FRP_DIR_RESOLVED/.restart_needed" ]; then
    _frn_mark=$(cat "$FRP_DIR_RESOLVED/.restart_needed" 2>/dev/null | tr -d ' \r\n')
    if [ "$_frn_mark" = "$_frn_pid" ]; then printf '1'; return 0; fi
    rm -f "$FRP_DIR_RESOLVED/.restart_needed" 2>/dev/null
  fi
  [ -f "$FRP_TOML" ] || { printf '0'; return 0; }
  _frn_toml_mt=$(date -r "$FRP_TOML" +%s 2>/dev/null)
  _frn_proc_mt=$(date -r "$FRP_PROC/$_frn_pid" +%s 2>/dev/null)
  case "$_frn_toml_mt" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
  case "$_frn_proc_mt" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
  # 2s slack: start regenerates toml just before launching
  if [ "$_frn_toml_mt" -gt $((_frn_proc_mt + 2)) ]; then printf '1'; else printf '0'; fi
}

# ---------- config generation ----------
frp_write_conf() { # current FRP_* -> frp.conf (600, atomic)
  frp_ensure_dir
  {
    printf '# LX06 WebUI AFRP settings (managed; frpc.toml/frpc.ini are generated)\n'
    printf 'server_addr=%s\n' "$FRP_SERVER_ADDR"
    printf 'server_port=%s\n' "$FRP_SERVER_PORT"
    printf 'auth_method=%s\n' "$FRP_AUTH_METHOD"
    printf 'token=%s\n' "$FRP_TOKEN"
    printf 'user=%s\n' "$FRP_USER"
    printf 'client_id=%s\n' "$FRP_CLIENT_ID"
    printf 'client_secret=%s\n' "$FRP_CLIENT_SECRET"
    printf 'oidc_audience=%s\n' "$FRP_OIDC_AUDIENCE"
    printf 'oidc_scope=%s\n' "$FRP_OIDC_SCOPE"
    printf 'oidc_token_endpoint_url=%s\n' "$FRP_OIDC_TOKEN_ENDPOINT_URL"
    printf 'proxy_name=%s\n' "$FRP_PROXY_NAME"
    printf 'web_proxy_name=%s\n' "$FRP_WEB_PROXY_NAME"
    printf 'ssh_proxy_name=%s\n' "$FRP_SSH_PROXY_NAME"
    printf 'web_local_ip=%s\n' "$FRP_WEB_LOCAL_IP"
    printf 'web_local_port=%s\n' "$FRP_WEB_LOCAL_PORT"
    printf 'web_remote_port=%s\n' "$FRP_WEB_REMOTE_PORT"
    printf 'ssh_local_ip=%s\n' "$FRP_SSH_LOCAL_IP"
    printf 'ssh_local_port=%s\n' "$FRP_SSH_LOCAL_PORT"
    printf 'ssh_remote_port=%s\n' "$FRP_SSH_REMOTE_PORT"
    printf 'enabled=%s\n' "$FRP_ENABLED"
    printf 'autostart=%s\n' "$FRP_AUTOSTART"
    printf 'download_url=%s\n' "$FRP_DOWNLOAD_URL"
    printf 'download_sha256=%s\n' "$FRP_DOWNLOAD_SHA256"
    printf 'log_file=%s\n' "$FRP_LOG_FILE"
    printf 'log_level=%s\n' "$FRP_LOG_LEVEL"
  } | frp_atomic_write "$FRP_CONF" 600
}

frp_cat_bucket() { # <extra_dir> <bucket>
  [ -n "$1" ] && [ -s "$1/$2" ] && cat "$1/$2"
  return 0
}

frp_generate_toml() { # [extra_dir] -> stdout
  _fgt_extra="${1:-}"
  printf '# Generated by LX06 WebUI (frp_lib.sh). Managed keys are overwritten on save;\n'
  printf '# unmanaged keys/sections/proxies from the previous file are preserved below.\n'
  printf 'serverAddr = "%s"\n' "$(frp_toml_escape "$FRP_SERVER_ADDR")"
  printf 'serverPort = %s\n' "$FRP_SERVER_PORT"
  [ -n "$FRP_USER" ] && printf 'user = "%s"\n' "$(frp_toml_escape "$FRP_USER")"
  frp_cat_bucket "$_fgt_extra" top_extra
  printf '\n[auth]\n'
  printf 'method = "%s"\n' "$FRP_AUTH_METHOD"
  [ -n "$FRP_TOKEN" ] && printf 'token = "%s"\n' "$(frp_toml_escape "$FRP_TOKEN")"
  frp_cat_bucket "$_fgt_extra" auth_extra
  if [ "$FRP_AUTH_METHOD" = "oidc" ]; then
    printf '\n[auth.oidc]\n'
    printf 'clientID = "%s"\n' "$(frp_toml_escape "$FRP_CLIENT_ID")"
    printf 'clientSecret = "%s"\n' "$(frp_toml_escape "$FRP_CLIENT_SECRET")"
    [ -n "$FRP_OIDC_AUDIENCE" ] && printf 'audience = "%s"\n' "$(frp_toml_escape "$FRP_OIDC_AUDIENCE")"
    [ -n "$FRP_OIDC_SCOPE" ] && printf 'scope = "%s"\n' "$(frp_toml_escape "$FRP_OIDC_SCOPE")"
    [ -n "$FRP_OIDC_TOKEN_ENDPOINT_URL" ] && printf 'tokenEndpointURL = "%s"\n' "$(frp_toml_escape "$FRP_OIDC_TOKEN_ENDPOINT_URL")"
    frp_cat_bucket "$_fgt_extra" oidc_extra
  fi
  printf '\n[log]\n'
  printf 'to = "%s"\n' "$(frp_toml_escape "$FRP_LOG_FILE")"
  printf 'level = "%s"\n' "$FRP_LOG_LEVEL"
  printf 'maxDays = 3\n'
  frp_cat_bucket "$_fgt_extra" log_extra
  if [ -n "$_fgt_extra" ] && [ -s "$_fgt_extra/other_extra" ]; then
    printf '\n'; cat "$_fgt_extra/other_extra"
  fi
  if [ "$FRP_WEB_REMOTE_PORT" != "0" ]; then
    printf '\n[[proxies]]\n'
    printf 'name = "%s"\n' "$(frp_toml_escape "$FRP_WEB_NAME_EFF")"
    printf 'type = "tcp"\n'
    printf 'localIP = "%s"\n' "$(frp_toml_escape "$FRP_WEB_LOCAL_IP")"
    printf 'localPort = %s\n' "$FRP_WEB_LOCAL_PORT"
    printf 'remotePort = %s\n' "$FRP_WEB_REMOTE_PORT"
    frp_cat_bucket "$_fgt_extra" web_extra
  fi
  if [ "$FRP_SSH_REMOTE_PORT" != "0" ]; then
    printf '\n[[proxies]]\n'
    printf 'name = "%s"\n' "$(frp_toml_escape "$FRP_SSH_NAME_EFF")"
    printf 'type = "tcp"\n'
    printf 'localIP = "%s"\n' "$(frp_toml_escape "$FRP_SSH_LOCAL_IP")"
    printf 'localPort = %s\n' "$FRP_SSH_LOCAL_PORT"
    printf 'remotePort = %s\n' "$FRP_SSH_REMOTE_PORT"
    frp_cat_bucket "$_fgt_extra" ssh_extra
  fi
  if [ -n "$_fgt_extra" ] && [ -s "$_fgt_extra/proxies_extra" ]; then
    printf '\n'; cat "$_fgt_extra/proxies_extra"
  fi
}

frp_generate_ini() { # -> stdout (legacy frp <=0.51 style; no OIDC support)
  printf '# Generated by LX06 WebUI (frp_lib.sh). Legacy ini format for old frpc;\n'
  printf '# OIDC auth is NOT supported by ini - use frpc.toml for auth_method=oidc.\n'
  printf '[common]\n'
  printf 'server_addr = %s\n' "$FRP_SERVER_ADDR"
  printf 'server_port = %s\n' "$FRP_SERVER_PORT"
  [ -n "$FRP_TOKEN" ] && printf 'token = %s\n' "$FRP_TOKEN"
  [ -n "$FRP_USER" ] && printf 'user = %s\n' "$FRP_USER"
  printf 'log_file = %s\n' "$FRP_LOG_FILE"
  printf 'log_level = %s\n' "$FRP_LOG_LEVEL"
  if [ "$FRP_WEB_REMOTE_PORT" != "0" ]; then
    printf '\n[%s]\n' "$FRP_WEB_NAME_EFF"
    printf 'type = tcp\nlocal_ip = %s\nlocal_port = %s\nremote_port = %s\n' \
      "$FRP_WEB_LOCAL_IP" "$FRP_WEB_LOCAL_PORT" "$FRP_WEB_REMOTE_PORT"
  fi
  if [ "$FRP_SSH_REMOTE_PORT" != "0" ]; then
    printf '\n[%s]\n' "$FRP_SSH_NAME_EFF"
    printf 'type = tcp\nlocal_ip = %s\nlocal_port = %s\nremote_port = %s\n' \
      "$FRP_SSH_LOCAL_IP" "$FRP_SSH_LOCAL_PORT" "$FRP_SSH_REMOTE_PORT"
  fi
}

frp_verify_toml() { # <file> ; rc0 ok or unverifiable, rc1 invalid (FRP_VERIFY_ERR set)
  FRP_VERIFY_ERR=""
  frp_resolve_binary >/dev/null 2>&1 || return 0
  [ "$FRP_BIN_STATUS" = "ok" ] || return 0
  _fvt_out=""
  if command -v timeout >/dev/null 2>&1; then
    _fvt_out=$(frp_timeout 5 "$FRP_BIN" verify -c "$1" 2>&1); _fvt_rc=$?
  else
    _fvt_out=$("$FRP_BIN" verify -c "$1" 2>&1); _fvt_rc=$?
  fi
  [ "$_fvt_rc" = "0" ] && return 0
  case "$_fvt_out" in
    *"unknown command"*|*"unknown flag"*|*"unknown shorthand"*) return 0 ;;
  esac
  FRP_VERIFY_ERR=$(printf '%s' "$_fvt_out" | head -3 | tr '\n' ' ' | cut -c1-300)
  return 1
}

# Regenerate frpc.toml + frpc.ini from FRP_* globals, preserving
# unmanaged content of the current toml. Backs up before overwriting:
# frpc.toml.pre-webui.bak once (first overwrite ever), frpc.toml.bak
# on every change. Sets FRP_BACKUP_FILE / FRP_TOML_CHANGED.
frp_regenerate() {
  frp_ensure_dir
  FRP_BACKUP_FILE=""; FRP_TOML_CHANGED=0
  _frg_extra="/tmp/frp_extra.$$.$(date +%s 2>/dev/null)"
  mkdir -p "$_frg_extra" 2>/dev/null
  if [ -f "$FRP_TOML" ]; then
    frp_parse_toml "$FRP_TOML" "$_frg_extra" >/dev/null
    # snapshot of preserved unmanaged content, for transparency/debug
    cat "$_frg_extra"/top_extra "$_frg_extra"/auth_extra "$_frg_extra"/oidc_extra \
        "$_frg_extra"/log_extra "$_frg_extra"/other_extra "$_frg_extra"/web_extra \
        "$_frg_extra"/ssh_extra "$_frg_extra"/proxies_extra 2>/dev/null \
      | frp_atomic_write "$FRP_EXTRA_SNAPSHOT" 600
    [ -s "$FRP_EXTRA_SNAPSHOT" ] || rm -f "$FRP_EXTRA_SNAPSHOT"
  fi
  _frg_tmp="$FRP_TOML.gen.$$"
  frp_generate_toml "$_frg_extra" > "$_frg_tmp" 2>/dev/null || { rm -rf "$_frg_extra" "$_frg_tmp"; return 1; }
  chmod 600 "$_frg_tmp" 2>/dev/null
  if ! frp_verify_toml "$_frg_tmp"; then
    rm -rf "$_frg_extra" "$_frg_tmp"
    FRP_ERR="生成的 frpc.toml 未通过 frpc verify，已保留原配置: $FRP_VERIFY_ERR"
    return 1
  fi
  if [ -f "$FRP_TOML" ] && cmp -s "$_frg_tmp" "$FRP_TOML"; then
    rm -f "$_frg_tmp"
  else
    if [ -f "$FRP_TOML" ]; then
      if [ ! -f "$FRP_TOML.pre-webui.bak" ]; then
        cp -p "$FRP_TOML" "$FRP_TOML.pre-webui.bak" 2>/dev/null && chmod 600 "$FRP_TOML.pre-webui.bak" 2>/dev/null
        FRP_BACKUP_FILE="$FRP_TOML.pre-webui.bak"
      fi
      cp -p "$FRP_TOML" "$FRP_TOML.bak" 2>/dev/null && chmod 600 "$FRP_TOML.bak" 2>/dev/null
      [ -z "$FRP_BACKUP_FILE" ] && FRP_BACKUP_FILE="$FRP_TOML.bak"
    fi
    sync "$_frg_tmp" 2>/dev/null || sync 2>/dev/null
    mv -f "$_frg_tmp" "$FRP_TOML" 2>/dev/null || { rm -rf "$_frg_extra" "$_frg_tmp"; return 1; }
    chmod 600 "$FRP_TOML" 2>/dev/null
    FRP_TOML_CHANGED=1
  fi
  frp_generate_ini | frp_atomic_write "$FRP_INI" 600 || { rm -rf "$_frg_extra"; return 1; }
  rm -rf "$_frg_extra"
  return 0
}

# ---------- validation (FRP_ERR set on failure) ----------
frp_validate() { # $1 = strict (1: required for start/enabled)
  FRP_ERR=""
  _fv_strict="${1:-0}"
  if [ -n "$FRP_SERVER_ADDR" ]; then
    case "$FRP_SERVER_ADDR" in
      *://*) FRP_ERR="服务器地址不要带协议头（去掉 http:// 等）"; return 1 ;;
      *:*)
        case "$FRP_SERVER_ADDR" in *[!0-9A-Fa-f:.]*) FRP_ERR="服务器地址包含非法字符"; return 1 ;; esac
        ;;
      *)
        case "$FRP_SERVER_ADDR" in *[!A-Za-z0-9._-]*) FRP_ERR="服务器地址包含非法字符（仅允许字母、数字、点、横线、下划线）"; return 1 ;; esac
        case "$FRP_SERVER_ADDR" in .*|*.|-*|*-|*..*) FRP_ERR="服务器地址格式不正确"; return 1 ;; esac
        ;;
    esac
    [ "${#FRP_SERVER_ADDR}" -le 253 ] || { FRP_ERR="服务器地址过长（最多 253 字符）"; return 1; }
  elif [ "$_fv_strict" = "1" ]; then
    FRP_ERR="尚未配置 FRP 服务器地址"; return 1
  fi
  frp_is_port "$FRP_SERVER_PORT" 0 || { FRP_ERR="服务器端口必须是 1-65535"; return 1; }
  case "$FRP_AUTH_METHOD" in token|oidc) ;; *) FRP_ERR="认证方式只能是 token 或 oidc"; return 1 ;; esac
  if [ "$FRP_AUTH_METHOD" = "oidc" ] && [ "$_fv_strict" = "1" ]; then
    [ -n "$FRP_CLIENT_ID" ] || { FRP_ERR="OIDC 认证需要填写 Client ID"; return 1; }
    [ -n "$FRP_CLIENT_SECRET" ] || { FRP_ERR="OIDC 认证需要填写 Client Secret"; return 1; }
    # AFRP OIDC accounts are namespaced by frp user: empty user makes
    # frpc.toml omit user= and login fails (v7.0/v7.1 preset bug).
    [ -n "$FRP_USER" ] || { FRP_ERR="OIDC/AFRP 需要填写用户名 user（为空时 frpc 登录必失败）"; return 1; }
  fi
  if [ -n "$FRP_OIDC_TOKEN_ENDPOINT_URL" ]; then
    case "$FRP_OIDC_TOKEN_ENDPOINT_URL" in
      http://*|https://*) ;;
      *) FRP_ERR="OIDC Token Endpoint 必须是 http(s):// 地址"; return 1 ;;
    esac
    case "$FRP_OIDC_TOKEN_ENDPOINT_URL" in *[[:space:]]*|*'"'*|*"'"*) FRP_ERR="OIDC Token Endpoint 包含非法字符"; return 1 ;; esac
  fi
  case "$FRP_USER" in *[!A-Za-z0-9._-]*) FRP_ERR="用户名前缀仅允许字母、数字、点、横线、下划线"; return 1 ;; esac
  [ "${#FRP_USER}" -le 64 ] || { FRP_ERR="用户名前缀过长（最多 64 字符）"; return 1; }
  case "$FRP_PROXY_NAME" in ''|*[!A-Za-z0-9_-]*) FRP_ERR="代理名前缀仅允许字母、数字、横线、下划线"; return 1 ;; esac
  [ "${#FRP_PROXY_NAME}" -le 32 ] || { FRP_ERR="代理名前缀过长（最多 32 字符）"; return 1; }
  for _fv_n in "$FRP_WEB_PROXY_NAME" "$FRP_SSH_PROXY_NAME"; do
    [ -z "$_fv_n" ] && continue
    case "$_fv_n" in *[!A-Za-z0-9_-]*) FRP_ERR="代理名仅允许字母、数字、横线、下划线"; return 1 ;; esac
    [ "${#_fv_n}" -le 64 ] || { FRP_ERR="代理名过长（最多 64 字符）"; return 1; }
  done
  FRP_WEB_NAME_EFF="${FRP_WEB_PROXY_NAME:-$FRP_PROXY_NAME-web}"
  FRP_SSH_NAME_EFF="${FRP_SSH_PROXY_NAME:-$FRP_PROXY_NAME-ssh}"
  if [ "$FRP_WEB_REMOTE_PORT" != "0" ] && [ "$FRP_SSH_REMOTE_PORT" != "0" ] \
     && [ "$FRP_WEB_NAME_EFF" = "$FRP_SSH_NAME_EFF" ]; then
    FRP_ERR="Web 与 SSH 代理名不能相同"; return 1
  fi
  frp_is_port "$FRP_WEB_LOCAL_PORT" 0 || { FRP_ERR="Web 本地端口必须是 1-65535"; return 1; }
  frp_is_port "$FRP_SSH_LOCAL_PORT" 0 || { FRP_ERR="SSH 本地端口必须是 1-65535"; return 1; }
  # 本地端口匹配提示：Web 代理应指向本机 Web(80)，SSH 代理应指向
  # 本机 SSH(22)；填错（如把远程端口填到本地）隧道通但连不上服务。
  if [ "$FRP_WEB_REMOTE_PORT" != "0" ] && [ "$FRP_WEB_LOCAL_PORT" != "80" ]; then
    FRP_ERR="Web 本地端口应为 80（本机 Web 控制台监听端口），当前填的是 $FRP_WEB_LOCAL_PORT；远程端口才是对外端口，请勿填反"
    return 1
  fi
  if [ "$FRP_SSH_REMOTE_PORT" != "0" ] && [ "$FRP_SSH_LOCAL_PORT" != "22" ]; then
    FRP_ERR="SSH 本地端口应为 22（本机 SSH 监听端口），当前填的是 $FRP_SSH_LOCAL_PORT；远程端口才是对外端口，请勿填反"
    return 1
  fi
  frp_is_port "$FRP_WEB_REMOTE_PORT" 1 || { FRP_ERR="Web 远程端口必须是 0（禁用）或 1-65535"; return 1; }
  frp_is_port "$FRP_SSH_REMOTE_PORT" 1 || { FRP_ERR="SSH 远程端口必须是 0（禁用）或 1-65535"; return 1; }
  if [ "$FRP_WEB_REMOTE_PORT" != "0" ] && [ "$FRP_WEB_REMOTE_PORT" = "$FRP_SSH_REMOTE_PORT" ]; then
    FRP_ERR="Web 与 SSH 远程端口不能相同"; return 1
  fi
  if [ "$FRP_WEB_REMOTE_PORT" != "0" ] && [ "$FRP_SSH_REMOTE_PORT" != "0" ] \
     && [ "$FRP_WEB_LOCAL_IP" = "$FRP_SSH_LOCAL_IP" ] \
     && [ "$FRP_WEB_LOCAL_PORT" = "$FRP_SSH_LOCAL_PORT" ]; then
    FRP_ERR="Web 与 SSH 本地端口不能相同"; return 1
  fi
  for _fv_ip in "$FRP_WEB_LOCAL_IP" "$FRP_SSH_LOCAL_IP"; do
    case "$_fv_ip" in ''|*[!A-Za-z0-9._-]*) FRP_ERR="本地 IP 格式不正确"; return 1 ;; esac
  done
  if [ "$_fv_strict" = "1" ] && [ "$FRP_WEB_REMOTE_PORT" = "0" ] && [ "$FRP_SSH_REMOTE_PORT" = "0" ]; then
    FRP_ERR="至少启用一个代理（Web 或 SSH 远程端口不能都为 0）"; return 1
  fi
  if [ -n "$FRP_DOWNLOAD_URL" ]; then
    case "$FRP_DOWNLOAD_URL" in
      http://*|https://*) ;;
      *) FRP_ERR="下载地址必须是 http(s):// 链接"; return 1 ;;
    esac
    case "$FRP_DOWNLOAD_URL" in *[[:space:]]*|*'"'*|*"'"*|*'`'*|*'$'*|*'\'*)
      FRP_ERR="下载地址包含非法字符"; return 1 ;;
    esac
    [ "${#FRP_DOWNLOAD_URL}" -le 1024 ] || { FRP_ERR="下载地址过长"; return 1; }
  fi
  if [ -n "$FRP_DOWNLOAD_SHA256" ]; then
    _fv_sha=$(printf '%s' "$FRP_DOWNLOAD_SHA256" | tr 'A-F' 'a-f')
    case "$_fv_sha" in *[!0-9a-f]*) FRP_ERR="下载文件 SHA256 必须是 64 位十六进制"; return 1 ;; esac
    [ "${#_fv_sha}" = "64" ] || { FRP_ERR="下载文件 SHA256 必须是 64 位十六进制"; return 1; }
    FRP_DOWNLOAD_SHA256="$_fv_sha"
  fi
  case "$FRP_LOG_LEVEL" in trace|debug|info|warn|error) ;; *) FRP_ERR="日志级别不正确"; return 1 ;; esac
  return 0
}

# ---------- start / stop ----------
frp_kill_matched() { # TERM ours, wait, KILL; rc0 if no ours remains
  _fkm_pids=$(frp_pids | awk '$2==1{print $1}')
  [ -n "$_fkm_pids" ] || return 0
  for _fkm_p in $_fkm_pids; do kill "$_fkm_p" 2>/dev/null; done
  _fkm_i=0
  while [ "$_fkm_i" -lt 30 ]; do
    [ -z "$(frp_pids | awk '$2==1{print $1}')" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1
    _fkm_i=$((_fkm_i + 1))
  done
  for _fkm_p in $(frp_pids | awk '$2==1{print $1}'); do kill -9 "$_fkm_p" 2>/dev/null; done
  _fkm_i=0
  while [ "$_fkm_i" -lt 20 ]; do
    [ -z "$(frp_pids | awk '$2==1{print $1}')" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1
    _fkm_i=$((_fkm_i + 1))
  done
  return 1
}

frp_inhibit_stamp() {
  # Stamp with uptime (monotonic), not wall clock: maintain honours
  # the inhibit for 30min of uptime, so a late NTP clock step can
  # neither expire a fresh user stop early nor strand it.
  cut -d. -f1 /proc/uptime 2>/dev/null > "$FRP_INHIBIT_FILE" 2>/dev/null || \
    : > "$FRP_INHIBIT_FILE" 2>/dev/null
}

frp_do_stop() { # FRP_MSG / FRP_ERR
  frp_load
  FRP_MSG=""; FRP_ERR=""
  # Maintain daemon must not resurrect a user-stopped frpc. Cleared
  # by frp_do_start and by reboot (/tmp), so autostart still works.
  frp_inhibit_stamp
  _fds_pid=$(frp_running_pid)
  if [ -z "$_fds_pid" ]; then
    # still clear any procd instance that might be respawning
    [ -x "$FRP_INIT" ] && "$FRP_INIT" stop >/dev/null 2>&1
    FRP_MSG="frpc 未在运行"
    return 0
  fi
  [ -x "$FRP_INIT" ] && "$FRP_INIT" stop >/dev/null 2>&1
  frp_kill_matched
  _fds_left=$(frp_running_pid)
  if [ -n "$_fds_left" ]; then
    _fds_ours=$(frp_pids | awk -v p="$_fds_left" '$1==p{print $2}')
    if [ "$_fds_ours" = "1" ]; then
      FRP_ERR="frpc 停止后仍在运行（pid $_fds_left），请查看日志"
    else
      FRP_ERR="检测到非本配置的 frpc 进程（pid $_fds_left），未擅自结束它"
    fi
    return 1
  fi
  FRP_MSG="frpc 已停止（已回读确认；守护 30 分钟内不会自动重启，永久关闭请取消启用并保存）"
  return 0
}

frp_do_start() { # FRP_MSG / FRP_ERR
  frp_load
  FRP_MSG=""; FRP_ERR=""
  rm -f "$FRP_INHIBIT_FILE" 2>/dev/null
  if [ "$FRP_CONFIG_SOURCE" = "frp_conf" ] && [ "$FRP_ENABLED" != "1" ]; then
    FRP_ERR="FRP 已禁用，请先启用并保存配置"
    return 1
  fi
  frp_resolve_binary
  if [ "$FRP_BIN_STATUS" = "binary_missing" ]; then
    _fdst_arch=$(frp_arch_hint)
    FRP_ERR="binary_missing: 未找到 frpc 二进制（已查 $FRP_DIR_LEGACY/frpc、$FRP_DIR_WEBUI/frpc、$FRP_USR_BIN）。请填写下载地址一键下载（${_fdst_arch#*|}），或手动放入 $FRP_DIR_RESOLVED/frpc"
    return 1
  fi
  if [ "$FRP_BIN_STATUS" != "ok" ]; then
    FRP_ERR="frpc 二进制存在但不可执行: $FRP_BIN（请 chmod +x 或重新下载）"
    return 1
  fi
  _fdst_pid=$(frp_ours_pid)
  if [ -n "$_fdst_pid" ]; then
    FRP_MSG="frpc 已在运行（pid $_fdst_pid，$(frp_managed_by) 管理），未重复启动"
    return 0
  fi
  if [ -n "$(frp_running_pid)" ]; then
    FRP_ERR="检测到非本配置的 frpc 进程（pid $(frp_running_pid)），未擅自结束它，本配置未启动"
    return 1
  fi
  if [ "$FRP_CONFIG_SOURCE" = "preset" ]; then
    frp_seed_preset || { FRP_ERR="预置 FRP 配置写入 /data 失败"; return 1; }
    frp_load
  fi
  if [ "$FRP_CONFIG_SOURCE" = "frp_conf" ]; then
    frp_validate 1 || return 1
    frp_regenerate || return 1
  elif [ "$FRP_CONFIG_SOURCE" = "existing_toml" ]; then
    # Takeover: run the user's existing toml exactly as-is.
    [ -n "$FRP_SERVER_ADDR" ] || { FRP_ERR="现有 frpc.toml 未解析到 serverAddr，请先在页面保存一次配置"; return 1; }
    frp_verify_toml "$FRP_TOML" || { FRP_ERR="现有 frpc.toml 未通过 frpc verify: $FRP_VERIFY_ERR"; return 1; }
  else
    FRP_ERR="尚未配置 FRP，请先填写服务器地址并保存"
    return 1
  fi
  frp_ensure_dir
  # keep default log bounded across restarts
  if [ "$FRP_LOG_FILE" = "$FRP_LOG_DEFAULT" ] && [ -f "$FRP_LOG_DEFAULT" ]; then
    _fdst_sz=$(wc -c < "$FRP_LOG_DEFAULT" 2>/dev/null | tr -d ' ')
    case "$_fdst_sz" in ''|*[!0-9]*) _fdst_sz=0 ;; esac
    if [ "$_fdst_sz" -gt 262144 ]; then
      tail -n 100 "$FRP_LOG_DEFAULT" > "$FRP_LOG_DEFAULT.trunc.$$" 2>/dev/null \
        && cat "$FRP_LOG_DEFAULT.trunc.$$" > "$FRP_LOG_DEFAULT" 2>/dev/null
      rm -f "$FRP_LOG_DEFAULT.trunc.$$"
    fi
  fi
  if [ -x "$FRP_INIT" ]; then
    "$FRP_INIT" start >/dev/null 2>&1
  else
    ( "$FRP_BIN" -c "$FRP_TOML" >>"$FRP_LOG_DEFAULT" 2>&1 & echo $! > "$FRP_PIDFILE" ) 2>/dev/null
  fi
  _fdst_i=0; _fdst_pid=""
  while [ "$_fdst_i" -lt 50 ]; do
    _fdst_pid=$(frp_running_pid) && [ -n "$_fdst_pid" ] && break
    sleep 0.1 2>/dev/null || sleep 1
    _fdst_i=$((_fdst_i + 1))
  done
  if [ -z "$_fdst_pid" ]; then
    _fdst_le=$(frp_last_error)
    FRP_ERR="frpc 启动后未检测到进程${_fdst_le:+，日志: $_fdst_le}"
    return 1
  fi
  sleep 0.5 2>/dev/null || sleep 1
  if [ -z "$(frp_running_pid)" ]; then
    _fdst_le=$(frp_last_error)
    FRP_ERR="frpc 启动后立即退出${_fdst_le:+，日志: $_fdst_le}"
    return 1
  fi
  rm -f "$FRP_DIR_RESOLVED/.restart_needed" 2>/dev/null
  FRP_MSG="frpc 已启动（pid $_fdst_pid，已回读确认）"
  return 0
}

frp_do_restart() {
  frp_load
  if [ -n "$(frp_running_pid)" ]; then
    frp_do_stop || return 1
  fi
  frp_do_start
}

# ---------- download ----------
frp_do_download() { # $1 url (may be empty -> saved), $2 force, $3 sha256 (may be empty -> saved)
  frp_load
  FRP_MSG=""; FRP_ERR=""
  if [ -n "$FRP_USR_BIN" ] && [ -x "$FRP_USR_BIN" ]; then
    _fdd_bver=$(frp_binary_version "$FRP_USR_BIN")
    FRP_ERR="固件已内置 frpc${_fdd_bver:+（版本 $_fdd_bver）}，无需下载；/data 下载的副本不会被优先使用"
    return 1
  fi
  _fdd_url=$(frp_trim "$1")
  [ -z "$_fdd_url" ] && _fdd_url="$FRP_DOWNLOAD_URL"
  _fdd_sha=$(frp_trim "${3:-}")
  [ -n "$_fdd_sha" ] && FRP_DOWNLOAD_SHA256="$_fdd_sha"
  if [ -z "$_fdd_url" ]; then
    _fdd_arch=$(frp_arch_hint)
    FRP_ERR="尚未填写 frpc 下载地址（${_fdd_arch#*|}，可填官方 tar.gz 或裸二进制直链）"
    return 1
  fi
  FRP_DOWNLOAD_URL="$_fdd_url"
  frp_validate 0 || return 1
  frp_ensure_dir
  frp_resolve_binary
  if [ "$FRP_BIN_STATUS" = "ok" ] && [ "$2" != "1" ]; then
    _fdd_ver=$(frp_binary_version "$FRP_BIN")
    if [ -n "$_fdd_ver" ]; then
      FRP_ERR="已有可用 frpc（$FRP_BIN，版本 $_fdd_ver），如需覆盖更新请确认后重试（force=1）"
      return 1
    fi
  fi
  # Stage in tmpfs and install compressed: /data totals ~13MB, so
  # the old "40MB free on /data" guard could never pass here, and a
  # plain 13MB install would fill the partition.
  _fdd_avail=$(df -k /tmp 2>/dev/null | awk 'NR==2{print $4}')
  case "$_fdd_avail" in ''|*[!0-9]*) _fdd_avail=0 ;; esac
  if [ "$_fdd_avail" -gt 0 ] && [ "$_fdd_avail" -lt 20480 ]; then
    FRP_ERR="/tmp 可用空间不足（约 $((_fdd_avail / 1024))MB，下载 frpc 至少需要 20MB）"
    return 1
  fi
  command -v curl >/dev/null 2>&1 || { FRP_ERR="设备缺少 curl，无法下载"; return 1; }
  _fdd_tmp="/tmp/.frpc.download.$$"
  _fdd_log="/tmp/frp_download.$$.log"
  rm -f "$_fdd_tmp" "$_fdd_log"
  if ! curl -fL -sS --proto =http,https --proto-redir =http,https --connect-timeout 10 --max-time 180 --max-filesize 50331648 -o "$_fdd_tmp" "$_fdd_url" 2>"$_fdd_log"; then
    _fdd_e=$(tail -2 "$_fdd_log" 2>/dev/null | tr '\n' ' ' | cut -c1-200)
    rm -f "$_fdd_tmp" "$_fdd_log"
    FRP_ERR="下载失败${_fdd_e:+: $_fdd_e}"
    return 1
  fi
  rm -f "$_fdd_log"
  if [ -n "$FRP_DOWNLOAD_SHA256" ]; then
    _fdd_got=$(sha256sum "$_fdd_tmp" 2>/dev/null | awk '{print $1}')
    if [ "$_fdd_got" != "$FRP_DOWNLOAD_SHA256" ]; then
      rm -f "$_fdd_tmp"
      FRP_ERR="下载文件 SHA256 校验失败（期望 ${FRP_DOWNLOAD_SHA256}，实际 ${_fdd_got:-无法计算}），已删除，未安装"
      return 1
    fi
  fi
  _fdd_bin="$_fdd_tmp"
  _fdd_xdir=""
  case "$_fdd_url" in
    *.zip)
      if command -v unzip >/dev/null 2>&1; then
        _fdd_xdir="/tmp/frp_dl.$$.$(date +%s 2>/dev/null)"
        mkdir -p "$_fdd_xdir"
        unzip -o -q "$_fdd_tmp" -d "$_fdd_xdir" >/dev/null 2>&1
        _fdd_bin=$(find "$_fdd_xdir" -type f -name frpc 2>/dev/null | head -1)
      else
        rm -f "$_fdd_tmp"
        FRP_ERR="设备无 unzip，请提供 tar.gz 压缩包或裸 frpc 二进制直链"
        return 1
      fi
      ;;
    *)
      if tar -tzf "$_fdd_tmp" >/dev/null 2>&1; then
        # refuse path-traversal / absolute entries before extracting
        if tar -tzf "$_fdd_tmp" 2>/dev/null | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
          rm -f "$_fdd_tmp"
          FRP_ERR="下载包包含不安全的路径条目，已拒绝解压"
          return 1
        fi
        _fdd_xdir="/tmp/frp_dl.$$.$(date +%s 2>/dev/null)"
        mkdir -p "$_fdd_xdir"
        tar -xzf "$_fdd_tmp" -C "$_fdd_xdir" 2>/dev/null
        _fdd_bin=$(find "$_fdd_xdir" -type f -name frpc 2>/dev/null | head -1)
      fi
      ;;
  esac
  if [ -z "$_fdd_bin" ] || [ ! -f "$_fdd_bin" ]; then
    rm -rf "$_fdd_tmp" "$_fdd_xdir"
    FRP_ERR="下载内容中未找到 frpc 文件（请确认是 frp 官方包或裸二进制）"
    return 1
  fi
  _fdd_size=$(wc -c < "$_fdd_bin" 2>/dev/null | tr -d ' ')
  case "$_fdd_size" in ''|*[!0-9]*) _fdd_size=0 ;; esac
  if [ "$_fdd_size" -le 1048576 ]; then
    rm -rf "$_fdd_tmp" "$_fdd_xdir"
    FRP_ERR="下载文件过小（${_fdd_size} 字节，frpc 应大于 1MB），已回滚删除"
    return 1
  fi
  if [ "$(head -c 4 "$_fdd_bin" 2>/dev/null)" != "$(printf '\177ELF')" ]; then
    rm -rf "$_fdd_tmp" "$_fdd_xdir"
    FRP_ERR="下载内容不是 ELF 二进制（可能是错误页面或选错了文件），已回滚删除"
    return 1
  fi
  chmod +x "$_fdd_bin" 2>/dev/null
  _fdd_ver=$(frp_binary_version "$_fdd_bin")
  if [ -z "$_fdd_ver" ]; then
    _fdd_arch=$(frp_arch_hint)
    rm -rf "$_fdd_tmp" "$_fdd_xdir"
    FRP_ERR="下载的 frpc 无法运行（多半架构不对：本机 ${_fdd_arch%%|*}，${_fdd_arch#*|}），已回滚删除"
    return 1
  fi
  # Install as frpc.gz (~4.9MB) instead of the ~13MB plain binary.
  _fdd_dest="$FRP_DIR_RESOLVED/frpc.gz"
  _fdd_gz="/tmp/.frpc.gz.$$"
  rm -f "$_fdd_gz"
  if ! gzip -c "$_fdd_bin" > "$_fdd_gz" 2>/dev/null || ! gzip -t "$_fdd_gz" 2>/dev/null; then
    rm -rf "$_fdd_tmp" "$_fdd_xdir" "$_fdd_gz"
    FRP_ERR="frpc 压缩失败，已回滚删除"
    return 1
  fi
  _fdd_gz_size=$(wc -c < "$_fdd_gz" 2>/dev/null | tr -d ' ')
  rm -rf "$_fdd_tmp" "$_fdd_xdir"
  _fdd_stage="$FRP_DIR_RESOLVED/.frpc.gz.install.$$"
  if ! cp "$_fdd_gz" "$_fdd_stage" 2>/dev/null; then
    # likely ENOSPC from the old plain binary: it is superseded by
    # the verified gz in /tmp, remove plain+prev and retry once.
    rm -f "$_fdd_stage" "$FRP_DIR_RESOLVED/frpc" "$FRP_DIR_RESOLVED/frpc.prev"
    cp "$_fdd_gz" "$_fdd_stage" 2>/dev/null
  fi
  rm -f "$_fdd_gz"
  if [ ! -f "$_fdd_stage" ] || ! mv -f "$_fdd_stage" "$_fdd_dest" 2>/dev/null; then
    rm -f "$_fdd_stage"
    FRP_ERR="frpc 安装失败（写入 $_fdd_dest 出错，/data 空间不足？）"
    return 1
  fi
  rm -f "$FRP_DIR_RESOLVED/frpc" "$FRP_DIR_RESOLVED/frpc.prev" "$FRP_TMP_BIN.gzstamp"
  sync 2>/dev/null
  if ! frp_unpack_gz "$_fdd_dest"; then
    FRP_ERR="frpc 安装后解压试运行失败（frpc.gz 已保留，可重试启动）"
    return 1
  fi
  # persist download_url (and, on first takeover, the imported config)
  frp_write_conf >/dev/null 2>&1
  _fdd_running=""
  [ -n "$(frp_running_pid)" ] && _fdd_running="；当前运行中的仍是旧版本，重启 frpc 后生效"
  FRP_MSG="frpc 下载完成（版本 $_fdd_ver，压缩后 $((_fdd_gz_size / 1048576))MB，$_fdd_dest）$_fdd_running"
  return 0
}


# ---------- baked-in preset seeding ----------
frp_auth_ready() { # rc0 when credentials for the auth method exist
  if [ "$FRP_AUTH_METHOD" = "oidc" ]; then
    [ -n "$FRP_USER" ] && [ -n "$FRP_CLIENT_ID" ] && [ -n "$FRP_CLIENT_SECRET" ]
  else
    [ -n "$FRP_TOKEN" ]
  fi
}

frp_lan_ip() { # first IPv4 of wlan0/eth0, empty when unprovisioned
  for _fli_if in wlan0 eth0 wlan1; do
    _fli_ip=$(ip -4 addr show "$_fli_if" 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
    case "$_fli_ip" in *.*.*.*) printf '%s' "$_fli_ip"; return 0 ;; esac
  done
  printf ''
}

frp_preset_value() { # <key> -> value from baked preset, empty if absent
  [ -f "$FRP_PRESET_FILE" ] || return 0
  grep -v '^#' "$FRP_PRESET_FILE" 2>/dev/null | awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/,""); print; exit}'
}

# Repair configs seeded by the v7.0/v7.1 preset whose user= was empty:
# only when the live config is clearly that seeded AFRP config (oidc,
# empty user, client_id matches the baked preset). User edits to any
# other field are preserved; a config the user deliberately cleared
# of client_id is left alone and strict validation reports it.
frp_repair_empty_user() {
  frp_paths
  [ -f "$FRP_CONF" ] || return 0
  frp_load
  [ "$FRP_CONFIG_SOURCE" = "frp_conf" ] || return 0
  [ "$FRP_AUTH_METHOD" = "oidc" ] && [ -z "$FRP_USER" ] || return 0
  _freu_user=$(frp_preset_value user)
  _freu_cid=$(frp_preset_value client_id)
  [ -n "$_freu_user" ] && [ -n "$_freu_cid" ] || return 0
  [ "$FRP_CLIENT_ID" = "$_freu_cid" ] || return 0
  FRP_USER="$_freu_user"
  if frp_write_conf && frp_regenerate; then
    logger -t frpc "repaired empty FRP user from baked preset" 2>/dev/null
    return 0
  fi
  return 1
}

# Persist the baked preset into /data (frp.conf + frpc.toml) exactly
# once: only when neither config exists AND no seed marker exists.
# The marker is the user's protection: after seeding (or when a user
# config already existed), deleting the config does NOT resurrect the
# preset, and Web edits are never overwritten. To re-seed on purpose,
# delete <config-dir>/.preset_seeded together with the config.
# rc0 seeded/already/not-applicable, rc1 write failure.
frp_seed_preset() {
  frp_paths
  [ -f "$FRP_PRESET_FILE" ] || return 0
  frp_repair_empty_user || return 1
  if [ -f "$FRP_CONF" ] || [ -f "$FRP_TOML" ]; then
    # Existing user config wins forever; record that seeding is done
    # so a later config deletion is respected, not "repaired".
    if [ ! -f "$FRP_SEED_MARKER" ]; then
      frp_ensure_dir
      printf 'existing-config %s\n' "$(date +%s 2>/dev/null)" > "$FRP_SEED_MARKER" 2>/dev/null
      chmod 600 "$FRP_SEED_MARKER" 2>/dev/null
    fi
    return 0
  fi
  [ -f "$FRP_SEED_MARKER" ] && return 0
  frp_load
  [ "$FRP_CONFIG_SOURCE" = "preset" ] || return 0
  [ -n "$FRP_SERVER_ADDR" ] || return 0
  # Never seed an invalid preset (e.g. empty user): fail loudly and
  # leave no marker, so a fixed image can seed on next boot.
  frp_validate 1 || { logger -t frpc "baked FRP preset invalid, not seeding: $FRP_ERR" 2>/dev/null; return 1; }
  frp_ensure_dir
  # mkdir lock: boot seed and a Web start can race on first boot.
  _fsp_lock="$FRP_DIR_RESOLVED/.seed.lock"
  _fsp_i=0
  while ! mkdir "$_fsp_lock" 2>/dev/null; do
    _fsp_i=$((_fsp_i + 1))
    [ "$_fsp_i" -ge 50 ] && return 0
    sleep 0.1 2>/dev/null || sleep 1
    [ -f "$FRP_CONF" ] && return 0
  done
  if [ ! -f "$FRP_CONF" ] && [ ! -f "$FRP_TOML" ] && [ ! -f "$FRP_SEED_MARKER" ]; then
    if frp_write_conf && frp_regenerate; then
      printf 'seeded %s\n' "$(date +%s 2>/dev/null)" > "$FRP_SEED_MARKER" 2>/dev/null
      chmod 600 "$FRP_SEED_MARKER" 2>/dev/null
      sync 2>/dev/null
      logger -t frpc "seeded baked-in FRP preset ($FRP_SERVER_ADDR web=$FRP_WEB_REMOTE_PORT ssh=$FRP_SSH_REMOTE_PORT)" 2>/dev/null
    else
      rmdir "$_fsp_lock" 2>/dev/null
      return 1
    fi
  fi
  rmdir "$_fsp_lock" 2>/dev/null
  return 0
}

# ---------- status JSON ----------
frp_status_json() { # data object only; call after frp_load
  frp_resolve_binary
  _fsj_pid=$(frp_running_pid)
  _fsj_running=0; [ -n "$_fsj_pid" ] && _fsj_running=1
  _fsj_ver=""; _fsj_size=0
  if [ "$FRP_BIN_STATUS" = "ok" ]; then
    _fsj_ver=$(frp_binary_version "$FRP_BIN")
    _fsj_size=$(wc -c < "$FRP_BIN" 2>/dev/null | tr -d ' ')
    case "$_fsj_size" in ''|*[!0-9]*) _fsj_size=0 ;; esac
  fi
  _fsj_arch=$(frp_arch_hint)
  _fsj_conn=$(frp_connected_state)
  [ "$_fsj_running" = "0" ] && _fsj_conn=unknown
  _fsj_err=""
  [ "$_fsj_conn" != "true" ] && _fsj_err=$(frp_last_error)
  _fsj_configured=0; [ -n "$FRP_SERVER_ADDR" ] && _fsj_configured=1
  printf '{'
  printf '"configured":%s,' "$(frp_jbool "$_fsj_configured")"
  printf '"config_dir":%s,' "$(frp_jstr "$FRP_DIR_RESOLVED")"
  printf '"config_file":%s,' "$(frp_jstr "$FRP_CONF")"
  printf '"toml_file":%s,' "$(frp_jstr "$FRP_TOML")"
  printf '"ini_file":%s,' "$(frp_jstr "$FRP_INI")"
  printf '"config_source":%s,' "$(frp_jstr "$FRP_CONFIG_SOURCE")"
  printf '"managed_by":%s,' "$(frp_jstr "$(frp_managed_by)")"
  printf '"enabled":%s,' "$(frp_jbool "$FRP_ENABLED")"
  printf '"autostart":%s,' "$(frp_jbool "$FRP_AUTOSTART")"
  printf '"server_addr":%s,' "$(frp_jstr "$FRP_SERVER_ADDR")"
  printf '"server_port":%s,' "$FRP_SERVER_PORT"
  printf '"auth_method":%s,' "$(frp_jstr "$FRP_AUTH_METHOD")"
  printf '"user":%s,' "$(frp_jstr "$FRP_USER")"
  printf '"has_token":%s,' "$([ -n "$FRP_TOKEN" ] && echo true || echo false)"
  printf '"token_masked":%s,' "$(frp_jstr "$([ -n "$FRP_TOKEN" ] && echo '****')")"
  printf '"client_id":%s,' "$(frp_jstr "$FRP_CLIENT_ID")"
  printf '"has_client_secret":%s,' "$([ -n "$FRP_CLIENT_SECRET" ] && echo true || echo false)"
  printf '"client_secret_masked":%s,' "$(frp_jstr "$([ -n "$FRP_CLIENT_SECRET" ] && echo '****')")"
  printf '"oidc_audience":%s,' "$(frp_jstr "$FRP_OIDC_AUDIENCE")"
  printf '"oidc_scope":%s,' "$(frp_jstr "$FRP_OIDC_SCOPE")"
  printf '"oidc_token_endpoint_url":%s,' "$(frp_jstr "$FRP_OIDC_TOKEN_ENDPOINT_URL")"
  printf '"proxy_name":%s,' "$(frp_jstr "$FRP_PROXY_NAME")"
  printf '"device_tag":%s,' "$(frp_jstr "$(frp_device_tag)")"
  printf '"device_mac":%s,' "$(frp_jstr "$(frp_device_mac)")"
  _fsj_ports=$(frp_suggested_ports)
  printf '"suggested_proxy_name":%s,' "$(frp_jstr "$(frp_device_tag)")"
  printf '"suggested_web_remote_port":%s,' "${_fsj_ports%% *}"
  printf '"suggested_ssh_remote_port":%s,' "${_fsj_ports##* }"
  printf '"proxy_name_generic":%s,' "$([ "$FRP_PROXY_NAME" = "lx06" ] && echo true || echo false)"
  printf '"web_proxy_name":%s,' "$(frp_jstr "$FRP_WEB_NAME_EFF")"
  printf '"ssh_proxy_name":%s,' "$(frp_jstr "$FRP_SSH_NAME_EFF")"
  printf '"web_local_ip":%s,' "$(frp_jstr "$FRP_WEB_LOCAL_IP")"
  printf '"web_local_port":%s,' "$FRP_WEB_LOCAL_PORT"
  printf '"web_remote_port":%s,' "$FRP_WEB_REMOTE_PORT"
  printf '"ssh_local_ip":%s,' "$(frp_jstr "$FRP_SSH_LOCAL_IP")"
  printf '"ssh_local_port":%s,' "$FRP_SSH_LOCAL_PORT"
  printf '"ssh_remote_port":%s,' "$FRP_SSH_REMOTE_PORT"
  printf '"download_url":%s,' "$(frp_jstr "$FRP_DOWNLOAD_URL")"
  printf '"download_sha256":%s,' "$(frp_jstr "$FRP_DOWNLOAD_SHA256")"
  printf '"binary_builtin":%s,' "$(frp_jbool "${FRP_BIN_BUILTIN:-0}")"
  printf '"binary_status":%s,' "$(frp_jstr "$FRP_BIN_STATUS")"
  printf '"binary_path":%s,' "$(frp_jstr "$FRP_BIN")"
  printf '"binary_version":%s,' "$(frp_jstr "$_fsj_ver")"
  printf '"binary_size":%s,' "$_fsj_size"
  _fsj_gz_size=0
  [ -n "${FRP_BIN_GZ:-}" ] && [ -f "$FRP_BIN_GZ" ] && _fsj_gz_size=$(wc -c < "$FRP_BIN_GZ" 2>/dev/null | tr -d ' ')
  case "$_fsj_gz_size" in ''|*[!0-9]*) _fsj_gz_size=0 ;; esac
  _fsj_data_free=$(df -k "$FRP_DIR_RESOLVED" 2>/dev/null | awk 'NR==2{print $4}')
  case "$_fsj_data_free" in ''|*[!0-9]*) _fsj_data_free=0 ;; esac
  _fsj_compact=""
  [ -f "$FRP_DIR_RESOLVED/.compact_state" ] && _fsj_compact=$(head -1 "$FRP_DIR_RESOLVED/.compact_state" 2>/dev/null)
  printf '"binary_compressed":%s,' "$(frp_jbool "${FRP_BIN_COMPRESSED:-0}")"
  printf '"binary_gz_size":%s,' "$_fsj_gz_size"
  printf '"data_free_kb":%s,' "$_fsj_data_free"
  printf '"compact_state":%s,' "$(frp_jstr "$_fsj_compact")"
  printf '"arch":%s,' "$(frp_jstr "${_fsj_arch%%|*}")"
  printf '"arch_hint":%s,' "$(frp_jstr "${_fsj_arch#*|}")"
  printf '"running":%s,' "$(frp_jbool "$_fsj_running")"
  if [ "$_fsj_running" = "1" ]; then printf '"pid":%s,' "$_fsj_pid"; else printf '"pid":null,'; fi
  if [ "$_fsj_conn" = "unknown" ]; then printf '"connected":null,'; else printf '"connected":%s,' "$_fsj_conn"; fi
  printf '"restart_needed":%s,' "$(frp_jbool "$(frp_restart_needed)")"
  printf '"log_file":%s,' "$(frp_jstr "$FRP_LOG_FILE")"
  printf '"last_error":%s,' "$(frp_jstr "$_fsj_err")"
  _fsj_lan=$(frp_lan_ip)
  printf '"preset_baked":%s,' "$([ -f "$FRP_PRESET_FILE" ] && echo true || echo false)"
  printf '"auth_ready":%s,' "$(frp_auth_ready && echo true || echo false)"
  printf '"lan_ip":%s,' "$(frp_jstr "$_fsj_lan")"
  printf '"lan_web_url":%s,' "$(frp_jstr "$([ -n "$_fsj_lan" ] && printf 'http://%s/' "$_fsj_lan")")"
  printf '"remote_web_url":%s,' "$(frp_jstr "$([ -n "$FRP_SERVER_ADDR" ] && [ "$FRP_WEB_REMOTE_PORT" != "0" ] && printf 'http://%s:%s/' "$FRP_SERVER_ADDR" "$FRP_WEB_REMOTE_PORT")")"
  printf '"ssh_cmd":%s,' "$(frp_jstr "$([ -n "$FRP_SERVER_ADDR" ] && [ "$FRP_SSH_REMOTE_PORT" != "0" ] && printf 'ssh -p %s root@%s' "$FRP_SSH_REMOTE_PORT" "$FRP_SERVER_ADDR")")"
  printf '"log_tail":[%s]' "$(frp_log_tail_json "$FRP_LOG_FILE" 30)"
  printf '}'
}

frp_reply_ok() { # <message> [backup_file]
  frp_load
  start_json
  printf '{"ok":true,"message":%s,"data":%s' "$(frp_jstr "$1")" "$(frp_status_json)"
  if [ -n "${2:-}" ]; then printf ',"backup_file":%s' "$(frp_jstr "$2")"; fi
  printf '}\n'
}

# ---------- compact: plain frpc -> frpc.gz (frees ~2MB of /data) ----------
frp_compact_state() { # <msg>
  frp_paths
  printf '%s\n' "$1" > "$FRP_DIR_RESOLVED/.compact_state" 2>/dev/null
}
frp_compact_worker() {
  trap '' HUP
  frp_load
  frp_paths
  _fcw_plain="$FRP_DIR_RESOLVED/frpc"
  _fcw_gz="$FRP_DIR_RESOLVED/frpc.gz"
  if [ ! -f "$_fcw_plain" ]; then
    if [ -f "$_fcw_gz" ]; then frp_compact_state "done: 已是压缩安装（frpc.gz），无需处理"
    else frp_compact_state "failed: 未找到 frpc 二进制"; fi
    return 0
  fi
  frp_compact_state "running: 正在压缩 frpc（隧道将短暂中断后自动恢复）"
  _fcw_ver=$(frp_binary_version "$_fcw_plain")
  _fcw_tmpgz="/tmp/frpc.gz.compact.$$"
  _fcw_tmpbin="/tmp/frpc.compact.$$"
  rm -f "$_fcw_tmpgz" "$_fcw_tmpbin"
  if ! gzip -c "$_fcw_plain" > "$_fcw_tmpgz" 2>/dev/null || ! gzip -t "$_fcw_tmpgz" 2>/dev/null; then
    rm -f "$_fcw_tmpgz"
    frp_compact_state "failed: 压缩失败，原 frpc 未动"
    return 1
  fi
  if ! gzip -dc "$_fcw_tmpgz" > "$_fcw_tmpbin" 2>/dev/null || ! chmod 755 "$_fcw_tmpbin" 2>/dev/null \
      || [ "$(frp_binary_version "$_fcw_tmpbin")" != "$_fcw_ver" ]; then
    rm -f "$_fcw_tmpgz" "$_fcw_tmpbin"
    frp_compact_state "failed: 压缩包校验失败，原 frpc 未动"
    return 1
  fi
  rm -f "$_fcw_tmpbin"
  _fcw_gz_size=$(wc -c < "$_fcw_tmpgz" 2>/dev/null | tr -d ' ')
  _fcw_stage="$FRP_DIR_RESOLVED/.frpc.gz.install.$$"
  if ! cp "$_fcw_tmpgz" "$_fcw_stage" 2>/dev/null; then
    # ENOSPC (expected: gz ~4.9MB > free ~3.3MB): the verified gz
    # is safe in tmpfs, so drop the plain binary and retry. The
    # running frpc keeps its inode until the restart below.
    rm -f "$_fcw_stage" "$_fcw_plain" "$_fcw_plain.prev"
    # Running frpc holds the deleted plain inode, so its UBIFS space
    # is NOT freed until it exits (verified on device 2026-12-25:
    # cp still ENOSPC). Stop frpc first; this worker is detached and
    # survives the tunnel drop, gz is safe in tmpfs, restart below
    # unpacks frpc.gz. If cp still fails, restore from tmpfs gz.
    [ -x "$FRP_INIT" ] && "$FRP_INIT" stop >/dev/null 2>&1
    kill $(cat "$FRP_DIR_RESOLVED/frpc.pid" 2>/dev/null) 2>/dev/null
    sleep 2; sync 2>/dev/null
    if ! cp "$_fcw_tmpgz" "$_fcw_stage" 2>/dev/null; then
      gzip -dc "$_fcw_tmpgz" > "$FRP_TMP_BIN" 2>/dev/null; chmod 755 "$FRP_TMP_BIN" 2>/dev/null
      [ -x "$FRP_INIT" ] && "$FRP_INIT" start >/dev/null 2>&1
      rm -f "$_fcw_stage"
      frp_compact_state "failed: 写入 frpc.gz 失败，压缩包保留在 $_fcw_tmpgz，请勿重启并联系维护"
      return 1
    fi
  fi
  mv -f "$_fcw_stage" "$_fcw_gz" 2>/dev/null
  rm -f "$_fcw_plain" "$_fcw_plain.prev" "$FRP_TMP_BIN.gzstamp"
  sync 2>/dev/null
  _fcw_now=$(wc -c < "$_fcw_gz" 2>/dev/null | tr -d ' ')
  if [ "$_fcw_now" != "$_fcw_gz_size" ] || ! frp_unpack_gz "$_fcw_gz"; then
    frp_compact_state "failed: frpc.gz 落盘校验失败，压缩包保留在 $_fcw_tmpgz"
    return 1
  fi
  rm -f "$_fcw_tmpgz"
  frp_compact_state "done: 已压缩为 frpc.gz（$((_fcw_gz_size / 1048576))MB），正在重启 frpc"
  if [ -x "$FRP_INIT" ]; then "$FRP_INIT" restart >/dev/null 2>&1
  else frp_do_restart >/dev/null 2>&1; fi
  frp_compact_state "done: 已压缩为 frpc.gz（$((_fcw_gz_size / 1048576))MB），frpc 已重启"
  return 0
}

# ---------- API handlers (called from cgi-bin/api) ----------
frp_h_status() {
  frp_load
  start_json
  printf '{"ok":true,"data":%s}\n' "$(frp_status_json)"
}

frp_h_save() {
  if [ "$METHOD" != "POST" ]; then err_only "保存 FRP 配置必须使用 POST"; return; fi
  frp_load
  # present-field updates; absent = keep current effective value
  if _fh_v=$(fval server_addr); then FRP_SERVER_ADDR=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval server_port); then FRP_SERVER_PORT=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval auth_method); then FRP_AUTH_METHOD=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval user); then FRP_USER=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval client_id); then FRP_CLIENT_ID=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval oidc_audience); then FRP_OIDC_AUDIENCE=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval oidc_scope); then FRP_OIDC_SCOPE=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval oidc_token_endpoint_url); then FRP_OIDC_TOKEN_ENDPOINT_URL=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval proxy_name); then FRP_PROXY_NAME=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval web_proxy_name); then FRP_WEB_PROXY_NAME=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval ssh_proxy_name); then FRP_SSH_PROXY_NAME=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval web_local_ip); then FRP_WEB_LOCAL_IP=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval web_local_port); then FRP_WEB_LOCAL_PORT=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval web_remote_port); then FRP_WEB_REMOTE_PORT=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval ssh_local_ip); then FRP_SSH_LOCAL_IP=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval ssh_local_port); then FRP_SSH_LOCAL_PORT=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval ssh_remote_port); then FRP_SSH_REMOTE_PORT=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval download_url); then FRP_DOWNLOAD_URL=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval download_sha256); then FRP_DOWNLOAD_SHA256=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval log_level); then FRP_LOG_LEVEL=$(frp_trim "$_fh_v"); fi
  if _fh_v=$(fval enabled); then
    FRP_ENABLED=$(frp_bool_norm "$(frp_trim "$_fh_v")")
    [ "$FRP_ENABLED" = "invalid" ] && { err_only "enabled 必须是 0/1"; return; }
  fi
  if _fh_v=$(fval autostart); then
    FRP_AUTOSTART=$(frp_bool_norm "$(frp_trim "$_fh_v")")
    [ "$FRP_AUTOSTART" = "invalid" ] && { err_only "autostart 必须是 0/1"; return; }
  fi
  # enabled=0 is explicit: autostart=1 must not silently rewrite it
  # back to enabled (boot/maintain respect enabled, see frp_do_start)
  # secrets: empty / "****" = keep; clear_*=1 = clear
  if _fh_v=$(fval token); then
    _fh_v=$(frp_trim "$_fh_v")
    [ -n "$_fh_v" ] && [ "$_fh_v" != "****" ] && FRP_TOKEN="$_fh_v"
  fi
  if _fh_v=$(fval client_secret); then
    _fh_v=$(frp_trim "$_fh_v")
    [ -n "$_fh_v" ] && [ "$_fh_v" != "****" ] && FRP_CLIENT_SECRET="$_fh_v"
  fi
  [ "$(fval clear_token 2>/dev/null)" = "1" ] && FRP_TOKEN=""
  [ "$(fval clear_client_secret 2>/dev/null)" = "1" ] && FRP_CLIENT_SECRET=""
  # normalise ports before validation/storage
  for _fh_p in FRP_SERVER_PORT FRP_WEB_LOCAL_PORT FRP_WEB_REMOTE_PORT FRP_SSH_LOCAL_PORT FRP_SSH_REMOTE_PORT; do
    eval "_fh_v=\$$_fh_p"
    case "$_fh_v" in ''|*[!0-9]*) err_only "端口必须是数字"; return ;; esac
    eval "$_fh_p=\$(frp_norm_uint \"\$_fh_v\")"
  done
  _fh_strict=0
  [ "$FRP_ENABLED" = "1" ] && _fh_strict=1
  frp_validate "$_fh_strict" || { err_only "$FRP_ERR"; return; }

  frp_ensure_dir
  _fh_locked=0
  if command -v conf_atomic_lock >/dev/null 2>&1; then
    if conf_atomic_lock "$FRP_CONF"; then
      CONF_ATOMIC_OWNER=$$; export CONF_ATOMIC_OWNER; _fh_locked=1
    else
      err_only "FRP 配置正被其他操作占用，请稍后重试"
      return
    fi
  fi
  # Regenerate+verify the toml BEFORE persisting frp.conf: previously
  # a verify failure left conf=new / toml=old, so the next start
  # regenerated the same broken toml and the tunnel stayed down.
  _fh_rc=0
  frp_regenerate || _fh_rc=1
  if [ "$_fh_rc" = "0" ]; then
    frp_write_conf || _fh_rc=1
  fi
  [ "$_fh_locked" = "1" ] && conf_atomic_unlock
  if [ "$_fh_rc" != "0" ]; then
    err_only "${FRP_ERR:-保存 FRP 配置失败（写入 $FRP_DIR_RESOLVED 出错）}"
    return
  fi
  # readback verification
  _fh_rb_addr=$(frp_conf_get "$FRP_CONF" server_addr)
  _fh_rb_port=$(frp_conf_get "$FRP_CONF" server_port)
  _fh_rb_proxy=$(frp_conf_get "$FRP_CONF" proxy_name)
  _fh_rb_en=$(frp_conf_get "$FRP_CONF" enabled)
  _fh_rb_auto=$(frp_conf_get "$FRP_CONF" autostart)
  if [ "$_fh_rb_addr" != "$FRP_SERVER_ADDR" ] || [ "$_fh_rb_port" != "$FRP_SERVER_PORT" ] \
     || [ "$_fh_rb_proxy" != "$FRP_PROXY_NAME" ] \
     || [ "$_fh_rb_en" != "$FRP_ENABLED" ] || [ "$_fh_rb_auto" != "$FRP_AUTOSTART" ]; then
    err_only "保存后回读不一致（地址/端口/代理名/开关），请重试"
    return
  fi
  _fh_msg="FRP 配置已保存（$FRP_CONF，已生成 frpc.toml/frpc.ini）"
  [ -n "$FRP_BACKUP_FILE" ] && _fh_msg="$_fh_msg；原 frpc.toml 已备份到 $FRP_BACKUP_FILE"
  if [ "$FRP_TOML_CHANGED" = "1" ] && [ -n "$(frp_running_pid)" ]; then
    printf '%s\n' "$(frp_running_pid)" > "$FRP_DIR_RESOLVED/.restart_needed" 2>/dev/null
    _fh_msg="$_fh_msg；frpc 正在运行，新配置需重启 frpc 后生效"
  fi
  frp_reply_ok "$_fh_msg" "$FRP_BACKUP_FILE"
}

frp_h_action() { # $1 start|stop|restart
  if [ "$METHOD" != "POST" ]; then err_only "FRP $1 必须使用 POST"; return; fi
  case "$1" in
    start) frp_do_start ;;
    stop) frp_do_stop ;;
    restart) frp_do_restart ;;
    *) err_only "未知 FRP 动作: $1"; return ;;
  esac
  if [ $? -ne 0 ]; then err_only "${FRP_ERR:-FRP $1 失败}"; return; fi
  frp_reply_ok "$FRP_MSG"
}

frp_h_compact() {
  if [ "$METHOD" != "POST" ]; then err_only "压缩 frpc 必须使用 POST"; return; fi
  frp_load; frp_paths
  if [ -n "$FRP_USR_BIN" ] && [ -x "$FRP_USR_BIN" ]; then
    frp_reply_ok "固件已内置 frpc（$FRP_USR_BIN），不占 /data 空间，无需压缩"; return
  fi
  if [ ! -f "$FRP_DIR_RESOLVED/frpc" ]; then
    if [ -f "$FRP_DIR_RESOLVED/frpc.gz" ]; then
      frp_reply_ok "已是压缩安装（frpc.gz），无需处理"; return
    fi
    err_only "未找到 frpc 二进制，无需压缩"; return
  fi
  case "$(head -1 "$FRP_DIR_RESOLVED/.compact_state" 2>/dev/null)" in
    running:*) err_only "压缩正在进行中，请稍后刷新状态"; return ;;
  esac
  frp_compact_state "running: 正在压缩 frpc（隧道将短暂中断后自动恢复）"
  # Detached: gzip takes ~20s and the frpc restart drops this very
  # tunnel, so the HTTP reply must not wait for the worker.
  ( trap '' HUP; frp_compact_worker ) </dev/null >/tmp/frp_compact.log 2>&1 &
  frp_reply_ok "已开始压缩 frpc 为 frpc.gz（约 1 分钟，隧道短暂中断后自动恢复，刷新状态看结果）"
}

frp_h_download() {
  if [ "$METHOD" != "POST" ]; then err_only "下载 frpc 必须使用 POST"; return; fi
  _fhd_url=""; _fhd_force=0; _fhd_sha=""
  if _fhd_v=$(fval download_url); then _fhd_url="$_fhd_v"; fi
  if _fhd_v=$(fval download_sha256); then _fhd_sha="$_fhd_v"; fi
  [ "$(fval force 2>/dev/null)" = "1" ] && _fhd_force=1
  frp_do_download "$_fhd_url" "$_fhd_force" "$_fhd_sha"
  if [ $? -ne 0 ]; then err_only "${FRP_ERR:-下载 frpc 失败}"; return; fi
  frp_reply_ok "$FRP_MSG"
}
