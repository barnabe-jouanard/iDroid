#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the iOS telephony daemon (guest/telephony/idroid-telephonyd, arm64e, iOS SDK)
# and the callservicesd adapter dylib (idroid-callservices-shim.dylib) into
# build/guest-telephony/, ad hoc signed with entitlements. The app puts both into the
# root's /usr/libexec at every boot (GuestFiles) and fwprep registers dev.idroid.telephonyd.
set -eu
cd "$(dirname "$0")/.."
O=build/guest-telephony
mkdir -p "$O"

DAEMON_TMP="$O/idroid-telephonyd.new"
SHIM_TMP="$O/idroid-callservices-shim.dylib.new"
rm -f "$DAEMON_TMP" "$SHIM_TMP"
trap 'rm -f "$DAEMON_TMP" "$SHIM_TMP"' EXIT

xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -Wextra -fobjc-arc \
  -Iguest/telephony \
  -framework Foundation -framework CoreTelephony -framework CallKit \
  guest/telephony/idroid-telephonyd.m \
  guest/telephony/ct_xpc_service.m \
  guest/telephony/ct_status_xpc.m \
  guest/telephony/ct_callkit.m \
  -o "$DAEMON_TMP"
codesign -f -s - --entitlements guest/telephony/entitlements.plist "$DAEMON_TMP"
mv "$DAEMON_TMP" "$O/idroid-telephonyd"

xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -Wextra -fobjc-arc \
  -dynamiclib -Iguest/telephony \
  -framework Foundation \
  guest/telephony/callservices-shim.m \
  -o "$SHIM_TMP"
codesign -f -s - "$SHIM_TMP"
mv "$SHIM_TMP" "$O/idroid-callservices-shim.dylib"

ls -l "$O/idroid-telephonyd" "$O/idroid-callservices-shim.dylib"
