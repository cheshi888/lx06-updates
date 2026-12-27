#!/bin/sh
# ============================================================
# LX06 v5k network helpers: static IP (safe override) + IP notification
# Config: /data/webui/net.conf
# Used by: /bin/simple_dhcp.sh hook, /usr/bin/ip_notify, webui cgi-bin/api
# ============================================================

NET_CONF="${NET_CONF:-/data/webui/net.conf}"
NET_LAST_IP_FILE="${NET_LAST_IP_FILE:-/data/webui/net_last_ip}"
[ -f /usr/libexec/webui/auth.sh ] && . /usr/libexec/webui/auth.sh

net_default_conf() {
  printf '%s\n' "notify_tts=1"
  printf '%s\n' "notify_boot=1"
  printf '%s\n' "announce_web=1"
  printf '%s\n' "web_port=80"
  printf '%s\n' "webhook_url="
  printf '%s\n' "static_enabled=0"
  printf '%s\n' "static_ip="
  printf '%s\n' "static_netmask=255.255.255.0"
  printf '%s\n' "static_gateway="
  printf '%s\n' "static_dns="
}

net_ensure_conf() {
  mkdir -p "$(dirname "$NET_CONF")" 2>/dev/null
  # webhook_url may embed a secret token: keep the conf private
  [ -f "$NET_CONF" ] && chmod 600 "$NET_CONF" 2>/dev/null
  if [ ! -f "$NET_CONF" ]; then
    net_default_conf > "$NET_CONF" 2>/dev/null
  fi
  # migrate missing keys
  for _nv in "notify_tts=1" "notify_boot=1" "announce_web=1" "web_port=80" "webhook_url=" "static_enabled=0" "static_ip=" "static_netmask=255.255.255.0" "static_gateway=" "static_dns="; do
    _nk="${_nv%%=*}"
    if ! grep -q "^${_nk}=" "$NET_CONF" 2>/dev/null; then
      printf '%s\n' "$_nv" >> "$NET_CONF" 2>/dev/null
    fi
  done
}

net_cfg() {
  [ -f "$NET_CONF" ] || return 0
  sed -n "s/^$1=//p" "$NET_CONF" 2>/dev/null | head -1
}

# net_conf_save <notify_tts> <notify_boot> <webhook_url> <static_enabled> <static_ip> <mask> <gw> <dns> [announce_web] [web_port]
# announce_web/web_port default to the existing conf values so the 8-arg
# Web save path never drops them.
net_conf_save() {
  # v6 SSRF: refuse private/loopback webhook targets (allowlist exempt)
  if [ -n "$3" ] && command -v url_guard >/dev/null 2>&1 && ! url_guard "$3"; then
    return 1
  fi
  net_ensure_conf
  _aw="${9:-$(net_cfg announce_web)}"
  case "$_aw" in 0) ;; *) _aw=1 ;; esac
  _wp="${10:-$(net_cfg web_port)}"
  case "$_wp" in ''|*[!0-9]*) _wp=80 ;; esac
  if [ "$_wp" -lt 1 ] || [ "$_wp" -gt 65535 ]; then _wp=80; fi
  _t="$NET_CONF.tmp.$$"
  _s1=$(printf '%s' "$1" | tr -d '\r\n'); _s2=$(printf '%s' "$2" | tr -d '\r\n')
  _s3=$(printf '%s' "$3" | tr -d '\r\n'); _s4=$(printf '%s' "$4" | tr -d '\r\n')
  _s5=$(printf '%s' "$5" | tr -d '\r\n'); _s6=$(printf '%s' "$6" | tr -d '\r\n')
  _s7=$(printf '%s' "$7" | tr -d '\r\n'); _s8=$(printf '%s' "$8" | tr -d '\r\n')
  {
    printf 'notify_tts=%s\n' "$_s1"
    printf 'notify_boot=%s\n' "$_s2"
    printf 'announce_web=%s\n' "$_aw"
    printf 'web_port=%s\n' "$_wp"
    printf 'webhook_url=%s\n' "$_s3"
    printf 'static_enabled=%s\n' "$_s4"
    printf 'static_ip=%s\n' "$_s5"
    printf 'static_netmask=%s\n' "$_s6"
    printf 'static_gateway=%s\n' "$_s7"
    printf 'static_dns=%s\n' "$_s8"
  } > "$_t" 2>/dev/null && chmod 600 "$_t" 2>/dev/null && mv -f "$_t" "$NET_CONF" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 1; }
  sync "$NET_CONF" 2>/dev/null || sync 2>/dev/null
  return 0
}

net_valid_ip() {
  # empty input: awk sees no record and exits 0, so guard explicitly
  # (otherwise "" validates, net_web_url returns http:/// and an
  # enabled-but-empty static IP slips through the Web save check)
  [ -n "$1" ] || return 1
  printf '%s' "$1" | awk -F. 'NF==4 { for (i=1; i<=4; i++) { if ($i !~ /^[0-9]+$/ || $i+0 < 0 || $i+0 > 255) exit 1 } exit 0 } { exit 1 }'
}

net_valid_netmask() { # contiguous mask, /8../30 (host bits must exist)
  net_valid_ip "$1" || return 1
  printf '%s' "$1" | awk -F. '{ v=$1*16777216+$2*65536+$3*256+$4;
    bits=0; x=v; while (x>0) { bits+=x%2; x=int(x/2) }
    if (bits<8 || bits>30) exit 1
    # contiguous: v must equal top-bits mask
    m=0; for (i=0;i<bits;i++) m+=2^(31-i)
    exit (v==m) ? 0 : 1 }'
}

net_valid_dns_list() { # space/comma separated IPv4 list
  _dl=$(printf '%s' "$1" | tr ',' ' ')
  [ -z "$_dl" ] && return 0
  for _d in $_dl; do
    net_valid_ip "$_d" || return 1
  done
  return 0
}

# net_same_subnet <ip> <netmask> <ref_ip> : 0 if same IPv4 subnet
net_same_subnet() {
  net_valid_ip "$1" && net_valid_ip "$2" && net_valid_ip "$3" || return 1
  awk -v a="$1" -v m="$2" -v b="$3" 'BEGIN{
    split(a, x, "."); split(m, y, "."); split(b, z, ".")
    A = x[1]*16777216 + x[2]*65536 + x[3]*256 + x[4]
    B = z[1]*16777216 + z[2]*65536 + z[3]*256 + z[4]
    bits = 0
    for (i = 1; i <= 4; i++) {
      v = y[i] + 0
      while (v > 0) { bits += v % 2; v = int(v / 2) }
    }
    if (bits <= 0) exit 1
    size = 2 ^ (32 - bits)
    exit (int(A / size) == int(B / size)) ? 0 : 1
  }'
}

net_current_ip() {
  _cip=$(ip -4 addr show wlan0 2>/dev/null | awk '/inet /{ split($2, a, "/"); print a[1]; exit }')
  if [ -z "$_cip" ]; then
    _cip=$(ifconfig wlan0 2>/dev/null | awk '/inet addr:/{ split($2, a, ":"); print a[2]; exit }')
  fi
  printf '%s' "$_cip"
}

net_current_gw() {
  _cgw=$(ip route 2>/dev/null | awk '/^default/{ print $3; exit }')
  if [ -z "$_cgw" ]; then
    _cgw=$(route -n 2>/dev/null | awk '$1=="0.0.0.0"{ print $2; exit }')
  fi
  printf '%s' "$_cgw"
}

net_mac() {
  _nm=$(cat /sys/class/net/wlan0/address 2>/dev/null | tr -d ' \r\n')
  [ -z "$_nm" ] && _nm=$(ifconfig wlan0 2>/dev/null | awk '/HWaddr|ether/{print $5; exit}')
  printf '%s' "$_nm"
}

net_hostname() {
  _nh=$(hostname 2>/dev/null | tr -d '\r\n')
  [ -z "$_nh" ] && _nh=$(cat /proc/sys/kernel/hostname 2>/dev/null | tr -d '\r\n')
  printf '%s' "$_nh"
}

# Convert IPv4 to Chinese spoken digits, e.g. 192.168.1.107 -> 一九二点一六八点一点一零七
net_ip_words() {
  printf '%s' "$1" | LC_ALL=C awk '
    BEGIN {
      d[0]="零"; d[1]="一"; d[2]="二"; d[3]="三"; d[4]="四";
      d[5]="五"; d[6]="六"; d[7]="七"; d[8]="八"; d[9]="九";
    }
    {
      s = $0; out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == ".") out = out "点"
        else if (c ~ /[0-9]/) out = out d[c + 0]
      }
      printf "%s", out
    }'
}

# Web后台 port from net.conf (web_port, default/invalid -> 80)
net_web_port() {
  _nwp=$(net_cfg web_port)
  case "$_nwp" in ''|*[!0-9]*) _nwp=80 ;; esac
  if [ "$_nwp" -lt 1 ] || [ "$_nwp" -gt 65535 ]; then _nwp=80; fi
  printf '%s' "$_nwp"
}

# net_web_url [ip] : http://<ip>/ or http://<ip>:<port>/ (port omitted on 80).
# Empty output when no usable IP is known.
net_web_url() {
  _nwu_ip="${1:-$(net_current_ip)}"
  net_valid_ip "$_nwu_ip" || return 0
  _nwu_port=$(net_web_port)
  if [ "$_nwu_port" = "80" ]; then
    printf 'http://%s/' "$_nwu_ip"
  else
    printf 'http://%s:%s/' "$_nwu_ip" "$_nwu_port"
  fi
}

# Spoken form of the Web后台 address, e.g. 一九二点一六八点一点一零
# or with a non-80 port: 一九二点一六八点一点一零冒号八零八零
net_web_words() { # $1 = ip
  _nww=$(net_ip_words "$1")
  _nww_port=$(net_web_port)
  if [ "$_nww_port" != "80" ]; then
    _nww="${_nww}冒号$(net_ip_words "$_nww_port")"
  fi
  printf '%s' "$_nww"
}

# net_announce_text [ip] [boot|query] : shared TTS text for ip_notify
# (boot/IP-change) and the local voice query in ai_lib.
#   boot : 已联网，后台地址是…，浏览器打开即可登录
#          (announce_web=0 -> legacy 已联网，IP地址是…)
#   query: 我的IP地址是…，后台地址是…，浏览器打开即可登录
#          (explicit question: always includes the Web address)
# No usable IP: boot prints nothing; query explains not networked yet.
net_announce_text() {
  _nat_ip="${1:-$(net_current_ip)}"
  _nat_mode="${2:-boot}"
  case "$_nat_ip" in ''|0.0.0.0|169.254.*)
    [ "$_nat_mode" = "query" ] && printf '%s' "我还没有联网，暂时没有IP地址，请先帮我配网"
    return 0 ;;
  esac
  net_valid_ip "$_nat_ip" || {
    [ "$_nat_mode" = "query" ] && printf '%s' "我还没有联网，暂时没有IP地址，请先帮我配网"
    return 0
  }
  _nat_words=$(net_ip_words "$_nat_ip")
  if [ "$_nat_mode" = "query" ]; then
    printf '我的IP地址是%s，后台地址是%s，浏览器打开即可登录' \
      "$_nat_words" "$(net_web_words "$_nat_ip")"
  elif [ "$(net_cfg announce_web)" = "0" ]; then
    printf '已联网，IP地址是%s' "$_nat_words"
  else
    printf '已联网，后台地址是%s，浏览器打开即可登录' "$(net_web_words "$_nat_ip")"
  fi
}

# Called from /bin/simple_dhcp.sh setup_interface: apply optional static IP
# only when the static address is in the same subnet as the DHCP lease/router,
# so moving to another Wi-Fi/network never loses connectivity.
net_dhcp_static_override() {
  _if="$1"; _dip="$2"; _ddns="$3"; _drouter="$4"
  case "$_if" in wlan*) ;; *) return 0 ;; esac
  net_ensure_conf
  [ "$(net_cfg static_enabled)" = "1" ] || { rm -f /tmp/net_static_applied /tmp/net_static_skip 2>/dev/null; return 0; }
  _sip=$(net_cfg static_ip)
  _smask=$(net_cfg static_netmask); [ -z "$_smask" ] && _smask=255.255.255.0
  _sgw=$(net_cfg static_gateway); [ -z "$_sgw" ] && _sgw="$_drouter"
  _sdns=$(net_cfg static_dns | tr ',' ' ')
  net_valid_ip "$_sip" || { echo "invalid static_ip" > /tmp/net_static_skip 2>/dev/null; return 0; }
  net_valid_netmask "$_smask" || { echo "invalid netmask" > /tmp/net_static_skip 2>/dev/null; return 0; }
  case "$_sip" in 0.*|127.*|169.254.*|10.0.0.1|22[4-9].*|2[3-9][0-9].*)
    echo "static_ip not usable: $_sip" > /tmp/net_static_skip 2>/dev/null; return 0 ;;
  esac
  if [ -n "$_sgw" ]; then
    net_valid_ip "$_sgw" || { echo "invalid gateway" > /tmp/net_static_skip 2>/dev/null; return 0; }
    [ "$_sgw" = "$_sip" ] && { echo "static_ip equals gateway" > /tmp/net_static_skip 2>/dev/null; return 0; }
    net_same_subnet "$_sip" "$_smask" "$_sgw" || { echo "gateway not in static subnet" > /tmp/net_static_skip 2>/dev/null; return 0; }
  fi
  _ref="$_dip"
  [ -z "$_ref" ] && _ref="$_drouter"
  [ -z "$_ref" ] && _ref=$(net_current_ip)
  [ -z "$_ref" ] && return 0
  if ! net_same_subnet "$_sip" "$_smask" "$_ref"; then
    echo "subnet_mismatch: static $_sip not in same subnet as $_ref" > /tmp/net_static_skip 2>/dev/null
    logger -t net_lib "skip static IP $_sip (reference $_ref subnet mismatch)" 2>/dev/null
    return 0
  fi
  _IFC="${NET_IFCONFIG:-/sbin/ifconfig}"
  _RT="${NET_ROUTE:-route}"
  "$_IFC" "$_if" "$_sip" netmask "$_smask" >/dev/null 2>&1 || "$_IFC" "$_if" "$_sip" 2>/dev/null
  _nowip=$(net_current_ip)
  if [ "$_nowip" != "$_sip" ]; then
    echo "apply failed: wanted $_sip, interface has ${_nowip:-none}" > /tmp/net_static_skip 2>/dev/null
    logger -t net_lib "static IP apply failed (wanted $_sip got ${_nowip:-none})" 2>/dev/null
    return 0
  fi
  if [ -n "$_sgw" ] && net_valid_ip "$_sgw"; then
    while "$_RT" del default gw 0.0.0.0 dev "$_if" >/dev/null 2>&1; do :; done
    "$_RT" add default gw "$_sgw" dev "$_if" >/dev/null 2>&1
  fi
  if [ -n "$_sdns" ]; then
    _rtmp="/tmp/resolv.conf.auto.tmp"
    : > "$_rtmp" 2>/dev/null
    for _s in $_sdns; do printf 'nameserver %s\n' "$_s" >> "$_rtmp" 2>/dev/null; done
    cp -f "$_rtmp" /tmp/resolv.conf.auto 2>/dev/null
    _dpid=$(cat /var/run/dnsmasq.pid 2>/dev/null)
    [ -n "$_dpid" ] && kill -HUP "$_dpid" 2>/dev/null
  fi
  rm -f /tmp/net_static_skip 2>/dev/null
  printf '%s|%s|%s|%s|%s\n' "$_sip" "$_smask" "$_sgw" "$_sdns" "$(date +%s 2>/dev/null)" > /tmp/net_static_applied 2>/dev/null
  logger -t net_lib "applied static IP $_sip mask $_smask gw $_sgw (dhcp ref $_ref)" 2>/dev/null
  return 0
}

# Immediate apply after Web save (called via background helper script).
net_apply_now() {
  net_ensure_conf
  if [ "$(net_cfg static_enabled)" != "1" ]; then
    rm -f /tmp/net_static_applied /tmp/net_static_skip 2>/dev/null
    return 0
  fi
  _cur=$(net_current_ip)
  _gw=$(net_current_gw)
  [ -z "$_cur" ] && return 0
  # no current gateway: pass empty through instead of inventing the
  # current IP as gateway (that installs a bogus default route)
  net_dhcp_static_override wlan0 "$_cur" "" "$_gw"
  return 0
}
