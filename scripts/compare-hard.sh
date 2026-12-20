#!/bin/zsh
# Real browser tasks with plan-ahead off and on (one build): time, model looks, right answer, and whether it cleaned up after itself.
#   scripts/compare-hard.sh [app]     at most 10 minutes; uses the mouse, so only while nobody is at the Mac. Set OUT for a results file.
# Uses Safari, not the user's own browser, so their tabs can't be closed by mistake. Leftovers are counted, then closed here:
# only tabs on the sites used that weren't open before, and only TextEdit documents that weren't there before.
# SWITCH=ALTITUDE_SETTLE compares the waiting rule before each look instead.
SWITCH=${SWITCH:-ALTITUDE_PLAN_AHEAD}; NAME=${${SWITCH#ALTITUDE_}:l}
APP=${1:-$HOME/Applications/Daedalus.app}; LOG=~/Library/Logs/Altitude.log; END=$(($(date +%s) + 600))
osa() { perl -e 'alarm 12; exec @ARGV' osascript "$@" 2>/dev/null; }
quit() { osa -e 'tell application id "dev.altitude.Altitude" to quit'; for i in {1..30}; do pgrep -x Daedalus >/dev/null || return; sleep 0.1; done; }
docs() { osa -e 'tell application "TextEdit" to get name of documents'; }
tabs() { osa -e 'set o to ""' -e 'tell application "Safari"' -e 'repeat with w in windows' -e 'repeat with t in tabs of w' -e 'set u to ""' -e 'try' -e 'set u to URL of t' -e 'end try' -e 'if u is missing value then set u to ""' -e 'set o to o & u & linefeed' -e 'end repeat' -e 'end repeat' -e 'end tell' -e 'return o' | grep -E 'wikipedia|github|ycombinator|google\.|duckduckgo|bing\.'; }
sweep() {
  osa - "$TABS0" <<'A' >/dev/null
on run argv
  set old to item 1 of argv
  tell application "Safari"
    repeat with w in windows
      repeat with i from (count tabs of w) to 1 by -1
        try
          set u to URL of tab i of w
          if old does not contain u then
            repeat with s in {"wikipedia", "github", "ycombinator", "google.", "duckduckgo", "bing."}
              if u contains s then
                close tab i of w
                exit repeat
              end if
            end repeat
          end if
        end try
      end repeat
    end repeat
  end tell
end run
A
  osa - "$DOCS0" <<'A' >/dev/null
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
DOCS0=$(docs) || { echo "can't control TextEdit (macOS permission)"; exit 1; }
osa -e 'tell application "Safari" to count windows' >/dev/null || { echo "can't control Safari (macOS permission)"; exit 1; }
TABS0=$(tabs)
run() {   # mode name cap request; the answer check is check_<name>, given the new log lines
  [ $(($(date +%s) + 25)) -gt $END ] && { echo "$NAME=$1 $2 skipped: 10 minutes are up"; return; }
  local start=$(wc -l < $LOG) cap=$3 left=$((END - $(date +%s))); [ $left -lt $cap ] && cap=$left
  quit; open -n --env $SWITCH=$1 "$APP" --args --run "$4"
  local t0=$(date +%s)
  while [ $(($(date +%s) - t0)) -lt $cap ]; do sleep 0.5; tail -n +$((start + 1)) $LOG | grep -qE '^[0-9.]+ (done\(|confirm\(|error\(|status\("Stopped)' && break; done
  sleep 1.5; local part=$(tail -n +$((start + 1)) $LOG); quit
  local secs=$(echo $part | awk '/ working\(true\)/ && !a {a=$1} / done\(/ && !b {b=$1} END {if (a && b) printf "%.1f", b-a; else print "unfinished"}')
  local answer=$(check_$2 "$part" && echo right || echo WRONG)
  [ $2 = heights ] && echo "   document: $(osa -e 'tell application "TextEdit" to get text of document 1' | tr '\n\r' '||')"
  local left_tabs=$(tabs | grep -vxF "${TABS0:-none}" | grep -c .)
  local line="$NAME=$1 $2 secs=$secs looks=$(echo $part | grep -c ' usage(') answer=$answer tabs-left=$left_tabs$(echo $part | grep -q Resuming && echo ' USER-TOUCHED')"
  echo $line; [ -n "$OUT" ] && { echo $line >> $OUT; echo "== $line\n$part" >> $OUT.log; }
  sweep
}
said() { echo "$1" | grep -E '^[0-9.]+ (say|done)\('; }
check_heights() { local d=$(osa -e 'tell application "TextEdit" to get text of document 1'); echo "$d" | grep -q 330 && echo "$d" | grep -q 634 && echo "$d" | grep -qE '38[01]|443'; }   # roof 380 or 381, tip 443
check_release() { said "$1" | grep -qF "${RELEASE#v}"; }
check_news() { said "$1" | python3 -c '
import sys, json, re, urllib.request as u
said = set(re.findall(r"[a-z0-9]{3,}", sys.stdin.read().lower()))
get = lambda p: json.load(u.urlopen("https://hacker-news.firebaseio.com/v0/" + p, timeout=8))
for i in get("topstories.json")[:4]:
    w = set(re.findall(r"[a-z0-9]{3,}", get(f"item/{i}.json")["title"].lower()))
    if w and len(w & said) >= 0.7 * len(w): sys.exit(0)
sys.exit(1)'; }
RELEASE=$(gh api repos/ggml-org/whisper.cpp/releases/latest --jq .tag_name)
H="Use Safari for this. Look up on Wikipedia how tall the Eiffel Tower, the Tokyo Skytree and the Empire State Building are, in meters. Write the three names and heights in a new TextEdit document, one per line. Then close the Safari tabs you opened, and leave the document open."
G="Use Safari for this. Find the whisper.cpp project on GitHub, open its Releases page, and tell me the newest version number and one thing that changed in it. Then close the Safari tab you opened."
N="Use Safari for this. Go to Hacker News, open the comments of the top story, and tell me the story's title and what the first comment says. Then close the Safari tabs you opened."
# TASKS="heights heights" picks tasks; the order of off and on alternates.
m=0
for t in ${=TASKS:-release heights news}; do
  for p in $m $((1 - m)); do
    case $t in release) run $p release 110 "$G";; heights) run $p heights 170 "$H";; news) run $p news 90 "$N";; esac
  done
  m=$((1 - m))
done
