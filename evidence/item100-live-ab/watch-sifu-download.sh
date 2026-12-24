#!/usr/bin/env bash
# Watch for Sifu (2138710) becoming playable in the DroidDeck guest:
#  a) depots fully installed (appmanifest InstalledDepots has a depot id), or
#  b) Sifu focused (the pending launch request completed).
# Polls every 90s for up to 4h. Prints state each poll; exits 0 with a
# REASON line when either condition holds.
set -uo pipefail
export ADB_SERIAL="${ADB_SERIAL:-127.0.0.1:15557}"
cd /home/mkager/dd/DroidDeck

g() { # g <guest-cmd...>  -> stdout text only
  python3 tools/droiddeckctl guest "$@" 2>/dev/null \
    | sed -n '/^{/,$p' \
    | python3 -c "import sys,json; print(json.load(sys.stdin)['stdout']['text'], end='')" 2>/dev/null
}

DEADLINE=$(( $(date +%s) + 14400 ))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  ts=$(date +%H:%M:%S)
  focused=$(python3 tools/droiddeckctl state 2>/dev/null \
    | python3 -c "import json,sys
try: print(json.load(sys.stdin)['session']['focus']['focusedApp'])
except Exception: print('')" 2>/dev/null)
  if [ "$focused" = "2138710" ]; then
    echo "$ts SIFU FOCUSED (pending launch completed)"
    echo "REASON=FOCUSED"; exit 0
  fi
  man=$(g grep -A3 InstalledDepots /root/.local/share/Steam/steamapps/appmanifest_2138710.acf)
  if echo "$man" | grep -qE '"[0-9]{6,}"'; then
    echo "$ts SIFU DEPOTS INSTALLED"
    echo "REASON=INSTALLED"; exit 0
  fi
  m=$(g grep -E 'BytesDownloaded|BytesToDownload' /root/.local/share/Steam/steamapps/appmanifest_2138710.acf | grep -oE '[0-9]{6,}' | head -2)
  dl=$(echo "$m" | sed -n 2p); tot=$(echo "$m" | sed -n 1p)
  rate=$(g tail -40 /root/.local/share/Steam/logs/content_log.txt \
    | grep -oE 'Current download rate: [0-9.]+ Mbps' | tail -1)
  echo "$ts focused=$focused dl=${dl:-?}/${tot:-?} ${rate:-rate-unknown}"
  sleep 90
done
echo "REASON=TIMEOUT"; exit 1
