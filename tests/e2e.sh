#!/bin/bash
# End-to-end test of Discord PiP with a test source window (no Discord needed).
# - Runs on a separate copy of the app ("Discord PiP Test", com.dragangavric.discordpip.e2e), so it does not touch
#   the running real app or its settings; test settings are passed as arguments (NSArgumentDomain).
# - Needs Screen Recording and Accessibility permission for the process it is started from (Terminal/VS Code), and
#   Automation permission for it to control System Events (to switch apps in steps 6 and 7). It reads the test app's
#   log with `log show`, which needs an admin account. The screen must be unlocked.
# - For about 2 minutes test windows and a second PiP (top right on the main screen) appear, and in steps 6 and 7 the
#   focus moves between the test windows a few times and then back to the app that was in front.
set -u
cd "$(dirname "$0")/.."
if [ "$(swift -e 'import CoreGraphics; print((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false)' 2>/dev/null)" = true ]; then
  echo "FAIL: the screen is locked"; exit 1
fi
if ! id -Gn | tr ' ' '\n' | grep -qx admin; then
  echo "FAIL: the test reads the app's log with 'log show', which needs an admin account"; exit 1
fi
if ! osascript -e 'tell application "System Events" to get unix id of first process whose frontmost is true' >/dev/null 2>&1; then
  echo "FAIL: this terminal can't control System Events: allow it in System Settings → Privacy & Security → Automation"
  exit 1
fi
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
# Version 1.0 saved a hidden PiP (enabled = NO), so it stayed hidden after a relaunch: now it must be ignored
defaults write $DOM enabled -bool NO

cleanup() {
  pkill -f "$APPBIN" 2>/dev/null
  [ -n "${SRC_PID:-}" ] && kill $SRC_PID 2>/dev/null
  [ -n "${HELPER_PID:-}" ] && kill $HELPER_PID 2>/dev/null
  sleep 1
  defaults delete $DOM 2>/dev/null
}
trap cleanup EXIT

# The test window is parked at the left edge of the leftmost screen (away from the real Discord pop-out)
LEFT_UUID=$(swift -e 'import AppKit; let s = NSScreen.screens.min { $0.frame.minX < $1.frame.minX }!; let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value; print(CFUUIDCreateString(nil, CGDisplayCreateUUIDFromDisplayID(id)!.takeRetainedValue())!)' 2>/dev/null)

launch() { # crop top bottom left right parkMode
  "$APPBIN" -debugSourceTitle "PiP Test Source" -corner topRight -offsetX 16 -offsetY 16 -width 360 \
    -opacity 1 -clickThrough NO -screenUUID "" -parkScreenUUID "$LEFT_UUID" -parkMode "$5" \
    -cropTop "$1" -cropBottom "$2" -cropLeft "$3" -cropRight "$4" >>"$OUT/app.log" 2>&1 &
  sleep 4
}
stop_app() { pkill -f "$APPBIN"; sleep 1.5; }

# The test app's log lines (os_log) since the given time ("YYYY-MM-DD HH:MM:SS")
app_log_since() {
  /usr/bin/log show --start "$1" --style compact \
    --predicate "processIdentifier == ${APP_PID:-0} AND subsystem == \"com.dragangavric.discordpip\"" 2>/dev/null
}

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
$B/test_source 240 "PiP Test Source" 300 300 <&3 >"$OUT/src.log" 2>&1 &
SRC_PID=$!
sleep 1

# 1) no cropping: all four bars are visible
launch 0 0 0 0 off
check full "top=red bottom=green left=blue right=yellow center=gray"
if [ -n "$(pip_line)" ] && ! defaults read $DOM enabled >/dev/null 2>&1; then
  echo "OK   shown at launch (the old 'enabled' setting was ignored and removed)"
else
  echo "FAIL shown at launch (PiP missing, or the old 'enabled' setting is still saved)"; fail=1
fi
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
APP_PID=$(pgrep -f "$APPBIN" | head -1)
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

# 6) switching to the app (Dock icon, ⌘-Tab) while its focus is in the parked pop-out and its main window
#    ("<title> - Discord", listed in the Window menu like Discord's) can't be seen: the main window comes back
#    with the focus. Here the main window is minimized; on another desktop (which a test can't set up) macOS
#    likewise leaves the focus in the parked pop-out and nothing seems to happen.
#    The focus moves to the test windows (here and in step 7) and then back to the app that was in front.
front_pid() { osascript -e 'tell application "System Events" to get unix id of first process whose frontmost is true' 2>/dev/null; }
set_front() { osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $1) to true" >/dev/null 2>&1; }
main_line() { $B/find_window "PiP Test Source" | grep "| PiP Test Source - Discord$" | head -1; }
PREV_FRONT=$(front_pid)
echo "mainwin" >&3
sleep 1
set_front $SRC_PID
sleep 1
echo "keypopout" >&3
sleep 0.3
echo "minimain" >&3
sleep 1
before=$(wc -l <"$OUT/src.log")
focus_before=$(grep '^key: ' "$OUT/src.log" | tail -1)
main_before=$(main_line)
[ -n "$PREV_FRONT" ] && set_front $PREV_FRONT
sleep 1
since=$(date "+%Y-%m-%d %H:%M:%S")
set_front $SRC_PID
sleep 2
focus_after=$(tail -n +$((before + 1)) "$OUT/src.log" | grep '^key: ' | tail -1)
main_after=$(main_line)
echo "front: focus [$focus_before] -> [$focus_after]; main window [$main_before] -> [$main_after]"
if [ "$focus_before" = "key: PiP Test Source" ] && [ "$(echo "$main_before" | awk '{print $7}')" = 0 ] &&
   [ "$focus_after" = "key: PiP Test Source - Discord" ] && [ "$(echo "$main_after" | awk '{print $7}')" = 1 ]; then
  echo "OK   front (switching to the app shows its main window instead of focusing the parked pop-out)"
else
  echo "FAIL front"; fail=1
fi
if app_log_since "$since" | grep -q "shown via its Window menu item"; then
  echo "OK   front (via the Window menu, which also switches desktops)"
else
  echo "FAIL front (not via the Window menu)"; fail=1
fi

# 7) the app comes back to the front by itself, not because the user switched to it: macOS brings it back when the
#    app in front is hidden or quits (also after unlocking the screen, which a test can't do). Its minimized main
#    window must stay minimized. A helper app plays the app the user was working in.
rm -f "$OUT/helper.fifo"; mkfifo "$OUT/helper.fifo"
exec 4<>"$OUT/helper.fifo"
$B/test_source 60 "PiP Test Helper" 700 300 <&4 >"$OUT/helper.log" 2>&1 &
HELPER_PID=$!
sleep 1
echo "mainwin" >&4 # a regular app with a window
came_back() { # what: hide | quit
  echo "minimain" >&3 # the source's main window (shown in step 6) is minimized
  sleep 1
  echo "keypopout" >&3 # and the focus is in the parked pop-out
  sleep 0.5
  # (shown again first: the hide case leaves it hidden, and bringing it to the front may not show it, so it would
  # still count as hidden when it quits)
  osascript -e "tell application \"System Events\" to set visible of (first process whose unix id is $HELPER_PID) to true" >/dev/null 2>&1
  set_front $HELPER_PID
  sleep 1
  local since; since=$(date "+%Y-%m-%d %H:%M:%S")
  if [ "$1" = hide ]; then
    osascript -e "tell application \"System Events\" to set visible of (first process whose unix id is $HELPER_PID) to false" >/dev/null 2>&1
  else
    echo "quit" >&4
  fi
  sleep 2
  local front main log why; front=$(front_pid); main=$(main_line); log=$(app_log_since "$since")
  why="the app in front was hidden"; [ "$1" = quit ] && why="the app in front quit|after loginwindow"
  echo "came back ($1): front pid $front (source $SRC_PID); main window [$main]"
  echo "$log" | grep -E "came to the front|shown via" | sed 's/^/  log: /'
  if [ "$front" != "$SRC_PID" ]; then
    echo "FAIL came back ($1): macOS didn't bring the source back to the front"; fail=1
  elif [ "$(echo "$main" | awk '{print $7}')" = 0 ] && ! echo "$log" | grep -q "shown via" &&
       echo "$log" | grep -Eq "came to the front by itself \(($why)"; then
    echo "OK   came back ($1) (the minimized main window was left alone)"
  else
    echo "FAIL came back ($1)"; fail=1
  fi
}
came_back hide
came_back quit
echo "closemain" >&3
[ -n "$PREV_FRONT" ] && set_front $PREV_FRONT
sleep 1

# 8) like Mission Control, which shows the parked window as a smaller thumbnail on screen (here the same picture at
#    half the size) for a few seconds: it is still parked (not "taken out by the user"), nothing moves it, and the
#    capture keeps its size
hw=$(( (pw + 1) / 2 )); hh=$(( (ph + 1) / 2 )) # the thumbnail's size (half the parked size, rounded)
since=$(date "+%Y-%m-%d %H:%M:%S")
echo "pullout" >&3
sleep 3
src_pulled=$(src_line)
echo "putback" >&3
for _ in $(seq 1 8); do # the app sees it at its next check (once per second)
  sleep 0.5
  log7=$(app_log_since "$since")
  echo "$log7" | grep -q "came back by itself" && break
done
src_back=$(src_line); echo "transient: pulled out [$src_pulled], put back [$src_back]"
if [ "$(echo "$src_pulled" | awk '{print $4}')" = "$hw" ] && [ "$(echo "$src_back" | awk '{print $2, $4}')" = "$(echo "$src_parked" | awk '{print $2, $4}')" ] &&
   echo "$log7" | grep -q "came back by itself" && ! echo "$log7" | grep -q "taken out" && ! echo "$log7" | grep -q " is now "; then
  echo "OK   transient (still parked after a brief pull-out; capture size unchanged)"
else
  echo "FAIL transient"; fail=1
fi

# 9) the same, but it stays out longer than the app waits (10 s): it's taken out (left where it is), while the capture
#    still keeps its size as long as it looks like a thumbnail; when it's put back where it was parked, it's parked again
since=$(date "+%Y-%m-%d %H:%M:%S")
echo "pullout" >&3
sleep 8
early=$(app_log_since "$since" | grep -c "taken out")
for _ in $(seq 1 12); do # taken out ~10-12 s after the pull-out (the app checks once per second)
  log_out=$(app_log_since "$since")
  echo "$log_out" | grep -q "taken out, not parked again" && break
  sleep 0.5
done
sleep 1.5 # one more round
src_pulled=$(src_line)
echo "putback" >&3
for _ in $(seq 1 8); do
  sleep 0.5
  app_log_since "$since" | grep -q "is back at its parked frame: parked again" && break
done
src_back=$(src_line); echo "longpull: pulled out [$src_pulled], put back [$src_back]"
if [ "$early" = 0 ] && [ "$(echo "$src_pulled" | awk '{print $4}')" = "$hw" ] && echo "$log_out" | grep -q "taken out, not parked again" &&
   ! app_log_since "$since" | grep -q " is now "; then
  echo "OK   longpull (taken out after staying on screen)"
else
  echo "FAIL longpull (not taken out)"; fail=1
fi
if [ "$(echo "$src_back" | awk '{print $2, $4}')" = "$(echo "$src_parked" | awk '{print $2, $4}')" ] &&
   app_log_since "$since" | grep -q "is back at its parked frame: parked again"; then
  echo "OK   readopt (parked again once it was put back)"
else
  echo "FAIL readopt"; fail=1
fi

# 10) the user drags the window onto the screen and resizes it (another shape, so not a thumbnail of it): taken out
#     at once, and the capture follows its size; put back where it was parked, it's parked again
since=$(date "+%Y-%m-%d %H:%M:%S")
echo "reshape" >&3
quick=0
end=$(( $(date +%s) + 4 )) # well before the 10 s a thumbnail is given (the app checks once per second)
while [ "$(date +%s)" -lt "$end" ]; do
  sleep 0.5
  if app_log_since "$since" | grep -q "taken out, not parked again"; then quick=1; break; fi
done
sleep 1.5 # one more round, for the capture
src_out=$(src_line)
log_out=$(app_log_since "$since")
echo "putback" >&3
for _ in $(seq 1 8); do
  sleep 0.5
  app_log_since "$since" | grep -q "is back at its parked frame: parked again" && break
done
src_back=$(src_line); echo "reshape: moved out [$src_out], put back [$src_back]"
if [ "$quick" = 1 ] && echo "$log_out" | grep -q " is now $(echo "$src_out" | awk '{print $4 "x" $5}') pt"; then
  echo "OK   reshape (taken out at once, the capture follows its size)"
else
  echo "FAIL reshape"; fail=1
fi
if [ "$(echo "$src_back" | awk '{print $2, $4}')" = "$(echo "$src_parked" | awk '{print $2, $4}')" ] &&
   app_log_since "$since" | grep -q "is back at its parked frame: parked again"; then
  echo "OK   readopt2 (parked again once it was put back)"
else
  echo "FAIL readopt2"; fail=1
fi

# 11) the user drags the window out of its parked spot (same size): taken out at once, not moved back
since=$(date "+%Y-%m-%d %H:%M:%S")
echo "move 320 320" >&3
sleep 1
for _ in $(seq 1 6); do
  app_log_since "$since" | grep -q "taken out, not parked again" && break
  sleep 0.5
done
sleep 1
src_out=$(src_line); echo "takeout: [$src_out]"
if echo "$src_out" | awk '{exit !($2 == 320)}' && app_log_since "$since" | grep -q "taken out, not parked again"; then
  echo "OK   takeout (stayed where the user put it)"
else
  echo "FAIL takeout"; fail=1
fi

# 12) quitting leaves a taken-out window where it is; a new launch parks it again (the source is still Stay On Top),
#     then a clean exit (SIGTERM) restores it
stop_app
src_left=$(src_line); echo "quit: [$src_left]"
if echo "$src_left" | awk '{exit !($2 == 320)}'; then echo "OK   quit (a taken-out window stays put)"; else echo "FAIL quit"; fail=1; fi
launch 0 0 0 0 edge
for _ in $(seq 1 16); do
  src_parked2=$(src_line)
  [ "$(echo "$src_parked2" | awk '{print $2}')" != 320 ] && break
  sleep 0.5
done
sleep 1
src_parked2=$(src_line); echo "park2: [$src_parked2]"
if echo "$src_parked2" | awk '{exit !($2 != 320)}'; then echo "OK   park2 (parked again after a relaunch)"; else echo "FAIL park2"; fail=1; fi
stop_app
src_back=$(src_line); echo "restore: [$src_back]"
if echo "$src_back" | awk '{exit !($2 == 320)}'; then echo "OK   restore (restored after exit)"; else echo "FAIL restore"; fail=1; fi

echo quit >&3
grep -q "debugSourceTitle" <(defaults read com.dragangavric.discordpip 2>/dev/null) && { echo "FAIL: debugSourceTitle found in the real app's settings"; fail=1; }
[ $fail = 0 ] && echo "ALL PASSED" || echo "FAILURES"
exit $fail
