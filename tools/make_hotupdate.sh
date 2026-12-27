#!/bin/sh
# LX06 hot-update package builder (host-side tool).
#
# Build:
#   tools/make_hotupdate.sh --version 6.6.1 --src <tree> --out pkg.tar.gz \
#       [--min-base 6.6] [--restart webui,features] [relpath ...]
#   <tree> mirrors rootfs paths, e.g.
#     <tree>/usr/libexec/webui/features_lib.sh
#     <tree>/usr/share/webui/index.html
#   With no relpath arguments every regular file under <tree> is
#   packaged; with relpaths only those files are.
#
# Verify an existing package (entry whitelist, manifest, MD5 full):
#   tools/make_hotupdate.sh verify pkg.tar.gz
#
# Package format: tar.gz containing manifest.json + files/<relpath>.
# manifest.json: {"version","min_base_version","restart_services":[],
#                 "files":[{"path","md5","size"}, ...]}
# Same path whitelist as the device lib: usr/libexec/webui/,
# usr/share/webui/, etc/init.d/, usr/bin/ (dropbear/adbd refused).
# Packages may only replace files that already exist in the firmware
# (bind-mount point cannot be created on the read-only squashfs).

set -u

die() { printf 'make_hotupdate: %s\n' "$*" >&2; exit 1; }

path_ok() {
  case "$1" in
    ''|/*|*\\*|*//*|../*|*/../*|*/..|./*|*/./*|*/.) return 1 ;;
    *[!A-Za-z0-9._/-]*) return 1 ;;
  esac
  case "$1" in
    etc/init.d/dropbear|etc/init.d/adbd) return 1 ;;
    usr/libexec/webui/*|usr/share/webui/*|etc/init.d/*|usr/bin/*) return 0 ;;
    *) return 1 ;;
  esac
}

md5_of() {
  if command -v md5sum >/dev/null 2>&1; then
    md5sum "$1" | awk '{print $1}'
  elif command -v md5 >/dev/null 2>&1; then
    md5 -q "$1"
  else
    die "no md5sum/md5 available"
  fi
}

# ---------------- verify mode ----------------
if [ "${1:-}" = "verify" ]; then
  pkg="${2:-}"; [ -f "$pkg" ] || die "usage: $0 verify <pkg.tar.gz>"
  tmp=$(mktemp -d) || die "mktemp failed"
  trap 'rm -rf "$tmp"' EXIT INT TERM
  entries=$(tar -tzf "$pkg" 2>/dev/null) || die "not a readable tar.gz"
  types=$(tar -tvzf "$pkg" 2>/dev/null | cut -c1)
  for t in $types; do
    case "$t" in -|d) ;; *) die "forbidden tar entry type: $t" ;; esac
  done
  seen_manifest=0
  for e in $entries; do
    case "$e" in
      manifest.json) seen_manifest=1 ;;
      files|files/) ;;
      files/*)
        rel="${e#files/}"; rel="${rel%/}"
        [ -n "$rel" ] || continue
        case "$e" in
          */) case "$rel/" in
                usr/|usr/libexec/|usr/share/|etc/|usr/libexec/webui/|usr/share/webui/|etc/init.d/|usr/bin/) continue ;;
              esac ;;
        esac
        path_ok "$rel" || die "forbidden path in package: $e"
        ;;
      *) die "unexpected entry in package: $e" ;;
    esac
  done
  [ "$seen_manifest" = "1" ] || die "manifest.json missing"
  tar -xzf "$pkg" -C "$tmp" || die "unpack failed"
  [ -z "$(find "$tmp" ! -type f ! -type d | head -1)" ] \
    || die "non-regular file in package"
  [ -f "$tmp/manifest.json" ] && [ -d "$tmp/files" ] \
    || die "layout invalid (manifest.json + files/)"
  # path/md5 pairs, in manifest order (format written by this tool
  # and documented in hotupdate_lib.sh: path, then md5, then size)
  pairs=$(awk '
    { buf = buf $0 "\n" }
    END {
      rest = buf
      while (match(rest, /"path"[ \t]*:[ \t]*"[^"]*"/)) {
        s = substr(rest, RSTART, RLENGTH)
        sub(/^[^"]*"path"[^"]*"/, "", s); sub(/"$/, "", s)
        rest = substr(rest, RSTART + RLENGTH)
        md5 = ""
        if (match(rest, /"md5"[ \t]*:[ \t]*"[^"]*"/)) {
          m = substr(rest, RSTART, RLENGTH)
          sub(/^[^"]*"md5"[^"]*"/, "", m); sub(/"$/, "", m); md5 = m
        }
        print s "\t" md5
      }
    }' "$tmp/manifest.json")
  [ -n "$pairs" ] || die "manifest lists no files"
  seen=""; count=0
  old_ifs="$IFS"; IFS='
'
  for line in $pairs; do
    IFS="$old_ifs"
    rel=$(printf '%s' "$line" | cut -f1)
    md5=$(printf '%s' "$line" | cut -f2)
    path_ok "$rel" || die "forbidden manifest path: $rel"
    [ -f "$tmp/files/$rel" ] || die "manifest file missing: $rel"
    actual=$(md5_of "$tmp/files/$rel")
    [ "$actual" = "$(printf '%s' "$md5" | tr 'A-F' 'a-f')" ] \
      || die "MD5 mismatch: $rel"
    seen="$seen $rel"; count=$((count + 1))
    IFS='
'
  done
  IFS="$old_ifs"
  for rel in $(cd "$tmp/files" && find . -type f | sed 's|^\./||'); do
    case " $seen " in *" $rel "*) ;; *) die "payload not in manifest: $rel" ;; esac
  done
  # exec bits: init.d/cgi-bin/*.sh/usr/bin without +x are skipped at
  # restart on device (6.7.1 bluetooth incident) -- refuse here.
  for rel in $seen; do
    case "$rel" in
      *.sh|*/cgi-bin/*|etc/init.d/*|usr/bin/*)
        [ -x "$tmp/files/$rel" ] || die "not executable in package: $rel" ;;
    esac
  done
  grep -q '"baseline_version"' "$tmp/manifest.json" \
    || printf 'make_hotupdate: WARNING no baseline_version (pre-superset package; device cannot check skip-version)\n' >&2
  version=$(sed -n 's/.*"version"[ \t]*:[ \t]*"\([^"]*\)".*/\1/p' "$tmp/manifest.json" | head -1)
  printf 'OK %s version=%s files=%s md5=%s\n' \
    "$pkg" "$version" "$count" "$(md5_of "$pkg")"
  exit 0
fi

# ---------------- build mode ----------------
version=""; src=""; out=""; min_base="6.6"; restart="webui"
files=""
while [ $# -gt 0 ]; do
  case "$1" in
    --version)  version="${2:-}"; shift 2 ;;
    --src)      src="${2:-}"; shift 2 ;;
    --out)      out="${2:-}"; shift 2 ;;
    --min-base) min_base="${2:-}"; shift 2 ;;
    --restart)  restart="${2:-}"; shift 2 ;;
    --)         shift; while [ $# -gt 0 ]; do files="$files $1"; shift; done ;;
    -*)         die "unknown option: $1" ;;
    *)          files="$files $1"; shift ;;
  esac
done
[ -n "$version" ] || die "--version required"
case "$version" in *[!A-Za-z0-9._-]*) die "bad version: $version" ;; esac
case "$min_base" in ''|*[!A-Za-z0-9._-]*) die "bad --min-base: $min_base" ;; esac
[ -d "$src" ] || die "--src directory required"
[ -n "$out" ] || die "--out required"

if [ -z "$files" ]; then
  files=$(cd "$src" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')
fi
[ -n "$(printf '%s' "$files" | tr -d ' ')" ] || die "no files to package"

# validate restart services
services_json=""; first_svc=1
old_ifs="$IFS"; IFS=','
for svc in $restart; do
  IFS="$old_ifs"
  [ -n "$svc" ] || { IFS=','; continue; }
  case "$svc" in *[!a-z0-9_-]*) die "bad restart service: $svc" ;; esac
  [ "$first_svc" = "1" ] || services_json="$services_json, "
  services_json="$services_json\"$svc\""; first_svc=0
  IFS=','
done
IFS="$old_ifs"

stage=$(mktemp -d) || die "mktemp failed"
trap 'rm -rf "$stage"' EXIT INT TERM
mkdir -p "$stage/files"

files_json=""; first_file=1; count=0
for rel in $files; do
  path_ok "$rel" || die "path not allowed (whitelist/rescue-channel): $rel"
  [ -f "$src/$rel" ] || die "source file missing: $src/$rel"
  [ ! -L "$src/$rel" ] || die "symlink not allowed: $rel"
  mkdir -p "$stage/files/$(dirname "$rel")"
  cp -p "$src/$rel" "$stage/files/$rel" || die "copy failed: $rel"
  case "$rel" in
    *.sh|*/cgi-bin/*|etc/init.d/*|usr/bin/*) chmod 755 "$stage/files/$rel" ;;
  esac
  md5=$(md5_of "$stage/files/$rel")
  size=$(wc -c < "$stage/files/$rel" | tr -d ' ')
  [ "$first_file" = "1" ] || files_json="$files_json,
"
  files_json="$files_json    {\"path\": \"$rel\", \"md5\": \"$md5\", \"size\": $size}"
  first_file=0; count=$((count + 1))
  printf '  + %s (%s bytes, md5 %s)\n' "$rel" "$size" "$md5"
done

{
  printf '{\n'
  printf '  "version": "%s",\n' "$version"
  printf '  "min_base_version": "%s",\n' "$min_base"
  printf '  "restart_services": [%s],\n' "$services_json"
  printf '  "files": [\n'
  printf '%s\n' "$files_json"
  printf '  ]\n'
  printf '}\n'
} > "$stage/manifest.json"

mkdir -p "$(dirname "$out")"
# COPYFILE_DISABLE avoids macOS AppleDouble entries; harmless elsewhere
COPYFILE_DISABLE=1 tar -czf "$out" -C "$stage" manifest.json files \
  || die "tar failed"
printf 'built %s version=%s min_base=%s restart=[%s] files=%s md5=%s\n' \
  "$out" "$version" "$min_base" "$restart" "$count" "$(md5_of "$out")"
printf 'make_hotupdate: WARNING built without superset/baseline gate; prefer tools/hotupdate_build.py for release packages\n' >&2
# self-check what we just built
"$0" verify "$out" >/dev/null || die "self-verify failed for $out"
printf 'self-verify OK\n'
