#!/bin/bash
# Runs on a GitHub Mac. Tests the Mac app from a draft release, then adds a DMG to that draft.
set -euo pipefail
V="$1"
[[ "$V" =~ ^2\.[0-9]+\.[0-9]+$ ]] || { echo "Unexpected version: $V"; exit 1; }
NAME="Song2BB Studio 2"; PROGRAM="Song2BB-Studio-2"
WORK="$PWD/work"; OUT="$PWD/results"; mkdir -p "$WORK" "$OUT"
say(){ echo; echo "== $1"; }
unpack(){ rm -rf "$2"; mkdir -p "$2"; ditto -x -k "$1" "$2"; }
marker(){ /usr/bin/plutil -extract version raw -o - "$1/Contents/Resources/release.json"; }

say "This Mac"; sw_vers; uname -m; sysctl -n machdep.cpu.brand_string

say "Download the draft"
gh release download "v$V" --dir "$WORK/draft" --pattern "*-Mac*.zip" --pattern "studio2.*"
ZIP="$WORK/draft/Song2BB-Studio-$V-Mac.zip"
python3 - "$WORK/draft" "$V" <<'PY'
import hashlib,json,pathlib,sys
folder=pathlib.Path(sys.argv[1]);feed=json.loads((folder/'studio2.json').read_text());assert feed['version']==sys.argv[2]
for part in ('full','update'):
    a=feed['platforms']['mac'].get(part)
    if a:
        data=(folder/a['name']).read_bytes();assert len(data)==a['size'] and hashlib.sha256(data).hexdigest()==a['sha256'],a['name'];print('Checksum matches:',a['name'])
PY

say "Unpack and check the signature"
unpack "$ZIP" "$WORK/new"; APP="$WORK/new/$NAME.app"
codesign --verify --deep --strict --verbose=1 "$APP"
[ "$(marker "$APP")" = "$V" ]
[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")" = "$V" ]
# Expected to say "rejected" until the app has an Apple certificate.
spctl --assess --type execute --verbose "$APP" 2>&1 | tee "$OUT/gatekeeper.txt" || true

# The same settings that the app gives its engine. See Engine.cs.
R="$APP/Contents/Resources"
engine(){ (cd "$R" && env PYTHONUTF8=1 PYTHONNOUSERSITE=1 PATH="$R/tools:$R/tools/bin:$PATH" HF_HUB_CACHE="$R/models" HF_HUB_OFFLINE=1 \
  SONG2BB_MODELS="$HOME/Library/Application Support/BeatBuddyAI/Models" SSL_CERT_FILE="$R/runtime/lib/python3.11/site-packages/certifi/cacert.pem" \
  FONTCONFIG_FILE="$R/tools/fonts.conf" NUMBA_CACHE_DIR="$WORK/numba" SONG2BB_NAME_FOLDER=1 "$R/runtime/bin/python3" -B -u "$@"); }

say "Bundled tools"
for t in "tools/node --version" "tools/bin/ffmpeg -version" "tools/bin/ffprobe -version" "tools/bin/pdftotext -v" "tools/bin/pdftoppm -v"; do
  "$R/${t%% *}" ${t#* } 2>&1 | head -1; done

say "Set up the models"
engine -m setup_models enhanced

say "Make a test song: 24 seconds of simple drums"
engine - "$WORK/Test song.wav" <<'PY'
import sys
import numpy as np,soundfile as sf
rate=44100;out=np.zeros(rate*24);noise=np.random.default_rng(1)
def add(at,sound):
    i=int(at*rate);n=min(len(sound),len(out)-i)
    if n>0:out[i:i+n]+=sound[:n]
t=np.arange(int(.3*rate))/rate
kick=np.sin(2*np.pi*(50*t+18*(1-np.exp(-t*30))/3))*np.exp(-t*14)
snare=(.6*noise.normal(size=len(t))+.5*np.sin(2*np.pi*190*t))*np.exp(-t*22)
hat=np.diff(noise.normal(size=len(t)+1))*np.exp(-t*70)*.25
for beat in range(46):
    s=beat*.5;add(s,hat);add(s+.25,hat*.7);add(s,kick if beat%2==0 else snare)
sf.write(sys.argv[1],np.stack([out,out],1)/np.abs(out).max()*.8,rate)
PY

for mode in "fast:" "auto:ensemble phase5e restore-hits"; do
  say "Convert it: ${mode%%:*}"; mkdir -p "$WORK/${mode%%:*}/song"
  # shellcheck disable=SC2086
  time engine -m convert "$WORK/Test song.wav" "$WORK/${mode%%:*}/song" 1 cpu off Balanced ${mode#*:} 2>&1 | tee "$OUT/convert-${mode%%:*}.txt" | tail -4
  hits=$(find "$WORK/${mode%%:*}" -name '*.mid' | wc -l); echo "MIDI files: $hits"; [ "$hits" -gt 0 ]
done
find "$WORK/fast" "$WORK/auto" -name '*.mid' -exec cp {} "$OUT/" \; || true

say "Open the app from Applications"
rm -rf "/Applications/$NAME.app"; ditto "$APP" "/Applications/$NAME.app"; LIVE="/Applications/$NAME.app"
opened(){
  open -n "$LIVE"; sleep 25
  pgrep -f "$LIVE/Contents/MacOS/$PROGRAM" > /dev/null || { echo "The app closed by itself."; "$LIVE/Contents/MacOS/$PROGRAM" 2>&1 | head -40 & sleep 15; cp ~/Library/Logs/DiagnosticReports/*.ips "$OUT/" 2>/dev/null || true; exit 1; }
  screencapture -x "$OUT/$1.png" || true
  pkill -f "$LIVE/Contents/MacOS/$PROGRAM"; sleep 3; }
opened app
codesign --verify --deep --strict "$LIVE"; echo "Opening the app left it unchanged."

say "Update from the version before"
UPDATE="$WORK/draft/Song2BB-Studio-$V-Mac-Update.zip"
if [ -f "$UPDATE" ]; then
  BASE=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['platforms']['mac']['baseline'])" "$WORK/draft/studio2.json")
  gh release download "v$BASE" --dir "$WORK/base" --pattern "*-Mac.zip"
  unpack "$WORK/base/Song2BB-Studio-$BASE-Mac.zip" "$WORK/old"; rm -rf "$LIVE"; ditto "$WORK/old/$NAME.app" "$LIVE"
  # Stand in for GitHub. The app still checks the real signature.
  mkdir -p "$WORK/site/latest/download" "$WORK/site/download/v$V"; cp "$WORK/draft/studio2."* "$WORK/site/latest/download/"; cp "$UPDATE" "$WORK/site/download/v$V/"
  (cd "$WORK/site" && python3 -m http.server 8765 --bind 127.0.0.1 > /dev/null 2>&1) & SERVER=$!; sleep 2
  SONG2BB_UPDATE_SOURCE="http://127.0.0.1:8765/" "$LIVE/Contents/MacOS/$PROGRAM" --update | tee "$OUT/update.txt"; kill $SERVER
  [ "$(marker "$LIVE")" = "$V" ]
  codesign --verify --deep --strict "$LIVE"; diff -r "$APP" "$LIVE"; echo "The updated app is identical to a new download."
  opened updated
else echo "No update in this release, so there is nothing to test."; fi

say "Make the DMG"
DMG="$WORK/Song2BB-Studio-$V-Mac.dmg"; mkdir "$WORK/disk"; ditto "$APP" "$WORK/disk/$NAME.app"; ln -s /Applications "$WORK/disk/Applications"
for try in 1 2 3; do hdiutil create -volname "$NAME" -srcfolder "$WORK/disk" -fs HFS+ -format UDZO -ov "$DMG" && break; [ $try = 3 ] && exit 1; sleep 10; done
hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$WORK/mounted" > /dev/null
codesign --verify --deep --strict "$WORK/mounted/$NAME.app"; diff -r "$APP" "$WORK/mounted/$NAME.app"; hdiutil detach "$WORK/mounted" > /dev/null
shasum -a 256 "$DMG" | tee "$OUT/dmg.txt"
# Added last, so a draft has a DMG only if everything above passed.
gh release upload "v$V" "$DMG" --clobber
say "Everything passed"
