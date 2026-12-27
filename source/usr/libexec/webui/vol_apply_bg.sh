#!/bin/sh
# LX06 volume fast-path background applier (single-flight).
# args: <vol> <req> <prev_player_vol> <cap>
# The CGI already issued one player_set_volume and returned immediately.
# This script does the slow parts: read-back repair, btcast sync,
# children-cap clamp and true-mute flag. Latest desired value always wins.
_vol=${1:-}
case "$_vol" in ''|*[!0-9]*) exit 0 ;; esac  # no-arg call must never set a volume (10 was debug-only)
[ "$_vol" -gt 100 ] && _vol=100
_prev=${3:-}
_cap=${4:-}
D=/tmp/lx06_vol_desired
L=/tmp/lx06_vol_bg.lock

printf '%s\n' "$_vol" > "$D.tmp.$$" 2>/dev/null && mv -f "$D.tmp.$$" "$D" 2>/dev/null
mkdir "$L" 2>/dev/null || exit 0   # another applier is running; desired is updated
trap 'rmdir "$L" 2>/dev/null' EXIT INT TERM 2>/dev/null || true

_pv() {
  timeout -s KILL -t 1 ubus call mediaplayer player_get_play_status '{}' 2>/dev/null \
    | tr -d '\\\n\t\r ' | sed -n 's/.*"volume":\([-0-9]*\).*/\1/p'
}
_raw() { amixer get "$1" 2>/dev/null | awk '/Front Left:/{print $3; exit}'; }
_cfg() { sed -n "s/^$1=//p" /data/webui/btcast/btcast.conf 2>/dev/null | head -1; }
_cfg_set() { # key value, flock -n polling (busybox flock has no -w)
  mkdir -p /data/webui/btcast 2>/dev/null || return 1
  exec 7>>/data/webui/btcast/.conf.lock 2>/dev/null || return 1
  _n=0
  while ! flock -n 7 2>/dev/null; do
    _n=$((_n + 1)); [ "$_n" -ge 30 ] && { exec 7>&-; return 1; }
    sleep 0.1 2>/dev/null || sleep 1
  done
  _t=/data/webui/btcast/btcast.conf.tmp.$$
  { [ -f /data/webui/btcast/btcast.conf ] && grep -v "^$1=" /data/webui/btcast/btcast.conf 2>/dev/null
    printf '%s=%s\n' "$1" "$2"; } > "$_t" 2>/dev/null \
    && mv -f "$_t" /data/webui/btcast/btcast.conf 2>/dev/null
  sync /data/webui/btcast/btcast.conf 2>/dev/null || sync 2>/dev/null
  flock -u 7 2>/dev/null; exec 7>&-
}

_i=0
while [ "$_i" -lt 4 ]; do
  _v=$(cat "$D" 2>/dev/null)
  case "$_v" in ''|*[!0-9]*) _v=$_vol ;; esac
  # 1) apply the desired value (the CGI no longer calls ubus), then repair
  # applied-but-slow mediaplayer with a second attempt if needed
  timeout -s KILL -t 1 ubus call mediaplayer player_set_volume "{\"volume\":$_v,\"media\":\"common\"}" >/dev/null 2>&1
  _rc=$?
  # only read back when the set timed out (mediaplayer often applies the
  # volume but answers late); skip the extra ubus round-trip on success
  if [ "$_rc" != "0" ]; then
    _cur=$(_pv)
    if [ "$_cur" != "$_v" ] && ! { [ "$_v" = "0" ] && [ -n "$_cur" ] && [ "$_cur" -le 6 ] 2>/dev/null; }; then
      timeout -s KILL -t 1 ubus call mediaplayer player_set_volume "{\"volume\":$_v,\"media\":\"common\"}" >/dev/null 2>&1
    fi
  fi
  # 2) external speaker follows main volume
  if [ "$(_cfg sync_vol)" = "1" ]; then
    amixer sset btcastvol "$_v%" >/dev/null 2>&1
    _cfg_set vol "$_v"
  fi
  # 3) children cap: mediaplayer rewrites raw values non-linearly
  if [ -n "$_cap" ]; then
    _cr=$(( _cap * 255 / 100 ))
    for _mx in mysoftvol notifyvol bluetooth btcastvol; do
      _c=$(_raw "$_mx")
      case "$_c" in ''|*[!0-9]*) continue ;; esac
      [ "$_c" -gt "$_cr" ] && amixer sset "$_mx" "$_cr" >/dev/null 2>&1
    done
  fi
  # 4) true mute / unmute flag
  if [ "$_v" = "0" ]; then
    [ -z "$_prev" ] && _prev=$(cat /data/webui/volume_muted 2>/dev/null)
    case "$_prev" in ''|*[!0-9]*) _prev=10 ;; esac
    printf '%s\n' "$_prev" > /data/webui/volume_muted 2>/dev/null
    amixer sset mysoftvol 0 >/dev/null 2>&1
  else
    rm -f /data/webui/volume_muted 2>/dev/null
  fi
  _i=$((_i + 1))
  [ "$(cat "$D" 2>/dev/null)" = "$_v" ] && break
  sleep 0.15 2>/dev/null || sleep 1
done
rmdir "$L" 2>/dev/null
# v8.3: release the authoritative desired-volume marker only if no
# newer write replaced it while this applier was running
set -- $(cat /tmp/lx06_vol_state 2>/dev/null)
[ "${1:-}" = "$_v" ] && rm -f /tmp/lx06_vol_state 2>/dev/null
