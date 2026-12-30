#!/bin/bash
# fill-simulator.sh start <few|many> | wait – puts the sample photos into the simulator $UDID while the app is still being downloaded.
# iOS needs minutes for its first start and for the photos, whatever the network does; nothing is tested before `wait` came back.
set -uo pipefail
state=${RUNNER_TEMP:-/tmp}/fill-simulator
case "${1:-}" in
  start)
    rm -f "$state".*
    media=$2
    ok=1
    { xcrun simctl bootstatus "$UDID" -b && echo "booted after $SECONDS s" &&
      xcrun simctl ui "$UDID" appearance dark &&
      xcrun simctl addmedia "$UDID" media/"$media"/* && echo "photos in after $SECONDS s" && ok=0; } >"$state.log" 2>&1
    echo $ok >"$state.new"
    mv "$state.new" "$state.done"
    ;;
  wait)
    # the step's own time limit ends a simulator that never comes up
    until [ -f "$state.done" ]; do sleep 2; done
    cat "$state.log"
    exit "$(cat "$state.done")"
    ;;
  *) echo "fill-simulator.sh start <few|many> | wait" >&2; exit 2 ;;
esac
