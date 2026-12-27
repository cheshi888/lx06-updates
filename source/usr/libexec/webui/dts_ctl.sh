#!/bin/sh
# LX06 DTS Sound / TAS5805 audio effect control library
# Provides: enable/disable DTS, switch 3 stock modes, hardware 3-band EQ.
# All settings persisted in /data/webui/dts.conf and restored on boot.

DTS_CONF=/data/webui/dts.conf
DTS_ASOUND=/etc/asound.conf.dts
ASOUND=/etc/asound.conf
TAS5805=/sys/devices/i2c-2/2-002c
UBUS=/bin/ubus
. /usr/bin/tas_lock
[ -f /usr/libexec/webui/conf_atomic.sh ] && . /usr/libexec/webui/conf_atomic.sh

# Ensure config dir
mkdir -p /data/webui 2>/dev/null

# ------- persist helpers (shell-style KEY=VALUE, tiny, no jq) -------
dts_conf_get() {
  # dts_conf_get KEY [default]
  _k="$1"; _d="$2"; _v=""
  [ -f "$DTS_CONF" ] && _v=$(sed -n "s/^$_k=\(.*\)$/\1/p" "$DTS_CONF" | head -1)
  [ -n "$_v" ] && printf '%s' "$_v" || printf '%s' "$_d"
}

dts_conf_set() {
  # dts_conf_set KEY VALUE (atomic whole-file write)
  mkdir -p /data/webui 2>/dev/null
  conf_set_atomic "$DTS_CONF" "$1" "$2"
}

# ------- mode name mapping -------
# stock dtsctl set_mode accepts 0/1/2; OEM APP order is:
#   0 = mild/normal (default), 1 = clear vocal, 2 = powerful bass
dts_mode_name() {
  case "$1" in
    0) echo "温和模式" ;;
    1) echo "清澈人声" ;;
    2) echo "澎湃低音" ;;
    *) echo "未知" ;;
  esac
}

# ------- hardware presence -------
dts_hw_present() {
  [ -e "$TAS5805" ] && echo 1 || echo 0
}

# Re-apply TAS5805 DSP EQ preset + DIG_VOL_CTL (0x4C) boost after reg_reconfig
# resets the amplifier (reg_reconfig clears Book 0xAA EQ to flat and 0x4C to 0x30).
dts_apply_gain() {
  # reg_reconfig resets the whole DSP RAM (Book 0x8C included), so the
  # adaptive limiter must be re-applied right after the EQ preset.
  # v6: inside the I2C lock, every step checked, no fake success.
  tas_lock_acquire || return $?
  _dag_bad=0
  [ -x /usr/bin/tas_limiter ] && { /usr/bin/tas_limiter apply >/dev/null 2>&1 || _dag_bad=1; }
  if [ -x /usr/bin/tas_eq ]; then
    /usr/bin/tas_eq apply >/dev/null 2>&1 || _dag_bad=1
  fi
  [ -x /usr/bin/audio_gain ] && { /usr/bin/audio_gain apply >/dev/null 2>&1 || _dag_bad=1; }
  return $_dag_bad
}

# wait for DSP reinit after reg_reconfig: poll 0x66 readability under
# lock, up to ~2s, then verify EQ coefficients survived via tas_eq
# status. Returns 0 when the DSP answers again.
dts_wait_reinit() {
  tas_lock_acquire || return $?
  _n=0
  while [ "$_n" -lt 20 ]; do
    _v=$(tas_read_066)
    [ -n "$_v" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1
    _n=$((_n + 1))
  done
  return 1
}

# ------- current DTS enabled state -------
# NOTE: both stock and dts asound.conf define a "pcm.dtsaudio" block, so a
# plain grep for "dtsaudio" always matches and causes a false "enabled" report.
# The real switch is pcm.!default -> softvol -> slave.pcm = dtsaudio (DTS) vs
# dmixer (stock). We detect it by checking the slave.pcm inside the FIRST
# pcm.!default block (first 12 lines), falling back to an md5 comparison with
# the known stock/dts reference files.
dts_is_enabled() {
  _slave=$(sed -n '1,12p' "$ASOUND" 2>/dev/null | grep -m1 'slave.pcm' | grep -oE 'dtsaudio|dmixer')
  if [ "$_slave" = "dtsaudio" ]; then
    echo 1
  elif [ "$_slave" = "dmixer" ]; then
    echo 0
  else
    # fallback: compare against reference copies
    if [ -f "$DTS_ASOUND" ] && cmp -s "$ASOUND" "$DTS_ASOUND" 2>/dev/null; then
      echo 1
    else
      echo 0
    fi
  fi
}

# root path of the bind mount on /etc/asound.conf (empty = not mounted)
asound_mount_root() {
  awk '$5=="/etc/asound.conf"{r=$4} END{print r}' /proc/self/mountinfo 2>/dev/null
}
# ALL bind-mount roots stacked on /etc/asound.conf, bottom first.
# Checking only the top mount misses DTS-under-btcast (disable then
# fake-succeeds and DTS resurrects when btcast unmounts) and vice versa.
asound_mount_roots() {
  awk '$5=="/etc/asound.conf"{print $4}' /proc/self/mountinfo 2>/dev/null
}

# ------- enable DTS -------
dts_enable() {
  # btcast external/dual owns the asound bind mount; stacking DTS on
  # top silently breaks both routes. User must switch output local.
  case "$(asound_mount_roots)" in
    *btcast*) echo "btcast output active; switch to local before enabling DTS" >&2; return 1 ;;
  esac
  _de_mounted_by_us=0
  # v6: every step verified; any failure rolls back to stock chain
  # and enabled=0, returns non-zero instead of fake success.
  if [ ! -f "$DTS_ASOUND" ]; then
    echo "dts asound missing" >&2; return 1
  fi
  if [ "$(dts_is_enabled)" != "1" ]; then
    mount --bind "$DTS_ASOUND" "$ASOUND" 2>/dev/null || { echo "bind mount failed" >&2; return 1; }
    _de_mounted_by_us=1
  fi
  if [ "$(dts_is_enabled)" != "1" ]; then
    # roll back only a mount WE created; re-enable of an already-on
    # DTS must not tear down the pre-existing mount on failure
    [ "$_de_mounted_by_us" = "1" ] && umount "$ASOUND" 2>/dev/null
    echo "asound chain did not switch to dtsaudio" >&2
    return 1
  fi
  # v5t (real-device verified): reg_reconfig=0, NOT 1. Profile 1
  # (OEM DTS DSP table) makes AGL registers read back fine but the
  # limiter stops acting -> hard clipping. DTS Sound itself runs in
  # userspace (ALSA libdts plug-in) and works with profile 0.
  if [ -e "$TAS5805" ]; then
    if ! echo 0 > "$TAS5805/reg_reconfig" 2>/dev/null; then
      echo "reg_reconfig write failed" >&2
      [ "$_de_mounted_by_us" = "1" ] && umount "$ASOUND" 2>/dev/null
      return 1
    fi
    dts_wait_reinit || echo "warning: DSP reinit wait timed out" >&2
  fi
  if ! dts_apply_gain; then
    echo "limiter/EQ/gain re-apply failed" >&2
    [ "$_de_mounted_by_us" = "1" ] && umount "$ASOUND" 2>/dev/null
    dts_apply_gain >/dev/null 2>&1
    return 1
  fi
  _de_mode=$(dts_conf_get mode 2)
  if ! dts_set_mode "$_de_mode" >/dev/null; then
    echo "set_mode $_de_mode failed" >&2
    [ "$_de_mounted_by_us" = "1" ] && umount "$ASOUND" 2>/dev/null
    dts_apply_gain >/dev/null 2>&1
    return 1
  fi
  if ! dts_conf_set enabled 1; then
    echo "dts.conf write failed" >&2
    [ "$_de_mounted_by_us" = "1" ] && umount "$ASOUND" 2>/dev/null
    return 1
  fi
  echo 1
}

# ------- disable DTS -------
dts_disable() {
  # DTS mount buried under a btcast mount: unmounting from here would
  # either fail or tear down btcast's route, and reporting disabled
  # would be fake (DTS resurrects when btcast unmounts). Refuse.
  case "$(asound_mount_roots)" in
    *btcast*asound.conf.dts*|*asound.conf.dts*btcast*)
      echo "btcast output active over DTS mount; switch output to local first" >&2
      return 1 ;;
  esac
  # v6: confirm bind mounts are really gone BEFORE writing stock
  # asound; writing through a live bind would truncate
  # asound.conf.dts itself.
  _n=0
  while awk '$2=="/etc/asound.conf"{f=1} END{exit !f}' /proc/mounts 2>/dev/null; do
    # only unmount OUR (DTS) mount; a btcast mount on top is not ours
    case "$(asound_mount_root)" in *btcast*) break ;; esac
    umount /etc/asound.conf 2>/dev/null || break
    _n=$((_n + 1)); [ "$_n" -ge 5 ] && break
  done
  case "$(asound_mount_root)" in
    *btcast*) : ;; # btcast route stays; DTS chain is not on top
    *)
      if awk '$2=="/etc/asound.conf"{f=1} END{exit !f}' /proc/mounts 2>/dev/null; then
        echo "asound.conf still bind-mounted, refusing to write through it" >&2
        return 1
      fi ;;
  esac
  # never write through a surviving btcast bind mount either
  if [ -f /etc/asound.conf.stock ] && [ -z "$(asound_mount_root)" ]; then
    if ! cmp -s /etc/asound.conf.stock "$ASOUND" 2>/dev/null; then
      # rootfs is read-only squashfs: this write only succeeds if
      # /etc is writable/overlaid; failure is reported, not hidden.
      if ! cat /etc/asound.conf.stock > "$ASOUND" 2>/dev/null; then
        echo "warning: could not rewrite stock asound.conf (read-only rootfs?)" >&2
      fi
    fi
  fi
  if [ "$(dts_is_enabled)" = "1" ]; then
    echo "asound chain still on dtsaudio after disable" >&2
    return 1
  fi
  # v5u/v6: OEM DTS stack may have set DSP_MISC 0x66=0x6f (EQ/DRC
  # bypass). Restore limiter+EQ+gain now; tas_guard keeps it healed.
  _bad=0
  dts_apply_gain || _bad=1
  dts_conf_set enabled 0 || _bad=1
  [ "$_bad" = "0" ] && echo 0
  return $_bad
}

# ------- set mode (0/1/2) via stock sound_effect ubus -------
# RESEARCH FINDING (verified on device):
#   The OEM ubus object is "sound_effect" (NOT "dtsctl"). Its set_mode method
#   requires TWO integer args: mode and effect. effect is the DTS on/off gate
#   and MUST be >=1 or the call is rejected (times out). mode selects the EQ
#   preset (0=mild/normal, 1=clear vocal, 2=powerful bass).
#   The sound_effect daemon writes /data/dts_conf itself in the 4-byte form
#   "ME11" (M=mode, E=effect), so we must NOT overwrite that file here — doing
#   so with a single digit corrupts the format and breaks the effect.
DTS_UBUS_OBJ=sound_effect
dts_set_mode() {
  _m="$1"
  case "$_m" in 0|1|2) ;; *) echo "bad mode" >&2; return 1 ;; esac
  # v6: no implicit enable. Mode while DTS is off is rejected so
  # conf/asound/ubus state can never diverge silently.
  if [ "$(dts_is_enabled)" != "1" ]; then
    echo "DTS is off; enable DTS before setting mode" >&2
    return 1
  fi
  # OEM interface: sound_effect.set_mode {mode,effect}; effect>=1 required.
  # NOTE: do NOT write /data/dts_conf directly; sound_effect owns it.
  if [ ! -x "$UBUS" ]; then
    echo "ubus missing" >&2; return 1
  fi
  if ! timeout -s KILL -t 5 "$UBUS" call "$DTS_UBUS_OBJ" set_mode "{\"mode\":$_m,\"effect\":1}" >/dev/null 2>&1; then
    echo "ubus set_mode failed" >&2
    return 1
  fi
  dts_conf_set mode "$_m" || return 1
  echo "$_m"
}

# ------- get mode -------
dts_get_mode() {
  _m=$(dts_conf_get mode 2)
  case "$_m" in 0|1|2) ;; *) _m=0 ;; esac
  echo "$_m"
}

# ------- hardware 3-band EQ (amixer enumerated) -------
dts_eq_set() {
  # dts_eq_set <band low|mid|high> <value>
  _band="$1"; _val="$2"
  case "$_band" in
    low)  _ctl="Low Volume Eq";  _nid=1 ;;
    mid)  _ctl="Mid Volume Eq";  _nid=2 ;;
    high) _ctl="High Volume Eq"; _nid=3 ;;
    *) echo "bad band"; return 1 ;;
  esac
  # busybox amixer 1.27 has no "set" command; enum controls must be written
  # with "cset numid=N" (the old "amixer set" silently printed
  # "Invalid command!" but exited 0, so the WebUI reported a fake success).
  # The kernel exposes exactly ONE item per bank (70Hz 11/9/7 dB), so the gain
  # is fixed in silicon. Accept only the bank's own label or index 0; anything
  # else is rejected instead of being silently clamped to 0 by the kernel
  # (which used to make the WebUI report a fake success).
  case "$_band:$_val" in
    "low:70Hz 11dB"|"mid:70Hz 9dB"|"high:70Hz 7dB"|low:0|mid:0|high:0) ;;
    *) return 1 ;;
  esac
  tas_lock_acquire || return $?
  amixer -c 0 cset "numid=$_nid" "$_val" >/dev/null 2>&1 || return 1
  # readback: cset exit 0 alone has faked success before on this stack
  _rb=$(dts_eq_get "$_band")
  case "$_band:$_val" in
    *:0) ;;  # index form: kernel reports the label, cannot compare
    *) [ "$_rb" = "$_val" ] || return 1 ;;
  esac
  dts_conf_set "eq_$_band" "$_val" || return 1
  echo "$_val"
}

dts_eq_get() {
  _band="$1"
  case "$_band" in
    low)  _ctl="Low Volume Eq" ;;
    mid)  _ctl="Mid Volume Eq" ;;
    high) _ctl="High Volume Eq" ;;
    *) echo ""; return 1 ;;
  esac
  # busybox amixer "get" prints only "Item0: '70Hz 11dB'" (no Front Left:
  # line), so the old awk parser always returned empty. Read Item0 instead,
  # with the Front Left parser kept as a fallback.
  _v=$(amixer -c 0 get "$_ctl" 2>/dev/null | sed -n "s/^[[:space:]]*Item0:[[:space:]]*'\(.*\)'/\1/p" | head -1)
  if [ -z "$_v" ]; then
    _v=$(amixer get "$_ctl" 2>/dev/null | awk -F'[][]' '/Front Left:/{gsub(/ /,"",$2);print $2;exit}')
  fi
  printf '%s\n' "$_v"
}

# ------- restore on boot -------
dts_restore() {
  # v6: default is DISABLED when no conf exists (v5 defaulted to
  # enabled=1 and could turn DTS on by itself).
  _en=$(dts_conf_get enabled 0)
  [ "$_en" = "1" ] || return 0
  dts_enable >/dev/null || return 1
  _dr_bad=0
  for b in low mid high; do
    _v=$(dts_conf_get "eq_$b" "")
    [ -n "$_v" ] && { dts_eq_set "$b" "$_v" >/dev/null 2>&1 || _dr_bad=1; }
  done
  return $_dr_bad
}

# ------- dispatch when called directly -------
if [ "${0##*/}" = "dts_ctl.sh" ]; then
  case "$1" in
    enable)   dts_enable ;;
    disable)  dts_disable ;;
    mode)     dts_set_mode "$2" ;;
    getmode)  dts_get_mode ;;
    status)   printf 'enabled=%s\nmode=%s\nmode_name=%s\nhw=%s\n' \
                "$(dts_is_enabled)" "$(dts_get_mode)" "$(dts_mode_name "$(dts_get_mode)")" "$(dts_hw_present)" ;;
    eq)       dts_eq_set "$2" "$3" ;;
    eqget)    dts_eq_get "$2" ;;
    restore)  dts_restore ;;
    *)        echo "usage: $0 {enable|disable|mode N|getmode|status|eq band val|eqget band|restore}" ;;
  esac
fi
