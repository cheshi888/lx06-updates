#!/bin/sh
# Publish an LX06 hot-update package to GitHub Releases + latest.json.
# Usage: publish_ota.sh <pkg.tar.gz> <version> [notes]
# Gate: refuses packages containing credential-bearing files or
# secret-looking strings. Firmware images are never published here.
set -eu
PKG="$1"; VER="$2"; NOTES="${3:-LX06 热更新 $VER}"
REPO="cheshi888/lx06-updates"
[ -f "$PKG" ] || { echo "no such package: $PKG" >&2; exit 1; }
case "$PKG" in *hotupdate*) ;; *) echo "refuse: only hotupdate packages" >&2; exit 1;; esac
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
tar -xzf "$PKG" -C "$TMP"
# forbidden credential-bearing paths
if find "$TMP" \( -name 'frp_preset.conf' -o -path '*music_sources*' -o -name '*.img' \) | grep -q .; then
  echo "refuse: package contains credential-bearing file" >&2; exit 1
fi
# secret-looking strings (values, not field names/placeholders)
if grep -rInE '(client_secret|auth\.token|api[_-]?key|password|secret)[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9_./+-]{12,}' "$TMP/files" 2>/dev/null | grep -vE 'placeholder|例如|粘贴|example' | grep -q .; then
  echo "refuse: secret-looking string in package" >&2; exit 1
fi
MD5=$(md5sum "$PKG" | awk '{print $1}')
NAME=$(basename "$PKG")
gh release create "v$VER" "$PKG" --repo "$REPO" --title "LX06 热更新 $VER" --notes "$NOTES

MD5: $MD5" 2>/dev/null || gh release upload "v$VER" "$PKG" --repo "$REPO" --clobber
# private repo: device downloads via API asset URL + token
ASSET_ID=$(gh api "repos/$REPO/releases/tags/v$VER" --jq ".assets[] | select(.name==\"$NAME\") | .id" | head -1)
[ -n "$ASSET_ID" ] || { echo "asset id not found" >&2; exit 1; }
URL="https://api.github.com/repos/$REPO/releases/assets/$ASSET_ID"
cd "$(dirname "$0")"
printf '{\n  "version": "%s",\n  "url": "%s",\n  "md5": "%s",\n  "notes": "%s"\n}\n' "$VER" "$URL" "$MD5" "$NOTES" > latest.json
git add latest.json README.md publish_ota.sh
git commit -m "release $VER" >/dev/null 2>&1 || true
git push -q origin main
echo "published $VER md5=$MD5 url=$URL"
