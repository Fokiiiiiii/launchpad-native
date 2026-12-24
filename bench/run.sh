#!/bin/bash
# Launch and reopen timing of several builds on one machine, interleaved.
set -u
T="$RUNNER_TEMP"; HERE="$(cd "$(dirname "$0")" && pwd)"; LOG="$T/log.txt"
bash "$HERE/fixtures.sh" 120 >/dev/null
defaults write com.launchpadnative.app com.launchpadnative.app.hasCompletedOnboarding -bool true
defaults write com.launchpadnative.app com.launchpadnative.app.lastShownWhatsNewVersion 0.2.0
mkdir -p "$HOME/Applications"; APP="$HOME/Applications/LaunchpadNative.app"
pid() { pgrep -f "Applications/LaunchpadNative.app/Contents/MacOS/AppHost" | head -1; }
quit() { osascript -e 'tell application id "com.launchpadnative.app" to quit' >/dev/null 2>&1; for _ in $(seq 20); do [ -z "$(pid)" ] && return; sleep 0.2; done; pkill -f LaunchpadNative.app/Contents/MacOS/AppHost; }
use() { rm -rf "$APP"; cp -R "$T/$1/LaunchpadNative.app" "$APP"; }
VS=$(cd "$T"; ls -d v?)
open -a TextEdit; sleep 3
# The first launch of each writes the icons and the snapshot, unmeasured.
for v in $VS; do use $v; open "$APP"; sleep 12; quit; sleep 1; done
for r in $(seq 9); do for v in $VS; do
  use $v; sleep 1
  log stream --predicate 'subsystem == "com.launchpadnative.app"' --level info --style compact > "$LOG" 2>/dev/null & L=$!; sleep 0.7
  open "$APP"; sleep 3; F=$(footprint "$(pid)" 2>/dev/null | grep -oE 'Footprint: [0-9]+ [KM]B' | head -1)
  for _ in 1 2 3; do open "$APP"; sleep 0.7; open "$APP"; sleep 0.9; done
  quit; kill $L; wait $L 2>/dev/null
  echo "RUN $v $F"; grep -E "resident host started|Triggers applied|warm open" "$LOG" | cut -c1-190
done; done
