#!/bin/bash
# compile.sh simulator|iphone|store – do the app and its tests compile? Nothing is run and nothing is kept. In the current folder, needs XcodeGen.
#   simulator   what the simulator tests build
#   iphone      what is only for real iPhones (`!targetEnvironment(simulator)`), as in the IPA but without optimizing: half the time
#   store       the same for the App Store build (`#if APPSTORE`). Right after "iphone" it only compiles what differs.
# Without the models (scripts/*-model.sh): the app builds without them, and fetching them takes longer than it tells.
set -uo pipefail
flavor=""
case "${1:-}" in
  simulator) to="generic/platform=iOS Simulator" ;;
  iphone) to="generic/platform=iOS" ;;
  store) to="generic/platform=iOS"; flavor=APPSTORE ;;
  *) echo "compile.sh simulator|iphone|store" >&2; exit 2 ;;
esac
log=${TMPDIR:-/tmp}/compile.log
xcodebuild -version
xcodegen generate -q || exit 1
start=$(date +%s)
result=0
# goes on after an error, so that one run names as many as possible
xcodebuild -project Fotos.xcodeproj -scheme Fotos -configuration Debug -destination "$to" -derivedDataPath build-compile \
  -IDEBuildingContinueBuildingAfterErrors=YES ARCHS=arm64 COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO FOTOS_STORE="$flavor" \
  build-for-testing >"$log" 2>&1 || result=$?
echo "$1: $([ "$result" -eq 0 ] && echo compiles || echo "DOES NOT COMPILE"), $(($(date +%s) - start)) s"
if [ "$result" -ne 0 ]; then
  errors=$(grep -E "error:" "$log" | sed "s|$PWD/||g" | sort -u | head -60)
  echo "${errors:-$(tail -40 "$log")}"
  # on GitHub: at the line in the change, and on the summary page of the run
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "$errors" | sed -nE 's/^([^: ]+):([0-9]+):([0-9]+): (fatal )?error: (.*)$/::error file=\1,line=\2,col=\3::\5/p' | head -10
    { echo "### $1 does not compile"; echo '```'; echo "${errors:-see the log}"; echo '```'; } >> "$GITHUB_STEP_SUMMARY"
  fi
fi
exit "$result"
