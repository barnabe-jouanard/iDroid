// SPDX-License-Identifier: GPL-3.0-or-later

#ifndef IDROID_TELEPHONY_CT_CALLKIT_H
#define IDROID_TELEPHONY_CT_CALLKIT_H

#include "protocol.h"

#ifdef __cplusplus
extern "C" {
#endif

// Local Mach XPC service hosted by idroid-telephonyd for callservices-shim.dylib
// (bridges Android Telecom audio endpoints and live cellular voice readiness without
// exposing a second client on /dev/idroid-telephony).
#define IDTL_AUDIO_ROUTE_SERVICE "dev.idroid.telephony.audio"

// Broadcasts updated SIM voice readiness to any connected callservicesd shim peers.
void idroid_callkit_notify_sim_state(bool voice_ready);

#ifdef __cplusplus
}
#endif

#endif  // IDROID_TELEPHONY_CT_CALLKIT_H
