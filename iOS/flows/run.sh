#!/bin/zsh
# Runs TodayFlow's iPhone flows on a dedicated simulator with terminal-phone.
#   iOS/flows/run.sh            # build, install, fresh data, run every flow
#   iOS/flows/run.sh --no-build
set -euo pipefail
cd "${0:A:h}/../.."
export PATH=$HOME/.local/bin:$PATH
phone=${PHONE:-tf-iphone}
terminal-phone up $phone --no-view >/dev/null
udid=$(terminal-phone status $phone 2>/dev/null | sed -n 's/.*"udid" : "\(.*\)".*/\1/p' | head -1)
if [[ "${1:-}" != "--no-build" ]]; then
  ./iOS/generate.sh >/dev/null
  xcodebuild build -project iOS/TodayFlowPhone.xcodeproj -scheme TodayFlowPhone -sdk iphonesimulator \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath build/sim -quiet
fi
xcrun simctl install $udid build/sim/Build/Products/Debug-iphonesimulator/TodayFlow.app
xcrun simctl privacy $udid grant notifications com.todayflow.ios 2>/dev/null || true
xcrun simctl terminate $udid com.todayflow.ios 2>/dev/null || true
xcrun simctl launch $udid com.todayflow.ios -resetData >/dev/null   # empty database (DEBUG builds)
sleep 2
print -n "Maria: Can you send me the invoice?\nAlso please book the meeting room.\nDon't forget to bring the keys." \
  | xcrun simctl pbcopy $udid
mkdir -p iOS/flows/shots
cd iOS/flows
perl -e "alarm 300; exec @ARGV" terminal-phone test --phone $phone --junit shots/report.xml 1-add-task.flow.yaml 2-paste-chat.flow.yaml 3-delete-undo.flow.yaml 4-log.flow.yaml 5-related.flow.yaml
