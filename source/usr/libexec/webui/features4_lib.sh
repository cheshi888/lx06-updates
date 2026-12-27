#!/bin/sh
# LX06 v6.6 features4 backend (batch 3, list section 6). Source this file.
# Unified interface (all print one JSON object):
#   features4_status_json
#   features4_config_get <feature>
#   features4_config_set <feature> k=v [k=v...]   (validated, atomic, readback)
#   features4_action <feature> <action> [args...]
#   features4_tick                               (one periodic pass)
#   features4_daemon                             (periodic worker)
# Features: asr voiceprint envsound doa karaoke sleep subtitle matter sos
#   3.1 asr        sherpa-onnx offline ASR (presets/download/RTF self-check)
#   3.2 voiceprint speaker routing only, NEVER authentication (disclaimed)
#   3.3 envsound   ML env-sound classification, duty-cycled, push-only
#   3.4 doa        sound-source direction; needs multichannel mic, else
#                  explicit "unsupported" (never fakes an angle)
#   3.5 karaoke    voice changer / echo, hard low-volume cap (feedback)
#   3.6 sleep      overnight event statistics only, no audio stored
#   3.7 subtitle   mic stream to NAS Whisper presets, local side push-only
#   3.8 matter     feasibility check + HA-bridge alternative; starts only
#                  if a real Matter binary is present
#   3.9 sos        help-keyword guard reusing KWS; NOT medical grade
# Rules (list sections 1/3/8): every feature defaults enabled=0, heavy
# binaries/models load on demand only, models live on NAS (never /data:
# only ~3.4M free there), missing binary/model is reported explicitly as
# state=missing with a missing[] list, never fake success.
# Config: $F4_DIR/<feature>.conf (default /data/webui/features4).
# Device binary reality (checked in rootfs): arecord/aplay/curl/wget/nc/
# tar/bunzip2/hexdump/sha256sum present; NO sherpa-onnx, NO sox, NO
# ffmpeg, NO tflite, NO matter stack -- those report binary_missing
# until installed into the image or NAS and pointed to by config.
#
# Binary contracts (config "binary" per feature, name or absolute path):
#   asr:        $BIN --encoder=F --decoder=F --joiner=F --tokens=F
#                    --num-threads=N <wav>     (sherpa-onnx streaming CLI;
#                    paraformer preset omits --joiner)
#   voiceprint: $BIN --model=F <wav>  prints embedding floats on stdout
#                    (sherpa-onnx speaker-id CLI or compatible wrapper)
#   envsound:   $BIN --model=F --labels=F <wav>
#                    prints "label:score" lines (audio-tagging CLI/wrapper)
#   sos:        $BIN --tokens=F --keywords-file=F ... (sherpa-onnx KWS)
# Output parsing is tolerant; unparseable output is an explicit error.

F4_DIR="${F4_DIR:-/data/webui/features4}"
F4_TMP="${F4_TMP:-/tmp}"
F4_DATA="${F4_DATA:-/data/webui}"
F4_NAS="${F4_NAS:-/mnt/nas/lx06}"
F4_PROC="${F4_PROC:-/proc}"
F4_ASOUND="${F4_ASOUND:-/proc/asound}"
F4_FEATURES="asr voiceprint envsound doa karaoke sleep subtitle matter sos"
F4_FEATURES2_LIB="${F4_FEATURES2_LIB:-/usr/libexec/webui/features2_lib.sh}"
F4_ARBITER="${F4_ARBITER:-audio_arbiter}"
F4_LED_NODES="${F4_LED_NODES:-/sys/devices/i2c-0/0-003a/led_rgb /sys/devices/i2c-0/0-0023/led_rgb}"
# Test/bench escape hatch only: allow model_dir under /data. Default off.
F4_ALLOW_DATA_MODELS="${F4_ALLOW_DATA_MODELS:-0}"

f4_ensure() { mkdir -p "$F4_DIR" "$F4_TMP/features4" 2>/dev/null; }
f4_now() { date +%s 2>/dev/null; }
f4_log() { mkdir -p "$F4_TMP/features4" 2>/dev/null; logger -t lx06-features4 "$1" 2>/dev/null; printf '%s %s\n' "$(f4_now)" "$1" >> "$F4_TMP/features4/features4.log" 2>/dev/null; }
f4_jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n\t' '   '; }
f4_bool() { [ "$1" = "1" ] && printf 'true' || printf 'false'; }
f4_ok() { printf '{"ok":true,"message":"%s","data":%s}\n' "$(f4_jesc "$1")" "${2:-null}"; }
f4_err() { printf '{"ok":false,"error":"%s","code":"%s"}\n' "$(f4_jesc "$1")" "${2:-error}"; return 1; }
f4_is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) [ "${#1}" -le 10 ] ;; esac; }
f4_is_num() { printf '%s' "$1" | grep -qE '^-?[0-9]+(\.[0-9]+)?$'; }
f4_in_range() { f4_is_num "$1" && awk -v v="$1" -v a="$2" -v b="$3" 'BEGIN{exit !(v>=a && v<=b)}'; }
f4_have() { command -v "$1" >/dev/null 2>&1; }
f4_timeout() { # <secs> cmd... (busybox timeout needs -t, GNU rejects it)
  _tos="$1"; shift
  if timeout -t 1 true 2>/dev/null; then timeout -t "$_tos" "$@"; else timeout "$_tos" "$@"; fi
}
f4_name_ok() { # profile/preset-ish names: no path separators, no leading dot
  case "$1" in ''|.*|*/*|*..*|*[[:space:]]*) return 1 ;; *) [ "${#1}" -le 64 ] ;; esac
}

f4_conf() { printf '%s/%s.conf' "$F4_DIR" "$1"; }
f4_get() { # <feature> <key> [default]
  _fgv=""; [ -f "$(f4_conf "$1")" ] && _fgv=$(sed -n "s/^$2=//p" "$(f4_conf "$1")" 2>/dev/null | head -1)
  if [ -n "$_fgv" ]; then printf '%s' "$_fgv"; else printf '%s' "${3:-}"; fi
}
f4_set_raw() { # <feature> <key> <value> atomic (tmp+sync+rename) + readback
  case "$2" in ''|*[!A-Za-z0-9_]*) return 1 ;; esac
  f4_ensure; _srf=$(f4_conf "$1"); _srv=$(printf '%s' "$3" | tr -d '\r\n')
  _srt="$_srf.tmp.$$"
  : > "$_srt" 2>/dev/null && chmod 600 "$_srt" 2>/dev/null || return 1
  # serialize read-modify-write across CGI/daemon/parallel writers
  exec 8>"$_srf.lock" 2>/dev/null || return 1
  _fl_n=0
  while ! flock -n 8 2>/dev/null; do
    _fl_n=$((_fl_n + 1))
    if [ "$_fl_n" -ge 50 ]; then exec 8>&-; return 1; fi
    sleep 0.1 2>/dev/null || sleep 1
  done
  _src=1
  if { [ -f "$_srf" ] && grep -v "^$2=" "$_srf" 2>/dev/null; printf '%s=%s\n' "$2" "$_srv"; } > "$_srt" 2>/dev/null; then
    sync "$_srt" 2>/dev/null || sync 2>/dev/null
    if mv -f "$_srt" "$_srf" 2>/dev/null; then
      sync "$(dirname "$_srf")" 2>/dev/null || sync 2>/dev/null
      [ "$(f4_get "$1" "$2")" = "$_srv" ] && _src=0
    fi
  fi
  [ "$_src" = "0" ] || rm -f "$_srt" 2>/dev/null
  flock -u 8 2>/dev/null; exec 8>&-
  return $_src
}
f4_enabled() { [ "$(f4_get "$1" enabled 0)" = "1" ]; }
f4_state_get() { _sgv=""; [ -f "$F4_TMP/features4/$1.state" ] && _sgv=$(sed -n "s/^$2=//p" "$F4_TMP/features4/$1.state" 2>/dev/null | head -1); printf '%s' "${_sgv:-${3:-}}"; }
f4_state_set() {
  f4_ensure; _ssf="$F4_TMP/features4/$1.state"; _sst="$_ssf.tmp.$$"
  { [ -f "$_ssf" ] && grep -v "^$2=" "$_ssf" 2>/dev/null; printf '%s=%s\n' "$2" "$(printf '%s' "$3" | tr -d '\r\n')"; } > "$_sst" 2>/dev/null \
    && mv -f "$_sst" "$_ssf" 2>/dev/null || { rm -f "$_sst" 2>/dev/null; return 1; }
  [ "$(f4_state_get "$1" "$2")" = "$3" ]
}
f4_pid_alive() { # <pidfile> -> pid
  _p=$(cat "$1" 2>/dev/null); case "$_p" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$_p" 2>/dev/null || return 1; printf '%s' "$_p"
}
f4_stop_pidfile() { # <pidfile>
  _p=$(f4_pid_alive "$1") && { kill "$_p" 2>/dev/null; sleep 1; kill -9 "$_p" 2>/dev/null; }
  rm -f "$1" 2>/dev/null; return 0
}

# ---- resource guards (list sections 1/3/8) ----
f4_mem_avail_mb() { awk '/^MemAvailable:/{printf "%d", $2/1024; f=1} END{if(!f) print -1}' "$F4_PROC/meminfo" 2>/dev/null; }

f4_mem_budget_warn() {
  _bt=0; _bl=""
  for _bf in $F4_FEATURES; do
    if f4_enabled "$_bf" 2>/dev/null; then _bt=$((_bt + 15)); _bl="$_bl $_bf"; fi
  done
  _ba=$(f4_mem_avail_mb); case "$_ba" in ''|*[!0-9-]*) _ba=0 ;; esac
  if [ "$_bt" -gt 0 ] && [ "$_bt" -gt "$_ba" ]; then
    printf '内存预算警告：已启用功能估算合计约 %sMB（%s）超过当前可用内存 %sMB（128MB 板），同时运行可能触发 OOM，请减少同时启用的功能' "$_bt" "$_bl" "$_ba"
  fi
}
f4_mem_guard() { # <need_mb> <feature> : 0 ok, else prints reason
  _need="$1"; _avail=$(f4_mem_avail_mb)
  case "$_avail" in ''|*[!0-9-]*) return 0 ;; esac  # unknown: do not block
  [ "$_avail" -lt 0 ] && return 0
  if [ "$_avail" -lt "$_need" ]; then
    printf 'insufficient_memory: %s needs ~%sMB, MemAvailable=%sMB (on-demand load refused, protect stock stack)' "$2" "$_need" "$_avail"
    return 1
  fi
  return 0
}
f4_data_free_kb() { df -k "$F4_DATA" 2>/dev/null | awk 'NR==2{print $4}'; }
f4_data_guard() { # refuse config/state growth when /data nearly full
  _free=$(f4_data_free_kb); case "$_free" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$_free" -lt 1024 ]; then printf 'data_full: /data free %sKB < 1024KB, refusing write' "$_free"; return 1; fi
  return 0
}
f4_model_dir() { # <feature> -> resolved model dir (config or NAS default)
  _md=$(f4_get "$1" model_dir "")
  if [ -n "$_md" ]; then printf '%s' "$_md"
  else printf '%s/models/%s/%s' "$F4_NAS" "$1" "$(f4_get "$1" model_preset "$(f4_default_preset "$1")")"; fi
}
f4_model_dir_guard() { # <feature> : models must not land on /data or unmounted NAS path
  _md=$(f4_model_dir "$1")
  case "$_md" in
    /data|/data/*)
      [ "$F4_ALLOW_DATA_MODELS" = "1" ] && return 0
      printf 'model_on_data_forbidden: %s is under /data (~3.4M free); point model_dir at NAS' "$_md"; return 1 ;;
    /mnt/*)
      # require a real mount covering the path (not just a dir on rootfs)
      _mnt=$(awk -v p="$_md" '$2!="/" && index(p,$2"/")==1 {print length($2)}' "$F4_PROC/mounts" 2>/dev/null | sort -n | tail -1)
      [ -n "$_mnt" ] || { printf 'nas_not_mounted: %s is not on a mounted filesystem (mount NAS first); refusing download' "$_md"; return 1; } ;;
  esac
  return 0
}
f4_bin_path() { # <feature> -> resolved binary path or empty
  _b=$(f4_get "$1" binary "$(f4_default_binary "$1")")
  case "$_b" in
    */*) [ -x "$_b" ] && printf '%s' "$_b" ;;
    *) command -v "$_b" 2>/dev/null ;;
  esac
}
f4_default_binary() {
  case "$1" in
    asr) printf 'sherpa-onnx' ;;
    voiceprint) printf 'sherpa-onnx-speaker-id' ;;
    envsound) printf 'sherpa-onnx-offline-audio-tagging' ;;
    sos) printf 'sherpa-onnx-keyword-spotter' ;;
    matter) printf 'matter-bridge' ;;
    *) printf '' ;;
  esac
}
f4_default_preset() {
  case "$1" in
    asr) printf 'zipformer-zh-small' ;;
    voiceprint) printf 'campplus-zh' ;;
    envsound) printf 'ced-mini' ;;
    subtitle) printf 'whisper-cpp' ;;
    *) printf '' ;;
  esac
}
f4_s16_dump() { # <rawfile> -> one signed sample per line (device: hexdump)
  if f4_have hexdump; then hexdump -v -e '1/2 "%d\n"' "$1" 2>/dev/null
  elif f4_have od; then od -An -v -td2 "$1" 2>/dev/null | tr -s ' ' '\n' | grep -E '^-?[0-9]+$'
  else return 1; fi
}
f4_push() { # <feature> <level> <text> : push-only notification path.
  # Uses batch-1 announce_event when available; always logs + state.
  # Never executes device actions (envsound/sos contract).
  f4_log "push $1 $2 $3"
  f4_state_set "$1" last_push "$(f4_now) $2 $3" 2>/dev/null
  if [ -f "$F4_FEATURES2_LIB" ]; then
    ( . "$F4_FEATURES2_LIB" 2>/dev/null && announce_event "$2" "$3" ) >/dev/null 2>&1
  fi
  return 0
}
f4_arbiter() { # acquire|release <src> [owner] [soft]
  f4_have "$F4_ARBITER" || return 0
  "$F4_ARBITER" "$1" "$2" "${3:-features4}" "$4" >/dev/null 2>&1
}
f4_arbiter_acquire() { # <src> <owner> [soft]
  f4_have "$F4_ARBITER" || return 0
  _f4ao=$("$F4_ARBITER" acquire "$1" "$2" "$3" 2>/dev/null); _f4arc=$?
  if [ "$_f4arc" = "2" ]; then
    _f4al=$(printf '%s' "$_f4ao" | sed -n 's/^holder_label=//p' | head -1)
    printf '扬声器正被「%s」占用，本功能已拒绝启动（未挂起等待），请先停止该占用源后重试' "${_f4al:-其他音频源}"
    return 2
  fi
  [ "$_f4arc" = "0" ] || [ "$_f4arc" = "3" ] || { printf '音频仲裁失败（rc=%s），已拒绝启动' "$_f4arc"; return 1; }
  return 0
}
# ---- 7.2.3 conflict helpers: reserved local ports / mic singleton ----
f4_reserved_port() { # <port> -> label if reserved local listen port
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
f4_mic_acquire() { # <owner> singleton capture lock, stale-pid steal
  _md="/tmp/lx06_mic.lockdir"
  if mkdir "$_md" 2>/dev/null; then
    printf '%s %s\\n' "$1" "$$" > "$_md/owner" 2>/dev/null; return 0
  fi
  _mo=$(cat "$_md/owner" 2>/dev/null); _mpid=$(printf '%s' "$_mo" | awk '{print $2}')
  case "$_mpid" in ''|*[!0-9]*) _mpid="" ;; esac
  if [ -z "$_mpid" ] || [ ! -d "/proc/$_mpid" ]; then
    rm -rf "$_md" 2>/dev/null
    if mkdir "$_md" 2>/dev/null; then
      printf '%s %s\\n' "$1" "$$" > "$_md/owner" 2>/dev/null; return 0
    fi
  fi
  printf '麦克风正被「%s」占用采集（单例锁，共享清单：唤醒词/HA卫星/声级/音调检测/睡眠监测/字幕/卡拉OK/Line-in/语音留言/房间校正/DOA/环境音/ASR/声纹），请先停止该功能后重试' "$(printf '%s' "$_mo" | awk '{print $1}')"
  return 1
}
f4_mic_release() { # <owner>
  _md="/tmp/lx06_mic.lockdir"
  case "$(cat "$_md/owner" 2>/dev/null)" in "$1 "*) rm -rf "$_md" 2>/dev/null ;; esac
  return 0
}
f4_mem_avail_mb() { awk '/^MemAvailable:/{printf "%d", $2/1024; f=1} END{if(!f) print -1}' /proc/meminfo 2>/dev/null; }


# ---- config schema: defaults (enabled=0 everywhere) ----
f4_defaults() {
  case "$1" in
  asr) cat <<'EOF'
enabled=0
binary=sherpa-onnx
model_preset=zipformer-zh-small
model_dir=
download_url=
sha256=
num_threads=2
sample_rate=16000
device=default
idle_timeout_seconds=120
max_audio_seconds=120
EOF
    ;;
  voiceprint) cat <<'EOF'
enabled=0
binary=sherpa-onnx-speaker-id
model_preset=campplus-zh
model_dir=
download_url=
sha256=
profiles_dir=
threshold=0.55
unknown_route=guest
child_route=child_mode
device=default
enroll_seconds=5
EOF
    ;;
  envsound) cat <<'EOF'
enabled=0
binary=sherpa-onnx-offline-audio-tagging
model_preset=ced-mini
model_dir=
download_url=
sha256=
watch_classes=baby_cry,glass_break,dog,snore
threshold=0.5
duty_on_seconds=5
duty_off_seconds=25
only_night_or_away=1
night_start=23
night_end=7
away_mode=0
privacy_led=1
push_cooldown_seconds=300
device=default
EOF
    ;;
  doa) cat <<'EOF'
enabled=0
device=default
channels=0
mic_spacing_mm=60
sample_rate=16000
capture_seconds=1
led_point=1
EOF
    ;;
  karaoke) cat <<'EOF'
enabled=0
effect=echo
backend=auto
volume_cap=25
device=default
sample_rate=16000
max_minutes=30
reverb_mix=35
pitch_semitones=4
EOF
    ;;
  sleep) cat <<'EOF'
enabled=0
report_dir=
sample_interval_seconds=60
burst_seconds=2
noise_threshold_db=-35
use_envsound=1
device=default
report_hour=7
EOF
    ;;
  subtitle) cat <<'EOF'
enabled=0
preset=whisper-cpp
nas_host=
nas_port=8080
protocol=http-chunk
path=/inference
language=zh
device=default
sample_rate=16000
chunk_seconds=5
EOF
    ;;
  matter) cat <<'EOF'
enabled=0
binary=matter-bridge
device_name=LX06 Speaker
vendor_id=65521
product_id=32768
discriminator=3840
passcode=
ha_bridge=1
EOF
    ;;
  sos) cat <<'EOF'
enabled=0
binary=sherpa-onnx-keyword-spotter
model_dir=
keywords=救命,帮帮我,快来人
confirm_window_seconds=15
ack_not_medical=0
push_level=alert
sip_call=0
device=default
EOF
    ;;
  *) return 1 ;;
  esac
}
f4_feature_ok() { case " $F4_FEATURES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

f4_validate() { # <feature> <key> <value> -> 0 ok, else prints reason
  _vaf="$1"; _vak="$2"; _vav="$3"
  f4_defaults "$_vaf" | grep -q "^${_vak}=" || { printf 'unknown key %s for %s' "$_vak" "$_vaf"; return 1; }
  case "$_vak" in
    enabled|only_night_or_away|away_mode|privacy_led|led_point|use_envsound|ha_bridge|ack_not_medical|sip_call)
      case "$_vav" in 0|1) ;; *) printf '%s must be 0 or 1' "$_vak"; return 1 ;; esac ;;
    num_threads) f4_in_range "$_vav" 1 4 || { printf 'num_threads out of range 1..4'; return 1; } ;;
    sample_rate) case "$_vav" in 8000|16000|22050|44100|48000) ;; *) printf 'sample_rate must be 8000/16000/22050/44100/48000'; return 1 ;; esac ;;
    idle_timeout_seconds) f4_in_range "$_vav" 10 3600 || { printf 'idle_timeout_seconds out of range 10..3600'; return 1; } ;;
    max_audio_seconds|enroll_seconds|burst_seconds) f4_in_range "$_vav" 1 600 || { printf '%s out of range 1..600' "$_vak"; return 1; } ;;
    threshold) f4_in_range "$_vav" 0.05 0.99 || { printf 'threshold out of range 0.05..0.99'; return 1; } ;;
    duty_on_seconds) f4_in_range "$_vav" 2 60 || { printf 'duty_on_seconds out of range 2..60'; return 1; } ;;
    duty_off_seconds) f4_in_range "$_vav" 0 3600 || { printf 'duty_off_seconds out of range 0..3600'; return 1; } ;;
    night_start|night_end|report_hour) f4_in_range "$_vav" 0 23 || { printf '%s out of range 0..23' "$_vak"; return 1; } ;;
    push_cooldown_seconds) f4_in_range "$_vav" 0 86400 || { printf 'push_cooldown_seconds out of range'; return 1; } ;;
    channels) f4_in_range "$_vav" 0 8 || { printf 'channels out of range 0..8 (0=auto-detect)'; return 1; } ;;
    mic_spacing_mm) f4_in_range "$_vav" 10 300 || { printf 'mic_spacing_mm out of range 10..300'; return 1; } ;;
    capture_seconds) f4_in_range "$_vav" 1 10 || { printf 'capture_seconds out of range 1..10'; return 1; } ;;
    volume_cap) f4_in_range "$_vav" 1 30 || { printf 'volume_cap out of range 1..30 (hard low-volume cap: speaker-mic feedback)'; return 1; } ;;
    max_minutes) f4_in_range "$_vav" 1 240 || { printf 'max_minutes out of range 1..240'; return 1; } ;;
    reverb_mix) f4_in_range "$_vav" 0 80 || { printf 'reverb_mix out of range 0..80'; return 1; } ;;
    pitch_semitones) f4_in_range "$_vav" -12 12 || { printf 'pitch_semitones out of range -12..12'; return 1; } ;;
    sample_interval_seconds) f4_in_range "$_vav" 10 3600 || { printf 'sample_interval_seconds out of range 10..3600'; return 1; } ;;
    noise_threshold_db) f4_in_range "$_vav" -80 0 || { printf 'noise_threshold_db out of range -80..0'; return 1; } ;;
    nas_port) f4_in_range "$_vav" 1 65535 || { printf 'nas_port out of range'; return 1; } ;;
    chunk_seconds) f4_in_range "$_vav" 1 60 || { printf 'chunk_seconds out of range 1..60'; return 1; } ;;
    confirm_window_seconds) f4_in_range "$_vav" 5 120 || { printf 'confirm_window_seconds out of range 5..120'; return 1; } ;;
    vendor_id|product_id) f4_in_range "$_vav" 0 65535 || { printf '%s out of range 0..65535' "$_vak"; return 1; } ;;
    discriminator) f4_in_range "$_vav" 0 4095 || { printf 'discriminator out of range 0..4095'; return 1; } ;;
    passcode) [ -z "$_vav" ] || { f4_is_uint "$_vav" && [ "${#_vav}" -eq 8 ]; } || { printf 'passcode must be empty or 8 digits'; return 1; } ;;
    sha256) [ -z "$_vav" ] || printf '%s' "$_vav" | grep -qE '^[0-9a-fA-F]{64}$' || { printf 'sha256 must be empty or 64 hex chars'; return 1; } ;;
    model_preset)
      case "$_vaf" in
        asr) case "$_vav" in zipformer-zh-small|zipformer-zh-en|paraformer-zh-en) ;; *) printf 'model_preset must be zipformer-zh-small/zipformer-zh-en/paraformer-zh-en'; return 1 ;; esac ;;
        voiceprint) case "$_vav" in campplus-zh|wespeaker-zh) ;; *) printf 'model_preset must be campplus-zh/wespeaker-zh'; return 1 ;; esac ;;
        envsound) case "$_vav" in ced-mini|ced-small) ;; *) printf 'model_preset must be ced-mini/ced-small'; return 1 ;; esac ;;
      esac ;;
    preset) case "$_vav" in whisper-cpp|faster-whisper|wyoming|tcp-raw) ;; *) printf 'preset must be whisper-cpp/faster-whisper/wyoming/tcp-raw'; return 1 ;; esac ;;
    protocol) case "$_vav" in http-chunk|wyoming|tcp-raw) ;; *) printf 'protocol must be http-chunk/wyoming/tcp-raw'; return 1 ;; esac ;;
    effect) case "$_vav" in echo|reverb|robot|chipmunk|deep) ;; *) printf 'effect must be echo/reverb/robot/chipmunk/deep'; return 1 ;; esac ;;
    backend) case "$_vav" in auto|sox|awk) ;; *) printf 'backend must be auto/sox/awk'; return 1 ;; esac ;;
    language) case "$_vav" in zh|en|auto) ;; *) printf 'language must be zh/en/auto'; return 1 ;; esac ;;
    push_level) case "$_vav" in info|warn|alert) ;; *) printf 'push_level must be info/warn/alert'; return 1 ;; esac ;;
    watch_classes)
      printf '%s' "$_vav" | grep -qE '^[a-z_]+(,[a-z_]+)*$' || { printf 'watch_classes must be comma list of class keys'; return 1; } ;;
    keywords)
      [ -n "$_vav" ] && [ "${#_vav}" -le 200 ] || { printf 'keywords must be non-empty, <=200 chars'; return 1; } ;;
    binary|device|model_dir|profiles_dir|report_dir|download_url|nas_host|path|device_name|unknown_route|child_route)
      [ "${#_vav}" -le 512 ] || { printf '%s too long' "$_vak"; return 1; }
      case "$_vav" in *';'*|*'`'*|*'$('*|*'|'*|*'&'*) printf '%s contains shell metacharacters' "$_vak"; return 1 ;; esac ;;
    *) printf 'unvalidated key %s' "$_vak"; return 1 ;;
  esac
  return 0
}

# ---- model presets: name, files, download, RSS estimate (list sec.6) ----
# Prints key=value lines. download_url is the upstream release archive;
# config download_url overrides it (e.g. NAS mirror). Empty = manual copy.
f4_preset_info() { # <feature> <preset>
  case "$1:$2" in
  asr:zipformer-zh-small) cat <<'EOF'
model_name=sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23
files=encoder-epoch-99-avg-1.int8.onnx decoder-epoch-99-avg-1.onnx joiner-epoch-99-avg-1.int8.onnx tokens.txt
download_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23.tar.bz2
archive=tar.bz2
rss_mb=100
note=streaming zh small int8 ~20-40MB on NAS; RTF on A53 must be measured (rtf_check)
EOF
    ;;
  asr:zipformer-zh-en) cat <<'EOF'
model_name=sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20
files=encoder-epoch-99-avg-1.int8.onnx decoder-epoch-99-avg-1.onnx joiner-epoch-99-avg-1.int8.onnx tokens.txt
download_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20.tar.bz2
archive=tar.bz2
rss_mb=130
note=streaming bilingual zh-en int8; heavier, on-demand only
EOF
    ;;
  asr:paraformer-zh-en) cat <<'EOF'
model_name=sherpa-onnx-streaming-paraformer-bilingual-zh-en
files=encoder.int8.onnx decoder.int8.onnx tokens.txt
download_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-streaming-paraformer-bilingual-zh-en.tar.bz2
archive=tar.bz2
rss_mb=150
note=streaming paraformer bilingual; no joiner; heaviest preset, RTF check first
EOF
    ;;
  voiceprint:campplus-zh) cat <<'EOF'
model_name=3dspeaker_speech_campplus_sv_zh-cn_16k-common
files=3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx
download_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx
archive=none
rss_mb=50
note=CAM++ zh speaker embedding int8-class size; routing only, not authentication
EOF
    ;;
  voiceprint:wespeaker-zh) cat <<'EOF'
model_name=wespeaker_zh_cnceleb_resnet34
files=wespeaker_zh_cnceleb_resnet34.onnx
download_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/wespeaker_zh_cnceleb_resnet34.onnx
archive=none
rss_mb=70
note=WeSpeaker ResNet34 zh embedding; routing only, not authentication
EOF
    ;;
  envsound:ced-mini) cat <<'EOF'
model_name=sherpa-onnx-ced-mini-audio-tagging-2024-04-19
files=model.int8.onnx class_labels_indices.csv
download_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/audio-tagging-models/sherpa-onnx-ced-mini-audio-tagging-2024-04-19.tar.bz2
archive=tar.bz2
rss_mb=40
note=CED-mini AudioSet tagging; duty-cycled inference, push-only
EOF
    ;;
  envsound:ced-small) cat <<'EOF'
model_name=sherpa-onnx-ced-small-audio-tagging-2024-04-19
files=model.int8.onnx class_labels_indices.csv
download_url=https://github.com/k2-fsa/sherpa-onnx/releases/download/audio-tagging-models/sherpa-onnx-ced-small-audio-tagging-2024-04-19.tar.bz2
archive=tar.bz2
rss_mb=60
note=CED-small AudioSet tagging; duty-cycled inference, push-only
EOF
    ;;
  subtitle:whisper-cpp) cat <<'EOF'
protocol=http-chunk
nas_port=8080
path=/inference
note=NAS whisper.cpp server (whisper-server) HTTP inference endpoint
EOF
    ;;
  subtitle:faster-whisper) cat <<'EOF'
protocol=http-chunk
nas_port=8000
path=/v1/audio/transcriptions
note=NAS faster-whisper / OpenAI-compatible transcription endpoint
EOF
    ;;
  subtitle:wyoming) cat <<'EOF'
protocol=wyoming
nas_port=10300
path=
note=NAS/HA Wyoming Whisper (wyoming-faster-whisper) raw PCM stream
EOF
    ;;
  subtitle:tcp-raw) cat <<'EOF'
protocol=tcp-raw
nas_port=10001
path=
note=plain S16LE 16k mono PCM over TCP to a NAS-side consumer
EOF
    ;;
  *) return 1 ;;
  esac
}
f4_preset_list() { # <feature> -> space list
  case "$1" in
    asr) printf 'zipformer-zh-small zipformer-zh-en paraformer-zh-en' ;;
    voiceprint) printf 'campplus-zh wespeaker-zh' ;;
    envsound) printf 'ced-mini ced-small' ;;
    subtitle) printf 'whisper-cpp faster-whisper wyoming tcp-raw' ;;
    *) printf '' ;;
  esac
}
f4_preset_get() { # <feature> <preset> <key>
  f4_preset_info "$1" "$2" 2>/dev/null | sed -n "s/^$3=//p" | head -1
}
f4_model_files() { # <feature> -> preset file list
  f4_preset_get "$1" "$(f4_get "$1" model_preset "$(f4_default_preset "$1")")" files
}
f4_missing_list() { # <feature> -> space list of missing items (may be empty)
  _f="$1"; _miss=""
  case "$_f" in
    asr|voiceprint|envsound|sos|matter)
      [ -n "$(f4_bin_path "$_f")" ] || _miss="$_miss binary:$(f4_get "$_f" binary "$(f4_default_binary "$_f")")" ;;
  esac
  case "$_f" in
    asr|voiceprint|envsound)
      _md=$(f4_model_dir "$_f")
      for _file in $(f4_model_files "$_f"); do
        [ -s "$_md/$_file" ] || _miss="$_miss model:$_file"
      done ;;
    sos)
      _md=$(f4_model_dir "$_f")
      [ -s "$_md/tokens.txt" ] || _miss="$_miss model:tokens.txt"
      [ -s "$_md/keywords.txt" ] || _miss="$_miss model:keywords.txt" ;;
  esac
  printf '%s' "${_miss# }"
}
f4_missing_json() { # <feature> -> JSON array
  _out=""; _first=1
  for _m in $(f4_missing_list "$1"); do
    [ "$_first" = "1" ] && _first=0 || _out="$_out,"
    _out="$_out\"$(f4_jesc "$_m")\""
  done
  printf '[%s]' "$_out"
}
f4_require_ready() { # <feature> [rss_mb] : explicit missing/guard errors
  _miss=$(f4_missing_list "$1")
  if [ -n "$_miss" ]; then
    printf '{"ok":false,"error":"missing dependencies: %s (install binary into image/NAS, download model to NAS model_dir)","code":"missing","missing":%s}\n' \
      "$(f4_jesc "$_miss")" "$(f4_missing_json "$1")"
    return 1
  fi
  _why=$(f4_model_dir_guard "$1") || { f4_err "$_why" model_on_data_forbidden; return 1; }
  if [ -n "${2:-}" ]; then
    _why=$(f4_mem_guard "$2" "$1") || { f4_err "$_why" insufficient_memory; return 1; }
  fi
  return 0
}

features4_config_get() { # <feature> -> JSON (passcode masked)
  f4_feature_ok "$1" || { f4_err "unknown feature: $1" unknown_feature; return 1; }
  _cgout=""; _cgfirst=1
  _cgdefs=$(f4_defaults "$1")
  for _cgk in $(printf '%s\n' "$_cgdefs" | sed -n 's/^\([A-Za-z0-9_]*\)=.*/\1/p'); do
    _cgdef=$(printf '%s\n' "$_cgdefs" | sed -n "s/^${_cgk}=//p" | head -1)
    _cgv=$(f4_get "$1" "$_cgk" "$_cgdef")
    if [ "$_cgk" = "passcode" ] && [ -n "$_cgv" ]; then _cgv="********"; fi
    [ "$_cgfirst" = "1" ] && _cgfirst=0 || _cgout="$_cgout,"
    case "$_cgv" in
      ''|*[!0-9.-]*|.*|*-*.*) _cgout="$_cgout\"$_cgk\":\"$(f4_jesc "$_cgv")\"" ;;
      *) if f4_is_num "$_cgv"; then _cgout="$_cgout\"$_cgk\":$_cgv"; else _cgout="$_cgout\"$_cgk\":\"$(f4_jesc "$_cgv")\""; fi ;;
    esac
  done
  printf '{"ok":true,"data":{"feature":"%s","config":{%s}}}\n' "$1" "$_cgout"
}

features4_config_set() { # <feature> k=v... (all validated before any write)
  _csf="$1"; shift
  f4_feature_ok "$_csf" || { f4_err "unknown feature: $_csf" unknown_feature; return 1; }
  [ $# -ge 1 ] || { f4_err "no k=v given" bad_args; return 1; }
  _why=$(f4_data_guard) || { f4_err "$_why" data_full; return 1; }
  for _cgkv in "$@"; do
    case "$_cgkv" in *=*) ;; *) f4_err "bad argument: $_cgkv (want k=v)" bad_args; return 1 ;; esac
    _cgk="${_cgkv%%=*}"; _cgv="${_cgkv#*=}"
    _cswhy=$(f4_validate "$_csf" "$_cgk" "$_cgv") || { f4_err "$_cswhy" invalid_config; return 1; }
  done
  # cross-field gates, checked against the post-write state
  _new_enabled=$(f4_get "$_csf" enabled 0); _new_ack=$(f4_get "$_csf" ack_not_medical 0)
  for _cgkv in "$@"; do
    case "$_cgkv" in enabled=*) _new_enabled="${_cgkv#enabled=}" ;; ack_not_medical=*) _new_ack="${_cgkv#ack_not_medical=}" ;; esac
  done
  if [ "$_new_enabled" = "1" ]; then
    _csbin=$(f4_get "$_csf" binary "")
    for _cgkv in "$@"; do case "$_cgkv" in binary=*) _csbin="${_cgkv#binary=}" ;; esac; done
    if [ -n "$_csbin" ] && ! f4_have "$_csbin" && [ ! -x "$_csbin" ]; then
      f4_err "无法启用：缺少二进制 $_csbin（未安装），enabled 未落盘；请先安装 aarch64 二进制后再启用" binary_missing; return 1
    fi
    if [ "$_csf" = "karaoke" ] && [ "$(f4_get karaoke backend auto)" = "sox" ] && ! f4_have sox; then
      f4_err "无法启用：卡拉OK 后端设为 sox 但缺少 sox 二进制，enabled 未落盘；请改 backend=auto/awk 或先安装 sox" binary_missing; return 1
    fi
  fi
  if [ "$_csf" = "sos" ] && [ "$_new_enabled" = "1" ] && [ "$_new_ack" != "1" ]; then
    f4_err "sos requires ack_not_medical=1 first: keyword guard is an auxiliary reminder, NOT medical-grade, misses/false alarms possible" ack_required; return 1
  fi
  for _cgkv in "$@"; do
    _cgk="${_cgkv%%=*}"; _cgv="${_cgkv#*=}"
    f4_set_raw "$_csf" "$_cgk" "$_cgv" || { f4_err "config write/readback failed: $_cgk" write_failed; return 1; }
  done
  _cslog=""; for _cgkv in "$@"; do
    case "$_cgkv" in passcode=*|*pass*=*|*token*=*|*secret*=*)
      _cslog="$_cslog ${_cgkv%%=*}=********" ;; *) _cslog="$_cslog $_cgkv" ;; esac
  done
  f4_log "config $_csf updated:$_cslog"
  features4_config_get "$_csf"
}

# ---- shared model actions: presets / apply_preset / download_model ----
f4_act_presets() { # <feature>
  _f="$1"; _list=$(f4_preset_list "$_f")
  [ -n "$_list" ] || { f4_err "feature $_f has no presets" no_presets; return 1; }
  _out=""; _first=1
  for _p in $_list; do
    [ "$_first" = "1" ] && _first=0 || _out="$_out,"
    _info=$(f4_preset_info "$_f" "$_p")
    _pj=""; _pf=1
    for _k in model_name files download_url archive rss_mb protocol nas_port path note; do
      _v=$(printf '%s\n' "$_info" | sed -n "s/^$_k=//p" | head -1)
      [ -n "$_v" ] || continue
      [ "$_pf" = "1" ] && _pf=0 || _pj="$_pj,"
      if [ "$_k" = "rss_mb" ] || [ "$_k" = "nas_port" ]; then _pj="$_pj\"$_k\":$_v"
      else _pj="$_pj\"$_k\":\"$(f4_jesc "$_v")\""; fi
    done
    _out="$_out{\"preset\":\"$_p\",$_pj}"
  done
  if [ "$_f" = "subtitle" ]; then _cur=$(f4_get subtitle preset whisper-cpp)
  else _cur=$(f4_get "$_f" model_preset "$(f4_default_preset "$_f")"); fi
  f4_ok "presets for $_f" "{\"feature\":\"$_f\",\"current\":\"$(f4_jesc "$_cur")\",\"presets\":[$_out]}"
}
f4_act_apply_preset() { # <feature> <preset>
  _f="$1"; _p="$2"
  [ -n "$_p" ] || { f4_err "usage: apply_preset <preset>" bad_args; return 1; }
  f4_preset_info "$_f" "$_p" >/dev/null 2>&1 || { f4_err "unknown preset $_p for $_f" unknown_preset; return 1; }
  if [ "$_f" = "subtitle" ]; then
    features4_config_set subtitle "preset=$_p" \
      "protocol=$(f4_preset_get subtitle "$_p" protocol)" \
      "nas_port=$(f4_preset_get subtitle "$_p" nas_port)" \
      "path=$(f4_preset_get subtitle "$_p" path)" >/dev/null \
      || { f4_err "apply_preset write failed" write_failed; return 1; }
  else
    f4_set_raw "$_f" model_preset "$_p" || { f4_err "apply_preset write/readback failed" write_failed; return 1; }
  fi
  f4_log "preset $_f=$_p applied"
  f4_ok "preset applied: $_f=$_p (model_dir=$(f4_model_dir "$_f"))" \
    "{\"feature\":\"$_f\",\"preset\":\"$_p\",\"model_dir\":\"$(f4_jesc "$(f4_model_dir "$_f")")\",\"missing\":$(f4_missing_json "$_f")}"
}
f4_act_download_model() { # <feature> : archive/single file -> NAS model_dir
  _f="$1"
  case "$_f" in asr|voiceprint|envsound) ;; *) f4_err "feature $_f has no downloadable model" no_model; return 1 ;; esac
  _why=$(f4_model_dir_guard "$_f") || { f4_err "$_why" model_on_data_forbidden; return 1; }
  _preset=$(f4_get "$_f" model_preset "$(f4_default_preset "$_f")")
  _url=$(f4_get "$_f" download_url "")
  [ -n "$_url" ] || _url=$(f4_preset_get "$_f" "$_preset" download_url)
  [ -n "$_url" ] || { f4_err "no download_url for preset $_preset; copy model files to NAS manually" no_download_url; return 1; }
  case "$_url" in http://*|https://*|file://*) ;; *) f4_err "download_url must be http(s):// or file:// URL" bad_config; return 1 ;; esac
  _md=$(f4_model_dir "$_f")
  mkdir -p "$_md" 2>/dev/null || { f4_err "cannot create model_dir $_md (NAS mounted?)" nas_unavailable; return 1; }
  [ -w "$_md" ] || { f4_err "model_dir $_md not writable (NAS read-only/down?); refusing /data fallback" nas_unavailable; return 1; }
  f4_have curl || f4_have wget || { f4_err "binary_missing: curl/wget" binary_missing; return 1; }
  _archive=$(f4_preset_get "$_f" "$_preset" archive)
  _part="$_md/.download.part.$$"
  f4_log "download $_f $_preset from $_url"
  if f4_have curl; then f4_timeout 1800 curl -fL --proto =http,https,file --proto-redir =http,https --retry 2 -o "$_part" "$_url" 2>/dev/null
  else f4_timeout 1800 wget -O "$_part" "$_url" 2>/dev/null; fi
  _rc=$?
  if [ "$_rc" != "0" ] || [ ! -s "$_part" ]; then
    rm -f "$_part"; f4_state_set "$_f" last_error "download_failed rc=$_rc"
    f4_err "download failed rc=$_rc url=$_url" download_failed; return 1
  fi
  _sha=$(f4_get "$_f" sha256 "")
  if [ -n "$_sha" ]; then
    _got=$(sha256sum "$_part" 2>/dev/null | awk '{print $1}')
    if [ "$(printf '%s' "$_got" | tr 'A-F' 'a-f')" != "$(printf '%s' "$_sha" | tr 'A-F' 'a-f')" ]; then
      rm -f "$_part"; f4_err "sha256 mismatch: got $_got want $_sha; download discarded" checksum_mismatch; return 1
    fi
  fi
  if [ "$_archive" = "tar.bz2" ]; then
    f4_have tar || { rm -f "$_part"; f4_err "binary_missing: tar" binary_missing; return 1; }
    _ex="$_md/.extract.$$"; mkdir -p "$_ex" 2>/dev/null
    if ! tar -xjf "$_part" -C "$_ex" 2>/dev/null; then
      rm -rf "$_ex" "$_part"; f4_err "archive extract failed (tar -xjf)" extract_failed; return 1
    fi
    # flatten: model files may sit in a top folder inside the archive
    for _file in $(f4_model_files "$_f"); do
      _found=$(find "$_ex" -name "$_file" -type f 2>/dev/null | head -1)
      [ -n "$_found" ] && mv -f "$_found" "$_md/$_file" 2>/dev/null
    done
    rm -rf "$_ex" "$_part"
  else
    _file=$(f4_model_files "$_f" | awk '{print $1}')
    mv -f "$_part" "$_md/$_file" 2>/dev/null || { rm -f "$_part"; f4_err "cannot store model file in $_md" write_failed; return 1; }
  fi
  sync 2>/dev/null
  _miss=$(f4_missing_list "$_f")
  f4_state_set "$_f" last_error ""
  if [ -n "$_miss" ]; then
    f4_err "downloaded but still missing: $_miss (archive layout differs from preset?)" model_incomplete; return 1
  fi
  f4_ok "model ready: $_f/$_preset in $_md" \
    "{\"feature\":\"$_f\",\"preset\":\"$_preset\",\"model_dir\":\"$(f4_jesc "$_md")\",\"missing\":[]}"
}

# ---- capture helper (mic features share the split-layer device config) ----
f4_capture_wav() { # <feature> <seconds> <outfile>
  _dev=$(f4_get "$1" device default); _sr=$(f4_get "$1" sample_rate 16000)
  f4_have arecord || { printf 'binary_missing:arecord'; return 1; }
  f4_timeout $(($2 + 5)) arecord -D "$_dev" -f S16_LE -r "$_sr" -c 1 -d "$2" -t wav "$3" >/dev/null 2>&1
  [ -s "$3" ] || { printf 'capture_failed: arecord device %s (mic split layer ready?)' "$_dev"; return 1; }
  return 0
}
f4_wav_seconds() { # <wav> <sample_rate> approx from size (S16 mono +44B hdr)
  _sz=$(wc -c < "$1" 2>/dev/null | tr -d ' '); case "$_sz" in ''|*[!0-9]*) printf '0'; return ;; esac
  awk -v s="$_sz" -v r="$2" 'BEGIN{printf "%.2f", (s>44 ? (s-44)/(r*2) : 0)}'
}

# ---- 3.1 sherpa-onnx offline ASR (on-demand, NAS model, RTF check) ----
f4_asr_run() { # <wav> -> prints transcript; sets F4_ASR_ELAPSED
  _bin=$(f4_bin_path asr); _md=$(f4_model_dir asr)
  _preset=$(f4_get asr model_preset "$(f4_default_preset asr)")
  _enc=$(ls "$_md"/encoder*.onnx 2>/dev/null | head -1)
  _dec=$(ls "$_md"/decoder*.onnx 2>/dev/null | head -1)
  _joi=$(ls "$_md"/joiner*.onnx 2>/dev/null | head -1)
  _t0=$(date +%s%N 2>/dev/null); case "$_t0" in *N*|'') _t0=$(($(f4_now) * 1000000000)) ;; esac
  if [ -n "$_joi" ]; then
    _out=$(f4_timeout 300 "$_bin" --encoder="$_enc" --decoder="$_dec" --joiner="$_joi" \
      --tokens="$_md/tokens.txt" --num-threads="$(f4_get asr num_threads 2)" "$1" 2>&1)
  else
    _out=$(f4_timeout 300 "$_bin" --encoder="$_enc" --decoder="$_dec" \
      --tokens="$_md/tokens.txt" --num-threads="$(f4_get asr num_threads 2)" "$1" 2>&1)
  fi
  _rc=$?
  _t1=$(date +%s%N 2>/dev/null); case "$_t1" in *N*|'') _t1=$(($(f4_now) * 1000000000)) ;; esac
  _elapsed=$(awk -v a="$_t0" -v b="$_t1" 'BEGIN{printf "%.2f", (b-a)/1e9}')
  mkdir -p "$F4_TMP/features4" 2>/dev/null; printf '%s' "$_elapsed" > "$F4_TMP/features4/asr.elapsed" 2>/dev/null
  [ "$_rc" = "0" ] || { printf 'asr_failed rc=%s %s' "$_rc" "$(printf '%s' "$_out" | tr '\n' ' ' | cut -c1-160)"; return 1; }
  # sherpa-onnx CLI prints the transcript (often JSON-ish); take last
  # non-empty line, strip a leading "text" field wrapper if present.
  _text=$(printf '%s\n' "$_out" | grep -v '^[[:space:]]*$' | tail -1)
  _text=$(printf '%s' "$_text" | sed -n 's/.*"text"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  [ -n "$_text" ] || _text=$(printf '%s\n' "$_out" | grep -v '^[[:space:]]*$' | tail -1)
  printf '%s' "$_text"
  return 0
}
f4_act_asr() { # <action> [args]
  _act="$1"; shift
  case "$_act" in
  presets) f4_act_presets asr ;;
  apply_preset) f4_act_apply_preset asr "$1" ;;
  download_model) f4_act_download_model asr ;;
  transcribe|rtf_check)
    _rss=$(f4_preset_get asr "$(f4_get asr model_preset "$(f4_default_preset asr)")" rss_mb); _rss="${_rss:-120}"
    f4_require_ready asr "$_rss" || return 1
    f4_ensure; _wav="$1"; _cleanup=0
    if [ "$_act" = "rtf_check" ]; then
      _wav="$F4_TMP/features4/asr_rtf.wav"; _cleanup=1
      # 3s 440Hz tone WAV generated locally (no fixture file needed)
      awk -v sr="$(f4_get asr sample_rate 16000)" 'BEGIN{
        n=sr*3; data=n*2;
        printf "RIFF"; printf "%c%c%c%c", (36+data)%256, int((36+data)/256)%256, int((36+data)/65536)%256, int((36+data)/16777216)%256;
        printf "WAVEfmt "; printf "%c%c%c%c",16,0,0,0; printf "%c%c",1,0; printf "%c%c",1,0;
        printf "%c%c%c%c", sr%256, int(sr/256)%256, int(sr/65536)%256, 0;
        br=sr*2; printf "%c%c%c%c", br%256, int(br/256)%256, int(br/65536)%256, 0;
        printf "%c%c",2,0; printf "%c%c",16,0; printf "data";
        printf "%c%c%c%c", data%256, int(data/256)%256, int(data/65536)%256, int(data/16777216)%256;
        for(i=0;i<n;i++){ v=int(8000*sin(2*3.14159265*440*i/sr)); if(v<0)v+=65536;
          printf "%c%c", v%256, int(v/256)%256 }
      }' > "$_wav" 2>/dev/null
      [ -s "$_wav" ] || { f4_err "rtf fixture generation failed" fixture_failed; return 1; }
    elif [ -z "$_wav" ]; then
      _secs="${2:-10}"; f4_in_range "$_secs" 1 "$(f4_get asr max_audio_seconds 120)" \
        || { f4_err "seconds out of range 1..$(f4_get asr max_audio_seconds 120)" bad_args; return 1; }
      _wav="$F4_TMP/features4/asr_capture.wav"; _cleanup=1
      _why=$(f4_capture_wav asr "$_secs" "$_wav") || { f4_err "$_why" capture_failed; return 1; }
    else
      [ -s "$_wav" ] || { f4_err "wav not found: $_wav" bad_args; return 1; }
    fi
    _audio_s=$(f4_wav_seconds "$_wav" "$(f4_get asr sample_rate 16000)")
    _text=$(f4_asr_run "$_wav"); _rc=$?
    F4_ASR_ELAPSED=$(cat "$F4_TMP/features4/asr.elapsed" 2>/dev/null); case "$F4_ASR_ELAPSED" in ''|*[!0-9.]*) F4_ASR_ELAPSED=0 ;; esac
    [ "$_cleanup" = "1" ] && rm -f "$_wav"
    if [ "$_rc" != "0" ]; then
      f4_state_set asr last_error "$_text"; f4_err "$_text" asr_failed; return 1
    fi
    _rtf=$(awk -v e="${F4_ASR_ELAPSED:-0}" -v a="$_audio_s" 'BEGIN{printf "%.3f", (a>0 ? e/a : 0)}')
    _verdict=$(awk -v r="$_rtf" 'BEGIN{print (r<0.5 ? "good" : (r<1 ? "usable" : "too_slow"))}')
    f4_state_set asr last_rtf "$_rtf"; f4_state_set asr last_run "$(f4_now)"
    f4_state_set asr last_error ""
    f4_ok "asr done rtf=$_rtf ($_verdict)" \
      "{\"text\":\"$(f4_jesc "$_text")\",\"audio_seconds\":$_audio_s,\"elapsed_seconds\":${F4_ASR_ELAPSED:-0},\"rtf\":$_rtf,\"rtf_verdict\":\"$_verdict\",\"preset\":\"$(f4_get asr model_preset "$(f4_default_preset asr)")\",\"on_demand\":true}"
    ;;
  *) f4_err "unknown asr action: $_act (presets|apply_preset|download_model|transcribe|rtf_check)" unknown_action; return 1 ;;
  esac
}

# ---- 3.2 voiceprint routing (route suggestion only, NOT authentication) ----
F4_VP_DISCLAIMER="voiceprint is a routing suggestion only (far-field short speech); it must NOT be used as identity authentication or access control"
f4_vp_profiles_dir() {
  _pd=$(f4_get voiceprint profiles_dir "")
  [ -n "$_pd" ] && printf '%s' "$_pd" || printf '%s/voiceprint/profiles' "$F4_NAS"
}
f4_vp_extract() { # <wav> -> embedding floats (space separated) on stdout
  _bin=$(f4_bin_path voiceprint); _md=$(f4_model_dir voiceprint)
  _model=$(ls "$_md"/*.onnx 2>/dev/null | head -1)
  _out=$(f4_timeout 120 "$_bin" --model="$_model" "$1" 2>&1); _rc=$?
  [ "$_rc" = "0" ] || { printf 'extract_failed rc=%s %s' "$_rc" "$(printf '%s' "$_out" | tr '\n' ' ' | cut -c1-120)"; return 1; }
  _emb=$(printf '%s' "$_out" | tr ',[]' '   ' | grep -oE -- '-?[0-9]+\.[0-9]+([eE][-+]?[0-9]+)?' | tr '\n' ' ')
  _n=$(printf '%s' "$_emb" | wc -w | tr -d ' ')
  [ "${_n:-0}" -ge 16 ] || { printf 'embedding_parse_failed: only %s floats in binary output' "${_n:-0}"; return 1; }
  printf '%s' "$_emb"
}
f4_vp_cosine() { # <emb_a> <emb_b> -> cosine or empty on dim mismatch
  awk -v a="$1" -v b="$2" 'BEGIN{
    na=split(a,A," "); nb=split(b,B," ");
    if(na!=nb || na==0) exit 1;
    dot=0; sa=0; sb=0;
    for(i=1;i<=na;i++){ dot+=A[i]*B[i]; sa+=A[i]*A[i]; sb+=B[i]*B[i] }
    if(sa<=0 || sb<=0) exit 1;
    printf "%.4f", dot/sqrt(sa*sb)
  }'
}
f4_act_voiceprint() { # <action> [args]
  _act="$1"; shift
  case "$_act" in
  presets) f4_act_presets voiceprint ;;
  apply_preset) f4_act_apply_preset voiceprint "$1" ;;
  download_model) f4_act_download_model voiceprint ;;
  enroll) # enroll <name> [wav] [route]
    _name="$1"; _wav="$2"; _route="${3:-default}"
    f4_name_ok "$_name" || { f4_err "bad profile name: $_name" bad_args; return 1; }
    case "$_route" in *[!A-Za-z0-9_-]*|'') f4_err "bad route: $_route" bad_args; return 1 ;; esac
    _rss=$(f4_preset_get voiceprint "$(f4_get voiceprint model_preset "$(f4_default_preset voiceprint)")" rss_mb); _rss="${_rss:-60}"
    f4_require_ready voiceprint "$_rss" || return 1
    _pd=$(f4_vp_profiles_dir)
    case "$_pd" in /data|/data/*)
      [ "$F4_ALLOW_DATA_MODELS" = "1" ] || { f4_err "profiles_dir under /data forbidden (embeddings live on NAS): $_pd" model_on_data_forbidden; return 1; } ;;
    esac
    mkdir -p "$_pd" 2>/dev/null && [ -w "$_pd" ] || { f4_err "profiles_dir not writable (NAS down?): $_pd" nas_unavailable; return 1; }
    _cleanup=0
    if [ -z "$_wav" ]; then
      f4_ensure; _wav="$F4_TMP/features4/vp_enroll.wav"; _cleanup=1
      _why=$(f4_capture_wav voiceprint "$(f4_get voiceprint enroll_seconds 5)" "$_wav") \
        || { f4_err "$_why" capture_failed; return 1; }
    fi
    [ -s "$_wav" ] || { f4_err "wav not found: $_wav" bad_args; return 1; }
    _emb=$(f4_vp_extract "$_wav"); _rc=$?
    [ "$_cleanup" = "1" ] && rm -f "$_wav"
    [ "$_rc" = "0" ] || { f4_state_set voiceprint last_error "$_emb"; f4_err "$_emb" extract_failed; return 1; }
    _dim=$(printf '%s' "$_emb" | wc -w | tr -d ' ')
    printf '%s\n' "$_emb" > "$_pd/$_name.emb.tmp.$$" && mv -f "$_pd/$_name.emb.tmp.$$" "$_pd/$_name.emb" \
      || { f4_err "cannot write profile to $_pd" write_failed; return 1; }
    printf 'route=%s\ndim=%s\nenrolled_at=%s\npreset=%s\n' "$_route" "$_dim" "$(f4_now)" \
      "$(f4_get voiceprint model_preset "$(f4_default_preset voiceprint)")" > "$_pd/$_name.meta"
    sync 2>/dev/null; f4_state_set voiceprint last_error ""
    f4_ok "enrolled profile $_name (route=$_route, dim=$_dim). $F4_VP_DISCLAIMER" \
      "{\"profile\":\"$(f4_jesc "$_name")\",\"route\":\"$_route\",\"dim\":$_dim,\"auth\":false,\"disclaimer\":\"$(f4_jesc "$F4_VP_DISCLAIMER")\"}"
    ;;
  list_profiles)
    _pd=$(f4_vp_profiles_dir); _out=""; _first=1
    for _f in "$_pd"/*.emb; do
      [ -f "$_f" ] || continue
      _n=$(basename "$_f" .emb)
      _r=$(sed -n 's/^route=//p' "$_pd/$_n.meta" 2>/dev/null | head -1); _r="${_r:-default}"
      [ "$_first" = "1" ] && _first=0 || _out="$_out,"
      _out="$_out{\"profile\":\"$(f4_jesc "$_n")\",\"route\":\"$(f4_jesc "$_r")\"}"
    done
    f4_ok "voiceprint profiles" "{\"profiles\":[$_out],\"profiles_dir\":\"$(f4_jesc "$_pd")\",\"auth\":false,\"disclaimer\":\"$(f4_jesc "$F4_VP_DISCLAIMER")\"}"
    ;;
  delete_profile)
    f4_name_ok "$1" || { f4_err "bad profile name: $1" bad_args; return 1; }
    _pd=$(f4_vp_profiles_dir)
    [ -f "$_pd/$1.emb" ] || { f4_err "profile not found: $1" not_found; return 1; }
    rm -f "$_pd/$1.emb" "$_pd/$1.meta"
    f4_ok "deleted profile $1" "{\"profile\":\"$(f4_jesc "$1")\"}"
    ;;
  identify) # identify [wav]
    _rss=$(f4_preset_get voiceprint "$(f4_get voiceprint model_preset "$(f4_default_preset voiceprint)")" rss_mb); _rss="${_rss:-60}"
    f4_require_ready voiceprint "$_rss" || return 1
    _pd=$(f4_vp_profiles_dir)
    ls "$_pd"/*.emb >/dev/null 2>&1 || { f4_err "no enrolled profiles in $_pd; enroll first" no_profiles; return 1; }
    _wav="$1"; _cleanup=0
    if [ -z "$_wav" ]; then
      f4_ensure; _wav="$F4_TMP/features4/vp_ident.wav"; _cleanup=1
      _why=$(f4_capture_wav voiceprint "$(f4_get voiceprint enroll_seconds 5)" "$_wav") \
        || { f4_err "$_why" capture_failed; return 1; }
    fi
    [ -s "$_wav" ] || { f4_err "wav not found: $_wav" bad_args; return 1; }
    _emb=$(f4_vp_extract "$_wav"); _rc=$?
    [ "$_cleanup" = "1" ] && rm -f "$_wav"
    [ "$_rc" = "0" ] || { f4_state_set voiceprint last_error "$_emb"; f4_err "$_emb" extract_failed; return 1; }
    _best=""; _best_score="-1"; _scores=""
    for _f in "$_pd"/*.emb; do
      [ -f "$_f" ] || continue
      _n=$(basename "$_f" .emb)
      _score=$(f4_vp_cosine "$_emb" "$(cat "$_f" 2>/dev/null)") || continue
      _scores="$_scores{\"profile\":\"$(f4_jesc "$_n")\",\"score\":$_score},"
      if awk -v a="$_score" -v b="$_best_score" 'BEGIN{exit !(a>b)}'; then _best="$_n"; _best_score="$_score"; fi
    done
    [ -n "$_best" ] || { f4_err "embedding dimension mismatch with all profiles (model changed? re-enroll)" dim_mismatch; return 1; }
    _thr=$(f4_get voiceprint threshold 0.55)
    if awk -v s="$_best_score" -v t="$_thr" 'BEGIN{exit !(s>=t)}'; then
      _route=$(sed -n 's/^route=//p' "$_pd/$_best.meta" 2>/dev/null | head -1); _route="${_route:-default}"
      _matched=true
    else
      _route=$(f4_get voiceprint unknown_route guest); _matched=false; _best=""
    fi
    f4_state_set voiceprint last_identify "$(f4_now) ${_best:-unknown} $_best_score route=$_route"
    f4_ok "identify route=$_route score=$_best_score. $F4_VP_DISCLAIMER" \
      "{\"matched\":$_matched,\"profile\":\"$(f4_jesc "$_best")\",\"score\":$_best_score,\"threshold\":$_thr,\"route\":\"$(f4_jesc "$_route")\",\"scores\":[${_scores%,}],\"auth\":false,\"disclaimer\":\"$(f4_jesc "$F4_VP_DISCLAIMER")\"}"
    ;;
  *) f4_err "unknown voiceprint action: $_act (presets|apply_preset|download_model|enroll|list_profiles|delete_profile|identify)" unknown_action; return 1 ;;
  esac
}

# ---- 3.3 env-sound ML classification (duty-cycled, push-only) ----
# AudioSet label fragments -> watch class keys
f4_env_class_of() { # <label> -> class key or empty
  case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
    *"baby cry"*|*"infant cry"*|*crying*) printf 'baby_cry' ;;
    *glass*|*shatter*) printf 'glass_break' ;;
    *dog*|*bark*) printf 'dog' ;;
    *snor*) printf 'snore' ;;
    *cough*) printf 'cough' ;;
    *"smoke detector"*|*alarm*|*siren*) printf 'alarm' ;;
    *doorbell*|*"ding-dong"*) printf 'doorbell' ;;
    *) printf '' ;;
  esac
}
f4_env_classify_wav() { # <wav> -> "class score label" lines for watch hits
  _bin=$(f4_bin_path envsound); _md=$(f4_model_dir envsound)
  _model=$(ls "$_md"/*.onnx 2>/dev/null | head -1)
  _out=$(f4_timeout 120 "$_bin" --model="$_model" --labels="$_md/class_labels_indices.csv" "$1" 2>&1); _rc=$?
  [ "$_rc" = "0" ] || { printf 'classify_failed rc=%s %s' "$_rc" "$(printf '%s' "$_out" | tr '\n' ' ' | cut -c1-120)"; return 1; }
  _watch=",$(f4_get envsound watch_classes baby_cry,glass_break,dog,snore),"
  _thr=$(f4_get envsound threshold 0.5)
  printf '%s\n' "$_out" | while IFS= read -r _line; do
    _score=$(printf '%s' "$_line" | grep -oE '[0-9]+\.[0-9]+' | tail -1)
    _label=$(printf '%s' "$_line" | sed 's/[:=][[:space:]]*[0-9.]*[[:space:]]*$//; s/[[:space:]]*[0-9.]*$//')
    [ -n "$_score" ] && [ -n "$_label" ] || continue
    _cls=$(f4_env_class_of "$_label"); [ -n "$_cls" ] || continue
    case "$_watch" in *",$_cls,"*) ;; *) continue ;; esac
    awk -v s="$_score" -v t="$_thr" 'BEGIN{exit !(s>=t)}' || continue
    printf '%s %s %s\n' "$_cls" "$_score" "$_label"
  done
  return 0
}
f4_env_window_open() { # night-or-away gate (list: only night/away mode)
  [ "$(f4_get envsound only_night_or_away 1)" = "1" ] || return 0
  [ "$(f4_get envsound away_mode 0)" = "1" ] && return 0
  _h=$(date +%H 2>/dev/null | sed 's/^0//'); case "$_h" in ''|*[!0-9]*) return 0 ;; esac
  _ns=$(f4_get envsound night_start 23); _ne=$(f4_get envsound night_end 7)
  if [ "$_ns" -le "$_ne" ]; then [ "$_h" -ge "$_ns" ] && [ "$_h" -lt "$_ne" ]
  else [ "$_h" -ge "$_ns" ] || [ "$_h" -lt "$_ne" ]; fi
}
f4_env_tick() { # duty-cycled inference; push-only, never actuates
  f4_enabled envsound || return 0
  f4_env_window_open || { f4_state_set envsound last_skip "outside_night_away_window"; return 0; }
  _now=$(f4_now); _last=$(f4_state_get envsound last_infer 0)
  _period=$(( $(f4_get envsound duty_on_seconds 5) + $(f4_get envsound duty_off_seconds 25) ))
  [ $((_now - _last)) -ge "$_period" ] || return 0
  f4_state_set envsound last_infer "$_now"
  [ -z "$(f4_missing_list envsound)" ] || { f4_state_set envsound last_error "missing: $(f4_missing_list envsound)"; return 0; }
  _rss=$(f4_preset_get envsound "$(f4_get envsound model_preset "$(f4_default_preset envsound)")" rss_mb); _rss="${_rss:-50}"
  _why=$(f4_mem_guard "$_rss" envsound) || { f4_state_set envsound last_error "$_why"; return 0; }
  f4_ensure; _wav="$F4_TMP/features4/env_burst.wav"
  _why=$(f4_capture_wav envsound "$(f4_get envsound duty_on_seconds 5)" "$_wav") \
    || { f4_state_set envsound last_error "$_why"; return 0; }
  _hits=$(f4_env_classify_wav "$_wav"); _rc=$?; rm -f "$_wav"
  [ "$_rc" = "0" ] || { f4_state_set envsound last_error "$_hits"; return 0; }
  f4_state_set envsound last_error ""
  [ -n "$_hits" ] || return 0
  printf '%s\n' "$_hits" | while read -r _cls _score _label; do
    _last_push=$(f4_state_get envsound "push_$_cls" 0)
    [ $(( $(f4_now) - _last_push )) -ge "$(f4_get envsound push_cooldown_seconds 300)" ] || continue
    f4_state_set envsound "push_$_cls" "$(f4_now)"
    f4_state_set envsound last_event "$(f4_now) $_cls $_score"
    # push-only contract: notify, never trigger device actions
    f4_push envsound warn "环境声检测: $_cls (score=$_score, $_label) 仅推送未联动"
    # sleep monitor consumes the same events when its session is active
    f4_sleep_record_event "$_cls" "$_score" 2>/dev/null
  done
  return 0
}
f4_act_envsound() {
  _act="$1"; shift
  case "$_act" in
  presets) f4_act_presets envsound ;;
  apply_preset) f4_act_apply_preset envsound "$1" ;;
  download_model) f4_act_download_model envsound ;;
  classify) # classify [wav] one-shot (ignores duty/window gates)
    _rss=$(f4_preset_get envsound "$(f4_get envsound model_preset "$(f4_default_preset envsound)")" rss_mb); _rss="${_rss:-50}"
    f4_require_ready envsound "$_rss" || return 1
    _wav="$1"; _cleanup=0
    if [ -z "$_wav" ]; then
      f4_ensure; _wav="$F4_TMP/features4/env_once.wav"; _cleanup=1
      _why=$(f4_capture_wav envsound "$(f4_get envsound duty_on_seconds 5)" "$_wav") \
        || { f4_err "$_why" capture_failed; return 1; }
    fi
    [ -s "$_wav" ] || { f4_err "wav not found: $_wav" bad_args; return 1; }
    _hits=$(f4_env_classify_wav "$_wav"); _rc=$?
    [ "$_cleanup" = "1" ] && rm -f "$_wav"
    [ "$_rc" = "0" ] || { f4_state_set envsound last_error "$_hits"; f4_err "$_hits" classify_failed; return 1; }
    _out=""; _first=1
    if [ -n "$_hits" ]; then
      while read -r _cls _score _label; do
        [ "$_first" = "1" ] && _first=0 || _out="$_out,"
        _out="$_out{\"class\":\"$_cls\",\"score\":$_score,\"label\":\"$(f4_jesc "$_label")\"}"
      done <<EOF_HITS
$_hits
EOF_HITS
    fi
    f4_ok "envsound classify done (push-only, no actuation)" \
      "{\"hits\":[$_out],\"push_only\":true,\"privacy_led\":$(f4_bool "$(f4_get envsound privacy_led 1)"),\"window_open\":$(f4_env_window_open && echo true || echo false)}"
    ;;
  *) f4_err "unknown envsound action: $_act (presets|apply_preset|download_model|classify)" unknown_action; return 1 ;;
  esac
}

# ---- 3.4 DOA sound-source direction (multichannel prerequisite) ----
# Stock firmware very likely exposes only processed mono. Detection is
# explicit: <2 capture channels => unsupported, no fabricated angle.
f4_doa_channels() { # -> detected capture channels (0 = unknown/none)
  _cfg=$(f4_get doa channels 0)
  [ "${_cfg:-0}" -gt 0 ] 2>/dev/null && { printf '%s' "$_cfg"; return; }
  _dev=$(f4_get doa device default)
  if f4_have arecord; then
    _hw=$(f4_timeout 5 arecord --dump-hw-params -D "$_dev" 2>&1)
    _max=$(printf '%s\n' "$_hw" | sed -n 's/^CHANNELS:.*\[\([0-9]*\) \([0-9]*\)\].*/\2/p' | head -1)
    case "$_max" in ''|*[!0-9]*) ;; *) printf '%s' "$_max"; return ;; esac
    _one=$(printf '%s\n' "$_hw" | sed -n 's/^CHANNELS:[[:space:]]*\([0-9]*\)[[:space:]]*$/\1/p' | head -1)
    case "$_one" in ''|*[!0-9]*) ;; *) printf '%s' "$_one"; return ;; esac
  fi
  # /proc/asound fallback: any capture pcm advertising channels
  _best=0
  for _f in "$F4_ASOUND"/card*/pcm*c/sub*/hw_params; do
    [ -f "$_f" ] || continue
    _c=$(sed -n 's/^channels:[[:space:]]*\([0-9]*\).*/\1/p' "$_f" 2>/dev/null | head -1)
    case "$_c" in ''|*[!0-9]*) continue ;; esac
    [ "$_c" -gt "$_best" ] && _best="$_c"
  done
  printf '%s' "$_best"
}
f4_doa_channels_cached() { # config or last detect result; never probes hw
  _cfg=$(f4_get doa channels 0)
  [ "${_cfg:-0}" -gt 0 ] 2>/dev/null && { printf '%s' "$_cfg"; return; }
  _c=$(f4_state_get doa channels 0); case "$_c" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$_c" ;; esac
}
f4_doa_estimate_raw() { # <raw S16LE interleaved> <channels> <sr> <spacing_mm>
  f4_s16_dump "$1" | awk -v ch="$2" -v sr="$3" -v sp="$4" '
    { s[NR-1]=$1 }
    END{
      frames=int(NR/ch); if(frames<256){ print "error too_few_samples"; exit 1 }
      # deinterleave ch0/ch1, remove DC
      m0=0; m1=0;
      for(i=0;i<frames;i++){ a[i]=s[i*ch]; b[i]=s[i*ch+1]; m0+=a[i]; m1+=b[i] }
      m0/=frames; m1/=frames; e0=0; e1=0;
      for(i=0;i<frames;i++){ a[i]-=m0; b[i]-=m1; e0+=a[i]*a[i]; e1+=b[i]*b[i] }
      if(e0<=0 || e1<=0){ print "error silent_channel"; exit 1 }
      maxlag=int(sp/1000*sr/343)+2; if(maxlag<2)maxlag=2; if(maxlag>64)maxlag=64;
      best=-1e30; blag=0;
      for(lag=-maxlag;lag<=maxlag;lag++){
        c=0; n=0;
        for(i=0;i<frames;i++){ j=i+lag; if(j<0||j>=frames)continue; c+=a[i]*b[j]; n++ }
        if(n>0) c/=n;
        corr[lag]=c;
        if(c>best){best=c; blag=lag}
      }
      # parabolic sub-sample interpolation
      frac=0;
      if(blag>-maxlag && blag<maxlag){
        d=(corr[blag-1]-2*corr[blag]+corr[blag+1]);
        if(d!=0) frac=0.5*(corr[blag-1]-corr[blag+1])/d;
      }
      delay=(blag+frac)/sr;
      x=delay*343/(sp/1000);
      if(x>1)x=1; if(x<-1)x=-1;
      angle=atan2(x,sqrt(1-x*x))*180/3.14159265;
      conf=best/sqrt((e0/frames)*(e1/frames));
      printf "%.1f %.3f %.2f\n", angle, conf, blag+frac;
    }'
}
f4_act_doa() {
  _act="$1"; shift
  case "$_act" in
  detect)
    _ch=$(f4_doa_channels)
    if [ "${_ch:-0}" -ge 2 ] 2>/dev/null; then
      f4_state_set doa channels "$_ch"
      f4_ok "multichannel capture available: $_ch channels" \
        "{\"supported\":true,\"channels\":$_ch,\"device\":\"$(f4_jesc "$(f4_get doa device default)")\"}"
    else
      f4_state_set doa channels "${_ch:-0}"
      printf '{"ok":false,"error":"unsupported: capture device exposes %s channel(s); DOA needs raw multichannel mic data which stock firmware likely does not provide (processed mono only). Set channels= config only if a multichannel path is proven on device.","code":"unsupported_multichannel","data":{"supported":false,"channels":%s}}\n' "${_ch:-0}" "${_ch:-0}"
      return 1
    fi
    ;;
  estimate) # estimate [rawfile]
    _ch=$(f4_doa_channels)
    if [ "${_ch:-0}" -lt 2 ] 2>/dev/null; then
      printf '{"ok":false,"error":"unsupported: %s capture channel(s), DOA requires >=2 raw mic channels","code":"unsupported_multichannel","data":{"supported":false,"channels":%s}}\n' "${_ch:-0}" "${_ch:-0}"
      return 1
    fi
    _raw="$1"; _cleanup=0
    if [ -z "$_raw" ]; then
      f4_have arecord || { f4_err "binary_missing: arecord" binary_missing; return 1; }
      f4_ensure; _raw="$F4_TMP/features4/doa.raw"; _cleanup=1
      f4_timeout $(($(f4_get doa capture_seconds 1) + 5)) arecord -D "$(f4_get doa device default)" \
        -f S16_LE -r "$(f4_get doa sample_rate 16000)" -c "$_ch" \
        -d "$(f4_get doa capture_seconds 1)" -t raw "$_raw" >/dev/null 2>&1
      [ -s "$_raw" ] || { f4_err "capture_failed: multichannel arecord device $(f4_get doa device default)" capture_failed; return 1; }
    fi
    [ -s "$_raw" ] || { f4_err "raw file not found: $_raw" bad_args; return 1; }
    _res=$(f4_doa_estimate_raw "$_raw" "$_ch" "$(f4_get doa sample_rate 16000)" "$(f4_get doa mic_spacing_mm 60)")
    _rc=$?; [ "$_cleanup" = "1" ] && rm -f "$_raw"
    if [ "$_rc" != "0" ] || [ "${_res#error}" != "$_res" ]; then
      f4_state_set doa last_error "$_res"; f4_err "doa estimate failed: $_res" estimate_failed; return 1
    fi
    set -- $_res; _angle="$1"; _conf="$2"; _lag="$3"
    f4_state_set doa last_angle "$_angle"; f4_state_set doa last_confidence "$_conf"
    f4_state_set doa last_error ""
    f4_ok "doa angle=$_angle deg confidence=$_conf" \
      "{\"supported\":true,\"channels\":$_ch,\"angle_deg\":$_angle,\"confidence\":$_conf,\"lag_samples\":$_lag,\"mic_spacing_mm\":$(f4_get doa mic_spacing_mm 60),\"led_point\":$(f4_bool "$(f4_get doa led_point 1)")}"
    ;;
  *) f4_err "unknown doa action: $_act (detect|estimate)" unknown_action; return 1 ;;
  esac
}

# ---- 3.5 karaoke / voice changer (hard low-volume, feedback guard) ----
f4_karaoke_backend() { # -> sox|awk|missing:<why>
  _want=$(f4_get karaoke backend auto); _fx=$(f4_get karaoke effect echo)
  case "$_fx" in
    robot|chipmunk|deep)
      # pitch/ring-mod need sox; awk fallback only does echo/reverb
      if [ "$_want" = "awk" ]; then printf 'missing:effect %s needs sox (awk backend is echo/reverb only)' "$_fx"
      elif f4_have sox; then printf 'sox'
      else printf 'missing:binary_missing:sox (effect %s)' "$_fx"; fi ;;
    *)
      if [ "$_want" = "sox" ]; then f4_have sox && printf 'sox' || printf 'missing:binary_missing:sox'
      elif [ "$_want" = "awk" ]; then printf 'awk'
      elif f4_have sox; then printf 'sox'; else printf 'awk'; fi ;;
  esac
}
f4_karaoke_stop() {
  f4_stop_pidfile "$F4_TMP/features4/karaoke.pid"
  f4_arbiter release karaoke features4_karaoke
  f4_mic_release features4_karaoke
  f4_state_set karaoke running 0
}
f4_act_karaoke() {
  _act="$1"; shift
  case "$_act" in
  start)
    f4_enabled karaoke || { f4_err "karaoke disabled (enabled=0); enable in config first" disabled; return 1; }
    _cap=$(f4_get karaoke volume_cap 25)
    awk -v c="$_cap" 'BEGIN{exit !(c<=30)}' || { f4_err "volume_cap $_cap exceeds hard cap 30 (feedback)" invalid_config; return 1; }
    _be=$(f4_karaoke_backend)
    case "$_be" in missing:*) f4_err "${_be#missing:}" binary_missing; return 1 ;; esac
    f4_have arecord || { f4_err "binary_missing: arecord" binary_missing; return 1; }
    f4_have aplay || { f4_err "binary_missing: aplay" binary_missing; return 1; }
    _why=$(f4_mem_guard 40 karaoke) || { f4_err "$_why" insufficient_memory; return 1; }
    f4_pid_alive "$F4_TMP/features4/karaoke.pid" >/dev/null && { f4_err "karaoke already running" already_running; return 1; }
    f4_ensure
    _dev=$(f4_get karaoke device default); _sr=$(f4_get karaoke sample_rate 16000)
    _fx=$(f4_get karaoke effect echo); _mix=$(f4_get karaoke reverb_mix 35)
    _semi=$(f4_get karaoke pitch_semitones 4)
    _kerr=$(f4_arbiter_acquire karaoke features4_karaoke) || { f4_err "$_kerr" audio_busy; return 1; }
    _kmerr=$(f4_mic_acquire features4_karaoke) || { f4_arbiter release karaoke features4_karaoke; f4_err "$_kmerr" mic_busy; return 1; }
    if [ "$_be" = "sox" ]; then
      case "$_fx" in
        echo)   _soxfx="echo 0.8 0.7 120 0.35" ;;
        reverb) _soxfx="reverb 60 50 100" ;;
        robot)  _soxfx="pitch -600 echo 0.8 0.7 60 0.4" ;;
        chipmunk) _soxfx="pitch $((_semi * 100))" ;;
        deep)   _soxfx="pitch $((-_semi * 100))" ;;
      esac
      ( arecord -D "$_dev" -f S16_LE -r "$_sr" -c 1 -t raw 2>/dev/null \
        | sox -t raw -r "$_sr" -e signed -b 16 -c 1 - -t raw - $_soxfx 2>/dev/null \
        | aplay -D default -f S16_LE -r "$_sr" -c 1 -t raw 2>/dev/null ) >/dev/null 2>&1 &
    else
      # awk comb-filter echo/reverb on S16LE via hexdump/od text stream.
      # Binary-safe output through printf %c; mix capped, output clipped.
      _delay=$((_sr * 12 / 100)); [ "$_fx" = "reverb" ] && _delay=$((_sr * 7 / 100))
      ( arecord -D "$_dev" -f S16_LE -r "$_sr" -c 1 -t raw 2>/dev/null \
        | f4_s16_dump /dev/stdin \
        | awk -v d="$_delay" -v mix="$_mix" 'BEGIN{fb=mix/100; if(fb>0.6)fb=0.6}
            { buf[NR%d]=$1 + fb*buf[NR%d]; v=buf[NR%d];
              if(v>30000)v=30000; if(v<-30000)v=-30000; v=int(v); if(v<0)v+=65536;
              printf "%c%c", v%256, int(v/256)%256; fflush() }' \
        | aplay -D default -f S16_LE -r "$_sr" -c 1 -t raw 2>/dev/null ) >/dev/null 2>&1 &
    fi
    _pid=$!
    printf '%s\n' "$_pid" > "$F4_TMP/features4/karaoke.pid"
    sleep 1
    if ! kill -0 "$_pid" 2>/dev/null; then
      rm -f "$F4_TMP/features4/karaoke.pid"; f4_arbiter release karaoke features4_karaoke; f4_mic_release features4_karaoke
      f4_state_set karaoke last_error "pipeline_exited_immediately backend=$_be"
      f4_err "karaoke pipeline exited immediately (mic device $_dev / playback unavailable?)" start_failed; return 1
    fi
    f4_state_set karaoke running 1
    f4_state_set karaoke started_at "$(f4_now)"
    f4_state_set karaoke deadline $(( $(f4_now) + $(f4_get karaoke max_minutes 30) * 60 ))
    f4_state_set karaoke last_error ""
    f4_log "karaoke started effect=$_fx backend=$_be volume_cap=$_cap"
    f4_ok "karaoke started effect=$_fx backend=$_be (low-volume mode cap=$_cap%, feedback guard on)" \
      "{\"running\":true,\"effect\":\"$_fx\",\"backend\":\"$_be\",\"volume_cap\":$_cap,\"max_minutes\":$(f4_get karaoke max_minutes 30),\"warning\":\"keep volume low or use headphones: speaker-mic feedback (no AEC)\"}"
    ;;
  stop)
    f4_karaoke_stop
    f4_ok "karaoke stopped" '{"running":false}'
    ;;
  *) f4_err "unknown karaoke action: $_act (start|stop)" unknown_action; return 1 ;;
  esac
}

# ---- 3.6 sleep monitor (event statistics only, NO audio stored) ----
f4_sleep_events_file() { printf '%s/features4/sleep_events.log' "$F4_TMP"; }
f4_sleep_record_event() { # <type> [score] internal + action entry
  case "$1" in snore|cough|noise|talk|baby_cry|dog|alarm|doorbell|glass_break|other) ;;
    *) return 1 ;; esac
  [ "$(f4_state_get sleep session_active 0)" = "1" ] || return 0
  f4_ensure
  printf '%s %s %s\n' "$(f4_now)" "$1" "${2:-}" >> "$(f4_sleep_events_file)" 2>/dev/null
  # ring cap: keep last 5000 events in tmpfs
  _n=$(wc -l < "$(f4_sleep_events_file)" 2>/dev/null | tr -d ' ')
  if [ "${_n:-0}" -gt 5000 ] 2>/dev/null; then
    tail -n 5000 "$(f4_sleep_events_file)" > "$(f4_sleep_events_file).tmp" 2>/dev/null \
      && mv -f "$(f4_sleep_events_file).tmp" "$(f4_sleep_events_file)"
  fi
  return 0
}
f4_sleep_rms_db() { # <wav/raw S16 mono> -> RMS dBFS approx
  f4_s16_dump "$1" | awk '{s+=$1*$1; n++} END{
    if(n==0){print -99; exit}
    rms=sqrt(s/n); if(rms<=0){print -99; exit}
    printf "%.1f", 20*log(rms/32768)/log(10)}'
}
f4_sleep_tick() {
  f4_enabled sleep || return 0
  [ "$(f4_state_get sleep session_active 0)" = "1" ] || return 0
  _now=$(f4_now); _last=$(f4_state_get sleep last_sample 0)
  [ $((_now - _last)) -ge "$(f4_get sleep sample_interval_seconds 60)" ] || return 0
  f4_state_set sleep last_sample "$_now"
  f4_ensure; _raw="$F4_TMP/features4/sleep_burst.raw"
  f4_have arecord || { f4_state_set sleep last_error "binary_missing:arecord"; return 0; }
  f4_timeout $(($(f4_get sleep burst_seconds 2) + 5)) arecord -D "$(f4_get sleep device default)" \
    -f S16_LE -r 16000 -c 1 -d "$(f4_get sleep burst_seconds 2)" -t raw "$_raw" >/dev/null 2>&1
  if [ ! -s "$_raw" ]; then f4_state_set sleep last_error "capture_failed"; return 0; fi
  _db=$(f4_sleep_rms_db "$_raw"); rm -f "$_raw"   # burst discarded: events only
  f4_state_set sleep last_db "$_db"; f4_state_set sleep last_error ""
  if awk -v d="$_db" -v t="$(f4_get sleep noise_threshold_db -35)" 'BEGIN{exit !(d>=t)}'; then
    f4_sleep_record_event noise "$_db"
  fi
  # snore/cough classification rides envsound duty inference (3.3) when on
  return 0
}
f4_sleep_report_json() { # aggregates current session events
  _ef=$(f4_sleep_events_file); _start=$(f4_state_get sleep session_started 0)
  if [ -f "$_ef" ]; then
    awk -v start="$_start" '
      $1>=start { total++; cnt[$2]++; h=strftime("%H",$1); hour[h]++ }
      END{
        printf "{\"total_events\":%d,\"by_type\":{", total+0;
        first=1; for(k in cnt){ printf "%s\"%s\":%d", (first?"":","), k, cnt[k]; first=0 }
        printf "},\"by_hour\":{";
        first=1; for(h=0;h<24;h++){ key=sprintf("%02d",h); if(key in hour){ printf "%s\"%s\":%d", (first?"":","), key, hour[key]; first=0 } }
        printf "}}"
      }' "$_ef" 2>/dev/null || printf '{"total_events":0,"by_type":{},"by_hour":{}}'
  else
    printf '{"total_events":0,"by_type":{},"by_hour":{}}'
  fi
}
f4_act_sleep() {
  _act="$1"; shift
  case "$_act" in
  start)
    f4_enabled sleep || { f4_err "sleep disabled (enabled=0); enable in config first (default off, privacy)" disabled; return 1; }
    f4_ensure; : > "$(f4_sleep_events_file)" 2>/dev/null
    f4_state_set sleep session_active 1
    f4_state_set sleep session_started "$(f4_now)"
    f4_state_set sleep last_sample 0
    f4_ok "sleep session started (events only, no audio recorded/stored; stop anytime)" \
      "{\"session_active\":true,\"started_at\":$(f4_now),\"store_audio\":false}"
    ;;
  stop|report)
    _rep=$(f4_sleep_report_json)
    _start=$(f4_state_get sleep session_started 0); _end=$(f4_now)
    _dur=0; [ "${_start:-0}" -gt 0 ] 2>/dev/null && _dur=$((_end - _start))
    _saved=""
    _rd=$(f4_get sleep report_dir ""); [ -n "$_rd" ] || _rd="$F4_NAS/reports"
    if mkdir -p "$_rd" 2>/dev/null && [ -w "$_rd" ]; then
      _saved="$_rd/sleep-$(date +%Y%m%d-%H%M%S 2>/dev/null).json"
      printf '{"started_at":%s,"ended_at":%s,"duration_seconds":%s,"store_audio":false,"stats":%s}\n' \
        "${_start:-0}" "$_end" "$_dur" "$_rep" > "$_saved.tmp.$$" 2>/dev/null \
        && mv -f "$_saved.tmp.$$" "$_saved" 2>/dev/null || _saved=""
    fi
    if [ "$_act" = "stop" ]; then f4_state_set sleep session_active 0; fi
    f4_state_set sleep last_report "$_end"
    f4_ok "sleep report ready (events only)" \
      "{\"session_active\":$(f4_bool "$(f4_state_get sleep session_active 0)"),\"started_at\":${_start:-0},\"duration_seconds\":$_dur,\"store_audio\":false,\"saved_to\":\"$(f4_jesc "$_saved")\",\"stats\":$_rep}"
    ;;
  record_event) # record_event <type> [score] (envsound hook / manual test)
    [ "$(f4_state_get sleep session_active 0)" = "1" ] \
      || { f4_err "no active sleep session; start first" no_session; return 1; }
    f4_sleep_record_event "$1" "$2" || { f4_err "bad event type: $1" bad_args; return 1; }
    f4_ok "event recorded: $1" "{\"type\":\"$(f4_jesc "$1")\"}"
    ;;
  *) f4_err "unknown sleep action: $_act (start|stop|report|record_event)" unknown_action; return 1 ;;
  esac
}

# ---- 3.7 realtime subtitles: mic stream -> NAS Whisper (local push-only) ----
f4_subtitle_stop() {
  f4_stop_pidfile "$F4_TMP/features4/subtitle.pid"
  f4_state_set subtitle running 0
}
f4_act_subtitle() {
  _act="$1"; shift
  case "$_act" in
  presets) f4_act_presets subtitle ;;
  apply_preset) f4_act_apply_preset subtitle "$1" ;;
  test) # TCP reachability of the NAS endpoint (no audio sent)
    _host=$(f4_get subtitle nas_host ""); _port=$(f4_get subtitle nas_port 8080)
    [ -n "$_host" ] || { f4_err "nas_host not configured (NAS Whisper preset needs a host)" not_configured; return 1; }
    f4_have nc || { f4_err "binary_missing: nc" binary_missing; return 1; }
    if printf '' | f4_timeout 5 nc "$_host" "$_port" >/dev/null 2>&1; then
      f4_state_set subtitle last_error ""
      f4_ok "NAS whisper endpoint reachable $_host:$_port" \
        "{\"reachable\":true,\"host\":\"$(f4_jesc "$_host")\",\"port\":$_port,\"preset\":\"$(f4_get subtitle preset whisper-cpp)\",\"protocol\":\"$(f4_get subtitle protocol http-chunk)\"}"
    else
      f4_state_set subtitle last_error "unreachable $_host:$_port"
      f4_err "NAS whisper endpoint unreachable $_host:$_port (service running on NAS?)" unreachable; return 1
    fi
    ;;
  start)
    f4_enabled subtitle || { f4_err "subtitle disabled (enabled=0); enable in config first" disabled; return 1; }
    _host=$(f4_get subtitle nas_host ""); _port=$(f4_get subtitle nas_port 8080)
    _proto=$(f4_get subtitle protocol http-chunk); _path=$(f4_get subtitle path /inference)
    [ -n "$_host" ] || { f4_err "nas_host not configured" not_configured; return 1; }
    f4_have arecord || { f4_err "binary_missing: arecord" binary_missing; return 1; }
    _why=$(f4_mem_guard 15 subtitle) || { f4_err "$_why" insufficient_memory; return 1; }
    f4_pid_alive "$F4_TMP/features4/subtitle.pid" >/dev/null && { f4_err "subtitle already running" already_running; return 1; }
    f4_ensure
    _dev=$(f4_get subtitle device default); _sr=$(f4_get subtitle sample_rate 16000)
    case "$_proto" in
      tcp-raw|wyoming)
        f4_have nc || { f4_err "binary_missing: nc" binary_missing; return 1; }
        ( arecord -D "$_dev" -f S16_LE -r "$_sr" -c 1 -t raw 2>/dev/null \
          | nc "$_host" "$_port" 2>/dev/null ) >/dev/null 2>&1 & ;;
      http-chunk)
        f4_have curl || { f4_err "binary_missing: curl" binary_missing; return 1; }
        ( arecord -D "$_dev" -f S16_LE -r "$_sr" -c 1 -t wav 2>/dev/null \
          | curl -sS -N -H 'Transfer-Encoding: chunked' -H 'Content-Type: audio/wav' \
              --data-binary @- "http://$_host:$_port$_path" \
              >> "$F4_TMP/features4/subtitle_stream.log" 2>&1 ) >/dev/null 2>&1 & ;;
    esac
    _pid=$!
    printf '%s\n' "$_pid" > "$F4_TMP/features4/subtitle.pid"
    sleep 1
    if ! kill -0 "$_pid" 2>/dev/null; then
      rm -f "$F4_TMP/features4/subtitle.pid"
      f4_state_set subtitle last_error "stream_exited_immediately proto=$_proto"
      f4_err "subtitle stream exited immediately (mic $_dev or NAS endpoint $_host:$_port unavailable?)" start_failed; return 1
    fi
    f4_state_set subtitle running 1; f4_state_set subtitle started_at "$(f4_now)"
    f4_state_set subtitle last_error ""
    f4_log "subtitle streaming to $_host:$_port proto=$_proto"
    f4_ok "subtitle streaming to NAS $_host:$_port ($_proto); transcription runs on NAS, local side only pushes audio" \
      "{\"running\":true,\"host\":\"$(f4_jesc "$_host")\",\"port\":$_port,\"protocol\":\"$_proto\",\"preset\":\"$(f4_get subtitle preset whisper-cpp)\",\"local_asr\":false}"
    ;;
  stop)
    f4_subtitle_stop
    f4_ok "subtitle stopped" '{"running":false}'
    ;;
  *) f4_err "unknown subtitle action: $_act (presets|apply_preset|test|start|stop)" unknown_action; return 1 ;;
  esac
}

# ---- 3.8 Matter bridge (feasibility first; HA bridge is the alternative) ----
F4_MATTER_ALT="recommended alternative: keep batch-1 MQTT + HA discovery, let Home Assistant (on NAS) expose the speaker to Matter ecosystems via its Matter bridge; native Matter on LX06 needs an armv7 Matter SDK port (RSS est. 30-80MB) and there is no 802.15.4 Thread radio on this hardware"
f4_matter_check_json() {
  _bin=$(f4_bin_path matter); _arch=$(uname -m 2>/dev/null)
  _mem=$(f4_mem_avail_mb); _data_kb=$(f4_data_free_kb)
  _thread=false
  for _d in /dev/ttyACM* /dev/ttyUSB*; do [ -e "$_d" ] && _thread=true; done
  _feasible=false; [ -n "$_bin" ] && _feasible=true
  printf '{"binary":"%s","binary_present":%s,"arch":"%s","mem_available_mb":%s,"data_free_kb":%s,"thread_radio":%s,"native_feasible":%s,"ha_bridge_enabled":%s,"alternative":"%s"}' \
    "$(f4_jesc "$(f4_get matter binary matter-bridge)")" \
    "$([ -n "$_bin" ] && echo true || echo false)" "$(f4_jesc "$_arch")" \
    "${_mem:--1}" "${_data_kb:-0}" "$_thread" "$_feasible" \
    "$(f4_bool "$(f4_get matter ha_bridge 1)")" "$(f4_jesc "$F4_MATTER_ALT")"
}
f4_act_matter() {
  _act="$1"; shift
  case "$_act" in
  check)
    _chk=$(f4_matter_check_json)
    if [ -n "$(f4_bin_path matter)" ]; then
      f4_ok "matter binary present; native bridge can start" "$_chk"
    else
      printf '{"ok":false,"error":"matter binary_missing: %s not installed (no armv7 Matter stack in image). %s","code":"binary_missing","data":%s}\n' \
        "$(f4_jesc "$(f4_get matter binary matter-bridge)")" "$(f4_jesc "$F4_MATTER_ALT")" "$_chk"
      return 1
    fi
    ;;
  start)
    f4_enabled matter || { f4_err "matter disabled (enabled=0); enable in config first" disabled; return 1; }
    _bin=$(f4_bin_path matter)
    if [ -z "$_bin" ]; then
      printf '{"ok":false,"error":"cannot start native Matter: binary_missing %s. %s","code":"binary_missing","data":%s}\n' \
        "$(f4_jesc "$(f4_get matter binary matter-bridge)")" "$(f4_jesc "$F4_MATTER_ALT")" "$(f4_matter_check_json)"
      return 1
    fi
    [ -n "$(f4_get matter passcode "")" ] || { f4_err "passcode not configured (8-digit Matter setup passcode required)" not_configured; return 1; }
    _why=$(f4_mem_guard 80 matter) || { f4_err "$_why" insufficient_memory; return 1; }
    f4_pid_alive "$F4_TMP/features4/matter.pid" >/dev/null && { f4_err "matter already running" already_running; return 1; }
    f4_ensure
    ( "$_bin" --vendor-id "$(f4_get matter vendor_id 65521)" \
        --product-id "$(f4_get matter product_id 32768)" \
        --discriminator "$(f4_get matter discriminator 3840)" \
        --passcode "$(f4_get matter passcode "")" \
        --device-name "$(f4_get matter device_name 'LX06 Speaker')" \
        >> "$F4_TMP/features4/matter.log" 2>&1 ) >/dev/null 2>&1 &
    _pid=$!; printf '%s\n' "$_pid" > "$F4_TMP/features4/matter.pid"
    sleep 1
    if ! kill -0 "$_pid" 2>/dev/null; then
      rm -f "$F4_TMP/features4/matter.pid"
      f4_state_set matter last_error "matter_exited_immediately"
      f4_err "matter binary exited immediately (see matter.log)" start_failed; return 1
    fi
    f4_state_set matter running 1; f4_state_set matter last_error ""
    f4_ok "matter bridge started" "{\"running\":true,\"device_name\":\"$(f4_jesc "$(f4_get matter device_name 'LX06 Speaker')")\"}"
    ;;
  stop)
    f4_stop_pidfile "$F4_TMP/features4/matter.pid"
    f4_state_set matter running 0
    f4_ok "matter stopped" '{"running":false}'
    ;;
  *) f4_err "unknown matter action: $_act (check|start|stop)" unknown_action; return 1 ;;
  esac
}

# ---- 3.9 SOS help-keyword guard (reuses KWS; NOT medical grade) ----
F4_SOS_DISCLAIMER="auxiliary reminder only, NOT medical-grade: keyword spotting can miss or false-alarm; do not rely on it as the sole emergency channel"
f4_sos_alert() { # <keyword> <test:0|1>
  _kw="$1"; _test="${2:-0}"
  f4_state_set sos pending_since 0
  f4_state_set sos last_alert "$(f4_now) $_kw test=$_test"
  f4_state_set sos alert_count $(( $(f4_state_get sos alert_count 0) + 1 ))
  _prefix=""; [ "$_test" = "1" ] && _prefix="[测试] "
  f4_push sos "$(f4_get sos push_level alert)" "${_prefix}呼救关键词触发: $_kw。请立即确认家人安全。($F4_SOS_DISCLAIMER)"
  f4_log "sos alert keyword=$_kw test=$_test sip_call=$(f4_get sos sip_call 0)"
}
f4_sos_tick() { # confirm window expiry -> alert
  _pending=$(f4_state_get sos pending_since 0)
  [ "${_pending:-0}" -gt 0 ] 2>/dev/null || return 0
  if [ $(( $(f4_now) - _pending )) -ge "$(f4_get sos confirm_window_seconds 15)" ]; then
    f4_sos_alert "$(f4_state_get sos pending_keyword unknown)" 0
  fi
}
f4_act_sos() {
  _act="$1"; shift
  case "$_act" in
  start)
    f4_enabled sos || { f4_err "sos disabled (enabled=0); set ack_not_medical=1 and enabled=1 first" disabled; return 1; }
    [ "$(f4_get sos ack_not_medical 0)" = "1" ] \
      || { f4_err "ack_not_medical=1 required: $F4_SOS_DISCLAIMER" ack_required; return 1; }
    f4_require_ready sos 50 || return 1
    f4_pid_alive "$F4_TMP/features4/sos.pid" >/dev/null && { f4_err "sos already running" already_running; return 1; }
    f4_ensure
    _bin=$(f4_bin_path sos); _md=$(f4_model_dir sos)
    # KWS worker: each stdout hit line feeds the confirm state machine.
    ( "$_bin" --tokens="$_md/tokens.txt" --keywords-file="$_md/keywords.txt" \
        --device="$(f4_get sos device default)" 2>/dev/null \
      | while IFS= read -r _line; do
          [ -n "$_line" ] && features4_action sos hit "$_line" >/dev/null 2>&1
        done ) >/dev/null 2>&1 &
    _pid=$!; printf '%s\n' "$_pid" > "$F4_TMP/features4/sos.pid"
    sleep 1
    if ! kill -0 "$_pid" 2>/dev/null; then
      rm -f "$F4_TMP/features4/sos.pid"
      f4_state_set sos last_error "kws_exited_immediately"
      f4_err "KWS worker exited immediately (model/keywords/device?)" start_failed; return 1
    fi
    f4_state_set sos running 1; f4_state_set sos last_error ""
    f4_ok "sos guard running (keywords: $(f4_get sos keywords '救命,帮帮我,快来人')). $F4_SOS_DISCLAIMER" \
      "{\"running\":true,\"keywords\":\"$(f4_jesc "$(f4_get sos keywords '救命,帮帮我,快来人')")\",\"confirm_window_seconds\":$(f4_get sos confirm_window_seconds 15),\"medical_grade\":false,\"disclaimer\":\"$(f4_jesc "$F4_SOS_DISCLAIMER")\"}"
    ;;
  stop)
    f4_stop_pidfile "$F4_TMP/features4/sos.pid"
    f4_state_set sos running 0; f4_state_set sos pending_since 0
    f4_ok "sos guard stopped" '{"running":false,"medical_grade":false}'
    ;;
  hit) # hit [keyword] from KWS worker / manual injection
    _kw="${1:-unknown}"
    _pending=$(f4_state_get sos pending_since 0)
    if [ "${_pending:-0}" -gt 0 ] 2>/dev/null; then
      # second hit inside confirm window: alert immediately
      f4_sos_alert "$_kw" 0
      f4_ok "sos alert sent (confirmed by second hit: $_kw)" \
        "{\"alerted\":true,\"keyword\":\"$(f4_jesc "$_kw")\",\"medical_grade\":false,\"disclaimer\":\"$(f4_jesc "$F4_SOS_DISCLAIMER")\"}"
    else
      f4_state_set sos pending_since "$(f4_now)"
      f4_state_set sos pending_keyword "$_kw"
      f4_push sos warn "检测到呼救词「$_kw」,$(f4_get sos confirm_window_seconds 15)秒内未取消将推送家人。误报请在WebUI取消。"
      f4_ok "sos pending confirmation (keyword=$_kw, window=$(f4_get sos confirm_window_seconds 15)s; cancel to suppress)" \
        "{\"alerted\":false,\"pending\":true,\"keyword\":\"$(f4_jesc "$_kw")\",\"confirm_window_seconds\":$(f4_get sos confirm_window_seconds 15),\"medical_grade\":false}"
    fi
    ;;
  cancel)
    f4_state_set sos pending_since 0
    f4_log "sos pending cancelled by user"
    f4_ok "sos pending alert cancelled" '{"pending":false,"alerted":false}'
    ;;
  test) # full alert path, marked as test
    f4_sos_alert "测试关键词" 1
    f4_ok "sos test alert pushed. $F4_SOS_DISCLAIMER" \
      "{\"alerted\":true,\"test\":true,\"medical_grade\":false,\"disclaimer\":\"$(f4_jesc "$F4_SOS_DISCLAIMER")\"}"
    ;;
  gen_keywords) # write plain keyword list for the KWS model dir (NAS)
    _md=$(f4_model_dir sos)
    _why=$(f4_model_dir_guard sos) || { f4_err "$_why" model_on_data_forbidden; return 1; }
    mkdir -p "$_md" 2>/dev/null && [ -w "$_md" ] \
      || { f4_err "model_dir not writable (NAS down?): $_md" nas_unavailable; return 1; }
    printf '%s' "$(f4_get sos keywords '救命,帮帮我,快来人')" | tr ',' '\n' > "$_md/keywords.txt.tmp.$$" \
      && mv -f "$_md/keywords.txt.tmp.$$" "$_md/keywords.txt" \
      || { f4_err "cannot write keywords.txt in $_md" write_failed; return 1; }
    f4_ok "keywords.txt written to $_md (note: sherpa-onnx KWS may need tokenized form per its tokens.txt; verify on device)" \
      "{\"model_dir\":\"$(f4_jesc "$_md")\",\"keywords\":\"$(f4_jesc "$(f4_get sos keywords '救命,帮帮我,快来人')")\",\"missing\":$(f4_missing_json sos)}"
    ;;
  *) f4_err "unknown sos action: $_act (start|stop|hit|cancel|test|gen_keywords)" unknown_action; return 1 ;;
  esac
}

# ---- unified status / dispatch / daemon ----
f4_feature_state() { # <feature> -> disabled|missing|unsupported|running|ready
  _f="$1"
  case "$_f" in
    karaoke|subtitle|matter|sos)
      f4_pid_alive "$F4_TMP/features4/$_f.pid" >/dev/null && { printf 'running'; return; } ;;
    sleep)
      [ "$(f4_state_get sleep session_active 0)" = "1" ] && { printf 'running'; return; } ;;
  esac
  f4_enabled "$_f" || { printf 'disabled'; return; }
  if [ "$_f" = "doa" ]; then
    _ch=$(f4_doa_channels_cached)
    [ "${_ch:-0}" -lt 2 ] 2>/dev/null && { printf 'unsupported'; return; }
  fi
  [ -n "$(f4_missing_list "$_f")" ] && { printf 'missing'; return; }
  printf 'ready'
}
f4_feature_status() { # <feature> -> JSON object
  _f="$1"; _en=false; f4_enabled "$_f" && _en=true
  _state=$(f4_feature_state "$_f")
  _extra=",\"state\":\"$_state\",\"missing\":$(f4_missing_json "$_f"),\"last_error\":\"$(f4_jesc "$(f4_state_get "$_f" last_error "")")\""
  case "$_f" in
    asr) _extra="$_extra,\"preset\":\"$(f4_get asr model_preset "$(f4_default_preset asr)")\",\"model_dir\":\"$(f4_jesc "$(f4_model_dir asr)")\",\"last_rtf\":\"$(f4_state_get asr last_rtf "")\",\"on_demand\":true" ;;
    voiceprint) _extra="$_extra,\"preset\":\"$(f4_get voiceprint model_preset "$(f4_default_preset voiceprint)")\",\"profiles_dir\":\"$(f4_jesc "$(f4_vp_profiles_dir)")\",\"auth\":false,\"disclaimer\":\"$(f4_jesc "$F4_VP_DISCLAIMER")\",\"last_identify\":\"$(f4_jesc "$(f4_state_get voiceprint last_identify "")")\"" ;;
    envsound) _extra="$_extra,\"preset\":\"$(f4_get envsound model_preset "$(f4_default_preset envsound)")\",\"push_only\":true,\"privacy_led\":$(f4_bool "$(f4_get envsound privacy_led 1)"),\"window_open\":$(f4_env_window_open && echo true || echo false),\"duty\":\"$(f4_get envsound duty_on_seconds 5)s/$(f4_get envsound duty_off_seconds 25)s\",\"last_event\":\"$(f4_jesc "$(f4_state_get envsound last_event "")")\"" ;;
    doa) _ch=$(f4_doa_channels_cached)
      _extra="$_extra,\"channels\":${_ch:-0},\"supported\":$([ "${_ch:-0}" -ge 2 ] 2>/dev/null && echo true || echo false),\"last_angle\":\"$(f4_state_get doa last_angle "")\",\"note\":\"$([ "${_ch:-0}" -ge 2 ] 2>/dev/null && echo 'multichannel capture detected; estimate still needs the raw mic device free' || echo 'not detected yet; run detect to probe capture channels')\"" ;;
    karaoke) _run=false; f4_pid_alive "$F4_TMP/features4/karaoke.pid" >/dev/null && _run=true
      _extra="$_extra,\"running\":$_run,\"effect\":\"$(f4_get karaoke effect echo)\",\"backend\":\"$(f4_karaoke_backend)\",\"volume_cap\":$(f4_get karaoke volume_cap 25),\"low_volume_mode\":true" ;;
    sleep) _extra="$_extra,\"session_active\":$(f4_bool "$(f4_state_get sleep session_active 0)"),\"store_audio\":false,\"last_db\":\"$(f4_state_get sleep last_db "")\",\"stats\":$(f4_sleep_report_json)" ;;
    subtitle) _run=false; f4_pid_alive "$F4_TMP/features4/subtitle.pid" >/dev/null && _run=true
      _extra="$_extra,\"running\":$_run,\"preset\":\"$(f4_get subtitle preset whisper-cpp)\",\"protocol\":\"$(f4_get subtitle protocol http-chunk)\",\"nas_host\":\"$(f4_jesc "$(f4_get subtitle nas_host "")")\",\"nas_port\":$(f4_get subtitle nas_port 8080),\"local_asr\":false" ;;
    matter) _run=false; f4_pid_alive "$F4_TMP/features4/matter.pid" >/dev/null && _run=true
      _extra="$_extra,\"running\":$_run,\"check\":$(f4_matter_check_json)" ;;
    sos) _run=false; f4_pid_alive "$F4_TMP/features4/sos.pid" >/dev/null && _run=true
      _extra="$_extra,\"running\":$_run,\"keywords\":\"$(f4_jesc "$(f4_get sos keywords '救命,帮帮我,快来人')")\",\"pending\":$([ "$(f4_state_get sos pending_since 0)" -gt 0 ] 2>/dev/null && echo true || echo false),\"alert_count\":$(f4_state_get sos alert_count 0),\"medical_grade\":false,\"disclaimer\":\"$(f4_jesc "$F4_SOS_DISCLAIMER")\"" ;;
  esac
  printf '{"enabled":%s%s}' "$_en" "$_extra"
}
features4_status_json() {
  _out=""; _first=1
  for _f in $F4_FEATURES; do
    [ "$_first" = "1" ] && _first=0 || _out="$_out,"
    _out="$_out\"$_f\":$(f4_feature_status "$_f")"
  done
  _daemon=false; f4_pid_alive "$F4_TMP/features4/daemon.pid" >/dev/null && _daemon=true
  printf '{"ok":true,"data":{"daemon_running":%s,"mem_available_mb":%s,"mem_budget_warning":"%s","mic_shared_users":"唤醒词/HA卫星/声级/音调检测/睡眠监测/字幕/卡拉OK/Line-in/语音留言/房间校正/DOA/环境音/ASR/声纹（采集单例锁）","features":{%s}}}\n' \
    "$_daemon" "$(f4_mem_avail_mb)" "$(f4_jesc "$(f4_mem_budget_warn)")" "$_out"
}
features4_action() { # <feature> <action> [args...]
  _f="$1"; _act="$2"; shift 2 2>/dev/null
  f4_feature_ok "$_f" || { f4_err "unknown feature: $_f" unknown_feature; return 1; }
  [ -n "$_act" ] || { f4_err "no action given for $_f" bad_args; return 1; }
  f4_ensure
  case "$_f" in
    asr) f4_act_asr "$_act" "$@" ;;
    voiceprint) f4_act_voiceprint "$_act" "$@" ;;
    envsound) f4_act_envsound "$_act" "$@" ;;
    doa) f4_act_doa "$_act" "$@" ;;
    karaoke) f4_act_karaoke "$_act" "$@" ;;
    sleep) f4_act_sleep "$_act" "$@" ;;
    subtitle) f4_act_subtitle "$_act" "$@" ;;
    matter) f4_act_matter "$_act" "$@" ;;
    sos) f4_act_sos "$_act" "$@" ;;
  esac
}
f4_any_enabled() {
  for _f in $F4_FEATURES; do f4_enabled "$_f" && return 0; done
  return 1
}
features4_tick() { # one periodic pass (daemon + tests)
  f4_ensure
  f4_env_tick
  f4_sleep_tick
  f4_sos_tick
  # karaoke auto-stop at deadline; subtitle/matter/sos pid reap
  if f4_pid_alive "$F4_TMP/features4/karaoke.pid" >/dev/null; then
    _dl=$(f4_state_get karaoke deadline 0)
    if [ "${_dl:-0}" -gt 0 ] 2>/dev/null && [ "$(f4_now)" -ge "$_dl" ]; then
      f4_karaoke_stop; f4_log "karaoke auto-stop (max_minutes reached)"
    fi
  fi
  for _f in karaoke subtitle matter sos; do
    if [ -f "$F4_TMP/features4/$_f.pid" ] && ! f4_pid_alive "$F4_TMP/features4/$_f.pid" >/dev/null; then
      rm -f "$F4_TMP/features4/$_f.pid"; f4_state_set "$_f" running 0
      f4_state_set "$_f" last_error "worker_exited"
    fi
  done
  return 0
}
features4_daemon() { # periodic worker; exits when nothing enabled
  f4_ensure
  exec 7>"$F4_TMP/features4/daemon.lock" 2>/dev/null || return 1
  flock -n 7 2>/dev/null || { exec 7>&-; return 0; }
  printf '%s\n' "$$" > "$F4_TMP/features4/daemon.pid" 2>/dev/null
  trap 'rm -f "$F4_TMP/features4/daemon.pid"; exit 0' TERM INT
  f4_log "features4 daemon started"
  while f4_any_enabled; do
    features4_tick
    sleep 5 7>&- 2>/dev/null & wait $! 2>/dev/null
  done
  rm -f "$F4_TMP/features4/daemon.pid" 2>/dev/null
  f4_log "features4 daemon stopped (nothing enabled)"
  return 0
}
