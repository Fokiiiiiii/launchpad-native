#!/bin/bash
# Launch timing only: process start to the launcher shown, repeated.
set -u
mkdir -p "$OUT"; HERE="$(cd "$(dirname "$0")" && pwd)"
bash "$HERE/fixtures.sh" 120 >/dev/null
defaults write com.launchpadnative.app com.launchpadnative.app.hasCompletedOnboarding -bool true
defaults write com.launchpadnative.app com.launchpadnative.app.lastShownWhatsNewVersion 0.2.0
mkdir -p "$HOME/Applications"; cp -R "$APP" "$HOME/Applications/LaunchpadNative.app"; APP="$HOME/Applications/LaunchpadNative.app"
log stream --predicate 'subsystem == "com.launchpadnative.app"' --level debug --style compact > "$OUT/log.txt" 2>/dev/null &
L=$!; sleep 2
pid() { pgrep -f "Applications/LaunchpadNative.app/Contents/MacOS/AppHost" | head -1; }
quit() { osascript -e 'tell application id "com.launchpadnative.app" to quit' >/dev/null 2>&1; for _ in $(seq 20); do [ -z "$(pid)" ] && return; sleep 0.2; done; pkill -f LaunchpadNative.app/Contents/MacOS/AppHost; }
open -a TextEdit; sleep 3
open "$APP"; sleep 18; quit; sleep 1
for i in $(seq 14); do echo "=== run $i" >> "$OUT/log.txt"; open "$APP"; sleep 3.5; quit; sleep 1; done
( P=; while [ -z "$P" ]; do P=$(pid); done; sample "$P" 2 1 -mayDie -file "$OUT/s.txt" ) >/dev/null 2>&1 &
open "$APP"; sleep 6; quit
sleep 1; kill $L
echo "@@TIMES"; grep -E "resident host started|snapshot restored|Triggers applied|warm open|=== run" "$OUT/log.txt" | cut -c1-200
echo "@@SAMPLE"; python3 - "$OUT/s.txt" <<'P'
import re,sys
out=[];on=False;n=0
for l in open(sys.argv[1],errors='replace'):
    if re.match(r'\s+\d+ Thread_',l):
        n+=1
        if n==2: break
    m=re.match(r'[\s+!:|]*(\d+) (.*)',l)
    if n==1 and m and int(m[1])>=8:
        out.append(re.sub(r'\s+\(in [^)]*\)|\s+\[0x.*?\]| \+ [\d,.]+','',l.rstrip())[:240])
print('\n'.join(out[:1500]))
P
exit 0
