#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the iOS cellular status daemon (guest/telephony, arm64e, iOS SDK) into
# build/guest-telephony/idroid-telephonyd, ad hoc signed with its entitlements. The app
# puts it into the root's /usr/libexec at every boot (GuestFiles) and fwprep registers
# dev.idroid.telephonyd.
set -eu
cd "$(dirname "$0")/.."
O=build/guest-telephony
mkdir -p "$O"

DAEMON_TMP="$O/idroid-telephonyd.new"
rm -f "$DAEMON_TMP"
trap 'rm -f "$DAEMON_TMP"' EXIT

xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -Wextra -fobjc-arc \
  -Iguest/telephony \
  -framework Foundation -framework CoreTelephony \
  guest/telephony/idroid-telephonyd.m \
  guest/telephony/ct_xpc_service.m \
  guest/telephony/ct_status_xpc.m \
  -o "$DAEMON_TMP"
codesign -f -s - --entitlements guest/telephony/entitlements.plist "$DAEMON_TMP"
mv "$DAEMON_TMP" "$O/idroid-telephonyd"
ls -l "$O/idroid-telephonyd"
