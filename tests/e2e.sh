#!/bin/bash
# End-to-end test of Discord PiP with a test source window (no Discord needed).
# - Runs on a separate copy of the app ("Discord PiP Test", com.dragangavric.discordpip.e2e), so it does not touch
#   the running real app or its settings; test settings are passed as arguments (NSArgumentDomain).
# - Needs Screen Recording and Accessibility permission for the process it is started from (Terminal/VS Code).
# - For ~40 s a test window and a second PiP (top right on the main screen) appear.
set -u
cd "$(dirname "$0")/.."
B=build
OUT=${OUT:-$B/e2e}
TEST_APP="$OUT/Discord PiP Test.app"
APPBIN="$TEST_APP/Contents/MacOS/DiscordPiP"
DOM=com.dragangavric.discordpip.e2e
mkdir -p "$OUT"
fail=0

# Copy of the app with a different bundle ID and name
rm -rf "$TEST_APP"
ditto "$B/Discord PiP.app" "$TEST_APP"
plutil -replace CFBundleIdentifier -string "$DOM" "$TEST_APP/Contents/Info.plist"
plutil -replace CFBundleName -string "Discord PiP Test" "$TEST_APP/Contents/Info.plist"
plutil -replace CFBundleDisplayName -string "Discord PiP Test" "$TEST_APP/Contents/Info.plist"
codesign --force --sign - "$TEST_APP" 2>/dev/null
defaults delete $DOM 2>/dev/null

cleanup() {
  pkill -f "$APPBIN" 2>/dev/null
  [ -n "${SRC_PID:-}" ] && kill $SRC_PID 2>/dev/null
  sleep 1
  defaults delete $DOM 2>/dev/null
}
trap cleanup EXIT

# The test window is parked at the left edge of the leftmost screen (away from the real Discord pop-out)
LEFT_UUID=$(swift -e 'import AppKit; let s = NSScreen.screens.min { $0.frame.minX < $1.frame.minX }!; let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value; print(CFUUIDCreateString(nil, CGDisplayCreateUUIDFromDisplayID(id)!.takeRetainedValue())!)' 2>/dev/null)

launch() { # crop top bottom left right parkMode
  "$APPBIN" -debugSourceTitle "PiP Test Source" -enabled YES -corner topRight -offsetX 16 -offsetY 16 -width 360 \
    -opacity 1 -clickThrough NO -screenUUID "" -parkScreenUUID "$LEFT_UUID" -parkMode "$5" \
    -cropTop "$1" -cropBottom "$2" -cropLeft "$3" -cropRight "$4" >>"$OUT/app.log" 2>&1 &
  sleep 4
}
stop_app() { pkill -f "$APPBIN"; sleep 1.5; }

pip_line() { $B/find_window "Discord PiP Test" | grep "| Discord PiP Test | Discord PiP$" | awk '$4 > 100' | head -1; }
src_line() { $B/find_window "PiP Test Source" | grep "| PiP Test Source$" | head -1; }

check() { # name expected
  local line wid res
  line=$(pip_line)
  if [ -z "$line" ]; then echo "FAIL $1: PiP window not found"; fail=1; return; fi
  wid=$(echo "$line" | awk '{print $1}')
  screencapture -x -o -l "$wid" "$OUT/$1.png"
  res=$($B/check_pattern "$OUT/$1.png")
  echo "$1: window=[$line]"
  echo "$1: $res"
  if [[ "$res" == *"$2"* ]]; then echo "OK   $1"; else echo "FAIL $1 (expected: $2)"; fail=1; fi
}

rm -f "$OUT/src.fifo"; mkfifo "$OUT/src.fifo"
exec 3<>"$OUT/src.fifo"
$B/test_source 90 "PiP Test Source" 300 300 <&3 &
SRC_PID=$!
sleep 1

# 1) no cropping: all four bars are visible
launch 0 0 0 0 off
check full "top=red bottom=green left=blue right=yellow center=gray"
stop_app

# 2) crop exactly the bars: only the middle remains
launch 30 30 20 20 off
check cropped "top=gray bottom=gray left=gray right=gray center=gray"
stop_app

# 3) only the top bar cropped: the bottom is still green (orientation check)
launch 30 0 0 0 off
check croptop "top=gray bottom=green left=blue right=yellow"

# 4) the source is resized: the PiP follows the aspect ratio (600x300 -> 600/270 after cropping the top)
echo "resize 600 300" >&3
sleep 3
line=$(pip_line); echo "resize: [$line]"
w=$(echo "$line" | awk '{print $4}'); h=$(echo "$line" | awk '{print $5}')
ratio=$(echo "scale=3; $w / $h" | bc)
echo "resize: PiP ${w}x${h} ratio=$ratio (expected ~2.22)"
if [ "$(echo "$ratio > 2.15 && $ratio < 2.30" | bc)" = 1 ]; then echo "OK   resize"; else echo "FAIL resize"; fail=1; fi
check resized "top=gray bottom=green left=blue right=yellow"
stop_app

# 5) parking: while the source is not "Stay On Top" (layer 0) it must not be moved; after "ontop" it goes to
#    the left edge of the leftmost screen, 3 pt stay visible, and the PiP still shows the image
src_before=$(src_line); echo "park: source before: [$src_before]"
launch 0 0 0 0 edge
src_wait=$(src_line)
if [ "$(echo "$src_wait" | awk '{print $2}')" = "$(echo "$src_before" | awk '{print $2}')" ]; then
  echo "OK   waits for Stay On Top (not moved)"
else
  echo "FAIL moved before Stay On Top: [$src_wait]"; fail=1
fi
echo "ontop" >&3
# wait for parking (up to 8 s; the app checks once per second)
for _ in $(seq 1 16); do
  src_parked=$(src_line)
  [ "$(echo "$src_parked" | awk '{print $2}')" != "$(echo "$src_before" | awk '{print $2}')" ] && break
  sleep 0.5
done
sleep 1
src_parked=$(src_line); echo "park: source after: [$src_parked]"
read -r px py pw ph <<<"$(echo "$src_parked" | awk '{print $2, $3, $4, $5}')"
visible=$(swift -e "import CoreGraphics; var ids=[CGDirectDisplayID](repeating:0,count:16); var n:UInt32=0; CGGetActiveDisplayList(16,&ids,&n); let r=CGRect(x:$px,y:$py,width:$pw,height:$ph); var a=0.0; for i in ids.prefix(Int(n)) { let x=CGDisplayBounds(i).intersection(r); if !x.isNull { a += x.width*x.height } }; print(Int(a / Double($ph)))" 2>/dev/null)
echo "park: visible width ~${visible} pt"
if [ -n "$visible" ] && [ "$visible" -le 4 ]; then echo "OK   park (parked)"; else echo "FAIL park (not parked)"; fail=1; fi
sleep 1
check parked "top=red bottom=green left=blue right=yellow"

# 6) the user drags the window out of its parked spot: don't move it back
echo "move 300 300" >&3
sleep 3
src_out=$(src_line); echo "takeout: [$src_out]"
if echo "$src_out" | awk '{exit !($2 == 300)}'; then echo "OK   takeout (stayed where the user put it)"; else echo "FAIL takeout"; fail=1; fi

# 7) a new launch parks it again (the source is still Stay On Top), then a clean exit (SIGTERM) restores the window
stop_app
launch 0 0 0 0 edge
src_parked2=$(src_line); echo "park2: [$src_parked2]"
stop_app
src_back=$(src_line); echo "restore: [$src_back]"
if echo "$src_back" | awk '{exit !($2 == 300)}'; then echo "OK   restore (restored after exit)"; else echo "FAIL restore"; fail=1; fi

echo quit >&3
grep -q "debugSourceTitle" <(defaults read com.dragangavric.discordpip 2>/dev/null) && { echo "FAIL: debugSourceTitle found in the real app's settings"; fail=1; }
[ $fail = 0 ] && echo "ALL PASSED" || echo "FAILURES"
exit $fail
