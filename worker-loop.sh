#!/bin/sh
# macOS only. Runs run.ps1 every WORKER_INTERVAL_SECONDS (default 180) for as long as the job is loaded.
# The LaunchAgent starts this under `caffeinate -is`, so the Mac does not sleep while the worker is on;
# with a StartInterval job it would only be held awake during a tick and then sleep before the next one.
# Ticks run one after another, never in parallel.
dir="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$dir/logs"
interval="${WORKER_INTERVAL_SECONDS:-180}"
while :; do
    echo "$(date '+%Y-%m-%dT%H:%M:%S') tick start"
    pwsh -NoProfile -File "$dir/run.ps1" </dev/null >>"$dir/logs/launchd.out.log" 2>>"$dir/logs/launchd.err.log"
    code=$?
    echo "$(date '+%Y-%m-%dT%H:%M:%S') tick end exit=$code"
    sleep "$interval"
done
