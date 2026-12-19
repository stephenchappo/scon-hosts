#!/usr/bin/env bash
# eddie's outside-in watchdog: is home still there? Runs every 5 minutes.
#
# Checks Homepage on Trillian (svc:home), Loki's /ready, and whether Trillian and
# Deepthought are online on the tailnet. Also the dead-man's switch for phone alerts
# (2026-12-19): Trillian's loki-alerts posts a silent heartbeat to this ntfy's
# `homelab-heartbeat` topic every 10 minutes, and the 21:00 digest goes through the
# `homelab` topic, so a quiet heartbeat (35 min) or no digest in 25 hours means the alert
# path is broken even though nothing on Trillian said so. Pushes once when a check has failed twice in a
# row (about 10 minutes) and once when it recovers, as scon-push level "broken": high
# priority, never held for quiet hours. Posts straight to eddie's own ntfy, so it works
# when every home machine is off.
set -uo pipefail

NTFY=${WATCHDOG_NTFY:-http://127.0.0.1:8491/homelab}
STATE=${WATCHDOG_STATE:-$HOME/.local/state/eddie-watchdog}
mkdir -p "$STATE"

http_ok() { [ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' "$1")" = 200 ]; }
online() {
  tailscale status --json 2>/dev/null |
    jq -e --arg h "$1" '[.Peer[] | select(.DNSName | startswith($h + ".")) | .Online] | any' >/dev/null
}

NTFY_LOCAL=${NTFY_LOCAL:-http://127.0.0.1:8491}
recent() {  # topic, since, pattern: did a message matching pattern reach this ntfy?
  curl -s -m 10 "$NTFY_LOCAL/$1/json?poll=1&since=$2" | grep -q "$3"
}

push() {  # title, body
  curl -s -m 10 -o /dev/null \
    -H "Title: $1" -H "Priority: high" -H "Tags: rotating_light,broken" \
    -d "$2" "$NTFY" || true
}

check() {  # name, label, command...
  local name=$1 label=$2; shift 2
  local fails_file="$STATE/$name.fails" down_file="$STATE/$name.down"
  local fails; fails=$(cat "$fails_file" 2>/dev/null || echo 0)
  if "$@"; then
    echo 0 >"$fails_file"
    if [ -f "$down_file" ]; then
      push "Back: $label" "$label is answering again (down since $(cat "$down_file"))."
      rm -f "$down_file"
    fi
    echo "ok   $name"
  else
    fails=$((fails + 1)); echo "$fails" >"$fails_file"
    if [ "$fails" -ge 2 ] && [ ! -f "$down_file" ]; then
      date '+%a %H:%M' >"$down_file"
      push "Down: $label" "eddie can't reach $label (checked from outside the house, twice, 5 minutes apart)."
    fi
    echo "FAIL $name ($fails)"
  fi
}

check homepage "Homepage on Trillian" http_ok https://home.batfish-pride.ts.net
# Loki on Trillian: its own ports are 127.0.0.1 and the LAN only, so check the
# tailnet-only `tailscale serve :10451` that eddie's Alloy already ships through
# (the old 100.96.176.20:3100 check failed from 2026-10-29: nothing listens there).
check loki "Loki on Trillian (tailnet :10451)" http_ok https://trillian2-1.batfish-pride.ts.net:10451/ready
check trillian "Trillian (tailnet)" online trillian2-1
check deepthought "Deepthought (tailnet)" online deepthought
check alerts "Trillian's alert checks (no loki-alerts heartbeat for 35 min)" recent homelab-heartbeat 35m '"event":"message"'
check digest "the 21:00 digest (none reached the phone's push server in 25 hours)" recent homelab 25h '"title":"Digest '
