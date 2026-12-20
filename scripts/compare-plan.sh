#!/bin/zsh
# Times the same tasks with plan-ahead off and on (one build), checking each result. Uses the mouse: only while nobody is at the Mac.
#   scripts/compare-plan.sh [rounds] [app]      one round takes about 1.5 minutes; results also go to $OUT if set
# Makes TextEdit documents and closes only those, unsaved. Quits Daedalus first; start it again afterwards.
ROUNDS=${1:-1}; APP=${2:-$HOME/Applications/Daedalus.app}; LOG=~/Library/Logs/Altitude.log
idle() { ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}'; }
osa() { perl -e 'alarm 10; exec @ARGV' osascript "$@" 2>/dev/null; }
quit() { osa -e 'tell application id "dev.altitude.Altitude" to quit'; for i in {1..30}; do pgrep -x Daedalus >/dev/null || return; sleep 0.1; done; }
docs() { osa -e 'tell application "TextEdit" to get name of documents'; }
newdoc() { osa -e "tell application \"TextEdit\"" -e "activate" -e "make new document with properties {text:\"$1\"}" -e "set bounds of window 1 to {300, 150, 900, 550}" -e "end tell" >/dev/null; sleep 1; }
cleanup() {   # close only documents that weren't there before
  osa - "$BEFORE" <<'A' >/dev/null
on run argv
  set old to ", " & (item 1 of argv) & ", "
  tell application "TextEdit"
    repeat with i from (count documents) to 1 by -1
      if old does not contain (", " & (name of document i) & ", ") then close document i saving no
    end repeat
  end tell
end run
A
}
pgrep -x "System Settings" >/dev/null && { echo "System Settings is open: close it first"; exit 1; }
BEFORE=$(docs) || { echo "can't control TextEdit (macOS permission)"; exit 1; }
run() {   # mode name request check
  local start=$(wc -l < $LOG)
  quit; open -n --env ALTITUDE_PLAN_AHEAD=$1 "$APP" --args --run "$3"
  for i in {1..80}; do sleep 0.5; tail -n +$((start + 1)) $LOG | grep -qE '^[0-9.]+ (done\(|confirm\(|error\(|status\("Stopped)' && break; done
  sleep 1.2
  local got=$(eval "$4") part=$(tail -n +$((start + 1)) $LOG)
  local secs=$(echo $part | awk '/ working\(true\)/ && !a {a=$1} / done\(/ && !b {b=$1} END {if (a && b) printf "%.1f", b-a; else print "none"}')
  local line="plan=$1 $2 secs=$secs looks=$(echo $part | grep -c ' usage(') result=$got$(echo $part | grep -q Resuming && echo ' USER-TOUCHED')"
  echo $line; [ -n "$OUT" ] && { echo $line >> $OUT; echo "== $line\n$part" >> $OUT.log; }
}
for r in $(seq $ROUNDS); do
  for m in $([ $((r % 2)) = 1 ] && echo 0 1 || echo 1 0); do
    newdoc "window test"
    run $m right-half "Put this window on the right half of the screen using the Window menu" '[ $(osa -e "tell application \"TextEdit\" to get item 1 of (get bounds of window 1)") -gt 500 ] && echo ok || echo WRONG'
    cleanup; newdoc "plain test"
    run $m plain-text "Make this document plain text" 'osa -e "tell application \"TextEdit\" to get font of text of document 1" | grep -qiE "menlo|monaco|courier|mono" && echo ok || echo WRONG'
    cleanup; newdoc "old one"
    run $m new-bold "Make a new TextEdit document, type hello world in it and make it bold" 'osa -e "tell application \"TextEdit\" to get (text of document 1) & (font of text of document 1)" | tr -d "\n" | grep -qi "hello world.*bold" && echo ok || echo WRONG'
    cleanup
    run $m displays "Open System Settings and go to the Displays page" 'osa -e "tell application \"System Settings\" to get name of window 1" | grep -q Displays && echo ok || echo WRONG'
    osa -e 'tell application "System Settings" to quit'; sleep 0.5
  done
done
quit
