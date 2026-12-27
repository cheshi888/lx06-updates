#!/bin/sh
# LX06 v6.6 features3 backend (batch 2, items 2.1-2.11). Source this file.
# Unified interface (all print one JSON object), same style as features2:
#   features3_status_json
#   features3_config_get <feature>
#   features3_config_set <feature> k=v [k=v...]   (validated, atomic, readback)
#   features3_action <feature> <action> [args...]
#   features3_daemon                              (periodic worker)
# Config: $F3_DIR/<feature>.conf (default /data/webui/features3), every
# feature defaults to enabled=0, secrets are masked in config_get.
# Failures are explicit JSON errors, never fake success.
#
# Device binary reality (checked in rootfs-v6): NO sherpa-onnx, NO
# librespot, NO squeezelite, NO piper, NO baresip, NO ffmpeg/sox/opus.
# Present: arecord, aplay, nc, curl, wget, amixer, ubus, audio_arbiter.
#  - Missing binaries report code=binary_missing + install_hint +
#    preset download URL; user can drop an armv7 binary on NAS
#    ($nas_dir/bin/<name>), in $F3_TMP/features3/bin, on PATH, or set
#    binary_path. download_binary fetches binary_url into tmpfs.
#  - Mic tap: pcm.mico_record (plug -> dsnoop hw:0,3, 8ch) is the preset
#    mic_device. Coexistence with stock wake word is UNVERIFIED on
#    device; capture failure is reported, never hidden.
#  - Models/recordings live on NAS (preset /mnt/nas/lx06/...); when
#    nas_require_mount=1 and the path is not on a mounted fs, the
#    action fails with nas_not_mounted instead of falling back to
#    /data (only ~3.4M free there).
#  - Resource guard: MemAvailable pre-check (min_free_mb per feature),
#    RSS cap enforced by daemon (rss_cap_mb), cache caps on tmpfs,
#    /data free-space floor before any /data write.
#  - announce/MQTT reuse features2_lib.sh when present (announce_event,
#    f2_mqtt_publish); absent broker/lib is reported, not faked.

F3_DIR="${F3_DIR:-/data/webui/features3}"
F3_TMP="${F3_TMP:-/tmp}"
F3_DATA="${F3_DATA:-/data/webui}"
F3_FEATURES="wakeword voicecmd hasat spotify squeeze roomcal offlinetts voicemail soundlevel tonedetect sip"
F3_FEATURES2_LIB="${F3_FEATURES2_LIB:-/usr/libexec/webui/features2_lib.sh}"
F3_FEATURES_LIB="${F3_FEATURES_LIB:-/usr/libexec/webui/features_lib.sh}"
F3_MEMINFO="${F3_MEMINFO:-/proc/meminfo}"
F3_MOUNTS="${F3_MOUNTS:-/proc/mounts}"
F3_PROC="${F3_PROC:-/proc}"
F3_ARBITER="${F3_ARBITER:-audio_arbiter}"
F3_DATA_FLOOR_KB="${F3_DATA_FLOOR_KB:-1024}"

f3_ensure() { mkdir -p "$F3_DIR" "$F3_TMP/features3" 2>/dev/null; }
f3_now() { date +%s 2>/dev/null; }
f3_log() { mkdir -p "$F3_TMP/features3" 2>/dev/null; logger -t lx06-features3 "$1" 2>/dev/null; printf '%s %s\n' "$(f3_now)" "$1" >> "$F3_TMP/features3/features3.log" 2>/dev/null; }
f3_jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n\t' '   '; }
f3_bool() { [ "$1" = "1" ] && printf 'true' || printf 'false'; }
f3_ok() { printf '{"ok":true,"message":"%s","data":%s}\n' "$(f3_jesc "$1")" "${2:-null}"; }
f3_err() { printf '{"ok":false,"error":"%s","code":"%s"}\n' "$(f3_jesc "$1")" "${2:-error}"; return 1; }
# Readiness self-check: ok=true only means the check ran. The verdict is
# data.readiness: ready | degraded | not_ready, with data.missing[] and a
# Chinese message naming what is missing. Never a bare "readiness ok".
# Usage: f3_readiness <level> <feature-label> <missing-csv> <data-json-no-braces>
f3_readiness() {
  _f3rl="$1"; _f3rlabel="$2"; _f3rmiss="$3"; _f3rdata="$4"
  _f3rmj="[]"
  if [ -n "$_f3rmiss" ]; then
    _f3rmj="[$(printf '%s' "$_f3rmiss" | awk -F, '{for(i=1;i<=NF;i++){gsub(/"/,"",$i); printf "%s\"%s\"",(i>1?",":""),$i}}')]"
  fi
  case "$_f3rl" in
    ready) _f3rmsg="自检就绪：$_f3rlabel 依赖齐全，可以启动" ;;
    degraded) _f3rmsg="自检降级可用：$_f3rlabel 缺 $_f3rmiss，核心功能仍可用（见详情）" ;;
    *) _f3rl=not_ready; _f3rmsg="自检未就绪：$_f3rlabel 缺 $_f3rmiss，现在启动会失败" ;;
  esac
  f3_ok "$_f3rmsg" "{\"readiness\":\"$_f3rl\",\"missing\":$_f3rmj,$_f3rdata}"
}
f3_is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) [ "${#1}" -le 10 ] ;; esac; }
f3_is_num() { printf '%s' "$1" | grep -qE '^-?[0-9]+(\.[0-9]+)?$'; }
f3_in_range() { f3_is_num "$1" && awk -v v="$1" -v a="$2" -v b="$3" 'BEGIN{exit !(v>=a && v<=b)}'; }
f3_have() { command -v "$1" >/dev/null 2>&1; }
f3_timeout() {
  _f3tos="$1"; shift
  if timeout -t 1 true 2>/dev/null; then timeout -t "$_f3tos" "$@"; else timeout "$_f3tos" "$@"; fi
}
f3_feature_ok() { case " $F3_FEATURES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

f3_conf() { printf '%s/%s.conf' "$F3_DIR" "$1"; }
f3_get() { # <feature> <key> [default]
  _f3gv=""; [ -f "$(f3_conf "$1")" ] && _f3gv=$(sed -n "s/^$2=//p" "$(f3_conf "$1")" 2>/dev/null | head -1)
  if [ -n "$_f3gv" ]; then printf '%s' "$_f3gv"; else printf '%s' "${3:-}"; fi
}
f3_set_raw() { # <feature> <key> <value> atomic + readback; conf chmod 600
  case "$2" in ''|*[!A-Za-z0-9_]*) return 1 ;; esac
  f3_ensure; _f3srf=$(f3_conf "$1"); _f3srv=$(printf '%s' "$3" | tr -d '\r\n')
  _f3srt="$_f3srf.tmp.$$"
  : > "$_f3srt" 2>/dev/null && chmod 600 "$_f3srt" 2>/dev/null || return 1
  # serialize read-modify-write across CGI/daemon/parallel writers
  exec 8>"$_f3srf.lock" 2>/dev/null || return 1
  _fl_n=0
  while ! flock -n 8 2>/dev/null; do
    _fl_n=$((_fl_n + 1))
    if [ "$_fl_n" -ge 50 ]; then exec 8>&-; return 1; fi
    sleep 0.1 2>/dev/null || sleep 1
  done
  { [ -f "$_f3srf" ] && grep -v "^$2=" "$_f3srf" 2>/dev/null; printf '%s=%s\n' "$2" "$_f3srv"; } > "$_f3srt" 2>/dev/null \
    && chmod 600 "$_f3srt" 2>/dev/null && mv -f "$_f3srt" "$_f3srf" 2>/dev/null
  _f3src=$?
  [ "$_f3src" = "0" ] && { sync "$_f3srf" 2>/dev/null || sync 2>/dev/null; }
  [ "$_f3src" = "0" ] && [ "$(f3_get "$1" "$2")" = "$_f3srv" ]; _f3src=$?
  [ "$_f3src" = "0" ] || rm -f "$_f3srt" 2>/dev/null
  flock -u 8 2>/dev/null; exec 8>&-
  return $_f3src
}
f3_enabled() { [ "$(f3_get "$1" enabled 0)" = "1" ]; }
f3_state_get() { _f3sgv=""; [ -f "$F3_TMP/features3/$1.state" ] && _f3sgv=$(sed -n "s/^$2=//p" "$F3_TMP/features3/$1.state" 2>/dev/null | head -1); printf '%s' "${_f3sgv:-${3:-}}"; }
f3_state_set() {
  f3_ensure; _f3ssf="$F3_TMP/features3/$1.state"; _f3sst="$_f3ssf.tmp.$$"
  { [ -f "$_f3ssf" ] && grep -v "^$2=" "$_f3ssf" 2>/dev/null; printf '%s=%s\n' "$2" "$(printf '%s' "$3" | tr -d '\r\n')"; } > "$_f3sst" 2>/dev/null \
    && mv -f "$_f3sst" "$_f3ssf" 2>/dev/null || { rm -f "$_f3sst" 2>/dev/null; return 1; }
  [ "$(f3_state_get "$1" "$2")" = "$3" ]
}
f3_pid_alive() {
  _f3p=$(cat "$1" 2>/dev/null); case "$_f3p" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$_f3p" 2>/dev/null || return 1; printf '%s' "$_f3p"
}
f3_pidfile() { printf '%s/features3/%s.pid' "$F3_TMP" "$1"; }
f3_line_count() { [ -f "$1" ] && wc -l < "$1" 2>/dev/null | tr -d ' ' || printf '0'; }
f3_running_pid() { f3_pid_alive "$(f3_pidfile "$1")"; }
f3_rss_mb() { # <pid> -> MB or empty
  _f3rss=$(awk '/^VmRSS:/{print $2}' "$F3_PROC/$1/status" 2>/dev/null)
  case "$_f3rss" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' $((_f3rss / 1024))
}

# ---- resource guards ----
f3_mem_available_mb() {
  _f3ma=$(awk '/^MemAvailable:/{print $2}' "$F3_MEMINFO" 2>/dev/null)
  case "$_f3ma" in ''|*[!0-9]*) printf '0'; return 1 ;; esac
  printf '%s' $((_f3ma / 1024))
}
f3_guard_mem() { # <feature> -> 0 ok else prints reason
  _f3need=$(f3_cfg "$1" min_free_mb); case "$_f3need" in ''|*[!0-9]*) _f3need=30 ;; esac
  _f3avail=$(f3_mem_available_mb)
  [ "$_f3avail" -ge "$_f3need" ] || { printf 'low_memory: MemAvailable %sMB < required %sMB for %s' "$_f3avail" "$_f3need" "$1"; return 1; }
  return 0
}
f3_free_kb() { # <path> (nearest existing ancestor)
  _f3fp="$1"
  while [ -n "$_f3fp" ] && [ ! -d "$_f3fp" ]; do _f3fp=$(dirname "$_f3fp"); done
  [ -n "$_f3fp" ] || _f3fp=/
  _f3fk=$(df -k "$_f3fp" 2>/dev/null | awk 'NR==2{print $4}')
  case "$_f3fk" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$_f3fk" ;; esac
}
f3_guard_data() { # refuse /data writes when nearly full
  _f3df=$(f3_free_kb "$F3_DIR")
  [ "$_f3df" -gt "$F3_DATA_FLOOR_KB" ] || { printf 'data_full: %sKB free under %s (floor %sKB)' "$_f3df" "$F3_DIR" "$F3_DATA_FLOOR_KB"; return 1; }
  return 0
}
f3_mount_fstype() { # <path> -> fstype of longest matching mountpoint
  awk -v p="$1" 'BEGIN{best=""; bl=-1}
    { mp=$2; gsub(/\\040/," ",mp)
      if(mp=="/" || p==mp || substr(p,1,length(mp)+1)==mp"/")
        if(length(mp)>bl){bl=length(mp); best=$3} }
    END{print best}' "$F3_MOUNTS" 2>/dev/null
}
f3_is_mounted_fs() { # <path> 0 if on non-rootfs mounted fs (NAS/tmpfs/...)
  _f3fst=$(f3_mount_fstype "$1")
  case "$_f3fst" in ''|rootfs|overlay|ubifs|jffs2|squashfs) return 1 ;; *) return 0 ;; esac
}
f3_guard_nas() { # <feature> <dir> -> 0 ok else prints reason
  _f3gnd="$2"
  case "$_f3gnd" in /data|/data/*)
    printf 'refusing /data for bulk storage: %s (use NAS or tmpfs)' "$_f3gnd"; return 1 ;; esac
  if [ "$(f3_cfg "$1" nas_require_mount)" = "1" ] && ! f3_is_mounted_fs "$_f3gnd"; then
    printf 'nas_not_mounted: %s is not on a mounted NAS/tmpfs filesystem (mount NAS first, or set nas_require_mount=0 if this path is really network storage)' "$_f3gnd"
    return 1
  fi
  mkdir -p "$_f3gnd" 2>/dev/null || { printf 'cannot create dir: %s' "$_f3gnd"; return 1; }
  [ -w "$_f3gnd" ] || { printf 'dir not writable: %s' "$_f3gnd"; return 1; }
  return 0
}
f3_dir_mb() { _f3dm=$(du -sm "$1" 2>/dev/null | awk '{print $1}'); case "$_f3dm" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$_f3dm" ;; esac; }
f3_guard_cache() { # <feature> <dir> <cap_mb>: tmpfs-or-NAS + cap purge
  _f3gcd="$2"; _f3cap="$3"
  case "$_f3gcd" in /data|/data/*) printf 'cache must not live on /data: %s' "$_f3gcd"; return 1 ;; esac
  mkdir -p "$_f3gcd" 2>/dev/null || { printf 'cannot create cache dir: %s' "$_f3gcd"; return 1; }
  _f3sz=$(f3_dir_mb "$_f3gcd")
  if [ "$_f3sz" -gt "$_f3cap" ]; then
    # purge oldest files until under cap (cache is disposable by design)
    find "$_f3gcd" -type f 2>/dev/null | while IFS= read -r _f3cf; do
      printf '%s %s\n' "$(${LX_STAT:-/usr/libexec/webui/busybox stat} -c %Y "$_f3cf" 2>/dev/null || echo 0)" "$_f3cf"
    done | sort -n | cut -d' ' -f2- | head -200 | while IFS= read -r _f3cf; do
      [ "$(f3_dir_mb "$_f3gcd")" -le "$_f3cap" ] && break
      rm -f "$_f3cf" 2>/dev/null
    done
    _f3sz=$(f3_dir_mb "$_f3gcd")
    [ "$_f3sz" -le "$_f3cap" ] || { printf 'cache_over_cap: %sMB > %sMB in %s and purge failed' "$_f3sz" "$_f3cap" "$_f3gcd"; return 1; }
    f3_log "$1 cache purged to ${_f3sz}MB (cap ${_f3cap}MB)"
  fi
  return 0
}

# ---- binary resolution / download ----
f3_bin() { # <feature> -> path or empty. Order: binary_path, PATH,
  # $F3_TMP/features3/bin, NAS bin dirs next to model/dir config.
  _f3bp=$(f3_cfg "$1" binary_path)
  if [ -n "$_f3bp" ]; then [ -x "$_f3bp" ] && { printf '%s' "$_f3bp"; return 0; }; return 1; fi
  _f3bn=$(f3_cfg "$1" binary_name)
  [ -n "$_f3bn" ] || return 1
  _f3found=$(command -v "$_f3bn" 2>/dev/null)
  [ -n "$_f3found" ] && { printf '%s' "$_f3found"; return 0; }
  for _f3cand in "/data/webui/services/bin/$_f3bn" "$F3_TMP/features3/bin/$_f3bn" "/mnt/nas/lx06/bin/$_f3bn" \
                 "$(dirname "$(f3_cfg "$1" model_dir)")/bin/$_f3bn"; do
    [ -x "$_f3cand" ] && { printf '%s' "$_f3cand"; return 0; }
  done
  # wakeword/voicecmd accept either sherpa alsa or plain spotter build
  case "$1" in wakeword|voicecmd)
    for _f3alt in sherpa-onnx-keyword-spotter sherpa-onnx-keyword-spotter-alsa; do
      _f3found=$(command -v "$_f3alt" 2>/dev/null)
      [ -n "$_f3found" ] && { printf '%s' "$_f3found"; return 0; }
      [ -x "$F3_TMP/features3/bin/$_f3alt" ] && { printf '%s' "$F3_TMP/features3/bin/$_f3alt"; return 0; }
      [ -x "/mnt/nas/lx06/bin/$_f3alt" ] && { printf '%s' "/mnt/nas/lx06/bin/$_f3alt"; return 0; }
    done ;;
  esac
  return 1
}
f3_missing_json() { # <feature> -> error JSON for missing binary
  _f3bn=$(f3_cfg "$1" binary_name); _f3url=$(f3_cfg "$1" binary_url)
  printf '{"ok":false,"error":"binary_missing: %s not found (not in rootfs; drop an aarch64 build on NAS /mnt/nas/lx06/bin/, set binary_path, or download_binary from a direct file URL)","code":"binary_missing","data":{"feature":"%s","binary_name":"%s","binary_url":"%s","install_hint":"preset URL is the upstream releases page; pick the linux aarch64 asset (本机 aarch64 静态构建优先，见服务页一键安装), or build on NAS and copy to /mnt/nas/lx06/bin/%s"}}\n' \
    "$(f3_jesc "$_f3bn")" "$1" "$(f3_jesc "$_f3bn")" "$(f3_jesc "$_f3url")" "$(f3_jesc "$_f3bn")"
  return 1
}
f3_download() { # <url> <dest_file> <cap_mb> -> 0 ok (size readback)
  _f3durl="$1"; _f3ddest="$2"; _f3dcap="$3"
  case "$_f3durl" in http://*|https://*|file://*) ;; *)
    printf 'download_url_not_direct: %s (set a direct file URL first)' "$_f3durl"; return 1 ;; esac
  case "$_f3durl" in */releases|*/releases/)
    printf 'download_url_not_direct: %s is a releases page, not a file (pick the linux aarch64 asset (本机 aarch64 静态构建优先，见服务页一键安装) URL)' "$_f3durl"; return 1 ;; esac
  mkdir -p "$(dirname "$_f3ddest")" 2>/dev/null
  _f3dtmp="$_f3ddest.dl.$$"; rm -f "$_f3dtmp"
  if f3_have curl; then
    f3_timeout 300 curl -fsSL --proto =http,https,file --proto-redir =http,https --max-filesize $((_f3dcap * 1024 * 1024)) -o "$_f3dtmp" "$_f3durl" 2>/dev/null
  elif f3_have wget; then
    f3_timeout 300 wget -q -O "$_f3dtmp" "$_f3durl" 2>/dev/null
  else
    printf 'binary_missing: curl/wget'; return 1
  fi
  [ $? = 0 ] && [ -s "$_f3dtmp" ] || { rm -f "$_f3dtmp"; printf 'download_failed: %s' "$_f3durl"; return 1; }
  _f3dsz=$(wc -c < "$_f3dtmp" | tr -d ' ')
  [ "$_f3dsz" -le $((_f3dcap * 1024 * 1024)) ] \
    || { rm -f "$_f3dtmp"; printf 'download_too_large: %s bytes > cap %sMB' "$_f3dsz" "$_f3dcap"; return 1; }
  mv -f "$_f3dtmp" "$_f3ddest" 2>/dev/null || { rm -f "$_f3dtmp"; printf 'download_move_failed'; return 1; }
  [ "$(wc -c < "$_f3ddest" | tr -d ' ')" = "$_f3dsz" ] || { printf 'download_readback_mismatch'; return 1; }
  printf '%s' "$_f3dsz"; return 0
}
f3_act_download_binary() { # <feature>
  _f3url=$(f3_cfg "$1" binary_url); _f3bn=$(f3_cfg "$1" binary_name)
  [ -n "$_f3bn" ] || { f3_err "no binary_name for $1" bad_config; return 1; }
  _f3dest="$F3_TMP/features3/bin/$_f3bn"
  _f3out=$(f3_download "$_f3url" "$_f3dest" 64) \
    || { f3_err "download_binary failed: $_f3out" download_failed; return 1; }
  # a releases/HTML page must never be reported as a downloaded binary
  if [ "$(head -c 4 "$_f3dest" 2>/dev/null)" != "$(printf '\177ELF')" ]; then
    rm -f "$_f3dest"
    f3_err "download_binary failed: not an ELF binary (HTML page or wrong asset?): $_f3url" download_failed; return 1
  fi
  chmod +x "$_f3dest" 2>/dev/null
  [ -x "$_f3dest" ] || { f3_err "downloaded file not executable: $_f3dest" download_failed; return 1; }
  f3_state_set "$1" binary_downloaded "$(f3_now)"
  f3_ok "binary downloaded to tmpfs (lost on reboot; copy to NAS bin for persistence)" \
    "{\"path\":\"$(f3_jesc "$_f3dest")\",\"bytes\":$_f3out}"
}

# ---- process management ----
f3_start_proc() { # <feature> <logfile> cmd... -> pid, alive readback
  _f3spf="$1"; _f3splog="$2"; shift 2
  f3_ensure
  _f3old=$(f3_running_pid "$_f3spf")
  [ -n "$_f3old" ] && { printf 'already_running:%s' "$_f3old"; return 1; }
  ( "$@" </dev/null >>"$_f3splog" 2>&1 & printf '%s\n' "$!" > "$(f3_pidfile "$_f3spf")" ) 2>/dev/null
  _f3pid=$(cat "$(f3_pidfile "$_f3spf")" 2>/dev/null)
  case "$_f3pid" in ''|*[!0-9]*) printf 'spawn_failed'; return 1 ;; esac
  # new services are OOM fodder before stock stack / casting
  printf '500\n' > "$F3_PROC/$_f3pid/oom_score_adj" 2>/dev/null
  sleep 0.5 2>/dev/null || sleep 1
  if ! kill -0 "$_f3pid" 2>/dev/null; then
    rm -f "$(f3_pidfile "$_f3spf")" 2>/dev/null
    _f3tail=$(tail -3 "$_f3splog" 2>/dev/null | tr '\n' ' ' | cut -c1-200)
    printf 'exited_immediately: %s' "$_f3tail"; return 1
  fi
  f3_state_set "$_f3spf" started "$(f3_now)"; f3_state_set "$_f3spf" last_error ""
  f3_state_set "$_f3spf" desired 1; f3_state_set "$_f3spf" respawn_gave_up 0
  printf '%s' "$_f3pid"; return 0
}
f3_stop_proc() { # <feature>
  _f3pid=$(f3_running_pid "$1")
  if [ -n "$_f3pid" ]; then
    kill "$_f3pid" 2>/dev/null
    _f3i=0; while [ "$_f3i" -lt 20 ] && kill -0 "$_f3pid" 2>/dev/null; do sleep 0.1 2>/dev/null || sleep 1; _f3i=$((_f3i+1)); done
    kill -9 "$_f3pid" 2>/dev/null
  fi
  rm -f "$(f3_pidfile "$1")" 2>/dev/null
  f3_state_set "$1" started 0; f3_state_set "$1" desired 0
  return 0
}
f3_arbiter() { # acquire|release <src> [owner] [soft] ; rc preserved
  f3_have "$F3_ARBITER" || return 0
  "$F3_ARBITER" "$1" "$2" "${3:-features3}" "$4" >/dev/null 2>&1
}
f3_arbiter_acquire() { # <src> <owner> [soft] -> 0 or prints Chinese busy
  f3_have "$F3_ARBITER" || return 0
  _f3ao=$("$F3_ARBITER" acquire "$1" "$2" "$3" 2>/dev/null); _f3arc=$?
  if [ "$_f3arc" = "2" ]; then
    _f3al=$(printf '%s' "$_f3ao" | sed -n 's/^holder_label=//p' | head -1)
    printf '扬声器正被「%s」占用，本功能已拒绝启动（未挂起等待），请先停止该占用源后重试' "${_f3al:-其他音频源}"
    return 2
  fi
  [ "$_f3arc" = "0" ] || [ "$_f3arc" = "3" ] || { printf '音频仲裁失败（rc=%s），已拒绝启动' "$_f3arc"; return 1; }
  return 0
}
# ---- 7.2.3 conflict helpers: reserved local ports / mic singleton ----
f3_reserved_port() { # <port> -> label if reserved local listen port
  case "$1" in
    80) echo "Web 控制台(80)" ;; 22) echo "SSH(22)" ;;
    5000) echo "AirPlay(5000)" ;; 8090) echo "音乐HTTP(8090)" ;;
    8091) echo "音乐HTTP备用(8091)" ;; 8888) echo "原厂nano_httpd(8888)" ;;
    8899) echo "原厂mpas(8899)" ;; 53) echo "DNS(53)" ;;
    6600) echo "MPD(6600)" ;; 1704) echo "Snapserver流(1704)" ;;
    1705) echo "Snapserver控制(1705)" ;; 1780) echo "Snapserver HTTP(1780)" ;;
    *) echo "" ;;
  esac
}
f3_mic_acquire() { # <owner> singleton capture lock, stale-pid steal
  _md="/tmp/lx06_mic.lockdir"
  if mkdir "$_md" 2>/dev/null; then
    printf '%s %s\n' "$1" "$$" > "$_md/owner" 2>/dev/null; return 0
  fi
  _mo=$(cat "$_md/owner" 2>/dev/null); _mpid=$(printf '%s' "$_mo" | awk '{print $2}')
  case "$_mpid" in ''|*[!0-9]*) _mpid="" ;; esac
  if [ -z "$_mpid" ] || [ ! -d "/proc/$_mpid" ]; then
    rm -rf "$_md" 2>/dev/null
    if mkdir "$_md" 2>/dev/null; then
      printf '%s %s\n' "$1" "$$" > "$_md/owner" 2>/dev/null; return 0
    fi
  fi
  printf '麦克风正被「%s」占用采集（单例锁，共享清单：唤醒词/HA卫星/声级/音调检测/睡眠监测/字幕/卡拉OK/Line-in/语音留言/房间校正/DOA/环境音/ASR/声纹），请先停止该功能后重试' "$(printf '%s' "$_mo" | awk '{print $1}')"
  return 1
}
f3_mic_release() { # <owner>
  _md="/tmp/lx06_mic.lockdir"
  case "$(cat "$_md/owner" 2>/dev/null)" in "$1 "*) rm -rf "$_md" 2>/dev/null ;; esac
  return 0
}
f3_mem_avail_mb() { awk '/^MemAvailable:/{printf "%d", $2/1024; f=1} END{if(!f) print -1}' /proc/meminfo 2>/dev/null; }


# ---- features2 reuse: announce + MQTT publish ----
f3_announce() { # <level> <text>
  if [ -f "$F3_FEATURES2_LIB" ]; then
    ( . "$F3_FEATURES2_LIB" 2>/dev/null && announce_event "$1" "$2" ) >/dev/null 2>&1 \
      && return 0
    printf 'announce_failed (features2 announce_event)'; return 1
  fi
  f3_have ubus || { printf 'binary_missing:ubus and no features2_lib'; return 1; }
  _f3pay="{\"text\":\"$(f3_jesc "$2")\",\"save\":0}"
  _f3out=$(f3_timeout 12 ubus call mibrain text_to_speech "$_f3pay" 2>&1)
  printf '%s' "$_f3out" | grep -q '"code"[[:space:]]*:[[:space:]]*0' \
    || { printf 'tts_failed: %s' "$(printf '%s' "$_f3out" | tr '\n' ' ' | cut -c1-120)"; return 1; }
  return 0
}
f3_mqtt_publish() { # <topic> <payload>
  [ -f "$F3_FEATURES2_LIB" ] || { printf 'features2_lib_missing (MQTT bridge is batch-1 1.1)'; return 1; }
  _f3broker=""
  [ -f "${F2_DIR:-/data/webui/features2}/mqtt.conf" ] \
    && _f3broker=$(sed -n 's/^broker=//p' "${F2_DIR:-/data/webui/features2}/mqtt.conf" 2>/dev/null | head -1)
  [ -n "$_f3broker" ] || { printf 'mqtt_broker_not_configured (set features2 mqtt.broker first)'; return 1; }
  ( . "$F3_FEATURES2_LIB" 2>/dev/null && f2_mqtt_publish "$1" "$2" 0 )
}
f3_vol_get() {
  f3_have amixer || return 1
  _f3r=$(amixer get notifyvol 2>/dev/null | awk '/Front Left:/{print $3; exit}')
  case "$_f3r" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' $((_f3r * 100 / 255))
}
f3_vol_set() { # <percent> readback
  f3_have amixer || return 1
  _f3raw=$(($1 * 255 / 100))
  amixer sset notifyvol "$_f3raw" >/dev/null 2>&1 || return 1
  amixer sset mysoftvol "$_f3raw" >/dev/null 2>&1
  _f3now=$(f3_vol_get) || return 1
  awk -v a="$_f3now" -v b="$1" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(d<=2)}'
}
f3_ir_scene_run() { # <scene> via features_lib, same contract as features2
  [ -n "$1" ] || { printf 'no_scene_configured'; return 1; }
  [ -f "$F3_FEATURES_LIB" ] || { printf 'features_lib_missing'; return 1; }
  ( FEAT_DIR="$F3_DATA"; export FEAT_DIR; . "$F3_FEATURES_LIB" 2>/dev/null
    feat_name_ok "$1" || exit 2
    [ -f "$(feat_ir_scene_file "$1")" ] || exit 3
    feat_ir_run_worker "$1" ) >/dev/null 2>&1
  case $? in
    0) return 0 ;;
    2) printf 'bad_scene_name'; return 1 ;;
    3) printf 'scene_not_found:%s' "$1"; return 1 ;;
    *) printf 'ir_scene_failed:%s' "$1"; return 1 ;;
  esac
}

# ---- wav helpers (canonical 44-byte header, S16_LE mono) ----
f3_wav_samples() { # <wav> -> one signed sample per line (cap 2M)
  if f3_have hexdump; then
    hexdump -v -e '1/2 "%d\n"' "$1" 2>/dev/null | tail -n +23 | head -2000000
  elif f3_have od; then
    od -An -v -j 44 -t d2 "$1" 2>/dev/null | tr -s ' \n' '\n\n' | grep -v '^$' | head -2000000
  fi
}
f3_hex_bytes() { # <file> -> continuous hex (hexdump on device, od fallback)
  if f3_have hexdump; then hexdump -v -e '1/1 "%02x"' "$1" 2>/dev/null | tr -d '\n'
  elif f3_have od; then od -An -v -t x1 "$1" 2>/dev/null | tr -d ' \n'; fi
}
f3_record_wav() { # <mic_device> <rate> <seconds> <outfile> [owner]
  f3_have arecord || { printf 'binary_missing:arecord'; return 1; }
  _f3micerr=$(f3_mic_acquire "${5:-features3_record}") || { printf '%s' "$_f3micerr"; return 1; }
  _f3rwout2=$(f3_record_wav_inner "$1" "$2" "$3" "$4"); _f3rwrc2=$?
  f3_mic_release "${5:-features3_record}"
  printf '%s' "$_f3rwout2"; return $_f3rwrc2
}
f3_record_wav_inner() { # <mic_device> <rate> <seconds> <outfile>
  _f3rwout="$4.tmp.$$"; rm -f "$_f3rwout"
  f3_timeout $(($3 + 5)) arecord -D "$1" -f S16_LE -r "$2" -c 1 -d "$3" -t wav "$_f3rwout" >/dev/null 2>"$F3_TMP/features3/.arecord.err.$$"
  _f3rwrc=$?
  _f3rwsz=0; [ -f "$_f3rwout" ] && _f3rwsz=$(wc -c < "$_f3rwout" | tr -d ' ')
  # expect roughly rate*2*seconds bytes; accept >=50% (plug rate convert)
  _f3rwexp=$(($2 * 2 * $3))
  if [ "$_f3rwrc" != "0" ] || [ "$_f3rwsz" -lt $((_f3rwexp / 2)) ]; then
    _f3rwerr=$(tail -2 "$F3_TMP/features3/.arecord.err.$$" 2>/dev/null | tr '\n' ' ' | cut -c1-160)
    rm -f "$_f3rwout" "$F3_TMP/features3/.arecord.err.$$"
    printf 'capture_failed rc=%s bytes=%s expected~%s %s (mic %s busy/exclusive?)' "$_f3rwrc" "$_f3rwsz" "$_f3rwexp" "$_f3rwerr" "$1"
    return 1
  fi
  rm -f "$F3_TMP/features3/.arecord.err.$$"
  mv -f "$_f3rwout" "$4" 2>/dev/null || { rm -f "$_f3rwout"; printf 'capture_move_failed'; return 1; }
  printf '%s' "$_f3rwsz"; return 0
}
f3_play_wav() { # <wav> [owner] arbiter(check rc) + aplay readback
  [ -s "$1" ] || { printf 'wav_missing:%s' "$1"; return 1; }
  f3_have aplay || { printf 'binary_missing:aplay'; return 1; }
  _f3pwerr=$(f3_arbiter_acquire features "${2:-features3_play}") || { printf '%s' "$_f3pwerr"; return 1; }
  f3_timeout 120 aplay -q "$1" >/dev/null 2>&1; _f3pwrc=$?
  f3_arbiter release features "${2:-features3_play}"
  [ "$_f3pwrc" = "0" ] || { printf 'aplay_failed rc=%s' "$_f3pwrc"; return 1; }
  return 0
}
f3_beep_wav() { # <outfile> <freq> <ms> fallback prompt tone
  LC_ALL=C awk -v freq="$2" -v ms="$3" '
    function u32(n){ printf "%c%c%c%c", n%256, int(n/256)%256, int(n/65536)%256, int(n/16777216)%256 }
    function u16(n){ printf "%c%c", n%256, int(n/256)%256 }
    BEGIN{ rate=16000; n=int(rate*ms/1000); data=n*2
      printf "RIFF"; u32(36+data); printf "WAVEfmt "; u32(16); u16(1); u16(1)
      u32(rate); u32(rate*2); u16(2); u16(16); printf "data"; u32(data)
      for(i=0;i<n;i++){ g=1; if(i<400)g=i/400; if(i>n-400)g=(n-i)/400
        s=int(9000*g*sin(2*3.14159265*freq*i/rate)); if(s<0)s+=65536
        printf "%c%c", s%256, int(s/256)%256 } }' > "$1.tmp.$$" 2>/dev/null \
    && mv -f "$1.tmp.$$" "$1" 2>/dev/null
}

f3_mem_budget_warn() { # aggregate enabled rss caps vs MemAvailable
  _f3tot=0; _f3list=""
  for _f3bf in $F3_FEATURES; do
    if f3_enabled "$_f3bf" 2>/dev/null; then
      _f3cap=$(f3_cfg "$_f3bf" rss_cap_mb); case "$_f3cap" in ''|*[!0-9]*) _f3cap=20 ;; esac
      _f3tot=$((_f3tot + _f3cap)); _f3list="$_f3list $_f3bf(${_f3cap}MB)"
    fi
  done
  _f3avail=$(f3_mem_avail_mb); case "$_f3avail" in ''|*[!0-9-]*) _f3avail=0 ;; esac
  if [ "$_f3tot" -gt 0 ] && [ "$_f3tot" -gt "$_f3avail" ]; then
    printf '内存预算警告：已启用功能 RSS 上限合计 %sMB（%s）超过当前可用内存 %sMB（128MB 板），同时运行可能触发 OOM/被守护杀掉，请减少同时启用的功能' "$_f3tot" "$_f3list" "$_f3avail"
  fi
}
# ---- config schema: presets complete, user fills server/account only ----
f3_defaults() {
  case "$1" in
  wakeword) cat <<'EOF'
enabled=0
keyword=你好小爱
keyword_tokens=n i hao xiao ai
sensitivity=medium
threshold=
score=
num_threads=2
mic_device=mico_record
sample_rate=16000
input_mode=alsa
on_wake=announce
wake_text=我在，请说
mqtt_topic=lx06/wakeword
cooldown_seconds=3
binary_path=
binary_name=sherpa-onnx-keyword-spotter-alsa
binary_url=https://github.com/k2-fsa/sherpa-onnx/releases
model_dir=/mnt/nas/lx06/models/sherpa-kws-zh
model_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/sherpa-onnx-kws-zipformer-wenetspeech-3.3M-2024-01-01.tar.bz2
nas_require_mount=1
rss_cap_mb=80
min_free_mb=60
extra_args=
EOF
    ;;
  voicecmd) cat <<'EOF'
enabled=0
backend_default=mqtt
mqtt_topic=lx06/voicecmd
fallback=announce
fallback_text=没听清，请再说一次
match_mode=contains
volume_step=10
use_custom_file=0
commands_file=/mnt/nas/lx06/voicecmd.tsv
mic_device=mico_record
sample_rate=16000
sensitivity=medium
threshold=
score=
num_threads=2
binary_path=
binary_name=sherpa-onnx-keyword-spotter-alsa
binary_url=https://github.com/k2-fsa/sherpa-onnx/releases
model_dir=/mnt/nas/lx06/models/sherpa-kws-zh
model_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/sherpa-onnx-kws-zipformer-wenetspeech-3.3M-2024-01-01.tar.bz2
nas_require_mount=1
rss_cap_mb=90
min_free_mb=60
extra_args=
EOF
    ;;
  hasat) cat <<'EOF'
enabled=0
host=
port=10400
satellite_name=lx06
language=zh
wake_word=你好小爱
mic_device=mico_record
mic_rate=16000
snd_rate=22050
record_seconds=5
timeout_seconds=20
announce_result=1
binary_path=
binary_name=wyoming-satellite-thin
binary_url=
rss_cap_mb=60
min_free_mb=40
extra_args=
EOF
    ;;
  spotify) cat <<'EOF'
enabled=0
device_name=LX06
bitrate=320
username=
password=
backend=alsa
output_device=default
initial_volume=50
volume_normalisation=1
zeroconf=1
cache_dir=/tmp/features3/spotify-cache
cache_cap_mb=64
binary_path=
binary_name=librespot
binary_url=https://github.com/librespot-org/librespot/releases
rss_cap_mb=60
min_free_mb=40
extra_args=
EOF
    ;;
  squeeze) cat <<'EOF'
enabled=0
server=
port=3483
player_name=LX06
output_device=stdout_fifo
buffer_kb=2048
max_rate=48000
exclusive_snapcast=1
binary_path=
binary_name=squeezelite
binary_url=https://github.com/ralph-irving/squeezelite/releases
rss_cap_mb=40
min_free_mb=25
extra_args=
EOF
    ;;
  roomcal) cat <<'EOF'
enabled=0
mic_device=mico_record
sample_rate=48000
sweep_seconds=10
sweep_low=50
sweep_high=16000
sweep_volume=60
out_dir=/mnt/nas/lx06/roomcal
slot_name=roomcal
max_cut_db=6
nas_require_mount=1
min_free_mb=30
EOF
    ;;
  offlinetts) cat <<'EOF'
enabled=0
voice=zh_CN-huayan-medium
fallback=beep
use_cache=1
cache_dir=/tmp/features3/piper-cache
cache_cap_mb=16
length_scale=1.0
binary_path=
binary_name=piper
binary_url=https://github.com/rhasspy/piper/releases
model_dir=/mnt/nas/lx06/models/piper
model_url=https://huggingface.co/rhasspy/piper-voices/resolve/main/zh/zh_CN/huayan/medium/zh_CN-huayan-medium.onnx
nas_require_mount=1
rss_cap_mb=150
min_free_mb=120
extra_args=
EOF
    ;;
  voicemail) cat <<'EOF'
enabled=0
mic_device=mico_record
sample_rate=16000
record_seconds=30
max_seconds=120
dir=/mnt/nas/lx06/voicemail
inbox_dir=/mnt/nas/lx06/voicemail/inbox
index_cap=100
notify_mqtt=1
mqtt_topic=lx06/voicemail
announce_new=1
nas_require_mount=1
min_free_mb=30
EOF
    ;;
  soundlevel) cat <<'EOF'
enabled=0
mic_device=mico_record
sample_rate=16000
sample_seconds=2
interval=60
cal_offset_db=100
alert_db=85
alert_cooldown=600
publish_mqtt=1
mqtt_topic=lx06/soundlevel
history_cap=1440
min_free_mb=20
EOF
    ;;
  tonedetect) cat <<'EOF'
enabled=0
mic_device=mico_record
sample_rate=16000
sample_seconds=4
interval=30
smoke_freq=3100
doorbell_freqs=660,880
tone_ratio=0.35
min_windows=4
alert_cooldown=300
announce=1
publish_mqtt=1
mqtt_topic=lx06/tonedetect
min_free_mb=20
EOF
    ;;
  sip) cat <<'EOF'
enabled=0
registrar=
port=5060
username=
password=
display_name=LX06
transport=udp
codecs=opus,pcmu,pcma
auto_answer=0
stun_server=
ctrl_port=4444
binary_path=
binary_name=baresip
binary_url=https://github.com/baresip/baresip/releases
rss_cap_mb=50
min_free_mb=30
extra_args=
EOF
    ;;
  *) return 1 ;;
  esac
}
f3_default() { f3_defaults "$1" 2>/dev/null | sed -n "s/^$2=//p" | head -1; }
f3_cfg() { f3_get "$1" "$2" "$(f3_default "$1" "$2")"; }

f3_validate() { # <feature> <key> <value> -> 0 ok else prints reason
  _f3vf="$1"; _f3vk="$2"; _f3vv="$3"
  f3_defaults "$_f3vf" | grep -q "^${_f3vk}=" || { printf 'unknown key %s for %s' "$_f3vk" "$_f3vf"; return 1; }
  case "$_f3vk" in
    enabled|nas_require_mount|volume_normalisation|zeroconf|exclusive_snapcast|\
    announce_result|use_cache|notify_mqtt|announce_new|publish_mqtt|announce|\
    auto_answer|use_custom_file)
      case "$_f3vv" in 0|1) ;; *) printf '%s must be 0 or 1' "$_f3vk"; return 1 ;; esac ;;
    port|ctrl_port)
      f3_in_range "$_f3vv" 1 65535 || { printf '%s out of range' "$_f3vk"; return 1; }
      if [ "$_f3vf" = "sip" ]; then
        _f3rp=$(f3_reserved_port "$_f3vv")
        [ -z "$_f3rp" ] || { printf '端口 %s 与本机已占用服务冲突：%s，请换一个本地监听端口（保存已拒绝，未落盘）' "$_f3vv" "$_f3rp"; return 1; }
      fi ;;
    sample_rate|mic_rate|snd_rate|max_rate)
      case "$_f3vv" in 8000|16000|22050|32000|44100|48000) ;; *) printf '%s must be 8000/16000/22050/32000/44100/48000' "$_f3vk"; return 1 ;; esac ;;
    sensitivity) case "$_f3vv" in low|medium|high) ;; *) printf 'sensitivity must be low/medium/high'; return 1 ;; esac ;;
    threshold) [ -z "$_f3vv" ] || f3_in_range "$_f3vv" 0.01 1 || { printf 'threshold out of range 0.01..1'; return 1; } ;;
    score) [ -z "$_f3vv" ] || f3_in_range "$_f3vv" 0.1 10 || { printf 'score out of range 0.1..10'; return 1; } ;;
    num_threads) f3_in_range "$_f3vv" 1 4 || { printf 'num_threads out of range 1..4'; return 1; } ;;
    input_mode) case "$_f3vv" in alsa|pipe) ;; *) printf 'input_mode must be alsa/pipe'; return 1 ;; esac ;;
    on_wake) case "$_f3vv" in announce|mqtt|voicecmd|hasat|none) ;; *) printf 'on_wake must be announce/mqtt/voicecmd/hasat/none'; return 1 ;; esac ;;
    backend_default) case "$_f3vv" in mqtt|ir|volume|announce|http|none) ;; *) printf 'backend_default invalid'; return 1 ;; esac ;;
    fallback)
      case "$_f3vf" in
        voicecmd) case "$_f3vv" in announce|mqtt|none) ;; *) printf 'fallback must be announce/mqtt/none'; return 1 ;; esac ;;
        offlinetts) case "$_f3vv" in beep|stock|none) ;; *) printf 'fallback must be beep/stock/none'; return 1 ;; esac ;;
      esac ;;
    match_mode) case "$_f3vv" in exact|contains) ;; *) printf 'match_mode must be exact/contains'; return 1 ;; esac ;;
    bitrate) case "$_f3vv" in 96|160|320) ;; *) printf 'bitrate must be 96/160/320'; return 1 ;; esac ;;
    backend) case "$_f3vv" in alsa|pipe) ;; *) printf 'backend must be alsa/pipe'; return 1 ;; esac ;;
    transport) case "$_f3vv" in udp|tcp|tls) ;; *) printf 'transport must be udp/tcp/tls'; return 1 ;; esac ;;
    initial_volume|sweep_volume) f3_in_range "$_f3vv" 0 100 || { printf '%s out of range 0..100' "$_f3vk"; return 1; } ;;
    volume_step) f3_in_range "$_f3vv" 1 50 || { printf 'volume_step out of range 1..50'; return 1; } ;;
    cooldown_seconds|alert_cooldown) f3_in_range "$_f3vv" 0 86400 || { printf '%s out of range' "$_f3vk"; return 1; } ;;
    record_seconds|max_seconds|sample_seconds|sweep_seconds)
      f3_in_range "$_f3vv" 1 600 || { printf '%s out of range 1..600' "$_f3vk"; return 1; } ;;
    timeout_seconds) f3_in_range "$_f3vv" 2 120 || { printf 'timeout_seconds out of range 2..120'; return 1; } ;;
    interval) f3_in_range "$_f3vv" 5 86400 || { printf 'interval out of range 5..86400'; return 1; } ;;
    cache_cap_mb) f3_in_range "$_f3vv" 1 512 || { printf 'cache_cap_mb out of range 1..512 (tmpfs cap)'; return 1; } ;;
    rss_cap_mb|min_free_mb) f3_in_range "$_f3vv" 5 400 || { printf '%s out of range 5..400' "$_f3vk"; return 1; } ;;
    buffer_kb) f3_in_range "$_f3vv" 128 16384 || { printf 'buffer_kb out of range 128..16384'; return 1; } ;;
    sweep_low) f3_in_range "$_f3vv" 20 1000 || { printf 'sweep_low out of range 20..1000'; return 1; } ;;
    sweep_high) f3_in_range "$_f3vv" 1000 20000 || { printf 'sweep_high out of range 1000..20000'; return 1; } ;;
    max_cut_db) f3_in_range "$_f3vv" 0 6 || { printf 'max_cut_db out of range 0..6 (EQ slot limit)'; return 1; } ;;
    cal_offset_db) f3_in_range "$_f3vv" 0 140 || { printf 'cal_offset_db out of range 0..140'; return 1; } ;;
    alert_db) f3_in_range "$_f3vv" 30 130 || { printf 'alert_db out of range 30..130'; return 1; } ;;
    history_cap|index_cap) f3_in_range "$_f3vv" 1 100000 || { printf '%s out of range' "$_f3vk"; return 1; } ;;
    smoke_freq) f3_in_range "$_f3vv" 500 6000 || { printf 'smoke_freq out of range 500..6000'; return 1; } ;;
    doorbell_freqs)
      printf '%s' "$_f3vv" | grep -qE '^[0-9]{3,4}(,[0-9]{3,4}){0,3}$' \
        || { printf 'doorbell_freqs must be comma freqs e.g. 660,880'; return 1; } ;;
    tone_ratio) f3_in_range "$_f3vv" 0.05 0.95 || { printf 'tone_ratio out of range 0.05..0.95'; return 1; } ;;
    min_windows) f3_in_range "$_f3vv" 1 100 || { printf 'min_windows out of range 1..100'; return 1; } ;;
    length_scale) f3_in_range "$_f3vv" 0.5 2 || { printf 'length_scale out of range 0.5..2'; return 1; } ;;
    host|server|registrar|stun_server)
      case "$_f3vv" in *[!A-Za-z0-9._:-]*) printf '%s has invalid characters' "$_f3vk"; return 1 ;; esac ;;
    mqtt_topic) case "$_f3vv" in ''|*[!A-Za-z0-9_/-]*|/*|*/|*//*) printf 'mqtt_topic invalid'; return 1 ;; esac ;;
    mic_device|output_device|binary_name|satellite_name|language|voice|slot_name)
      case "$_f3vv" in ''|*[!A-Za-z0-9_.:-]*) printf '%s has invalid characters' "$_f3vk"; return 1 ;; esac ;;
    codecs) printf '%s' "$_f3vv" | grep -qE '^[a-z0-9]+(,[a-z0-9]+)*$' \
        || { printf 'codecs must be comma list e.g. opus,pcmu,pcma'; return 1; } ;;
    model_dir|commands_file|out_dir|dir|inbox_dir|cache_dir|binary_path)
      case "$_f3vv" in ''|/*) ;; *) printf '%s must be an absolute path' "$_f3vk"; return 1 ;; esac
      case "$_f3vv" in *'..'*) printf '%s must not contain ..' "$_f3vk"; return 1 ;; esac ;;
    binary_url|model_url)
      case "$_f3vv" in ''|http://*|https://*|file://*) ;; *) printf '%s must be http(s):// or file:// URL' "$_f3vk"; return 1 ;; esac
      case "$_f3vv" in *' '*|*'"'*|*"'"*) printf '%s has invalid characters' "$_f3vk"; return 1 ;; esac ;;
    extra_args)
      case "$_f3vv" in *';'*|*'|'*|*'&'*|*'$'*|*'`'*|*'>'*|*'<'*) printf 'extra_args must not contain shell metacharacters'; return 1 ;; esac ;;
    keyword|wake_word|device_name|player_name|display_name|wake_text|fallback_text|keyword_tokens|username)
      [ "${#_f3vv}" -le 128 ] || { printf '%s too long' "$_f3vk"; return 1; } ;;
    password) [ "${#_f3vv}" -le 256 ] || { printf 'password too long'; return 1; } ;;
  esac
  [ "${#_f3vv}" -le 512 ] || { printf 'value too long'; return 1; }
  return 0
}

f3_is_secret_key() { case "$1" in keyword_tokens) return 1 ;; *pass*|*token*|*secret*) return 0 ;; *) return 1 ;; esac; }
features3_config_get() { # <feature> JSON, secrets masked
  f3_feature_ok "$1" || { f3_err "unknown feature: $1" unknown_feature; return 1; }
  _f3cgout=""; _f3cgfirst=1; _f3cgdefs=$(f3_defaults "$1")
  for _f3cgk in $(printf '%s\n' "$_f3cgdefs" | sed -n 's/^\([A-Za-z0-9_]*\)=.*/\1/p'); do
    _f3cgdef=$(printf '%s\n' "$_f3cgdefs" | sed -n "s/^${_f3cgk}=//p" | head -1)
    _f3cgv=$(f3_get "$1" "$_f3cgk" "$_f3cgdef")
    if f3_is_secret_key "$_f3cgk" && [ -n "$_f3cgv" ]; then _f3cgv="********"; fi
    [ "$_f3cgfirst" = "1" ] && _f3cgfirst=0 || _f3cgout="$_f3cgout,"
    if f3_is_num "$_f3cgv"; then _f3cgout="$_f3cgout\"$_f3cgk\":$_f3cgv"
    else _f3cgout="$_f3cgout\"$_f3cgk\":\"$(f3_jesc "$_f3cgv")\""; fi
  done
  printf '{"ok":true,"data":{"feature":"%s","config":{%s}}}\n' "$1" "$_f3cgout"
}
features3_config_set() { # <feature> k=v... validated all, then atomic+readback
  _f3csf="$1"; shift
  f3_feature_ok "$_f3csf" || { f3_err "unknown feature: $_f3csf" unknown_feature; return 1; }
  [ $# -ge 1 ] || { f3_err "no k=v given" bad_args; return 1; }
  _f3gerr=$(f3_guard_data) || { f3_err "$_f3gerr" no_space; return 1; }
  for _f3cskv in "$@"; do
    case "$_f3cskv" in *=*) ;; *) f3_err "bad argument: $_f3cskv (want k=v)" bad_args; return 1 ;; esac
    _f3csk="${_f3cskv%%=*}"; _f3csv="${_f3cskv#*=}"
    _f3cswhy=$(f3_validate "$_f3csf" "$_f3csk" "$_f3csv") || { f3_err "$_f3cswhy" invalid_config; return 1; }
  done
  # 7.2.3: 缺二进制禁止 enabled=1 落盘 + 聚合内存预算提示
  _f3newen=$(f3_cfg "$_f3csf" enabled)
  for _f3cskv in "$@"; do case "$_f3cskv" in enabled=*) _f3newen="${_f3cskv#enabled=}" ;; esac; done
  if [ "$_f3newen" = "1" ] && [ -n "$(f3_cfg "$_f3csf" binary_name)" ]; then
    if ! f3_bin "$_f3csf" >/dev/null 2>&1; then
      f3_err "无法启用：缺少二进制 $(f3_cfg "$_f3csf" binary_name)（未安装），enabled 未落盘；请先在服务页安装或放置 aarch64 二进制后再启用" binary_missing
      return 1
    fi
  fi
  if [ "$_f3csf" = "hasat" ]; then
    _f3en=$(f3_cfg hasat enabled); _f3host=$(f3_cfg hasat host)
    for _f3cskv in "$@"; do case "$_f3cskv" in enabled=*) _f3en="${_f3cskv#enabled=}" ;; host=*) _f3host="${_f3cskv#host=}" ;; esac; done
    if [ "$_f3en" = "1" ] && [ -z "$_f3host" ]; then
      f3_err "启用 HA 语音卫星前请先填写 host（Home Assistant 地址）" invalid_config; return 1
    fi
  fi
  for _f3cskv in "$@"; do
    _f3csk="${_f3cskv%%=*}"; _f3csv="${_f3cskv#*=}"
    f3_set_raw "$_f3csf" "$_f3csk" "$_f3csv" \
      || { f3_err "config write/readback failed: $_f3csk" write_failed; return 1; }
  done
  # never log secret values
  _f3cslog=""; for _f3cskv in "$@"; do
    _f3csk="${_f3cskv%%=*}"
    if f3_is_secret_key "$_f3csk"; then _f3cslog="$_f3cslog $_f3csk=********"
    else _f3cslog="$_f3cslog $_f3cskv"; fi
  done
  f3_log "config $_f3csf updated:$_f3cslog"
  _f3budget=$(f3_mem_budget_warn)
  if [ -n "$_f3budget" ]; then
    _f3cg=$(features3_config_get "$_f3csf")
    printf '%s,"warning":"%s"}}\n' "${_f3cg%\}\}}" "$(f3_jesc "$_f3budget")"
  else
    features3_config_get "$_f3csf"
  fi
}

# ================= shared sherpa-onnx KWS (2.1 / 2.2) =================
f3_shquote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
f3_sens_params() { # <feature> -> "threshold score" (档位预设, 可被配置覆盖)
  _f3thr=$(f3_cfg "$1" threshold); _f3sco=$(f3_cfg "$1" score)
  case "$(f3_cfg "$1" sensitivity)" in
    low)    _f3dthr=0.40; _f3dsco=1.0 ;;
    high)   _f3dthr=0.15; _f3dsco=2.0 ;;
    *)      _f3dthr=0.25; _f3dsco=1.5 ;;
  esac
  printf '%s %s' "${_f3thr:-$_f3dthr}" "${_f3sco:-$_f3dsco}"
}
f3_kws_model_files() { # <feature> -> "tokens encoder decoder joiner" or prints missing list, rc1
  _f3md=$(f3_cfg "$1" model_dir)
  _f3tok=""; _f3enc=""; _f3dec=""; _f3joi=""
  for _f3mf in "$_f3md"/*; do
    [ -f "$_f3mf" ] || continue
    case "$(basename "$_f3mf")" in
      tokens.txt) _f3tok="$_f3mf" ;;
      *encoder*.onnx) _f3enc="$_f3mf" ;;
      *decoder*.onnx) _f3dec="$_f3mf" ;;
      *joiner*.onnx) _f3joi="$_f3mf" ;;
    esac
  done
  _f3miss=""
  [ -n "$_f3tok" ] || _f3miss="$_f3miss tokens.txt"
  [ -n "$_f3enc" ] || _f3miss="$_f3miss *encoder*.onnx"
  [ -n "$_f3dec" ] || _f3miss="$_f3miss *decoder*.onnx"
  [ -n "$_f3joi" ] || _f3miss="$_f3miss *joiner*.onnx"
  if [ -n "$_f3miss" ]; then
    printf 'model_missing:%s in %s (download_model or copy model to NAS)' "$_f3miss" "$_f3md"
    return 1
  fi
  printf '%s %s %s %s' "$_f3tok" "$_f3enc" "$_f3dec" "$_f3joi"
}
f3_kws_check() { # <feature> -> 0 ready, else prints reason (binary/model/guard)
  _f3bin=$(f3_bin "$1") || { printf 'binary_missing:%s' "$(f3_cfg "$1" binary_name)"; return 1; }
  _f3mf=$(f3_kws_model_files "$1") || { printf '%s' "$_f3mf"; return 1; }
  _f3ge=$(f3_guard_mem "$1") || { printf '%s' "$_f3ge"; return 1; }
  printf '%s|%s' "$_f3bin" "$_f3mf"
}
f3_kws_start() { # <feature> <keywords_file>
  _f3kf="$1"; _f3kwfile="$2"
  _f3chk=$(f3_kws_check "$_f3kf") || {
    case "$_f3chk" in binary_missing*) f3_missing_json "$_f3kf" ;;
      *) f3_err "KWS not ready: $_f3chk" not_ready ;; esac
    return 1; }
  _f3bin="${_f3chk%%|*}"; _f3mf="${_f3chk#*|}"
  set -- $_f3mf; _f3tok="$1"; _f3enc="$2"; _f3dec="$3"; _f3joi="$4"
  set -- $(f3_sens_params "$_f3kf"); _f3thr="$1"; _f3sco="$2"
  f3_ensure; mkdir -p "$F3_TMP/features3/$_f3kf" 2>/dev/null
  _f3wrap="$F3_TMP/features3/$_f3kf/run.sh"
  _f3events="$F3_TMP/features3/$_f3kf.events"; : >> "$_f3events" 2>/dev/null
  {
    printf '#!/bin/sh\n# generated by features3 %s; stdout lines -> events file\n' "$_f3kf"
    printf 'EVENTS=%s\n' "$(f3_shquote "$_f3events")"
    if [ "$_f3kf" = "wakeword" ] && [ "$(f3_cfg wakeword input_mode)" = "pipe" ]; then
      printf 'arecord -D %s -f S16_LE -r %s -c 1 -t raw 2>/dev/null | ' \
        "$(f3_shquote "$(f3_cfg wakeword mic_device)")" "$(f3_cfg wakeword sample_rate)"
    fi
    printf '%s --tokens=%s --encoder=%s --decoder=%s --joiner=%s --keywords-file=%s --keywords-threshold=%s --keywords-score=%s --num-threads=%s --provider=cpu %s 2>&1 | while IFS= read -r line; do printf "%%s %%s\\n" "$(date +%%s)" "$line" >> "$EVENTS"; echo "$line"; done\n' \
      "$(f3_shquote "$_f3bin")" "$(f3_shquote "$_f3tok")" "$(f3_shquote "$_f3enc")" \
      "$(f3_shquote "$_f3dec")" "$(f3_shquote "$_f3joi")" "$(f3_shquote "$_f3kwfile")" \
      "$_f3thr" "$_f3sco" "$(f3_cfg "$_f3kf" num_threads)" "$(f3_cfg "$_f3kf" extra_args)"
  } > "$_f3wrap.tmp.$$" 2>/dev/null && chmod +x "$_f3wrap.tmp.$$" \
    && mv -f "$_f3wrap.tmp.$$" "$_f3wrap" 2>/dev/null \
    || { f3_err "wrapper write failed" write_failed; return 1; }
  _f3pid=$(f3_start_proc "$_f3kf" "$F3_TMP/features3/$_f3kf.log" /bin/sh "$_f3wrap") \
    || { f3_state_set "$_f3kf" last_error "$_f3pid"
         f3_err "KWS start failed: $_f3pid" start_failed; return 1; }
  f3_ok "KWS running ($_f3kf, sensitivity=$(f3_cfg "$_f3kf" sensitivity) threshold=$_f3thr score=$_f3sco)" \
    "{\"pid\":$_f3pid,\"binary\":\"$(f3_jesc "$_f3bin")\",\"model_dir\":\"$(f3_jesc "$(f3_cfg "$_f3kf" model_dir)")\",\"keywords_file\":\"$(f3_jesc "$_f3kwfile")\",\"events\":\"$(f3_jesc "$_f3events")\"}"
}
f3_act_download_model() { # <feature> model_url -> model_dir (NAS) or tmpfs cache
  _f3dmf="$1"; _f3url=$(f3_cfg "$_f3dmf" model_url); _f3md=$(f3_cfg "$_f3dmf" model_dir)
  _f3ge=$(f3_guard_nas "$_f3dmf" "$_f3md") \
    || { f3_err "model dir not usable: $_f3ge" nas_not_mounted; return 1; }
  _f3base=$(basename "$_f3url"); _f3dest="$_f3md/$_f3base"
  _f3cap=256; [ "$_f3dmf" = "offlinetts" ] && _f3cap=128
  _f3out=$(f3_download "$_f3url" "$_f3dest" "$_f3cap") \
    || { f3_err "download_model failed: $_f3out" download_failed; return 1; }
  _f3note="archive saved; extract on NAS so tokens.txt/*.onnx sit directly in model_dir"
  case "$_f3base" in
    *.tar.bz2|*.tbz2)
      if tar -xjf "$_f3dest" -C "$_f3md" 2>/dev/null; then
        # flatten single top dir if model files landed one level down
        for _f3sub in "$_f3md"/*/tokens.txt; do
          [ -f "$_f3sub" ] && cp -f "$(dirname "$_f3sub")"/* "$_f3md"/ 2>/dev/null
        done
        _f3note="archive extracted into model_dir"
      else _f3note="archive saved but tar extract failed (busybox tar bzip2?) - extract on NAS"; fi ;;
    *.onnx) _f3note="onnx saved; piper also needs the matching .onnx.json next to it" ;;
  esac
  f3_state_set "$_f3dmf" model_downloaded "$(f3_now)"
  f3_ok "model downloaded" "{\"file\":\"$(f3_jesc "$_f3dest")\",\"bytes\":$_f3out,\"note\":\"$(f3_jesc "$_f3note")\"}"
}
f3_mic_probe() { # <feature> 1s capture to tmpfs, deleted after
  f3_ensure; _f3mpw="$F3_TMP/features3/.mic_probe.$$.wav"
  _f3out=$(f3_record_wav "$(f3_cfg "$1" mic_device)" "$(f3_cfg "$1" sample_rate)" 1 "$_f3mpw") \
    || { rm -f "$_f3mpw"; printf '%s' "$_f3out"; return 1; }
  rm -f "$_f3mpw"
  printf '%s' "$_f3out"; return 0
}

# ================= 2.1 local wake word =================
f3_wake_gen_keywords() { # writes keywords.txt, readback, staleness tracked
  f3_ensure; mkdir -p "$F3_TMP/features3/wakeword" 2>/dev/null
  _f3kwf="$F3_TMP/features3/wakeword/keywords.txt"
  _f3kw=$(f3_cfg wakeword keyword); _f3toks=$(f3_cfg wakeword keyword_tokens)
  [ -n "$_f3kw" ] && [ -n "$_f3toks" ] \
    || { f3_err "keyword and keyword_tokens must both be set (tokens are the pinyin syllables of the keyword, per model tokens.txt)" bad_config; return 1; }
  printf '%s @%s\n' "$_f3toks" "$_f3kw" > "$_f3kwf.tmp.$$" 2>/dev/null \
    && mv -f "$_f3kwf.tmp.$$" "$_f3kwf" 2>/dev/null \
    || { f3_err "keywords write failed" write_failed; return 1; }
  [ "$(cat "$_f3kwf" 2>/dev/null)" = "$_f3toks @$_f3kw" ] \
    || { f3_err "keywords readback mismatch" write_failed; return 1; }
  f3_state_set wakeword keywords_for "$_f3kw"
  f3_ok "keywords file generated" \
    "{\"file\":\"$(f3_jesc "$_f3kwf")\",\"keyword\":\"$(f3_jesc "$_f3kw")\",\"line\":\"$(f3_jesc "$_f3toks @$_f3kw")\"}"
}
f3_wake_handle() { # one wake event (from daemon event file or simulate)
  _f3now=$(f3_now); _f3last=$(f3_state_get wakeword last_wake 0)
  case "$_f3last" in ''|*[!0-9]*) _f3last=0 ;; esac
  _f3cd=$(f3_cfg wakeword cooldown_seconds)
  if [ $((_f3now - _f3last)) -lt "$_f3cd" ]; then
    printf 'cooldown'; return 1
  fi
  f3_state_set wakeword last_wake "$_f3now"
  _f3cnt=$(f3_state_get wakeword wake_count 0); case "$_f3cnt" in ''|*[!0-9]*) _f3cnt=0 ;; esac
  f3_state_set wakeword wake_count $((_f3cnt + 1))
  _f3act=$(f3_cfg wakeword on_wake); _f3err=""
  case "$_f3act" in
    announce) _f3err=$(f3_announce info "$(f3_cfg wakeword wake_text)") || true ;;
    mqtt) _f3err=$(f3_mqtt_publish "$(f3_cfg wakeword mqtt_topic)" \
            "{\"wake\":true,\"keyword\":\"$(f3_jesc "$(f3_cfg wakeword keyword)")\",\"ts\":$_f3now}") || true ;;
    voicecmd) f3_state_set voicecmd armed_until $((_f3now + 8)); _f3err="" ;;
    hasat) f3_state_set hasat trigger "$_f3now"; _f3err="" ;;
    none) _f3err="" ;;
  esac
  f3_log "wakeword detected keyword=$(f3_cfg wakeword keyword) on_wake=$_f3act err=$_f3err"
  [ -z "$_f3err" ] || { printf '%s' "$_f3err"; return 1; }
  printf '%s' "$_f3act"; return 0
}
f3_act_wakeword() {
  case "$1" in
    gen_keywords) f3_wake_gen_keywords ;;
    start)
      _f3kwf="$F3_TMP/features3/wakeword/keywords.txt"
      if [ "$(f3_state_get wakeword keywords_for "")" != "$(f3_cfg wakeword keyword)" ] \
         || [ ! -s "$_f3kwf" ]; then
        f3_wake_gen_keywords >/dev/null || { f3_wake_gen_keywords; return 1; }
      fi
      f3_kws_start wakeword "$_f3kwf" ;;
    stop) f3_stop_proc wakeword; f3_ok "wake word stopped" 'null' ;;
    simulate) # inject a wake event through the real handler (pipeline test)
      _f3out=$(f3_wake_handle) \
        || { f3_err "wake handler failed: $_f3out" wake_failed; return 1; }
      f3_ok "wake event handled via on_wake=$_f3out" \
        "{\"last_wake\":$(f3_state_get wakeword last_wake 0),\"wake_count\":$(f3_state_get wakeword wake_count 0)}" ;;
    mic_probe)
      _f3out=$(f3_mic_probe wakeword) \
        || { f3_err "mic probe failed: $_f3out" capture_failed; return 1; }
      f3_ok "mic tap works ($(f3_cfg wakeword mic_device))" "{\"bytes\":$_f3out}" ;;
    test)
      _f3bin=$(f3_bin wakeword); _f3binj=null; [ -n "$_f3bin" ] && _f3binj="\"$(f3_jesc "$_f3bin")\""
      _f3mf=$(f3_kws_model_files wakeword); _f3mfrc=$?
      _f3ge=$(f3_guard_mem wakeword); _f3gerc=$?
      set -- $(f3_sens_params wakeword)
      _f3miss=""; [ -n "$_f3bin" ] || _f3miss="KWS二进制"
      [ $_f3mfrc = 0 ] || _f3miss="${_f3miss:+$_f3miss,}唤醒模型"
      [ $_f3gerc = 0 ] || _f3miss="${_f3miss:+$_f3miss,}足够内存"
      _f3lvl=ready; [ -n "$_f3miss" ] && _f3lvl=not_ready
      f3_readiness "$_f3lvl" "离线唤醒词" "$_f3miss" \
        "\"binary\":$_f3binj,\"binary_name\":\"$(f3_jesc "$(f3_cfg wakeword binary_name)")\",\"model_ready\":$([ $_f3mfrc = 0 ] && echo true || echo false),\"model_detail\":\"$(f3_jesc "$_f3mf")\",\"mem_ok\":$([ $_f3gerc = 0 ] && echo true || echo false),\"mem_detail\":\"$(f3_jesc "$_f3ge")\",\"sensitivity\":\"$(f3_cfg wakeword sensitivity)\",\"threshold\":$1,\"score\":$2,\"keyword\":\"$(f3_jesc "$(f3_cfg wakeword keyword)")\"" ;;
    download_model) f3_act_download_model wakeword ;;
    download_binary) f3_act_download_binary wakeword ;;
    *) f3_err "wakeword action must be start/stop/test/gen_keywords/simulate/mic_probe/download_model/download_binary" bad_action; return 1 ;;
  esac
}

# ================= 2.2 offline command words =================
# Preset 30 commands: phrase|backend|arg|pinyin tokens.
# backend: mqtt(arg=cmd name) volume(+/-/mute) announce(text/@time)
#          ir(scene) http(url) none. Tokens are best-effort pinyin
# syllables; adjust to the model's tokens.txt if KWS rejects them.
f3_voicecmd_presets() {
  cat <<'EOF'
开灯|mqtt|开灯|kai deng
关灯|mqtt|关灯|guan deng
全部关灯|mqtt|全部关灯|quan bu guan deng
开夜灯|mqtt|开夜灯|kai ye deng
关夜灯|mqtt|关夜灯|guan ye deng
开空调|mqtt|开空调|kai kong tiao
关空调|mqtt|关空调|guan kong tiao
调高温度|mqtt|调高温度|tiao gao wen du
调低温度|mqtt|调低温度|tiao di wen du
打开窗帘|mqtt|打开窗帘|da kai chuang lian
关闭窗帘|mqtt|关闭窗帘|guan bi chuang lian
打开电视|mqtt|打开电视|da kai dian shi
关闭电视|mqtt|关闭电视|guan bi dian shi
打开风扇|mqtt|打开风扇|da kai feng shan
关闭风扇|mqtt|关闭风扇|guan bi feng shan
打开加湿器|mqtt|打开加湿器|da kai jia shi qi
关闭加湿器|mqtt|关闭加湿器|guan bi jia shi qi
热水器打开|mqtt|热水器打开|re shui qi da kai
热水器关闭|mqtt|热水器关闭|re shui qi guan bi
扫地机器人开始|mqtt|扫地机器人开始|sao di ji qi ren kai shi
停止扫地|mqtt|停止扫地|ting zhi sao di
音量大一点|volume|+|yin liang da yi dian
音量小一点|volume|-|yin liang xiao yi dian
静音|volume|mute|jing yin
播放|mqtt|播放|bo fang
暂停|mqtt|暂停|zan ting
下一首|mqtt|下一首|xia yi shou
上一首|mqtt|上一首|shang yi shou
现在几点|announce|@time|xian zai ji dian
今天天气|mqtt|今天天气|jin tian tian qi
EOF
}
f3_voicecmd_table() { # presets + optional custom file (same TSV format)
  f3_voicecmd_presets
  if [ "$(f3_cfg voicecmd use_custom_file)" = "1" ]; then
    _f3cf=$(f3_cfg voicecmd commands_file)
    [ -f "$_f3cf" ] && grep -v '^#' "$_f3cf" 2>/dev/null | grep -v '^$'
  fi
}
f3_voicecmd_normalize() { # strip spaces/punctuation for rule matching
  printf '%s' "$1" | tr -d ' \t\r\n' \
    | sed 's/，//g; s/。//g; s/！//g; s/？//g; s/、//g; s/；//g; s/：//g; s/[,.!?;:]//g; s/请//g; s/帮我//g; s/一下//g; s/吧$//'
}
f3_voicecmd_match() { # <text> -> "phrase|backend|arg" or empty rc1
  _f3text=$(f3_voicecmd_normalize "$1")
  [ -n "$_f3text" ] || return 1
  _f3mode=$(f3_cfg voicecmd match_mode)
  f3_voicecmd_table | awk -F'|' -v text="$_f3text" -v mode="$_f3mode" '
    { phrase=$1
      if(text==phrase){ print $1"|"$2"|"$3; exact=1; exit }
      if(mode=="contains" && index(text,phrase)>0 && length(phrase)>bestlen){
        bestlen=length(phrase); best=$1"|"$2"|"$3 } }
    END{ if(!exact && best!="") print best; else if(!exact) exit 1 }'
}
f3_voicecmd_exec_one() { # <phrase> <backend> <arg> -> 0 ok else prints reason
  case "$2" in
    mqtt)
      _f3payload="{\"cmd\":\"$(f3_jesc "${3:-$1}")\",\"phrase\":\"$(f3_jesc "$1")\",\"ts\":$(f3_now)}"
      f3_mqtt_publish "$(f3_cfg voicecmd mqtt_topic)" "$_f3payload" ;;
    volume)
      _f3cur=$(f3_vol_get) || { printf 'volume_read_failed (amixer)'; return 1; }
      _f3step=$(f3_cfg voicecmd volume_step)
      case "$3" in
        +) _f3new=$((_f3cur + _f3step)) ;;
        -) _f3new=$((_f3cur - _f3step)) ;;
        mute) f3_state_set voicecmd pre_mute_vol "$_f3cur"; _f3new=0 ;;
        *) printf 'bad volume arg: %s' "$3"; return 1 ;;
      esac
      [ "$_f3new" -gt 100 ] && _f3new=100; [ "$_f3new" -lt 0 ] && _f3new=0
      f3_vol_set "$_f3new" || { printf 'volume_set_readback_failed'; return 1; }
      printf 'volume=%s' "$_f3new"; return 0 ;;
    announce)
      _f3txt="$3"
      [ "$_f3txt" = "@time" ] && _f3txt="现在是$(date +%H点%M分 2>/dev/null)"
      f3_announce info "$_f3txt" ;;
    ir) f3_ir_scene_run "$3" ;;
    http)
      f3_have curl || { printf 'binary_missing:curl'; return 1; }
      f3_timeout 10 curl -fsS --proto =http,https --proto-redir =http,https -X POST --data-urlencode "cmd=$1" -- "$3" >/dev/null 2>&1 \
        || { printf 'http_post_failed: %s' "$3"; return 1; }
      return 0 ;;
    none) printf 'no_backend'; return 0 ;;
    *) printf 'unknown_backend:%s' "$2"; return 1 ;;
  esac
}
f3_act_voicecmd() {
  case "$1" in
    list_commands)
      _f3rows=""; _f3first=1; _f3n=0
      while IFS='|' read -r _f3ph _f3be _f3arg _f3tok; do
        [ -n "$_f3ph" ] || continue; _f3n=$((_f3n+1))
        [ "$_f3first" = "1" ] && _f3first=0 || _f3rows="$_f3rows,"
        _f3rows="$_f3rows{\"phrase\":\"$(f3_jesc "$_f3ph")\",\"backend\":\"$_f3be\",\"arg\":\"$(f3_jesc "$_f3arg")\"}"
      done <<EOF
$(f3_voicecmd_table)
EOF
      f3_ok "voice commands" "{\"count\":$_f3n,\"commands\":[$_f3rows]}" ;;
    match) shift; [ -n "$*" ] || { f3_err "text required" bad_args; return 1; }
      _f3m=$(f3_voicecmd_match "$*") \
        || { f3_err "no command matched: $* (fallback=$(f3_cfg voicecmd fallback))" no_match; return 1; }
      _f3ph="${_f3m%%|*}"; _f3rest="${_f3m#*|}"; _f3be="${_f3rest%%|*}"; _f3arg="${_f3rest#*|}"
      f3_ok "matched" "{\"phrase\":\"$(f3_jesc "$_f3ph")\",\"backend\":\"$_f3be\",\"arg\":\"$(f3_jesc "$_f3arg")\"}" ;;
    exec) shift; [ -n "$*" ] || { f3_err "text required" bad_args; return 1; }
      _f3m=$(f3_voicecmd_match "$*")
      if [ -z "$_f3m" ]; then
        # rule-match miss -> configured fallback (announce/mqtt/none);
        # this is the local兜底, cloud dual-AI handoff is via MQTT topic
        _f3fb=$(f3_cfg voicecmd fallback); _f3fberr=""
        case "$_f3fb" in
          announce) _f3fberr=$(f3_announce info "$(f3_cfg voicecmd fallback_text)") || true ;;
          mqtt) _f3fberr=$(f3_mqtt_publish "$(f3_cfg voicecmd mqtt_topic)" \
                  "{\"unmatched\":\"$(f3_jesc "$*")\",\"ts\":$(f3_now)}") || true ;;
          none) _f3fberr="" ;;
        esac
        f3_state_set voicecmd last_unmatched "$*"; f3_state_set voicecmd last_ts "$(f3_now)"
        if [ -n "$_f3fberr" ]; then
          f3_err "no command matched and fallback $_f3fb failed: $_f3fberr" no_match; return 1
        fi
        printf '{"ok":false,"error":"no command matched: %s","code":"no_match","data":{"fallback":"%s","fallback_done":true}}\n' \
          "$(f3_jesc "$*")" "$_f3fb"; return 1
      fi
      _f3ph="${_f3m%%|*}"; _f3rest="${_f3m#*|}"; _f3be="${_f3rest%%|*}"; _f3arg="${_f3rest#*|}"
      _f3out=$(f3_voicecmd_exec_one "$_f3ph" "$_f3be" "$_f3arg"); _f3rc=$?
      f3_state_set voicecmd last_phrase "$_f3ph"; f3_state_set voicecmd last_ts "$(f3_now)"
      f3_state_set voicecmd last_error "$([ $_f3rc = 0 ] && echo '' || echo "$_f3out")"
      [ "$_f3rc" = "0" ] || { f3_err "command $_f3ph via $_f3be failed: $_f3out" exec_failed; return 1; }
      f3_ok "command executed" \
        "{\"phrase\":\"$(f3_jesc "$_f3ph")\",\"backend\":\"$_f3be\",\"detail\":\"$(f3_jesc "$_f3out")\"}" ;;
    gen_keywords)
      f3_ensure; mkdir -p "$F3_TMP/features3/voicecmd" 2>/dev/null
      _f3kwf="$F3_TMP/features3/voicecmd/keywords.txt"
      f3_voicecmd_table | awk -F'|' '$4!=""{printf "%s @%s\n", $4, $1}' > "$_f3kwf.tmp.$$" 2>/dev/null \
        && mv -f "$_f3kwf.tmp.$$" "$_f3kwf" 2>/dev/null \
        || { f3_err "keywords write failed" write_failed; return 1; }
      _f3n=$(wc -l < "$_f3kwf" | tr -d ' ')
      [ "$_f3n" -ge 30 ] || { f3_err "keywords file has only $_f3n lines" write_failed; return 1; }
      f3_ok "voicecmd keywords generated" "{\"file\":\"$(f3_jesc "$_f3kwf")\",\"count\":$_f3n}" ;;
    start)
      _f3kwf="$F3_TMP/features3/voicecmd/keywords.txt"
      [ -s "$_f3kwf" ] || f3_act_voicecmd gen_keywords >/dev/null
      f3_kws_start voicecmd "$_f3kwf" ;;
    stop) f3_stop_proc voicecmd; f3_ok "voicecmd KWS stopped" 'null' ;;
    test)
      _f3bin=$(f3_bin voicecmd); _f3binj=null; [ -n "$_f3bin" ] && _f3binj="\"$(f3_jesc "$_f3bin")\""
      _f3mf=$(f3_kws_model_files voicecmd); _f3mfrc=$?
      _f3n=$(f3_voicecmd_table | wc -l | tr -d ' ')
      _f3miss=""; [ -n "$_f3bin" ] || _f3miss="KWS二进制(语音触发不可用，规则匹配仍可用)"
      [ $_f3mfrc = 0 ] || _f3miss="${_f3miss:+$_f3miss,}KWS模型(语音触发不可用，规则匹配仍可用)"
      _f3lvl=ready; [ -n "$_f3miss" ] && _f3lvl=degraded
      f3_readiness "$_f3lvl" "离线语音指令" "$_f3miss" \
        "\"binary\":$_f3binj,\"model_ready\":$([ $_f3mfrc = 0 ] && echo true || echo false),\"model_detail\":\"$(f3_jesc "$_f3mf")\",\"commands\":$_f3n,\"match_mode\":\"$(f3_cfg voicecmd match_mode)\"" ;;
    download_model) f3_act_download_model voicecmd ;;
    download_binary) f3_act_download_binary voicecmd ;;
    *) f3_err "voicecmd action must be list_commands/match/exec/start/stop/test/gen_keywords/download_model/download_binary" bad_action; return 1 ;;
  esac
}

# ================= 2.3 HA voice satellite (Wyoming thin client) =================
# Wyoming protocol: one JSON header line per event, optional data JSON
# (data_length bytes) and binary payload (payload_length bytes).
# describe/test and run_once (record -> pipeline -> transcript/TTS
# playback) are implemented in shell+awk over nc. A native thin
# binary (wyoming-satellite-thin) is optional; without it, start arms
# wake-triggered run_once instead of pretending to stream.
f3_wyoming_describe() { # -> info JSON line or prints reason rc1
  _f3host=$(f3_cfg hasat host); _f3port=$(f3_cfg hasat port)
  [ -n "$_f3host" ] || { printf 'host_not_configured (set hasat.host to HA/NAS Wyoming server)'; return 1; }
  f3_have nc || { printf 'binary_missing:nc'; return 1; }
  f3_ensure; _f3resp="$F3_TMP/features3/.wyoming_describe.$$"
  printf '{"type":"describe"}\n' \
    | f3_timeout 8 ${LX_NC:-/usr/libexec/webui/busybox nc} -w 5 "$_f3host" "$_f3port" > "$_f3resp" 2>/dev/null
  _f3line=$(head -c 65536 "$_f3resp" 2>/dev/null | head -1); rm -f "$_f3resp"
  case "$_f3line" in
    *'"type"'*'"info"'*|*'"type":"info"'*) printf '%s' "$_f3line"; return 0 ;;
    '') printf 'no_response from %s:%s (Wyoming server down / wrong port? default 10400)' "$_f3host" "$_f3port"; return 1 ;;
    *) printf 'unexpected_response: %s' "$(printf '%s' "$_f3line" | cut -c1-160)"; return 1 ;;
  esac
}
f3_wyoming_parse() { # <resp_file> <pcm_out> -> "transcript<TAB>rate<TAB>pcm_bytes"
  _f3resp="$1"; _f3pcm="$2"
  _f3sz=$(wc -c < "$_f3resp" 2>/dev/null | tr -d ' ')
  case "$_f3sz" in ''|*[!0-9]*) _f3sz=0 ;; esac
  [ "$_f3sz" -gt 0 ] && [ "$_f3sz" -le 16777216 ] \
    || { printf 'bad_response_size:%s' "$_f3sz"; return 1; }
  : > "$_f3pcm" 2>/dev/null || { printf 'pcm_out_unwritable'; return 1; }
  f3_hex_bytes "$_f3resp" | LC_ALL=C awk -v pcm="$_f3pcm" '
    function hexv(s,   v,i){ v=0; for(i=1;i<=length(s);i++) v=v*16+index("0123456789abcdef",substr(s,i,1))-1; return v }
    function byteat(i){ return hexv(substr(hex, i*2-1, 2)) }
    function decode(a,b,   s,i){ s=""; for(i=a;i<b;i++) s=s sprintf("%c", byteat(i)); return s }
    function field(s,name,   re){ re="\"" name "\"[ ]*:[ ]*[0-9]+"
      if(match(s,re)){ t=substr(s,RSTART,RLENGTH); sub(/[^0-9]*$/,"",t); sub(/^[^:]*:/,"",t); return t+0 } return 0 }
    function utf8(cp){ if(cp<128) return sprintf("%c",cp)
      if(cp<2048) return sprintf("%c%c",192+int(cp/64),128+cp%64)
      return sprintf("%c%c%c",224+int(cp/4096),128+int(cp/64)%64,128+cp%64) }
    function json_text(s,   i,out,c,n,hex4){
      i=index(s,"\"text\""); if(!i) return ""
      s=substr(s,i+6); i=index(s,"\""); if(!i) return ""; s=substr(s,i+1)
      out=""
      while(length(s)>0){ c=substr(s,1,1); s=substr(s,2)
        if(c=="\"") break
        if(c=="\\"){ n=substr(s,1,1); s=substr(s,2)
          if(n=="n") out=out " "; else if(n=="u"){ hex4=substr(s,1,4); s=substr(s,5)
            cp=0; for(k=1;k<=4;k++) cp=cp*16+index("0123456789abcdef",tolower(substr(hex4,k,1)))-1
            out=out utf8(cp) }
          else out=out n }
        else out=out c }
      return out }
    { hex=hex $0 }
    END{ total=length(hex)/2; pos=1; transcript=""; rate=0; pcmbytes=0
      while(pos<=total){
        nl=pos; while(nl<=total && byteat(nl)!=10) nl++
        if(nl>total) break
        header=decode(pos,nl); pos=nl+1
        type=""; if(match(header,/"type"[ ]*:[ ]*"[a-z-]+"/)){
          t=substr(header,RSTART,RLENGTH); sub(/.*"type"[ ]*:[ ]*"/,"",t); sub(/"$/,"",t); type=t }
        dlen=field(header,"data_length"); plen=field(header,"payload_length")
        data=""
        if(dlen>0){ data=decode(pos,pos+dlen); pos+=dlen }
        if(type=="transcript"){ tt=json_text(header data); if(tt!="") transcript=tt }
        if(type=="audio-start"){ r=field(header data,"rate"); if(r>0) rate=r }
        if(plen>0){
          if(type=="audio-chunk"){
            for(i=pos;i<pos+plen && i<=total;i++) printf "%c", byteat(i) > pcm
            pcmbytes+=plen }
          pos+=plen }
        if(type=="" && dlen==0 && plen==0) break
      }
      printf "%s\t%d\t%d", transcript, rate, pcmbytes }'
}
f3_pcm_to_wav() { # <pcm> <rate> <wav>
  _f3psz=$(wc -c < "$1" 2>/dev/null | tr -d ' ')
  LC_ALL=C awk -v rate="$2" -v data="$_f3psz" '
    function u32(n){ printf "%c%c%c%c", n%256, int(n/256)%256, int(n/65536)%256, int(n/16777216)%256 }
    function u16(n){ printf "%c%c", n%256, int(n/256)%256 }
    BEGIN{ printf "RIFF"; u32(36+data); printf "WAVEfmt "; u32(16); u16(1); u16(1)
      u32(rate); u32(rate*2); u16(2); u16(16); printf "data"; u32(data) }' > "$3.tmp.$$" 2>/dev/null \
    && cat "$1" >> "$3.tmp.$$" 2>/dev/null && mv -f "$3.tmp.$$" "$3" 2>/dev/null
}
f3_hasat_run_once() { # record -> Wyoming pipeline -> transcript + TTS play
  _f3host=$(f3_cfg hasat host); _f3port=$(f3_cfg hasat port)
  [ -n "$_f3host" ] || { f3_err "host_not_configured (set hasat.host)" bad_config; return 1; }
  _f3ge=$(f3_guard_mem hasat) || { f3_err "$_f3ge" low_memory; return 1; }
  f3_have nc || { f3_err "binary_missing: nc" binary_missing; return 1; }
  f3_ensure; mkdir -p "$F3_TMP/features3/hasat" 2>/dev/null
  _f3wav="$F3_TMP/features3/hasat/input.wav"
  _f3out=$(f3_record_wav "$(f3_cfg hasat mic_device)" "$(f3_cfg hasat mic_rate)" \
             "$(f3_cfg hasat record_seconds)" "$_f3wav") \
    || { f3_state_set hasat last_error "$_f3out"; f3_err "record failed: $_f3out" capture_failed; return 1; }
  _f3stream="$F3_TMP/features3/hasat/stream.bin"
  _f3resp="$F3_TMP/features3/hasat/resp.bin"
  _f3pcmbytes=$(( $(wc -c < "$_f3wav" | tr -d ' ') - 44 ))
  {
    printf '{"type":"run-pipeline","data":{"start_stage":"asr","end_stage":"tts","restart_on_end":false}}\n'
    printf '{"type":"audio-start","data":{"rate":%s,"width":2,"channels":1}}\n' "$(f3_cfg hasat mic_rate)"
    _f3off=0
    while [ "$_f3off" -lt "$_f3pcmbytes" ]; do
      _f3chunk=4096; [ $((_f3pcmbytes - _f3off)) -lt 4096 ] && _f3chunk=$((_f3pcmbytes - _f3off))
      printf '{"type":"audio-chunk","data":{"rate":%s,"width":2,"channels":1},"payload_length":%s}\n' \
        "$(f3_cfg hasat mic_rate)" "$_f3chunk"
      dd if="$_f3wav" bs=1 skip=$((44 + _f3off)) count="$_f3chunk" 2>/dev/null
      _f3off=$((_f3off + _f3chunk))
    done
    printf '{"type":"audio-stop"}\n'
  } > "$_f3stream" 2>/dev/null || { f3_err "stream build failed" write_failed; return 1; }
  f3_timeout $(($(f3_cfg hasat timeout_seconds) + 5)) \
    ${LX_NC:-/usr/libexec/webui/busybox nc} -w "$(f3_cfg hasat timeout_seconds)" "$_f3host" "$_f3port" \
    < "$_f3stream" > "$_f3resp" 2>/dev/null
  _f3parsed=$(f3_wyoming_parse "$_f3resp" "$F3_TMP/features3/hasat/tts.pcm") || {
    # empty/invalid Wyoming response: never treat the error string as a transcript
    f3_state_set hasat last_transcript ""
    f3_state_set hasat last_run "$(f3_now)"
    f3_state_set hasat last_error "pipeline_failed: $_f3parsed"
    f3_err "Wyoming pipeline failed: $_f3parsed (resp $(wc -c < "$_f3resp" 2>/dev/null | tr -d ' ') bytes from $_f3host:$_f3port; check HA Assist pipeline)" pipeline_failed
    return 1
  }
  _f3transcript=$(printf '%s' "$_f3parsed" | cut -f1)
  _f3rate=$(printf '%s' "$_f3parsed" | cut -f2)
  _f3ttsbytes=$(printf '%s' "$_f3parsed" | cut -f3)
  case "$_f3rate" in ''|*[!0-9]*|0) _f3rate=$(f3_cfg hasat snd_rate) ;; esac
  case "$_f3ttsbytes" in ''|*[!0-9]*) _f3ttsbytes=0 ;; esac
  _f3played=false; _f3playerr=""
  if [ "$_f3ttsbytes" -gt 0 ]; then
    if f3_pcm_to_wav "$F3_TMP/features3/hasat/tts.pcm" "$_f3rate" "$F3_TMP/features3/hasat/tts.wav"; then
      _f3playerr=$(f3_play_wav "$F3_TMP/features3/hasat/tts.wav") && _f3played=true
    else _f3playerr="tts_wav_wrap_failed"; fi
  elif [ -n "$_f3transcript" ] && [ "$(f3_cfg hasat announce_result)" = "1" ]; then
    _f3playerr=$(f3_announce info "$_f3transcript") && _f3played=true
  fi
  f3_state_set hasat last_transcript "$_f3transcript"
  f3_state_set hasat last_run "$(f3_now)"
  f3_state_set hasat last_error "$_f3playerr"
  if [ -z "$_f3transcript" ] && [ "$_f3ttsbytes" = "0" ]; then
    f3_err "Wyoming pipeline returned no transcript and no TTS audio (resp $(wc -c < "$_f3resp" 2>/dev/null | tr -d ' ') bytes; check HA Assist pipeline stages)" pipeline_failed
    return 1
  fi
  f3_ok "HA pipeline done" \
    "{\"transcript\":\"$(f3_jesc "$_f3transcript")\",\"tts_bytes\":$_f3ttsbytes,\"tts_rate\":$_f3rate,\"played\":$_f3played,\"play_error\":\"$(f3_jesc "$_f3playerr")\"}"
}
f3_act_hasat() {
  case "$1" in
    test)
      _f3info=$(f3_wyoming_describe) \
        || { f3_state_set hasat last_error "$_f3info"; f3_err "Wyoming test failed: $_f3info" connect_failed; return 1; }
      f3_state_set hasat last_test "$(f3_now)"; f3_state_set hasat last_error ""
      _f3asr=$(printf '%s' "$_f3info" | awk '{i=index($0,"\"asr\""); if(i){s=substr($0,i); if(match(s,/"name"[ ]*:[ ]*"[^"]*"/)){t=substr(s,RSTART,RLENGTH); sub(/.*"name"[ ]*:[ ]*"/,"",t); sub(/"$/,"",t); print t}}}')
      _f3tts=$(printf '%s' "$_f3info" | awk '{i=index($0,"\"tts\""); if(i){s=substr($0,i); if(match(s,/"name"[ ]*:[ ]*"[^"]*"/)){t=substr(s,RSTART,RLENGTH); sub(/.*"name"[ ]*:[ ]*"/,"",t); sub(/"$/,"",t); print t}}}')
      f3_ok "Wyoming server reachable at $(f3_cfg hasat host):$(f3_cfg hasat port)" \
        "{\"asr\":\"$(f3_jesc "$_f3asr")\",\"tts\":\"$(f3_jesc "$_f3tts")\",\"info_bytes\":${#_f3info}}" ;;
    run_once) f3_hasat_run_once ;;
    parse_response) # <resp_file> [wav_out] protocol parser (test/debug)
      [ -f "$2" ] || { f3_err "file not found: $2" bad_args; return 1; }
      f3_ensure; _f3pcm="$F3_TMP/features3/hasat_parse.pcm"
      _f3parsed=$(f3_wyoming_parse "$2" "$_f3pcm") \
        || { f3_err "parse failed: $_f3parsed" parse_failed; return 1; }
      _f3tr=$(printf '%s' "$_f3parsed" | cut -f1)
      _f3rate=$(printf '%s' "$_f3parsed" | cut -f2)
      _f3bytes=$(printf '%s' "$_f3parsed" | cut -f3)
      _f3wavout="${3:-$F3_TMP/features3/hasat_parse.wav}"
      case "$_f3rate" in ''|*[!0-9]*|0) _f3rate=$(f3_cfg hasat snd_rate) ;; esac
      if [ "${_f3bytes:-0}" -gt 0 ]; then
        f3_pcm_to_wav "$_f3pcm" "$_f3rate" "$_f3wavout" \
          || { f3_err "wav wrap failed" write_failed; return 1; }
      fi
      f3_ok "Wyoming response parsed" \
        "{\"transcript\":\"$(f3_jesc "$_f3tr")\",\"rate\":$_f3rate,\"tts_bytes\":${_f3bytes:-0},\"wav\":\"$(f3_jesc "$_f3wavout")\"}" ;;
    start)
      _f3bin=$(f3_bin hasat)
      if [ -n "$_f3bin" ]; then
        [ -n "$(f3_cfg hasat host)" ] || { f3_err "host_not_configured (set hasat.host)" bad_config; return 1; }
        _f3ge=$(f3_guard_mem hasat) || { f3_err "$_f3ge" low_memory; return 1; }
        _f3pid=$(f3_start_proc hasat "$F3_TMP/features3/hasat.log" \
          "$_f3bin" --host "$(f3_cfg hasat host)" --port "$(f3_cfg hasat port)" \
          --name "$(f3_cfg hasat satellite_name)" --mic-device "$(f3_cfg hasat mic_device)" \
          $(f3_cfg hasat extra_args)) \
          || { f3_state_set hasat last_error "$_f3pid"; f3_err "satellite start failed: $_f3pid" start_failed; return 1; }
        f3_state_set hasat armed 0
        f3_ok "HA satellite thin client running" "{\"pid\":$_f3pid,\"binary\":\"$(f3_jesc "$_f3bin")\",\"mode\":\"native\"}"
      else
        # no native client: arm wake-triggered run_once, verified by describe
        _f3info=$(f3_wyoming_describe) \
          || { f3_err "cannot arm satellite: $_f3info (native binary $(f3_cfg hasat binary_name) also missing)" connect_failed; return 1; }
        f3_state_set hasat armed 1; f3_state_set hasat last_error ""
        f3_ok "HA satellite armed (shell Wyoming client; wake word or run_once triggers pipeline; native binary missing is not required for this mode)" \
          "{\"mode\":\"armed_trigger\",\"host\":\"$(f3_jesc "$(f3_cfg hasat host)")\",\"port\":$(f3_cfg hasat port)}"
      fi ;;
    stop) f3_stop_proc hasat; f3_state_set hasat armed 0
      f3_ok "HA satellite stopped/disarmed" 'null' ;;
    download_binary) f3_act_download_binary hasat ;;
    *) f3_err "hasat action must be test/run_once/start/stop/parse_response/download_binary" bad_action; return 1 ;;
  esac
}

# ================= 2.4 Spotify Connect (librespot) =================
f3_act_spotify() {
  case "$1" in
    start)
      _f3bin=$(f3_bin spotify) || { f3_missing_json spotify; return 1; }
      _f3ge=$(f3_guard_mem spotify) || { f3_err "$_f3ge" low_memory; return 1; }
      _f3cache=$(f3_cfg spotify cache_dir); _f3cap=$(f3_cfg spotify cache_cap_mb)
      _f3ge=$(f3_guard_cache spotify "$_f3cache" "$_f3cap") \
        || { f3_err "cache guard: $_f3ge" cache_guard; return 1; }
      _f3fst=$(f3_mount_fstype "$_f3cache")
      set -- "$_f3bin" --name "$(f3_cfg spotify device_name)" \
        --bitrate "$(f3_cfg spotify bitrate)" --cache "$_f3cache" \
        --backend "$(f3_cfg spotify backend)" --device "$(f3_cfg spotify output_device)" \
        --initial-volume "$(f3_cfg spotify initial_volume)"
      [ "$(f3_cfg spotify volume_normalisation)" = "1" ] && set -- "$@" --enable-volume-normalisation
      if [ -n "$(f3_cfg spotify username)" ]; then
        # NOTE: password in argv is visible in ps; zeroconf (default,
        # no username) avoids storing credentials at all.
        set -- "$@" --username "$(f3_cfg spotify username)" --password "$(f3_cfg spotify password)"
      fi
      [ "$(f3_cfg spotify zeroconf)" = "0" ] && set -- "$@" --disable-discovery
      # shellcheck disable=SC2046
      set -- "$@" $(f3_cfg spotify extra_args)
      _f3pid=$(f3_start_proc spotify "$F3_TMP/features3/spotify.log" "$@") \
        || { f3_state_set spotify last_error "$_f3pid"; f3_err "librespot start failed: $_f3pid" start_failed; return 1; }
      f3_ok "Spotify Connect receiver running as $(f3_cfg spotify device_name) (cache tmpfs-capped ${_f3cap}MB on $_f3fst)" \
        "{\"pid\":$_f3pid,\"binary\":\"$(f3_jesc "$_f3bin")\",\"cache_dir\":\"$(f3_jesc "$_f3cache")\",\"cache_mb\":$(f3_dir_mb "$_f3cache"),\"cache_cap_mb\":$_f3cap,\"zeroconf\":$(f3_bool "$(f3_cfg spotify zeroconf)")}" ;;
    stop) f3_stop_proc spotify; f3_ok "Spotify Connect stopped" 'null' ;;
    purge_cache)
      _f3cache=$(f3_cfg spotify cache_dir)
      case "$_f3cache" in /data|/data/*|/|/usr|/etc) f3_err "refusing to purge unsafe cache_dir: $_f3cache" bad_config; return 1 ;; esac
      rm -rf "$_f3cache" 2>/dev/null; mkdir -p "$_f3cache" 2>/dev/null
      _f3sz=$(f3_dir_mb "$_f3cache")
      [ "$_f3sz" = "0" ] || { f3_err "cache purge incomplete: ${_f3sz}MB remains" purge_failed; return 1; }
      f3_ok "Spotify cache purged" "{\"cache_dir\":\"$(f3_jesc "$_f3cache")\",\"cache_mb\":0}" ;;
    test)
      _f3bin=$(f3_bin spotify); _f3binj=null; [ -n "$_f3bin" ] && _f3binj="\"$(f3_jesc "$_f3bin")\""
      _f3cache=$(f3_cfg spotify cache_dir)
      _f3miss=""; [ -n "$_f3bin" ] || _f3miss="librespot二进制"
      _f3lvl=ready; [ -n "$_f3miss" ] && _f3lvl=not_ready
      f3_readiness "$_f3lvl" "Spotify Connect" "$_f3miss" \
        "\"binary\":$_f3binj,\"binary_name\":\"librespot\",\"cache_dir\":\"$(f3_jesc "$_f3cache")\",\"cache_fstype\":\"$(f3_mount_fstype "$_f3cache")\",\"cache_mb\":$(f3_dir_mb "$_f3cache"),\"cache_cap_mb\":$(f3_cfg spotify cache_cap_mb),\"account_configured\":$([ -n "$(f3_cfg spotify username)" ] && echo true || echo false),\"note\":\"需要 Spotify Premium；局域网发现无需保存密码\"" ;;
    download_binary) f3_act_download_binary spotify ;;
    *) f3_err "spotify action must be start/stop/test/purge_cache/download_binary" bad_action; return 1 ;;
  esac
}

# ================= 2.5 Squeezelite (LMS terminal) =================
f3_squeeze_fifo() { printf '/tmp/squeeze-audio'; }
f3_squeeze_stop_all() {
  f3_stop_proc squeeze
  # runner shell death does not kill squeezelite child in pipeline
  for _f3p in $(pidof squeezelite 2>/dev/null); do kill -TERM "$_f3p" 2>/dev/null; done
  sleep 0.5 2>/dev/null || sleep 1
  for _f3p in $(pidof squeezelite 2>/dev/null); do kill -9 "$_f3p" 2>/dev/null; done
  rm -f /tmp/squeeze_chunk.* 2>/dev/null
  _f3bp=$(cat /tmp/audio_bridge_squeeze.pid 2>/dev/null)
  case "$_f3bp" in ''|*[!0-9]*) ;; *) kill -TERM "$_f3bp" 2>/dev/null ;; esac
  /usr/bin/audio_arbiter releaseall squeeze bridge >/dev/null 2>&1
  rm -f /tmp/audio_bridge_squeeze.busy 2>/dev/null
}
f3_act_squeeze() {
  case "$1" in
    start)
      _f3bin=$(f3_bin squeeze) || { f3_missing_json squeeze; return 1; }
      [ -n "$(f3_cfg squeeze server)" ] \
        || { f3_err "尚未填写 LMS 服务器地址（squeeze.server），请先在服务页填写后保存" bad_config; return 1; }
      if [ "$(f3_cfg squeeze exclusive_snapcast)" = "1" ] \
         && pidof snapclient >/dev/null 2>&1; then
        f3_err "Snapcast 客户端正在运行，Squeezelite 与 Snapcast 多房间不能同时运行（请先停 Snapcast 或关闭 exclusive_snapcast）" conflict
        return 1
      fi
      _f3ge=$(f3_guard_mem squeeze) || { f3_err "$_f3ge" low_memory; return 1; }
      f3_ensure; mkdir -p /data/webui/services 2>/dev/null
      _f3fifo=$(f3_squeeze_fifo)
      [ -p "$_f3fifo" ] || { rm -f "$_f3fifo"; mkfifo "$_f3fifo" 2>/dev/null; }
      # bridge (arbitration owner=squeeze/bridge, silence-head gate)
      _f3bp=$(cat /tmp/audio_bridge_squeeze.pid 2>/dev/null)
      case "$_f3bp" in ''|*[!0-9]*) _f3bp="" ;; esac
      if [ -z "$_f3bp" ] || [ ! -d "/proc/$_f3bp" ]; then
        ( /usr/bin/audio_bridge "$_f3fifo" 44100 squeeze </dev/null >>"$F3_TMP/features3/squeeze-bridge.log" 2>&1 & )
        sleep 0.5 2>/dev/null || sleep 1
      fi
      # runner: squeezelite -o - (stdout, no ALSA) -> silence gate
      # (drop+pace idle silence so bridge/arbiter never hold on
      # silence and CPU does not spin) -> FIFO -> audio_bridge.
      _f3run=/data/webui/services/run_squeeze.sh
      {
        printf '#!/bin/sh\n'
        printf 'FIFO=%s\n' "'$_f3fifo'"
        printf 'exec 3<>"$FIFO"\n'
        printf '%s -s %s -n %s -o - -b %s:%s -r %s %s 2>>%s | while :; do\n' \
          "'$_f3bin'" "'$(f3_cfg squeeze server):$(f3_cfg squeeze port)'" \
          "'$(f3_cfg squeeze player_name)'" "$(f3_cfg squeeze buffer_kb)" "$(f3_cfg squeeze buffer_kb)" \
          "$(f3_cfg squeeze max_rate)" "$(f3_cfg squeeze extra_args)" "'$F3_TMP/features3/squeeze.log'"
        printf '  dd bs=16384 count=1 of=/tmp/squeeze_chunk.$$ 2>/dev/null || break\n'
        printf '  [ -s /tmp/squeeze_chunk.$$ ] || break\n'
        printf '  if tr -d "\\000" < /tmp/squeeze_chunk.$$ | grep -q .; then cat /tmp/squeeze_chunk.$$ >&3; else sleep 0.08 2>/dev/null || sleep 1; fi\n'
        printf 'done\n'
      } > "$_f3run.tmp.$$" 2>/dev/null && mv -f "$_f3run.tmp.$$" "$_f3run" && chmod 755 "$_f3run"
      _f3pid=$(f3_start_proc squeeze "$F3_TMP/features3/squeeze.log" /bin/sh "$_f3run") \
        || { f3_state_set squeeze last_error "$_f3pid"; f3_err "Squeezelite 启动失败：$_f3pid" start_failed; return 1; }
      sleep 1
      if ! kill -0 "$_f3pid" 2>/dev/null; then
        f3_squeeze_stop_all
        f3_err "Squeezelite 启动后立即退出（见 squeeze.log，LMS 地址/端口是否正确）" start_failed; return 1
      fi
      f3_ok "Squeezelite 已启动（LMS $(f3_cfg squeeze server):$(f3_cfg squeeze port)，stdout→FIFO→桥接，仲裁 owner=squeeze；无 LMS 播放时不占用扬声器）" \
        "{\"pid\":$_f3pid,\"binary\":\"$(f3_jesc "$_f3bin")\",\"output\":\"stdout_fifo\"}" ;;
    stop) f3_squeeze_stop_all; f3_ok "Squeezelite 已停止（桥接与仲裁占用已释放）" 'null' ;;
    test)
      _f3bin=$(f3_bin squeeze); _f3binj=null; [ -n "$_f3bin" ] && _f3binj="\"$(f3_jesc "$_f3bin")\""
      _f3srv=$(f3_cfg squeeze server); _f3reach=null
      if [ -n "$_f3srv" ] && f3_have nc; then
        if printf '' | f3_timeout 5 ${LX_NC:-/usr/libexec/webui/busybox nc} -w 3 "$_f3srv" "$(f3_cfg squeeze port)" >/dev/null 2>&1; then
          _f3reach=true; else _f3reach=false; fi
      fi
      _f3snap=false; pidof snapclient >/dev/null 2>&1 && _f3snap=true
      _f3miss=""; [ -n "$_f3bin" ] || _f3miss="squeezelite二进制"
      [ -n "$_f3srv" ] || _f3miss="${_f3miss:+$_f3miss,}LMS服务器地址"
      [ "$_f3reach" = "false" ] && _f3miss="${_f3miss:+$_f3miss,}LMS服务器连通"
      [ "$_f3snap" = "true" ] && _f3miss="${_f3miss:+$_f3miss,}停用Snapcast(冲突)"
      _f3lvl=ready; [ -n "$_f3miss" ] && _f3lvl=not_ready
      f3_readiness "$_f3lvl" "Squeezelite" "$_f3miss" \
        "\"binary\":$_f3binj,\"server\":\"$(f3_jesc "$_f3srv")\",\"port\":$(f3_cfg squeeze port),\"server_reachable\":$_f3reach,\"snapclient_running\":$_f3snap" ;;
    download_binary) f3_act_download_binary squeeze ;;
    *) f3_err "squeeze action must be start/stop/test/download_binary" bad_action; return 1 ;;
  esac
}

# ================= 2.6 room correction (sweep + EQ slot) =================
F3_EQ_FREQS="70 156 550 1180 4000 5000 7500 13000"
f3_roomcal_sweep() { # <outfile> log sweep, stereo 48k-style rate from config
  _f3rate=$(f3_cfg roomcal sample_rate); _f3secs=$(f3_cfg roomcal sweep_seconds)
  _f3lo=$(f3_cfg roomcal sweep_low); _f3hi=$(f3_cfg roomcal sweep_high)
  LC_ALL=C awk -v rate="$_f3rate" -v secs="$_f3secs" -v lo="$_f3lo" -v hi="$_f3hi" '
    function u32(n){ printf "%c%c%c%c", n%256, int(n/256)%256, int(n/65536)%256, int(n/16777216)%256 }
    function u16(n){ printf "%c%c", n%256, int(n/256)%256 }
    BEGIN{ n=rate*secs; data=n*2
      printf "RIFF"; u32(36+data); printf "WAVEfmt "; u32(16); u16(1); u16(1)
      u32(rate); u32(rate*2); u16(2); u16(16); printf "data"; u32(data)
      k=log(hi/lo); phase=0
      for(i=0;i<n;i++){ t=i/rate; f=lo*exp(k*t/secs)
        phase+=2*3.14159265*f/rate
        g=1; if(i<rate/10)g=i/(rate/10); if(i>n-rate/10)g=(n-i)/(rate/10)
        s=int(12000*g*sin(phase)); if(s<0)s+=65536
        printf "%c%c", s%256, int(s/256)%256 } }' > "$1.tmp.$$" 2>/dev/null \
    && mv -f "$1.tmp.$$" "$1" 2>/dev/null
  _f3sz=$(wc -c < "$1" 2>/dev/null | tr -d ' ')
  [ "${_f3sz:-0}" -gt 100000 ]
}
f3_roomcal_analyze() { # <wav> <rate> -> "gains_csv|band_db_csv" (cut-only)
  f3_wav_samples "$1" | awk -v rate="$2" -v freqs="$F3_EQ_FREQS" \
      -v maxcut="$(f3_cfg roomcal max_cut_db)" '
    BEGIN{ nf=split(freqs,F," ")
      for(j=1;j<=nf;j++){ w=2*3.14159265*F[j]/rate; coeff[j]=2*cos(w); s1[j]=0; s2[j]=0 } }
    { x=$1/32768; n++
      for(j=1;j<=nf;j++){ s=x+coeff[j]*s1[j]-s2[j]; s2[j]=s1[j]; s1[j]=s } }
    END{ if(n<rate/2){ print "too_short"; exit 1 }
      for(j=1;j<=nf;j++){ power=s1[j]*s1[j]+s2[j]*s2[j]-coeff[j]*s1[j]*s2[j]
        mag=sqrt(power>0?power:0)/n*2
        db[j]=(mag>1e-9)? 20*log(mag)/log(10) : -120 }
      # median of band dB as reference; only attenuate peaks above it
      for(a=1;a<=nf;a++) sorted[a]=db[a]
      for(a=1;a<=nf;a++) for(b=a+1;b<=nf;b++) if(sorted[b]<sorted[a]){t=sorted[a];sorted[a]=sorted[b];sorted[b]=t}
      med=(sorted[4]+sorted[5])/2
      gains=""; dbs=""
      for(j=1;j<=nf;j++){ rel=db[j]-med; cut=rel; if(cut<0)cut=0; if(cut>maxcut)cut=maxcut
        g=-int(cut*10+0.5)/10; if(g==0)g=0
        sep=(j>1?",":""); gains=gains sep sprintf("%.1f",g)
        dbs=dbs sep sprintf("%.1f",db[j]) }
      printf "%s|%s|%d", gains, dbs, n }'
}
f3_roomcal_write_slot() { # <gains_csv> -> 0 slot written via features_lib
  _f3slot=$(f3_cfg roomcal slot_name)
  [ -f "$F3_FEATURES_LIB" ] || { printf 'features_lib_missing'; return 1; }
  ( FEAT_DIR="$F3_DATA"; export FEAT_DIR
    [ -n "${F3_EQ_BASE:-}" ] && { FEAT_EQ_BASE="$F3_EQ_BASE"; export FEAT_EQ_BASE; }
    . "$F3_FEATURES_LIB" 2>/dev/null
    feat_eq_gains_ok "$1" || exit 2
    feat_eq_gen "$1" "$(feat_eq_file "$_f3slot")" || exit 3
    feat_kv_set "$(feat_eq_meta "$_f3slot")" gains "$1" || exit 4
    feat_kv_set "$(feat_eq_meta "$_f3slot")" source "roomcal" || exit 4
    [ "$(feat_kv_get "$(feat_eq_meta "$_f3slot")" gains "")" = "$1" ] || exit 5
  ) >/dev/null 2>&1
  case $? in
    0) return 0 ;;
    2) printf 'gains_rejected_by_eq_editor:%s' "$1"; return 1 ;;
    3) printf 'eq_coeff_gen_failed (stock eq base missing?)'; return 1 ;;
    *) printf 'eq_slot_write_failed rc=%s' "$?"; return 1 ;;
  esac
}
f3_act_roomcal() {
  case "$1" in
    gen_sweep)
      f3_ensure; _f3sw="$F3_TMP/features3/roomcal_sweep.wav"
      f3_roomcal_sweep "$_f3sw" || { f3_err "sweep synthesis failed" synth_failed; return 1; }
      f3_ok "log sweep generated ($(f3_cfg roomcal sweep_low)-$(f3_cfg roomcal sweep_high)Hz, $(f3_cfg roomcal sweep_seconds)s)" \
        "{\"file\":\"$(f3_jesc "$_f3sw")\",\"bytes\":$(wc -c < "$_f3sw" | tr -d ' ')}" ;;
    measure)
      [ "${2:-}" = "confirm=1" ] \
        || { f3_err "measure plays a loud sweep and records the mic; pass confirm=1" confirm_required; return 1; }
      _f3ge=$(f3_guard_mem roomcal) || { f3_err "$_f3ge" low_memory; return 1; }
      _f3outdir=$(f3_cfg roomcal out_dir)
      _f3ge=$(f3_guard_nas roomcal "$_f3outdir") \
        || { f3_err "measurement dir not usable: $_f3ge" nas_not_mounted; return 1; }
      f3_have aplay || { f3_err "binary_missing: aplay" binary_missing; return 1; }
      f3_ensure; _f3sw="$F3_TMP/features3/roomcal_sweep.wav"
      [ -s "$_f3sw" ] || f3_roomcal_sweep "$_f3sw" \
        || { f3_err "sweep synthesis failed" synth_failed; return 1; }
      _f3cap="$_f3outdir/roomcal_$(f3_now).wav"
      _f3saved=$(f3_vol_get)
      _f3rerr=$(f3_arbiter_acquire features features3_roomcal) || { f3_err "$_f3rerr" audio_busy; return 1; }
      f3_vol_set "$(f3_cfg roomcal sweep_volume)" >/dev/null 2>&1
      ( sleep 1 2>/dev/null; aplay -q "$_f3sw" >/dev/null 2>&1 ) &
      _f3playpid=$!
      _f3out=$(f3_record_wav "$(f3_cfg roomcal mic_device)" "$(f3_cfg roomcal sample_rate)" \
                 $(($(f3_cfg roomcal sweep_seconds) + 2)) "$_f3cap"); _f3rc=$?
      wait "$_f3playpid" 2>/dev/null
      f3_arbiter release features features3_roomcal
      [ -n "$_f3saved" ] && f3_vol_set "$_f3saved" >/dev/null 2>&1
      [ "$_f3rc" = "0" ] || { f3_state_set roomcal last_error "$_f3out"
        f3_err "capture failed: $_f3out" capture_failed; return 1; }
      f3_state_set roomcal last_capture "$_f3cap"
      f3_state_set roomcal last_measure "$(f3_now)"; f3_state_set roomcal last_error ""
      f3_ok "room sweep captured to NAS" \
        "{\"capture\":\"$(f3_jesc "$_f3cap")\",\"bytes\":$_f3out,\"next\":\"analyze\"}" ;;
    analyze|analyze_file)
      _f3wav="${2:-$(f3_state_get roomcal last_capture "")}"
      [ -n "$_f3wav" ] && [ -s "$_f3wav" ] \
        || { f3_err "no capture to analyze (run measure first or pass a wav path)" not_found; return 1; }
      _f3res=$(f3_roomcal_analyze "$_f3wav" "$(f3_cfg roomcal sample_rate)") \
        || { f3_err "analyze failed: $_f3res" analyze_failed; return 1; }
      _f3gains=$(printf '%s' "$_f3res" | cut -d'|' -f1)
      _f3dbs=$(printf '%s' "$_f3res" | cut -d'|' -f2)
      _f3sloterr=$(f3_roomcal_write_slot "$_f3gains"); _f3slotrc=$?
      f3_state_set roomcal last_gains "$_f3gains"
      f3_state_set roomcal last_band_db "$_f3dbs"
      f3_state_set roomcal last_analyze "$(f3_now)"
      if [ "$_f3slotrc" != "0" ]; then
        printf '{"ok":false,"error":"analysis done but EQ slot write failed: %s","code":"slot_failed","data":{"gains":"%s","band_db":"%s","freqs":"%s"}}\n' \
          "$(f3_jesc "$_f3sloterr")" "$_f3gains" "$_f3dbs" "$F3_EQ_FREQS"; return 1
      fi
      f3_ok "room correction computed (cut-only, coarse Goertzel estimate) and written to EQ slot $(f3_cfg roomcal slot_name); apply to hear it" \
        "{\"gains\":\"$_f3gains\",\"band_db\":\"$_f3dbs\",\"freqs\":\"$F3_EQ_FREQS\",\"slot\":\"$(f3_jesc "$(f3_cfg roomcal slot_name)")\",\"capture\":\"$(f3_jesc "$_f3wav")\"}" ;;
    apply)
      [ "${2:-}" = "confirm=1" ] \
        || { f3_err "apply writes the TAS5805 EQ; pass confirm=1" confirm_required; return 1; }
      _f3slot=$(f3_cfg roomcal slot_name)
      [ -f "$F3_FEATURES_LIB" ] || { f3_err "features_lib_missing" binary_missing; return 1; }
      ( FEAT_DIR="$F3_DATA"; export FEAT_DIR
        [ -n "${F3_EQ_BASE:-}" ] && { FEAT_EQ_BASE="$F3_EQ_BASE"; export FEAT_EQ_BASE; }
        . "$F3_FEATURES_LIB" 2>/dev/null
        [ -f "$(feat_eq_file "$_f3slot")" ] || exit 6
        feat_eq_apply_file "$(feat_eq_file "$_f3slot")" || exit 7
        printf '%s\n' "$_f3slot" | feat_atomic_write "$FEAT_DIR/eq_custom_active" || exit 8
        [ "$(feat_eq_active)" = "$_f3slot" ] || exit 9
      ) >/dev/null 2>&1
      case $? in
        0) f3_state_set roomcal applied "$(f3_now)"
           f3_ok "roomcal EQ slot applied (hardware readback via features_lib)" \
             "{\"slot\":\"$(f3_jesc "$_f3slot")\",\"gains\":\"$(f3_state_get roomcal last_gains "")\"}" ;;
        6) f3_err "EQ slot $_f3slot not found (run analyze first)" not_found; return 1 ;;
        *) f3_err "EQ apply failed (TAS5805 unavailable or readback mismatch)" apply_failed; return 1 ;;
      esac ;;
    mic_probe)
      _f3out=$(f3_mic_probe roomcal) || { f3_err "mic probe failed: $_f3out" capture_failed; return 1; }
      f3_ok "mic tap works" "{\"bytes\":$_f3out}" ;;
    test)
      _f3outdir=$(f3_cfg roomcal out_dir)
      _f3miss=""; _f3lvl=ready
      [ -n "$(f3_state_get roomcal last_gains "")" ] || { _f3miss="测量数据(尚未扫频测量，应用修正前需先测量)"; _f3lvl=degraded; }
      f3_readiness "$_f3lvl" "房间校正" "$_f3miss" \
        "\"out_dir\":\"$(f3_jesc "$_f3outdir")\",\"out_fstype\":\"$(f3_mount_fstype "$_f3outdir")\",\"slot\":\"$(f3_jesc "$(f3_cfg roomcal slot_name)")\",\"last_capture\":\"$(f3_jesc "$(f3_state_get roomcal last_capture "")")\",\"last_gains\":\"$(f3_state_get roomcal last_gains "")\"" ;;
    *) f3_err "roomcal action must be gen_sweep/measure/analyze/apply/mic_probe/test" bad_action; return 1 ;;
  esac
}

# ================= 2.7 offline TTS fallback (Piper) =================
f3_piper_model() { # -> onnx path or prints missing reason
  _f3md=$(f3_cfg offlinetts model_dir); _f3voice=$(f3_cfg offlinetts voice)
  if [ -s "$_f3md/$_f3voice.onnx" ] && [ -s "$_f3md/$_f3voice.onnx.json" ]; then
    printf '%s' "$_f3md/$_f3voice.onnx"; return 0
  fi
  printf 'model_missing:%s.onnx(+.json) in %s (download_model fetches .onnx; .onnx.json must sit beside it)' "$_f3voice" "$_f3md"
  return 1
}
f3_act_offlinetts() {
  case "$1" in
    say) shift; [ -n "$*" ] || { f3_err "text required" bad_args; return 1; }
      _f3text="$*"; [ "${#_f3text}" -le 300 ] || { f3_err "text too long (max 300)" bad_args; return 1; }
      _f3bin=$(f3_bin offlinetts); _f3model=$(f3_piper_model); _f3modelrc=$?
      f3_ensure; mkdir -p "$F3_TMP/features3/offlinetts" 2>/dev/null
      if [ -n "$_f3bin" ] && [ "$_f3modelrc" = "0" ]; then
        _f3ge=$(f3_guard_mem offlinetts)
        if [ $? != 0 ]; then
          f3_state_set offlinetts last_error "$_f3ge"
          # memory guard tripped: degrade to prompt tone, say so
          f3_beep_wav "$F3_TMP/features3/offlinetts/beep.wav" 880 300
          _f3perr=$(f3_play_wav "$F3_TMP/features3/offlinetts/beep.wav")
          f3_err "offline TTS skipped: $_f3ge (prompt tone played instead)" low_memory; return 1
        fi
        _f3cache=$(f3_cfg offlinetts cache_dir)
        _f3key=$(printf '%s|%s|%s' "$(f3_cfg offlinetts voice)" "$(f3_cfg offlinetts length_scale)" "$_f3text" \
                 | md5sum 2>/dev/null | cut -c1-16)
        _f3wav="$_f3cache/$_f3key.wav"; _f3cached=false
        if [ "$(f3_cfg offlinetts use_cache)" = "1" ] && [ -s "$_f3wav" ]; then
          _f3cached=true
        else
          _f3ge=$(f3_guard_cache offlinetts "$_f3cache" "$(f3_cfg offlinetts cache_cap_mb)") \
            || { f3_err "cache guard: $_f3ge" cache_guard; return 1; }
          printf '%s' "$_f3text" | f3_timeout 60 "$_f3bin" --model "$_f3model" \
            --length-scale "$(f3_cfg offlinetts length_scale)" \
            --output_file "$_f3wav.tmp.$$" >/dev/null 2>"$F3_TMP/features3/offlinetts/piper.err"
          _f3rc=$?
          if [ "$_f3rc" != "0" ] || [ ! -s "$_f3wav.tmp.$$" ]; then
            _f3perr=$(tail -2 "$F3_TMP/features3/offlinetts/piper.err" 2>/dev/null | tr '\n' ' ' | cut -c1-160)
            rm -f "$_f3wav.tmp.$$"
            f3_state_set offlinetts last_error "piper rc=$_f3rc $_f3perr"
            f3_err "piper synthesis failed rc=$_f3rc: $_f3perr" synth_failed; return 1
          fi
          mv -f "$_f3wav.tmp.$$" "$_f3wav" 2>/dev/null
        fi
        _f3perr=$(f3_play_wav "$_f3wav") \
          || { f3_err "synthesised but playback failed: $_f3perr" play_failed; return 1; }
        f3_state_set offlinetts last_say "$(f3_now)"; f3_state_set offlinetts last_error ""
        f3_ok "offline TTS spoken (Piper $(f3_cfg offlinetts voice))" \
          "{\"cached\":$_f3cached,\"wav\":\"$(f3_jesc "$_f3wav")\",\"bytes\":$(wc -c < "$_f3wav" | tr -d ' ')}"
        return 0
      fi
      # piper/model missing -> explicit degradation, never fake TTS
      _f3why="binary_missing:piper"; [ -n "$_f3bin" ] && _f3why="$_f3model"
      f3_state_set offlinetts last_error "$_f3why"
      case "$(f3_cfg offlinetts fallback)" in
        beep)
          f3_beep_wav "$F3_TMP/features3/offlinetts/beep.wav" 880 300 \
            && _f3perr=$(f3_play_wav "$F3_TMP/features3/offlinetts/beep.wav") \
            || { f3_err "offline TTS unavailable ($_f3why) and prompt tone failed: $_f3perr" binary_missing; return 1; }
          printf '{"ok":false,"error":"offline TTS unavailable: %s","code":"binary_missing","data":{"degraded":"prompt_tone_played","text":"%s"}}\n' \
            "$(f3_jesc "$_f3why")" "$(f3_jesc "$_f3text")"; return 1 ;;
        stock)
          _f3perr=$(f3_announce info "$_f3text") \
            || { f3_err "offline TTS unavailable ($_f3why); stock TTS also failed: $_f3perr" binary_missing; return 1; }
          printf '{"ok":false,"error":"offline TTS unavailable: %s","code":"binary_missing","data":{"degraded":"stock_cloud_tts_used","text":"%s"}}\n' \
            "$(f3_jesc "$_f3why")" "$(f3_jesc "$_f3text")"; return 1 ;;
        *)
          f3_err "offline TTS unavailable: $_f3why (fallback=none)" binary_missing; return 1 ;;
      esac ;;
    test)
      _f3bin=$(f3_bin offlinetts); _f3binj=null; [ -n "$_f3bin" ] && _f3binj="\"$(f3_jesc "$_f3bin")\""
      _f3model=$(f3_piper_model); _f3modelrc=$?
      _f3ge=$(f3_guard_mem offlinetts); _f3gerc=$?
      _f3miss=""; [ -n "$_f3bin" ] || _f3miss="Piper二进制"
      [ $_f3modelrc = 0 ] || _f3miss="${_f3miss:+$_f3miss,}Piper模型"
      [ $_f3gerc = 0 ] || _f3miss="${_f3miss:+$_f3miss,}足够内存"
      _f3lvl=ready
      if [ -n "$_f3miss" ]; then
        if [ "$(f3_cfg offlinetts fallback)" = "stock" ]; then _f3lvl=degraded; _f3miss="$_f3miss(将回退原厂云TTS)"
        else _f3lvl=not_ready; fi
      fi
      f3_readiness "$_f3lvl" "离线TTS" "$_f3miss" \
        "\"binary\":$_f3binj,\"model_ready\":$([ $_f3modelrc = 0 ] && echo true || echo false),\"model_detail\":\"$(f3_jesc "$_f3model")\",\"mem_ok\":$([ $_f3gerc = 0 ] && echo true || echo false),\"mem_available_mb\":$(f3_mem_available_mb),\"fallback\":\"$(f3_cfg offlinetts fallback)\"" ;;
    download_model) f3_act_download_model offlinetts ;;
    download_binary) f3_act_download_binary offlinetts ;;
    *) f3_err "offlinetts action must be say/test/download_model/download_binary" bad_action; return 1 ;;
  esac
}

# ================= 2.8 voice mail / family broadcast =================
f3_vm_index() { printf '%s/voicemail_index.tsv' "$F3_DIR"; }
f3_act_voicemail() {
  _f3dir=$(f3_cfg voicemail dir); _f3inbox=$(f3_cfg voicemail inbox_dir)
  case "$1" in
    record)
      [ "${2:-}" = "confirm=1" ] \
        || { f3_err "recording the mic requires confirm=1" confirm_required; return 1; }
      _f3secs="${3:-$(f3_cfg voicemail record_seconds)}"
      f3_in_range "$_f3secs" 1 "$(f3_cfg voicemail max_seconds)" \
        || { f3_err "seconds out of range 1..$(f3_cfg voicemail max_seconds)" bad_args; return 1; }
      _f3ge=$(f3_guard_mem voicemail) || { f3_err "$_f3ge" low_memory; return 1; }
      _f3ge=$(f3_guard_nas voicemail "$_f3dir") \
        || { f3_err "voicemail dir not usable: $_f3ge" nas_not_mounted; return 1; }
      _f3free=$(f3_free_kb "$_f3dir"); _f3need=$(( $(f3_cfg voicemail sample_rate) * 2 * _f3secs / 1024 + 1024 ))
      [ "$_f3free" -gt "$_f3need" ] \
        || { f3_err "insufficient NAS space: ${_f3free}KB free, need ~${_f3need}KB" no_space; return 1; }
      _f3id="vm_$(f3_now)_$$"; _f3file="$_f3dir/$_f3id.wav"
      _f3out=$(f3_record_wav "$(f3_cfg voicemail mic_device)" "$(f3_cfg voicemail sample_rate)" \
                 "$_f3secs" "$_f3file") \
        || { f3_state_set voicemail last_error "$_f3out"; f3_err "record failed: $_f3out" capture_failed; return 1; }
      f3_ensure
      printf '%s\t%s\t%s\t%s\t%s\t0\n' "$_f3id" "$(f3_now)" "$_f3secs" "$_f3out" "$_f3file" \
        >> "$(f3_vm_index)" 2>/dev/null
      # cap index (oldest dropped from index only, files stay on NAS)
      _f3cap=$(f3_cfg voicemail index_cap)
      tail -n "$_f3cap" "$(f3_vm_index)" > "$(f3_vm_index).tmp.$$" 2>/dev/null \
        && mv -f "$(f3_vm_index).tmp.$$" "$(f3_vm_index)" 2>/dev/null
      grep -q "^$_f3id" "$(f3_vm_index)" 2>/dev/null \
        || { f3_err "index write/readback failed" write_failed; return 1; }
      _f3notify="skipped"
      if [ "$(f3_cfg voicemail notify_mqtt)" = "1" ]; then
        _f3notify=$(f3_mqtt_publish "$(f3_cfg voicemail mqtt_topic)" \
          "{\"event\":\"voicemail\",\"id\":\"$_f3id\",\"seconds\":$_f3secs,\"file\":\"$(f3_jesc "$_f3file")\",\"ts\":$(f3_now)}") \
          && _f3notify="mqtt_published" || _f3notify="mqtt_failed:$_f3notify"
      fi
      f3_state_set voicemail last_record "$(f3_now)"; f3_state_set voicemail last_error ""
      f3_ok "voice mail recorded to NAS (wav; no opus encoder in rootfs)" \
        "{\"id\":\"$_f3id\",\"file\":\"$(f3_jesc "$_f3file")\",\"seconds\":$_f3secs,\"bytes\":$_f3out,\"notify\":\"$(f3_jesc "$_f3notify")\"}" ;;
    list)
      _f3rows=""; _f3first=1; _f3n=0
      if [ -f "$(f3_vm_index)" ]; then
        while IFS="$(printf '\t')" read -r _f3id _f3ts _f3secs _f3bytes _f3file _f3played; do
          [ -n "$_f3id" ] || continue; _f3n=$((_f3n+1))
          [ "$_f3first" = "1" ] && _f3first=0 || _f3rows="$_f3rows,"
          _f3rows="$_f3rows{\"id\":\"$(f3_jesc "$_f3id")\",\"ts\":${_f3ts:-0},\"seconds\":${_f3secs:-0},\"bytes\":${_f3bytes:-0},\"file\":\"$(f3_jesc "$_f3file")\",\"played\":$(f3_bool "${_f3played:-0}")}"
        done < "$(f3_vm_index)"
      fi
      f3_ok "voice mail list" "{\"count\":$_f3n,\"messages\":[$_f3rows]}" ;;
    play)
      [ -n "$2" ] || { f3_err "id required" bad_args; return 1; }
      _f3file=$(awk -F'\t' -v id="$2" '$1==id{print $5; exit}' "$(f3_vm_index)" 2>/dev/null)
      [ -n "$_f3file" ] || { f3_err "voicemail id not found: $2" not_found; return 1; }
      _f3perr=$(f3_play_wav "$_f3file") \
        || { f3_err "playback failed: $_f3perr" play_failed; return 1; }
      awk -F'\t' -v OFS='\t' -v id="$2" '$1==id{$6=1} {print}' "$(f3_vm_index)" \
        > "$(f3_vm_index).tmp.$$" 2>/dev/null \
        && mv -f "$(f3_vm_index).tmp.$$" "$(f3_vm_index)" 2>/dev/null
      f3_ok "voice mail played" "{\"id\":\"$(f3_jesc "$2")\",\"file\":\"$(f3_jesc "$_f3file")\"}" ;;
    delete)
      [ -n "$2" ] || { f3_err "id required" bad_args; return 1; }
      _f3file=$(awk -F'\t' -v id="$2" '$1==id{print $5; exit}' "$(f3_vm_index)" 2>/dev/null)
      [ -n "$_f3file" ] || { f3_err "voicemail id not found: $2" not_found; return 1; }
      rm -f "$_f3file" 2>/dev/null
      [ ! -f "$_f3file" ] || { f3_err "file delete failed: $_f3file" delete_failed; return 1; }
      awk -F'\t' -v id="$2" '$1!=id' "$(f3_vm_index)" > "$(f3_vm_index).tmp.$$" 2>/dev/null \
        && mv -f "$(f3_vm_index).tmp.$$" "$(f3_vm_index)" 2>/dev/null
      f3_ok "voice mail deleted" "{\"id\":\"$(f3_jesc "$2")\"}" ;;
    inbox_list|play_inbox)
      _f3ge=$(f3_guard_nas voicemail "$_f3inbox") \
        || { f3_err "inbox dir not usable: $_f3ge" nas_not_mounted; return 1; }
      _f3latest=$(ls -t "$_f3inbox"/*.wav 2>/dev/null | head -1)
      _f3n=$(ls "$_f3inbox"/*.wav 2>/dev/null | wc -l | tr -d ' ')
      if [ "$1" = "inbox_list" ]; then
        f3_ok "inbox (drop wav files from phone/NAS here)" \
          "{\"inbox_dir\":\"$(f3_jesc "$_f3inbox")\",\"count\":${_f3n:-0},\"latest\":\"$(f3_jesc "$_f3latest")\"}"
      else
        [ -n "$_f3latest" ] || { f3_err "inbox empty: $_f3inbox" not_found; return 1; }
        _f3perr=$(f3_play_wav "$_f3latest") \
          || { f3_err "inbox playback failed: $_f3perr" play_failed; return 1; }
        f3_state_set voicemail last_inbox_played "$_f3latest"
        f3_ok "inbox message played" "{\"file\":\"$(f3_jesc "$_f3latest")\"}"
      fi ;;
    mic_probe)
      _f3out=$(f3_mic_probe voicemail) || { f3_err "mic probe failed: $_f3out" capture_failed; return 1; }
      f3_ok "mic tap works" "{\"bytes\":$_f3out}" ;;
    test)
      _f3miss=""; _f3lvl=ready
      _f3ge=$(f3_guard_nas voicemail "$_f3dir") || { _f3miss="留言目录不可用:$(printf '%s' "$_f3ge" | tr ',' ';')"; _f3lvl=not_ready; }
      f3_readiness "$_f3lvl" "语音留言" "$_f3miss" \
        "\"dir\":\"$(f3_jesc "$_f3dir")\",\"dir_fstype\":\"$(f3_mount_fstype "$_f3dir")\",\"inbox_dir\":\"$(f3_jesc "$_f3inbox")\",\"index_entries\":$(f3_line_count "$(f3_vm_index)")" ;;
    *) f3_err "voicemail action must be record/list/play/delete/inbox_list/play_inbox/mic_probe/test" bad_action; return 1 ;;
  esac
}

# ================= 2.9 sound level meter =================
f3_soundlevel_analyze() { # <wav> -> "dbfs peak_dbfs rms" (level only, no audio kept)
  f3_wav_samples "$1" | awk '
    { x=$1/32768; n++; sumsq+=x*x; ax=(x<0?-x:x); if(ax>peak)peak=ax }
    END{ if(n==0){ print "empty"; exit 1 }
      rms=sqrt(sumsq/n)
      dbfs=(rms>1e-9)? 20*log(rms)/log(10) : -120
      pdb=(peak>1e-9)? 20*log(peak)/log(10) : -120
      printf "%.1f %.1f %.5f %d", dbfs, pdb, rms, n }'
}
f3_soundlevel_sample() { # record duty sample, analyse, delete audio
  f3_ensure; _f3wav="$F3_TMP/features3/.soundlevel.$$.wav"
  _f3out=$(f3_record_wav "$(f3_cfg soundlevel mic_device)" "$(f3_cfg soundlevel sample_rate)" \
             "$(f3_cfg soundlevel sample_seconds)" "$_f3wav") \
    || { rm -f "$_f3wav"; printf '%s' "$_f3out"; return 1; }
  _f3res=$(f3_soundlevel_analyze "$_f3wav"); _f3rc=$?
  rm -f "$_f3wav"   # level only: audio is never stored or uploaded
  [ "$_f3rc" = "0" ] || { printf 'analyze_failed:%s' "$_f3res"; return 1; }
  set -- $_f3res; _f3dbfs="$1"; _f3peak="$2"
  _f3db=$(awk -v d="$_f3dbfs" -v c="$(f3_cfg soundlevel cal_offset_db)" 'BEGIN{printf "%.1f", d+c}')
  f3_state_set soundlevel last_db "$_f3db"; f3_state_set soundlevel last_dbfs "$_f3dbfs"
  f3_state_set soundlevel last_peak_dbfs "$_f3peak"; f3_state_set soundlevel last_sample "$(f3_now)"
  _f3hist="$F3_TMP/features3/soundlevel_history.tsv"
  printf '%s\t%s\t%s\n' "$(f3_now)" "$_f3db" "$_f3dbfs" >> "$_f3hist" 2>/dev/null
  tail -n "$(f3_cfg soundlevel history_cap)" "$_f3hist" > "$_f3hist.tmp.$$" 2>/dev/null \
    && mv -f "$_f3hist.tmp.$$" "$_f3hist" 2>/dev/null
  _f3pub="skipped"
  if [ "$(f3_cfg soundlevel publish_mqtt)" = "1" ]; then
    _f3pub=$(f3_mqtt_publish "$(f3_cfg soundlevel mqtt_topic)" \
      "{\"db\":$_f3db,\"dbfs\":$_f3dbfs,\"peak_dbfs\":$_f3peak,\"ts\":$(f3_now)}") \
      && _f3pub="mqtt_published" || _f3pub="mqtt_failed:$_f3pub"
  fi
  _f3alert=false
  if awk -v d="$_f3db" -v a="$(f3_cfg soundlevel alert_db)" 'BEGIN{exit !(d>=a)}'; then
    _f3lastalert=$(f3_state_get soundlevel last_alert 0)
    case "$_f3lastalert" in ''|*[!0-9]*) _f3lastalert=0 ;; esac
    if [ $(( $(f3_now) - _f3lastalert )) -ge "$(f3_cfg soundlevel alert_cooldown)" ]; then
      _f3alert=true; f3_state_set soundlevel last_alert "$(f3_now)"
      f3_announce warn "环境噪声过高，约 ${_f3db} 分贝" >/dev/null 2>&1
    fi
  fi
  printf '{"db":%s,"dbfs":%s,"peak_dbfs":%s,"calibrated":false,"alert":%s,"publish":"%s"}' \
    "$_f3db" "$_f3dbfs" "$_f3peak" "$_f3alert" "$(f3_jesc "$_f3pub")"
  return 0
}
f3_act_soundlevel() {
  case "$1" in
    sample)
      _f3out=$(f3_soundlevel_sample) \
        || { f3_state_set soundlevel last_error "$_f3out"; f3_err "sound level sample failed: $_f3out" capture_failed; return 1; }
      f3_state_set soundlevel last_error ""
      f3_ok "sound level sampled (dB is uncalibrated estimate = dBFS + cal_offset_db)" "$_f3out" ;;
    analyze_file)
      [ -s "$2" ] || { f3_err "wav not found: $2" bad_args; return 1; }
      _f3res=$(f3_soundlevel_analyze "$2") || { f3_err "analyze failed: $_f3res" analyze_failed; return 1; }
      set -- $_f3res
      _f3db=$(awk -v d="$1" -v c="$(f3_cfg soundlevel cal_offset_db)" 'BEGIN{printf "%.1f", d+c}')
      f3_ok "sound level analysed" "{\"db\":$_f3db,\"dbfs\":$1,\"peak_dbfs\":$2,\"samples\":$4}" ;;
    history)
      _f3hist="$F3_TMP/features3/soundlevel_history.tsv"; _f3rows=""; _f3first=1
      if [ -f "$_f3hist" ]; then
        while IFS="$(printf '\t')" read -r _f3ts _f3db _f3dbfs; do
          [ -n "$_f3ts" ] || continue
          [ "$_f3first" = "1" ] && _f3first=0 || _f3rows="$_f3rows,"
          _f3rows="$_f3rows{\"ts\":$_f3ts,\"db\":$_f3db,\"dbfs\":$_f3dbfs}"
        done <<EOF
$(tail -n 60 "$_f3hist" 2>/dev/null)
EOF
      fi
      f3_ok "sound level history (tmpfs ring, last 60)" "{\"entries\":[$_f3rows]}" ;;
    *) f3_err "soundlevel action must be sample/analyze_file/history" bad_action; return 1 ;;
  esac
}

# ================= 2.10 smoke/doorbell tone detection =================
f3_tone_analyze() { # <wav> <rate> -> "smoke_windows doorbell_windows windows max_ratio"
  f3_wav_samples "$1" | awk -v rate="$2" \
      -v smoke="$(f3_cfg tonedetect smoke_freq)" \
      -v door="$(f3_cfg tonedetect doorbell_freqs)" \
      -v ratio="$(f3_cfg tonedetect tone_ratio)" '
    BEGIN{ win=int(rate/4); nf=1; F[1]=smoke
      nd=split(door,D,","); for(i=1;i<=nd;i++) F[++nf]=D[i]
      for(j=1;j<=nf;j++){ w=2*3.14159265*F[j]/rate; coeff[j]=2*cos(w) }
      cnt=0; sumsq=0; windows=0; smoke_w=0; door_w=0; maxr=0
      for(j=1;j<=nf;j++){ s1[j]=0; s2[j]=0 } }
    { x=$1/32768; cnt++; sumsq+=x*x
      for(j=1;j<=nf;j++){ s=x+coeff[j]*s1[j]-s2[j]; s2[j]=s1[j]; s1[j]=s }
      if(cnt>=win){ windows++; ms=sumsq/cnt
        for(j=1;j<=nf;j++){ power=s1[j]*s1[j]+s2[j]*s2[j]-coeff[j]*s1[j]*s2[j]
          mag=sqrt(power>0?power:0); amp=2*mag/cnt
          r=(ms>1e-9)? (amp*amp/2)/ms : 0
          if(r>maxr)maxr=r
          if(r>=ratio && ms>1e-7){ if(j==1)smoke_w++; else door_w++ } }
        cnt=0; sumsq=0; for(j=1;j<=nf;j++){ s1[j]=0; s2[j]=0 } } }
    END{ printf "%d %d %d %.2f", smoke_w, door_w, windows, maxr }'
}
f3_tone_verdict() { # <smoke_w> <door_w> -> smoke|doorbell|none
  if [ "$1" -ge "$(f3_cfg tonedetect min_windows)" ]; then printf 'smoke'
  elif [ "$2" -ge 2 ]; then printf 'doorbell'
  else printf 'none'; fi
}
f3_tonedetect_sample() {
  f3_ensure; _f3wav="$F3_TMP/features3/.tonedetect.$$.wav"
  _f3out=$(f3_record_wav "$(f3_cfg tonedetect mic_device)" "$(f3_cfg tonedetect sample_rate)" \
             "$(f3_cfg tonedetect sample_seconds)" "$_f3wav") \
    || { rm -f "$_f3wav"; printf '%s' "$_f3out"; return 1; }
  _f3res=$(f3_tone_analyze "$_f3wav" "$(f3_cfg tonedetect sample_rate)")
  rm -f "$_f3wav"
  set -- $_f3res; _f3sw="$1"; _f3dw="$2"; _f3win="$3"; _f3maxr="$4"
  _f3verdict=$(f3_tone_verdict "$_f3sw" "$_f3dw")
  f3_state_set tonedetect last_verdict "$_f3verdict"
  f3_state_set tonedetect last_sample "$(f3_now)"
  _f3alerted=false; _f3pub="skipped"
  if [ "$_f3verdict" != "none" ]; then
    _f3lastalert=$(f3_state_get tonedetect last_alert 0)
    case "$_f3lastalert" in ''|*[!0-9]*) _f3lastalert=0 ;; esac
    if [ $(( $(f3_now) - _f3lastalert )) -ge "$(f3_cfg tonedetect alert_cooldown)" ]; then
      _f3alerted=true; f3_state_set tonedetect last_alert "$(f3_now)"
      f3_state_set tonedetect last_alert_kind "$_f3verdict"
      if [ "$(f3_cfg tonedetect announce)" = "1" ]; then
        if [ "$_f3verdict" = "smoke" ]; then
          f3_announce alert "警告，检测到烟雾报警器蜂鸣声" >/dev/null 2>&1
        else
          f3_announce warn "检测到门铃声" >/dev/null 2>&1
        fi
      fi
      if [ "$(f3_cfg tonedetect publish_mqtt)" = "1" ]; then
        _f3pub=$(f3_mqtt_publish "$(f3_cfg tonedetect mqtt_topic)" \
          "{\"event\":\"tone_detected\",\"kind\":\"$_f3verdict\",\"ts\":$(f3_now)}") \
          && _f3pub="mqtt_published" || _f3pub="mqtt_failed:$_f3pub"
      fi
    fi
  fi
  printf '{"verdict":"%s","smoke_windows":%s,"doorbell_windows":%s,"windows":%s,"max_tone_ratio":%s,"alerted":%s,"publish":"%s"}' \
    "$_f3verdict" "$_f3sw" "$_f3dw" "$_f3win" "$_f3maxr" "$_f3alerted" "$(f3_jesc "$_f3pub")"
  return 0
}
f3_act_tonedetect() {
  case "$1" in
    sample)
      _f3out=$(f3_tonedetect_sample) \
        || { f3_state_set tonedetect last_error "$_f3out"; f3_err "tone sample failed: $_f3out" capture_failed; return 1; }
      f3_state_set tonedetect last_error ""
      f3_ok "tone detection sampled (template match only; alerts, never actuates)" "$_f3out" ;;
    analyze_file)
      [ -s "$2" ] || { f3_err "wav not found: $2" bad_args; return 1; }
      _f3res=$(f3_tone_analyze "$2" "$(f3_cfg tonedetect sample_rate)")
      set -- $_f3res
      f3_ok "tone analysis" \
        "{\"verdict\":\"$(f3_tone_verdict "$1" "$2")\",\"smoke_windows\":$1,\"doorbell_windows\":$2,\"windows\":$3,\"max_tone_ratio\":$4}" ;;
    *) f3_err "tonedetect action must be sample/analyze_file" bad_action; return 1 ;;
  esac
}

# ================= 2.11 SIP endpoint (baresip) =================
f3_sip_gen_config() { # writes baresip config+accounts to tmpfs, readback
  _f3dir="$F3_TMP/features3/sip"; mkdir -p "$_f3dir" 2>/dev/null
  _f3reg=$(f3_cfg sip registrar); _f3user=$(f3_cfg sip username)
  [ -n "$_f3reg" ] && [ -n "$_f3user" ] \
    || { printf 'registrar/username_not_configured (set sip.registrar and sip.username)'; return 1; }
  {
    printf '# generated by features3 sip; half-duplex friendly defaults\n'
    printf 'sip_listen\t0.0.0.0:%s\n' "$(f3_cfg sip port)"
    printf 'audio_player\talsa,default\n'
    printf 'audio_source\talsa,%s\n' "mico_record"
    printf 'audio_alert\talsa,default\n'
    printf 'ausrc_srate\t16000\nauplay_srate\t48000\n'
    printf 'module\talsa.so\nmodule\tctrl_tcp.so\n'
    printf 'ctrl_tcp_listen\t127.0.0.1:%s\n' "$(f3_cfg sip ctrl_port)"
    _f3oldifs="$IFS"; IFS=','
    for _f3codec in $(f3_cfg sip codecs); do printf 'module\t%s.so\n' "$_f3codec"; done
    IFS="$_f3oldifs"
    [ -n "$(f3_cfg sip stun_server)" ] && printf 'stun_server\t%s\n' "$(f3_cfg sip stun_server)"
    true
  } > "$_f3dir/config.tmp.$$" 2>/dev/null \
    && mv -f "$_f3dir/config.tmp.$$" "$_f3dir/config" 2>/dev/null \
    || { printf 'sip_config_write_failed'; return 1; }
  _f3aa="no"; [ "$(f3_cfg sip auto_answer)" = "1" ] && _f3aa="yes"
  printf '"%s" <sip:%s@%s>;auth_user=%s;auth_pass=%s;transport=%s;answermode=%s\n' \
    "$(f3_cfg sip display_name)" "$_f3user" "$_f3reg" "$_f3user" \
    "$(f3_cfg sip password)" "$(f3_cfg sip transport)" \
    "$([ "$_f3aa" = "yes" ] && echo auto || echo manual)" \
    > "$_f3dir/accounts.tmp.$$" 2>/dev/null \
    && chmod 600 "$_f3dir/accounts.tmp.$$" \
    && mv -f "$_f3dir/accounts.tmp.$$" "$_f3dir/accounts" 2>/dev/null \
    || { printf 'sip_accounts_write_failed'; return 1; }
  grep -q "sip:$_f3user@$_f3reg" "$_f3dir/accounts" 2>/dev/null \
    || { printf 'sip_accounts_readback_failed'; return 1; }
  printf '%s' "$_f3dir"; return 0
}
f3_sip_options_probe() { # UDP OPTIONS -> response first line or reason
  _f3reg=$(f3_cfg sip registrar); _f3port=$(f3_cfg sip port)
  [ -n "$_f3reg" ] || { printf 'registrar_not_configured'; return 1; }
  f3_have nc || { printf 'binary_missing:nc'; return 1; }
  _f3branch="z9hG4bK$(f3_now)$$"
  _f3resp=$(printf 'OPTIONS sip:%s SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1;branch=%s\r\nMax-Forwards: 70\r\nTo: <sip:%s>\r\nFrom: <sip:lx06@127.0.0.1>;tag=%s\r\nCall-ID: %s@lx06\r\nCSeq: 1 OPTIONS\r\nContact: <sip:lx06@127.0.0.1>\r\nContent-Length: 0\r\n\r\n' \
      "$_f3reg" "$_f3branch" "$_f3reg" "$$" "$$" \
    | f3_timeout 6 nc -u -w 3 "$_f3reg" "$_f3port" 2>/dev/null | head -1 | tr -d '\r')
  case "$_f3resp" in
    SIP/2.0*) printf '%s' "$_f3resp"; return 0 ;;
    '') printf 'no_sip_response from %s:%s/udp (PBX down, wrong port, or UDP filtered; OPTIONS probe is best-effort)' "$_f3reg" "$_f3port"; return 1 ;;
    *) printf 'unexpected_response: %s' "$(printf '%s' "$_f3resp" | cut -c1-120)"; return 1 ;;
  esac
}
f3_baresip_cmd() { # <command> <params> via ctrl_tcp netstring
  _f3payload="{\"command\":\"$1\",\"params\":\"$(f3_jesc "$2")\"}"
  _f3ns="${#_f3payload}:$_f3payload,"
  _f3resp=$(printf '%s' "$_f3ns" \
    | f3_timeout 6 ${LX_NC:-/usr/libexec/webui/busybox nc} -w 3 127.0.0.1 "$(f3_cfg sip ctrl_port)" 2>/dev/null | head -c 512)
  case "$_f3resp" in
    *'"ok":true'*|*'"ok": true'*) printf '%s' "$_f3resp"; return 0 ;;
    '') printf 'ctrl_tcp_no_response (baresip running? ctrl_port %s)' "$(f3_cfg sip ctrl_port)"; return 1 ;;
    *) printf 'ctrl_tcp_response: %s' "$(printf '%s' "$_f3resp" | cut -c1-160)"; return 1 ;;
  esac
}
f3_act_sip() {
  case "$1" in
    gen_config)
      _f3dir=$(f3_sip_gen_config) \
        || { f3_err "SIP config generation failed: $_f3dir" bad_config; return 1; }
      f3_ok "baresip config generated (accounts chmod 600, password not shown)" \
        "{\"config_dir\":\"$(f3_jesc "$_f3dir")\",\"registrar\":\"$(f3_jesc "$(f3_cfg sip registrar)")\",\"username\":\"$(f3_jesc "$(f3_cfg sip username)")\",\"transport\":\"$(f3_cfg sip transport)\"}" ;;
    test)
      _f3bin=$(f3_bin sip); _f3binj=null; [ -n "$_f3bin" ] && _f3binj="\"$(f3_jesc "$_f3bin")\""
      _f3probe=$(f3_sip_options_probe); _f3proberc=$?
      f3_state_set sip last_test "$(f3_now)"
      _f3miss=""; [ -n "$_f3bin" ] || _f3miss="baresip二进制"
      [ -n "$(f3_cfg sip registrar)" ] || _f3miss="${_f3miss:+$_f3miss,}SIP注册服务器"
      [ $_f3proberc = 0 ] || _f3miss="${_f3miss:+$_f3miss,}SIP服务器OPTIONS响应"
      _f3lvl=ready; [ -n "$_f3miss" ] && _f3lvl=not_ready
      f3_readiness "$_f3lvl" "SIP电话(半双工，无回声消除)" "$_f3miss" \
        "\"binary\":$_f3binj,\"binary_name\":\"baresip\",\"registrar\":\"$(f3_jesc "$(f3_cfg sip registrar)")\",\"port\":$(f3_cfg sip port),\"options_ok\":$([ $_f3proberc = 0 ] && echo true || echo false),\"options_detail\":\"$(f3_jesc "$_f3probe")\"" ;;
    start)
      _f3bin=$(f3_bin sip) || { f3_missing_json sip; return 1; }
      _f3dir=$(f3_sip_gen_config) \
        || { f3_err "SIP config generation failed: $_f3dir" bad_config; return 1; }
      _f3ge=$(f3_guard_mem sip) || { f3_err "$_f3ge" low_memory; return 1; }
      # shellcheck disable=SC2046
      _f3pid=$(f3_start_proc sip "$F3_TMP/features3/sip.log" \
        "$_f3bin" -f "$_f3dir" $(f3_cfg sip extra_args)) \
        || { f3_state_set sip last_error "$_f3pid"; f3_err "baresip start failed: $_f3pid" start_failed; return 1; }
      sleep 1 2>/dev/null
      _f3regstate="unknown"
      grep -qi 'registered\|registration ok' "$F3_TMP/features3/sip.log" 2>/dev/null \
        && _f3regstate="registered"
      f3_state_set sip registration "$_f3regstate"
      f3_ok "SIP endpoint running (registration state from log: $_f3regstate)" \
        "{\"pid\":$_f3pid,\"binary\":\"$(f3_jesc "$_f3bin")\",\"registration\":\"$_f3regstate\"}" ;;
    stop) f3_stop_proc sip; f3_state_set sip registration "stopped"
      f3_ok "SIP endpoint stopped" 'null' ;;
    call)
      [ -n "$2" ] || { f3_err "number/extension required" bad_args; return 1; }
      case "$2" in *[!A-Za-z0-9+._-]*) f3_err "invalid number: $2" bad_args; return 1 ;; esac
      f3_running_pid sip >/dev/null \
        || { f3_err "baresip not running (start sip first)" not_running; return 1; }
      _f3out=$(f3_baresip_cmd dial "sip:$2@$(f3_cfg sip registrar)") \
        || { f3_err "call failed: $_f3out" call_failed; return 1; }
      f3_state_set sip last_call "$2"; f3_state_set sip last_call_ts "$(f3_now)"
      f3_ok "calling $2" "{\"target\":\"$(f3_jesc "$2")\"}" ;;
    hangup)
      f3_running_pid sip >/dev/null \
        || { f3_err "baresip not running" not_running; return 1; }
      _f3out=$(f3_baresip_cmd hangup "") \
        || { f3_err "hangup failed: $_f3out" call_failed; return 1; }
      f3_ok "call hung up" 'null' ;;
    download_binary) f3_act_download_binary sip ;;
    *) f3_err "sip action must be gen_config/test/start/stop/call/hangup/download_binary" bad_action; return 1 ;;
  esac
}

# ================= status + dispatch + daemon =================
f3_feature_status() { # <feature> -> JSON object, real state only
  _f3f="$1"; _f3en=false; f3_enabled "$_f3f" && _f3en=true
  _f3pid=$(f3_running_pid "$_f3f"); _f3run=false; _f3rss=null
  if [ -n "$_f3pid" ]; then
    _f3run=true; _f3r=$(f3_rss_mb "$_f3pid"); [ -n "$_f3r" ] && _f3rss="$_f3r"
  fi
  _f3binj=null; _f3binname=$(f3_cfg "$_f3f" binary_name 2>/dev/null)
  if [ -n "$_f3binname" ]; then
    _f3bin=$(f3_bin "$_f3f"); [ -n "$_f3bin" ] && _f3binj="\"$(f3_jesc "$_f3bin")\""
  fi
  _f3cap=$(f3_cfg "$_f3f" rss_cap_mb 2>/dev/null)
  case "$_f3cap" in ''|*[!0-9]*) _f3cap=null ;; esac
  _f3extra=""
  case "$_f3f" in
    wakeword) _f3mf=$(f3_kws_model_files wakeword); _f3mfrc=$?
      _f3extra=",\"keyword\":\"$(f3_jesc "$(f3_cfg wakeword keyword)")\",\"sensitivity\":\"$(f3_cfg wakeword sensitivity)\",\"model_ready\":$([ $_f3mfrc = 0 ] && echo true || echo false),\"last_wake\":$(f3_state_get wakeword last_wake 0),\"wake_count\":$(f3_state_get wakeword wake_count 0)" ;;
    voicecmd) _f3extra=",\"commands\":$(f3_voicecmd_table | wc -l | tr -d ' '),\"last_phrase\":\"$(f3_jesc "$(f3_state_get voicecmd last_phrase "")")\",\"last_unmatched\":\"$(f3_jesc "$(f3_state_get voicecmd last_unmatched "")")\"" ;;
    hasat) _f3extra=",\"host\":\"$(f3_jesc "$(f3_cfg hasat host)")\",\"port\":$(f3_cfg hasat port),\"armed\":$(f3_bool "$(f3_state_get hasat armed 0)"),\"last_transcript\":\"$(f3_jesc "$(f3_state_get hasat last_transcript "")")\",\"last_test\":$(f3_state_get hasat last_test 0)" ;;
    spotify) _f3extra=",\"device_name\":\"$(f3_jesc "$(f3_cfg spotify device_name)")\",\"cache_mb\":$(f3_dir_mb "$(f3_cfg spotify cache_dir)"),\"cache_cap_mb\":$(f3_cfg spotify cache_cap_mb)" ;;
    squeeze) _f3extra=",\"server\":\"$(f3_jesc "$(f3_cfg squeeze server)")\",\"port\":$(f3_cfg squeeze port)" ;;
    roomcal) _f3extra=",\"slot\":\"$(f3_jesc "$(f3_cfg roomcal slot_name)")\",\"last_capture\":\"$(f3_jesc "$(f3_state_get roomcal last_capture "")")\",\"last_gains\":\"$(f3_state_get roomcal last_gains "")\",\"applied\":$(f3_state_get roomcal applied 0)" ;;
    offlinetts) _f3model=$(f3_piper_model); _f3modelrc=$?
      _f3extra=",\"voice\":\"$(f3_jesc "$(f3_cfg offlinetts voice)")\",\"model_ready\":$([ $_f3modelrc = 0 ] && echo true || echo false),\"fallback\":\"$(f3_cfg offlinetts fallback)\"" ;;
    voicemail) _f3extra=",\"dir\":\"$(f3_jesc "$(f3_cfg voicemail dir)")\",\"index_entries\":$(f3_line_count "$(f3_vm_index)"),\"last_record\":$(f3_state_get voicemail last_record 0)" ;;
    soundlevel) _f3extra=",\"last_db\":\"$(f3_state_get soundlevel last_db "")\",\"last_dbfs\":\"$(f3_state_get soundlevel last_dbfs "")\",\"last_sample\":$(f3_state_get soundlevel last_sample 0)" ;;
    tonedetect) _f3extra=",\"last_verdict\":\"$(f3_state_get tonedetect last_verdict "")\",\"last_alert\":$(f3_state_get tonedetect last_alert 0),\"last_alert_kind\":\"$(f3_state_get tonedetect last_alert_kind "")\"" ;;
    sip) _f3extra=",\"registrar\":\"$(f3_jesc "$(f3_cfg sip registrar)")\",\"registration\":\"$(f3_state_get sip registration unknown)\"" ;;
  esac
  printf '{"enabled":%s,"running":%s,"pid":%s,"rss_mb":%s,"rss_cap_mb":%s,"binary":%s,"binary_name":"%s","last_error":"%s"%s}' \
    "$_f3en" "$_f3run" "${_f3pid:-null}" "$_f3rss" \
    "${_f3cap:-null}" \
    "$_f3binj" "$(f3_jesc "$_f3binname")" \
    "$(f3_jesc "$(f3_state_get "$_f3f" last_error "")")" "$_f3extra"
}
features3_status_json() {
  _f3out=""; _f3first=1
  for _f3f in $F3_FEATURES; do
    [ "$_f3first" = "1" ] && _f3first=0 || _f3out="$_f3out,"
    _f3out="$_f3out\"$_f3f\":$(f3_feature_status "$_f3f")"
  done
  _f3daemon=false; f3_pid_alive "$F3_TMP/features3/daemon.pid" >/dev/null && _f3daemon=true
  _f3bw=$(f3_mem_budget_warn)
  printf '{"ok":true,"data":{"daemon_running":%s,"mem_available_mb":%s,"mem_budget_warning":"%s","mic_shared_users":"唤醒词/HA卫星/声级/音调检测/睡眠监测/字幕/卡拉OK/Line-in/语音留言/房间校正/DOA/环境音/ASR/声纹（采集单例锁）","features":{%s}}}\n' \
    "$_f3daemon" "$(f3_mem_available_mb)" "$(f3_jesc "$_f3bw")" "$_f3out"
}
features3_action() { # <feature> <action> [args...]
  _f3af="$1"; _f3aa="$2"; shift 2 2>/dev/null
  f3_feature_ok "$_f3af" || { f3_err "unknown feature: $_f3af" unknown_feature; return 1; }
  [ -n "$_f3aa" ] || { f3_err "action required" bad_action; return 1; }
  case "$_f3af" in
    wakeword) f3_act_wakeword "$_f3aa" "$@" ;;
    voicecmd) f3_act_voicecmd "$_f3aa" "$@" ;;
    hasat) f3_act_hasat "$_f3aa" "$@" ;;
    spotify) f3_act_spotify "$_f3aa" "$@" ;;
    squeeze) f3_act_squeeze "$_f3aa" "$@" ;;
    roomcal) f3_act_roomcal "$_f3aa" "$@" ;;
    offlinetts) f3_act_offlinetts "$_f3aa" "$@" ;;
    voicemail) f3_act_voicemail "$_f3aa" "$@" ;;
    soundlevel) f3_act_soundlevel "$_f3aa" "$@" ;;
    tonedetect) f3_act_tonedetect "$_f3aa" "$@" ;;
    sip) f3_act_sip "$_f3aa" "$@" ;;
  esac
}
f3_any_enabled() {
  for _f3f in $F3_FEATURES; do f3_enabled "$_f3f" && return 0; done
  return 1
}
f3_daemon_events() { # <feature> process new KWS event lines since offset
  _f3ev="$F3_TMP/features3/$1.events"; [ -f "$_f3ev" ] || return 0
  _f3size=$(wc -c < "$_f3ev" | tr -d ' ')
  _f3off=$(f3_state_get "$1" events_offset 0)
  case "$_f3off" in ''|*[!0-9]*) _f3off=0 ;; esac
  [ "$_f3size" -lt "$_f3off" ] && _f3off=0
  [ "$_f3size" -gt "$_f3off" ] || return 0
  tail -c +$((_f3off + 1)) "$_f3ev" 2>/dev/null | while IFS= read -r _f3line; do
    case "$1" in
      wakeword)
        case "$_f3line" in *"$(f3_cfg wakeword keyword)"*)
          f3_wake_handle >/dev/null 2>&1 ;; esac ;;
      voicecmd)
        _f3ph=$(f3_voicecmd_table | awk -F'|' -v line="$_f3line" '
          index(line,$1)>0 && length($1)>bestlen { bestlen=length($1); best=$1 }
          END{ print best }')
        [ -n "$_f3ph" ] && f3_act_voicecmd exec "$_f3ph" >/dev/null 2>&1 ;;
    esac
  done
  f3_state_set "$1" events_offset "$_f3size"
  # ring-trim event file at 256KB
  if [ "$_f3size" -gt 262144 ]; then
    tail -c 65536 "$_f3ev" > "$_f3ev.tmp.$$" 2>/dev/null \
      && mv -f "$_f3ev.tmp.$$" "$_f3ev" 2>/dev/null
    f3_state_set "$1" events_offset "$(wc -c < "$_f3ev" | tr -d ' ')"
  fi
}
f3_daemon_supervise() { # <feature> respawn enabled+desired, RSS cap kill
  _f3sf="$1"
  f3_enabled "$_f3sf" || return 0
  _f3pid=$(f3_running_pid "$_f3sf")
  if [ -n "$_f3pid" ]; then
    _f3cap=$(f3_cfg "$_f3sf" rss_cap_mb 2>/dev/null)
    _f3rss=$(f3_rss_mb "$_f3pid")
    if [ -n "$_f3cap" ] && [ -n "$_f3rss" ] && [ "$_f3rss" -gt "$_f3cap" ]; then
      f3_log "$_f3sf RSS ${_f3rss}MB > cap ${_f3cap}MB, killing"
      f3_state_set "$_f3sf" last_error "rss_cap_exceeded:${_f3rss}MB>${_f3cap}MB"
      f3_stop_proc "$_f3sf"; f3_state_set "$_f3sf" desired 0
    fi
    return 0
  fi
  [ "$(f3_state_get "$_f3sf" desired 1)" = "1" ] || return 0
  # respawn cap: max 5 starts per hour, then give up until re-enabled
  _f3now=$(f3_now); _f3win=$(f3_state_get "$_f3sf" respawn_window 0)
  _f3cnt=$(f3_state_get "$_f3sf" respawn_count 0)
  case "$_f3win" in ''|*[!0-9]*) _f3win=0 ;; esac
  case "$_f3cnt" in ''|*[!0-9]*) _f3cnt=0 ;; esac
  if [ $((_f3now - _f3win)) -ge 3600 ]; then _f3win=$_f3now; _f3cnt=0; fi
  if [ "$_f3cnt" -ge 5 ]; then
    [ "$(f3_state_get "$_f3sf" respawn_gave_up 0)" = "1" ] || {
      f3_state_set "$_f3sf" respawn_gave_up 1
      f3_state_set "$_f3sf" last_error "respawn_cap_reached (5/hour); fix cause, then start manually"
      f3_log "$_f3sf respawn cap reached, giving up"
    }
    return 0
  fi
  f3_state_set "$_f3sf" respawn_window "$_f3win"
  f3_state_set "$_f3sf" respawn_count $((_f3cnt + 1))
  f3_log "$_f3sf (re)starting via daemon (attempt $((_f3cnt + 1))/5)"
  features3_action "$_f3sf" start >/dev/null 2>&1
}
features3_daemon() { # periodic worker; exits when nothing enabled
  f3_ensure
  exec 6>"$F3_TMP/features3/daemon.lock" 2>/dev/null || return 1
  flock -n 6 2>/dev/null || { exec 6>&-; return 0; }
  printf '%s\n' "$$" > "$F3_TMP/features3/daemon.pid" 2>/dev/null
  trap 'rm -f "$F3_TMP/features3/daemon.pid"; exit 0' TERM INT
  f3_log "features3 daemon started"
  while f3_any_enabled; do
    _f3now=$(f3_now)
    for _f3f in wakeword voicecmd spotify squeeze sip; do
      f3_daemon_supervise "$_f3f"
    done
    f3_enabled wakeword && f3_daemon_events wakeword
    f3_enabled voicecmd && f3_daemon_events voicecmd
    if f3_enabled hasat; then
      _f3trig=$(f3_state_get hasat trigger 0)
      case "$_f3trig" in ''|*[!0-9]*) _f3trig=0 ;; esac
      if [ "$_f3trig" -gt 0 ]; then
        f3_state_set hasat trigger 0
        f3_hasat_run_once >/dev/null 2>&1
      fi
    fi
    if f3_enabled soundlevel; then
      _f3last=$(f3_state_get soundlevel last_sample 0)
      case "$_f3last" in ''|*[!0-9]*) _f3last=0 ;; esac
      [ $((_f3now - _f3last)) -ge "$(f3_cfg soundlevel interval)" ] \
        && f3_soundlevel_sample >/dev/null 2>&1
    fi
    if f3_enabled tonedetect; then
      _f3last=$(f3_state_get tonedetect last_sample 0)
      case "$_f3last" in ''|*[!0-9]*) _f3last=0 ;; esac
      [ $((_f3now - _f3last)) -ge "$(f3_cfg tonedetect interval)" ] \
        && f3_tonedetect_sample >/dev/null 2>&1
    fi
    if f3_enabled spotify && f3_running_pid spotify >/dev/null; then
      f3_guard_cache spotify "$(f3_cfg spotify cache_dir)" \
        "$(f3_cfg spotify cache_cap_mb)" >/dev/null 2>&1
    fi
    if f3_enabled voicemail && [ "$(f3_cfg voicemail announce_new)" = "1" ]; then
      _f3inbox=$(f3_cfg voicemail inbox_dir)
      _f3latest=$(ls -t "$_f3inbox"/*.wav 2>/dev/null | head -1)
      if [ -n "$_f3latest" ] \
         && [ "$_f3latest" != "$(f3_state_get voicemail last_inbox_seen "")" ]; then
        f3_state_set voicemail last_inbox_seen "$_f3latest"
        f3_announce info "收到一条新的语音留言" >/dev/null 2>&1
      fi
    fi
    sleep 5 6>&- 2>/dev/null & wait $! 2>/dev/null
  done
  rm -f "$F3_TMP/features3/daemon.pid" 2>/dev/null
  f3_log "features3 daemon stopped (nothing enabled)"
  return 0
}
