#!/bin/bash
# rec-apps.sh <out.mkv> [seconds]: the muting harness. Every media check on the panel runs inside it.
# The panel's saved output is a live Sonos amp, so anything started outside this plays in the house.
# It turns the amps on, mutes every amp the panel lists, routes media to the panel itself, and records
# screen + audio with scrcpy (the audio goes to the recording, not a speaker). On exit it stops the
# media apps, puts the saved output back and restores each amp's mute.
set -u
cd "$(dirname "$0")" || exit 1
source ./lib.sh >/dev/null 2>&1 || { echo "no lib.sh"; exit 1; }
set +e
U=./sonos-upnp.sh
SCRCPY_DIR=${SCRCPY_DIR:-$HOME/.local/opt/scrcpy/scrcpy-linux-x86_64-v5.0.1}
OUT=${1:?out.mkv}; DUR=${2:-600}
A="$ADB -s $PANEL"
MUTES=""
MEDIA_APPS="com.google.android.youtube com.netflix.mediaclient com.apple.atve.androidtv.appletv com.plexapp.android org.videolan.vlc io.music_assistant.client com.spotify.music com.google.android.apps.youtube.music com.audible.application org.npr.android.news com.sonos.acr2 org.mozilla.firefox com.android.chrome"
restore() {
  set +e +o pipefail   # lib.sh sets -e; a zero-count grep must not abort the restore half-way
  # 1. nothing may be playing before any amp is unmuted or the output moves back to an amp
  for p in $MEDIA_APPS; do $A shell am force-stop "$p" </dev/null >/dev/null 2>&1; done
  $A shell input keyevent KEYCODE_HOME </dev/null >/dev/null 2>&1
  sleep 2
  live=$($A shell dumpsys media_session </dev/null | grep -c "state=PlaybackState {state=PLAYING" | tr -d '\r')
  if [ "${live:-0}" != 0 ]; then echo "RESTORE HELD: $live session(s) still playing; amps left muted, output left on the panel"; return; fi
  # 2. output back to the saved choice
  case "${SAVED:-}" in
    ROUTE_ID_BUS_*) tgt=${SAVED#ROUTE_ID_BUS_} ;;
    *) tgt=speaker ;;
  esac
  $A shell "CLASSPATH=/data/local/tmp/panel-route.jar app_process / PanelRoute select $tgt" </dev/null >/dev/null 2>&1
  sleep 3   # the route controller saves the selection it sees; write ours after it settles
  $A shell settings put global thermasol_last_output_route "$SAVED" </dev/null >/dev/null 2>&1
  sleep 2
  # 3. unmute last
  for m in $MUTES; do $U "${m%=*}" mute "${m#*=}" >/dev/null 2>&1 || true; done
  now=$($A shell settings get global thermasol_last_output_route </dev/null | tr -d '\r')
  sel=$($A shell "dumpsys media_router 2>/dev/null" </dev/null | sed -nE 's/.*selected route id: ([^,]+),.*/\1/p' | head -1 | tr -d '\r')
  if [ "$now" = "$SAVED" ] && [ "$sel" = "$SAVED" ]; then echo "restored: media apps stopped, output $SAVED, amps unmuted to previous state"
  else echo "RESTORE FAILED: saved=$now selected=$sel expected=$SAVED"; fi
}

# Amps that are switched off do not answer and are skipped below, which means they are never muted.
# Turn them all on first (HA_AMP_SWITCH in local.env) so every listed amp is muted, not skipped.
if [ -n "${HA_AMP_SWITCH:-}" ]; then
  curl -s --max-time 15 -o /dev/null -H "Authorization: Bearer $(ha_token)" -H "Content-Type: application/json" \
    -d "{\"entity_id\":\"$HA_AMP_SWITCH\"}" "$HA_URL/api/services/switch/turn_on" \
    && echo "amps on ($HA_AMP_SWITCH); waiting for them to join" && sleep 60
else
  echo "note: HA_AMP_SWITCH unset; amps that are off will be skipped (they cannot play, but are not muted)"
fi

trap restore EXIT
SAVED=$($A shell settings get global thermasol_last_output_route </dev/null | tr -d '\r')
# every amp the panel lists as an output (live discovery; there is no saved list)
AMPS=$($A shell "dumpsys media_router" </dev/null | grep -oE "ROUTE_ID_BUS_[0-9.]+" | sed "s/ROUTE_ID_BUS_//" | sort -u)
for ip in $AMPS; do
  was=$($U "$ip" getmute 2>/dev/null | tr -dc '01' || true)   # an offline amp fails the query; it cannot play
  [ -z "$was" ] && { curl -s -m3 -o /dev/null "http://$ip:1400/" && { echo "ABORT: $ip answers but mute unknown"; exit 1; }; echo "skipped (offline): $ip"; continue; }
  MUTES="$MUTES $ip=$was"; $U "$ip" mute 1 >/dev/null 2>&1
  [ "$($U "$ip" getmute 2>/dev/null | tr -dc '01' || true)" = 1 ] || { echo "ABORT: could not mute $ip"; exit 1; }
done
echo "muted:$(echo $MUTES | sed 's/=[01]//g')"
[ -n "$MUTES" ] || { echo "ABORT: no amp confirmed muted"; exit 1; }
[ -s "$WORK/panel-route.jar" ] || ./build-route.sh >/dev/null
$A push "$WORK/panel-route.jar" /data/local/tmp/panel-route.jar </dev/null >/dev/null
$A shell "CLASSPATH=/data/local/tmp/panel-route.jar app_process / PanelRoute select speaker" </dev/null >/dev/null
echo "media on the panel itself (diverted to the recording)"
# exec: the background job IS scrcpy, so its pid takes SIGTERM (a background job ignores SIGINT)
( cd "$SCRCPY_DIR" && exec env ADB="$ADB" ./scrcpy -s "$PANEL" --no-window --no-playback --record="$OUT" --time-limit="$DUR" \
    --audio-source=output --audio-codec=opus --video-bit-rate=4M >/dev/null 2>&1 ) &
REC=$!
sleep 4
echo "recording to $OUT (pid $REC); drive the panel now"
echo $REC > "$OUT.pid"
wait $REC
rm -f "$OUT.pid"
echo "recording finished"
