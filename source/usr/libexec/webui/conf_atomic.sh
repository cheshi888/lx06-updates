#!/bin/sh
# LX06 v6: atomic config writes (tmp + sync + rename + sync dir).
# Source this file; functions:
#   atomic_write_file <file>        stdin -> file, atomically
#   conf_set_atomic <file> <k> <v>  replace/add KEY=VALUE, whole file atomic
#   conf_get_atomic <file> <k> [default]
# Concurrent writers are serialised with flock on <file>.lock (fd 8).
# NOTE: fd 8 is used here, fd 9 is reserved for tas_lock (I2C).

conf_atomic_lock() {
  # $1 = target file
  [ "${CONF_ATOMIC_HELD:-0}" = "1" ] && return 0
  _cal_lock="$1.lock"
  mkdir -p "$(dirname "$1")" 2>/dev/null
  exec 8>"$_cal_lock" 2>/dev/null || return 1
  _cal_n=0
  while ! flock -n 8 2>/dev/null; do
    _cal_n=$((_cal_n + 1))
    [ "$_cal_n" -ge 50 ] && { exec 8>&-; return 1; }
    sleep 0.1 2>/dev/null || sleep 1
  done
  CONF_ATOMIC_HELD=1
  export CONF_ATOMIC_HELD
  return 0
}

conf_atomic_unlock() {
  [ "${CONF_ATOMIC_HELD:-0}" = "1" ] || return 0
  # Only the process that took the lock may release it; children that
  # inherited CONF_ATOMIC_HELD=1 must not unlock the parent's fd.
  [ "${CONF_ATOMIC_OWNER:-}" = "$$" ] || return 0
  flock -u 8 2>/dev/null
  exec 8>&-
  CONF_ATOMIC_HELD=0
  export CONF_ATOMIC_HELD
  return 0
}

atomic_write_file() {
  _awf="$1"
  [ -n "$_awf" ] || return 1
  mkdir -p "$(dirname "$_awf")" 2>/dev/null
  _awf_tmp="$_awf.tmp.$$"
  # preserve the target mode (a 600 secret conf must not become 644
  # via tmp+rename); create the tmp with that mode before writing
  _awf_mode=$(${LX_STAT:-/usr/libexec/webui/busybox stat} -c %a "$_awf" 2>/dev/null)
  case "$_awf_mode" in ''|*[!0-9]*) _awf_mode=644 ;; esac
  : > "$_awf_tmp" 2>/dev/null && chmod "$_awf_mode" "$_awf_tmp" 2>/dev/null \
    || { rm -f "$_awf_tmp"; return 1; }
  cat > "$_awf_tmp" 2>/dev/null || { rm -f "$_awf_tmp"; return 1; }
  sync "$_awf_tmp" 2>/dev/null || sync 2>/dev/null
  mv -f "$_awf_tmp" "$_awf" 2>/dev/null || { rm -f "$_awf_tmp"; return 1; }
  sync "$(dirname "$_awf")" 2>/dev/null || sync 2>/dev/null
  return 0
}

conf_get_atomic() {
  _cg_v=""
  [ -f "$1" ] && _cg_v=$(sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1)
  [ -n "$_cg_v" ] && printf '%s' "$_cg_v" || printf '%s' "$3"
}

conf_set_atomic() {
  _cs_f="$1"; _cs_k="$2"; _cs_v="$3"
  case "$_cs_k" in ''|*[!A-Za-z0-9_]*) return 1 ;; esac
  _cs_v=$(printf '%s' "$_cs_v" | tr -d '\r\n')
  _cs_own=0
  if [ "${CONF_ATOMIC_HELD:-0}" != "1" ]; then
    conf_atomic_lock "$_cs_f" || return 1
    CONF_ATOMIC_OWNER=$$
    export CONF_ATOMIC_OWNER
    _cs_own=1
  fi
  _cs_rc=0
  {
    if [ -f "$_cs_f" ]; then
      grep -v "^${_cs_k}=" "$_cs_f" 2>/dev/null
    fi
    printf '%s=%s\n' "$_cs_k" "$_cs_v"
  } | atomic_write_file "$_cs_f" || _cs_rc=1
  [ "$_cs_own" = "1" ] && conf_atomic_unlock
  return $_cs_rc
}

# conf_merge_atomic <file> : stdin KEY=VALUE lines merged in ONE atomic write
conf_merge_atomic() {
  _cm_f="$1"
  _cm_new=$(cat)
  _cm_own=0
  if [ "${CONF_ATOMIC_HELD:-0}" != "1" ]; then
    conf_atomic_lock "$_cm_f" || return 1
    CONF_ATOMIC_OWNER=$$
    export CONF_ATOMIC_OWNER
    _cm_own=1
  fi
  _cm_rc=0
  {
    if [ -f "$_cm_f" ]; then
      # drop keys that are being replaced
      _cm_keys=$(printf '%s\n' "$_cm_new" | sed -n 's/^\([A-Za-z0-9_]*\)=.*/\1/p')
      _cm_pat=""
      for _cm_k in $_cm_keys; do _cm_pat="${_cm_pat:+$_cm_pat|}^${_cm_k}="; done
      if [ -n "$_cm_pat" ]; then
        grep -vE "$_cm_pat" "$_cm_f" 2>/dev/null
      else
        cat "$_cm_f" 2>/dev/null
      fi
    fi
    printf '%s\n' "$_cm_new"
  } | atomic_write_file "$_cm_f" || _cm_rc=1
  [ "$_cm_own" = "1" ] && conf_atomic_unlock
  return $_cm_rc
}
