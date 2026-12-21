#!/bin/sh
# Quits Daedalus, waits until it's gone, starts the installed copy and waits for its control channel (when that's on).
osascript -e 'tell application id "dev.altitude.Altitude" to quit' 2>/dev/null
for i in $(seq 40); do pgrep -xq Daedalus || break; sleep 0.1; done
open -gn "$HOME/Applications/Daedalus.app"
for i in $(seq 60); do "$(dirname "$0")/dae" state >/dev/null 2>&1 && { echo "Daedalus is ready"; exit 0; }; sleep 0.15; done
echo "Daedalus is open; its control channel doesn't answer"; exit 1
