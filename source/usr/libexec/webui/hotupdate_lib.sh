#!/bin/sh
# LX06 v6.6 hot-update (热更新) library.
#
# Purpose: update WebUI / shell scripts WITHOUT reflashing firmware.
# Files under /data/hotupdate/overlay/<rootfs-relative-path> are
# bind-mounted over the matching read-only rootfs file at boot
# (etc/init.d/hotupdate, START=11, i.e. before webui S97) and whenever
# a package is applied. Removing the overlay restores stock exactly;
# the squashfs image is never modified.
#
# Layout on device:
#   /data/hotupdate/version        current hot-update version ("none" = stock)
#   /data/hotupdate/manifest.json  manifest of the applied package
#   /data/hotupdate/overlay/       applied files, tree mirrors rootfs paths
#   /data/hotupdate/backup/        previous overlay+version+manifest (rollback)
#   /data/hotupdate/config         CHECK_URL= / UPDATE_URL= / BASE_VERSION=
#   /data/hotupdate/incoming/      downloaded packages
#   /data/hotupdate/mounted.list   relpaths currently bind-mounted
#   /data/hotupdate/last_result    KEY=VALUE state of last apply/rollback
#   /data/hotupdate/hotupdate.log  log (rotated at 256KB)
#
# Package format (built by tools/make_hotupdate.sh, tar.gz):
#   manifest.json  {"version":"6.6.1","min_base_version":"6.6",
#                   "restart_services":["webui"],
#                   "files":[{"path":"usr/libexec/webui/x.sh",
#                             "md5":"<32hex>","size":123}, ...]}
#   files/<rootfs-relative-path>   payload tree
# MD5 is an integrity check, NOT a signature: only apply packages from
# a source you trust, and use an https CHECK_URL/UPDATE_URL.
# Packages are INCREMENTAL: their files merge into the existing
# overlay, untouched overlay files from earlier packages stay in
# effect (a package cannot delete a file; rollback / total reset
# below removes overlays). The backup always holds the previous
# known-good overlay snapshot: it is only replaced after a new
# version passes health check, so a failed apply never destroys
# the manual-rollback point.
# Packages may only replace EXISTING files under the whitelist
# (usr/libexec/webui/, usr/share/webui/, etc/init.d/, usr/bin/) because
# a bind-mount point cannot be created on the read-only squashfs.
# etc/init.d/dropbear and etc/init.d/adbd are refused on purpose:
# SSH/ADB are the rescue channels and must stay stock.
#
# Public API (for cgi-bin/api integration; source this file):
#   hu_status_json          one-line JSON: versions, counts, last_result
#   hu_version              print current hot-update version (or "none")
#   hu_check_update [url]   one-line JSON vs CHECK_URL (config preset)
#   hu_download_update [url] [md5]   download to incoming/, print path
#   hu_apply <pkg.tar.gz>   synchronous apply (see detached note below)
#   hu_apply_detached <pkg> background apply; poll hu_status_json
#   hu_rollback             swap current<->backup, remount, restart, verify
#   hu_rollback_detached    background rollback; poll hu_status_json
#   hu_update_now_detached  check + download + apply in background
#   hu_boot_apply           boot-time mount (syntax-gated, no restart)
#   hu_unmount_all          drop all bind mounts (stock files visible)
# CLI (same file executed directly):
#   sh /usr/libexec/webui/hotupdate_lib.sh status|version|check|download
#   sh /usr/libexec/webui/hotupdate_lib.sh apply <pkg>|rollback|unmount
#
# IMPORTANT for API integration: if restart_services includes "webui",
# a synchronous hu_apply called from CGI would be killed when httpd
# restarts, before health-check/rollback could run. Always call
# hu_apply_detached / hu_rollback_detached / hu_update_now_detached
# from CGI and poll hu_status_json (last_result.state becomes
# applying -> ok | rolled_back | failed). Apply/rollback re-exec
# themselves from a /tmp copy of this lib, so a package may safely
# replace hotupdate_lib.sh itself.
#
# SSH 联动调试 (SSH joint debugging):
#   ssh root@<speaker-ip>
#   /etc/init.d/hotupdate status          # versions + last result
#   /etc/init.d/hotupdate rollback        # manual rollback to backup
#   sh /usr/libexec/webui/hotupdate_lib.sh status
#   cat /data/hotupdate/version /data/hotupdate/last_result
#   tail -n 50 /data/hotupdate/hotupdate.log
#   grep hotupdate /proc/mounts           # active bind mounts
#   ls -R /data/hotupdate/overlay         # what is overriding stock
#   # apply a package pushed over scp:
#   scp pkg.tar.gz root@<speaker-ip>:/tmp/ && \
#     ssh root@<speaker-ip> 'sh /usr/libexec/webui/hotupdate_lib.sh apply /tmp/pkg.tar.gz'
#   # emergency: WebUI broken but SSH alive -> rollback (above).
#   # total reset to stock (next boot is pure firmware):
#   sh /usr/libexec/webui/hotupdate_lib.sh unmount
#   rm -rf /data/hotupdate/overlay /data/hotupdate/version \
#          /data/hotupdate/manifest.json && reboot
#   # if SSH is also dead use ADB shell (adbd is never overlaid) and
#   # run the same total-reset commands there.
#
# Host mock testing: set HU_DATA=<tmp>/data/hotupdate HU_ROOT=<tmp>/rootfs
# HU_MOCK=1 HU_LIB_PATH=<path to this file>. Mock bind-mount = copy the
# overlay file onto $HU_ROOT/<relpath> after saving the pristine base
# file under $HU_DATA/mock_pristine/ (unmount restores it), service
# restarts are appended to $HU_DATA/restart.log, and the WebUI ping is
# skipped unless HU_HEALTH_URL is set. HU_MOCK_HEALTH_FAIL=1 forces the
# post-apply health check to fail (auto-rollback test hook).

HU_DEFAULT_BASE_VERSION="8.3"
# Preset check URL (v8.3.1): GitHub Releases one-click OTA, PRIVATE repo.
# latest.json lives on the repo main branch; the package is a Release
# asset (API asset URL). Both need GITHUB_TOKEN in /data/hotupdate/config
# (fine-grained PAT, this repo only, Contents read-only; set via Web
# 系统更新 page, never echoed back). Format:
# {"version":"8.3.1","url":"https://api.github.com/repos/.../releases/assets/<id>","md5":"<pkg md5>"}
# CHECK_URL in /data/hotupdate/config overrides this when non-empty.
HU_DEFAULT_CHECK_URL="https://api.github.com/repos/cheshi888/lx06-updates/contents/latest.json"
HU_MAX_FILES="${HU_MAX_FILES:-200}"
HU_MAX_UNPACKED_KB="${HU_MAX_UNPACKED_KB:-32768}"

_hu_paths() {
  HU_DATA="${HU_DATA:-/data/hotupdate}"
  HU_ROOT="${HU_ROOT:-}"
  HU_OVERLAY="$HU_DATA/overlay"
  HU_BACKUP="$HU_DATA/backup"
  HU_VERSION_FILE="$HU_DATA/version"
  HU_MANIFEST_FILE="$HU_DATA/manifest.json"
  HU_CONFIG_FILE="${HU_CONFIG:-$HU_DATA/config}"
  HU_MOUNTED_LIST="$HU_DATA/mounted.list"
  HU_LAST_RESULT="$HU_DATA/last_result"
  HU_LOG_FILE="$HU_DATA/hotupdate.log"
  HU_LIB_PATH="${HU_LIB_PATH:-/usr/libexec/webui/hotupdate_lib.sh}"
}

hu_log() {
  _hu_paths
  mkdir -p "$HU_DATA" 2>/dev/null
  if [ -f "$HU_LOG_FILE" ]; then
    _hu_sz=$(wc -c < "$HU_LOG_FILE" 2>/dev/null | tr -d ' ')
    case "$_hu_sz" in ''|*[!0-9]*) _hu_sz=0 ;; esac
    [ "$_hu_sz" -gt 262144 ] && mv -f "$HU_LOG_FILE" "$HU_LOG_FILE.1" 2>/dev/null
  fi
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" \
    >> "$HU_LOG_FILE" 2>/dev/null
  printf 'hotupdate: %s\n' "$*" >&2
  [ "${HU_MOCK:-0}" = "1" ] || logger -t hotupdate "$*" 2>/dev/null
  return 0
}

_hu_jesc() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\r\n\t'
}

_hu_ensure_dirs() {
  _hu_paths
  mkdir -p "$HU_DATA" "$HU_OVERLAY" "$HU_DATA/incoming" 2>/dev/null
  if [ ! -f "$HU_CONFIG_FILE" ]; then
    {
      printf '# LX06 hot-update config\n'
      printf '# CHECK_URL=https://example.com/lx06/latest.json\n'
      printf 'CHECK_URL=%s\n' "$HU_DEFAULT_CHECK_URL"
      printf 'UPDATE_URL=\n'
      printf 'BASE_VERSION=%s\n' "$HU_DEFAULT_BASE_VERSION"
    } > "$HU_CONFIG_FILE.tmp.$$" 2>/dev/null \
      && mv -f "$HU_CONFIG_FILE.tmp.$$" "$HU_CONFIG_FILE" 2>/dev/null
  fi
}

# hu_config_get <KEY> [default]  (env HU_<KEY> wins over config file)
hu_config_get() {
  _hu_paths
  eval "_hu_env=\${HU_$1:-}"
  if [ -n "$_hu_env" ]; then printf '%s' "$_hu_env"; return 0; fi
  _hu_v=""
  [ -f "$HU_CONFIG_FILE" ] && \
    _hu_v=$(sed -n "s/^$1=//p" "$HU_CONFIG_FILE" 2>/dev/null | head -1 | tr -d '\r')
  [ -n "$_hu_v" ] && printf '%s' "$_hu_v" || printf '%s' "$2"
}

hu_base_version() {
  _hu_paths
  if [ -n "${HU_BASE_VERSION:-}" ]; then printf '%s' "$HU_BASE_VERSION"; return 0; fi
  if [ -s "${HU_ROOT:-}/etc/lx06_version" ]; then
    head -1 "${HU_ROOT:-}/etc/lx06_version" | tr -d '\r\n '; return 0
  fi
  if [ -s "$HU_DATA/base_version" ]; then
    head -1 "$HU_DATA/base_version" | tr -d '\r\n '; return 0
  fi
  hu_config_get BASE_VERSION "$HU_DEFAULT_BASE_VERSION"
}

hu_version() {
  _hu_paths
  _hu_v=""
  [ -s "$HU_VERSION_FILE" ] && _hu_v=$(head -1 "$HU_VERSION_FILE" | tr -d '\r\n ')
  [ -n "$_hu_v" ] && printf '%s' "$_hu_v" || printf 'none'
}

_hu_backup_version() {
  _hu_paths
  _hu_v=""
  [ -s "$HU_BACKUP/version" ] && _hu_v=$(head -1 "$HU_BACKUP/version" | tr -d '\r\n ')
  [ -n "$_hu_v" ] && printf '%s' "$_hu_v" || printf 'none'
}

# _hu_ver_cmp <a> <b> -> prints -1, 0 or 1 (dotted numeric; "none" is lowest)
_hu_ver_cmp() {
  if [ "$1" = "$2" ]; then printf '0'; return 0; fi
  if [ "$1" = "none" ] || [ -z "$1" ]; then printf '%s' '-1'; return 0; fi
  if [ "$2" = "none" ] || [ -z "$2" ]; then printf '1'; return 0; fi
  printf '%s %s\n' "$1" "$2" | awk '{
    na = split($1, a, /[.-]/); nb = split($2, b, /[.-]/);
    n = (na > nb ? na : nb);
    for (i = 1; i <= n; i++) {
      x = (i <= na ? a[i] + 0 : 0); y = (i <= nb ? b[i] + 0 : 0);
      if (x < y) { print -1; exit }
      if (x > y) { print 1; exit }
    }
    print 0
  }'
}

_hu_version_ok() { # charset for version strings from packages/URLs
  case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; *) return 0 ;; esac
}

# _hu_path_ok <relpath>: traversal-proof + whitelist + rescue-channel deny
_hu_path_ok() {
  case "$1" in
    ''|/*|*\\*|*//*|../*|*/../*|*/..|./*|*/./*|*/.|*'
'*) return 1 ;;
    *[!A-Za-z0-9._/-]*) return 1 ;;
  esac
  case "$1" in
    etc/init.d/dropbear|etc/init.d/adbd) return 1 ;;
    usr/libexec/webui/*|usr/share/webui/*|etc/init.d/*|usr/bin/*|bin/simple_dhcp.sh) return 0 ;;
    # 8821cs load fix (down->down_interruptible, tools/patch_8821cs_down.py):
    # exact path only; takes effect at next boot insmod (S61, after the
    # S11 overlay mount). wireless try_insmod falls back to the stock
    # module if the overlay copy fails to bring wlan0 up.
    lib/modules/4.9.61/8821cs.ko) return 0 ;;
    # IR short-code fix: exact path only (41/63 keys restored).
    usr/share/ir/ir_db.tsv|usr/share/ir/ir_db.tsv.gz) return 0 ;;
    *) return 1 ;;
  esac
}

_hu_service_ok() {
  case "$1" in ''|*[!a-z0-9_-]*) return 1 ;; *) return 0 ;; esac
}

_hu_md5() { md5sum "$1" 2>/dev/null | awk '{print $1}'; }

_hu_dir_kb() {
  [ -d "$1" ] || { printf '0'; return 0; }
  du -sk "$1" 2>/dev/null | awk '{print $1+0}'
}

_hu_free_kb() {
  _hu_paths
  # mock hook: pretend this much free space (space-precheck test)
  [ -n "${HU_FREE_KB_OVERRIDE:-}" ] && { printf '%s' "$HU_FREE_KB_OVERRIDE"; return 0; }
  _hu_f=$(df -Pk "$HU_DATA" 2>/dev/null | awk 'NR==2{print $4+0}')
  [ -n "$_hu_f" ] || _hu_f=$(df -k "$HU_DATA" 2>/dev/null | awk 'NR==2{print $4+0}')
  printf '%s' "${_hu_f:-0}"
}

_hu_set_result() { # <state> <version> <message>
  _hu_paths
  mkdir -p "$HU_DATA" 2>/dev/null
  {
    printf 'state=%s\n' "$1"
    printf 'version=%s\n' "$2"
    printf 'message=%s\n' "$(printf '%s' "$3" | tr -d '\r\n')"
    printf 'ts=%s\n' "$(date +%s 2>/dev/null)"
  } > "$HU_LAST_RESULT.tmp.$$" 2>/dev/null \
    && mv -f "$HU_LAST_RESULT.tmp.$$" "$HU_LAST_RESULT" 2>/dev/null
  sync 2>/dev/null
}

_hu_result_get() {
  _hu_paths
  [ -f "$HU_LAST_RESULT" ] && sed -n "s/^$1=//p" "$HU_LAST_RESULT" 2>/dev/null | head -1
}

# --- lock: mkdir is atomic on both device fs and host; stale-pid steal ---
_hu_lock() {
  _hu_paths
  mkdir -p "$HU_DATA" 2>/dev/null
  _hu_n=0
  while ! mkdir "$HU_DATA/.lock" 2>/dev/null; do
    _hu_pid=$(cat "$HU_DATA/.lock/pid" 2>/dev/null)
    case "$_hu_pid" in ''|*[!0-9]*) _hu_pid=0 ;; esac
    if [ "$_hu_pid" -gt 0 ] && ! kill -0 "$_hu_pid" 2>/dev/null; then
      rm -rf "$HU_DATA/.lock" 2>/dev/null; continue
    fi
    _hu_n=$((_hu_n + 1))
    [ "$_hu_n" -ge 30 ] && { hu_log "lock busy (pid $_hu_pid)"; return 1; }
    sleep 1
  done
  printf '%s\n' "$$" > "$HU_DATA/.lock/pid" 2>/dev/null
  return 0
}
_hu_unlock() { _hu_paths; rm -rf "$HU_DATA/.lock" 2>/dev/null; }

# --- manifest parser ---------------------------------------------------
# _hu_parse_manifest <file> -> TSV lines:
#   version<TAB>x / min_base<TAB>x / service<TAB>name /
#   file<TAB>relpath<TAB>md5<TAB>size
_hu_parse_manifest() {
  awk '
    { buf = buf $0 "\n" }
    END {
      if (match(buf, /"version"[ \t]*:[ \t]*"[^"]*"/)) {
        s = substr(buf, RSTART, RLENGTH); sub(/^[^"]*"version"[^"]*"/, "", s); sub(/"$/, "", s)
        print "version\t" s
      }
      if (match(buf, /"min_base_version"[ \t]*:[ \t]*"[^"]*"/)) {
        s = substr(buf, RSTART, RLENGTH); sub(/^[^"]*"min_base_version"[^"]*"/, "", s); sub(/"$/, "", s)
        print "min_base\t" s
      }
      if (match(buf, /"baseline_version"[ \t]*:[ \t]*"[^"]*"/)) {
        s = substr(buf, RSTART, RLENGTH); sub(/^[^"]*"baseline_version"[^"]*"/, "", s); sub(/"$/, "", s)
        print "baseline\t" s
      }
      rest = buf
      if (match(rest, /"restart_services"[ \t]*:[ \t]*\[[^]]*\]/)) {
        s = substr(rest, RSTART, RLENGTH)
        while (match(s, /"[^"]*"/)) {
          t = substr(s, RSTART + 1, RLENGTH - 2); s = substr(s, RSTART + RLENGTH)
          if (t != "restart_services") print "service\t" t
        }
      }
      rest = buf
      while (match(rest, /"path"[ \t]*:[ \t]*"[^"]*"/)) {
        s = substr(rest, RSTART, RLENGTH); sub(/^[^"]*"path"[^"]*"/, "", s); sub(/"$/, "", s)
        rest = substr(rest, RSTART + RLENGTH)
        md5 = ""; size = 0
        if (match(rest, /"md5"[ \t]*:[ \t]*"[^"]*"/)) {
          m = substr(rest, RSTART, RLENGTH); sub(/^[^"]*"md5"[^"]*"/, "", m); sub(/"$/, "", m); md5 = m
        }
        if (match(rest, /"size"[ \t]*:[ \t]*[0-9]+/)) {
          z = substr(rest, RSTART, RLENGTH); sub(/[^0-9]*$/, "", z); sub(/^[^0-9]*/, "", z); size = z
        }
        print "file\t" s "\t" md5 "\t" size
      }
    }' "$1" 2>/dev/null
}

# --- mount layer --------------------------------------------------------
_hu_unmount_all() {
  _hu_paths
  [ -f "$HU_MOUNTED_LIST" ] || return 0
  # reverse order
  sed -n '1!G;h;$p' "$HU_MOUNTED_LIST" 2>/dev/null | while IFS= read -r _hu_rel; do
    [ -n "$_hu_rel" ] || continue
    _hu_dst="$HU_ROOT/$_hu_rel"
    if [ "${HU_MOCK:-0}" = "1" ]; then
      _hu_pris="$HU_DATA/mock_pristine/$_hu_rel"
      if [ -f "$_hu_pris.hu_absent" ]; then
        rm -f "$_hu_dst" 2>/dev/null
      elif [ -f "$_hu_pris" ]; then
        mkdir -p "$(dirname "$_hu_dst")" 2>/dev/null
        cp -a "$_hu_pris" "$_hu_dst" 2>/dev/null
      fi
    else
      umount "$_hu_dst" 2>/dev/null || umount -l "$_hu_dst" 2>/dev/null
    fi
  done
  : > "$HU_MOUNTED_LIST" 2>/dev/null
  return 0
}
hu_unmount_all() { _hu_lock || return 1; _hu_unmount_all; _hu_unlock; }

# _hu_mount_overlay: bind every overlay file over $HU_ROOT/<relpath>.
# Returns non-zero if any file could not be mounted.
_hu_mount_overlay() {
  _hu_paths
  _hu_unmount_all
  mkdir -p "$HU_OVERLAY" 2>/dev/null
  : > "$HU_MOUNTED_LIST.tmp.$$" 2>/dev/null
  _hu_rc=0
  _hu_list=$(cd "$HU_OVERLAY" 2>/dev/null && find . -type f 2>/dev/null \
    | sed 's|^\./||' | sort)
  for _hu_rel in $_hu_list; do
    _hu_src="$HU_OVERLAY/$_hu_rel"
    _hu_dst="$HU_ROOT/$_hu_rel"
    if ! _hu_path_ok "$_hu_rel"; then
      hu_log "mount skip (path not allowed): $_hu_rel"; _hu_rc=1; continue
    fi
    mkdir -p "$(dirname "$_hu_dst")" 2>/dev/null
    _hu_existed=0; [ -e "$_hu_dst" ] && _hu_existed=1
    [ -e "$_hu_dst" ] || touch "$_hu_dst" 2>/dev/null
    if [ ! -e "$_hu_dst" ]; then
      hu_log "mount fail (no mount point, ro rootfs?): $_hu_rel"; _hu_rc=1; continue
    fi
    if [ "${HU_MOCK:-0}" = "1" ]; then
      _hu_pris="$HU_DATA/mock_pristine/$_hu_rel"
      if [ ! -f "$_hu_pris" ] && [ ! -f "$_hu_pris.hu_absent" ]; then
        mkdir -p "$(dirname "$_hu_pris")" 2>/dev/null
        if [ "$_hu_existed" = "1" ]; then
          cp -a "$_hu_dst" "$_hu_pris" 2>/dev/null
        else
          : > "$_hu_pris.hu_absent" 2>/dev/null
        fi
      fi
      cp -a "$_hu_src" "$_hu_dst" 2>/dev/null || _hu_rc=1
    else
      # Already bind-mounted (overlay file edited in place / re-apply):
      # busybox mount --bind over an existing bind fails on this kernel,
      # but the mounted content is already the overlay file: success.
      if grep -q " $_hu_dst " /proc/mounts 2>/dev/null; then
        :
      else
        mount --bind "$_hu_src" "$_hu_dst" 2>/dev/null \
          || mount -o bind "$_hu_src" "$_hu_dst" 2>/dev/null \
          || { hu_log "bind mount failed: $_hu_rel"; _hu_rc=1; continue; }
      fi
    fi
    printf '%s\n' "$_hu_rel" >> "$HU_MOUNTED_LIST.tmp.$$"
  done
  mv -f "$HU_MOUNTED_LIST.tmp.$$" "$HU_MOUNTED_LIST" 2>/dev/null
  return $_hu_rc
}

_hu_restart_services() { # <space-separated list>; non-zero if any failed
  _hu_paths
  _hu_rc=0
  for _hu_svc in $1; do
    _hu_service_ok "$_hu_svc" || { hu_log "bad service name: $_hu_svc"; _hu_rc=1; continue; }
    if [ "${HU_MOCK:-0}" = "1" ]; then
      # mock mirrors device: unknown service is a failure, not a pass
      if [ ! -e "$HU_ROOT/etc/init.d/$_hu_svc" ]; then
        hu_log "mock restart: service not found: $_hu_svc"; _hu_rc=1; continue
      fi
      printf '%s\n' "$_hu_svc" >> "$HU_DATA/restart.log" 2>/dev/null
      hu_log "mock restart: $_hu_svc"
      continue
    fi
    if [ -x "$HU_ROOT/etc/init.d/$_hu_svc" ]; then
      hu_log "restart service: $_hu_svc"
      "$HU_ROOT/etc/init.d/$_hu_svc" restart >/dev/null 2>&1 || _hu_rc=1
    else
      # Explicit failure, never fake success: a restart that did not
      # happen means the new code is not running.
      hu_log "service not found or not executable: $_hu_svc"
      _hu_rc=1
    fi
  done
  return $_hu_rc
}

# _hu_syntax_check <overlay_dir>
_hu_syntax_check() {
  _hu_rc=0
  _hu_list=$(cd "$1" 2>/dev/null && find . -type f 2>/dev/null | sed 's|^\./||')
  for _hu_rel in $_hu_list; do
    case "$_hu_rel" in
      *.sh|*/cgi-bin/*|etc/init.d/*|usr/bin/*)
        # usr/bin may hold a real binary (e.g. clouddecode): only
        # syntax-check files that are actually shell scripts.
        case "$_hu_rel" in
          usr/bin/*)
            [ "$(head -c 2 "$1/$_hu_rel" 2>/dev/null)" = "#!" ] || continue ;;
        esac
        if ! "${HU_SH:-sh}" -n "$1/$_hu_rel" 2>/dev/null; then
          hu_log "syntax check FAILED: $_hu_rel"; _hu_rc=1
        fi
        ;;
    esac
  done
  return $_hu_rc
}

# _hu_health <overlay_dir> <services>: syntax + WebUI ping when relevant
_hu_health() {
  if [ "${HU_MOCK_HEALTH_FAIL:-0}" = "1" ]; then
    hu_log "health: forced fail (HU_MOCK_HEALTH_FAIL)"; return 1
  fi
  _hu_syntax_check "$1" || return 1
  _hu_need_ping=0
  case " $2 " in *" webui "*) _hu_need_ping=1 ;; esac
  if [ "$_hu_need_ping" = "0" ] && [ -d "$1/usr/share/webui" -o -d "$1/usr/libexec/webui" ]; then
    _hu_need_ping=1
  fi
  [ "$_hu_need_ping" = "1" ] || return 0
  _hu_url="${HU_HEALTH_URL:-}"
  if [ -z "$_hu_url" ]; then
    if [ "${HU_MOCK:-0}" = "1" ]; then
      hu_log "health: mock, WebUI ping skipped (no HU_HEALTH_URL)"; return 0
    fi
    _hu_url="http://127.0.0.1/"
  fi
  _hu_try=0
  _hu_max="${HU_HEALTH_RETRIES:-5}"
  while [ "$_hu_try" -lt "$_hu_max" ]; do
    _hu_body=""
    if command -v wget >/dev/null 2>&1; then
      _hu_body=$(wget -q -T 3 -O - "$_hu_url" 2>/dev/null | head -c 4096)
    fi
    if [ -z "$_hu_body" ] && command -v curl >/dev/null 2>&1; then
      _hu_body=$(curl -s -m 3 "$_hu_url" 2>/dev/null | head -c 4096)
    fi
    if [ -n "$_hu_body" ]; then
      hu_log "health: WebUI ping ok ($_hu_url)"; return 0
    fi
    _hu_try=$((_hu_try + 1))
    [ "$_hu_try" -lt "$_hu_max" ] && sleep "${HU_HEALTH_INTERVAL:-2}"
  done
  hu_log "health: WebUI ping FAILED ($_hu_url)"
  return 1
}

# --- backup / restore ---------------------------------------------------
# _hu_snapshot_current <dest>: full snapshot of current overlay state
_hu_snapshot_current() {
  _hu_paths
  rm -rf "$1" 2>/dev/null
  mkdir -p "$1/overlay" 2>/dev/null || return 1
  [ -d "$HU_OVERLAY" ] && cp -a "$HU_OVERLAY/." "$1/overlay/" 2>/dev/null
  printf '%s\n' "$(hu_version)" > "$1/version" 2>/dev/null
  [ -f "$HU_MANIFEST_FILE" ] && cp -a "$HU_MANIFEST_FILE" "$1/manifest.json" 2>/dev/null
  sync 2>/dev/null
  return 0
}

# _hu_promote_snapshot <src>: atomically make a snapshot the backup
_hu_promote_snapshot() {
  _hu_paths
  rm -rf "$HU_BACKUP.old" 2>/dev/null
  [ -d "$HU_BACKUP" ] && mv "$HU_BACKUP" "$HU_BACKUP.old" 2>/dev/null
  mv "$1" "$HU_BACKUP" 2>/dev/null || return 1
  rm -rf "$HU_BACKUP.old" 2>/dev/null
  sync 2>/dev/null
  return 0
}

_hu_backup_current() {
  _hu_paths
  _hu_snapshot_current "$HU_BACKUP.new" || return 1
  _hu_promote_snapshot "$HU_BACKUP.new"
}

# _hu_install_overlay <src_overlay_dir> <version> <manifest_or_empty> [merge]
# Atomic switch: build overlay.new beside overlay, rename-swap.
# With merge=1 the new overlay starts as a copy of the current one
# and <src> files are laid over it (incremental package semantics).
_hu_install_overlay() {
  _hu_paths
  rm -rf "$HU_OVERLAY.new" 2>/dev/null
  mkdir -p "$HU_OVERLAY.new" 2>/dev/null || return 1
  if [ "${4:-}" = "merge" ] && [ -d "$HU_OVERLAY" ]; then
    cp -a "$HU_OVERLAY/." "$HU_OVERLAY.new/" 2>/dev/null
  fi
  [ -d "$1" ] && cp -a "$1/." "$HU_OVERLAY.new/" 2>/dev/null
  _hu_unmount_all
  rm -rf "$HU_OVERLAY.old" 2>/dev/null
  [ -d "$HU_OVERLAY" ] && mv "$HU_OVERLAY" "$HU_OVERLAY.old" 2>/dev/null
  mv "$HU_OVERLAY.new" "$HU_OVERLAY" 2>/dev/null || return 1
  rm -rf "$HU_OVERLAY.old" 2>/dev/null
  printf '%s\n' "$2" > "$HU_VERSION_FILE.tmp.$$" 2>/dev/null \
    && mv -f "$HU_VERSION_FILE.tmp.$$" "$HU_VERSION_FILE" 2>/dev/null
  if [ -n "$3" ] && [ -f "$3" ]; then
    cp -a "$3" "$HU_MANIFEST_FILE.tmp.$$" 2>/dev/null \
      && mv -f "$HU_MANIFEST_FILE.tmp.$$" "$HU_MANIFEST_FILE" 2>/dev/null
  else
    rm -f "$HU_MANIFEST_FILE" 2>/dev/null
  fi
  sync 2>/dev/null
  return 0
}

_hu_manifest_services() { # <manifest_file> -> space-separated services
  [ -f "$1" ] || return 0
  _hu_parse_manifest "$1" | awk -F '\t' '$1=="service"{printf "%s ", $2}'
}

# --- package verification ------------------------------------------------
# _hu_verify_package <pkg> <staging_dir>
# On success sets HU_PKG_VERSION / HU_PKG_SERVICES and leaves the
# unpacked tree in <staging_dir> (manifest.json + files/). Any failure
# (traversal, symlink, extra/missing file, MD5 mismatch, oversize,
# min_base, downgrade) returns non-zero with nothing installed.
_hu_verify_package() {
  _hu_paths
  _hu_pkg="$1"; _hu_stage="$2"
  [ -f "$_hu_pkg" ] || { hu_log "package not found: $_hu_pkg"; return 1; }
  rm -rf "$_hu_stage" 2>/dev/null
  mkdir -p "$_hu_stage" 2>/dev/null || return 1

  # 1) entry list: only manifest.json and files/<allowed relpath>,
  #    regular files/dirs only (no symlink/hardlink/device entries).
  _hu_entries=$(tar -tzf "$_hu_pkg" 2>/dev/null) \
    || { hu_log "not a readable tar.gz: $_hu_pkg"; return 1; }
  _hu_types=$(tar -tvzf "$_hu_pkg" 2>/dev/null | cut -c1)
  for _hu_t in $_hu_types; do
    case "$_hu_t" in -|d) ;; *) hu_log "forbidden tar entry type: $_hu_t"; return 1 ;; esac
  done
  _hu_seen_manifest=0
  for _hu_e in $_hu_entries; do
    case "$_hu_e" in
      manifest.json) _hu_seen_manifest=1 ;;
      files|files/) ;;
      files/*)
        _hu_rel="${_hu_e#files/}"; _hu_rel="${_hu_rel%/}"
        [ -n "$_hu_rel" ] || continue
        # directory entries above a whitelisted file are fine
        case "$_hu_e" in
          */) case "$_hu_rel/" in
                usr/|usr/libexec/|usr/share/|etc/|usr/libexec/webui/|usr/share/webui/|usr/share/ir/|etc/init.d/|usr/bin/|lib/|lib/modules/|lib/modules/4.9.61/) continue ;;
              esac ;;
        esac
        _hu_path_ok "$_hu_rel" \
          || { hu_log "forbidden path in package: $_hu_e"; return 1; }
        ;;
      *) hu_log "unexpected entry in package: $_hu_e"; return 1 ;;
    esac
  done
  [ "$_hu_seen_manifest" = "1" ] || { hu_log "manifest.json missing"; return 1; }

  # 2) space precheck: unpacked (manifest sizes, checked below) is
  #    bounded by HU_MAX_UNPACKED_KB; require room for staging +
  #    backup copy of current overlay + 1MB margin before unpacking.
  _hu_pkg_kb=$(( ($(wc -c < "$_hu_pkg" 2>/dev/null | tr -d ' ') + 1023) / 1024 ))
  # realistic transient peak: staging unpacked (~pkg*4 for text) +
  # pending snapshot + overlay.new merge copy (2x overlay) is bounded
  # by staging + overlay + 256KB margin in practice because snapshot
  # promotion replaces the old backup; keep margin, not 1MB.
  _hu_need_kb=$(( _hu_pkg_kb * 4 + $(_hu_dir_kb "$HU_OVERLAY") + 256 ))
  _hu_free=$(_hu_free_kb)
  if [ "$_hu_free" -gt 0 ] && [ "$_hu_free" -lt "$_hu_need_kb" ]; then
    hu_log "insufficient space: free ${_hu_free}KB need ${_hu_need_kb}KB"
    return 1
  fi

  # 3) unpack (entry list already proven traversal/symlink free)
  tar -xzf "$_hu_pkg" -C "$_hu_stage" 2>/dev/null \
    || { hu_log "unpack failed"; return 1; }
  if [ -n "$(find "$_hu_stage" ! -type f ! -type d 2>/dev/null | head -1)" ]; then
    hu_log "non-regular file in package"; return 1
  fi
  [ -f "$_hu_stage/manifest.json" ] && [ -d "$_hu_stage/files" ] \
    || { hu_log "package layout invalid (manifest.json + files/)"; return 1; }

  # 4) manifest semantics
  _hu_parsed=$(_hu_parse_manifest "$_hu_stage/manifest.json")
  HU_PKG_VERSION=$(printf '%s\n' "$_hu_parsed" | awk -F '\t' '$1=="version"{print $2; exit}')
  _hu_min_base=$(printf '%s\n' "$_hu_parsed" | awk -F '\t' '$1=="min_base"{print $2; exit}')
  HU_PKG_SERVICES=$(printf '%s\n' "$_hu_parsed" | awk -F '\t' '$1=="service"{printf "%s ", $2}')
  _hu_version_ok "$HU_PKG_VERSION" \
    || { hu_log "bad/missing version in manifest"; return 1; }
  if [ -n "$_hu_min_base" ]; then
    _hu_version_ok "$_hu_min_base" || { hu_log "bad min_base_version"; return 1; }
    if [ "$(_hu_ver_cmp "$(hu_base_version)" "$_hu_min_base")" = "-1" ]; then
      hu_log "base $(hu_base_version) < min_base_version $_hu_min_base"
      return 1
    fi
  fi
  for _hu_svc in $HU_PKG_SERVICES; do
    _hu_service_ok "$_hu_svc" || { hu_log "bad restart service: $_hu_svc"; return 1; }
  done
  # Superset gate: a package built on baseline X may only apply on a
  # device already at >= X (effective version = max(firmware base,
  # current hot-update)). Applying e.g. 6.7.4 (baseline 6.7.3) on a
  # fresh 6.7 would silently skip the 6.7.2/6.7.3 file fixes, since
  # packages merge into the overlay and cannot add what they lack.
  # Packages without baseline_version (pre-6.6.17) are allowed for
  # compatibility but logged.
  _hu_baseline=$(printf '%s\n' "$_hu_parsed" | awk -F '\t' '$1=="baseline"{print $2; exit}')
  if [ -n "$_hu_baseline" ]; then
    _hu_version_ok "$_hu_baseline" || { hu_log "bad baseline_version"; return 1; }
    _hu_eff=$(hu_base_version); _hu_curv=$(hu_version)
    if [ "$_hu_curv" != "none" ] && [ "$(_hu_ver_cmp "$_hu_curv" "$_hu_eff")" = "1" ]; then
      _hu_eff="$_hu_curv"
    fi
    if [ "$(_hu_ver_cmp "$_hu_eff" "$_hu_baseline")" = "-1" ] \
       && [ "${HU_ALLOW_SKIP:-0}" != "1" ]; then
      hu_log "refusing skip-version apply: device at $_hu_eff, package $HU_PKG_VERSION requires baseline $_hu_baseline (apply intermediate packages first, or HU_ALLOW_SKIP=1)"
      return 1
    fi
  else
    hu_log "warning: package has no baseline_version (pre-superset format); skip-version cannot be checked"
  fi
  _hu_cur=$(hu_version)
  if [ "$(_hu_ver_cmp "$HU_PKG_VERSION" "$_hu_cur")" = "-1" ] \
     && [ "${HU_ALLOW_DOWNGRADE:-0}" != "1" ]; then
    hu_log "refusing downgrade $_hu_cur -> $HU_PKG_VERSION (HU_ALLOW_DOWNGRADE=1 to force)"
    return 1
  fi
  # A package at or below the firmware base is already baked into the
  # image; applying it would shadow baked fixes with an older overlay
  # (7.0 hot-update on v7.0 firmware, audit D 2026-12-25). Refuse.
  if [ "$(_hu_ver_cmp "$HU_PKG_VERSION" "$(hu_base_version)")" != "1" ] \
     && [ "${HU_ALLOW_DOWNGRADE:-0}" != "1" ]; then
    hu_log "refusing package $HU_PKG_VERSION <= firmware base $(hu_base_version) (already baked in; HU_ALLOW_DOWNGRADE=1 to force)"
    return 1
  fi

  # 5) every manifest file: path ok, exists, size, MD5; no duplicates;
  #    and no payload file missing from the manifest (full coverage).
  _hu_files_tsv=$(printf '%s\n' "$_hu_parsed" | awk -F '\t' '$1=="file"')
  _hu_count=$(printf '%s\n' "$_hu_files_tsv" | grep -c .)
  [ "$_hu_count" -ge 1 ] || { hu_log "manifest lists no files"; return 1; }
  [ "$_hu_count" -le "$HU_MAX_FILES" ] \
    || { hu_log "too many files: $_hu_count > $HU_MAX_FILES"; return 1; }
  _hu_total_kb=0
  _hu_seen=""
  _hu_old_ifs="$IFS"; IFS='
'
  for _hu_line in $_hu_files_tsv; do
    IFS="$_hu_old_ifs"
    _hu_rel=$(printf '%s' "$_hu_line" | cut -f2)
    _hu_md5=$(printf '%s' "$_hu_line" | cut -f3)
    _hu_size=$(printf '%s' "$_hu_line" | cut -f4)
    case " $_hu_seen " in *" $_hu_rel "*) hu_log "duplicate file: $_hu_rel"; return 1 ;; esac
    _hu_seen="$_hu_seen $_hu_rel"
    _hu_path_ok "$_hu_rel" || { hu_log "forbidden manifest path: $_hu_rel"; return 1; }
    [ -f "$_hu_stage/files/$_hu_rel" ] \
      || { hu_log "manifest file missing in package: $_hu_rel"; return 1; }
    case "$_hu_md5" in *[!0-9a-fA-F]*|'') hu_log "bad md5 for $_hu_rel"; return 1 ;; esac
    [ "${#_hu_md5}" = "32" ] || { hu_log "bad md5 length for $_hu_rel"; return 1; }
    _hu_actual=$(_hu_md5 "$_hu_stage/files/$_hu_rel")
    _hu_expect=$(printf '%s' "$_hu_md5" | tr 'A-F' 'a-f')
    [ "$_hu_actual" = "$_hu_expect" ] \
      || { hu_log "MD5 mismatch: $_hu_rel"; return 1; }
    _hu_actual_size=$(wc -c < "$_hu_stage/files/$_hu_rel" | tr -d ' ')
    case "$_hu_size" in ''|*[!0-9]*) _hu_size="$_hu_actual_size" ;; esac
    if [ "$_hu_size" != "$_hu_actual_size" ]; then
      hu_log "size mismatch: $_hu_rel manifest=$_hu_size actual=$_hu_actual_size"; return 1
    fi
    _hu_total_kb=$(( _hu_total_kb + (_hu_size + 1023) / 1024 ))
    IFS='
'
  done
  IFS="$_hu_old_ifs"
  [ "$_hu_total_kb" -le "$HU_MAX_UNPACKED_KB" ] \
    || { hu_log "unpacked too large: ${_hu_total_kb}KB > ${HU_MAX_UNPACKED_KB}KB"; return 1; }
  # Exec bits are part of correctness: an etc/init.d/* overlay without
  # +x is silently skipped by restart (6.7.1 bluetooth incident).
  # Normalise here so a package built with wrong modes still works.
  for _hu_rel in $_hu_seen; do
    case "$_hu_rel" in
      *.sh|*/cgi-bin/*|etc/init.d/*|usr/bin/*)
        chmod 755 "$_hu_stage/files/$_hu_rel" 2>/dev/null ;;
    esac
  done
  _hu_payload=$(cd "$_hu_stage/files" 2>/dev/null && find . -type f | sed 's|^\./||')
  for _hu_rel in $_hu_payload; do
    case " $_hu_seen " in
      *" $_hu_rel "*) ;;
      *) hu_log "payload file not in manifest: $_hu_rel"; return 1 ;;
    esac
  done
  hu_log "package verified: version=$HU_PKG_VERSION files=$_hu_count services=[$HU_PKG_SERVICES]"
  return 0
}

# --- apply / rollback core (lock held by caller wrappers) ----------------
_hu_apply_inner() {
  _hu_paths; _hu_ensure_dirs
  _hu_pkg="$1"
  _hu_stage="$HU_DATA/staging.$$"
  _hu_set_result applying "$(hu_version)" "verifying $_hu_pkg"
  if ! _hu_verify_package "$_hu_pkg" "$_hu_stage"; then
    rm -rf "$_hu_stage" 2>/dev/null
    _hu_set_result failed "$(hu_version)" "package verification failed"
    return 1
  fi
  _hu_new_ver="$HU_PKG_VERSION"; _hu_svcs="$HU_PKG_SERVICES"
  hu_log "applying hot-update $_hu_new_ver (current $(hu_version))"
  # snapshot pre-apply state aside; it becomes the backup only after
  # the new version passes health check, so a failed apply leaves
  # the previous known-good backup (manual rollback point) intact.
  _hu_pending="$HU_DATA/pending_backup.$$"
  if ! _hu_snapshot_current "$_hu_pending"; then
    rm -rf "$_hu_stage" "$_hu_pending" 2>/dev/null
    _hu_set_result failed "$(hu_version)" "backup failed"
    return 1
  fi
  if ! _hu_install_overlay "$_hu_stage/files" "$_hu_new_ver" "$_hu_stage/manifest.json" merge; then
    rm -rf "$_hu_stage" "$_hu_pending" 2>/dev/null
    _hu_set_result failed "$(hu_version)" "overlay switch failed"
    return 1
  fi
  rm -rf "$_hu_stage" 2>/dev/null
  _hu_ok=1
  _hu_mount_overlay || _hu_ok=0
  if [ "$_hu_ok" = "1" ]; then
    _hu_restart_services "$_hu_svcs" || _hu_ok=0
  fi
  if [ "$_hu_ok" = "1" ]; then
    _hu_health "$HU_OVERLAY" "$_hu_svcs" || _hu_ok=0
  fi
  if [ "$_hu_ok" = "1" ]; then
    _hu_promote_snapshot "$_hu_pending"
    _hu_set_result ok "$_hu_new_ver" "applied"
    hu_log "hot-update $_hu_new_ver applied OK"
    return 0
  fi
  # health/mount/restart failed: automatic rollback to pre-apply state
  _hu_bak_ver=$(head -1 "$_hu_pending/version" 2>/dev/null | tr -d '\r\n ')
  [ -n "$_hu_bak_ver" ] || _hu_bak_ver=none
  hu_log "apply of $_hu_new_ver FAILED, auto-rolling back to $_hu_bak_ver"
  _hu_bak_manifest=""
  [ -f "$_hu_pending/manifest.json" ] && _hu_bak_manifest="$_hu_pending/manifest.json"
  _hu_install_overlay "$_hu_pending/overlay" "$_hu_bak_ver" "$_hu_bak_manifest"
  _hu_mount_overlay
  _hu_restart_services "$_hu_svcs"
  rm -rf "$_hu_pending" 2>/dev/null
  _hu_set_result rolled_back "$_hu_bak_ver" "apply $_hu_new_ver failed health/mount/restart; restored $_hu_bak_ver"
  return 1
}

_hu_rollback_inner() {
  _hu_paths; _hu_ensure_dirs
  if [ ! -d "$HU_BACKUP/overlay" ]; then
    hu_log "no backup to roll back to"
    _hu_set_result failed "$(hu_version)" "无可回滚的上一版（no backup）"
    return 1
  fi
  _hu_from=$(hu_version); _hu_to=$(_hu_backup_version)
  _hu_svcs=$(_hu_manifest_services "$HU_MANIFEST_FILE")
  _hu_svcs_to=$(_hu_manifest_services "$HU_BACKUP/manifest.json")
  for _hu_s in $_hu_svcs_to; do
    case " $_hu_svcs " in *" $_hu_s "*) ;; *) _hu_svcs="$_hu_svcs $_hu_s" ;; esac
  done
  _hu_set_result applying "$_hu_from" "rolling back to $_hu_to"
  hu_log "manual rollback $_hu_from -> $_hu_to"
  # swap current <-> backup (rollback again = redo), via install copies
  _hu_tmp="$HU_DATA/rollback_swap.$$"
  rm -rf "$_hu_tmp" 2>/dev/null; mkdir -p "$_hu_tmp/overlay" 2>/dev/null
  cp -a "$HU_OVERLAY/." "$_hu_tmp/overlay/" 2>/dev/null
  printf '%s\n' "$_hu_from" > "$_hu_tmp/version"
  [ -f "$HU_MANIFEST_FILE" ] && cp -a "$HU_MANIFEST_FILE" "$_hu_tmp/manifest.json" 2>/dev/null
  _hu_bak_manifest=""
  [ -f "$HU_BACKUP/manifest.json" ] && _hu_bak_manifest="$HU_BACKUP/manifest.json"
  _hu_install_overlay "$HU_BACKUP/overlay" "$_hu_to" "$_hu_bak_manifest" || return 1
  # backup becomes the state we just left
  rm -rf "$HU_BACKUP.new" 2>/dev/null; mkdir -p "$HU_BACKUP.new" 2>/dev/null
  mv "$_hu_tmp/overlay" "$HU_BACKUP.new/overlay" 2>/dev/null
  mv "$_hu_tmp/version" "$HU_BACKUP.new/version" 2>/dev/null
  [ -f "$_hu_tmp/manifest.json" ] && mv "$_hu_tmp/manifest.json" "$HU_BACKUP.new/manifest.json" 2>/dev/null
  rm -rf "$_hu_tmp" "$HU_BACKUP.old" 2>/dev/null
  mv "$HU_BACKUP" "$HU_BACKUP.old" 2>/dev/null
  mv "$HU_BACKUP.new" "$HU_BACKUP" 2>/dev/null
  rm -rf "$HU_BACKUP.old" 2>/dev/null
  sync 2>/dev/null
  _hu_ok=1
  _hu_mount_overlay || _hu_ok=0
  [ "$_hu_ok" = "1" ] && { _hu_restart_services "$_hu_svcs" || _hu_ok=0; }
  [ "$_hu_ok" = "1" ] && { _hu_health "$HU_OVERLAY" "$_hu_svcs" || _hu_ok=0; }
  if [ "$_hu_ok" = "1" ]; then
    _hu_set_result ok "$_hu_to" "rolled back from $_hu_from"
    hu_log "rollback to $_hu_to OK"
    return 0
  fi
  hu_log "rollback target $_hu_to unhealthy; restoring $_hu_from"
  _hu_cur_manifest=""
  [ -f "$HU_BACKUP/manifest.json" ] && _hu_cur_manifest="$HU_BACKUP/manifest.json"
  _hu_install_overlay "$HU_BACKUP/overlay" "$_hu_from" "$_hu_cur_manifest"
  _hu_mount_overlay
  _hu_restart_services "$_hu_svcs"
  _hu_set_result failed "$_hu_from" "rollback to $_hu_to failed health; kept $_hu_from"
  return 1
}

# Re-exec from a /tmp copy so replacing this very file mid-apply is safe.
_hu_reexec() { # <command> [args...]
  _hu_paths
  if [ "${HU_REEXEC:-0}" = "1" ] || [ ! -f "$HU_LIB_PATH" ]; then
    return 2
  fi
  _hu_copy="${HU_TMPDIR:-/tmp}/hotupdate_lib.$$.sh"
  cp -a "$HU_LIB_PATH" "$_hu_copy" 2>/dev/null || return 2
  HU_REEXEC=1 sh "$_hu_copy" "$@"
  _hu_rc=$?
  rm -f "$_hu_copy" 2>/dev/null
  return $_hu_rc
}

hu_apply() {
  _hu_reexec apply "$@"; _hu_rc=$?
  [ "$_hu_rc" != "2" ] && return $_hu_rc
  _hu_lock || return 1
  _hu_apply_inner "$@"; _hu_rc=$?
  _hu_unlock
  return $_hu_rc
}

hu_rollback() {
  _hu_reexec rollback "$@"; _hu_rc=$?
  [ "$_hu_rc" != "2" ] && return $_hu_rc
  _hu_lock || return 1
  _hu_rollback_inner "$@"; _hu_rc=$?
  _hu_unlock
  return $_hu_rc
}

_hu_detached() { # <command> [args...]
  _hu_paths; _hu_ensure_dirs
  _hu_set_result applying "$(hu_version)" "detached $1 started"
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$HU_LIB_PATH" "$@" >> "$HU_LOG_FILE" 2>&1 < /dev/null &
  elif command -v nohup >/dev/null 2>&1; then
    nohup sh "$HU_LIB_PATH" "$@" >> "$HU_LOG_FILE" 2>&1 < /dev/null &
  else
    sh "$HU_LIB_PATH" "$@" >> "$HU_LOG_FILE" 2>&1 < /dev/null &
  fi
  hu_log "detached $1 started (pid $!)"
  return 0
}
hu_apply_detached()    { _hu_detached apply "$@"; }
hu_rollback_detached() { _hu_detached rollback; }
hu_update_now_detached() { _hu_detached update-now; }

# --- boot -----------------------------------------------------------------
hu_boot_apply() {
  _hu_paths; _hu_ensure_dirs
  rm -f "$HU_MOUNTED_LIST" 2>/dev/null   # stale from previous boot
  # v6.7: an overlay at or older than the firmware base is baked
  # into this image (6.6.1-6.6.19 -> 6.7); mounting it would shadow
  # the baked files (stale PAGE_VER/music_lib) and page_version
  # would keep reporting the old hot-update version. Retire it
  # (kept under overlay.retired-<ver> for rescue, never mounted);
  # hot-updates >= base (6.7.1+) mount as before.
  _hu_cur=$(hu_version); _hu_base=$(hu_base_version)
  # v7.3 /data slimming: a baked-in overlay is deleted, not kept as
  # overlay.retired-* (that freed nothing; /data is only 13.4MB).
  # Only hot-update state is removed: overlay+backup+retired+old
  # incoming packages. User config under /data/webui, /data/etc,
  # wifi/bt/frp etc. is never touched here. The one exception is a
  # duplicate /data squeezelite binary once the firmware ships it
  # builtin (config in features3 is kept).
  if [ -x "${HU_ROOT:-}/usr/bin/squeezelite" ] && [ -f "$HU_DATA/../webui/services/bin/squeezelite" ]; then
    if ! pidof squeezelite >/dev/null 2>&1; then
      rm -f "$HU_DATA/../webui/services/bin/squeezelite" 2>/dev/null
      hu_log "boot: removed duplicate /data squeezelite (builtin in base $_hu_base)"
    fi
  fi
  if [ "$_hu_cur" != "none" ] && [ "$(_hu_ver_cmp "$_hu_cur" "$_hu_base")" != "1" ]; then
    hu_log "boot: hot-update $_hu_cur <= base $_hu_base; deleting baked-in overlay+backup"
    rm -rf "$HU_OVERLAY" "$HU_BACKUP" "$HU_OVERLAY".retired-* 2>/dev/null
    rm -f "$HU_VERSION_FILE" "$HU_MANIFEST_FILE" \
      "$HU_VERSION_FILE".retired-* "$HU_MANIFEST_FILE".retired-* \
      "$HU_DATA"/incoming/*.tar.gz "$HU_DATA"/incoming/*.tar.gz.gz 2>/dev/null
    mkdir -p "$HU_OVERLAY" "$HU_DATA/incoming" 2>/dev/null
    _hu_set_result ok "none" "retired overlay $_hu_cur baked into base $_hu_base (overlay+backup deleted)"
    return 0
  fi
  if [ "$_hu_cur" = "none" ]; then
    # Stock boot after a retire (or fresh flash): drop any leftover
    # backup/retired copies so they cannot regrow /data silently.
    _hu_bak=$(_hu_backup_version)
    if [ "$_hu_bak" != "none" ] && [ "$(_hu_ver_cmp "$_hu_bak" "$_hu_base")" != "1" ]; then
      rm -rf "$HU_BACKUP" "$HU_OVERLAY".retired-* 2>/dev/null
      rm -f "$HU_VERSION_FILE".retired-* "$HU_MANIFEST_FILE".retired-* 2>/dev/null
      hu_log "boot: deleted leftover backup $_hu_bak baked into base $_hu_base"
    fi
  fi
  _hu_n=$(find "$HU_OVERLAY" -type f 2>/dev/null | grep -c .)
  if [ "$_hu_n" = "0" ]; then
    hu_log "boot: no hot-update overlay (stock $(hu_base_version))"
    return 0
  fi
  if [ "$(_hu_result_get state)" = "applying" ]; then
    hu_log "boot: previous apply interrupted; overlay is whole (atomic switch), syntax-gating"
  fi
  if ! _hu_syntax_check "$HU_OVERLAY"; then
    hu_log "boot: overlay syntax check FAILED; NOT mounting, stock files run. SSH in and rollback."
    _hu_set_result failed "$(hu_version)" "boot syntax check failed; overlay not mounted"
    return 1
  fi
  if _hu_mount_overlay; then
    hu_log "boot: hot-update $(hu_version) mounted ($_hu_n files)"
    return 0
  fi
  hu_log "boot: some overlay files failed to mount (see log)"
  return 1
}

# --- check / download -------------------------------------------------------
_hu_fetch_once() { # <url> <dest>
  case "$1" in
    file://*) cp -a "${1#file://}" "$2" 2>/dev/null ;;
    http://*|https://*)
      _hu_tok=$(hu_config_get GITHUB_TOKEN "")
      case "$1" in *github.com*|*githubusercontent.com*) ;; *) _hu_tok="" ;; esac
      if command -v curl >/dev/null 2>&1; then
        # curl first: raw.githubusercontent via wget stalls >30s on device
        if [ -n "$_hu_tok" ]; then
        # private repo: token via curl config file (not argv/ps), 600
        _hu_cfg="$HU_DATA/.curlrc.$$"
        ( umask 077; printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/octet-stream"\n' "$_hu_tok" > "$_hu_cfg" ) 2>/dev/null
        curl -sL -K "$_hu_cfg" --proto =https --proto-redir =https --connect-timeout 10 -m 60 -o "$2.tmp.$$" "$1" 2>/dev/null
        _hu_rc=$?; rm -f "$_hu_cfg" 2>/dev/null
        [ "$_hu_rc" = "0" ] && mv -f "$2.tmp.$$" "$2" 2>/dev/null
        else
          case "$1" in
            *api.github.com*/contents/*)
              curl -sL -H "Accept: application/vnd.github.raw+json" --proto =https --proto-redir =https --connect-timeout 10 -m 60 -o "$2.tmp.$$" "$1" 2>/dev/null \
                && mv -f "$2.tmp.$$" "$2" 2>/dev/null ;;
            *)
              curl -sL --proto =http,https --proto-redir =http,https --connect-timeout 10 -m 60 -o "$2.tmp.$$" "$1" 2>/dev/null \
                && mv -f "$2.tmp.$$" "$2" 2>/dev/null ;;
          esac
        fi
      elif command -v wget >/dev/null 2>&1; then
        wget -q -T 30 -O "$2.tmp.$$" "$1" 2>/dev/null \
          && mv -f "$2.tmp.$$" "$2" 2>/dev/null
      else
        return 1
      fi
      ;;
    *) hu_log "unsupported URL: $1"; return 1 ;;
  esac
}

# hu_config_set <KEY> <value>: atomic-ish config update, 600 perms
hu_config_set() {
  _hu_paths; _hu_ensure_dirs
  case "$1" in ''|*[!A-Z_]*) return 1 ;; esac
  _hu_tmp="$HU_CONFIG_FILE.tmp.$$"
  ( umask 077
    grep -v "^$1=" "$HU_CONFIG_FILE" 2>/dev/null > "$_hu_tmp"
    printf '%s=%s\n' "$1" "$2" >> "$_hu_tmp" ) 2>/dev/null \
    && chmod 600 "$_hu_tmp" 2>/dev/null && mv -f "$_hu_tmp" "$HU_CONFIG_FILE" 2>/dev/null
}

_hu_json_field() { # <file> <key>
  sed -n "s/.*\"$2\"[ \t]*:[ \t]*\"\([^\"]*\)\".*/\1/p" "$1" 2>/dev/null | head -1
}

_hu_fetch() { # <url> <dest>: retry x3; raw.githubusercontent falls back to jsDelivr mirror
  _hu_try=1
  while [ "$_hu_try" -le 3 ]; do
    _hu_fetch_once "$1" "$2" && return 0
    _hu_try=$((_hu_try + 1)); sleep 2
  done
  case "$1" in
    https://raw.githubusercontent.com/*/*/*/*)
      _hu_rest=${1#https://raw.githubusercontent.com/}
      _hu_owner=${_hu_rest%%/*}; _hu_rest=${_hu_rest#*/}
      _hu_repo=${_hu_rest%%/*}; _hu_rest=${_hu_rest#*/}
      _hu_branch=${_hu_rest%%/*}; _hu_path=${_hu_rest#*/}
      hu_log "raw fetch failed, trying jsDelivr mirror"
      _hu_fetch_once "https://cdn.jsdelivr.net/gh/$_hu_owner/$_hu_repo@$_hu_branch/$_hu_path" "$2" && return 0
      ;;
    https://github.com/*/releases/download/*)
      hu_log "release download failed, trying gh-proxy mirror"
      _hu_fetch_once "https://gh-proxy.org/$1" "$2" && return 0
      ;;
  esac
  return 1
}

# hu_check_update [check_url] -> JSON; sets HU_LATEST_* for callers in-process
hu_check_update() {
  _hu_paths; _hu_ensure_dirs
  _hu_url="${1:-$(hu_config_get CHECK_URL "$HU_DEFAULT_CHECK_URL")}"
  _hu_cur=$(hu_version)
  if [ -z "$_hu_url" ]; then
    printf '{"ok":false,"error":"未配置更新检查地址（在 /data/hotupdate/config 设置 CHECK_URL）","current":"%s","base_version":"%s"}\n' \
      "$(_hu_jesc "$_hu_cur")" "$(_hu_jesc "$(hu_base_version)")"
    return 1
  fi
  _hu_tmp="$HU_DATA/check.$$.json"
  if ! _hu_fetch "$_hu_url" "$_hu_tmp"; then
    rm -f "$_hu_tmp" 2>/dev/null
    printf '{"ok":false,"error":"fetch failed","current":"%s"}\n' "$(_hu_jesc "$_hu_cur")"
    return 1
  fi
  HU_LATEST_VERSION=$(_hu_json_field "$_hu_tmp" version)
  HU_LATEST_URL=$(_hu_json_field "$_hu_tmp" url)
  [ -n "$HU_LATEST_URL" ] || HU_LATEST_URL=$(_hu_json_field "$_hu_tmp" package_url)
  HU_LATEST_MD5=$(_hu_json_field "$_hu_tmp" md5)
  rm -f "$_hu_tmp" 2>/dev/null
  if ! _hu_version_ok "$HU_LATEST_VERSION"; then
    printf '{"ok":false,"error":"bad latest.json","current":"%s"}\n' "$(_hu_jesc "$_hu_cur")"
    return 1
  fi
  _hu_avail=false
  [ "$(_hu_ver_cmp "$HU_LATEST_VERSION" "$_hu_cur")" = "1" ] && _hu_avail=true
  printf '{"ok":true,"current":"%s","base_version":"%s","latest":"%s","update_available":%s,"url":"%s","md5":"%s"}\n' \
    "$(_hu_jesc "$_hu_cur")" "$(_hu_jesc "$(hu_base_version)")" \
    "$(_hu_jesc "$HU_LATEST_VERSION")" "$_hu_avail" \
    "$(_hu_jesc "$HU_LATEST_URL")" "$(_hu_jesc "$HU_LATEST_MD5")"
  return 0
}

# hu_download_update [url] [expected_md5] -> prints downloaded package path
hu_download_update() {
  _hu_paths; _hu_ensure_dirs
  _hu_url="${1:-$(hu_config_get UPDATE_URL "")}"
  _hu_expect="${2:-}"
  if [ -z "$_hu_url" ]; then
    # fall back to CHECK_URL discovery
    hu_check_update >/dev/null 2>&1
    _hu_url="${HU_LATEST_URL:-}"; _hu_expect="${_hu_expect:-${HU_LATEST_MD5:-}}"
  fi
  [ -n "$_hu_url" ] || { hu_log "no update URL configured"; return 1; }
  _hu_name="hotupdate-${HU_LATEST_VERSION:-download}.tar.gz"
  _hu_dest="$HU_DATA/incoming/$_hu_name"
  hu_log "downloading $_hu_url"
  _hu_fetch "$_hu_url" "$_hu_dest" || { hu_log "download failed"; return 1; }
  if [ -n "$_hu_expect" ]; then
    _hu_actual=$(_hu_md5 "$_hu_dest")
    if [ "$_hu_actual" != "$(printf '%s' "$_hu_expect" | tr 'A-F' 'a-f')" ]; then
      hu_log "downloaded package MD5 mismatch; deleting"
      rm -f "$_hu_dest" 2>/dev/null
      return 1
    fi
  fi
  printf '%s\n' "$_hu_dest"
  return 0
}

_hu_update_now() {
  _hu_paths
  hu_check_update > "$HU_DATA/check_out.$$.json" 2>/dev/null; _hu_rc=$?
  _hu_json=$(cat "$HU_DATA/check_out.$$.json" 2>/dev/null)
  rm -f "$HU_DATA/check_out.$$.json" 2>/dev/null
  hu_log "check: $_hu_json"
  case "$_hu_json" in *'"update_available":true'*) ;; *) _hu_rc=1 ;; esac
  if [ "$_hu_rc" != "0" ]; then
    _hu_set_result failed "$(hu_version)" "no update available or check failed"
    return 1
  fi
  _hu_pkg=$(hu_download_update "$HU_LATEST_URL" "$HU_LATEST_MD5") || {
    _hu_set_result failed "$(hu_version)" "download failed"; return 1; }
  hu_apply "$_hu_pkg"
}

# --- status -----------------------------------------------------------------
hu_status_json() {
  _hu_paths
  _hu_files=0; _hu_mounted=0
  [ -d "$HU_OVERLAY" ] && _hu_files=$(find "$HU_OVERLAY" -type f 2>/dev/null | grep -c .)
  [ -f "$HU_MOUNTED_LIST" ] && _hu_mounted=$(grep -c . "$HU_MOUNTED_LIST" 2>/dev/null)
  _hu_check_url=$(hu_config_get CHECK_URL "$HU_DEFAULT_CHECK_URL")
  _hu_cfg=false; [ -n "$_hu_check_url" ] && _hu_cfg=true
  _hu_tokcfg=false; [ -n "$(hu_config_get GITHUB_TOKEN "")" ] && _hu_tokcfg=true
  printf '{"ok":true,"base_version":"%s","hotupdate_version":"%s","backup_version":"%s","overlay_files":%s,"mounted_files":%s,"check_url_configured":%s,"github_token_configured":%s,"last_state":"%s","last_message":"%s","last_ts":%s}\n' \
    "$(_hu_jesc "$(hu_base_version)")" "$(_hu_jesc "$(hu_version)")" \
    "$(_hu_jesc "$(_hu_backup_version)")" "${_hu_files:-0}" "${_hu_mounted:-0}" \
    "$_hu_cfg" "$_hu_tokcfg" "$(_hu_jesc "$(_hu_result_get state)")" \
    "$(_hu_jesc "$(_hu_result_get message)")" "$(_hu_result_get ts | grep -E '^[0-9]+$' || printf '0')"
}

# --- CLI dispatch (only when executed, not when sourced) --------------------
case "$0" in
  *hotupdate_lib*.sh)
    case "${1:-help}" in
      apply)            shift; hu_apply "$@" ;;
      apply-detached)   shift; hu_apply_detached "$@" ;;
      rollback)         hu_rollback ;;
      rollback-detached) hu_rollback_detached ;;
      update-now)       _hu_update_now ;;
      update-now-detached) hu_update_now_detached ;;
      boot)             hu_boot_apply ;;
      mount)            _hu_lock && { _hu_mount_overlay; _hu_rc=$?; _hu_unlock; exit $_hu_rc; } ;;
      unmount)          hu_unmount_all ;;
      status)           hu_status_json ;;
      version)          printf 'base=%s hotupdate=%s backup=%s\n' \
                          "$(hu_base_version)" "$(hu_version)" "$(_hu_backup_version)" ;;
      check)            shift; hu_check_update "$@" ;;
      download)         shift; hu_download_update "$@" ;;
      *)
        printf 'usage: %s apply <pkg>|apply-detached <pkg>|rollback|rollback-detached|update-now|update-now-detached|boot|mount|unmount|status|version|check [url]|download [url] [md5]\n' "$0" >&2
        exit 2 ;;
    esac
    exit $?
    ;;
esac
