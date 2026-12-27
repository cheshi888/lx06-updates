#!/bin/sh
# Background BT pause-watch for fast play path: resume the stock mibt
# "bluetooth play" pause without making the Web click wait for it.
u="$1"
[ -n "$u" ] || exit 0
sleep 0.4 2>/dev/null || sleep 1
i=0; kicks=0; seen=0
while [ "$i" -lt 20 ]; do
  flat=$(timeout -s KILL -t 1 ubus call mediaplayer player_get_play_status 2>/dev/null | tr -d '\\')
  st=$(printf '%s' "$flat" | sed -n 's/.*"status":[ ]*\([-0-9]*\).*/\1/p')
  pos=$(printf '%s' "$flat" | sed -n 's/.*"position":[ ]*\([-0-9]*\).*/\1/p')
  dur=$(printf '%s' "$flat" | sed -n 's/.*"duration":[ ]*\([-0-9]*\).*/\1/p')
  case "$st" in
    1) seen=$((seen + 1)) ;;
    2|-1)
      if [ "$kicks" -lt 2 ] && { [ "${dur:-0}" -gt 0 ] || [ "${pos:-0}" -gt 0 ]; }; then
        kicks=$((kicks + 1))
        timeout -s KILL -t 1 ubus call mediaplayer player_play_operation '{"action":"play","media":"app_ios"}' >/dev/null 2>&1
        seen=0
      fi
      ;;
  esac
  # stock mibt pause lands 0.6-2.0s after play_url; stay on watch >=2s
  # before declaring normal playback and exiting.
  [ "$seen" -ge 2 ] && [ "$i" -ge 6 ] && break
  i=$((i + 1))
  sleep 0.25 2>/dev/null || sleep 1
done
exit 0
