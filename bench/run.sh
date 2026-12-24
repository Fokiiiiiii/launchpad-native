#!/bin/bash
set -u
mkdir -p "$OUT"
HERE="$(cd "$(dirname "$0")" && pwd)"
exec > >(tee "$OUT/summary.txt") 2>&1
sw_vers; sysctl -n machdep.cpu.brand_string hw.ncpu hw.memsize
system_profiler SPDisplaysDataType | sed -n 1,30p
du -sk "$APP" "$APP/Contents/MacOS/AppHost" "$APP/Contents/Resources"
stat -f '%z %N' "$APP/Contents/MacOS/AppHost"
bash "$HERE/fixtures.sh" 120
defaults write com.launchpadnative.app com.launchpadnative.app.hasCompletedOnboarding -bool true
defaults write com.launchpadnative.app com.launchpadnative.app.lastShownWhatsNewVersion 0.2.0
mkdir -p "$HOME/Applications"; cp -R "$APP" "$HOME/Applications/LaunchpadNative.app"; APP="$HOME/Applications/LaunchpadNative.app"
log stream --predicate 'subsystem == "com.launchpadnative.app"' --level debug --style compact > "$OUT/log.txt" 2>/dev/null &
LOGPID=$!
sleep 2
front() { lsappinfo info -only name "$(lsappinfo front)" | head -1 | cut -d'"' -f2; }
pidof_app() { pgrep -f "Applications/LaunchpadNative.app/Contents/MacOS/AppHost" | head -1; }
mem() { local p; p=$(pidof_app); echo "[$1] $(footprint "$p" 2>/dev/null | grep -E 'Footprint:' | head -1) cpu=$(ps -o time= -p "$p")"; }
shot() { screencapture -x "$OUT/$1.png" 2>/dev/null || echo "no screenshot $1"; }
quit_app() { osascript -e 'tell application id "com.launchpadnative.app" to quit' >/dev/null 2>&1; for _ in 1 2 3 4 5 6 7 8 9 10; do pidof_app >/dev/null || return; [ -z "$(pidof_app)" ] && return; sleep 0.5; done; pkill -f LaunchpadNative.app/Contents/MacOS/AppHost; }
mark() { echo "=== $1" ; echo "=== $1" >> "$OUT/log.txt"; }

open -a TextEdit; sleep 4; echo "front before: $(front)"
for run in cold1 warm2 warm3; do
  mark "launch $run"
  [ "$run" = warm2 ] && { ( P=; while [ -z "$P" ]; do P=$(pidof_app); done; sample "$P" 2 1 -mayDie -fullPaths -file "$OUT/sample-launch.txt" ) >"$OUT/sample.err" 2>&1 & }
  open "$APP"; sleep 9
  [ "$run" = cold1 ] && { shot "$run-open"; sleep 6; }
  mem "$run open"
  [ "$run" != warm3 ] && { quit_app; sleep 2; }
done
shot open
mark "toggles"
for i in 1 2 3 4 5 6 7 8 9 10; do open "$APP"; sleep 1.5; echo "front after hide $i: $(front)"; [ "$i" = 1 ] && shot hidden; open "$APP"; sleep 1.5; done
mem "after toggles open"
mark "rapid"
open "$APP"; sleep 0.08; open "$APP"; sleep 1.5; shot rapid; echo "front after rapid: $(front)"
open "$APP"; sleep 1.5
open "$APP"; sleep 1.5
mark "state end"; front
# leave it hidden
P=$(pidof_app)
osascript -e 'tell application "TextEdit" to activate'; sleep 2; echo "front textedit: $(front)"
mem "hidden"
mark "idle"
top -l 2 -s 30 -pid "$P" -stats pid,cpu,idlew,power,mem,threads | tail -1
c1=$(ps -o time= -p "$P"); sleep 30; c2=$(ps -o time= -p "$P"); echo "idle cpu time: $c1 -> $c2 over 30s"
vmmap --summary "$P" > "$OUT/vmmap.txt" 2>&1
heap "$P" --sortBySize 2>/dev/null | head -60 > "$OUT/heap.txt"
sudo footprint "$P" > "$OUT/footprint.txt" 2>&1
leaks "$P" 2>/dev/null > "$OUT/leaks.txt"
mark "new app"
bash "$HERE/fixtures.sh" 1 ; cp -R "$HOME/Applications/Bench/Bench 001.app" "$HOME/Applications/Fresh.app"; sleep 4
kill $LOGPID
grep -E "warm open|Full scan|search index|restored|Incremental|Catalog ready|===" "$OUT/log.txt"
ls -la "$HOME/Library/Application Support/com.launchpadnative.app" "$HOME/Library/Caches/com.launchpadnative.app/icons" | head -20
du -sk "$HOME/Library/Caches/com.launchpadnative.app/icons"
grep -E "reload|overlay state" "$OUT/log.txt" | tail -4
echo "@@SAMPLE"; head -c 600 "$OUT/sample.err"; awk '/Thread_/{n++} n==1' "$OUT/sample-launch.txt" | awk '{match($0,/[0-9]+ /); n=substr($0,RSTART,RLENGTH)+0; if(n>=5)print}' | sed -e 's/  (in [^)]*)//' -e 's/  \[0x[^]]*\]//' -e 's/ + [0-9,.]*$//' | cut -c1-210 | head -900
echo "@@HEAP"; cat "$OUT/heap.txt" | cut -c1-140 | head -45
echo "@@VMMAP"; tail -60 "$OUT/vmmap.txt" | cut -c1-140
echo "@@LEAKS"; grep -E "leaks for|ROOT" "$OUT/leaks.txt" | cut -c1-200 | head -40
mark "malloc stacks"
quit_app; sleep 2; open --env MallocStackLogging=lite "$APP"; sleep 9; P=$(pidof_app)
echo "@@MALLOC"; malloc_history "$P" -callTree -q 2>/dev/null | awk '{match($0,/\([0-9.]+[MK]?\)/)} /M\)|[0-9][0-9][0-9]K\)/' | sed -e 's/  (in [^)]*)//' -e 's/  \[0x[^]]*\]//' | cut -c1-210 | head -500
for n in open rapid; do [ -f "$OUT/$n.png" ] && { sips -Z 900 -s format jpeg -s formatOptions 45 "$OUT/$n.png" --out "$OUT/$n.jpg" >/dev/null 2>&1; echo "@@IMG $n"; base64 -b 4000 -i "$OUT/$n.jpg" ; echo; echo "@@END"; }; done
exit 0
