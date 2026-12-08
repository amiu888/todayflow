#!/bin/zsh
# Generates iOS/TodayFlowPhone.xcodeproj from project.yml.
# Signing: put DEVELOPMENT_TEAM=<your team id> in iOS/signing.env (ignored).
set -euo pipefail
cd "${0:A:h}"
if [[ -f signing.env ]]; then
  set -a; source signing.env; set +a
fi
export DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-}"
# An App Store build must not carry one person's own server address.
[[ -n "${TODAYFLOW_STORE_BUILD:-}" ]] && TODAYFLOW_DEFAULT_SERVER=""
# Per-person build settings live in Local.xcconfig (ignored). "//" starts a
# comment in xcconfig files, so the URL's slashes are split with $().
print -r -- "TODAYFLOW_DEFAULT_SERVER = $(print -r -- "${TODAYFLOW_DEFAULT_SERVER:-}" | sed 's#//#/$()/#g')" > Local.xcconfig
xcodegen generate --spec project.yml
