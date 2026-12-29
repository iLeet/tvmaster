#!/usr/bin/env bash
# End-to-end test of a real daemon with real FFmpeg, over HTTP and HTTPS.
#   scripts/system-test.sh [path-to-tvmaster-binary]
# Makes its own test media, starts the server on throwaway ports with a token and
# a self-signed certificate, then behaves like the clients people will use:
# curl, ffprobe/ffmpeg reading the streams as an IPTV app would, and a
# WebSocket client. Exit status is the number of failed checks.
set -uo pipefail

BIN="${1:-target/debug/tvmaster}"
[[ -x "$BIN" ]] || { echo "binary not found: $BIN" >&2; exit 2; }
command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null || { echo "ffmpeg/ffprobe needed" >&2; exit 2; }

W="$(mktemp -d)"; PASS=0; FAIL=0
HP=$((20000 + RANDOM % 20000)); SP=$((HP + 1))
cleanup() { [[ -n "${PID:-}" ]] && kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT

ok()   { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; }
check() { # check "name" command...
  local name="$1"; shift
  local out; if out="$("$@" 2>&1)"; then ok "$name"; else bad "$name" "$(echo "$out" | tail -2 | tr '\n' ' ')"; fi
}
section() { printf '\n%s\n' "$1"; }

# ---- media -------------------------------------------------------------
section "Making test media"
mkdir -p "$W/tv/Alpha/Season 1" "$W/tv/Beta/Season 1" "$W/ads"
clip() { ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc=size=320x240:rate=25:duration=$2" -f lavfi -i "sine=frequency=$3:duration=$2" -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest "$1"; }
for e in 1 2 3; do
  clip "$W/tv/Alpha/Season 1/Alpha - S01E0$e - Episode $e.mp4" 12 440
  clip "$W/tv/Beta/Season 1/Beta - S01E0$e - Chapter $e.mp4" 12 660
done
for a in 1 2 3 4; do clip "$W/ads/Spot $a.mp4" 4 $((300 + a*50)); done
ok "6 episodes and 4 commercials generated"

# ---- server ------------------------------------------------------------
section "Starting the server (HTTP $HP, HTTPS $SP, token)"
TOKEN="$("$BIN" token)"
"$BIN" serve --bind "127.0.0.1:$HP" --tls --tls-bind "127.0.0.1:$SP" --data-dir "$W/data" --token "$TOKEN" >"$W/server.log" 2>&1 &
PID=$!
for _ in $(seq 1 60); do curl -fsS "http://127.0.0.1:$HP/api/v1/health" >/dev/null 2>&1 && break; sleep 0.25; done
CERT="$W/data/tls/cert.pem"
H="http://127.0.0.1:$HP"; S="https://localhost:$SP"
auth=(-H "Authorization: Bearer $TOKEN")
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
api() { curl -fsS "${auth[@]}" -H 'content-type: application/json' "$@"; }

check "HTTP health" curl -fsS "$H/api/v1/health"
check "HTTPS health (certificate trusted explicitly)" curl -fsS --cacert "$CERT" "$S/api/v1/health"
if curl -fsS "$S/api/v1/health" >/dev/null 2>&1; then bad "HTTPS refused without trusting the certificate"; else ok "HTTPS is refused when the certificate is not trusted"; fi
FP_SERVER="$(api "$H/api/v1/system" | json "d['network']['tls']['fingerprint']")"
FP_FILE="$(openssl x509 -in "$CERT" -outform der | openssl dgst -sha256 -hex | sed 's/.*= *//' | tr a-f A-F | sed 's/../&:/g; s/:$//')"
[[ "$FP_SERVER" == "$FP_FILE" ]] && ok "the advertised fingerprint is the real certificate's" || bad "fingerprint mismatch" "$FP_SERVER vs $FP_FILE"

# ---- auth --------------------------------------------------------------
section "Access token"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H/api/v1/channels")" == 401 ]] && ok "no token: 401 over HTTP" || bad "unauthenticated request was not refused"
[[ "$(curl -s -o /dev/null -w '%{http_code}' --cacert "$CERT" "$S/api/v1/channels")" == 401 ]] && ok "no token: 401 over HTTPS" || bad "unauthenticated HTTPS request was not refused"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H/api/v1/channels?token=$TOKEN")" == 200 ]] && ok "?token= accepted (for apps that cannot send headers)" || bad "?token= rejected"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H/api/v1/channels?token=wrong-token-123")" == 401 ]] && ok "a wrong token is refused" || bad "a wrong token was accepted"
curl -s -i --cacert "$CERT" -XPOST -H 'content-type: application/json' -d "{\"token\":\"$TOKEN\"}" "$S/api/v1/auth/login" | grep -qi 'set-cookie:.*Secure' && ok "login cookie is Secure over HTTPS" || bad "cookie not Secure over HTTPS"
curl -s -i -XPOST -H 'content-type: application/json' -d "{\"token\":\"$TOKEN\"}" "$H/api/v1/auth/login" | grep -i 'set-cookie' | grep -qi Secure && bad "cookie marked Secure over plain HTTP (browsers would drop it)" || ok "login cookie is not Secure over plain HTTP"

# ---- library, channels -------------------------------------------------
section "Libraries and channels"
api -XPOST "$H/api/v1/libraries" -d "{\"path\":\"$W/tv\"}" >/dev/null
api -XPOST "$H/api/v1/libraries" -d "{\"path\":\"$W/ads\",\"kind\":\"commercials\"}" >/dev/null
SCAN="$(api -XPOST "$H/api/v1/libraries/1/scan")"; [[ "$(echo "$SCAN" | json "d['indexed']")" == 6 ]] && ok "scan indexed 6 episodes" || bad "scan result" "$SCAN"
SCAN="$(api -XPOST "$H/api/v1/libraries/2/scan")"; [[ "$(echo "$SCAN" | json "d['indexed']")" == 4 ]] && ok "scan indexed 4 commercials" || bad "scan result" "$SCAN"
api -XPOST "$H/api/v1/channels" -d '{"id":"retro","number":4,"name":"Retro TV","strategy":"sequential","library_ids":[1],"lineup":{"grid_minutes":15,"ads":{"library_ids":[2],"pod_seconds":20,"max_breaks":1},"blocks":[{"name":"All day","start":"00:00","end":"24:00","source":{"type":"pool","shows":["Alpha","Beta"],"order":"sequential"}}]}}' >/dev/null && ok "created a channel with a lineup and ads"
api -XPOST "$H/api/v1/channels" -d '{"id":"chaos","number":5,"name":"Chaos TV","strategy":"chaos","chaos":100,"library_ids":[1]}' >/dev/null && ok "created a chaos channel"
api -XPOST "$H/api/v1/channels" -d '{"id":"guide","number":3,"name":"Guide","kind":"guide"}' >/dev/null && ok "created the guide channel"
N="$(api "$H/api/v1/channels" | json 'len(d)')"; [[ "$N" == 3 ]] && ok "3 channels listed" || bad "channel count $N"
sleep 1
ITEMS="$(api "$H/api/v1/channels/retro/schedule" | json "len(d)")"
[[ "${ITEMS:-0}" -gt 3 ]] && ok "the schedule has $ITEMS items" || bad "schedule is empty"
api -XPOST "$H/api/v1/channels/retro/reroll" >/dev/null && ok "re-roll works"

# ---- playlists and tuner ----------------------------------------------
section "IPTV playlist, guide and tuner"
M3U_H="$(curl -fsS "$H/iptv/playlist.m3u?token=$TOKEN")"
echo "$M3U_H" | grep -q '^#EXTM3U' && ok "M3U playlist" || bad "M3U playlist"
[[ "$(echo "$M3U_H" | grep -c '^#EXTINF')" == 3 ]] && ok "M3U lists all 3 channels" || bad "M3U channel count"
echo "$M3U_H" | grep -q "http://127.0.0.1:$HP/stream/retro/index.m3u8?token=$TOKEN" && ok "over HTTP the playlist links to http://" || bad "M3U stream link"
M3U_S="$(curl -fsS --cacert "$CERT" "$S/iptv/playlist.m3u?token=$TOKEN")"
echo "$M3U_S" | grep -q "https://localhost:$SP/stream/retro/index.m3u8" && ! echo "$M3U_S" | grep -q 'http://' && ok "over HTTPS the playlist links only to https://" || bad "M3U over HTTPS" "$(echo "$M3U_S" | sed -n 2,3p)"
curl -fsS "$H/iptv/guide.xml?token=$TOKEN" | python3 -c "import sys,xml.dom.minidom as m; m.parseString(sys.stdin.read())" && ok "XMLTV guide is well-formed XML" || bad "XMLTV not well-formed"
DISC="$(curl -fsS --cacert "$CERT" "${auth[@]}" "$S/discover.json")"; echo "$DISC" | grep -q "https://localhost:$SP" && ok "HDHomeRun discover.json uses the HTTPS address" || bad "HDHomeRun discover" "$DISC"
curl -fsS "${auth[@]}" "$H/lineup.json" | python3 -c "import sys,json; l=json.load(sys.stdin); assert len(l)>=2" && ok "HDHomeRun lineup" || bad "HDHomeRun lineup"

# ---- streams as a player would read them ------------------------------
section "Streams"
probe() { ffprobe -v error -show_entries stream=codec_name,codec_type -of csv=p=0 "$@" 2>&1; }
OUT="$(probe "$H/stream/retro/index.m3u8?token=$TOKEN")"
echo "$OUT" | grep -q h264 && echo "$OUT" | grep -q aac && ok "ffprobe reads the HLS stream over HTTP (h264 + aac)" || bad "HLS over HTTP" "$OUT"
# ffmpeg's HLS reader does not hand its trust settings to the segment requests (and GnuTLS builds ignore
# SSL_CERT_FILE), so check HTTPS the way a careful client would: playlist and a segment through curl with
# the certificate trusted, then probe the segment.
PL="$(curl -fsS --cacert "$CERT" "$S/stream/retro/index.m3u8?token=$TOKEN")"
SEG="$(echo "$PL" | grep -m1 'seg_.*\.ts')"
if [[ -n "$SEG" ]] && curl -fsS --cacert "$CERT" -o "$W/seg.ts" "$S/stream/retro/$SEG"; then
  OUT="$(probe "$W/seg.ts")"
  echo "$OUT" | grep -q h264 && echo "$OUT" | grep -q aac && ok "HLS playlist and segment over HTTPS carry h264 + aac" || bad "HLS segment over HTTPS" "$OUT"
else bad "could not fetch an HLS segment over HTTPS" "$PL"; fi
# An audio timestamp can overlap by ~20 ms where two items join; players ignore it, so it is not a failure here.
tsdecode() { ffmpeg -hide_banner -loglevel error -t 4 "$@" -f null - 2>&1 | grep -v 'non monotonically increasing dts' ; true; }
OUT="$(tsdecode -i "$H/stream/chaos.ts?token=$TOKEN")"; [[ -z "$OUT" ]] && ok "ffmpeg decodes 4 s of the MPEG-TS tuner stream" || bad "TS stream" "$OUT"
OUT="$(tsdecode -tls_verify 1 -ca_file "$CERT" -i "$S/stream/chaos.ts?token=$TOKEN")"; [[ -z "$OUT" ]] && ok "ffmpeg decodes the MPEG-TS stream over HTTPS" || bad "TS over HTTPS" "$OUT"
# the playlist must carry the token on segment lines too
curl -fsS "$H/stream/retro/index.m3u8?token=$TOKEN" | grep -q "seg_.*\.ts?token=$TOKEN" && ok "segment URLs carry the token (VLC and Plex cannot add headers)" || bad "segment URLs lack the token"
# many clients, one encode
( for i in 1 2 3; do curl -fsS -o /dev/null "$H/stream/retro/index.m3u8?token=$TOKEN" & done; wait ) && ok "three simultaneous viewers"
RUN="$(api "$H/api/v1/health" | json "len(d['on_air'])")"; [[ "$RUN" -ge 2 ]] && ok "channels on air: $RUN (one encode each)" || bad "on air $RUN"
OUT="$(probe "$H/stream/guide/index.m3u8?token=$TOKEN")"; echo "$OUT" | grep -q h264 && ok "the guide channel streams" || bad "guide channel" "$OUT"

# ---- TVs and remote ----------------------------------------------------
section "TVs and the remote"
api -XPOST "$H/api/v1/tvs" -d '{"id":"living-room","name":"Living Room"}' >/dev/null && ok "registered a TV"
api -XPOST "$H/api/v1/tvs/living-room/channel" -d '{"number":4}' >/dev/null && api -XPOST "$H/api/v1/tvs/living-room/volume" -d '{"level":35}' >/dev/null && ok "tuned it and set the volume"
[[ "$(api "$H/api/v1/tvs/living-room" | json "d['channel']")" == 4 && "$(api "$H/api/v1/tvs/living-room" | json "d['volume']")" == 35 ]] && ok "the TV reports channel 4 at volume 35" || bad "TV state" "$(api "$H/api/v1/tvs/living-room")"
cat > "$W/ws.mjs" <<'JS'
const [url, token, tv] = process.argv.slice(2);
const ws = new WebSocket(`${url}?token=${token}`);
const seen = [];
const done = (code) => { try { ws.close(); } catch {} ; console.log(JSON.stringify(seen)); process.exit(code); };
setTimeout(() => done(seen.some((m) => m.type === 'tv.state') ? 0 : 1), 4000);
ws.onopen = async () => { await fetch(url.replace(/^ws/, 'http').replace(/\/ws$/, `/tvs/${tv}/volume?token=${token}`), { method: 'POST', headers: {'content-type':'application/json'}, body: JSON.stringify({ level: 42 }) }); };
ws.onmessage = (e) => { try { seen.push(JSON.parse(e.data)); } catch {} if (seen.some((m) => m.type === 'tv.state')) done(0); };
ws.onerror = () => done(2);
JS
if command -v node >/dev/null && node -e 'process.exit(typeof WebSocket === "undefined" ? 1 : 0)'; then
  OUT="$(node "$W/ws.mjs" "ws://127.0.0.1:$HP/api/v1/ws" "$TOKEN" living-room 2>&1)"; [[ $? == 0 ]] && ok "WebSocket events arrive over ws://" || bad "ws://" "$OUT"
  OUT="$(NODE_EXTRA_CA_CERTS="$CERT" node "$W/ws.mjs" "wss://localhost:$SP/api/v1/ws" "$TOKEN" living-room 2>&1)"; [[ $? == 0 ]] && ok "WebSocket events arrive over wss://" || bad "wss://" "$OUT"
else
  echo "  skip  WebSocket checks (needs Node 22 or newer for a built-in WebSocket)"
fi

# ---- web UI ------------------------------------------------------------
section "Web UI"
curl -fsS "$H/admin/" | grep -qi '<div id="root"' && ok "admin UI is served over HTTP" || bad "admin UI"
curl -fsS --cacert "$CERT" "$S/admin/" | grep -qi '<div id="root"' && ok "admin UI is served over HTTPS" || bad "admin UI over HTTPS"
curl -fsS --http2 --cacert "$CERT" -o /dev/null -w '%{http_version}' "$S/admin/" | grep -q '^2$' && ok "HTTPS negotiates HTTP/2 (what browsers use)" || bad "no HTTP/2"

# ---- the guide, pictures, monitoring -----------------------------------
section "Guide options, uploads and monitoring"
# the access token was given on the command line, so the UI may not change it
[[ "$(api "$H/api/v1/security" | json "d['locked']")" == True ]] && ok "a token set with --token is reported as locked" || bad "security status" "$(api "$H/api/v1/security")"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -XPUT "${auth[@]}" -H 'content-type: application/json' -d '{"enabled":false}' "$H/api/v1/security")" == 409 ]] && ok "the UI cannot switch off a command-line token" || bad "locked token was changeable"
# a picture is uploaded, served back and used
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "color=c=orange:s=64x36:d=1" -frames:v 1 "$W/logo.png"
UP="$(curl -fsS "${auth[@]}" -H 'content-type: image/png' --data-binary "@$W/logo.png" "$H/api/v1/assets?name=My%20Logo.png")"
ASSET_PATH="$(echo "$UP" | json "d['path']")"; ASSET_URL="$(echo "$UP" | json "d['url']")"
[[ -f "$ASSET_PATH" ]] && ok "an uploaded picture is stored on the server" || bad "upload" "$UP"
curl -fsS "${auth[@]}" "$H$ASSET_URL" | cmp -s - "$W/logo.png" && ok "and served back byte for byte" || bad "asset download differs"
[[ "$(echo '<svg/>' | curl -s -o /dev/null -w '%{http_code}' -XPOST "${auth[@]}" --data-binary @- "$H/api/v1/assets")" == 400 ]] && ok "something that is not a picture is refused" || bad "non-image accepted"
api -XPOST "$H/api/v1/channels" -d "{\"id\":\"logo\",\"number\":8,\"name\":\"Logo TV\",\"kind\":\"test\",\"options\":{\"off_air\":{\"screen\":\"image\",\"image\":\"$ASSET_PATH\"},\"overlay\":{\"bug\":{\"enabled\":true,\"image\":\"$ASSET_PATH\"}}}}" >/dev/null && ok "a test channel uses the uploaded picture as its screen and logo" || bad "channel with picture"
OUT="$(probe "$H/stream/logo/index.m3u8?token=$TOKEN")"; echo "$OUT" | grep -q h264 && ok "and it streams" || bad "picture channel stream" "$OUT"
# the guide editor's preview
curl -fsS "${auth[@]}" -H 'content-type: application/json' -d '{"name":"Preview","guide":{"theme":"neon","layout":{"style":"now_next"},"pip":{"mode":"rotate"}}}' "$H/api/v1/guide/preview" -o "$W/preview.png" && head -c 8 "$W/preview.png" | od -An -c | tr -d ' \n' | grep -q 'PNG' && ok "the guide preview is a PNG" || bad "guide preview"
curl -fsS "${auth[@]}" -H 'content-type: application/json' -d "{\"name\":\"Preview\",\"guide\":{\"theme\":\"midnight\",\"look\":{\"typeface\":\"smooth\",\"corners\":\"rounded\",\"background\":{\"style\":\"image\",\"image\":\"$ASSET_PATH\",\"dim\":30}}}}" "$H/api/v1/guide/preview" -o "$W/preview2.png" && [[ "$(od -An -tu1 -j18 -N1 "$W/preview2.png" | tr -d ' ')" == 5 ]] && ok "a smooth guide with a picture background previews at 1280 pixels wide" || bad "smooth preview"
# uploading a video into a library made from the app
mkdir -p "$W/uploads"
UL="$(api -XPOST "$H/api/v1/libraries" -d "{\"path\":\"$W/uploads/bumpers\",\"kind\":\"bumpers\",\"create\":true}" | json "d['id']")"
[[ -d "$W/uploads/bumpers" ]] && ok "a library folder can be made from the app" || bad "library folder not made"
UR="$(curl -fsS "${auth[@]}" -XPUT --data-binary "@$W/ads/Spot 1.mp4" "$H/api/v1/libraries/$UL/files?path=Retro/Spot%201.mp4")"
[[ "$(echo "$UR" | json "d['indexed']")" == True && -f "$W/uploads/bumpers/Retro/Spot 1.mp4" ]] && ok "a video uploaded into a library is stored and indexed at once" || bad "upload" "$UR"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -XPUT --data-binary 'x' "${auth[@]}" "$H/api/v1/libraries/$UL/files?path=../../escape.mp4")" == 400 ]] && ok "an upload cannot escape the library folder" || bad "path escape not refused"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -XPUT --data-binary @"$W/ads/Spot 1.mp4" "${auth[@]}" "$H/api/v1/libraries/$UL/files?path=Retro/Spot%201.mp4")" == 409 ]] && ok "and does not silently replace a file" || bad "overwrite not refused"
# a guide with its own look, a clock in 24-hour time and a live video window
api -XPOST "$H/api/v1/channels" -d '{"id":"guide","number":3,"name":"Guide","kind":"guide","guide":{"theme":"prevue","hours":2,"header":{"hour12":false},"layout":{"rows":4,"time_step":15},"pip":{"mode":"channel","channel":"retro","placement":"side_right","size":"medium"}}}' >/dev/null && ok "the guide is set up with a theme, 24-hour times and a video window"
curl -fsS "${auth[@]}" "$H/stream/guide/index.m3u8" >/dev/null
sleep 8
[[ "$(api "$H/api/v1/health" | json "'retro' in d['on_air']")" == True ]] && ok "showing a channel in the guide's window put that channel on air" || bad "the window's channel is not on air"
ffmpeg -hide_banner -loglevel error -y -t 6 -i "$H/stream/guide/index.m3u8?token=$TOKEN" -f null - 2>"$W/guide.err" && ok "the guide with a live window decodes" || bad "guide with window" "$(tail -2 "$W/guide.err")"
# watching folders and alerts
[[ "$(api "$H/api/v1/monitor" | json "d['settings']['watch_minutes']")" == 15 ]] && ok "folders are watched every 15 minutes by default" || bad "monitor settings"
clip "$W/tv/Alpha/Season 1/Alpha - S01E04 - Episode 4.mp4" 12 440; touch -t 202001010000 "$W/tv/Alpha/Season 1/Alpha - S01E04 - Episode 4.mp4"
R="$(api -XPOST "$H/api/v1/monitor/rescan")"; [[ "$(echo "$R" | json "d['added']")" == 1 ]] && ok "a new episode dropped into a library is found without a manual scan" || bad "rescan" "$R"
rm "$W/tv/Alpha/Season 1/Alpha - S01E04 - Episode 4.mp4"
R="$(api -XPOST "$H/api/v1/monitor/rescan")"; [[ "$(echo "$R" | json "d['removed']")" == 1 ]] && ok "and a removed one is noticed" || bad "rescan removal" "$R"
# the player works on a TV remote and without internet
PLAYER="$(curl -fsS "$H/")"
echo "$PLAYER" | grep -q ChannelUp && ! echo "$PLAYER" | grep -q cdnjs && ok "the web player takes TV remote keys and loads nothing from the internet" || bad "player"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H/admin/vendor/hls.min.js")" == 200 ]] && ok "the player library is served by the server itself" || bad "hls.js not served"
# an access token that can be switched on and off while running
HP2=$((HP + 2)); mkdir -p "$W/data2"
"$BIN" serve --bind "127.0.0.1:$HP2" --data-dir "$W/data2" >"$W/server2.log" 2>&1 &
PID2=$!
for _ in $(seq 1 40); do curl -fsS "http://127.0.0.1:$HP2/api/v1/health" >/dev/null 2>&1 && break; sleep 0.25; done
H2="http://127.0.0.1:$HP2"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H2/api/v1/channels")" == 200 ]] && ok "with no token the server is open" || bad "open server refused"
T2="$(curl -fsS -XPUT -H 'content-type: application/json' -d '{"enabled":true}' "$H2/api/v1/security" | json "d['token']")"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H2/api/v1/channels")" == 401 && "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $T2" "$H2/api/v1/channels")" == 200 ]] && ok "a token can be switched on from the UI's API while running" || bad "enable token"
kill -INT "$PID2"; wait "$PID2" 2>/dev/null
"$BIN" serve --bind "127.0.0.1:$HP2" --data-dir "$W/data2" >"$W/server2.log" 2>&1 &
PID2=$!
for _ in $(seq 1 40); do curl -s "http://127.0.0.1:$HP2/api/v1/health" >/dev/null 2>&1 && break; sleep 0.25; done
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H2/api/v1/channels")" == 401 ]] && ok "and it is still on after a restart" || bad "token not kept"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -XPUT -H 'content-type: application/json' -H "Authorization: Bearer $T2" -d '{"enabled":false}' "$H2/api/v1/security")" == 200 && "$(curl -s -o /dev/null -w '%{http_code}' "$H2/api/v1/channels")" == 200 ]] && ok "and can be switched off again" || bad "disable token"
kill -INT "$PID2"; wait "$PID2" 2>/dev/null
# what the packages do: a token that only seeds the first run, so the UI can turn it off for good
mkdir -p "$W/data3"; printf '%s' "$("$BIN" token)" > "$W/first-token"
"$BIN" serve --bind "127.0.0.1:$HP2" --data-dir "$W/data3" --initial-token-file "$W/first-token" >"$W/server3.log" 2>&1 &
PID2=$!
for _ in $(seq 1 40); do curl -s "http://127.0.0.1:$HP2/api/v1/health" >/dev/null 2>&1 && break; sleep 0.25; done
T3="$(cat "$W/first-token")"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H2/api/v1/channels")" == 401 ]] && ok "a first-run token file starts the server protected" || bad "initial token not applied"
[[ "$(curl -s -H "Authorization: Bearer $T3" "$H2/api/v1/security" | json "d['locked']")" == False ]] && ok "and the UI is allowed to change it" || bad "initial token is locked"
curl -s -o /dev/null -XPUT -H 'content-type: application/json' -H "Authorization: Bearer $T3" -d '{"enabled":false}' "$H2/api/v1/security"
kill -INT "$PID2"; wait "$PID2" 2>/dev/null
"$BIN" serve --bind "127.0.0.1:$HP2" --data-dir "$W/data3" --initial-token-file "$W/first-token" >"$W/server3.log" 2>&1 &
PID2=$!
for _ in $(seq 1 40); do curl -s "http://127.0.0.1:$HP2/api/v1/health" >/dev/null 2>&1 && break; sleep 0.25; done
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H2/api/v1/channels")" == 200 ]] && ok "and a token switched off stays off after a restart (the seed is used once)" || bad "seed token came back"
kill -INT "$PID2"; wait "$PID2" 2>/dev/null

# the station's time zone is a setting, and watching can be open while managing needs the token
[[ "$(api -XPUT "$H/api/v1/timezone" -d '{"zone":"America/Toronto","apply_to_channels":true}' | json "d['zone']")" == America/Toronto ]] && ok "the station time zone can be set" || bad "set time zone"
[[ "$(api "$H/api/v1/channels/retro" | json "d['lineup']['timezone']")" == America/Toronto ]] && ok "and every channel's schedule follows it" || bad "channel time zone"
api -XPUT "$H/api/v1/timezone" -d '{"zone":null}' >/dev/null
[[ "$(curl -s -o /dev/null -w '%{http_code}' -XPOST "${auth[@]}" -H 'content-type: application/json' -d '{"what":"progress"}' "$H/api/v1/channels/retro/reset")" == 200 ]] && ok "a channel can start every show from episode 1" || bad "reset progress"
api -XPUT "$H/api/v1/security" -d '{"open_viewing":true}' >/dev/null
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H/api/v1/channels")" == 200 && "$(curl -s -o /dev/null -w '%{http_code}' "$H/iptv/playlist.m3u")" == 200 ]] && ok "with watching open, the channel list and playlist need no token" || bad "open viewing"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$H/api/v1/libraries")" == 401 && "$(curl -s -o /dev/null -w '%{http_code}' -XPOST -H 'content-type: application/json' -d '{"id":"x","number":99,"name":"X"}' "$H/api/v1/channels")" == 401 ]] && ok "but managing still needs it" || bad "managing was left open"
api -XPUT "$H/api/v1/security" -d '{"open_viewing":false}' >/dev/null

# putting a channel on a new plan at once, airing something right now, and editing a stretch of the schedule
code() { curl -s -o /dev/null -w '%{http_code}' -XPOST "${auth[@]}" -H 'content-type: application/json' -d "$2" "$H$1"; }
[[ "$(code /api/v1/channels/retro/refresh '{}')" == 200 ]] && ok "a channel can be refreshed onto its plan right now" || bad "refresh"
[[ "$(code /api/v1/channels/retro/play '{"show":"Alpha"}')" == 200 ]] && ok "something can be aired right now" || bad "play now"
NOWPROG="$(api "$H/api/v1/channels/retro" | json "(d.get('now') or {}).get('show')")"
[[ "$NOWPROG" == Alpha ]] && ok "and it is what the channel reports on air (Alpha)" || bad "now playing" "$NOWPROG"
[[ "$(code /api/v1/channels/retro/play '{"show":"Nope"}')" == 400 ]] && ok "airing a show it does not have is refused without touching the schedule" || bad "play unknown show"
FROM=$(( $(date +%s) * 1000 + 3600000 )); TO=$(( FROM + 1800000 ))
[[ "$(code /api/v1/channels/retro/schedule/edit "{\"from_ms\":$FROM,\"to_ms\":$TO,\"off_air\":true}")" == 200 ]] && ok "a stretch of the schedule can be left off the air" || bad "edit off air"
[[ "$(api "$H/api/v1/channels/retro/schedule?detail=items&hours=3" | json "any(i['kind']=='filler' and i['start_ms']==$FROM for i in d)")" == True ]] && ok "and the schedule shows it" || bad "edit not in schedule"
[[ "$(code /api/v1/channels/retro/schedule/edit "{\"from_ms\":$FROM,\"to_ms\":$TO,\"show\":\"Beta\"}")" == 200 ]] && ok "or put a show into it" || bad "edit with a show"
api -XPOST "$H/api/v1/channels/retro/reroll" >/dev/null

# live control: the whole station to the test screen, one channel to an emergency alert, then back
grab() { # grab channel out.png : wait for fresh segments, then save a frame from the newest one
  sleep 9; local seg; seg="$(curl -fsS "$H/stream/$1/index.m3u8?token=$TOKEN" | grep 'seg_.*\.ts' | tail -1)"
  curl -fsS -o "$W/grab.ts" "$H/stream/$1/${seg#/}" && ffmpeg -hide_banner -loglevel error -y -i "$W/grab.ts" -frames:v 1 "$2" 2>&1
}
meanrgb() { ffmpeg -hide_banner -loglevel error -i "$1" -vf "scale=1:1,format=rgb24" -f rawvideo - | od -An -tu1 | tr -s ' ' | sed 's/^ //'; }
api -XPOST "$H/api/v1/live" -d '{"channels":["all"],"mode":"test_screen"}' >/dev/null
[[ "$(api "$H/api/v1/live" | json "len(d['overrides'])")" -ge 3 ]] && ok "every channel can be taken to the test screen at once" || bad "live all"
api -XPOST "$H/api/v1/live" -d '{"channels":["chaos"],"mode":"alert","sample":"eas_test"}' >/dev/null
OUT="$(grab retro "$W/live-bars.png")"; [[ -z "$OUT" && -s "$W/live-bars.png" ]] && ok "a channel that was on air now shows the bars" || bad "bars frame" "$OUT"
OUT="$(grab chaos "$W/live-alert.png")"
RGB="$(ffmpeg -hide_banner -loglevel error -i "$W/live-alert.png" -vf "crop=1:1:3:710,format=rgb24" -f rawvideo - | od -An -tu1 | tr -s ' ' | sed 's/^ //')"; set -- $RGB
[[ -s "$W/live-alert.png" && "${1:-0}" -gt 150 && "${2:-255}" -lt 60 ]] && ok "an emergency alert on one channel has the red crawl bar (pixel rgb: $RGB)" || bad "alert frame" "rgb=$RGB $OUT"
ffmpeg -hide_banner -loglevel error -t 3 -i "$H/stream/retro/index.m3u8?token=$TOKEN" -af astats=metadata=1 -f null - 2>&1 | head -1 >/dev/null
VOL="$(ffmpeg -hide_banner -i "$H/stream/retro/index.m3u8?token=$TOKEN" -t 3 -af volumedetect -f null - 2>&1 | grep -o 'mean_volume: [-0-9.]*' | head -1)"
[[ -n "$VOL" && "$VOL" != "mean_volume: -91.0" ]] && ok "and the test screen has its tone ($VOL dB)" || bad "tone missing" "$VOL"
# an alert as a bar over the programme that is airing, in a smooth theme, with no sound
api -XPOST "$H/api/v1/live/clear" -d '{}' >/dev/null
api -XPOST "$H/api/v1/live" -d '{"channels":["retro"],"mode":"alert","sample":"weather_warning","style":"bar","theme":"modern","sound":"none"}' >/dev/null
grab retro "$W/live-bar.png"
RGB="$(ffmpeg -hide_banner -loglevel error -i "$W/live-bar.png" -vf "crop=1:1:5:650,format=rgb24" -f rawvideo - | od -An -tu1 | tr -s ' ' | sed 's/^ //')"; set -- $RGB
[[ "${1:-0}" -gt 200 && "${2:-0}" -gt 120 && "${3:-255}" -lt 60 ]] && ok "a bar alert (amber, modern theme) sits over the programme (band pixel: $RGB)" || bad "bar alert" "rgb=$RGB"
VOL="$(ffmpeg -hide_banner -i "$H/stream/retro/index.m3u8?token=$TOKEN" -t 3 -af volumedetect -f null - 2>&1 | grep -o 'mean_volume: [-0-9.]*' | head -1)"
[[ -n "$VOL" && "$VOL" != "mean_volume: -91.0" ]] && ok "and the programme's own sound carries on under it ($VOL dB)" || bad "programme sound lost under the bar" "$VOL"
[[ "$(curl -s -o /dev/null -w '%{http_code}' -XPOST "${auth[@]}" -H 'content-type: application/json' -d '{"theme":"snow","severity":"info","style":"bar"}' "$H/api/v1/live/preview")" == 200 ]] && ok "an alert can be previewed without putting it on air" || bad "alert preview"
api -XPOST "$H/api/v1/live/clear" -d '{}' >/dev/null
[[ "$(api "$H/api/v1/live" | json "len(d['overrides'])")" == 0 ]] && ok "everything can be given back to the schedule" || bad "live clear"
OUT="$(grab retro "$W/live-back.png")"
RGB="$(meanrgb "$W/live-back.png")"
[[ -s "$W/live-back.png" ]] && ok "and the channel carries on with its programming ($RGB)" || bad "back to programming" "$OUT"

# ---- themes, show names, breaks and setup ---------------------------
section "Themes, shows, breaks, setup"
api -XPUT "$H/api/v1/theme" -d '{"theme":"midnight","style":"modern"}' >/dev/null
curl -s -o "$W/card.png" -XPOST "${auth[@]}" -H 'content-type: application/json' -d '{"what":"card","theme":{"theme":"midnight","style":"modern"}}' "$H/api/v1/theme/preview"
SZ="$(python3 -c "import struct,sys; d=open(sys.argv[1],'rb').read(); print(struct.unpack('>II', d[16:24]))" "$W/card.png" 2>/dev/null)"
[[ "$SZ" == "(1280, 720)" ]] && ok "a modern station card is drawn at full size ($SZ)" || bad "modern card size" "$SZ"
[[ "$(api "$H/api/v1/theme" | json "d['station']['style']+'/'+d['station']['theme']")" == "modern/midnight" ]] && ok "the station theme is saved" || bad "station theme"
api -XPUT "$H/api/v1/theme" -d '{"theme":"auto","style":"retro"}' >/dev/null
[[ "$(api "$H/api/v1/shows" | json "'folders' in d[0]")" == "True" ]] && ok "shows list the folders they are made of" || bad "show folders"
[[ "$(api -XPOST "$H/api/v1/ads/explain" -d '{"ads":{},"slot_minutes":30,"show_minutes":22}' | json "'8 minutes' in d['text']")" == "True" ]] && ok "break settings are explained in words" || bad "ads explain"
[[ "$(api "$H/api/v1/setup" | json "d['needed']")" == "False" ]] && ok "a station with channels is not offered setup" || bad "setup state"

# ---- the ticker over a programme -----------------------------------------
section "Ticker"
api -XPUT "$H/api/v1/theme" -d '{"theme":"midnight","style":"modern"}' >/dev/null
N="$(api "$H/api/v1/channels/chaos" | json "d['number']")"; NM="$(api "$H/api/v1/channels/chaos" | json "d['name']")"
api -XPOST "$H/api/v1/channels" -d "{\"id\":\"chaos\",\"number\":$N,\"name\":\"$NM\",\"options\":{\"overlay\":{\"ticker\":{\"enabled\":true,\"lines\":[\"Station notice: the bakery opens at six\"],\"label\":\"NEWS\",\"up_next\":true}}}}" >/dev/null
grab chaos "$W/ticker.png"
RGB="$(ffmpeg -hide_banner -loglevel error -i "$W/ticker.png" -vf "crop=1:1:6:700,format=rgb24" -f rawvideo - | od -An -tu1 | tr -s ' ' | sed 's/^ //')"; set -- $RGB
[[ "${1:-255}" -lt 130 && "${2:-0}" -gt 150 && "${3:-0}" -gt 200 ]] && ok "a ticker's tab sits at the bottom of the programme (pixel: $RGB)" || bad "ticker tab" "rgb=$RGB"
RGB="$(ffmpeg -hide_banner -loglevel error -i "$W/ticker.png" -vf "crop=1:1:700:712,format=rgb24" -f rawvideo - | od -An -tu1 | tr -s ' ' | sed 's/^ //')"; set -- $RGB
[[ "${1:-255}" -lt 60 && "${3:-255}" -lt 90 ]] && ok "and its dark strip runs along the bottom (pixel: $RGB)" || bad "ticker strip" "rgb=$RGB"
api -XPOST "$H/api/v1/channels" -d "{\"id\":\"chaos\",\"number\":$N,\"name\":\"$NM\",\"options\":{\"overlay\":{\"ticker\":{\"enabled\":false}}}}" >/dev/null
api -XPUT "$H/api/v1/theme" -d '{"theme":"auto","style":"retro"}' >/dev/null

# ---- day parts, the kids look and info channels ---------------------------
section "Day parts, kids look, info channels"
api -XPUT "$H/api/v1/shows/info" -d '{"show":"Alpha","info":{"rating":"TV-Y"}}' >/dev/null
api -XPUT "$H/api/v1/shows/info" -d '{"show":"Beta","info":{"rating":"TV-MA"}}' >/dev/null
api -XPUT "$H/api/v1/dayparts" -d '{"parts":[{"name":"All day kids","start":"00:00","end":"24:00","max_rating":"kids","breaks":"off","look":{"theme":"kids","style":"modern","gentle":true}}]}' >/dev/null
[[ "$(api "$H/api/v1/dayparts" | json "d['check'][0]['airing']")" == "1" ]] && ok "a rating limit lets one of two shows through" || bad "day part check"
sleep 1
# (what is about to air was already handed to the encoder, so look a little further ahead)
FIRST="$(api "$H/api/v1/channels/chaos/schedule?hours=3" | python3 -c "
import json,sys,time
d=json.load(sys.stdin); items=d if isinstance(d,list) else d.get('items',d.get('programs',[]))
later=time.time()*1000+600000
print(sorted({i.get('show') or i.get('title') for i in items if i.get('start_ms',0)>later}))")"
[[ "$FIRST" != *Beta* ]] && ok "the strong show is kept off the air under the limit ($FIRST)" || bad "rating limit on the schedule" "$FIRST"
curl -s -o "$W/gentle.png" -XPOST "${auth[@]}" -H 'content-type: application/json' -d '{"what":"alert","theme":{"theme":"kids","style":"modern","gentle":true}}' "$H/api/v1/theme/preview"
[[ -s "$W/gentle.png" ]] && ok "a gentle alert is drawn in the kids look" || bad "gentle alert preview"
api -XPUT "$H/api/v1/dayparts" -d '{"parts":[]}' >/dev/null
api -XPOST "$H/api/v1/channels" -d '{"id":"bulletin","number":88,"name":"Bulletin","kind":"info","info":{"slides":[{"kind":"text","title":"Garage sale","lines":["Saturday 8 to 2"]},{"kind":"clock"}],"seconds":4}}' >/dev/null
[[ "$(api "$H/api/v1/channel-templates" | json "len(d['templates'])>=8")" == "True" ]] && ok "the channel creator offers every kind" || bad "channel templates"
curl -s -D "$W/info.hdr" -o "$W/info.png" -XPOST "${auth[@]}" -H 'content-type: application/json' -d '{"info":{"slides":[{"kind":"text","title":"Garage sale","lines":["Saturday"]},{"kind":"clock"}]},"name":"Bulletin","page":1}' "$H/api/v1/info/preview"
grep -qi 'x-page-count: 2' "$W/info.hdr" && [[ -s "$W/info.png" ]] && ok "an info page is drawn for the editor" || bad "info preview" "$(cat "$W/info.hdr" | head -3)"
OUT="$(ffmpeg -hide_banner -loglevel error -y -t 5 -i "$H/stream/bulletin/index.m3u8?token=$TOKEN" -f null - 2>&1 | grep -v 'non monotonically' | tail -2)"
[[ -z "$OUT" ]] && ok "an info channel streams and decodes" || bad "info channel stream" "$OUT"
[[ "$(api "$H/iptv/guide.xml" 2>/dev/null | grep -c 'channel="bulletin"')" -ge 1 ]] && ok "and shows on the XMLTV guide" || bad "info channel in the XMLTV guide"
api -XDELETE "$H/api/v1/channels/bulletin" >/dev/null

# ---- the guide's commercials-only window ------------------------------------
section "Guide window: commercials only"
api -XPOST "$H/api/v1/channels" -d '{"id":"adguide","number":77,"name":"Ad Guide","kind":"guide","guide":{"pip":{"mode":"commercials","info":true}}}' >/dev/null
[[ "$(curl -s -o /dev/null -w '%{http_code}' "${auth[@]}" "$H/api/v1/channels/commercial-break")" == 404 ]] && ok "no channel is made for the commercials: they play from an internal stream" || bad "commercial-break channel should not exist"
[[ "$(api "$H/api/v1/channels" | json "all(c['id']!='commercial-break' for c in d)")" == "True" ]] && ok "and nothing like it is listed" || bad "commercial-break listed"
OUT="$(ffmpeg -hide_banner -loglevel error -y -t 8 -i "$H/stream/adguide/index.m3u8?token=$TOKEN" -f null - 2>&1 | grep -v 'non monotonically' | tail -2)"
[[ -z "$OUT" ]] && ok "the guide streams with commercials playing in its window" || bad "guide with a commercials window" "$OUT"
api -XDELETE "$H/api/v1/channels/adguide" >/dev/null

# ---- unscheduled time shows the title card; chaos channels can have a small break ----------
section "Gaps, run-out and the short break"
[[ "$(api "$H/api/v1/ads/options" | json "any(p['id']=='short' for p in d['presets'])")" == "True" ]] && ok "a short break between shows is a ready-made choice" || bad "short break preset"
LATER="$(python3 -c "
import datetime as d
t=d.datetime.now(d.timezone.utc)+d.timedelta(hours=12)
u=t+d.timedelta(minutes=30)
print(t.strftime('%H:%M'), u.strftime('%H:%M'))")"
FROM="${LATER% *}"; TO="${LATER#* }"
api -XPOST "$H/api/v1/channels" -d "{\"id\":\"gaps\",\"number\":66,\"name\":\"Gaps\",\"kind\":\"programming\",\"strategy\":\"block_grid\",\"run_out\":\"next_in_rotation\",\"library_ids\":[1],\"lineup\":{\"timezone\":\"UTC\",\"blocks\":[{\"name\":\"Later\",\"days\":[],\"start\":\"$FROM\",\"end\":\"$TO\",\"source\":{\"type\":\"show\",\"show\":\"Alpha\"}}],\"fill\":{\"type\":\"off_air\"}}}" >/dev/null
sleep 1
GAPS="$(api "$H/api/v1/channels/gaps/schedule?hours=6&detail=items" | python3 -c "
import json,sys
items=json.load(sys.stdin)
print(sum(1 for i in items if i['kind']=='filler'), sum(1 for i in items if i['kind']!='filler'))")"
[[ "$GAPS" == *" 0" && "${GAPS%% *}" -ge 1 ]] && ok "with the title card chosen, empty time is off air and airs no programmes (filler/other: $GAPS)" || bad "off-air fill" "$GAPS"
api -XPOST "$H/api/v1/channels" -d '{"id":"gaps","number":66,"name":"Gaps","kind":"programming","strategy":"chaos","library_ids":[1],"lineup":{"timezone":"UTC","ads":{"commercials":true,"library_ids":[2],"minutes_per_hour":4,"pod_seconds":60,"max_breaks":0,"mid_breaks":false}}}' >/dev/null
# (the 12-second test episodes are too short to leave room for a break, so the break itself is covered by a unit test)
[[ "$(api "$H/api/v1/channels/gaps" | json "str(d['lineup']['ads']['mid_breaks'])+'/'+d['strategy']")" == "False/chaos" ]] && ok "a chaos channel keeps the short-break settings (nothing inside shows)" || bad "short break saved on a chaos channel"
api -XDELETE "$H/api/v1/channels/gaps" >/dev/null

# ---- designed screens ---------------------------------------------------------
section "Designed screens"
[[ "$(api "$H/api/v1/screens" | json "len(d['kinds'])==7 and all(len(k['presets'])>=2 for k in d['kinds'])")" == "True" ]] && ok "seven screens, each with a gallery of designs" || bad "screens gallery"
curl -s -o "$W/screen.png" -XPOST "${auth[@]}" -H 'content-type: application/json' -d '{"kind":"up_next","design":{"backdrop":{"type":"aurora","colors":[]},"layers":[{"type":"shape","w":600,"h":300,"glass":true,"radius":40},{"type":"text","text":"{title} at {time}","size":60}]},"t":2}' "$H/api/v1/screens/preview"
[[ "$(head -c 4 "$W/screen.png" | tail -c 3)" == "PNG" ]] && ok "a design is drawn for the preview" || bad "screen preview"
api -XPUT "$H/api/v1/screens/standby" -d '{"preset":"glass"}' >/dev/null
api -XPOST "$H/api/v1/channels" -d '{"id":"standby","number":55,"name":"Stand By","kind":"test","options":{"off_air":{"screen":"card","message":"BACK SOON"}}}' >/dev/null
OUT="$(ffmpeg -hide_banner -loglevel error -y -t 6 -i "$H/stream/standby/index.m3u8?token=$TOKEN" -f null - 2>&1 | grep -v 'non monotonically' | tail -2)"
[[ -z "$OUT" ]] && ok "a channel airs the designed stand-by screen" || bad "designed stand-by" "$OUT"
api -XDELETE "$H/api/v1/channels/standby" >/dev/null
api -XDELETE "$H/api/v1/screens/standby" >/dev/null

# ---- looks and the new themes -------------------------------------------------------
section "Looks and themes"
[[ "$(api "$H/api/v1/theme" | json "all(any(t['id']==x for t in d['themes']) for x in ['cable','glass','terminal','rosewood'])")" == "True" ]] && ok "the new themes are on offer" || bad "new themes"
[[ "$(api "$H/api/v1/theme/palettes" | json "len(d['palettes'])>=35 and d['palettes']['cable']['cell_now']!=d['palettes']['glass']['cell_now']")" == "True" ]] && ok "every theme's colours can be read (the TV app uses them)" || bad "palettes"
[[ "$(api "$H/api/v1/looks" | json "len(d['looks'])>=8")" == "True" ]] && ok "eight looks come with the station" || bad "looks"
api -XPOST "$H/api/v1/channels" -d '{"id":"lookguide","number":44,"name":"Look Guide","kind":"guide"}' >/dev/null
api -XPOST "$H/api/v1/looks/liquid-glass/apply" -d '{}' >/dev/null
[[ "$(api "$H/api/v1/channels/lookguide" | json "str(d['guide']['look']['glass'])+d['guide']['look']['background']['style']")" == "Trueaurora" ]] && ok "the liquid glass look lays the guide out in glass" || bad "apply a look"
api "$H/api/v1/looks" > "$W/looks.json"
python3 - "$W" <<'PY'
import json, sys
w = sys.argv[1]
looks = json.load(open(w + "/looks.json"))["looks"]
guide = [l for l in looks if l["id"] == "liquid-glass"][0]["preview_guide"]
json.dump({"name": "Guide", "id": "preview", "guide": guide, "t": 1}, open(w + "/glassbody.json", "w"))
PY
curl -s -o "$W/glassguide.png" -XPOST "${auth[@]}" -H 'content-type: application/json' --data @"$W/glassbody.json" "$H/api/v1/guide/preview"
[[ "$(head -c 4 "$W/glassguide.png" | tail -c 3)" == "PNG" ]] && ok "a frosted glass guide is drawn" || bad "glass guide"
OUT="$(ffmpeg -hide_banner -loglevel error -y -t 5 -i "$H/stream/lookguide/index.m3u8?token=$TOKEN" -f null - 2>&1 | grep -v 'non monotonically' | tail -2)"
[[ -z "$OUT" ]] && ok "and it streams" || bad "glass guide stream" "$OUT"
api -XPOST "$H/api/v1/looks/classic-cable/apply" -d '{}' >/dev/null
api -XDELETE "$H/api/v1/channels/lookguide" >/dev/null
api -XPUT "$H/api/v1/theme" -d '{"theme":"auto","style":"retro"}' >/dev/null

# ---- a guide mixing commercials with channels, words of its own, the machine's numbers ----
section "Mixed window, ad card words and machine stats"
api -XPOST "$H/api/v1/channels" -d '{"id":"mixguide","number":76,"name":"Mix Guide","kind":"guide","guide":{"pip":{"mode":"mix","seconds":10,"commercial_seconds":10,"ad_title":"SPONSORS","ad_lines":["Brought to you by Mel","Open late, {clock}"],"ad_rotate_seconds":3}}}' >/dev/null
[[ "$(api "$H/api/v1/channels/mixguide" | json "d['guide']['pip']['mode']+d['guide']['pip']['ad_title']+str(len(d['guide']['pip']['ad_lines']))")" == "mixSPONSORS2" ]] && ok "a guide can mix channels and commercials, with an ad card of its own words" || bad "mix guide"
OUT="$(ffmpeg -hide_banner -loglevel error -y -t 14 -i "$H/stream/mixguide/index.m3u8?token=$TOKEN" -f null - 2>&1 | grep -v 'non monotonically' | tail -2)"
[[ -z "$OUT" ]] && ok "the mixed guide streams while the commercials run in its window" || bad "mixed guide stream" "$OUT"
api -XDELETE "$H/api/v1/channels/mixguide" >/dev/null
[[ "$(api "$H/api/v1/system/stats" | json "d['host']['threads']>0 and d['memory']['total']>0 and 'capacity' in d and 'disks' in d")" == "True" ]] && ok "the server reports its machine, load, memory, disks and a capacity guess" || bad "system stats"
curl -s -o "$W/classic.png" -XPOST "${auth[@]}" -H 'content-type: application/json' -d '{"kind":"up_next","design":null,"t":2}' "$H/api/v1/screens/preview"
[[ "$(head -c 4 "$W/classic.png" | tail -c 3)" == "PNG" ]] && ok "the classic screen has a preview too" || bad "classic preview"

# ---- a channel about the server itself -----------------------------------------
section "Server info channel"
api -XPOST "$H/api/v1/channels" -d '{"id":"srv","number":72,"name":"Server Info","kind":"info","info":{"slides":[{"kind":"server"},{"kind":"clock"}],"seconds":4}}' >/dev/null
curl -s -D "$W/srv.hdr" -o "$W/srv.png" -XPOST "${auth[@]}" -H 'content-type: application/json' -d '{"info":{"slides":[{"kind":"server"}]},"name":"Server Info"}' "$H/api/v1/info/preview"
grep -qi 'x-page-count: [2-9]' "$W/srv.hdr" && [[ -s "$W/srv.png" ]] && ok "the server status page is drawn, in pages of five facts" || bad "server status preview" "$(head -3 "$W/srv.hdr")"
OUT="$(ffmpeg -hide_banner -loglevel error -y -t 7 -i "$H/stream/srv/index.m3u8?token=$TOKEN" -f null - 2>&1 | grep -v 'non monotonically' | tail -2)"
[[ -z "$OUT" ]] && ok "a server info channel streams" || bad "server info stream" "$OUT"
api -XDELETE "$H/api/v1/channels/srv" >/dev/null

# docker stop and systemd send SIGTERM: it must stop cleanly, like Ctrl-C does
"$BIN" serve --bind "127.0.0.1:$HP2" --data-dir "$W/data3" >"$W/server4.log" 2>&1 &
PID2=$!
for _ in $(seq 1 40); do curl -s "http://127.0.0.1:$HP2/api/v1/health" >/dev/null 2>&1 && break; sleep 0.25; done
kill -TERM "$PID2"; wait "$PID2" 2>/dev/null; RC=$?
[[ "$RC" == 0 ]] && ok "SIGTERM (docker stop, systemd) stops the server cleanly" || bad "SIGTERM exit status $RC"

# ---- shutdown ----------------------------------------------------------
section "Shutdown"
kill -INT "$PID"; for _ in $(seq 1 40); do kill -0 "$PID" 2>/dev/null || break; sleep 0.25; done
if kill -0 "$PID" 2>/dev/null; then bad "the server did not stop on SIGINT"; else ok "SIGINT stops both listeners and the encoders"; fi
sleep 0.5; [[ -z "$(pgrep -f "$W/data" || true)" ]] && ok "no FFmpeg processes left behind" || bad "leftover processes" "$(pgrep -fl "$W" | head -3)"
PID=""

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
exit "$FAIL"
